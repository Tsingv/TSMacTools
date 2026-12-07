import AppKit
import ApplicationServices
import Carbon
import MacToolsCore
import MacToolsScripting

private func hotkeyEventHandler(
    nextHandler: EventHandlerCallRef?,
    event: EventRef?,
    userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let event else {
        return noErr
    }

    var hotkeyID = EventHotKeyID()
    let status = GetEventParameter(
        event,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hotkeyID
    )
    guard status == noErr else {
        return status
    }

    let signature = hotkeyID.signature
    DispatchQueue.main.async {
        GlobalHotkeyController.handleHotkey(signature: signature)
    }
    return noErr
}

private func mouseHotkeyEventHandler(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let tap = Unmanaged<MouseHotkeyTap>.fromOpaque(userInfo).takeUnretainedValue()
    return tap.handle(type: type, event: event) ? nil : Unmanaged.passUnretained(event)
}

private func hotkeyModifiers(from flags: CGEventFlags) -> [String] {
    var modifiers: [String] = []
    if flags.contains(.maskControl) { modifiers.append("ctrl") }
    if flags.contains(.maskAlternate) { modifiers.append("alt") }
    if flags.contains(.maskShift) { modifiers.append("shift") }
    if flags.contains(.maskCommand) { modifiers.append("cmd") }
    return modifiers
}

private final class MouseHotkeyTap {
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var triggers = Set<HotkeyMouseShortcut>()
    /// Buttons whose down event was consumed as a trigger. Their matching drag/up events are
    /// suppressed too so the target application never sees an unpaired mouse-up.
    private var consumedButtons = Set<Int64>()
    var onTrigger: ((HotkeyMouseShortcut) -> Void)?

    func apply(triggers: Set<HotkeyMouseShortcut>) -> Bool {
        self.triggers = triggers
        guard !triggers.isEmpty else {
            if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
            return true
        }
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: true)
            if CFMachPortIsValid(tap), CGEvent.tapIsEnabled(tap: tap) {
                return true
            }
            releaseTap()
        }
        if tap == nil {
            let mask = (CGEventMask(1) << CGEventType.otherMouseDown.rawValue)
                | (CGEventMask(1) << CGEventType.otherMouseUp.rawValue)
                | (CGEventMask(1) << CGEventType.otherMouseDragged.rawValue)
            let userInfo = Unmanaged.passUnretained(self).toOpaque()
            // Prefer the session stream used by the app's other event taps and by the
            // Hammerspoon behavior reference. Keep HID as a fallback for unusual hosts.
            let createdTap = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: mask,
                callback: mouseHotkeyEventHandler,
                userInfo: userInfo
            ) ?? CGEvent.tapCreate(
                tap: .cghidEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: mask,
                callback: mouseHotkeyEventHandler,
                userInfo: userInfo
            )
            guard let createdTap,
                  let createdSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, createdTap, 0) else {
                return false
            }
            tap = createdTap
            source = createdSource
            CFRunLoopAddSource(CFRunLoopGetMain(), createdSource, .commonModes)
        }
        guard let tap else { return false }
        CGEvent.tapEnable(tap: tap, enable: true)
        return CFMachPortIsValid(tap) && CGEvent.tapIsEnabled(tap: tap)
    }

    func handle(type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        }
        if type == .tapDisabledByUserInput { return false }
        let button = event.getIntegerValueField(.mouseEventButtonNumber)
        if type == .otherMouseUp {
            return consumedButtons.remove(button) != nil
        }
        if type == .otherMouseDragged {
            return consumedButtons.contains(button)
        }
        guard type == .otherMouseDown else { return false }
        let trigger = HotkeyMouseShortcut(
            button: Int(button),
            modifiers: hotkeyModifiers(from: event.flags)
        )
        guard triggers.contains(trigger) else { return false }
        #if DEBUG
        NSLog(
            "[hotkey] mouse trigger received button=%lld modifiers=%@",
            button + 1,
            trigger.modifiers.joined(separator: "+")
        )
        #endif
        consumedButtons.insert(button)
        onTrigger?(trigger)
        return true
    }

    func invalidate() {
        triggers.removeAll()
        consumedButtons.removeAll()
        releaseTap()
        onTrigger = nil
    }

    private func releaseTap() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        source = nil
        tap = nil
    }
}

private final class ScriptTimeoutFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }
}

@MainActor
final class GlobalHotkeyController {
    struct CaptureToken: Hashable, Sendable {
        fileprivate let identifier: UInt64
    }

    private struct RegistrationSet {
        var hotkeys: [EventHotKeyRef]
        var handlers: [UInt32: HotkeyBinding]
        var mouseHandlers: [HotkeyMouseShortcut: HotkeyBinding]
        var bindings: [HotkeyBinding]
    }

    private struct RegistrationFailure: Error {
        var message: String
    }

    private enum Lifecycle {
        case inactive
        case active
        case capturing(token: CaptureToken, fallback: [HotkeyBinding])
        case shutdown
    }

    private static var controllers: [UInt32: GlobalHotkeyController] = [:]
    private static var nextSignature: UInt32 = 0x54534D31
    private static var nextCaptureIdentifier: UInt64 = 1

    private let runtime: AutomationRuntime
    private let configurationStore: UserConfigurationStore
    private let reloadConfigurationHandler: (() -> Void)?
    private let captureScreenshotHandler: (() -> Void)?
    private let toggleScreenRecordingHandler: (() -> Void)?
    private let showClipboardHistoryHandler: (() -> Void)?
    private weak var windowSwitcherController: WindowSwitcherController?
    private var configuration: UserConfiguration
    private var eventHandler: EventHandlerRef?
    private var registeredHotkeys: [EventHotKeyRef] = []
    private var registeredBindings: [HotkeyBinding] = []
    private var handlers: [UInt32: HotkeyBinding] = [:]
    private var mouseHandlers: [HotkeyMouseShortcut: HotkeyBinding] = [:]
    private let mouseHotkeyTap = MouseHotkeyTap()
    private var lifecycle = Lifecycle.inactive

    init(
        runtime: AutomationRuntime,
        configuration: UserConfiguration,
        configurationStore: UserConfigurationStore = UserConfigurationStore(),
        windowSwitcherController: WindowSwitcherController? = nil,
        reloadConfigurationHandler: (() -> Void)? = nil,
        captureScreenshotHandler: (() -> Void)? = nil,
        toggleScreenRecordingHandler: (() -> Void)? = nil,
        showClipboardHistoryHandler: (() -> Void)? = nil
    ) {
        self.runtime = runtime
        self.configuration = configuration
        self.configurationStore = configurationStore
        self.windowSwitcherController = windowSwitcherController
        self.reloadConfigurationHandler = reloadConfigurationHandler
        self.captureScreenshotHandler = captureScreenshotHandler
        self.toggleScreenRecordingHandler = toggleScreenRecordingHandler
        self.showClipboardHistoryHandler = showClipboardHistoryHandler
        mouseHotkeyTap.onTrigger = { [weak self] trigger in
            DispatchQueue.main.async {
                guard let self, case .active = self.lifecycle,
                      let binding = self.mouseHandlers[trigger] else { return }
                self.handle(binding)
            }
        }
    }

    func start() {
        precondition(Thread.isMainThread)
        switch lifecycle {
        case .capturing, .shutdown:
            return
        case .inactive, .active:
            break
        }
        installEventHandlerIfNeeded()
        guard eventHandler != nil else { return }
        _ = replaceRegistrations(with: configuration.hotkeys, fallingBackTo: registeredBindings)
    }

    func apply(
        configuration: UserConfiguration,
        windowSwitcherController: WindowSwitcherController?
    ) {
        precondition(Thread.isMainThread)
        let shouldReregisterHotkeys = self.configuration.hotkeys != configuration.hotkeys
        self.configuration = configuration
        self.windowSwitcherController = windowSwitcherController
        switch lifecycle {
        case .capturing, .shutdown:
            return
        case .inactive, .active:
            break
        }
        if shouldReregisterHotkeys || registeredBindings != configuration.hotkeys || eventHandler == nil {
            start()
        }
    }

    func stop() {
        precondition(Thread.isMainThread)
        unregisterActiveHotkeys()
        if case .shutdown = lifecycle { return }
        lifecycle = .inactive
    }

    func shutdown() {
        // AppDelegate owns this main-actor controller for the process lifetime and
        // calls shutdown explicitly before termination. A Swift 6 deinitializer is
        // nonisolated, so Carbon teardown must not be deferred to deinit.
        precondition(Thread.isMainThread)
        unregisterActiveHotkeys()
        lifecycle = .shutdown
        if let eventHandler {
            RemoveEventHandler(eventHandler)
            self.eventHandler = nil
        }
        mouseHotkeyTap.invalidate()
    }

    @discardableResult
    func beginHotkeyCapture() -> CaptureToken? {
        precondition(Thread.isMainThread)
        let fallback: [HotkeyBinding]
        switch lifecycle {
        case let .capturing(_, existingFallback):
            fallback = existingFallback
        case .shutdown:
            return nil
        case .inactive, .active:
            fallback = registeredBindings
        }

        unregisterActiveHotkeys()
        let token = CaptureToken(identifier: Self.nextCaptureIdentifier)
        Self.nextCaptureIdentifier &+= 1
        lifecycle = .capturing(token: token, fallback: fallback)
        return token
    }

    @discardableResult
    func endHotkeyCapture(_ token: CaptureToken) -> Bool {
        finishHotkeyCapture(token)
    }

    @discardableResult
    func cancelHotkeyCapture(_ token: CaptureToken) -> Bool {
        finishHotkeyCapture(token)
    }

    private func installEventHandlerIfNeeded() {
        guard eventHandler == nil else {
            return
        }

        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            hotkeyEventHandler,
            1,
            &eventType,
            nil,
            &eventHandler
        )

        if status != noErr {
            showStatusWindow(
                title: L10n.tr("Hotkey Error", zh: "快捷键错误"),
                body: L10n.format("Unable to install global hotkey handler: %d", zh: "无法安装全局快捷键处理器：%d", Int(status))
            )
        }
    }

    private func finishHotkeyCapture(_ token: CaptureToken) -> Bool {
        precondition(Thread.isMainThread)
        guard case let .capturing(currentToken, fallback) = lifecycle,
              currentToken == token else {
            return false
        }
        installEventHandlerIfNeeded()
        guard eventHandler != nil else {
            lifecycle = .inactive
            return false
        }
        return replaceRegistrations(with: configuration.hotkeys, fallingBackTo: fallback)
    }

    @discardableResult
    private func replaceRegistrations(
        with desiredBindings: [HotkeyBinding],
        fallingBackTo fallbackBindings: [HotkeyBinding]
    ) -> Bool {
        unregisterActiveHotkeys()
        switch makeRegistrationSet(for: desiredBindings) {
        case let .success(registrationSet):
            activate(registrationSet)
            return true
        case let .failure(desiredFailure):
            guard fallbackBindings != desiredBindings else {
                lifecycle = .inactive
                showStatusWindow(title: L10n.tr("Hotkey Error", zh: "快捷键错误"), body: desiredFailure.message)
                return false
            }
            switch makeRegistrationSet(for: fallbackBindings) {
            case let .success(registrationSet):
                activate(registrationSet)
                showStatusWindow(
                    title: L10n.tr("Hotkey Error", zh: "快捷键错误"),
                    body: L10n.format("%@ The previous hotkeys remain active.", zh: "%@ 之前的快捷键仍保持生效。", desiredFailure.message)
                )
            case let .failure(fallbackFailure):
                lifecycle = .inactive
                showStatusWindow(
                    title: L10n.tr("Hotkey Error", zh: "快捷键错误"),
                    body: L10n.format("%@ Previous hotkeys could not be restored: %@", zh: "%@ 且无法恢复之前的快捷键：%@", desiredFailure.message, fallbackFailure.message)
                )
            }
            return false
        }
    }

    private func makeRegistrationSet(for bindings: [HotkeyBinding]) -> Result<RegistrationSet, RegistrationFailure> {
        var hotkeys: [EventHotKeyRef] = []
        var stagedHandlers: [UInt32: HotkeyBinding] = [:]
        var stagedMouseHandlers: [HotkeyMouseShortcut: HotkeyBinding] = [:]
        var combinations: [HotkeyTrigger: HotkeyBinding] = [:]

        func fail(_ message: String) -> Result<RegistrationSet, RegistrationFailure> {
            for hotkey in hotkeys {
                UnregisterEventHotKey(hotkey)
            }
            return .failure(RegistrationFailure(message: message))
        }

        for (index, binding) in bindings.enumerated() {
            if let mouseButton = binding.mouseButton {
                guard (2 ... 31).contains(mouseButton) else {
                    return fail("Unsupported mouse button in \(binding.label): \(mouseButton + 1).")
                }
                if let existing = combinations[binding.trigger] {
                    return fail("\(binding.label) duplicates the trigger used by \(existing.label).")
                }
                combinations[binding.trigger] = binding
                let mouseShortcut = HotkeyMouseShortcut(
                    button: mouseButton,
                    modifiers: binding.modifiers
                )
                stagedMouseHandlers[mouseShortcut] = binding
                continue
            }
            guard !binding.modifiers.isEmpty else {
                return fail("A global hotkey requires at least one modifier: \(binding.label).")
            }
            guard let keyCode = keyCode(for: binding.key) else {
                return fail("Unsupported key in \(binding.label): \(binding.key).")
            }
            let modifierMask = carbonModifiers(for: binding.modifiers)
            guard modifierMask != 0 else {
                return fail("A global hotkey requires at least one recognized modifier: \(binding.label).")
            }
            if let existing = combinations[binding.trigger] {
                return fail("\(binding.label) duplicates the shortcut used by \(existing.label).")
            }
            combinations[binding.trigger] = binding

            let signature = Self.nextSignature
            Self.nextSignature &+= 1
            let hotkeyID = EventHotKeyID(signature: OSType(signature), id: UInt32(index + 1))
            var hotkeyRef: EventHotKeyRef?
            let status = RegisterEventHotKey(
                UInt32(keyCode),
                modifierMask,
                hotkeyID,
                GetApplicationEventTarget(),
                0,
                &hotkeyRef
            )
            guard status == noErr, let hotkeyRef else {
                return fail("Unable to register \(binding.label): \(status).")
            }
            hotkeys.append(hotkeyRef)
            stagedHandlers[signature] = binding
        }
        return .success(RegistrationSet(
            hotkeys: hotkeys,
            handlers: stagedHandlers,
            mouseHandlers: stagedMouseHandlers,
            bindings: bindings
        ))
    }

    private func activate(_ registrationSet: RegistrationSet) {
        registeredHotkeys = registrationSet.hotkeys
        registeredBindings = registrationSet.bindings
        handlers = registrationSet.handlers
        mouseHandlers = registrationSet.mouseHandlers
        for signature in handlers.keys {
            Self.controllers[signature] = self
        }
        if !mouseHotkeyTap.apply(triggers: Set(mouseHandlers.keys)) {
            showStatusWindow(
                title: L10n.tr("Hotkey Error", zh: "快捷键错误"),
                body: L10n.tr("Unable to install the mouse-button event tap. Check Accessibility permission.", zh: "无法安装鼠标按键事件监听，请检查辅助功能权限。")
            )
        }
        lifecycle = .active
    }

    private func unregisterActiveHotkeys() {
        for signature in handlers.keys {
            Self.controllers[signature] = nil
        }
        handlers.removeAll(keepingCapacity: true)
        for hotkey in registeredHotkeys {
            UnregisterEventHotKey(hotkey)
        }
        registeredHotkeys.removeAll(keepingCapacity: true)
        mouseHandlers.removeAll(keepingCapacity: true)
        _ = mouseHotkeyTap.apply(triggers: [])
        registeredBindings.removeAll(keepingCapacity: true)
    }

    static func handleHotkey(signature: OSType) {
        guard let controller = controllers[signature],
              case .active = controller.lifecycle,
              let binding = controller.handlers[signature] else {
            return
        }

        controller.handle(binding)
    }

    private func handle(_ binding: HotkeyBinding) {
        guard configuration.translation.enabled || !binding.action.isSelectedTextTranslation else {
            showStatusWindow(
                title: L10n.tr("Translation Disabled", zh: "翻译未启用"),
                body: L10n.tr("Enable selected-text translation in Settings before using this shortcut.", zh: "使用此快捷键前，请先在设置中启用划词翻译。")
            )
            return
        }
        let started = CFAbsoluteTimeGetCurrent()
        logHotkey("begin \(binding.label) action=\(binding.action.kind.rawValue)")
        defer {
            logHotkey("end \(binding.label) elapsed=\(elapsedMilliseconds(since: started))")
        }

        switch binding.action.kind {
        case .focusApplication:
            focusApplication(path: binding.action.path, bundleIdentifier: binding.action.bundleIdentifier)
        case .showFocusedWindowInfo:
            showFocusedApplicationInfo()
        case .translateSelection:
            translateSelection()
        case .toggleFinder:
            toggleFinder(bundleIdentifier: binding.action.bundleIdentifier ?? configuration.application.finderBundleIdentifier)
        case .toggleTerminal:
            toggleTerminal(bundleIdentifier: binding.action.bundleIdentifier ?? configuration.application.terminalBundleIdentifier)
        case .reloadConfiguration:
            reloadConfiguration()
        case .runScript:
            runScriptAction(binding.action)
        case .callInterface:
            callInterface(binding.action.interfaceName)
        case .simulateKeystroke:
            simulateKeystroke(
                modifiers: binding.action.modifiers ?? [],
                key: binding.action.key ?? "",
                preserveModifiersOnKeyUp: binding.action.preservesModifiersOnKeyUp,
                implicitModifiers: binding.action.implicitCGEventModifiers
            )
        case .captureScreenshot:
            captureScreenshotHandler?()
        case .toggleScreenRecording:
            toggleScreenRecordingHandler?()
        case .showClipboardHistory:
            showClipboardHistoryHandler?()
        }
    }

    private func simulateKeystroke(
        modifiers: [String],
        key: String,
        preserveModifiersOnKeyUp: Bool,
        implicitModifiers: [String]
    ) {
        guard let keyCode = keyCode(for: key) else {
            showStatusWindow(
                title: L10n.tr("Hotkey Error", zh: "快捷键错误"),
                body: L10n.format("Unsupported simulated key: %@", zh: "不支持的模拟按键：%@", key)
            )
            return
        }
        let source = CGEventSource(stateID: .hidSystemState)
        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(keyCode), keyDown: true)
        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(keyCode), keyDown: false)
        // Merge user-facing modifiers with key-intrinsic flags. For example, real arrow-key
        // events include secondary Function, which AppleSymbolicHotKeys requires for matching.
        let flags = cgEventFlags(for: modifiers + implicitModifiers)
        keyDown?.flags = flags
        // End a one-shot synthetic combination with an unmodified key-up. Command+Tab is the
        // known exception because the app switcher requires Command to remain on Tab's key-up.
        keyUp?.flags = preserveModifiersOnKeyUp ? flags : []
        keyDown?.post(tap: .cghidEventTap)
        keyUp?.post(tap: .cghidEventTap)
    }

    private func focusApplication(path: String?, bundleIdentifier: String?) {
        if let bundleIdentifier,
           let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) {
            openApplication(at: url)
            return
        }

        if let path {
            openApplication(at: URL(fileURLWithPath: path))
        }
    }

    private func toggleApplication(bundleIdentifier: String) {
        let frontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        if frontmost == bundleIdentifier {
            NSWorkspace.shared.frontmostApplication?.hide()
            return
        }
        focusApplication(path: nil, bundleIdentifier: bundleIdentifier)
    }

    private func toggleTerminal(bundleIdentifier: String) {
        if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleIdentifier {
            if windowSwitcherController?.focusMostRecentWindow(excluding: bundleIdentifier) != true {
                showStatusWindow(title: "TSMacTools", body: L10n.tr("No previous active window.", zh: "没有上一个活跃窗口"))
            }
            return
        }

        if windowSwitcherController?.focusMostRecentWindow(matching: bundleIdentifier) == true {
            return
        }
        focusApplication(path: nil, bundleIdentifier: bundleIdentifier)
    }

    private func toggleFinder(bundleIdentifier: String) {
        if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleIdentifier {
            focusOrCreateFinderHomeWindow()
            return
        }

        if windowSwitcherController?.focusMostRecentWindow(matching: bundleIdentifier) == true {
            return
        }

        focusApplication(path: nil, bundleIdentifier: bundleIdentifier)
    }

    private func focusOrCreateFinderHomeWindow() {
        guard let finder = NSWorkspace.shared.frontmostApplication else {
            return
        }

        let homeURL = Self.normalizedFileURL(FileManager.default.homeDirectoryForCurrentUser)
        let pid = finder.processIdentifier
        // Finder AX reads can each take up to the messaging timeout. Run them off the main actor,
        // examine at most a bounded number of windows, and apply the result back on main.
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Self.resolveFinderHomeWindow(pid: pid, homePath: Self.normalizedFilePath(homeURL))
            DispatchQueue.main.async {
                switch result {
                case .focusedIsHome:
                    Self.sendCommandN()
                case let .homeWindow(window, appElement):
                    Self.focusFinderWindow(window.element, appElement: appElement.element)
                case .none:
                    _ = NSWorkspace.shared.open(homeURL)
                }
            }
        }
    }

    private struct UncheckedAXElement: @unchecked Sendable {
        let element: AXUIElement
    }

    private enum FinderHomeWindowResult: Sendable {
        case focusedIsHome
        case homeWindow(UncheckedAXElement, UncheckedAXElement)
        case none
    }

    nonisolated private static let maxFinderWindowsInspected = 12

    nonisolated private static func resolveFinderHomeWindow(pid: pid_t, homePath: String) -> FinderHomeWindowResult {
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.2)

        if let focusedWindow = focusedWindow(in: appElement),
           finderWindowURL(focusedWindow).map(normalizedFilePath) == homePath {
            return .focusedIsHome
        }

        let candidates = finderWindows(in: appElement).prefix(maxFinderWindowsInspected)
        if let homeWindow = candidates.first(where: { finderWindowURL($0).map(normalizedFilePath) == homePath }) {
            return .homeWindow(UncheckedAXElement(element: homeWindow), UncheckedAXElement(element: appElement))
        }
        return .none
    }

    nonisolated private static func focusedWindow(in appElement: AXUIElement) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &value) == .success,
              let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return nil
        }
        return (value as! AXUIElement)
    }

    nonisolated private static func finderWindows(in appElement: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else {
            return []
        }
        windows.forEach { AXUIElementSetMessagingTimeout($0, 0.2) }
        return windows
    }

    nonisolated private static func finderWindowURL(_ window: AXUIElement) -> URL? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXDocumentAttribute as CFString, &value) == .success,
              let value else {
            return nil
        }

        if let url = value as? URL {
            return url
        }

        guard let string = value as? String, !string.isEmpty else {
            return nil
        }
        if let url = URL(string: string), url.isFileURL {
            return url
        }
        return URL(fileURLWithPath: string)
    }

    nonisolated private static func normalizedFileURL(_ url: URL) -> URL {
        url.standardizedFileURL.resolvingSymlinksInPath()
    }

    nonisolated private static func normalizedFilePath(_ url: URL) -> String {
        normalizedFileURL(url).path
    }

    private static func focusFinderWindow(_ window: AXUIElement, appElement: AXUIElement) {
        _ = AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        _ = AXUIElementSetAttributeValue(window, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        _ = AXUIElementSetAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, window)
        _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
    }

    private static func sendCommandN() {
        let source = CGEventSource(stateID: .hidSystemState)
        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_N), keyDown: true)
        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_N), keyDown: false)
        keyDown?.flags = .maskCommand
        keyUp?.flags = .maskCommand
        keyDown?.post(tap: .cghidEventTap)
        keyUp?.post(tap: .cghidEventTap)
    }

    private func openApplication(at url: URL) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { [weak self] _, error in
            if let error {
                Task { @MainActor in
                    self?.showStatusWindow(title: L10n.tr("Launch Error", zh: "启动错误"), body: error.localizedDescription)
                }
            }
        }
    }

    private func showFocusedApplicationInfo() {
        let app = NSWorkspace.shared.frontmostApplication
        showStatusWindow(
            title: L10n.tr("Focused Application", zh: "当前聚焦应用"),
            body: """
            Bundle ID: \(app?.bundleIdentifier ?? "<unknown>")
            \(L10n.tr("Name", zh: "名称")): \(app?.localizedName ?? "<unknown>")
            \(L10n.tr("Path", zh: "路径")): \(app?.bundleURL?.path ?? "<unknown>")
            """
        )
    }

    private func translateSelection() {
        guard configuration.translation.enabled else {
            showStatusWindow(
                title: L10n.tr("Translation Disabled", zh: "翻译未启用"),
                body: L10n.tr("Enable selected-text translation in Settings before using this shortcut.", zh: "使用此快捷键前，请先在设置中启用划词翻译。")
            )
            return
        }
        let windowID = configuration.translation.nativeWindow.id
        copySelectionToPasteboard(onCopied: { [weak self] in
            // Show progress as soon as the copy lands instead of after the full fallback delay.
            self?.showTranslationLoadingWindow(id: windowID)
        }) { [weak self] selectedText in
            guard let self else {
                return
            }

            let sourceText = selectedText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !sourceText.isEmpty else {
                self.showStatusWindow(title: "LLM Translate", body: L10n.tr("No selected text was read.", zh: "没有读取到选中文本"))
                return
            }

            self.runScript(path: "scripts/translate_selection.py", function: "main", inputText: sourceText, title: "LLM Translate")
        }
    }

    private func runScriptAction(_ action: HotkeyAction) {
        let run: (String, Bool) -> Void = { [weak self] inputText, loadingShown in
            guard let self else {
                return
            }
            if let nativeWindowID = action.nativeWindowID, !loadingShown {
                self.showTranslationLoadingWindow(id: nativeWindowID)
            }
            self.runScript(path: action.path, function: action.function, inputText: inputText, title: L10n.tr("Script", zh: "脚本"))
        }

        switch action.input {
        case "selectedText":
            copySelectionToPasteboard(onCopied: { [weak self] in
                if let nativeWindowID = action.nativeWindowID {
                    self?.showTranslationLoadingWindow(id: nativeWindowID)
                }
            }) { [weak self] selectedText in
                let sourceText = selectedText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !sourceText.isEmpty else {
                    self?.showStatusWindow(title: L10n.tr("Script", zh: "脚本"), body: L10n.tr("No selected text was read.", zh: "没有读取到选中文本"))
                    return
                }
                run(sourceText, true)
            }
        default:
            run("", false)
        }
    }

    /// Snapshot of every pasteboard item with all of its types, so restoring after a synthetic
    /// copy preserves images, files, and rich text rather than only the plain-string flavor.
    private static func snapshotPasteboardItems(_ pasteboard: NSPasteboard) -> [NSPasteboardItem] {
        (pasteboard.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) {
                    copy.setData(data, forType: type)
                }
            }
            return copy
        }
    }

    private func copySelectionToPasteboard(
        onCopied: (@MainActor () -> Void)? = nil,
        completion: @escaping @MainActor (String) -> Void
    ) {
        let started = CFAbsoluteTimeGetCurrent()
        let maximumWait = configuration.translation.copyKeystrokeDelay
        logHotkey("copySelection begin maxWait=\(maximumWait)s")
        let pasteboard = NSPasteboard.general
        let previousItems = Self.snapshotPasteboardItems(pasteboard)
        pasteboard.clearContents()
        let clearedChangeCount = pasteboard.changeCount

        let source = CGEventSource(stateID: .hidSystemState)
        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_C), keyDown: true)
        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_C), keyDown: false)
        keyDown?.flags = .maskCommand
        keyUp?.flags = .maskCommand
        keyDown?.post(tap: .cghidEventTap)
        keyUp?.post(tap: .cghidEventTap)

        let deadline = Date().addingTimeInterval(maximumWait)
        // Poll changeCount so a fast copy completes early; `copyKeystrokeDelay` is the upper bound.
        func poll() {
            let changed = pasteboard.changeCount != clearedChangeCount
            guard changed || Date() >= deadline else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { poll() }
                return
            }
            let copied = changed ? (pasteboard.string(forType: .string) ?? "") : ""
            // Restore every original item; an originally empty pasteboard is restored as empty.
            pasteboard.clearContents()
            if !previousItems.isEmpty {
                pasteboard.writeObjects(previousItems)
            }
            self.logHotkey("copySelection end elapsed=\(self.elapsedMilliseconds(since: started)) changed=\(changed) bytes=\(copied.utf8.count)")
            if !copied.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                onCopied?()
            }
            completion(copied)
        }
        DispatchQueue.main.async { poll() }
    }

    private func runScript(path: String?, function: String?, inputText: String, title: String) {
        guard let path, !path.isEmpty else {
            showStatusWindow(title: title, body: L10n.tr("Missing script path", zh: "缺少脚本路径"))
            return
        }

        let scriptURL = scriptURL(for: path)
        let functionName = function?.isEmpty == false ? function! : "main"
        let started = CFAbsoluteTimeGetCurrent()
        logHotkey("runScript begin path=\(scriptURL.path) function=\(functionName) inputBytes=\(inputText.utf8.count)")

        let process = Process()
        process.executableURL = URL(fileURLWithPath: configuration.scripting.pythonPath)
        process.arguments = ["-c", Self.scriptRunner, scriptURL.path, functionName]
        process.currentDirectoryURL = scriptURL.deletingLastPathComponent()

        let input = Pipe()
        let output = Pipe()
        let error = Pipe()
        let outputBuffer = ScriptOutputBuffer()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = error

        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty {
                outputBuffer.appendOutput(data)
            }
        }
        error.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty {
                outputBuffer.appendError(data)
            }
        }

        let payload: Data
        do {
            let context = ScriptExecutionContext(configuration: configuration, inputText: inputText)
            payload = try JSONEncoder().encode(context)
        } catch let encodeError {
            output.fileHandleForReading.readabilityHandler = nil
            error.fileHandleForReading.readabilityHandler = nil
            showStatusWindow(title: title, body: encodeError.localizedDescription)
            return
        }

        let timedOut = ScriptTimeoutFlag()
        // Assign before run() so a script that exits immediately cannot race past the handler.
        process.terminationHandler = { [weak self] _ in
            output.fileHandleForReading.readabilityHandler = nil
            error.fileHandleForReading.readabilityHandler = nil
            outputBuffer.appendOutput(output.fileHandleForReading.readDataToEndOfFile())
            outputBuffer.appendError(error.fileHandleForReading.readDataToEndOfFile())
            let data = outputBuffer.outputData()
            let errorText = outputBuffer.errorText()
            let didTimeOut = timedOut.isSet
            Task { @MainActor in
                guard let self else {
                    return
                }
                self.logHotkey(
                    "runScript terminated elapsed=\(self.elapsedMilliseconds(since: started)) status=\(process.terminationStatus) timedOut=\(didTimeOut) stdoutBytes=\(data.count) stderrBytes=\(errorText.utf8.count)"
                )
                if !errorText.isEmpty {
                    self.logHotkey("runScript stderr=\(errorText.prefix(1000))")
                }
                if didTimeOut {
                    self.showStatusWindow(
                        title: title,
                        body: L10n.format("Script timed out after %d seconds and was terminated: %@", zh: "脚本运行超过 %d 秒已超时并终止：%@", Int(Self.scriptTimeout), scriptURL.lastPathComponent)
                    )
                    return
                }
                do {
                    let command = try PythonScriptBridge().decodeCommand(from: data)
                    self.runtime.handle(command)
                } catch {
                    self.showStatusWindow(title: title, body: error.localizedDescription)
                }
            }
        }

        do {
            try process.run()
        } catch let launchError {
            process.terminationHandler = nil
            output.fileHandleForReading.readabilityHandler = nil
            error.fileHandleForReading.readabilityHandler = nil
            showStatusWindow(title: title, body: launchError.localizedDescription)
            return
        }
        logHotkey("runScript process started elapsed=\(elapsedMilliseconds(since: started)) pid=\(process.processIdentifier)")

        // A large payload can fill the stdin pipe; write it off main. SIGPIPE is ignored at app
        // launch, so a script that exits early surfaces as a thrown write error instead of a crash.
        let stdinHandle = input.fileHandleForWriting
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try stdinHandle.write(contentsOf: payload)
                try stdinHandle.close()
            } catch {
                try? stdinHandle.close()
                if process.isRunning { process.terminate() }
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + Self.scriptTimeout) {
            guard process.isRunning else { return }
            timedOut.set()
            process.terminate()
        }
    }

    private static let scriptTimeout: TimeInterval = 120

    private func scriptURL(for path: String) -> URL {
        if path.hasPrefix("/") {
            return URL(fileURLWithPath: path)
        }
        return configurationStore.defaultDirectoryURL().appendingPathComponent(path)
    }

    private func showTranslationLoadingWindow(id: String) {
        let window = configuration.translation.nativeWindow
        runtime.handle(.showWindow(
            id: NativeWindowID(id),
            content: NativeWindowContent(
                title: window.title,
                body: .plainText(NativeWindowManager.translationLoadingBody)
            )
        ))
    }

    private func reloadConfiguration() {
        if let reloadConfigurationHandler {
            reloadConfigurationHandler()
            return
        }

        do {
            let result = try configurationStore.bootstrap()
            configuration = result.configuration
            start()
            showStatusWindow(
                title: "TSMacTools",
                body: L10n.format("Configuration reloaded from %@", zh: "已从 %@ 重新加载配置", result.configURL.path)
            )
        } catch {
            showStatusWindow(title: L10n.tr("Reload Error", zh: "重载失败"), body: error.localizedDescription)
        }
    }

    private func callInterface(_ name: String?) {
        switch name {
        case "focusedWindowInfo":
            showFocusedApplicationInfo()
        case "reloadConfiguration":
            reloadConfiguration()
        case "translateSelection":
            translateSelection()
        default:
            showStatusWindow(
                title: "TSMacTools",
                body: L10n.format("Unknown interface: %@", zh: "未知接口：%@", name ?? "<missing>")
            )
        }
    }

    private func showStatusWindow(title: String, body: String) {
        TransientAlertPresenter.shared.show(title: title, body: body)
    }

    private func logHotkey(_ message: String) {
        guard configuration.windowSwitcher.debug else {
            return
        }
        NSLog("[hotkey] %@", message)
    }

    private func elapsedMilliseconds(since started: CFAbsoluteTime) -> String {
        String(format: "%.1fms", (CFAbsoluteTimeGetCurrent() - started) * 1000)
    }

    private func carbonModifiers(for modifiers: [String]) -> UInt32 {
        modifiers.reduce(UInt32(0)) { result, modifier in
            switch modifier.lowercased() {
            case "cmd", "command":
                return result | UInt32(cmdKey)
            case "ctrl", "control":
                return result | UInt32(controlKey)
            case "alt", "option":
                return result | UInt32(optionKey)
            case "shift":
                return result | UInt32(shiftKey)
            default:
                return result
            }
        }
    }

    private func cgEventFlags(for modifiers: [String]) -> CGEventFlags {
        modifiers.reduce(into: CGEventFlags()) { flags, modifier in
            switch modifier.lowercased() {
            case "cmd", "command": flags.insert(.maskCommand)
            case "ctrl", "control": flags.insert(.maskControl)
            case "alt", "option": flags.insert(.maskAlternate)
            case "shift": flags.insert(.maskShift)
            case "fn", "function": flags.insert(.maskSecondaryFn)
            default: break
            }
        }
    }

    private func keyCode(for key: String) -> Int? {
        HotkeyKey(configurationName: key).map { Int($0.code) }
    }
}

private struct ScriptExecutionContext: Encodable {
    var configuration: UserConfiguration
    var inputText: String
}

private final class ScriptOutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var output = Data()
    private var error = Data()

    func appendOutput(_ data: Data) {
        guard !data.isEmpty else {
            return
        }
        lock.lock()
        output.append(data)
        lock.unlock()
    }

    func appendError(_ data: Data) {
        guard !data.isEmpty else {
            return
        }
        lock.lock()
        error.append(data)
        lock.unlock()
    }

    func outputData() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return output
    }

    func errorText() -> String {
        lock.lock()
        defer { lock.unlock() }
        return String(data: error, encoding: .utf8) ?? ""
    }
}

private extension GlobalHotkeyController {
    static let scriptRunner = #"""
import importlib.util
import json
import sys


class NativeWindow:
    def show(self, id, title, body, format="plainText"):
        print(json.dumps({
            "command": "window.show",
            "id": id,
            "title": title,
            "format": format,
            "body": body,
        }, ensure_ascii=False), flush=True)

    def close(self, id):
        print(json.dumps({
            "command": "window.close",
            "id": id,
        }, ensure_ascii=False), flush=True)


def main():
    if len(sys.argv) != 3:
        raise SystemExit("usage: SCRIPT FUNCTION")

    script_path = sys.argv[1]
    function_name = sys.argv[2]
    context = json.loads(sys.stdin.read() or "{}")

    spec = importlib.util.spec_from_file_location("tsmactools_user_script", script_path)
    module = importlib.util.module_from_spec(spec)
    module.config = context.get("configuration", {})
    module.input_text = context.get("inputText", "")
    module.nativewindow = NativeWindow()
    module.window = module.nativewindow

    if spec.loader is None:
        raise SystemExit(f"unable to load script: {script_path}")
    spec.loader.exec_module(module)

    function = getattr(module, function_name)
    result = function()
    if isinstance(result, dict):
        print(json.dumps(result, ensure_ascii=False), flush=True)
    elif isinstance(result, str) and result.strip():
        print(result, flush=True)
    return 0 if result is None else int(result) if isinstance(result, int) else 0


if __name__ == "__main__":
    raise SystemExit(main())
"""#
}

private extension HotkeyBinding {
    var label: String {
        id ?? mouseButton.map { "Mouse \($0 + 1)" } ?? "\(modifiers.joined(separator: "+"))+\(key)"
    }
}

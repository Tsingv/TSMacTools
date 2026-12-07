import AppKit
import Security
import IOKit
import Carbon.HIToolbox
import MacToolsCore
import QuartzCore
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

private func hotkeyRecorderEventTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let tap = Unmanaged<HotkeyRecorderEventTap>.fromOpaque(userInfo).takeUnretainedValue()
    return tap.handle(type: type, event: event) ? nil : Unmanaged.passUnretained(event)
}

private final class HotkeyRecorderEventTap {
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    var onKeyDown: ((UInt16, CGEventFlags) -> Void)?

    func install() -> Bool {
        guard tap == nil else { return true }
        let mask = CGEventMask(1) << CGEventType.keyDown.rawValue
        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        let createdTap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: hotkeyRecorderEventTapCallback,
            userInfo: userInfo
        ) ?? CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: hotkeyRecorderEventTapCallback,
            userInfo: userInfo
        )
        guard let createdTap,
              let createdSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, createdTap, 0) else {
            return false
        }
        tap = createdTap
        source = createdSource
        CFRunLoopAddSource(CFRunLoopGetMain(), createdSource, .commonModes)
        CGEvent.tapEnable(tap: createdTap, enable: true)
        return CGEvent.tapIsEnabled(tap: createdTap)
    }

    func handle(type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        }
        guard type == .keyDown else { return false }
        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        onKeyDown?(keyCode, event.flags)
        return true
    }

    func invalidate() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        source = nil
        tap = nil
        onKeyDown = nil
    }
}

@MainActor
final class SettingsWindowController: NSWindowController, NSTextFieldDelegate, NSWindowDelegate {
    private enum MutationError: LocalizedError {
        case hotkeyChangedExternally
        case hotkeyConflict(String)
        case invalidValue(String)
        case ambiguousLayout(String)

        var errorDescription: String? {
            switch self {
            case .hotkeyChangedExternally:
                L10n.tr(
                    "The hotkey list changed outside Settings. The latest file was reloaded; record the shortcut again.",
                    zh: "快捷键列表在设置外被修改。已重新加载最新配置，请重新录制快捷键。"
                )
            case let .hotkeyConflict(action):
                L10n.format(
                    "This shortcut is already assigned to %@. Press another combination or Escape to cancel.",
                    zh: "该快捷键已分配给“%@”。请按下其他组合键，或按 Escape 取消。",
                    action
                )
            case let .invalidValue(message):
                message
            case let .ambiguousLayout(viewName):
                "Settings preview has ambiguous Auto Layout in \(viewName)."
            }
        }
    }

    private enum ConfigurationField: Int {
        case switcherWidth = 100
        case switcherHeight
        case switcherMaxRows
        case switcherDisplayDelay
        case pythonPath
        case finderBundleIdentifier
        case terminalBundleIdentifier
        case ignoredApplicationNames
        case googleSourceLanguage
        case googleTargetLanguage
        case googleTargetLanguageForChinese
        case copyKeystrokeDelay
        case endpoint
        case model
        case contextWindowTokens
        case outputTokenLimit
        case requestTokenLimit
        case apiKey
        case thinkingLevel
        case googleAPIKey
        case screenshotSaveDirectory
        case recordingSaveDirectory
        case recordingFrameRate
        case recordingBitrateKbps
        case clipboardHistorySize
        case clipboardCheckInterval
        case clipboardIgnoredApps
        case clipboardIgnoredTypes
        case clipboardIgnoreRegex
    }

    private enum Page: Int, CaseIterable {
        case general
        case translation
        case hotkeys
        case scrolling
        case capture
        case clipboard
        case fans
        case tracking

        var title: String {
            switch self {
            case .general: L10n.tr("General", zh: "通用")
            case .translation: L10n.tr("Translation", zh: "翻译")
            case .hotkeys: L10n.tr("Hotkeys", zh: "快捷键")
            case .scrolling: L10n.tr("Scrolling", zh: "滚动")
            case .capture: L10n.tr("Capture", zh: "截图录屏")
            case .clipboard: L10n.tr("Clipboard", zh: "剪贴板")
            case .fans: L10n.tr("Fans", zh: "风扇")
            case .tracking: L10n.tr("Tracking", zh: "时间追踪")
            }
        }

        var fileSlug: String {
            switch self {
            case .general: "general"
            case .translation: "translation"
            case .hotkeys: "hotkeys"
            case .scrolling: "scrolling"
            case .capture: "capture"
            case .clipboard: "clipboard"
            case .fans: "fans"
            case .tracking: "tracking"
            }
        }

        var symbol: String {
            switch self {
            case .general: "gearshape"
            case .translation: "character.bubble"
            case .hotkeys: "keyboard"
            case .scrolling: "scroll"
            case .capture: "camera.viewfinder"
            case .clipboard: "list.clipboard"
            case .fans: "fan"
            case .tracking: "clock.badge.checkmark"
            }
        }
    }

    private let configurationStore: UserConfigurationStore
    private let timeTrackingController: TimeTrackingController?
    private let didSave: (UserConfiguration) -> Void
    private let didFail: (Error) -> Void
    private let hotkeyRecordingDidChange: (Bool) -> Void
    private var configuration: UserConfiguration
    private var lastKnownGoodConfiguration: UserConfiguration
    private var configURL: URL
    private var selectedPage: Page = .general
    private let contentContainer = NSView()
    private var pageButtons: [Page: NSButton] = [:]
    private var cachedPageViews: [Page: NSView] = [:]
    private var languageObserver: NSObjectProtocol?

    private let savingQueue = DispatchQueue(label: "TSMacTools.settings-save", qos: .utility)
    private var saveGeneration = 0
    private var applicationIcons: [String: NSImage] = [:]
    private var applicationURLs: [String: URL?] = [:]
    private var providerPopup: NSPopUpButton?
    private var modelPopup: NSPopUpButton?
    private var thinkingLevelPopup: NSPopUpButton?
    private var modelsStatusLabel: NSTextField?
    private weak var modelsRefreshButton: NSButton?
    private var modelLimitsLabel: NSTextField?
    private var llmModels: [LLMModelDescriptor] = []
    private var modelsFetchGeneration = 0
    private var isRefreshingModels = false

    private var presetPopup: NSPopUpButton?
    private var presetSummary: NSTextField?
    private var stepSlider: NSSlider?
    private var speedSlider: NSSlider?
    private var durationSlider: NSSlider?
    private var accelerationSlider: NSSlider?
    private var deadZoneSlider: NSSlider?
    private var stepValue: NSTextField?
    private var speedValue: NSTextField?
    private var durationValue: NSTextField?
    private var accelerationValue: NSTextField?
    private var deadZoneValue: NSTextField?
    private var pendingTuningChanges: [Int: Double] = [:]
    private struct RowSpec {
        let title: String
        let hint: String?
        let control: NSView?
        let hintLabel: ((NSTextField) -> Void)?
    }

    private struct ConditionalRow {
        let condition: (UserConfiguration) -> Bool
        let setHidden: (Bool) -> Void
    }

    private var conditionalRows: [Page: [ConditionalRow]] = [:]
    private var reconciliationScheduled = false
    private weak var activeHotkeyRecorder: HotkeyRecorderButton?
    private weak var hotkeyTableView: NSTableView?
    private weak var hotkeyCountLabel: NSTextField?
    private var isHotkeyRecordingActive = false
    private var pendingHotkeyFocusID: String?
    private static let hotkeyColumnSpacing: CGFloat = 10
    private static let hotkeyRowInsets = NSEdgeInsets(top: 4, left: 12, bottom: 4, right: 12)
    private static let tuningSaveDelay: TimeInterval = 0.12
    private static let reconciliationDelay: TimeInterval = 0.05

    init(
        configuration: UserConfiguration,
        configURL: URL,
        configurationStore: UserConfigurationStore,
        timeTrackingController: TimeTrackingController? = nil,
        hotkeyRecordingDidChange: @escaping (Bool) -> Void = { _ in },
        didSave: @escaping (UserConfiguration) -> Void,
        didFail: @escaping (Error) -> Void
    ) {
        self.configuration = configuration
        self.lastKnownGoodConfiguration = configuration
        self.configURL = configURL
        self.configurationStore = configurationStore
        self.timeTrackingController = timeTrackingController
        self.hotkeyRecordingDidChange = hotkeyRecordingDidChange
        self.didSave = didSave
        self.didFail = didFail

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 650),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = L10n.tr("TSMacTools Settings", zh: "TSMacTools 设置")
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 760, height: 540)
        window.setContentSize(NSSize(width: 760, height: 650))
        window.center()
        super.init(window: window)
        window.delegate = self
        buildWindow()
        languageObserver = NotificationCenter.default.addObserver(
            forName: .macToolsLanguageDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.applyLanguageChange()
            }
        }
    }

    private func applyLanguageChange() {
        window?.title = L10n.tr("TSMacTools Settings", zh: "TSMacTools 设置")
        for (page, button) in pageButtons {
            (button as? SettingsPageButton)?.updateTitle(page.title)
            button.toolTip = page.title
        }
        fanRuntime?.refreshLocalizedStrings()
        fanLivePanel?.refreshLocalizedStrings()
        contentContainer.subviews.forEach { $0.removeFromSuperview() }
        cachedPageViews.removeAll()
        conditionalRows.removeAll()
        showPage(selectedPage, animated: false)
    }

    required init?(coder: NSCoder) {
        nil
    }

    /// True while the window is on screen or minimized to the Dock.
    var isPresented: Bool { window?.isVisible == true || window?.isMiniaturized == true }

    func present(configuration: UserConfiguration, configURL: URL) {
        refresh(configuration: configuration, configURL: configURL)
        bringToFront()
    }

    func presentTracking(configuration: UserConfiguration, configURL: URL) {
        selectedPage = .tracking
        refresh(configuration: configuration, configURL: configURL)
        bringToFront()
    }

    /// Brings an already open window forward without reloading configuration or rebuilding pages.
    func bringToFront() {
        NSApp.setActivationPolicy(.regular)
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        updateFanVisibility()
    }

    func refresh(configuration: UserConfiguration, configURL: URL) {
        endActiveHotkeyRecording()
        NSObject.cancelPreviousPerformRequests(
            withTarget: self,
            selector: #selector(persistPendingTuning),
            object: nil
        )
        // Queue unsaved slider moves before the page is rebuilt; the FIFO save queue applies
        // them after the reload instead of silently dropping them.
        persistPendingTuning()
        NSObject.cancelPreviousPerformRequests(
            withTarget: self,
            selector: #selector(reconcileVisiblePageWhenIdle),
            object: nil
        )
        reconciliationScheduled = false
        self.configuration = configuration
        lastKnownGoodConfiguration = configuration
        self.configURL = configURL
        contentContainer.subviews.forEach { $0.removeFromSuperview() }
        cachedPageViews.removeAll()
        conditionalRows.removeAll()
        showPage(selectedPage, animated: false)
    }

    private func buildWindow() {
        guard let root = window?.contentView else { return }

        let pageBar = NSStackView()
        pageBar.orientation = .horizontal
        pageBar.alignment = .centerY
        pageBar.distribution = .fillEqually
        pageBar.spacing = 6
        pageBar.edgeInsets = NSEdgeInsets(top: 8, left: 32, bottom: 6, right: 32)
        pageBar.translatesAutoresizingMaskIntoConstraints = false

        for page in Page.allCases {
            let button = SettingsPageButton(
                title: page.title,
                symbol: page.symbol,
                target: self,
                action: #selector(selectPage(_:))
            )
            button.tag = page.rawValue
            button.toolTip = page.title
            button.translatesAutoresizingMaskIntoConstraints = false
            button.heightAnchor.constraint(equalToConstant: 54).isActive = true
            pageBar.addArrangedSubview(button)
            pageButtons[page] = button
        }

        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(pageBar)
        root.addSubview(separator)
        root.addSubview(contentContainer)

        NSLayoutConstraint.activate([
            pageBar.topAnchor.constraint(equalTo: root.topAnchor),
            pageBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            pageBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            pageBar.heightAnchor.constraint(equalToConstant: 68),
            separator.topAnchor.constraint(equalTo: pageBar.bottomAnchor),
            separator.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            separator.heightAnchor.constraint(equalToConstant: 1),
            contentContainer.topAnchor.constraint(equalTo: separator.bottomAnchor),
            contentContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            contentContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            contentContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])
        showPage(.general)
    }

    @objc private func selectPage(_ sender: NSButton) {
        guard let page = Page(rawValue: sender.tag) else { return }
        showPage(page)
    }

    private func showPage(_ page: Page, rebuild: Bool = false, animated: Bool = true) {
        endActiveHotkeyRecording()
        let previousPage = selectedPage
        selectedPage = page
        defer { updateFanVisibility() }
        for (candidate, button) in pageButtons {
            let isSelected = candidate == page
            button.state = .off
            (button as? SettingsPageButton)?.isPageSelected = isSelected
        }
        if rebuild {
            cachedPageViews[page]?.removeFromSuperview()
            cachedPageViews[page] = nil
        }
        let pageView = cachedPageViews[page] ?? makePage(page)
        cachedPageViews[page] = pageView
        applyConditionalVisibility(for: page)
        if contentContainer.subviews.first === pageView { return }

        let previousView = contentContainer.subviews.first
        previousView?.removeFromSuperview()
        pageView.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.addSubview(pageView)
        NSLayoutConstraint.activate([
            pageView.topAnchor.constraint(equalTo: contentContainer.topAnchor),
            pageView.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            pageView.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            pageView.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor)
        ])
        guard animated, previousPage != page, window?.isVisible == true else {
            pageView.alphaValue = 1
            return
        }
        pageView.alphaValue = 0
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.16
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            pageView.animator().alphaValue = 1
        }
    }

    private func applyConditionalVisibility(for page: Page) {
        guard let entries = conditionalRows[page] else { return }
        for entry in entries {
            entry.setHidden(!entry.condition(configuration))
        }
    }

    private func languagePicker(_ value: String, field: ConfigurationField) -> NSPopUpButton {
        let popup = NSPopUpButton()
        let values = ["auto", "en", "zh-CN", "zh-TW", "ja", "ko", "fr", "de", "es", "it", "pt", "ru", "ar", "hi"]
        popup.addItems(withTitles: values.contains(value) ? values : values + [value])
        popup.selectItem(withTitle: value)
        popup.tag = field.rawValue
        popup.target = self; popup.action = #selector(languageChanged(_:))
        return popup
    }
    @objc private func languageChanged(_ sender: NSPopUpButton) {
        let value = sender.titleOfSelectedItem ?? "auto"
        persist { latest in
            switch ConfigurationField(rawValue: sender.tag) {
            case .googleSourceLanguage: latest.translation.googleSourceLanguage = value
            case .googleTargetLanguage: latest.translation.googleTargetLanguage = value
            case .googleTargetLanguageForChinese: latest.translation.googleTargetLanguageForChinese = value
            default: break
            }
        }
    }
    private func filePicker(_ value: String, field: ConfigurationField) -> NSButton {
        let button = NSButton(title: value, target: self, action: #selector(chooseConfigurationFile(_:)))
        button.tag = field.rawValue
        button.bezelStyle = .rounded
        button.imagePosition = .imageLeading
        button.imageScaling = .scaleProportionallyDown
        button.lineBreakMode = .byTruncatingMiddle
        button.widthAnchor.constraint(equalToConstant: 240).isActive = true
        updateFilePickerTitle(button, value: value, field: field)
        return button
    }

    /// Application fields persist a bundle ID but display the application's name and icon.
    private func updateFilePickerTitle(_ button: NSButton, value: String, field: ConfigurationField?) {
        if field == .pythonPath {
            button.title = value
            button.image = nil
        } else if let url = applicationURL(bundleIdentifier: value) {
            button.title = url.deletingPathExtension().lastPathComponent
            let icon = applicationIcon(at: url).copy() as? NSImage
            icon?.size = NSSize(width: 16, height: 16)
            button.image = icon
        } else {
            button.title = value
            button.image = NSImage(systemSymbolName: "questionmark.app", accessibilityDescription: nil)
        }
        button.toolTip = value
    }

    @objc private func chooseConfigurationFile(_ sender: NSButton) {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        let field = ConfigurationField(rawValue: sender.tag)
        if field != .pythonPath {
            panel.allowedContentTypes = [.applicationBundle]
            panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        }
        panel.beginSheetModal(for: window) { [weak self, weak sender] response in
            guard let self, response == .OK, let url = panel.url else { return }
            let bundleIdentifier = Bundle(url: url)?.bundleIdentifier
            let value = field == .pythonPath ? url.path : bundleIdentifier
            guard let value else { return }
            if let bundleIdentifier { self.applicationURLs[bundleIdentifier] = .some(url) }
            let result = self.persist { latest in
                switch field {
                case .pythonPath: latest.scripting.pythonPath = value
                case .finderBundleIdentifier: latest.application.finderBundleIdentifier = value
                case .terminalBundleIdentifier: latest.application.terminalBundleIdentifier = value
                default: break
                }
            }
            if case .success = result, let sender { self.updateFilePickerTitle(sender, value: value, field: field) }
        }
    }

    private var fanEditorCount = 0
    var fanRuntime: FanRuntime?
    private var fanLivePanel: FanRuntime?
    private func fanRuleCard(_ editor: FanCurveEditor) -> NSView {
        let card = SettingsCardView(cornerRadius: 10)
        card.addSubview(editor)
        NSLayoutConstraint.activate([
            editor.topAnchor.constraint(equalTo: card.topAnchor, constant: 6),
            editor.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 6),
            editor.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -10),
            editor.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -6)
        ])
        return card
    }

    private func makeFansPage() -> NSView {
        fanEditorCount = configuration.fans.rules.count
        let stack = pageStack()
        let live = fanRuntime ?? fanLivePanel ?? FanRuntime()
        live.onEnabledChange = { [weak self] value in self?.persist { $0.fans.enabled = value } }
        fanLivePanel = live
        stack.addArrangedSubview(live.monitoringView)
        var editors: [FanCurveEditor] = []
        for rule in configuration.fans.rules {
            let editor = FanCurveEditor(rule: rule)
            editors.append(editor)
            var expected = rule
            editor.onDelete = { [weak self] in
                self?.persist { latest in
                    guard let index = latest.fans.rules.firstIndex(where: { $0.id == expected.id && $0 == expected }) else {
                        throw MutationError.invalidValue(L10n.tr("Rule changed externally; reopen Fans.", zh: "规则已在外部修改，请重新打开“风扇”页面。"))
                    }
                    latest.fans.rules.remove(at: index)
                }
            }
            editor.onChange = { [weak self] changed in
                self?.persist { latest in
                    guard let index = latest.fans.rules.firstIndex(where: { $0.id == expected.id && $0 == expected }), changed.fan == expected.fan else {
                        throw MutationError.invalidValue(L10n.tr("Rule changed externally; reopen Fans.", zh: "规则已在外部修改，请重新打开“风扇”页面。"))
                    }
                    latest.fans.rules[index] = changed
                }
                expected = changed
            }
            stack.addArrangedSubview(fanRuleCard(editor))
        }
        let chooser = NSPopUpButton()
        chooser.setAccessibilityLabel(L10n.tr("Fan for new rule", zh: "新规则的风扇"))
        let add = NSButton(title: L10n.tr("Add rule", zh: "添加规则"), target: nil, action: nil)
        let creation = FanRuleCreationAction { [weak self, weak chooser] in
            guard let self, let id = chooser?.selectedItem?.representedObject as? Int else { return }
            let detected = Set(live.detectedFanIDs)
            self.persist { latest in
                guard detected.contains(id), !latest.fans.rules.contains(where: { $0.fan == id }) else {
                    throw MutationError.invalidValue(L10n.tr("Fan unavailable or already assigned. Choose an unassigned detected fan.", zh: "风扇不可用或已分配规则，请选择一个未分配的已检测风扇。"))
                }
                latest.fans.rules.append(FanRule(fan: id))
            }
        }
        add.target = creation; add.action = #selector(FanRuleCreationAction.invoke)
        // Retain the action for exactly as long as its button.
        objc_setAssociatedObject(add, &fanCreationActionKey, creation, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        // The runtime outlives this page, so its snapshot callback holds the page's views weakly.
        let editorRefs = editors.map(WeakReference.init)
        let refresh: (FanSnapshot?) -> Void = { [weak self, weak chooser, weak add] snapshot in
            guard let chooser, let add else { return }
            editorRefs.forEach { $0.value?.update(snapshot: snapshot) }
            let selection = chooser.selectedItem?.representedObject as? Int
            chooser.removeAllItems()
            let assigned = Set(self?.configuration.fans.rules.map(\.fan) ?? [])
            for fan in snapshot?.fans ?? [] where !assigned.contains(fan.id) {
                chooser.addItem(withTitle: fan.name.map { "\($0) (\(fan.id))" } ?? L10n.format("Fan %d", zh: "风扇 %d", fan.id))
                chooser.lastItem?.representedObject = fan.id
            }
            if let selection, let item = chooser.itemArray.first(where: { ($0.representedObject as? Int) == selection }) { chooser.select(item) }
            add.isEnabled = chooser.numberOfItems > 0
            chooser.isEnabled = add.isEnabled
            if !add.isEnabled {
                chooser.addItem(withTitle: snapshot?.fans.isEmpty == false
                    ? L10n.tr("No unassigned detected fans", zh: "没有未分配的已检测风扇")
                    : L10n.tr("Waiting for fans…", zh: "正在检测风扇…"))
            }
        }
        live.onSnapshot = refresh
        live.apply(configuration.fans)
        live.refreshEditors()
        if chooser.numberOfItems == 0 {
            chooser.addItem(withTitle: L10n.tr("Waiting for fans…", zh: "正在检测风扇…"))
            chooser.isEnabled = false
            add.isEnabled = false
        }
        chooser.controlSize = .small; chooser.font = .systemFont(ofSize: NSFont.systemFontSize(for: .small))
        add.controlSize = .small; add.font = chooser.font; add.bezelStyle = .rounded
        stack.addArrangedSubview(NSStackView(views: [chooser, add]))
        if !configuration.fans.duplicateFanIDs.isEmpty {
            stack.addArrangedSubview(note(L10n.format(
                "Duplicate fan assignments: %@. Control is suspended. Delete duplicate rules so each fan has one rule, including disabled rules.",
                zh: "检测到重复的风扇规则分配：%@。控制已暂停，请删除重复规则（包括已禁用的规则），确保每个风扇只有一条规则。",
                String(describing: configuration.fans.duplicateFanIDs)
            )))
        }
        stack.addArrangedSubview(note(L10n.tr(
            "Choose an unassigned detected fan before creating a rule. Its fan is fixed; its sensor and curve remain editable. Delete a rule to release its assignment.",
            zh: "创建规则前请先选择一个未分配的已检测风扇。风扇绑定后固定不变，传感器与曲线可随时调整；删除规则即可释放绑定。"
        )))
        return scrollable(stack)
    }

    private func makePage(_ page: Page) -> NSView {
        switch page {
        case .general: makeGeneralPage()
        case .translation: makeTranslationPage()
        case .hotkeys: makeHotkeysPage()
        case .scrolling: makeScrollingPage()
        case .capture: makeCapturePage()
        case .clipboard: makeClipboardPage()
        case .fans: makeFansPage()
        case .tracking: makeTrackingPage()
        }
    }

    private func makeTrackingPage() -> NSView {
        let controller = timeTrackingController ?? TimeTrackingController(inMemory: true)
        let rootView = TimeTrackingSettingsView()
            .environment(controller)
            .modelContainer(controller.container)
        let hostingView = NSHostingView(rootView: rootView)
        hostingView.sizingOptions = []
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        return hostingView
    }

    private func updateFanVisibility() {
        (fanRuntime ?? fanLivePanel)?.setMonitoringVisible(selectedPage == .fans && window?.isVisible == true && window?.isMiniaturized != true && window?.occlusionState.contains(.visible) == true)
    }
    func windowDidChangeOcclusionState(_ notification: Notification) { updateFanVisibility() }
    func windowDidMiniaturize(_ notification: Notification) { updateFanVisibility() }
    func windowDidDeminiaturize(_ notification: Notification) { updateFanVisibility() }

    func windowWillClose(_ notification: Notification) {
        (fanRuntime ?? fanLivePanel)?.setMonitoringVisible(false)
        // Detach the closed page's editors; reopening rebuilds the page and reattaches.
        (fanRuntime ?? fanLivePanel)?.onSnapshot = nil
        if timeTrackingController?.isDashboardPresented != true {
            NSApp.setActivationPolicy(.accessory)
        }
        endActiveHotkeyRecording()
    }

    func windowDidResignKey(_ notification: Notification) {
        endActiveHotkeyRecording()
    }

    private func beginHotkeyRecording(_ recorder: HotkeyRecorderButton) {
        if let previous = activeHotkeyRecorder, previous !== recorder {
            activeHotkeyRecorder = nil
            previous.cancelRecording()
        }
        activeHotkeyRecorder = recorder
        setHotkeyRecordingActive(true)
    }

    private func endHotkeyRecording(_ recorder: HotkeyRecorderButton) {
        guard activeHotkeyRecorder === recorder else { return }
        activeHotkeyRecorder = nil
        setHotkeyRecordingActive(false)
    }

    private func endActiveHotkeyRecording() {
        let recorder = activeHotkeyRecorder
        activeHotkeyRecorder = nil
        recorder?.cancelRecording()
        setHotkeyRecordingActive(false)
    }

    private func setHotkeyRecordingActive(_ active: Bool) {
        guard isHotkeyRecordingActive != active else { return }
        isHotkeyRecordingActive = active
        hotkeyRecordingDidChange(active)
    }

    private func makeGeneralPage() -> NSView {
        let stack = pageStack()
        var deps: [ConditionalRow] = []

        let switcherOn: (UserConfiguration) -> Bool = { $0.windowSwitcher.enabled }

        let appLanguagePopup = NSPopUpButton()
        for option in AppLanguagePreference.allCases {
            appLanguagePopup.addItem(withTitle: option.displayName)
            appLanguagePopup.lastItem?.representedObject = option.rawValue
        }
        if let idx = AppLanguagePreference.allCases.firstIndex(of: configuration.application.language) {
            appLanguagePopup.selectItem(at: idx)
        }
        appLanguagePopup.target = self
        appLanguagePopup.action = #selector(appLanguageChanged(_:))
        appLanguagePopup.widthAnchor.constraint(equalToConstant: 170).isActive = true

        stack.addArrangedSubview(section(header: L10n.tr("Language", zh: "语言"), rows: [
            (formRow(title: L10n.tr("Display language", zh: "界面语言"),
                     hint: L10n.tr("Switches immediately across menus, settings, and overlays.", zh: "立即应用于菜单、设置窗口及各类面板。"),
                     control: appLanguagePopup), nil)
        ], into: &deps))

        let openConfig = NSButton(title: L10n.tr("Open…", zh: "打开…"), target: self, action: #selector(openConfigFile))
        openConfig.bezelStyle = .rounded
        openConfig.controlSize = .small

        stack.addArrangedSubview(section(header: L10n.tr("Window switching", zh: "窗口切换"), rows: [
            (formRow(title: L10n.tr("Enable Command-Tab window switcher", zh: "启用 Command-Tab 窗口切换器"),
                     control: boolSwitch(tag: 1, on: configuration.windowSwitcher.enabled)), nil),
            (formRow(title: L10n.tr("Follow the focused screen", zh: "跟随当前聚焦屏幕"),
                     hint: L10n.tr("Centers the overlay on the display of the focused window.", zh: "在当前聚焦窗口所在的显示器上居中显示切换面板。"),
                     control: boolSwitch(tag: 4, on: configuration.windowSwitcher.followFocusedScreen)), switcherOn),
            (formRow(title: L10n.tr("Restore previous app when empty", zh: "无窗口时恢复上一个应用"),
                     hint: L10n.tr("Returns to the last application once the frontmost one has no usable windows.", zh: "当前应用没有可用窗口时自动返回上一个应用。"),
                     control: boolSwitch(tag: 6, on: configuration.windowSwitcher.restorePreviousApplicationWhenNoWindows)), switcherOn),
            (formRow(title: L10n.tr("Overlay delay", zh: "面板显示延迟"),
                     hint: L10n.tr("Seconds before the overlay appears (0…2).", zh: "面板出现前的等待秒数（0…2）。"),
                     control: editableField(String(format: "%.2f", configuration.windowSwitcher.displayDelay), field: .switcherDisplayDelay, width: 90)), switcherOn),
            (formRow(title: L10n.tr("Overlay width", zh: "面板宽度"),
                     hint: L10n.tr("Points (320–1600).", zh: "单位 pt（320–1600）。"),
                     control: editableField(String(configuration.windowSwitcher.width), field: .switcherWidth, width: 90)), switcherOn),
            (formRow(title: L10n.tr("Overlay height", zh: "面板高度"),
                     hint: L10n.tr("Points (120–1200).", zh: "单位 pt（120–1200）。"),
                     control: editableField(String(configuration.windowSwitcher.height), field: .switcherHeight, width: 90)), switcherOn),
            (formRow(title: L10n.tr("Maximum visible rows", zh: "最大可见行数"),
                     hint: L10n.tr("Rows before the list scrolls (1–50).", zh: "列表开始滚动前的行数（1–50）。"),
                     control: editableField(String(configuration.windowSwitcher.maxVisibleRows), field: .switcherMaxRows, width: 90)), switcherOn),
            (formRow(title: L10n.tr("Ignored applications", zh: "忽略的应用"),
                     hint: L10n.tr("Comma-separated names omitted from the candidate list.", zh: "以逗号分隔的应用名称，将从候选列表中排除。"),
                     control: editableField(configuration.application.ignoredWindowApplicationNames.joined(separator: ", "), field: .ignoredApplicationNames, width: 320)), switcherOn)
        ], into: &deps))

        stack.addArrangedSubview(section(header: L10n.tr("Diagnostics", zh: "诊断"), rows: [
            (formRow(title: L10n.tr("Timing and event diagnostics", zh: "计时与事件诊断日志"),
                     hint: L10n.tr("Writes compact hotkey and window timing logs.", zh: "输出精简的快捷键与窗口切换计时日志。"),
                     control: boolSwitch(tag: 3, on: configuration.windowSwitcher.debug)), nil)
        ], into: &deps))

        stack.addArrangedSubview(section(header: L10n.tr("Advanced", zh: "高级"), rows: [
            (formRow(title: L10n.tr("Configuration file", zh: "配置文件"),
                     hint: L10n.tr("Prompts, native windows, and switcher strategies are JSONC-only.", zh: "提示词、原生窗口参数与切换策略仅在 JSONC 中配置。"),
                     control: openConfig), nil)
        ], into: &deps))

        stack.addArrangedSubview(note(L10n.tr(
            "Accessibility permission is shared by window, hotkey, and mouse automation. TSMacTools never enables a disabled event tap after permission is revoked.",
            zh: "辅助功能权限由窗口管理、快捷键和鼠标自动化共享。权限被撤销后，TSMacTools 不会擅自重新启用已禁用的事件监听。"
        )))
        conditionalRows[.general] = deps
        return scrollable(stack)
    }

    @objc private func appLanguageChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              let preference = AppLanguagePreference(rawValue: raw) else { return }
        persist { $0.application.language = preference }
        L10n.setPreference(preference)
    }

    private func makeTranslationPage() -> NSView {
        let stack = pageStack()
        var deps: [ConditionalRow] = []
        let translationOn: (UserConfiguration) -> Bool = { $0.translation.enabled }
        func translationProviders(_ names: [String]) -> (UserConfiguration) -> Bool {
            { $0.translation.enabled && names.contains($0.translation.provider) }
        }

        let provider = NSPopUpButton()
        provider.addItems(withTitles: ["Google Web", "Google Cloud", "LLM"])
        provider.selectItem(at: ["google_web", "google", "llm"].firstIndex(of: configuration.translation.provider) ?? 0)
        provider.target = self
        provider.action = #selector(providerChanged(_:))
        provider.widthAnchor.constraint(equalToConstant: 170).isActive = true
        providerPopup = provider

        stack.addArrangedSubview(section(header: L10n.tr("Translation", zh: "翻译"), rows: [
            (formRow(title: L10n.tr("Enable selected-text translation", zh: "启用划词翻译"),
                     control: boolSwitch(tag: 2, on: configuration.translation.enabled)), nil),
            (formRow(title: L10n.tr("Provider", zh: "翻译服务商"),
                     hint: L10n.tr("Selects the translation backend.", zh: "选择翻译后端服务。"),
                     control: provider), translationOn),
            (formRow(title: "Base URL",
                     hint: L10n.tr("Roots get /v1/chat/completions; full URLs are kept.", zh: "根地址会自动补全 /v1/chat/completions，完整 URL 会原样保留。"),
                     control: editableField(TranslationEndpoint.baseURL(configuration.translation.endpoint), field: .endpoint, width: 320)), translationProviders(["llm"])),
            (formRow(title: L10n.tr("LLM model", zh: "LLM 模型"),
                     hint: L10n.tr("Listed from /v1/models at the Base URL.", zh: "从 Base URL 的 /v1/models 获取模型列表。"),
                     control: makeModelPicker()), translationProviders(["llm"])),
            (formRow(title: L10n.tr("Thinking level", zh: "思考深度"),
                     hint: L10n.tr("reasoning.effort values advertised by the selected model.", zh: "所选模型支持的 reasoning.effort 等级。"),
                     control: makeThinkingLevelPicker()), translationProviders(["llm"])),
            (formRow(title: L10n.tr("Model catalog", zh: "模型目录"),
                     hint: L10n.tr("Refresh after changing Base URL or API key.", zh: "修改 Base URL 或 API Key 后请刷新。"),
                     control: makeModelsRefreshControl()), translationProviders(["llm"])),
            (formRow(title: L10n.tr("Model limits", zh: "模型 Token 限制"),
                     hint: L10n.tr("Read from /v1/models; not editable.", zh: "从 /v1/models 读取，不可手动编辑。"),
                     control: makeModelLimitsLabel()), translationProviders(["llm"])),
            (formRow(title: L10n.tr("LLM API key", zh: "LLM API Key"),
                     hint: L10n.tr("Stored in your local JSONC file and masked here.", zh: "保存在本地 JSONC 文件中，此处以掩码显示。"),
                     control: editableField(configuration.translation.apiKey, field: .apiKey, width: 320, secure: true)), translationProviders(["llm"])),
            (formRow(title: L10n.tr("Google API key", zh: "Google API Key"),
                     hint: L10n.tr("Required only by the Google Cloud provider.", zh: "仅在使用 Google Cloud 服务商时需要。"),
                     control: editableField(configuration.translation.googleApiKey, field: .googleAPIKey, width: 320, secure: true)), translationProviders(["google"])),
            (formRow(title: L10n.tr("Source language", zh: "源语言"),
                     hint: L10n.tr("Use auto for detection.", zh: "选择 auto 自动检测语言。"),
                     control: languagePicker(configuration.translation.googleSourceLanguage, field: .googleSourceLanguage)), translationProviders(["google_web", "google"])),
            (formRow(title: L10n.tr("Target language", zh: "目标语言"),
                     hint: L10n.tr("Used when the selection is not Chinese.", zh: "选中文本为非中文时的目标语言。"),
                     control: languagePicker(configuration.translation.googleTargetLanguage, field: .googleTargetLanguage)), translationProviders(["google_web", "google"])),
            (formRow(title: L10n.tr("Chinese target language", zh: "中文目标语言"),
                     hint: L10n.tr("Used when the selection is Chinese.", zh: "选中文本为中文时的目标语言。"),
                     control: languagePicker(configuration.translation.googleTargetLanguageForChinese, field: .googleTargetLanguageForChinese)), translationProviders(["google_web", "google"])),
            (formRow(title: L10n.tr("Join PDF hard-wrapped lines", zh: "合并 PDF 硬换行"),
                     hint: L10n.tr("Keeps paragraphs and structural lines intact.", zh: "自动拼接断行，同时保留空行段落与列表结构。"),
                     control: boolSwitch(tag: 5, on: configuration.translation.normalizePDFLineBreaks)), translationOn),
            (formRow(title: L10n.tr("Copy delay", zh: "复制等待延迟"),
                     hint: L10n.tr("Seconds to wait for the selected text.", zh: "等待选中文本复制到剪贴板的秒数。"),
                     control: editableField(String(format: "%.2f", configuration.translation.copyKeystrokeDelay), field: .copyKeystrokeDelay, width: 90)), translationOn)
        ], into: &deps))

        stack.addArrangedSubview(note(L10n.tr(
            "Provider endpoints other than the LLM Base URL, and prompts, remain JSONC-only.",
            zh: "除 LLM Base URL 外的其他服务商端点以及提示词模板仍仅在 JSONC 文件中配置。"
        )))
        conditionalRows[.translation] = deps
        return scrollable(stack)
    }

    private func makeHotkeysPage() -> NSView {
        let stack = pageStack()
        var deps: [ConditionalRow] = []
        let focusID = pendingHotkeyFocusID
        pendingHotkeyFocusID = nil

        let toolbar = NSStackView()
        toolbar.orientation = .horizontal
        toolbar.alignment = .centerY
        toolbar.spacing = 10
        let countLabel = NSTextField(labelWithString: L10n.format("%d bindings", zh: "共 %d 条快捷键", configuration.hotkeys.count))
        countLabel.font = .systemFont(ofSize: 12, weight: .medium)
        countLabel.textColor = .secondaryLabelColor
        hotkeyCountLabel = countLabel
        let toolbarSpacer = NSView()
        toolbarSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let add = NSButton(title: L10n.tr("Add", zh: "添加"), target: self, action: #selector(addHotkey))
        add.bezelStyle = .rounded
        add.controlSize = .small
        add.image = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)
        add.imagePosition = .imageLeading
        toolbar.addArrangedSubview(countLabel)
        toolbar.addArrangedSubview(toolbarSpacer)
        toolbar.addArrangedSubview(add)
        stack.addArrangedSubview(toolbar)

        let list = SettingsCardView(cornerRadius: 10)
        // The binding table is the page's only scroller and absorbs all vertical slack.
        list.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .vertical)
        list.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

        // Header and cells share insets, spacing, and fixed column widths; Target is the
        // single flexible column in both, so header titles stay over their cells.
        let header = NSStackView()
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = Self.hotkeyColumnSpacing
        header.edgeInsets = Self.hotkeyRowInsets
        header.distribution = .fill
        let iconHeader = NSTextField(labelWithString: "")
        iconHeader.widthAnchor.constraint(equalToConstant: 38).isActive = true
        let triggerHeader = compactColumnHeader(L10n.tr("Trigger", zh: "触发键"), width: 120)
        let actionHeader = compactColumnHeader(L10n.tr("Action", zh: "动作"), width: 160)
        let targetHeader = compactColumnHeader(L10n.tr("Target", zh: "目标"), width: nil)
        let deleteHeader = NSTextField(labelWithString: "")
        deleteHeader.widthAnchor.constraint(equalToConstant: 28).isActive = true
        [iconHeader, triggerHeader, actionHeader, targetHeader, deleteHeader].forEach(header.addArrangedSubview)
        header.translatesAutoresizingMaskIntoConstraints = false
        list.addSubview(header)

        let table = NSTableView()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("HotkeyBinding"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.headerView = nil
        table.delegate = self
        table.dataSource = self
        table.rowHeight = 48
        table.intercellSpacing = .zero
        table.selectionHighlightStyle = .none
        table.allowsEmptySelection = true
        table.allowsMultipleSelection = false
        table.backgroundColor = .clear
        table.focusRingType = .none
        table.gridStyleMask = []
        // Plain style removes the automatic inset so cells line up with the column header.
        table.style = .plain
        let viewport = NSScrollView()
        viewport.hasVerticalScroller = true
        viewport.autohidesScrollers = true
        viewport.drawsBackground = false
        viewport.documentView = table
        viewport.translatesAutoresizingMaskIntoConstraints = false
        list.addSubview(viewport)
        hotkeyTableView = table

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: list.topAnchor),
            header.leadingAnchor.constraint(equalTo: list.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: list.trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: 28),
            viewport.topAnchor.constraint(equalTo: header.bottomAnchor),
            viewport.leadingAnchor.constraint(equalTo: list.leadingAnchor),
            viewport.trailingAnchor.constraint(equalTo: list.trailingAnchor),
            viewport.bottomAnchor.constraint(equalTo: list.bottomAnchor),
            viewport.heightAnchor.constraint(greaterThanOrEqualToConstant: 96)
        ])
        stack.addArrangedSubview(list)

        stack.addArrangedSubview(section(header: L10n.tr("Scripting & applications", zh: "脚本与应用"), rows: [
            (formRow(title: L10n.tr("Python executable", zh: "Python 可执行文件"),
                     hint: L10n.tr("Runs script-backed hotkey actions.", zh: "用于执行基于脚本的快捷键动作。"),
                     control: filePicker(configuration.scripting.pythonPath, field: .pythonPath)), nil),
            (formRow(title: "Finder",
                     hint: L10n.tr("Application used by Toggle Finder.", zh: "“切换 Finder”动作使用的应用。"),
                     control: filePicker(configuration.application.finderBundleIdentifier, field: .finderBundleIdentifier)), nil),
            (formRow(title: "Terminal",
                     hint: L10n.tr("Application used by Toggle Terminal.", zh: "“切换 Terminal”动作使用的应用。"),
                     control: filePicker(configuration.application.terminalBundleIdentifier, field: .terminalBundleIdentifier)), nil)
        ], into: &deps))
        conditionalRows[.hotkeys] = deps

        // No page-level scroll view: the table is the single scroller and fills the height.
        fillPageWidth(stack)
        stack.setHuggingPriority(.defaultLow, for: .vertical)
        let page = NSView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        page.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: page.topAnchor),
            stack.leadingAnchor.constraint(equalTo: page.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: page.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: page.bottomAnchor)
        ])
        if let focusID {
            focusHotkeyRow(id: focusID)
        }
        return page
    }

    private func makeHotkeyTableCell(binding: HotkeyBinding, index: Int) -> NSView {
        let cell = HotkeyTableCellView()
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = Self.hotkeyColumnSpacing
        row.edgeInsets = Self.hotkeyRowInsets
        row.distribution = .fill
        row.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: cell.topAnchor),
            row.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
            row.bottomAnchor.constraint(equalTo: cell.bottomAnchor)
        ])

        row.addArrangedSubview(hotkeyIconView(for: binding.action))

        let recorder = HotkeyRecorderButton(binding: binding, allowsMouseButton: true)
        recorder.onRecordingBegan = { [weak self, weak recorder] in
            guard let self, let recorder else { return }
            self.beginHotkeyRecording(recorder)
        }
        recorder.onRecordingEnded = { [weak self, weak recorder] in
            guard let self, let recorder else { return }
            self.endHotkeyRecording(recorder)
        }
        recorder.onRecordAsync = { [weak self] modifiers, key, mouseButton, isCancelled, finish in
            guard let self, self.configuration.hotkeys.indices.contains(index) else {
                finish(.rejected(MutationError.hotkeyChangedExternally.localizedDescription)); return
            }
            let trigger: HotkeyTrigger = mouseButton.map {
                HotkeyTrigger.mouseButton($0, modifiers: modifiers)
            }
                ?? .keyboard(HotkeyShortcut(modifiers: modifiers, key: key))
            let result = self.persist(reportFailure: false, isCancelled: isCancelled, completion: { result in
                switch result {
                case .success: finish(.accepted)
                case let .failure(error): finish(.rejected(error.localizedDescription))
                }
            }) { latest in
                guard let latestIndex = self.resolveHotkeyIndex(
                    for: binding,
                    preferredIndex: index,
                    in: latest.hotkeys
                ) else { throw MutationError.hotkeyChangedExternally }
                if let conflict = latest.conflictingHotkey(for: trigger, excluding: latestIndex) {
                    throw MutationError.hotkeyConflict(self.hotkeyActionDescription(conflict.action))
                }
                latest.hotkeys[latestIndex].modifiers = modifiers
                latest.hotkeys[latestIndex].key = key
                latest.hotkeys[latestIndex].mouseButton = mouseButton
            }
            switch result {
            case .success: break
            case let .failure(error):
                finish(.rejected(error.localizedDescription))
            }
        }
        recorder.widthAnchor.constraint(equalToConstant: 120).isActive = true
        cell.recorder = recorder
        row.addArrangedSubview(recorder)

        let actionPopup = NSPopUpButton()
        for kind in editableHotkeyActionKinds {
            let item = NSMenuItem(title: hotkeyActionTitle(kind), action: nil, keyEquivalent: "")
            item.representedObject = kind.rawValue
            actionPopup.menu?.addItem(item)
        }
        actionPopup.selectItem(withTitle: hotkeyActionTitle(binding.action.kind))
        actionPopup.tag = index
        actionPopup.target = self
        actionPopup.action = #selector(hotkeyActionChanged(_:))
        actionPopup.controlSize = .small
        actionPopup.widthAnchor.constraint(equalToConstant: 160).isActive = true
        row.addArrangedSubview(actionPopup)

        let target = hotkeyTargetControl(for: binding, index: index)
        target.setContentHuggingPriority(.defaultLow, for: .horizontal)
        target.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        row.addArrangedSubview(target)

        let delete = NSButton(
            image: NSImage(systemSymbolName: "trash", accessibilityDescription: L10n.tr("Delete hotkey", zh: "删除快捷键")) ?? NSImage(),
            target: self,
            action: #selector(deleteHotkey(_:))
        )
        delete.tag = index
        delete.isBordered = false
        delete.contentTintColor = .secondaryLabelColor
        delete.toolTip = L10n.tr("Delete this binding", zh: "删除此快捷键")
        delete.widthAnchor.constraint(equalToConstant: 28).isActive = true
        delete.heightAnchor.constraint(equalToConstant: 28).isActive = true
        row.addArrangedSubview(delete)
        return cell
    }

    private func reloadHotkeyTable(focusID: String? = nil) {
        hotkeyCountLabel?.stringValue = L10n.format("%d bindings", zh: "共 %d 条快捷键", configuration.hotkeys.count)
        hotkeyTableView?.reloadData()
        if let focusID { focusHotkeyRow(id: focusID) }
    }

    /// Replaces one row's cell when only that binding changed; index shifts need a full reload.
    private func reloadHotkeyRow(_ index: Int) {
        guard let table = hotkeyTableView, table.numberOfRows == configuration.hotkeys.count,
              index < table.numberOfRows else {
            reloadHotkeyTable(); return
        }
        table.reloadData(forRowIndexes: IndexSet(integer: index), columnIndexes: IndexSet(integer: 0))
    }

    private func focusHotkeyRow(id: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let table = self.hotkeyTableView,
                  let index = self.configuration.hotkeys.firstIndex(where: { $0.id == id }) else { return }
            self.contentContainer.layoutSubtreeIfNeeded()
            let rowRect = table.rect(ofRow: index).insetBy(dx: -10, dy: -8)
            _ = table.scrollToVisible(rowRect)
            table.layoutSubtreeIfNeeded()
            let cell = table.view(atColumn: 0, row: index, makeIfNecessary: true) as? HotkeyTableCellView
            cell?.recorder?.startRecording()
        }
    }

    private var editableHotkeyActionKinds: [HotkeyAction.Kind] {
        [
            .focusApplication,
            .simulateKeystroke,
            .runScript,
            .translateSelection,
            .captureScreenshot,
            .toggleScreenRecording,
            .showClipboardHistory,
            .showFocusedWindowInfo,
            .reloadConfiguration,
            .toggleFinder,
            .toggleTerminal,
            .callInterface
        ]
    }

    private func compactColumnHeader(_ title: String, width: CGFloat?) -> NSTextField {
        let label = NSTextField(labelWithString: title.uppercased())
        label.font = .systemFont(ofSize: 10, weight: .semibold)
        label.textColor = .tertiaryLabelColor
        if let width {
            label.widthAnchor.constraint(equalToConstant: width).isActive = true
        } else {
            label.setContentHuggingPriority(.defaultLow, for: .horizontal)
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        return label
    }

    private func hotkeyActionTitle(_ kind: HotkeyAction.Kind) -> String {
        switch kind {
        case .focusApplication: L10n.tr("Focus Application", zh: "聚焦应用")
        case .simulateKeystroke: L10n.tr("Simulate Keystroke", zh: "模拟按键")
        case .runScript: L10n.tr("Run Python Script", zh: "运行 Python 脚本")
        case .translateSelection: L10n.tr("Translate Selection", zh: "翻译选中文本")
        case .captureScreenshot: L10n.tr("Capture Screenshot", zh: "截取屏幕")
        case .toggleScreenRecording: L10n.tr("Toggle Screen Recording", zh: "开始/停止录屏")
        case .showClipboardHistory: L10n.tr("Clipboard History", zh: "剪贴板历史")
        case .showFocusedWindowInfo: L10n.tr("Focused Window Info", zh: "当前窗口信息")
        case .reloadConfiguration: L10n.tr("Reload Configuration", zh: "重新加载配置")
        case .toggleFinder: L10n.tr("Toggle Finder", zh: "切换 Finder")
        case .toggleTerminal: L10n.tr("Toggle Terminal", zh: "切换 Terminal")
        case .callInterface: L10n.tr("Built-in Interface", zh: "内置接口")
        }
    }

    private func defaultHotkeyAction(for kind: HotkeyAction.Kind) -> HotkeyAction {
        switch kind {
        case .simulateKeystroke:
            HotkeyAction(kind: kind, modifiers: ["ctrl"], key: "Down")
        case .runScript:
            HotkeyAction(kind: kind, function: "main")
        case .callInterface:
            HotkeyAction(kind: kind, interfaceName: "focusedWindowInfo")
        default:
            HotkeyAction(kind: kind)
        }
    }

    private func hotkeyTargetControl(for binding: HotkeyBinding, index: Int) -> NSView {
        switch binding.action.kind {
        case .focusApplication:
            let button = NSButton(
                title: selectedApplicationName(for: binding.action) ?? L10n.tr("Choose Application…", zh: "选择应用…"),
                target: self,
                action: #selector(chooseHotkeyTarget(_:))
            )
            button.tag = index
            button.bezelStyle = .rounded
            button.image = applicationIcon(for: binding.action)
            button.imagePosition = .imageLeading
            button.imageScaling = .scaleProportionallyDown
            button.toolTip = binding.action.path
            button.controlSize = .small
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true
            return button
        case .runScript:
            let name = binding.action.path.map { URL(fileURLWithPath: $0).lastPathComponent }
                ?? L10n.tr("Choose Python Script…", zh: "选择 Python 脚本…")
            let button = NSButton(title: name, target: self, action: #selector(chooseHotkeyTarget(_:)))
            button.tag = index
            button.bezelStyle = .rounded
            button.image = NSImage(systemSymbolName: "doc.badge.gearshape", accessibilityDescription: nil)
            button.imagePosition = .imageLeading
            button.toolTip = binding.action.path
            button.controlSize = .small
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true
            return button
        case .simulateKeystroke:
            let syntheticBinding = HotkeyBinding(
                modifiers: binding.action.modifiers ?? ["ctrl"],
                key: binding.action.key ?? "Down",
                action: binding.action
            )
            let recorder = HotkeyRecorderButton(binding: syntheticBinding, allowsMouseButton: false)
            recorder.onRecordingBegan = { [weak self, weak recorder] in
                guard let self, let recorder else { return }
                self.beginHotkeyRecording(recorder)
            }
            recorder.onRecordingEnded = { [weak self, weak recorder] in
                guard let self, let recorder else { return }
                self.endHotkeyRecording(recorder)
            }
            recorder.onRecordAsync = { [weak self] modifiers, key, _, isCancelled, finish in
                guard let self, self.configuration.hotkeys.indices.contains(index) else {
                    finish(.rejected(MutationError.hotkeyChangedExternally.localizedDescription)); return
                }
                let original = self.configuration.hotkeys[index]
                let result = self.persist(reportFailure: false, isCancelled: isCancelled, completion: { result in
                    switch result {
                    case .success: finish(.accepted)
                    case let .failure(error): finish(.rejected(error.localizedDescription))
                    }
                }) { latest in
                    guard let latestIndex = self.resolveHotkeyIndex(
                        for: original,
                        preferredIndex: index,
                        in: latest.hotkeys
                    ) else { throw MutationError.hotkeyChangedExternally }
                    latest.hotkeys[latestIndex].action.modifiers = modifiers
                    latest.hotkeys[latestIndex].action.key = key
                }
                if case let .failure(error) = result {
                    finish(.rejected(error.localizedDescription))
                }
            }
            recorder.controlSize = .small
            recorder.widthAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true
            return recorder
        default:
            let label = NSTextField(labelWithString: hotkeyActionDescription(binding.action))
            label.font = .systemFont(ofSize: 12)
            label.textColor = .secondaryLabelColor
            label.lineBreakMode = .byTruncatingMiddle
            label.widthAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true
            return label
        }
    }

    private func hotkeyIconView(for action: HotkeyAction) -> NSView {
        let container = SettingsIconWell()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.widthAnchor.constraint(equalToConstant: 38).isActive = true
        container.heightAnchor.constraint(equalToConstant: 38).isActive = true

        let imageView = NSImageView()
        imageView.image = applicationIcon(for: action)
            ?? NSImage(systemSymbolName: hotkeyActionSymbol(action.kind), accessibilityDescription: nil)
        imageView.imageScaling = .scaleProportionallyDown
        imageView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(imageView)
        NSLayoutConstraint.activate([
            imageView.topAnchor.constraint(equalTo: container.topAnchor, constant: 6),
            imageView.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 6),
            imageView.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -6),
            imageView.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -6)
        ])
        return container
    }

    private func hotkeyActionSymbol(_ kind: HotkeyAction.Kind) -> String {
        switch kind {
        case .focusApplication: "app"
        case .simulateKeystroke: "keyboard.badge.ellipsis"
        case .runScript: "terminal"
        case .translateSelection: "character.bubble"
        case .captureScreenshot: "camera.viewfinder"
        case .toggleScreenRecording: "record.circle"
        case .showClipboardHistory: "list.clipboard"
        case .showFocusedWindowInfo: "info.window"
        case .reloadConfiguration: "arrow.clockwise"
        case .toggleFinder: "folder"
        case .toggleTerminal: "apple.terminal"
        case .callInterface: "switch.2"
        }
    }

    /// Launch Services lookups are cached per bundle ID (misses included) for the controller
    /// lifetime, so table reloads never repeat them.
    private func applicationURL(bundleIdentifier: String) -> URL? {
        if let cached = applicationURLs[bundleIdentifier] { return cached }
        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier)
        applicationURLs[bundleIdentifier] = .some(url)
        return url
    }

    private func applicationIcon(at url: URL) -> NSImage {
        if let cached = applicationIcons[url.path] { return cached }
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        icon.size = NSSize(width: 32, height: 32)
        applicationIcons[url.path] = icon
        return icon
    }

    private func applicationIcon(for action: HotkeyAction) -> NSImage? {
        guard action.kind == .focusApplication else { return nil }
        let url = action.path.map(URL.init(fileURLWithPath:))
            ?? action.bundleIdentifier.flatMap(applicationURL(bundleIdentifier:))
        return url.map(applicationIcon(at:))
    }

    private func selectedApplicationName(for action: HotkeyAction) -> String? {
        if let path = action.path {
            return URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        }
        if let bundleIdentifier = action.bundleIdentifier,
           let url = applicationURL(bundleIdentifier: bundleIdentifier) {
            return url.deletingPathExtension().lastPathComponent
        }
        return nil
    }

    @objc private func hotkeyActionChanged(_ sender: NSPopUpButton) {
        endActiveHotkeyRecording()
        let index = sender.tag
        guard configuration.hotkeys.indices.contains(index),
              let rawValue = sender.selectedItem?.representedObject as? String,
              let kind = HotkeyAction.Kind(rawValue: rawValue) else { return }
        let original = configuration.hotkeys[index]
        let action = defaultHotkeyAction(for: kind)
        if case .success = persist({ latest in
            guard let latestIndex = self.resolveHotkeyIndex(
                for: original,
                preferredIndex: index,
                in: latest.hotkeys
            ) else { throw MutationError.hotkeyChangedExternally }
            latest.hotkeys[latestIndex].action = action
        }) {
            reloadHotkeyRow(index)
        }
    }

    @objc private func chooseHotkeyTarget(_ sender: NSButton) {
        endActiveHotkeyRecording()
        let index = sender.tag
        guard configuration.hotkeys.indices.contains(index), let window else { return }
        let original = configuration.hotkeys[index]
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.resolvesAliases = true
        switch original.action.kind {
        case .focusApplication:
            panel.title = L10n.tr("Choose an Application", zh: "选择应用")
            panel.prompt = L10n.tr("Choose", zh: "选择")
            panel.allowedContentTypes = [.application]
            panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        case .runScript:
            panel.title = L10n.tr("Choose a Python Script", zh: "选择 Python 脚本")
            panel.prompt = L10n.tr("Choose", zh: "选择")
            if let python = UTType(filenameExtension: "py") { panel.allowedContentTypes = [python] }
        default:
            return
        }
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let self, let url = panel.url else { return }
            let bundleIdentifier = original.action.kind == .focusApplication
                ? Bundle(url: url)?.bundleIdentifier
                : nil
            let result = self.persist { latest in
                guard let latestIndex = self.resolveHotkeyIndex(
                    for: original,
                    preferredIndex: index,
                    in: latest.hotkeys
                ) else { throw MutationError.hotkeyChangedExternally }
                latest.hotkeys[latestIndex].action.path = url.path
                latest.hotkeys[latestIndex].action.bundleIdentifier = bundleIdentifier
                if latest.hotkeys[latestIndex].action.kind == .runScript,
                   latest.hotkeys[latestIndex].action.function == nil {
                    latest.hotkeys[latestIndex].action.function = "main"
                }
            }
            if case .success = result { self.reloadHotkeyRow(index) }
        }
    }

    @objc private func deleteHotkey(_ sender: NSButton) {
        endActiveHotkeyRecording()
        let index = sender.tag
        guard configuration.hotkeys.indices.contains(index) else { return }
        let original = configuration.hotkeys[index]
        if case .success = persist({ latest in
            guard let latestIndex = self.resolveHotkeyIndex(
                for: original,
                preferredIndex: index,
                in: latest.hotkeys
            ) else { throw MutationError.hotkeyChangedExternally }
            latest.hotkeys.remove(at: latestIndex)
        }) {
            reloadHotkeyTable()
        }
    }

    private func makeCapturePage() -> NSView {
        let stack = pageStack()
        var deps: [ConditionalRow] = []
        let capture = configuration.capture.sanitized

        stack.addArrangedSubview(section(header: L10n.tr("Screenshot", zh: "截图"), rows: [
            (formRow(
                title: L10n.tr("Copy by default", zh: "默认复制到剪贴板"),
                hint: L10n.tr("Return and ⌘C still copy even when this is off.", zh: "即使关闭此项，按 Return 或 ⌘C 仍会复制。"),
                control: boolSwitch(tag: 30, on: capture.copyScreenshotToClipboard, action: #selector(toggleCopyScreenshot))
            ), nil),
            (formRow(
                title: L10n.tr("Save to disk", zh: "保存到磁盘"),
                hint: L10n.tr("Used by the Save button after annotation.", zh: "标注解完后点击“保存”按钮时使用。"),
                control: boolSwitch(tag: 31, on: capture.saveScreenshotToDisk, action: #selector(toggleSaveScreenshot))
            ), nil),
            (formRow(
                title: L10n.tr("Save directory", zh: "保存目录"),
                hint: L10n.tr("PNG files are written here when Save is used.", zh: "点击“保存”时 PNG 文件将写入此目录。"),
                control: directoryPicker(capture.screenshotSaveDirectory, field: .screenshotSaveDirectory)
            ), { $0.capture.saveScreenshotToDisk })
        ], into: &deps))

        let resolution = NSPopUpButton(frame: .zero, pullsDown: false)
        resolution.controlSize = .small
        for option in CaptureMediaSettings.RecordingResolution.allCases {
            resolution.addItem(withTitle: option.displayName)
            resolution.lastItem?.representedObject = option.rawValue
        }
        resolution.selectItem(withTitle: capture.recordingResolution.displayName)
        resolution.target = self
        resolution.action = #selector(changeRecordingResolution(_:))
        resolution.widthAnchor.constraint(equalToConstant: 170).isActive = true

        stack.addArrangedSubview(section(header: L10n.tr("Screen Recording", zh: "屏幕录制"), rows: [
            (formRow(
                title: L10n.tr("Save directory", zh: "保存目录"),
                hint: L10n.tr("MP4 recordings are written here.", zh: "MP4 录屏文件将写入此目录。"),
                control: directoryPicker(capture.recordingSaveDirectory, field: .recordingSaveDirectory)
            ), nil),
            (formRow(
                title: L10n.tr("Resolution", zh: "分辨率"),
                hint: L10n.tr("Energy caps the long edge near 1280 px.", zh: "节能模式会将长边限制在 1280 px 左右。"),
                control: resolution
            ), nil),
            (formRow(
                title: L10n.tr("Frame rate", zh: "帧率"),
                hint: L10n.tr("8…30 fps. Lower values use less power.", zh: "8…30 FPS，较低帧率更省电。"),
                control: editableField(String(capture.recordingFrameRate), field: .recordingFrameRate, width: 90)
            ), nil),
            (formRow(
                title: L10n.tr("Bitrate (kbps)", zh: "码率 (kbps)"),
                hint: L10n.tr("800…20000. Keep this modest for long recordings.", zh: "800…20000，长时间录制建议保持适中码率。"),
                control: editableField(String(capture.recordingBitrateKbps), field: .recordingBitrateKbps, width: 90)
            ), nil),
            (formRow(
                title: L10n.tr("System audio", zh: "系统音频"),
                hint: L10n.tr("Requires Screen Recording permission.", zh: "需要“屏幕录制”权限。"),
                control: boolSwitch(tag: 32, on: capture.captureSystemAudio, action: #selector(toggleSystemAudio))
            ), nil),
            (formRow(
                title: L10n.tr("Microphone", zh: "麦克风"),
                hint: L10n.tr("Turning this on shows the system Allow dialog.", zh: "开启后将弹出系统麦克风授权对话框。"),
                control: microphoneControls(on: capture.captureMicrophone)
            ), nil),
            (formRow(
                title: L10n.tr("Show cursor", zh: "显示鼠标指针"),
                hint: L10n.tr("Include the pointer in recorded frames.", zh: "在录屏画面中包含鼠标指针。"),
                control: boolSwitch(tag: 34, on: capture.showMouseCursorInRecording, action: #selector(toggleRecordingCursor))
            ), nil)
        ], into: &deps))

        stack.addArrangedSubview(note(L10n.tr(
            "Defaults: ⌥P screenshot, ⌥G toggle recording. Recording prefers low FPS, capped resolution, H.264 Baseline, and shallow capture queues.",
            zh: "默认快捷键：⌥P 截图，⌥G 开始/停止录屏。录屏默认采用低 FPS、分辨率上限、H.264 Baseline 与浅捕获队列以降低功耗。"
        )))
        conditionalRows[.capture] = deps
        return scrollable(stack)
    }

    private func makeClipboardPage() -> NSView {
        let stack = pageStack()
        let clipboard = configuration.clipboard.sanitized
        var deps: [ConditionalRow] = []
        stack.addArrangedSubview(section(header: L10n.tr("Clipboard History", zh: "剪贴板历史"), rows: [
            (formRow(
                title: L10n.tr("Enable history", zh: "启用剪贴板历史"),
                hint: L10n.tr("Record copies until the history limit. Pinned items stay.", zh: "记录复制内容直至达到上限，固定条目不会被清理。"),
                control: boolSwitch(tag: 40, on: clipboard.enabled, action: #selector(toggleClipboardEnabled))
            ), nil),
            (formRow(
                title: L10n.tr("Paste automatically", zh: "自动粘贴"),
                hint: L10n.tr("Option-Return copies the item and sends Command-V.", zh: "按 Option-Return 复制条目并自动发送 Command-V。"),
                control: boolSwitch(tag: 41, on: clipboard.pasteAutomatically, action: #selector(toggleClipboardPaste))
            ), nil),
            (formRow(
                title: L10n.tr("Show footer", zh: "显示底部提示栏"),
                hint: L10n.tr("Keyboard hints at the bottom of the history panel.", zh: "在历史面板底部显示快捷键提示。"),
                control: boolSwitch(tag: 42, on: clipboard.showFooter, action: #selector(toggleClipboardFooter))
            ), nil),
            (formRow(
                title: L10n.tr("History size", zh: "历史条数上限"),
                hint: L10n.tr("Unpinned items kept, 10...10000.", zh: "保留的未固定条目数量（10…10000）。"),
                control: editableField(String(clipboard.historySize), field: .clipboardHistorySize, width: 90)
            ), nil),
            (formRow(
                title: L10n.tr("Check interval", zh: "轮询间隔"),
                hint: L10n.tr("Seconds between pasteboard polls, 0.1...5.", zh: "检查系统剪贴板的间隔秒数（0.1…5）。"),
                control: editableField(String(clipboard.checkInterval), field: .clipboardCheckInterval, width: 90)
            ), nil),
            (formRow(
                title: L10n.tr("Clear system clipboard", zh: "同步清空系统剪贴板"),
                hint: L10n.tr("Reserved for a future clear-history action that also empties the pasteboard.", zh: "清空历史记录时同时清空系统剪贴板。"),
                control: boolSwitch(tag: 43, on: clipboard.clearSystemClipboard, action: #selector(toggleClipboardClearSystem))
            ), nil)
        ], into: &deps))

        stack.addArrangedSubview(section(header: L10n.tr("Ignore", zh: "忽略规则"), rows: [
            (formRow(
                title: L10n.tr("Ignore copies", zh: "暂停记录"),
                hint: L10n.tr("Pause recording. Option-click the status item ignores only the next copy.", zh: "暂停记录复制内容。按住 Option 点击菜单栏图标可仅忽略下一次复制。"),
                control: boolSwitch(tag: 44, on: clipboard.ignoreEvents, action: #selector(toggleClipboardIgnore))
            ), nil),
            (formRow(
                title: L10n.tr("Only listed apps", zh: "仅记录列表中的应用"),
                hint: L10n.tr("When on, ignored apps becomes an allow list of bundle identifiers.", zh: "开启后，下方应用列表将作为允许列表（Bundle ID）。"),
                control: boolSwitch(tag: 45, on: clipboard.ignoreAllAppsExceptListed, action: #selector(toggleClipboardAllowList))
            ), nil),
            (formRow(
                title: L10n.tr("Applications", zh: "应用列表"),
                hint: L10n.tr("Bundle identifiers, one per line.", zh: "每行填写一个 Bundle ID。"),
                control: multilineField(clipboard.ignoredApps.joined(separator: "\n"), field: .clipboardIgnoredApps)
            ), nil),
            (formRow(
                title: L10n.tr("Pasteboard types", zh: "剪贴板类型"),
                hint: L10n.tr("Extra types to ignore. Transient, concealed, and auto-generated types are always ignored.", zh: "额外忽略的 Pasteboard 类型。临时、隐藏与自动生成类型始终被忽略。"),
                control: multilineField(clipboard.ignoredPasteboardTypes.joined(separator: "\n"), field: .clipboardIgnoredTypes)
            ), nil),
            (formRow(
                title: L10n.tr("Ignore regex", zh: "忽略正则表达式"),
                hint: L10n.tr("One regular expression per line, matched against plain text.", zh: "每行一个正则表达式，用于匹配纯文本内容。"),
                control: multilineField(clipboard.ignoreRegex.joined(separator: "\n"), field: .clipboardIgnoreRegex)
            ), nil)
        ], into: &deps))
        stack.addArrangedSubview(note(L10n.tr(
            "Default shortcut is Command-Shift-C. Change it on the Hotkeys tab. Return copies, Option-Return pastes, Option-Shift-Return pastes plain text, Option-P pins, Option-Delete removes an item.",
            zh: "默认快捷键为 Command-Shift-C，可在“快捷键”标签页修改。Return 复制，Option-Return 粘贴，Option-Shift-Return 粘贴纯文本，Option-P 固定，Option-Delete 删除条目。"
        )))
        return scrollable(stack)
    }

    @objc private func toggleClipboardEnabled(_ sender: NSSwitch) {
        persist { $0.clipboard.enabled = sender.state == .on }
    }

    @objc private func toggleClipboardPaste(_ sender: NSSwitch) {
        persist { $0.clipboard.pasteAutomatically = sender.state == .on }
    }

    @objc private func toggleClipboardFooter(_ sender: NSSwitch) {
        persist { $0.clipboard.showFooter = sender.state == .on }
    }

    @objc private func toggleClipboardClearSystem(_ sender: NSSwitch) {
        persist { $0.clipboard.clearSystemClipboard = sender.state == .on }
    }

    @objc private func toggleClipboardIgnore(_ sender: NSSwitch) {
        persist { $0.clipboard.ignoreEvents = sender.state == .on }
    }

    @objc private func toggleClipboardAllowList(_ sender: NSSwitch) {
        persist { $0.clipboard.ignoreAllAppsExceptListed = sender.state == .on }
    }

    private func multilineField(_ value: String, field: ConfigurationField) -> NSTextField {
        let control = NSTextField(wrappingLabelWithString: "")
        control.isEditable = true
        control.isSelectable = true
        control.isBezeled = true
        control.drawsBackground = true
        control.stringValue = value
        control.font = .systemFont(ofSize: NSFont.systemFontSize(for: .small))
        control.delegate = self
        control.tag = field.rawValue
        control.translatesAutoresizingMaskIntoConstraints = false
        control.widthAnchor.constraint(equalToConstant: 240).isActive = true
        control.heightAnchor.constraint(equalToConstant: 64).isActive = true
        control.cell?.wraps = true
        control.cell?.isScrollable = false
        return control
    }

    @objc private func toggleCopyScreenshot(_ sender: NSSwitch) {
        let value = sender.state == .on
        persist { $0.capture.copyScreenshotToClipboard = value }
    }

    @objc private func toggleSaveScreenshot(_ sender: NSSwitch) {
        let value = sender.state == .on
        persist { $0.capture.saveScreenshotToDisk = value }
        applyConditionalVisibility(for: selectedPage)
    }

    @objc private func toggleSystemAudio(_ sender: NSSwitch) {
        let value = sender.state == .on
        persist { $0.capture.captureSystemAudio = value }
    }

    private func microphoneControls(on: Bool) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = 8
        row.alignment = .centerY
        let toggle = boolSwitch(tag: 33, on: on, action: #selector(toggleMicrophone))
        let request = NSButton(title: L10n.tr("Request Access...", zh: "请求权限…"), target: self, action: #selector(requestMicrophoneAccess))
        request.bezelStyle = .rounded
        request.controlSize = .small
        row.addArrangedSubview(toggle)
        row.addArrangedSubview(request)
        return row
    }

    @objc private func toggleMicrophone(_ sender: NSSwitch) {
        let value = sender.state == .on
        persist { $0.capture.captureMicrophone = value }
        if value {
            Task { @MainActor in
                await promptForMicrophoneAccess()
            }
        }
    }

    @objc private func requestMicrophoneAccess() {
        Task { @MainActor in
            await promptForMicrophoneAccess()
        }
    }

    @MainActor
    private func promptForMicrophoneAccess() async {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        // Yield so activation finishes before TCC evaluates the frontmost app.
        await Task.yield()
        try? await Task.sleep(nanoseconds: 150_000_000)

        let prior = MicrophonePermission.authorizationState()
        if prior == .authorized {
            TransientAlertPresenter.shared.show(
                title: L10n.tr("Microphone Ready", zh: "麦克风已就绪"),
                body: L10n.format("TSMacTools already has Microphone access (state=%@).", zh: "TSMacTools 已获得麦克风访问权限（state=%@）。", prior.displayName)
            )
            return
        }

        if prior == .denied || prior == .restricted {
            let alert = NSAlert()
            alert.messageText = L10n.format("Microphone Still %@", zh: "麦克风权限仍为 %@", prior.displayName.capitalized)
            alert.informativeText = L10n.format(
                "macOS still reports %@ for this process, so System Settings will not offer an Add button.\n\n1. Fully quit TSMacTools (status item ▸ Quit)\n2. Run: tccutil reset Microphone local.clearain.MacTools\n3. Relaunch this same app binary\n4. Click Request Access... again and choose Allow on the system dialog\n\nOpening Settings alone cannot register the app.",
                zh: "macOS 仍将当前进程报告为 %@，系统设置中不会提供添加按钮。\n\n1. 完全退出 TSMacTools（菜单栏图标 ▸ 退出）\n2. 在终端运行：tccutil reset Microphone local.clearain.MacTools\n3. 重新启动同一个应用\n4. 再次点击“请求权限…”并在系统弹窗中选择“允许”\n\n仅打开系统设置无法注册该应用。",
                prior.displayName
            )
            alert.addButton(withTitle: L10n.tr("OK", zh: "好"))
            alert.addButton(withTitle: L10n.tr("Open Settings Anyway", zh: "仍要打开系统设置"))
            if alert.runModal() == .alertSecondButtonReturn {
                openMicrophoneSettings()
            }
            return
        }

        let granted = await MicrophonePermission.requestAccess()
        let after = MicrophonePermission.authorizationState()
        if granted || after == .authorized {
            if !configuration.capture.captureMicrophone {
                persist { $0.capture.captureMicrophone = true }
                showPage(.capture, rebuild: true, animated: false)
            }
            TransientAlertPresenter.shared.show(
                title: L10n.tr("Microphone Allowed", zh: "已允许麦克风访问"),
                body: L10n.tr("Microphone access is enabled for TSMacTools.", zh: "已为 TSMacTools 开启麦克风访问权限。")
            )
            return
        }

        let alert = NSAlert()
        switch after {
        case .denied, .restricted:
            alert.messageText = L10n.format("Microphone Access %@", zh: "麦克风访问：%@", after.displayName.capitalized)
            alert.informativeText = L10n.format(
                "The system dialog returned %@. TSMacTools should now appear under System Settings ▸ Privacy & Security ▸ Microphone. If it still does not, quit the app and request again after `tccutil reset Microphone local.clearain.MacTools`.",
                zh: "系统对话框返回 %@。现在 TSMacTools 应出现在“系统设置 ▸ 隐私与安全性 ▸ 麦克风”中。如未出现，请退出应用并执行 `tccutil reset Microphone local.clearain.MacTools` 后重试。",
                after.displayName
            )
            alert.addButton(withTitle: L10n.tr("Open System Settings", zh: "打开系统设置"))
            alert.addButton(withTitle: L10n.tr("OK", zh: "好"))
            if alert.runModal() == .alertFirstButtonReturn {
                openMicrophoneSettings()
            }
        case .notDetermined, .unknown, .authorized:
            alert.messageText = L10n.tr("Microphone Dialog Did Not Appear", zh: "未弹出麦克风授权对话框")
            alert.informativeText = L10n.format(
                "TCC state is still %@, so System Settings will stay empty. Keep TSMacTools frontmost, click Request Access... again, and watch for the Allow dialog. Do not expect a manual Add button in Settings.",
                zh: "TCC 状态仍为 %@，系统设置列表会保持为空。请保持 TSMacTools 在前台，再次点击“请求权限…”并留意系统授权弹窗。",
                after.displayName
            )
            alert.addButton(withTitle: L10n.tr("OK", zh: "好"))
            alert.runModal()
        }
    }

    private func openMicrophoneSettings() {
        let candidates = [
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone",
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Microphone"
        ]
        for candidate in candidates {
            if let url = URL(string: candidate), NSWorkspace.shared.open(url) {
                return
            }
        }
    }

    @objc private func toggleRecordingCursor(_ sender: NSSwitch) {
        let value = sender.state == .on
        persist { $0.capture.showMouseCursorInRecording = value }
    }

    @objc private func changeRecordingResolution(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              let value = CaptureMediaSettings.RecordingResolution(rawValue: raw) else { return }
        persist { $0.capture.recordingResolution = value }
    }

    private func directoryPicker(_ value: String, field: ConfigurationField) -> NSButton {
        let button = NSButton(title: value, target: self, action: #selector(chooseDirectory(_:)))
        button.tag = field.rawValue
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
        button.imagePosition = .imageLeading
        button.toolTip = value
        button.lineBreakMode = .byTruncatingMiddle
        button.widthAnchor.constraint(equalToConstant: 320).isActive = true
        return button
    }

    @objc private func chooseDirectory(_ sender: NSButton) {
        guard let field = ConfigurationField(rawValue: sender.tag), let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: displayedValue(for: field), isDirectory: true)
        panel.beginSheetModal(for: window) { [weak self, weak sender] response in
            guard let self, response == .OK, let url = panel.url else { return }
            do {
                try self.persistTextValue(url.path, for: field)
                sender?.title = url.path
                sender?.toolTip = url.path
            } catch {
                self.didFail(error)
            }
        }
    }

    @objc private func addHotkey() {
        endActiveHotkeyRecording()
        let used = Set(configuration.hotkeys.map(\.trigger))
        let key = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ").first { candidate in
            !used.contains(.keyboard(HotkeyShortcut(modifiers: ["ctrl", "alt", "cmd", "shift"], key: String(candidate))))
        }.map(String.init) ?? "."
        let binding = HotkeyBinding(
            id: UUID().uuidString,
            modifiers: ["ctrl", "alt", "cmd", "shift"],
            key: key,
            action: HotkeyAction(kind: .focusApplication)
        )
        if case .success = persist({ $0.hotkeys.append(binding) }) {
            if hotkeyTableView == nil {
                pendingHotkeyFocusID = binding.id
                showPage(.hotkeys, rebuild: true, animated: false)
            } else {
                reloadHotkeyTable(focusID: binding.id)
            }
        }
    }

    private func makeScrollingPage() -> NSView {
        let stack = pageStack()
        var deps: [ConditionalRow] = []

        let scrollOn: (UserConfiguration) -> Bool = { $0.scroll.enabled }
        let customTuning: (UserConfiguration) -> Bool = { $0.scroll.enabled && $0.scroll.preset == .custom }

        let preset = NSPopUpButton()
        let selectablePresets = ScrollPreset.allCases
        preset.addItems(withTitles: selectablePresets.map(\.displayName))
        preset.selectItem(at: selectablePresets.firstIndex(of: configuration.scroll.preset) ?? 0)
        preset.target = self
        preset.action = #selector(presetChanged(_:))
        preset.controlSize = .small
        preset.widthAnchor.constraint(equalToConstant: 140).isActive = true
        presetPopup = preset

        stack.addArrangedSubview(section(header: L10n.tr("Smooth scrolling", zh: "平滑滚动"), rows: [
            (formRow(title: L10n.tr("Enable smooth mouse scrolling", zh: "启用鼠标平滑滚动"),
                     control: boolSwitch(tag: 10, on: configuration.scroll.enabled, action: #selector(scrollToggleChanged(_:)))), nil),
            (formRow(title: L10n.tr("Curve", zh: "滚动曲线"),
                     hint: configuration.scroll.preset.summary,
                     control: preset,
                     hintLabel: { self.presetSummary = $0 }), scrollOn),
            (formRow(title: L10n.tr("Smooth vertical wheel", zh: "平滑垂直滚轮"),
                     control: boolSwitch(tag: 11, on: configuration.scroll.smoothVertical, action: #selector(scrollToggleChanged(_:)))), scrollOn),
            (formRow(title: L10n.tr("Smooth horizontal wheel", zh: "平滑水平滚轮"),
                     control: boolSwitch(tag: 12, on: configuration.scroll.smoothHorizontal, action: #selector(scrollToggleChanged(_:)))), scrollOn),
            (formRow(title: L10n.tr("Reverse vertical direction", zh: "反转垂直滚动方向"),
                     control: boolSwitch(tag: 13, on: configuration.scroll.reverseVertical, action: #selector(scrollToggleChanged(_:)))), scrollOn),
            (formRow(title: L10n.tr("Reverse horizontal direction", zh: "反转水平滚动方向"),
                     control: boolSwitch(tag: 14, on: configuration.scroll.reverseHorizontal, action: #selector(scrollToggleChanged(_:)))), scrollOn),
            (formRow(title: L10n.tr("Leave trackpad gestures untouched", zh: "不接管触控板手势"),
                     hint: L10n.tr("Native trackpad and Magic Mouse gestures bypass the mouse engine.", zh: "原生触控板与 Magic Mouse 手势将直接绕过平滑引擎。"),
                     control: boolSwitch(tag: 15, on: configuration.scroll.excludeTrackpad, action: #selector(scrollToggleChanged(_:)))), scrollOn)
        ], into: &deps))

        let step = tuningSlider(value: configuration.scroll.tuning.step, range: 1 ... 120, tag: 20)
        let speed = tuningSlider(value: configuration.scroll.tuning.speed, range: 0.2 ... 6, tag: 21)
        let duration = tuningSlider(value: configuration.scroll.tuning.duration, range: 0.08 ... 1.5, tag: 22)
        let acceleration = tuningSlider(value: configuration.scroll.tuning.acceleration, range: 0 ... 1, tag: 23)
        let deadZone = tuningSlider(value: configuration.scroll.tuning.deadZone, range: 0.01 ... 2, tag: 24)
        stepSlider = step.slider; stepValue = step.value
        speedSlider = speed.slider; speedValue = speed.value
        durationSlider = duration.slider; durationValue = duration.value
        accelerationSlider = acceleration.slider; accelerationValue = acceleration.value
        deadZoneSlider = deadZone.slider; deadZoneValue = deadZone.value
        updateTuningLabels()

        let tuning = section(header: L10n.tr("Curve tuning", zh: "曲线微调"), rows: [
            (formRow(title: L10n.tr("Step", zh: "步长"),
                     hint: L10n.tr("Minimum distance produced by one wheel notch.", zh: "单格滚轮触发的最小滚动距离。"),
                     control: step.view), nil),
            (formRow(title: L10n.tr("Speed", zh: "速度"),
                     hint: L10n.tr("Overall distance multiplier.", zh: "整体滚动距离倍率。"),
                     control: speed.view), nil),
            (formRow(title: L10n.tr("Duration", zh: "持续时间"),
                     hint: L10n.tr("Time for approximately 99% of the momentum tail.", zh: "约 99% 惯性尾段完成所需的时间。"),
                     control: duration.view), nil),
            (formRow(title: L10n.tr("Acceleration", zh: "加速度"),
                     hint: L10n.tr("Adds bounded speed during a rapid wheel burst.", zh: "快速连续滚动时增加有上限的加速倍率。"),
                     control: acceleration.view), nil),
            (formRow(title: L10n.tr("Stop threshold", zh: "停止阈值 (Dead Zone)"),
                     hint: L10n.tr("Ends a tail once remaining movement is visually negligible.", zh: "当剩余位移在视觉上可忽略时提前结束惯性尾段。"),
                     control: deadZone.view), nil)
        ], into: &deps)
        deps.append(ConditionalRow(condition: customTuning, setHidden: { hidden in tuning.isHidden = hidden }))
        stack.addArrangedSubview(tuning)

        stack.addArrangedSubview(note(L10n.tr(
            "Select Custom to fine-tune individual curve values. Precise, Balanced, Fluid, and Glide are TSMacTools presets, not Mos or Smooze compatibility claims.",
            zh: "选择“自定义”可微调各项曲线参数。精准、均衡、流畅与顺滑惯性为 TSMacTools 自有预设。"
        )))
        conditionalRows[.scrolling] = deps
        return scrollable(stack)
    }

    @objc private func generalControlChanged(_ sender: NSSwitch) {
        let value = sender.state == .on
        switch sender.tag {
        case 1:
            persist { $0.windowSwitcher.enabled = value }
        case 2:
            persist { $0.translation.enabled = value }
        case 3:
            persist { $0.windowSwitcher.debug = value }
        case 4:
            persist { $0.windowSwitcher.followFocusedScreen = value }
        case 5:
            persist { $0.translation.normalizePDFLineBreaks = value }
        case 6:
            persist { $0.windowSwitcher.restorePreviousApplicationWhenNoWindows = value }
        default: return
        }
        applyConditionalVisibility(for: selectedPage)
    }

    @objc private func providerChanged(_ sender: NSPopUpButton) {
        let provider = ["google_web", "google", "llm"][sender.indexOfSelectedItem.clamped(to: 0 ... 2)]
        persist { $0.translation.provider = provider }
        applyConditionalVisibility(for: selectedPage)
    }

    private func makeModelPicker() -> NSPopUpButton {
        let popup = NSPopUpButton()
        popup.target = self
        popup.action = #selector(modelChanged(_:))
        // Match Base URL / API key width so long model IDs cannot stretch the card.
        popup.widthAnchor.constraint(equalToConstant: 320).isActive = true
        popup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        popup.setContentHuggingPriority(.required, for: .horizontal)
        if let cell = popup.cell as? NSPopUpButtonCell {
            cell.lineBreakMode = .byTruncatingTail
            cell.usesItemFromMenu = true
        }
        modelPopup = popup
        rebuildModelPopup()
        return popup
    }

    private func makeThinkingLevelPicker() -> NSPopUpButton {
        let popup = NSPopUpButton()
        popup.target = self
        popup.action = #selector(thinkingLevelChanged(_:))
        thinkingLevelPopup = popup
        rebuildThinkingLevelPopup()
        return popup
    }

    private func makeModelsRefreshControl() -> NSView {
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8

        let button = NSButton(title: L10n.tr("Refresh models", zh: "刷新模型"), target: self, action: #selector(refreshModelsClicked(_:)))
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.isEnabled = !isRefreshingModels
        modelsRefreshButton = button

        let status = NSTextField(labelWithString: "")
        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        status.widthAnchor.constraint(lessThanOrEqualToConstant: 220).isActive = true
        modelsStatusLabel = status

        stack.addArrangedSubview(button)
        stack.addArrangedSubview(status)
        return stack
    }

    private func makeModelLimitsLabel() -> NSTextField {
        let label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: 12)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.widthAnchor.constraint(lessThanOrEqualToConstant: 320).isActive = true
        modelLimitsLabel = label
        refreshModelLimitsLabel()
        return label
    }

    private func refreshModelLimitsLabel() {
        guard let label = modelLimitsLabel else { return }
        if let model = llmModels.first(where: { $0.id == configuration.translation.model }),
           let budget = TranslationTokenBudget.derived(from: model) {
            label.stringValue = budget.summary
            label.toolTip = L10n.format("Synced from /v1/models for %@", zh: "已从 /v1/models 同步（%@）", model.id)
            return
        }
        if configuration.translation.contextWindowTokens > 0 {
            label.stringValue = TranslationTokenBudget.Values(
                contextWindowTokens: configuration.translation.contextWindowTokens,
                outputTokenLimit: configuration.translation.outputTokenLimit,
                requestTokenLimit: configuration.translation.requestTokenLimit
            ).summary + L10n.tr(" (saved)", zh: "（已保存）")
            label.toolTip = L10n.tr("Waiting for /v1/models; showing the last saved values.", zh: "正在等待 /v1/models，当前显示上次保存的数值。")
            return
        }
        label.stringValue = L10n.tr("Unavailable until /v1/models loads", zh: "等待 /v1/models 加载")
        label.toolTip = L10n.tr("Select a reachable Base URL and refresh the model catalog.", zh: "请填写可访问的 Base URL 并刷新模型目录。")
    }

    @objc private func refreshModelsClicked(_ sender: NSButton) {
        refreshLLMModels(userInitiated: true)
    }

    @objc private func modelChanged(_ sender: NSPopUpButton) {
        guard sender.indexOfSelectedItem >= 0,
              let modelID = sender.selectedItem?.representedObject as? String,
              !modelID.isEmpty else { return }
        applySelectedModel(modelID, updateBudgets: true)
    }

    @objc private func thinkingLevelChanged(_ sender: NSPopUpButton) {
        guard sender.indexOfSelectedItem >= 0,
              let level = sender.selectedItem?.representedObject as? String else { return }
        applyThinkingLevel(level)
    }

    private func applySelectedModel(_ modelID: String, updateBudgets: Bool) {
        // Build the candidate locally; `persist` commits it to `configuration` only once the
        // patch is valid, and an unchanged candidate produces an empty patch with no write
        // or page reconciliation.
        var translation = configuration.translation
        translation.model = modelID
        if let model = llmModels.first(where: { $0.id == modelID }) {
            if model.supportsReasoningParameter {
                translation.thinkingParameter = "reasoning"
            }
            if updateBudgets, let budget = TranslationTokenBudget.derived(from: model) {
                translation.contextWindowTokens = budget.contextWindowTokens
                translation.outputTokenLimit = budget.outputTokenLimit
                translation.requestTokenLimit = budget.requestTokenLimit
            }
            let levels = model.reasoningLevels
            let current = TranslationThinking.normalizedLevel(
                thinkingLevel: translation.thinkingLevel,
                thinkingEnabled: translation.thinkingEnabled,
                availableLevels: levels
            )
            let resolved: String
            if levels.isEmpty {
                resolved = translation.thinkingEnabled ? "high" : "none"
            } else if levels.contains(current) {
                resolved = current
            } else {
                resolved = levels.contains("none") ? "none" : (levels.last ?? "none")
            }
            translation.thinkingLevel = resolved
            translation.thinkingEnabled = TranslationThinking.isEnabled(level: resolved)
        }
        if translation != configuration.translation {
            persist { latest in
                latest.translation.model = translation.model
                latest.translation.thinkingParameter = translation.thinkingParameter
                latest.translation.thinkingLevel = translation.thinkingLevel
                latest.translation.thinkingEnabled = translation.thinkingEnabled
                if updateBudgets {
                    latest.translation.contextWindowTokens = translation.contextWindowTokens
                    latest.translation.outputTokenLimit = translation.outputTokenLimit
                    latest.translation.requestTokenLimit = translation.requestTokenLimit
                }
            }
        }
        rebuildThinkingLevelPopup()
        refreshModelLimitsLabel()
    }

    private func applyThinkingLevel(_ level: String) {
        let normalized = TranslationThinking.normalizedLevel(
            thinkingLevel: level,
            thinkingEnabled: TranslationThinking.isEnabled(level: level)
        )
        var translation = configuration.translation
        translation.thinkingLevel = normalized
        translation.thinkingEnabled = TranslationThinking.isEnabled(level: normalized)
        if translation.thinkingParameter == "include_reasoning"
            || translation.thinkingParameter.isEmpty {
            translation.thinkingParameter = "reasoning"
        }
        persist { latest in
            latest.translation.thinkingLevel = normalized
            latest.translation.thinkingEnabled = TranslationThinking.isEnabled(level: normalized)
            latest.translation.thinkingParameter = translation.thinkingParameter
        }
    }

    private func rebuildModelPopup() {
        guard let popup = modelPopup else { return }
        let current = configuration.translation.model
        popup.removeAllItems()
        let models = LLMModelCatalog.chatCompletionModels(in: llmModels)
        if models.isEmpty {
            let title = current.isEmpty ? L10n.tr("No models loaded", zh: "尚未加载模型") : current
            popup.addItem(withTitle: title)
            popup.lastItem?.representedObject = current
            popup.lastItem?.toolTip = title
            popup.selectItem(at: 0)
            popup.toolTip = title
            popup.isEnabled = !current.isEmpty
            return
        }
        for model in models {
            // Menu items keep the full title; only the closed button truncates via fixed width.
            popup.addItem(withTitle: model.menuTitle)
            popup.lastItem?.representedObject = model.id
            popup.lastItem?.toolTip = model.menuTitle
        }
        if !models.contains(where: { $0.id == current }), !current.isEmpty {
            let customTitle = current + L10n.tr(" (custom)", zh: "（自定义）")
            popup.insertItem(withTitle: customTitle, at: 0)
            popup.item(at: 0)?.representedObject = current
            popup.item(at: 0)?.toolTip = customTitle
        }
        if let index = popup.itemArray.firstIndex(where: { ($0.representedObject as? String) == current }) {
            popup.selectItem(at: index)
        } else if popup.numberOfItems > 0 {
            popup.selectItem(at: 0)
        }
        popup.toolTip = popup.selectedItem?.title
        popup.isEnabled = true
    }

    private func rebuildThinkingLevelPopup() {
        guard let popup = thinkingLevelPopup else { return }
        let model = llmModels.first(where: { $0.id == configuration.translation.model })
        var levels = model?.reasoningLevels ?? []
        if levels.isEmpty {
            levels = configuration.translation.thinkingEnabled ? ["high"] : ["none"]
            if model?.supportsReasoningParameter == true, !levels.contains("none") {
                levels.insert("none", at: 0)
            }
        }
        let current = TranslationThinking.normalizedLevel(
            thinkingLevel: configuration.translation.thinkingLevel,
            thinkingEnabled: configuration.translation.thinkingEnabled,
            availableLevels: levels
        )
        popup.removeAllItems()
        for level in levels {
            let title: String
            switch level {
            case "none", "off": title = L10n.format("Off (%@)", zh: "关闭 (%@)", level)
            default: title = level
            }
            popup.addItem(withTitle: title)
            popup.lastItem?.representedObject = level
        }
        if !levels.contains(current) {
            popup.insertItem(withTitle: current + L10n.tr(" (saved)", zh: "（已保存）"), at: 0)
            popup.item(at: 0)?.representedObject = current
        }
        if let index = popup.itemArray.firstIndex(where: { ($0.representedObject as? String) == current }) {
            popup.selectItem(at: index)
        } else if popup.numberOfItems > 0 {
            popup.selectItem(at: 0)
        }
        popup.isEnabled = model?.supportsReasoningParameter != false || !(model?.reasoningLevels.isEmpty ?? true)
    }

    private func refreshLLMModels(userInitiated: Bool) {
        guard configuration.translation.provider == "llm" else { return }
        guard let modelsURLString = TranslationEndpoint.modelsURL(from: configuration.translation.endpoint),
              let modelsURL = URL(string: modelsURLString) else {
            modelsStatusLabel?.stringValue = L10n.tr("Invalid Base URL", zh: "无效的 Base URL")
            return
        }
        modelsFetchGeneration += 1
        let generation = modelsFetchGeneration
        isRefreshingModels = true
        modelsRefreshButton?.isEnabled = false
        if userInitiated {
            modelsStatusLabel?.stringValue = L10n.tr("Loading…", zh: "正在加载…")
        }
        let apiKey = configuration.translation.apiKey
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var request = URLRequest(url: modelsURL)
            request.httpMethod = "GET"
            request.timeoutInterval = 15
            if !apiKey.isEmpty {
                request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            }
            let result: Result<[LLMModelDescriptor], Error>
            do {
                let (data, response) = try Self.fetchData(for: request)
                if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    let body = String(data: data, encoding: .utf8) ?? ""
                    throw MutationError.invalidValue("HTTP \(http.statusCode) from /v1/models\(body.isEmpty ? "" : ": \(body.prefix(180))")")
                }
                result = .success(try LLMModelCatalog.parse(data))
            } catch {
                result = .failure(error)
            }
            DispatchQueue.main.async {
                guard let self, generation == self.modelsFetchGeneration else { return }
                self.isRefreshingModels = false
                self.modelsRefreshButton?.isEnabled = true
                switch result {
                case .success(let models):
                    self.llmModels = models
                    let chatModels = LLMModelCatalog.chatCompletionModels(in: models)
                    self.modelsStatusLabel?.stringValue = L10n.format("%d chat models", zh: "共 %d 个对话模型", chatModels.count)
                    self.rebuildModelPopup()
                    if chatModels.contains(where: { $0.id == self.configuration.translation.model }) {
                        // Only persist derived budgets when /v1/models actually changes them.
                        // Rewriting identical values still schedules page reconciliation and used to
                        // rebuild General, auto-fetch again, and make Refresh models flicker.
                        self.applySelectedModel(
                            self.configuration.translation.model,
                            updateBudgets: true
                        )
                    } else {
                        self.rebuildThinkingLevelPopup()
                        self.refreshModelLimitsLabel()
                    }
                case .failure(let error):
                    self.modelsStatusLabel?.stringValue = userInitiated ? error.localizedDescription : L10n.tr("Models unavailable", zh: "无法获取模型列表")
                    self.rebuildModelPopup()
                    self.rebuildThinkingLevelPopup()
                    self.refreshModelLimitsLabel()
                }
            }
        }
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let sender = notification.object as? NSTextField,
              let field = ConfigurationField(rawValue: sender.tag) else { return }
        // Leaving a field without changing it must not issue a save.
        guard sender.stringValue != displayedValue(for: field) else { return }
        do {
            try persistTextValue(sender.stringValue, for: field)
        } catch {
            sender.stringValue = displayedValue(for: field)
            didFail(error)
        }
    }

    @objc private func openConfigFile() {
        NSWorkspace.shared.open(configURL)
    }

    private func persistTextValue(_ rawValue: String, for field: ConfigurationField) throws {
        switch field {
        case .switcherWidth:
            let value = try boundedInt(rawValue, name: "Switcher width", range: 320 ... 1600)
            persist { $0.windowSwitcher.width = value }
        case .switcherHeight:
            let value = try boundedInt(rawValue, name: "Switcher height", range: 120 ... 1200)
            persist { $0.windowSwitcher.height = value }
        case .switcherMaxRows:
            let value = try boundedInt(rawValue, name: "Maximum rows", range: 1 ... 50)
            persist { $0.windowSwitcher.maxVisibleRows = value }
        case .switcherDisplayDelay:
            guard let value = TimeInterval(rawValue), WindowSwitcherSettings.displayDelayRange.contains(value) else {
                throw MutationError.invalidValue(L10n.tr("Display delay must be between 0 and 2 seconds.", zh: "显示延迟必须在 0 到 2 秒之间。"))
            }
            persist { $0.windowSwitcher.displayDelay = value }
        case .pythonPath:
            let value = try requiredText(rawValue, name: "Python path")
            persist { $0.scripting.pythonPath = value }
        case .finderBundleIdentifier:
            let value = try requiredText(rawValue, name: "Finder bundle identifier")
            persist { $0.application.finderBundleIdentifier = value }
        case .terminalBundleIdentifier:
            let value = try requiredText(rawValue, name: "Terminal bundle identifier")
            persist { $0.application.terminalBundleIdentifier = value }
        case .ignoredApplicationNames:
            let value = rawValue
                .components(separatedBy: CharacterSet(charactersIn: ",\n"))
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            persist { $0.application.ignoredWindowApplicationNames = value }
        case .googleSourceLanguage:
            let value = try requiredText(rawValue, name: "Source language")
            persist { $0.translation.googleSourceLanguage = value }
        case .googleTargetLanguage:
            let value = try requiredText(rawValue, name: "Target language")
            persist { $0.translation.googleTargetLanguage = value }
        case .googleTargetLanguageForChinese:
            let value = try requiredText(rawValue, name: "Chinese target language")
            persist { $0.translation.googleTargetLanguageForChinese = value }
        case .copyKeystrokeDelay:
            guard let value = Double(rawValue), value >= 0 else {
                throw MutationError.invalidValue(L10n.tr("Copy delay must be a non-negative number.", zh: "复制延迟必须为非负数。"))
            }
            persist { $0.translation.copyKeystrokeDelay = value }
        case .endpoint:
            let value = try TranslationEndpoint.requestURL(rawValue)
            guard value != configuration.translation.endpoint else { return }
            // Refresh only the model popup after the endpoint is durably saved; the save itself
            // does not rebuild General because the persisted value already matches the display.
            persist(completion: { [weak self] result in
                guard let self, case let .success(saved) = result,
                      saved.translation.endpoint == value else { return }
                self.refreshLLMModels(userInitiated: true)
            }) { $0.translation.endpoint = value }
        case .model:
            let value = try requiredText(rawValue, name: "LLM model")
            persist { $0.translation.model = value }
            rebuildModelPopup()
            rebuildThinkingLevelPopup()
        case .thinkingLevel:
            applyThinkingLevel(rawValue)
        case .contextWindowTokens:
            let value = try positiveInt(rawValue, name: "Context tokens")
            persist { $0.translation.contextWindowTokens = value }
        case .outputTokenLimit:
            let value = try positiveInt(rawValue, name: "Output tokens")
            persist { $0.translation.outputTokenLimit = value }
        case .requestTokenLimit:
            guard let value = Int(rawValue), value >= 0 else {
                throw MutationError.invalidValue(L10n.tr("Request tokens must be zero or a positive integer.", zh: "单次请求 Token 上限必须为 0 或正整数。"))
            }
            persist { $0.translation.requestTokenLimit = value }
        case .apiKey:
            persist { $0.translation.apiKey = rawValue }
        case .googleAPIKey:
            persist { $0.translation.googleApiKey = rawValue }
        case .screenshotSaveDirectory:
            let value = try requiredText(rawValue, name: "Screenshot save directory")
            persist { $0.capture.screenshotSaveDirectory = value }
        case .recordingSaveDirectory:
            let value = try requiredText(rawValue, name: "Recording save directory")
            persist { $0.capture.recordingSaveDirectory = value }
        case .recordingFrameRate:
            let value = try boundedInt(
                rawValue,
                name: "Frame rate",
                range: CaptureMediaSettings.frameRateRange
            )
            persist { $0.capture.recordingFrameRate = value }
        case .recordingBitrateKbps:
            let value = try boundedInt(
                rawValue,
                name: "Bitrate",
                range: CaptureMediaSettings.bitrateRange
            )
            persist { $0.capture.recordingBitrateKbps = value }
        case .clipboardHistorySize:
            let value = try boundedInt(rawValue, name: "History size", range: ClipboardSettings.historySizeRange)
            persist { $0.clipboard.historySize = value }
        case .clipboardCheckInterval:
            guard let value = Double(rawValue), ClipboardSettings.checkIntervalRange.contains(value) else {
                throw MutationError.invalidValue(L10n.tr("Check interval must be between 0.1 and 5 seconds.", zh: "轮询间隔必须在 0.1 到 5 秒之间。"))
            }
            persist { $0.clipboard.checkInterval = value }
        case .clipboardIgnoredApps:
            persist { $0.clipboard.ignoredApps = lines(rawValue) }
        case .clipboardIgnoredTypes:
            persist { $0.clipboard.ignoredPasteboardTypes = lines(rawValue) }
        case .clipboardIgnoreRegex:
            persist { $0.clipboard.ignoreRegex = lines(rawValue) }
        }
    }

    private func lines(_ rawValue: String) -> [String] {
        rawValue.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private func requiredText(_ rawValue: String, name: String) throws -> String {
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else {
            throw MutationError.invalidValue(L10n.format("%@ cannot be empty.", zh: "%@ 不能为空。", name))
        }
        return value
    }

    private func positiveInt(_ rawValue: String, name: String) throws -> Int {
        guard let value = Int(rawValue), value > 0 else {
            throw MutationError.invalidValue(L10n.format("%@ must be a positive integer.", zh: "%@ 必须为正整数。", name))
        }
        return value
    }

    private func boundedInt(_ rawValue: String, name: String, range: ClosedRange<Int>) throws -> Int {
        guard let value = Int(rawValue), range.contains(value) else {
            throw MutationError.invalidValue(L10n.format("%@ must be between %d and %d.", zh: "%@ 必须在 %d 到 %d 之间。", name, range.lowerBound, range.upperBound))
        }
        return value
    }

    private static func fetchData(for request: URLRequest) throws -> (Data, URLResponse) {
        let box = FetchBox()
        let semaphore = DispatchSemaphore(value: 0)
        let task = URLSession.shared.dataTask(with: request) { data, response, error in
            box.data = data
            box.response = response
            box.error = error
            semaphore.signal()
        }
        task.resume()
        _ = semaphore.wait(timeout: .now() + request.timeoutInterval + 1)
        if let error = box.error { throw error }
        guard let data = box.data, let response = box.response else {
            throw MutationError.invalidValue("No response from /v1/models.")
        }
        return (data, response)
    }

    private final class FetchBox: @unchecked Sendable {
        var data: Data?
        var response: URLResponse?
        var error: Error?
    }

    private func displayedValue(for field: ConfigurationField) -> String {
        switch field {
        case .switcherWidth: String(configuration.windowSwitcher.width)
        case .switcherHeight: String(configuration.windowSwitcher.height)
        case .switcherMaxRows: String(configuration.windowSwitcher.maxVisibleRows)
        case .switcherDisplayDelay: String(format: "%.2f", configuration.windowSwitcher.displayDelay)
        case .pythonPath: configuration.scripting.pythonPath
        case .finderBundleIdentifier: configuration.application.finderBundleIdentifier
        case .terminalBundleIdentifier: configuration.application.terminalBundleIdentifier
        case .ignoredApplicationNames: configuration.application.ignoredWindowApplicationNames.joined(separator: ", ")
        case .googleSourceLanguage: configuration.translation.googleSourceLanguage
        case .googleTargetLanguage: configuration.translation.googleTargetLanguage
        case .googleTargetLanguageForChinese: configuration.translation.googleTargetLanguageForChinese
        case .copyKeystrokeDelay: String(format: "%.2f", configuration.translation.copyKeystrokeDelay)
        case .endpoint: TranslationEndpoint.baseURL(configuration.translation.endpoint)
        case .model: configuration.translation.model
        case .thinkingLevel: TranslationThinking.normalizedLevel(
            thinkingLevel: configuration.translation.thinkingLevel,
            thinkingEnabled: configuration.translation.thinkingEnabled
        )
        case .contextWindowTokens: String(configuration.translation.contextWindowTokens)
        case .outputTokenLimit: String(configuration.translation.outputTokenLimit)
        case .requestTokenLimit: String(configuration.translation.requestTokenLimit)
        case .screenshotSaveDirectory: configuration.capture.screenshotSaveDirectory
        case .recordingSaveDirectory: configuration.capture.recordingSaveDirectory
        case .recordingFrameRate: String(configuration.capture.recordingFrameRate)
        case .recordingBitrateKbps: String(configuration.capture.recordingBitrateKbps)
        case .clipboardHistorySize: String(configuration.clipboard.historySize)
        case .clipboardCheckInterval: String(configuration.clipboard.checkInterval)
        case .clipboardIgnoredApps: configuration.clipboard.ignoredApps.joined(separator: "\n")
        case .clipboardIgnoredTypes: configuration.clipboard.ignoredPasteboardTypes.joined(separator: "\n")
        case .clipboardIgnoreRegex: configuration.clipboard.ignoreRegex.joined(separator: "\n")
        case .apiKey: configuration.translation.apiKey
        case .googleAPIKey: configuration.translation.googleApiKey
        }
    }

    @objc private func scrollToggleChanged(_ sender: NSSwitch) {
        let value = sender.state == .on
        switch sender.tag {
        case 10:
            persist { $0.scroll.enabled = value }
        case 11:
            persist { $0.scroll.smoothVertical = value }
        case 12:
            persist { $0.scroll.smoothHorizontal = value }
        case 13:
            persist { $0.scroll.reverseVertical = value }
        case 14:
            persist { $0.scroll.reverseHorizontal = value }
        case 15:
            persist { $0.scroll.excludeTrackpad = value }
        default: return
        }
        applyConditionalVisibility(for: selectedPage)
    }

    @objc private func presetChanged(_ sender: NSPopUpButton) {
        let presets = ScrollPreset.allCases
        guard presets.indices.contains(sender.indexOfSelectedItem) else { return }
        let preset = presets[sender.indexOfSelectedItem]
        NSObject.cancelPreviousPerformRequests(
            withTarget: self,
            selector: #selector(persistPendingTuning),
            object: nil
        )
        pendingTuningChanges.removeAll(keepingCapacity: true)
        persist { $0.scroll.applyPreset(preset) }
        syncTuningControls()
        applyConditionalVisibility(for: selectedPage)
    }

    @objc private func tuningChanged(_ sender: NSSlider) {
        guard (20 ... 24).contains(sender.tag) else { return }
        applyTuningChanges([sender.tag: sender.doubleValue], to: &configuration.scroll)
        configuration.scroll.preset = .custom
        pendingTuningChanges[sender.tag] = sender.doubleValue
        presetPopup?.selectItem(withTitle: ScrollPreset.custom.displayName)
        presetSummary?.stringValue = ScrollPreset.custom.summary
        updateTuningLabels()
        NSObject.cancelPreviousPerformRequests(
            withTarget: self,
            selector: #selector(persistPendingTuning),
            object: nil
        )
        perform(#selector(persistPendingTuning), with: nil, afterDelay: Self.tuningSaveDelay)
    }

    @objc private func persistPendingTuning() {
        guard !pendingTuningChanges.isEmpty else { return }
        let changes = pendingTuningChanges
        pendingTuningChanges.removeAll(keepingCapacity: true)
        persist { latest in
            latest.scroll.preset = .custom
            self.applyTuningChanges(changes, to: &latest.scroll)
        }
        syncTuningControls()
    }

    @discardableResult
    private func persist(
        reportFailure: Bool = true,
        isCancelled: (@Sendable () -> Bool)? = nil,
        completion: (@MainActor @Sendable (Result<UserConfiguration, Error>) -> Void)? = nil,
        _ mutation: (inout UserConfiguration) throws -> Void
    ) -> Result<UserConfiguration, Error> {
        do {
            let baseline = lastKnownGoodConfiguration
            let previous = configuration
            var proposed = configuration
            try mutation(&proposed)
            let patch = try ConfigurationPatch(before: baseline, after: proposed)
            configuration = proposed
            if proposed.fans != previous.fans {
                (fanRuntime ?? fanLivePanel)?.apply(proposed.fans)
            }
            if patch.isEmpty {
                completion?(.success(proposed))
                return .success(proposed)
            }
            lastKnownGoodConfiguration = proposed
            saveGeneration += 1
            let generation = saveGeneration
            let url = configURL
            let store = SettingsStoreBox(configurationStore)
            savingQueue.async { [weak self] in
                let result = Result {
                    try store.store.update(at: url) { latest in
                        if isCancelled?() == true { throw SettingsSaveCancelled() }
                        try patch.apply(to: &latest)
                    }
                }
                let recovery = (try? result.get()) ?? (try? store.store.load(from: url))
                DispatchQueue.main.async {
                    guard let self else { return }
                    switch result {
                    case let .success(saved):
                        self.didSave(saved)
                        if self.saveGeneration == generation {
                            let displayed = self.configuration
                            self.lastKnownGoodConfiguration = saved
                            self.configuration = saved
                            if saved.fans != displayed.fans {
                                (self.fanRuntime ?? self.fanLivePanel)?.apply(saved.fans)
                            }
                            self.cachedPageViews = self.cachedPageViews.filter { $0.key == self.selectedPage }
                            if saved != displayed { self.scheduleVisiblePageReconciliation() }
                        }
                    case let .failure(error):
                        if let latest = recovery {
                            let displayed = self.configuration
                            self.configuration = latest
                            self.lastKnownGoodConfiguration = latest
                            if latest.fans != displayed.fans {
                                (self.fanRuntime ?? self.fanLivePanel)?.apply(latest.fans)
                            }
                        }
                        self.cachedPageViews = self.cachedPageViews.filter { $0.key == self.selectedPage }
                        self.scheduleVisiblePageReconciliation()
                        if reportFailure, !(error is SettingsSaveCancelled) { self.didFail(error) }
                    }
                    completion?(result)
                }
            }
            return .success(proposed)
        } catch {
            if reportFailure { didFail(error) }
            return .failure(error)
        }
    }

    private func reapplyUnsavedTuning(_ changes: [Int: Double]) {
        guard !changes.isEmpty else { return }
        configuration.scroll.preset = .custom
        applyTuningChanges(changes, to: &configuration.scroll)
    }

    private func scheduleVisiblePageReconciliation() {
        guard !reconciliationScheduled else { return }
        reconciliationScheduled = true
        perform(
            #selector(reconcileVisiblePageWhenIdle),
            with: nil,
            afterDelay: Self.reconciliationDelay
        )
    }

    @objc private func reconcileVisiblePageWhenIdle() {
        guard reconciliationScheduled else { return }
        let fieldEditor = window?.fieldEditor(false, for: nil)
        let isEditingText = fieldEditor != nil && window?.firstResponder === fieldEditor
        let isRecordingHotkey = window?.firstResponder is HotkeyRecorderButton
        let isDragging = NSEvent.pressedMouseButtons != 0
        guard pendingTuningChanges.isEmpty, !isEditingText, !isRecordingHotkey, !isDragging else {
            perform(
                #selector(reconcileVisiblePageWhenIdle),
                with: nil,
                afterDelay: Self.reconciliationDelay
            )
            return
        }
        reconciliationScheduled = false
        let scrollPosition = (contentContainer.subviews.first as? NSScrollView)?.contentView.bounds.origin
        showPage(selectedPage, rebuild: true, animated: false)
        contentContainer.layoutSubtreeIfNeeded()
        if let scrollPosition,
           let scrollView = contentContainer.subviews.first as? NSScrollView,
           let documentView = scrollView.documentView {
            let maximumY = max(0, documentView.bounds.height - scrollView.contentView.bounds.height)
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: scrollPosition.y.clamped(to: 0 ... maximumY)))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    private func resolveHotkeyIndex(
        for binding: HotkeyBinding,
        preferredIndex: Int,
        in latest: [HotkeyBinding]
    ) -> Int? {
        if let id = binding.id,
           let index = latest.firstIndex(where: { $0.id == id }) {
            return index
        }
        if let index = latest.firstIndex(of: binding) { return index }
        let actionMatches = latest.indices.filter { latest[$0].action == binding.action }
        if actionMatches.count == 1 { return actionMatches[0] }
        if actionMatches.contains(preferredIndex) { return preferredIndex }
        return nil
    }

    private func applyTuningChanges(_ changes: [Int: Double], to scroll: inout ScrollSettings) {
        for (tag, value) in changes {
            switch tag {
            case 20: scroll.tuning.step = value
            case 21: scroll.tuning.speed = value
            case 22: scroll.tuning.duration = value
            case 23: scroll.tuning.acceleration = value
            case 24: scroll.tuning.deadZone = value
            default: continue
            }
        }
        scroll.tuning = scroll.tuning.sanitized
    }

    private func syncTuningControls() {
        stepSlider?.doubleValue = configuration.scroll.tuning.step
        speedSlider?.doubleValue = configuration.scroll.tuning.speed
        durationSlider?.doubleValue = configuration.scroll.tuning.duration
        accelerationSlider?.doubleValue = configuration.scroll.tuning.acceleration
        deadZoneSlider?.doubleValue = configuration.scroll.tuning.deadZone
        presetSummary?.stringValue = configuration.scroll.preset.summary
        updateTuningLabels()
    }

    private func updateTuningLabels() {
        stepValue?.stringValue = String(format: "%.0f pt", configuration.scroll.tuning.step)
        speedValue?.stringValue = String(format: "%.2fx", configuration.scroll.tuning.speed)
        durationValue?.stringValue = String(format: "%.2f s", configuration.scroll.tuning.duration)
        accelerationValue?.stringValue = String(format: "%.0f%%", configuration.scroll.tuning.acceleration * 100)
        deadZoneValue?.stringValue = String(format: "%.2f pt", configuration.scroll.tuning.deadZone)
    }

    private func pageStack() -> NSStackView {
        let stack = SettingsPageStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 20
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 34, bottom: 30, right: 34)
        return stack
    }

    /// Builds a titled card section on the proven NSGridView layout used by the settings
    /// previews. Rows whose condition is registered collapse via NSGridRow.isHidden, giving
    /// dependent settings proper progressive disclosure instead of a permanently visible
    /// wall of controls.
    private func section(
        header: String,
        rows: [(view: RowSpec, condition: ((UserConfiguration) -> Bool)?)],
        into deps: inout [ConditionalRow]
    ) -> NSView {
        let grid = NSGridView()
        grid.rowSpacing = 11
        grid.columnSpacing = 14
        grid.xPlacement = .fill
        grid.yPlacement = .center

        let headerLabel = NSTextField(labelWithString: header)
        headerLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        headerLabel.textColor = .secondaryLabelColor
        grid.addRow(with: [headerLabel, NSView()])

        var textStacks: [NSStackView] = []
        for (spec, condition) in rows {
            let titleLabel = NSTextField(labelWithString: spec.title)
            titleLabel.font = .systemFont(ofSize: 13)
            titleLabel.textColor = .labelColor
            titleLabel.lineBreakMode = .byTruncatingTail
            titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

            let textStack = NSStackView()
            textStack.orientation = .vertical
            textStack.alignment = .leading
            textStack.spacing = 2
            textStack.addArrangedSubview(titleLabel)
            if let hint = spec.hint {
                let hintField = NSTextField(wrappingLabelWithString: hint)
                hintField.font = .systemFont(ofSize: 11)
                hintField.textColor = .secondaryLabelColor
                hintField.maximumNumberOfLines = 2
                hintField.lineBreakMode = .byTruncatingTail
                hintField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                textStack.addArrangedSubview(hintField)
                hintField.widthAnchor.constraint(equalTo: textStack.widthAnchor).isActive = true
                titleLabel.toolTip = hint
                spec.hintLabel?(hintField)
            }

            if let control = spec.control {
                control.toolTip = control.toolTip ?? spec.hint
                applySmallControlSize(control)
            }
            textStacks.append(textStack)
            let gridRow = grid.addRow(with: [textStack, trailingCell(spec.control)])
            if let condition {
                deps.append(ConditionalRow(condition: condition, setHidden: { hidden in
                    gridRow.isHidden = hidden
                }))
            }
        }
        // The control column is sized to its widest control; the label/hint column takes the
        // remaining card width, so hints get more room as the window widens.
        let controlWidth = rows.compactMap { $0.view.control?.fittingSize.width }.max() ?? 0
        grid.column(at: 1).width = controlWidth

        let card = SettingsCardView(cornerRadius: 10)
        grid.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: card.topAnchor, constant: 13),
            grid.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            grid.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            grid.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -13)
        ])
        for textStack in textStacks {
            let width = textStack.widthAnchor.constraint(
                equalTo: grid.widthAnchor,
                constant: -(controlWidth + grid.columnSpacing)
            )
            width.priority = .defaultHigh
            width.isActive = true
        }
        return card
    }

    /// Applies the compact `.small` size used by every settings row control.
    private func applySmallControlSize(_ view: NSView) {
        if let control = view as? NSControl {
            control.controlSize = .small
            if control is NSPopUpButton || (control is NSTextField && (control as? NSTextField)?.isEditable == true) {
                control.font = .systemFont(ofSize: NSFont.systemFontSize(for: .small))
            } else if let button = control as? NSButton, !(control is NSSwitch), button.bezelStyle == .rounded || button.bezelStyle == .push {
                button.font = .systemFont(ofSize: NSFont.systemFontSize(for: .small))
            }
        }
        view.subviews.forEach(applySmallControlSize)
    }

    /// Wraps a trailing-aligned control so the grid's fill placement never stretches switches,
    /// popups, or fields across the whole control column.
    private func trailingCell(_ control: NSView?) -> NSView {
        let container = NSView()
        guard let control else { return container }
        control.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(control)
        NSLayoutConstraint.activate([
            control.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            control.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            container.heightAnchor.constraint(equalTo: control.heightAnchor)
        ])
        return container
    }

    private func formRow(
        title: String,
        hint: String? = nil,
        control: NSView?,
        hintLabel: ((NSTextField) -> Void)? = nil
    ) -> RowSpec {
        RowSpec(title: title, hint: hint, control: control, hintLabel: hintLabel)
    }

    private func boolSwitch(
        tag: Int,
        on: Bool,
        action: Selector = #selector(generalControlChanged(_:))
    ) -> NSSwitch {
        let toggle = NSSwitch()
        toggle.controlSize = .small
        toggle.state = on ? .on : .off
        toggle.tag = tag
        toggle.target = self
        toggle.action = action
        return toggle
    }

    private func editableField(
        _ value: String,
        field: ConfigurationField,
        width: CGFloat = 390,
        secure: Bool = false
    ) -> NSTextField {
        let textField: NSTextField = secure ? NSSecureTextField(frame: .zero) : NSTextField(frame: .zero)
        textField.stringValue = value
        textField.tag = field.rawValue
        textField.delegate = self
        textField.controlSize = .small
        textField.font = .systemFont(ofSize: NSFont.systemFontSize(for: .small))
        textField.isEditable = true
        textField.isSelectable = true
        textField.isBezeled = true
        textField.bezelStyle = .roundedBezel
        textField.lineBreakMode = .byTruncatingMiddle
        textField.placeholderString = secure ? L10n.tr("Not configured", zh: "未配置") : nil
        textField.widthAnchor.constraint(equalToConstant: width).isActive = true
        return textField
    }

    private func note(_ text: String) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = .systemFont(ofSize: 11)
        field.textColor = .secondaryLabelColor
        field.maximumNumberOfLines = 0
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    private func tuningSlider(value: Double, range: ClosedRange<Double>, tag: Int) -> (view: NSView, slider: NSSlider, value: NSTextField) {
        let slider = NSSlider(value: value, minValue: range.lowerBound, maxValue: range.upperBound, target: self, action: #selector(tuningChanged(_:)))
        slider.tag = tag
        slider.isContinuous = true
        slider.widthAnchor.constraint(equalToConstant: 280).isActive = true
        let valueLabel = NSTextField(labelWithString: "")
        valueLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        valueLabel.alignment = .right
        valueLabel.widthAnchor.constraint(equalToConstant: 62).isActive = true
        let row = NSStackView(views: [slider, valueLabel])
        row.orientation = .horizontal
        row.spacing = 12
        row.widthAnchor.constraint(equalToConstant: 280 + 12 + 62).isActive = true
        return (row, slider, valueLabel)
    }

    /// Pins every arranged card, note, and toolbar to the page width (minus the page insets) so
    /// cards follow the window width instead of a fixed 680-point column.
    private func fillPageWidth(_ stack: NSStackView) {
        let insets = stack.edgeInsets.left + stack.edgeInsets.right
        for view in stack.arrangedSubviews {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -insets).isActive = true
        }
    }

    private func scrollable(_ stack: NSStackView) -> NSView {
        // The document view is pinned to at least the viewport height, so a short page must
        // not stretch cards or grid cells to absorb the difference. This trailing filler
        // offers zero vertical resistance and takes all leftover space instead.
        fillPageWidth(stack)
        let filler = NSView()
        filler.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .vertical)
        filler.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(1), for: .vertical)
        stack.addArrangedSubview(filler)

        let document = FlippedSettingsDocumentView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        let contentBottom = stack.bottomAnchor.constraint(equalTo: document.bottomAnchor)
        contentBottom.priority = .defaultHigh
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: document.topAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            document.heightAnchor.constraint(equalTo: stack.heightAnchor),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: document.bottomAnchor),
            contentBottom
        ])

        let scrollView = SettingsPageScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        document.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = document
        let viewportHeight = document.heightAnchor.constraint(equalTo: scrollView.contentView.heightAnchor)
        viewportHeight.priority = .defaultLow
        NSLayoutConstraint.activate([
            document.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            document.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
            document.heightAnchor.constraint(greaterThanOrEqualTo: scrollView.contentView.heightAnchor),
            viewportHeight
        ])
        return scrollView
    }

    #if DEBUG
    /// Renders the real settings views without Screen Recording permission. This is used by the
    /// Debug command-line preview path for visual regression checks; it never runs in Release.
    func renderPreviews(to directoryURL: URL) throws -> [URL] {
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        guard let window, let contentView = window.contentView else {
            throw CocoaError(.fileWriteUnknown)
        }

        let originalAppearance = window.appearance
        let originalContentSize = contentView.bounds.size
        let originalPage = selectedPage
        let originalConfiguration = configuration
        defer {
            window.appearance = originalAppearance
            window.setContentSize(originalContentSize)
            configuration = originalConfiguration
            cachedPageViews.removeAll()
            conditionalRows.removeAll()
            showPage(originalPage)
        }

        let appearances: [(suffix: String, name: NSAppearance.Name)] = [
            ("light", .aqua),
            ("dark", .darkAqua)
        ]
        var outputURLs: [URL] = []

        func render(page: Page, appearanceSuffix: String, compact: Bool) throws {
            window.setContentSize(compact ? NSSize(width: 760, height: 540) : NSSize(width: 760, height: 650))
            showPage(page)
            contentView.layoutSubtreeIfNeeded()
            try assertUnambiguousSettingsLayout(in: contentView)
            try assertInteractivePageButtons()
            if page == .hotkeys { try assertHotkeyTableIntegrity() }
            contentView.displayIfNeeded()
            guard let representation = contentView.bitmapImageRepForCachingDisplay(in: contentView.bounds) else {
                throw CocoaError(.fileWriteUnknown)
            }
            contentView.cacheDisplay(in: contentView.bounds, to: representation)
            guard let png = representation.representation(using: .png, properties: [:]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            let compactSuffix = compact ? "-compact" : ""
            let outputURL = directoryURL.appendingPathComponent(
                "settings-\(page.fileSlug)-\(appearanceSuffix)\(compactSuffix).png"
            )
            try png.write(to: outputURL, options: [.atomic])
            outputURLs.append(outputURL)
        }

        for appearance in appearances {
            guard let resolvedAppearance = NSAppearance(named: appearance.name) else { continue }
            window.appearance = resolvedAppearance
            contentView.wantsLayer = true
            resolvedAppearance.performAsCurrentDrawingAppearance {
                contentView.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
            }
            for page in Page.allCases {
                try render(page: page, appearanceSuffix: appearance.suffix, compact: false)
            }
            for page in [Page.hotkeys, .scrolling] {
                try render(page: page, appearanceSuffix: appearance.suffix, compact: true)
            }
        }

        // Dependency-state variants prove progressive disclosure renders both directions:
        // provider-dependent translation rows, collapsed master switches, and the custom-only
        // tuning card. Light appearance only; the toggles are orthogonal to colors.
        let variants: [(name: String, page: Page, mutate: (inout UserConfiguration) -> Void)] = [
            ("llm-light", .translation, { config in
                config.translation.enabled = true
                config.translation.provider = "llm"
            }),
            ("collapsed-light", .general, { config in
                config.windowSwitcher.enabled = false
                config.translation.enabled = false
            }),
            ("custom-light", .scrolling, { config in
                config.scroll.enabled = true
                config.scroll.preset = .custom
            }),
            ("disabled-light", .scrolling, { config in
                config.scroll.enabled = false
            })
        ]
        if let aqua = NSAppearance(named: .aqua) {
            window.appearance = aqua
            contentView.wantsLayer = true
            aqua.performAsCurrentDrawingAppearance {
                contentView.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
            }
            for variant in variants {
                var mutated = originalConfiguration
                variant.mutate(&mutated)
                configuration = mutated
                cachedPageViews.removeAll()
                conditionalRows.removeAll()
                try render(page: variant.page, appearanceSuffix: variant.name, compact: false)
            }
        }
        return outputURLs
    }

    private func assertUnambiguousSettingsLayout(in root: NSView) throws {
        func validate(_ view: NSView, path: String) throws {
            let isOwnedLayoutView = view is SettingsPageScrollView
                || view is FlippedSettingsDocumentView
                || view is SettingsCardView
                || view is SettingsPageStackView
                || view is SettingsCardStackView
            if isOwnedLayoutView, view.hasAmbiguousLayout {
                let horizontal = view.constraintsAffectingLayout(for: .horizontal)
                    .map(\.description)
                    .joined(separator: " | ")
                let vertical = view.constraintsAffectingLayout(for: .vertical)
                    .map(\.description)
                    .joined(separator: " | ")
                throw MutationError.ambiguousLayout("\(path); horizontal: \(horizontal); vertical: \(vertical)")
            }
            for (index, child) in view.subviews.enumerated() {
                try validate(
                    child,
                    path: "\(path)/\(String(describing: type(of: child)))[\(index)]"
                )
            }
        }
        try validate(root, path: String(describing: type(of: root)))
    }

    private func assertInteractivePageButtons() throws {
        for (page, button) in pageButtons {
            let centerInSuperview = NSPoint(x: button.frame.midX, y: button.frame.midY)
            guard button.hitTest(centerInSuperview) === button else {
                throw MutationError.ambiguousLayout("\(page.title) tab does not own its center hit target")
            }
        }
    }

    private func assertHotkeyTableIntegrity() throws {
        guard let table = hotkeyTableView,
              table.selectionHighlightStyle == .none,
              table.selectedRowIndexes.isEmpty else {
            throw MutationError.ambiguousLayout("Hotkeys table must remain non-selecting")
        }
        for (index, binding) in configuration.hotkeys.enumerated() {
            guard let cell = table.view(
                atColumn: 0,
                row: index,
                makeIfNecessary: true
            ) as? HotkeyTableCellView else {
                throw MutationError.ambiguousLayout("Hotkeys row \(index) has no table cell")
            }
            let recorders = cell.descendants(ofType: HotkeyRecorderButton.self)
            let expectedRecorderCount = binding.action.kind == .simulateKeystroke ? 2 : 1
            guard recorders.count == expectedRecorderCount else {
                throw MutationError.ambiguousLayout(
                    "Hotkeys row \(index) action \(binding.action.kind.rawValue) owns \(recorders.count) recorders"
                )
            }
        }
    }
    #endif

    private func hotkeyActionDescription(_ action: HotkeyAction) -> String {
        if action.isSelectedTextTranslation {
            return L10n.tr("Translate selected text", zh: "翻译选中文本")
        }
        return switch action.kind {
        case .focusApplication:
            L10n.format("Focus · %@", zh: "聚焦 · %@", URL(fileURLWithPath: action.path ?? L10n.tr("Application", zh: "应用")).deletingPathExtension().lastPathComponent)
        case .showFocusedWindowInfo: L10n.tr("Show focused window info", zh: "显示当前窗口信息")
        case .translateSelection: L10n.tr("Translate selected text", zh: "翻译选中文本")
        case .captureScreenshot: L10n.tr("Capture annotated screenshot", zh: "截图并标注")
        case .toggleScreenRecording: L10n.tr("Start or stop screen recording", zh: "开始或停止录屏")
        case .showClipboardHistory: L10n.tr("Show clipboard history", zh: "显示剪贴板历史")
        case .toggleFinder: L10n.tr("Toggle Finder", zh: "切换 Finder")
        case .toggleTerminal: L10n.tr("Toggle Terminal", zh: "切换 Terminal")
        case .reloadConfiguration: L10n.tr("Reload configuration", zh: "重新加载配置")
        case .runScript:
            L10n.format("Script · %@", zh: "脚本 · %@", action.function ?? URL(fileURLWithPath: action.path ?? L10n.tr("Script", zh: "脚本")).lastPathComponent)
        case .callInterface:
            L10n.format("Interface · %@", zh: "接口 · %@", action.interfaceName ?? L10n.tr("Unknown", zh: "未知"))
        case .simulateKeystroke:
            L10n.format("Simulate · %@", zh: "模拟 · %@", shortcutTitle(modifiers: action.modifiers ?? [], key: action.key ?? ""))
        }
    }

    private func shortcutTitle(modifiers: [String], key: String) -> String {
        let symbols = modifiers.map { modifier in
            switch modifier.lowercased() {
            case "ctrl", "control": "⌃"
            case "alt", "option": "⌥"
            case "shift": "⇧"
            case "cmd", "command": "⌘"
            default: modifier
            }
        }.joined()
        let displayed = ["UP": "↑", "DOWN": "↓", "LEFT": "←", "RIGHT": "→"][key.uppercased()]
            ?? key.uppercased()
        return symbols + displayed
    }
}

@MainActor
extension SettingsWindowController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int {
        configuration.hotkeys.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard configuration.hotkeys.indices.contains(row) else { return nil }
        return makeHotkeyTableCell(binding: configuration.hotkeys[row], index: row)
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        false
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        HotkeyTableRowView()
    }
}

@MainActor
private final class HotkeyRecorderButton: NSButton {
    enum CommitResult {
        case accepted
        case rejected(String)
    }

    var onRecordingBegan: (() -> Void)?
    var onRecordingEnded: (() -> Void)?
    /// Receives the candidate, a probe that reports whether recording ended before the
    /// save landed, and a completion that must be called exactly once.
    var onRecordAsync: (
        [String], String, Int?,
        @escaping @Sendable () -> Bool,
        @escaping @MainActor @Sendable (CommitResult) -> Void
    ) -> Void = { _, _, _, _, finish in finish(.rejected(L10n.tr("Unable to save this shortcut.", zh: "无法保存该快捷键。"))) }
    private var commitPending = false
    private var commitToken = UUID()
    private var pendingCancellation: RecorderCommitCancellation?
    private func commit(modifiers: [String], key: String, mouse: Int?) {
        guard !commitPending else { return }
        let token = UUID(); commitToken = token; commitPending = true
        let cancellation = RecorderCommitCancellation()
        pendingCancellation = cancellation
        let finish: @MainActor @Sendable (CommitResult) -> Void = { [weak self] result in
            guard let self, self.recording, self.commitToken == token else { return }
            self.commitPending = false
            self.pendingCancellation = nil
            switch result {
            case .accepted:
                self.binding.modifiers = modifiers; self.binding.key = key; self.binding.mouseButton = mouse
                _ = self.window?.makeFirstResponder(nil)
            case let .rejected(message): self.title = message; self.toolTip = message; NSSound.beep()
            }
        }
        title = L10n.tr("Saving…", zh: "正在保存…")
        onRecordAsync(modifiers, key, mouse, { cancellation.isCancelled }, finish)
    }
    private var binding: HotkeyBinding
    private let allowsMouseButton: Bool
    private var recording = false
    private var keyboardEventTap: HotkeyRecorderEventTap?
    private var localKeyMonitor: Any?
    private var localMouseMonitor: Any?
    private var globalMouseMonitor: Any?

    init(binding: HotkeyBinding, allowsMouseButton: Bool) {
        self.binding = binding
        self.allowsMouseButton = allowsMouseButton
        super.init(frame: .zero)
        bezelStyle = .rounded
        target = self
        action = #selector(beginRecording)
        updateTitle()
    }

    required init?(coder: NSCoder) {
        nil
    }

    override var acceptsFirstResponder: Bool { true }

    func startRecording() {
        beginRecording()
    }

    @objc private func beginRecording() {
        guard !recording else { return }
        recording = true
        commitPending = false; commitToken = UUID()
        title = L10n.tr("Press shortcut…", zh: "请按下快捷键…")
        toolTip = allowsMouseButton
            ? L10n.tr("Press a modifier plus a key, or a mouse side button with optional modifiers. Escape cancels.", zh: "按下修饰键与按键组合，或鼠标侧键（可搭配修饰键）。按 Escape 取消。")
            : L10n.tr("Press at least one modifier plus a key. Escape cancels.", zh: "请至少按下一个修饰键加一个按键。按 Escape 取消。")
        // Suspend the existing Carbon and mouse registrations before installing any recorder.
        // Otherwise the first candidate key can be dispatched to an old binding while capture
        // setup is still in progress.
        onRecordingBegan?()
        guard window?.makeFirstResponder(self) == true else {
            recording = false
            updateTitle()
            onRecordingEnded?()
            return
        }
        installEventMonitorsIfNeeded()
    }

    override func resignFirstResponder() -> Bool {
        endRecordingIfNeeded()
        return super.resignFirstResponder()
    }

    func cancelRecording() {
        guard recording else { return }
        if window?.firstResponder === self {
            _ = window?.makeFirstResponder(nil)
        }
        endRecordingIfNeeded()
    }

    override func keyDown(with event: NSEvent) {
        guard recording else { return super.keyDown(with: event) }
        recordKeyboardEvent(event)
    }

    private func recordKeyboardEvent(_ event: NSEvent) {
        guard recording else { return }
        recordKeyboard(keyCode: event.keyCode, modifiers: recordedModifiers(event.modifierFlags))
    }

    private func recordKeyboard(keyCode: UInt16, modifiers: [String]) {
        guard recording else { return }
        if keyCode == UInt16(kVK_Escape) {
            _ = window?.makeFirstResponder(nil)
            return
        }
        guard !modifiers.isEmpty,
              let key = supportedKey(for: keyCode) else {
            NSSound.beep()
            return
        }
        commit(modifiers: modifiers, key: key, mouse: nil)
    }

    private func updateTitle() {
        title = binding.mouseButton.map {
            shortcutTitle(modifiers: binding.modifiers, key: "") + "Mouse \($0 + 1)"
        }
            ?? shortcutTitle(modifiers: binding.modifiers, key: binding.key)
        toolTip = nil
    }

    private func endRecordingIfNeeded() {
        guard recording else { return }
        recording = false
        commitPending = false
        pendingCancellation?.cancel()
        pendingCancellation = nil
        removeEventMonitors()
        updateTitle()
        onRecordingEnded?()
    }

    private func installEventMonitorsIfNeeded() {
        if keyboardEventTap == nil {
            let eventTap = HotkeyRecorderEventTap()
            eventTap.onKeyDown = { [weak self] keyCode, flags in
                DispatchQueue.main.async {
                    self?.recordKeyboard(
                        keyCode: keyCode,
                        modifiers: self?.recordedModifiers(flags) ?? []
                    )
                }
            }
            if eventTap.install() {
                keyboardEventTap = eventTap
            }
        }
        if localKeyMonitor == nil {
            localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.recording else { return event }
                self.recordKeyboardEvent(event)
                return nil
            }
        }
        guard allowsMouseButton, localMouseMonitor == nil, globalMouseMonitor == nil else { return }
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .otherMouseDown) { [weak self] event in
            guard let self, self.recording else { return event }
            self.recordMouseButton(
                Int(event.buttonNumber),
                modifiers: self.recordedModifiers(event.modifierFlags)
            )
            return nil
        }
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: .otherMouseDown) { [weak self] event in
            Task { @MainActor in
                guard let self else { return }
                self.recordMouseButton(
                    Int(event.buttonNumber),
                    modifiers: self.recordedModifiers(event.modifierFlags)
                )
            }
        }
    }

    private func removeEventMonitors() {
        keyboardEventTap?.invalidate()
        keyboardEventTap = nil
        if let localKeyMonitor { NSEvent.removeMonitor(localKeyMonitor) }
        if let localMouseMonitor { NSEvent.removeMonitor(localMouseMonitor) }
        if let globalMouseMonitor { NSEvent.removeMonitor(globalMouseMonitor) }
        localKeyMonitor = nil
        localMouseMonitor = nil
        globalMouseMonitor = nil
    }

    private func recordMouseButton(_ button: Int, modifiers: [String]) {
        guard recording, allowsMouseButton, (2 ... 31).contains(button) else { return }
        commit(modifiers: modifiers, key: "", mouse: button)
    }

    private func recordedModifiers(_ flags: NSEvent.ModifierFlags) -> [String] {
        var result: [String] = []
        if flags.contains(.control) { result.append("ctrl") }
        if flags.contains(.option) { result.append("alt") }
        if flags.contains(.shift) { result.append("shift") }
        if flags.contains(.command) { result.append("cmd") }
        return result
    }

    private func recordedModifiers(_ flags: CGEventFlags) -> [String] {
        var result: [String] = []
        if flags.contains(.maskControl) { result.append("ctrl") }
        if flags.contains(.maskAlternate) { result.append("alt") }
        if flags.contains(.maskShift) { result.append("shift") }
        if flags.contains(.maskCommand) { result.append("cmd") }
        return result
    }

    private func supportedKey(for keyCode: UInt16) -> String? {
        let key = HotkeyKey(code: keyCode)
        return key.isModifierKey ? nil : key.configurationName
    }

    private func shortcutTitle(modifiers: [String], key: String) -> String {
        let symbols = modifiers.map { modifier in
            switch modifier.lowercased() {
            case "ctrl", "control": "⌃"
            case "alt", "option": "⌥"
            case "shift": "⇧"
            case "cmd", "command": "⌘"
            default: modifier
            }
        }.joined()
        let displayedKey = switch key.uppercased() {
        case "UP": "↑"
        case "DOWN": "↓"
        case "LEFT": "←"
        case "RIGHT": "→"
        case "SPACE": "Space"
        case "RETURN": "↩"
        case "TAB": "⇥"
        default: key.uppercased()
        }
        return symbols + displayedKey
    }
}

@MainActor
private final class SettingsPageButton: NSButton {
    private let pageIcon = NSImageView()
    private let pageTitle = NSTextField(labelWithString: "")
    private var pointerInside = false
    private var pointerTrackingArea: NSTrackingArea?

    var isPageSelected = false {
        didSet { needsDisplay = true }
    }

    func updateTitle(_ title: String) {
        pageTitle.stringValue = title
        pageIcon.image?.accessibilityDescription = title
    }

    init(title: String, symbol: String, target: AnyObject?, action: Selector?) {
        super.init(frame: .zero)
        self.target = target
        self.action = action
        self.title = ""
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 8

        pageIcon.image = NSImage(
            systemSymbolName: symbol,
            accessibilityDescription: title
        )?.withSymbolConfiguration(.init(pointSize: 20, weight: .medium))
        pageIcon.imageScaling = .scaleProportionallyDown
        pageIcon.translatesAutoresizingMaskIntoConstraints = false
        pageIcon.widthAnchor.constraint(equalToConstant: 26).isActive = true
        pageIcon.heightAnchor.constraint(equalToConstant: 23).isActive = true

        pageTitle.stringValue = title
        pageTitle.alignment = .center
        pageTitle.translatesAutoresizingMaskIntoConstraints = false

        let content = NSStackView(views: [pageIcon, pageTitle])
        content.orientation = .vertical
        content.alignment = .centerX
        content.spacing = 3
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.centerXAnchor.constraint(equalTo: centerXAnchor),
            content.centerYAnchor.constraint(equalTo: centerYAnchor),
            content.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 6),
            content.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -6),
            content.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 10),
            content.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -10)
        ])
    }

    required init?(coder: NSCoder) {
        nil
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        super.updateLayer()
        let accent = NSColor.controlAccentColor
        let backgroundColor: NSColor = if isPageSelected {
            accent.withAlphaComponent(0.12)
        } else if pointerInside {
            NSColor.unemphasizedSelectedContentBackgroundColor.withAlphaComponent(0.34)
        } else {
            .clear
        }
        layer?.backgroundColor = backgroundColor.cgColor
        layer?.borderWidth = 0
        let color = isPageSelected ? accent : NSColor.secondaryLabelColor
        pageIcon.contentTintColor = color
        pageTitle.font = .systemFont(ofSize: 12, weight: isPageSelected ? .semibold : .medium)
        pageTitle.textColor = color
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, isEnabled, super.hitTest(point) != nil else { return nil }
        return self
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let pointerTrackingArea { removeTrackingArea(pointerTrackingArea) }
        let trackingArea = NSTrackingArea(
            rect: bounds,
            options: [.activeInKeyWindow, .mouseEnteredAndExited, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(trackingArea)
        pointerTrackingArea = trackingArea
    }

    override func mouseEntered(with event: NSEvent) {
        pointerInside = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        pointerInside = false
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

@MainActor
private final class SettingsPageScrollView: NSScrollView {}

@MainActor
private final class SettingsPageStackView: NSStackView {}

@MainActor
private final class FlippedSettingsDocumentView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
private final class WeakReference<Value: AnyObject> {
    weak var value: Value?
    init(_ value: Value) { self.value = value }
}

private class SettingsCardView: NSView {
    init(cornerRadius: CGFloat) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.borderWidth = 0.5
    }

    required init?(coder: NSCoder) {
        nil
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        super.updateLayer()
        layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
        layer?.borderColor = NSColor.separatorColor.cgColor
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

@MainActor
private final class SettingsCardStackView: NSStackView {
    var cornerRadius: CGFloat = 8 {
        didSet { layer?.cornerRadius = cornerRadius }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.borderWidth = 0.5
    }

    required init?(coder: NSCoder) {
        nil
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        super.updateLayer()
        layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
        layer?.borderColor = NSColor.separatorColor.cgColor
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

@MainActor
private final class HotkeyTableCellView: NSTableCellView {
    weak var recorder: HotkeyRecorderButton?
}

@MainActor
private final class HotkeyTableRowView: NSTableRowView {
    private let separator = CALayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.addSublayer(separator)
    }

    required init?(coder: NSCoder) { nil }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        super.updateLayer()
        layer?.backgroundColor = NSColor.clear.cgColor
        separator.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.55).cgColor
    }

    override func layout() {
        super.layout()
        separator.frame = CGRect(x: 12, y: 0, width: max(0, bounds.width - 24), height: 0.5)
    }

    override func drawSelection(in dirtyRect: NSRect) {}
}

@MainActor
private final class SettingsIconWell: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.borderWidth = 0.5
    }

    required init?(coder: NSCoder) { nil }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        super.updateLayer()
        layer?.backgroundColor = NSColor.unemphasizedSelectedContentBackgroundColor
            .withAlphaComponent(0.28).cgColor
        layer?.borderColor = NSColor.separatorColor.cgColor
    }
}

private extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}

private extension NSView {
    func descendants<T: NSView>(ofType type: T.Type) -> [T] {
        subviews.flatMap { child -> [T] in
            let current = (child as? T).map { [$0] } ?? []
            return current + child.descendants(ofType: type)
        }
    }
}

@MainActor private final class FanMonitoringCards: NSView {
    private final class Document: NSView { override var isFlipped: Bool { true } }
    private let scroll = NSScrollView()
    private let document = Document()
    private var orderedCards: [NSView] = []
    private var columns: Int { max(1, Int(max(bounds.width, 220) / 220)) }
    private var rows: Int { (orderedCards.count + columns - 1) / columns }
    private func height(_ rows: Int) -> CGFloat { rows == 0 ? 0 : CGFloat(rows) * 68 + CGFloat(rows - 1) * 8 }
    override init(frame: NSRect) {
        super.init(frame: frame)
        scroll.documentView = document
        scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay; scroll.drawsBackground = false
        addSubview(scroll)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: height(min(2, rows)))
    }
    override func layout() {
        super.layout()
        let origin = scroll.contentView.bounds.origin
        scroll.frame = bounds
        let width = max(0, (bounds.width - CGFloat(columns - 1) * 8) / CGFloat(columns))
        document.setFrameSize(NSSize(width: bounds.width, height: height(rows)))
        for (index, card) in orderedCards.enumerated() {
            card.frame = NSRect(x: CGFloat(index % columns) * (width + 8), y: CGFloat(index / columns) * 76, width: width, height: 68)
        }
        scroll.contentView.scroll(to: NSPoint(x: 0, y: min(origin.y, max(0, document.bounds.height - bounds.height))))
        scroll.reflectScrolledClipView(scroll.contentView)
    }
    override func setFrameSize(_ newSize: NSSize) {
        let oldColumns = columns
        super.setFrameSize(newSize)
        if oldColumns != columns { invalidateIntrinsicContentSize() }
    }
    func setCards(_ views: [NSView]) {
        guard orderedCards != views else { return }
        for view in orderedCards where !views.contains(view) { view.removeFromSuperview() }
        for view in views where view.superview !== document { document.addSubview(view) }
        orderedCards = views; invalidateIntrinsicContentSize(); needsLayout = true
    }
}

@MainActor private var fanCreationActionKey: UInt8 = 0
@MainActor private final class FanRuleCreationAction: NSObject {
    private let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    @objc func invoke() { action() }
}

private final class FanCurveEditor: NSView {
    private var rule: FanRule
    var onChange: ((FanRule) -> Void)?
    var onDelete: (() -> Void)?
    private var snapshot: FanSnapshot?
    private let enabled = NSSwitch()
    @objc private func enableChanged() { rule.enabled = enabled.state == .on; onChange?(rule) }
    @objc private func deleteRule() { onDelete?() }
    private var choiceSignature: [String] = []
    func update(snapshot: FanSnapshot?) {
        let previousTemperature = self.snapshot?.ruleReadings[rule.sensor]
        let previousFan = self.snapshot?.fans.first { $0.id == rule.fan }
        self.snapshot = snapshot
        let keys = Array(Set(snapshot?.descriptors.keys.map { $0 } ?? []).union(snapshot?.ruleReadings.keys.map { $0 } ?? []).union(FanReadPlan.aggregates)).sorted()
        let signature = keys.map { key in
            "\(key)|\(snapshot?.descriptors[key]?.displayName ?? "")|\(snapshot?.ruleReadings[key] == nil)"
        } + (snapshot?.fans.map { "\($0.id)|\($0.name ?? "")" } ?? [])
        if choiceSignature != signature {
            choiceSignature = signature
            sensor.removeAllItems()
            for key in keys.sorted(by: { (snapshot?.descriptors[$0]?.area ?? "Aggregate", $0) < (snapshot?.descriptors[$1]?.area ?? "Aggregate", $1) }) {
                let descriptor = snapshot?.descriptors[key]
                sensor.addItem(withTitle: (descriptor.map { "\($0.area) · \($0.displayName) · \($0.id)" } ?? FanSensorMetadata.name(key)) + (snapshot?.ruleReadings[key] == nil ? " (unavailable)" : ""))
                sensor.lastItem?.representedObject = key
                let provenance = ["CPU", "Highest CPU"].contains(key) ? "Highest valid CPU; winner: \(snapshot?.highestCPU?.key ?? "unavailable")" : (key.hasPrefix("HID:") ? "IOHID Product + LocationID" : "AppleSMC firmware key / aggregate")
                sensor.lastItem?.toolTip = "ID: \(key) · \(provenance)"
            }
            if !keys.contains(rule.sensor) { sensor.addItem(withTitle: rule.sensor + " (unavailable)"); sensor.lastItem?.representedObject = rule.sensor }
            for item in sensor.itemArray where item.representedObject == nil { item.representedObject = item.title }
            sensor.select(sensor.itemArray.first { ($0.representedObject as? String) == rule.sensor })
            fan.removeAllItems()
            for reading in snapshot?.fans ?? [] {
                fan.addItem(withTitle: reading.name.map { "\($0) (\(reading.id))" } ?? "Fan \(reading.id)")
                fan.lastItem?.representedObject = reading.id
            }
            if !fan.itemArray.contains(where: { ($0.representedObject as? Int) == rule.fan }) { fan.addItem(withTitle: "Fan \(rule.fan) (unavailable)"); fan.lastItem?.representedObject = rule.fan }
            fan.select(fan.itemArray.first { ($0.representedObject as? Int) == rule.fan })
            fan.isEnabled = false
            fan.toolTip = "Fan assignment is fixed. Delete this rule to assign another fan."
        }
        let requested = snapshot?.ruleReadings[rule.sensor].flatMap { rule.demand(at: $0) }
        let effective = snapshot?.acceptedDemands[rule.fan]
        let status: String
        if !rule.enabled { status = L10n.tr("Disabled", zh: "已禁用") }
        else if requested == nil { status = L10n.tr("Awaiting sensor", zh: "等待传感器") }
        else if snapshot?.controlEnabled != true { status = snapshot?.controlStatus ?? L10n.tr("Awaiting helper", zh: "等待 Helper") }
        else if let effective, let requested { status = effective > requested ? L10n.tr("Shadowed by a higher rule", zh: "被更高优先级规则覆盖") : L10n.tr("Active", zh: "运行中") }
        else { status = snapshot?.controlStatus ?? L10n.tr("Awaiting batch", zh: "等待下发") }
        statusCaption = L10n.format(
            "%@ · Requested %@ · Effective %@",
            zh: "%@ · 请求 %@ · 生效 %@",
            status,
            requested.map { String(format: "%.0f%%", $0) } ?? "—",
            effective.map { String(format: "%.0f%%", $0) } ?? "—"
        )
        // A drag shows the dragged point; the status caption returns on mouseUp.
        if !isDragging, caption.stringValue != statusCaption { caption.stringValue = statusCaption }
        caption.toolTip = L10n.tr(
            "Effective demand is the maximum across enabled rules for this fan. Accepted batch does not prove exclusive firmware ownership.",
            zh: "生效值为该风扇所有已启用规则中的最大值。批次被接受不代表独占固件控制权。"
        )
        let currentFan = snapshot?.fans.first { $0.id == rule.fan }
        if previousTemperature != snapshot?.ruleReadings[rule.sensor] || previousFan?.minimum != currentFan?.minimum || previousFan?.maximum != currentFan?.maximum { needsDisplay = true }
    }
    private var selected: Int?
    private var selectedHandle: (Int, Bool)?
    private var statusCaption = ""
    private var isDragging = false
    private let sensor = NSPopUpButton()
    private let fan = NSPopUpButton()
    private let caption = NSTextField(labelWithString: "")
    private let easing = NSPopUpButton()
    private let deleteButton = NSButton(title: L10n.tr("Delete", zh: "删除"), target: nil, action: nil)
    init(rule: FanRule) {
        self.rule = rule
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(greaterThanOrEqualToConstant: 600).isActive = true
        heightAnchor.constraint(equalToConstant: 280).isActive = true
        update(snapshot: nil)
        for popup in [sensor, fan] { popup.target = self; popup.action = #selector(selectionChanged); addSubview(popup) }
        enabled.state = rule.enabled ? .on : .off; enabled.target = self; enabled.action = #selector(enableChanged)
        enabled.frame = NSRect(x: 450, y: 218, width: 42, height: 26); addSubview(enabled)
        deleteButton.target = self; deleteButton.action = #selector(deleteRule)
        deleteButton.frame = NSRect(x: 585, y: 218, width: 80, height: 26); addSubview(deleteButton)
        addSubview(caption)
        easing.addItems(withTitles: [
            L10n.tr("Linear", zh: "线性"),
            L10n.tr("Ease in", zh: "缓入"),
            L10n.tr("Ease out", zh: "缓出"),
            L10n.tr("Smooth", zh: "平滑")
        ])
        easing.target = self; easing.action = #selector(easingChanged)
        addSubview(easing)
        easing.frame = NSRect(x: 320, y: 218, width: 120, height: 26)
        sensor.frame = NSRect(x: 45, y: 218, width: 140, height: 26)
        fan.frame = NSRect(x: 195, y: 218, width: 110, height: 26)
        caption.frame = NSRect(x: 45, y: 201, width: 400, height: 15)
        caption.font = .systemFont(ofSize: 11)
        caption.stringValue = "20–110 °C · 0–100% · cubic Bezier"
    }
    override func layout() {
        super.layout()
        for control in [sensor, fan, easing] { var frame = control.frame; frame.origin.y = bounds.height - 32; control.frame = frame }
        enabled.setFrameOrigin(NSPoint(x: 450, y: bounds.height - 32))
        deleteButton.setFrameOrigin(NSPoint(x: bounds.width - 95, y: bounds.height - 32))
        caption.frame = NSRect(x: 48, y: bounds.height - 65, width: bounds.width - 65, height: 28)
    }
    required init?(coder: NSCoder) { nil }
    @objc private func selectionChanged() {
        rule.sensor = sensor.selectedItem?.representedObject as? String ?? rule.sensor

        needsDisplay = true
        onChange?(rule)
    }
    @objc private func easingChanged() {
        let pair: (Double, Double)
        switch easing.indexOfSelectedItem {
        case 1: pair = (0, 0.33)
        case 2: pair = (0.67, 1)
        case 3: pair = (0, 1)
        default: pair = (1.0 / 3, 2.0 / 3)
        }
        for index in rule.points.indices {
            rule.points[index].outgoing = pair.0
            rule.points[index].incoming = pair.1
        }
        onChange?(rule); needsDisplay = true
    }
    private func location(_ point: FanCurvePoint) -> NSPoint {
        geometry.location(temperature: point.temperature, percent: point.percent)
    }
    private var geometry: FanPlotGeometry { FanPlotGeometry(bounds: bounds) }
    override func draw(_ dirtyRect: NSRect) {
        let plotRect = geometry.rect
        NSColor.controlBackgroundColor.setFill(); bounds.fill()
        NSColor.separatorColor.setStroke()
        let grid = NSBezierPath()
        for percent in stride(from: 0.0, through: 100, by: 25) {
            let y = geometry.location(temperature: 20, percent: percent).y
            grid.move(to: NSPoint(x: plotRect.minX, y: y)); grid.line(to: NSPoint(x: plotRect.maxX, y: y))
            ("\(Int(percent))%" as NSString).draw(at: NSPoint(x: 4, y: y - 5), withAttributes: [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: NSColor.secondaryLabelColor])
        }
        for temperature in stride(from: 20.0, through: 110, by: 15) {
            let x = geometry.location(temperature: temperature, percent: 0).x
            grid.move(to: NSPoint(x: x, y: plotRect.minY)); grid.line(to: NSPoint(x: x, y: plotRect.maxY))
            ("\(Int(temperature)) °C" as NSString).draw(at: NSPoint(x: x - 14, y: 8), withAttributes: [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: NSColor.secondaryLabelColor])
        }
        if let reading = snapshot?.fans.first(where: { $0.id == rule.fan }) {
            for percent in stride(from: 0.0, through: 100, by: 25) {
                let y = geometry.location(temperature: 20, percent: percent).y
                ("\(Int(reading.rpm(percent: percent))) RPM" as NSString).draw(at: NSPoint(x: plotRect.maxX + 7, y: y - 5), withAttributes: [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: NSColor.secondaryLabelColor])
            }
        }
        grid.stroke()
        if let temperature = snapshot?.ruleReadings[rule.sensor], temperature.isFinite {
            let x = location(.init(temperature: temperature.clamped(to: 20...110), percent: 0)).x
            let marker = NSBezierPath(); marker.move(to: NSPoint(x: x, y: plotRect.minY)); marker.line(to: NSPoint(x: x, y: plotRect.maxY))
            marker.setLineDash([5, 4], count: 2, phase: 0); NSColor.systemOrange.setStroke(); marker.stroke()
            (String(format: "%.1f °C", temperature) as NSString).draw(at: NSPoint(x: min(x + 4, plotRect.maxX - 55), y: plotRect.maxY - 17), withAttributes: [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: NSColor.systemOrange])
        }
        let path = NSBezierPath(); path.lineWidth = 2
        for temperature in stride(from: 20.0, through: 110, by: 0.5) {
            guard let demand = rule.demand(at: temperature) else { continue }
            let p = location(.init(temperature: temperature, percent: demand))
            if path.isEmpty { path.move(to: p) } else { path.line(to: p) }
        }
        NSColor.controlAccentColor.setStroke(); path.stroke()
        NSColor.secondaryLabelColor.setStroke()
        for index in 0..<max(0, rule.points.count - 1) {
            let a = rule.points[index], b = rule.points[index + 1]
            for outgoing in [true, false] {
                let handle = handleLocation(index, outgoing)
                let line = NSBezierPath(); line.move(to: location(outgoing ? a : b)); line.line(to: handle); line.stroke()
                NSColor.secondaryLabelColor.setFill()
                NSBezierPath(rect: NSRect(x: handle.x - 3, y: handle.y - 3, width: 6, height: 6)).fill()
            }
        }
        NSColor.controlAccentColor.setFill()
        for point in rule.points { let p = location(point); NSBezierPath(ovalIn: NSRect(x: p.x - 5, y: p.y - 5, width: 10, height: 10)).fill() }

    }
    private func handleLocation(_ index: Int, _ outgoing: Bool) -> NSPoint {
        let a = rule.points[index], b = rule.points[index + 1]
        let fraction = outgoing ? 1.0 / 3 : 2.0 / 3
        let ordinate = outgoing ? a.outgoing : b.incoming
        return location(.init(temperature: a.temperature + (b.temperature - a.temperature) * fraction,
                              percent: a.percent + (b.percent - a.percent) * ordinate))
    }
    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard geometry.rect.insetBy(dx: -8, dy: -8).contains(p) else { return }
        for index in 0..<max(0, rule.points.count - 1) {
            for outgoing in [true, false] {
                let h = handleLocation(index, outgoing)
                if hypot(h.x - p.x, h.y - p.y) < 7 { selectedHandle = (index, outgoing); return }
            }
        }
        selected = rule.points.indices.min(by: { hypot(location(rule.points[$0]).x - p.x, location(rule.points[$0]).y - p.y) < hypot(location(rule.points[$1]).x - p.x, location(rule.points[$1]).y - p.y) })
        if event.modifierFlags.contains(.option), let selected, rule.points.count > 2 {
            rule.points.remove(at: selected); self.selected = nil; onChange?(rule); needsDisplay = true
        } else if event.clickCount == 2, rule.points.count < 20 {
            let temperature = geometry.reading(at: p).temperature.clamped(to: 20...110)
            guard !rule.points.contains(where: { abs($0.temperature - temperature) < 1 }) else { return }
            rule.points.append(.init(temperature: temperature, percent: rule.demand(at: temperature) ?? 50))
            rule.points.sort { $0.temperature < $1.temperature }; onChange?(rule); needsDisplay = true
        }
    }
    override func mouseDragged(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if let (index, outgoing) = selectedHandle {
            let a = rule.points[index], b = rule.points[index + 1]
            guard b.percent > a.percent else { return }
            let percent = geometry.reading(at: p).percent
            let ordinate = ((percent - a.percent) / (b.percent - a.percent)).clamped(to: 0...1)
            if outgoing { rule.points[index].outgoing = ordinate } else { rule.points[index + 1].incoming = ordinate }
            // Drag updates only the local model; the rule is committed once on mouseUp.
            isDragging = true; needsDisplay = true; return
        }
        guard let selected else { return }
        let lower = selected > 0 ? rule.points[selected - 1].temperature + 1 : 20
        let upper = selected + 1 < rule.points.count ? rule.points[selected + 1].temperature - 1 : 110
        guard lower <= upper else { return }
        rule.points[selected].temperature = geometry.reading(at: p).temperature.clamped(to: lower...upper)
        let minimum = selected > 0 ? rule.points[selected - 1].percent : 0
        let maximum = selected + 1 < rule.points.count ? rule.points[selected + 1].percent : 100
        rule.points[selected].percent = (geometry.reading(at: p).percent).clamped(to: minimum...maximum)
        isDragging = true
        caption.stringValue = String(format: "%.1f °C · %.0f%%", rule.points[selected].temperature, rule.points[selected].percent)
        needsDisplay = true
    }
    override func mouseUp(with event: NSEvent) {
        let committed = isDragging
        isDragging = false; selected = nil; selectedHandle = nil
        if !statusCaption.isEmpty { caption.stringValue = statusCaption }
        if committed { onChange?(rule) }
    }
}

/// Serial I/O owner; UI gets immutable snapshots. No privileged writes occur without a verified XPC peer.
@MainActor
final class FanRuntime: NSObject {
    let monitoringView = NSView()
    var onEnabledChange: ((Bool) -> Void)?
    private let refreshIntervalPicker = NSPopUpButton()
    private var monitoringInterval: TimeInterval {
        let value = UserDefaults.standard.double(forKey: "fanMonitoringRefreshInterval")
        return [1.0, 2.0, 5.0, 10.0].contains(value) ? value : 2
    }
    private let controlIntervalPicker = NSPopUpButton()
    private var controlInterval: TimeInterval {
        let value = UserDefaults.standard.double(forKey: "fanControlSamplingInterval")
        return [1.0, 2.0].contains(value) ? value : 1
    }
    @objc private func changeControlInterval() {
        UserDefaults.standard.set(Double(controlIntervalPicker.selectedTag()), forKey: "fanControlSamplingInterval")
        poll()
    }
    private var lastMonitoringUpdate: TimeInterval?
    @objc private func changeRefreshInterval() {
        UserDefaults.standard.set(Double(refreshIntervalPicker.selectedTag()), forKey: "fanMonitoringRefreshInterval")
        lastMonitoringUpdate = nil
        poll()
    }
    private var settings = FanSettings()
    private var suspended = false
    private var powerObservers: [NSObjectProtocol] = []
    private var controlSampleVersion = FanControlSampleVersion()
    func apply(_ settings: FanSettings) {
        let changed = controlSampleVersion.update(settings)
        self.settings = settings; applying = settings.enabled; toggle.state = settings.enabled ? .on : .off
        if changed {
            latestSnapshot = nil; sampleDate = nil
            restore(); publishUnavailable()
        } else if applying { rulesChanged() }
        poll()
    }
    func start() {
        guard powerObservers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        powerObservers = [
            center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.prepareForSystemSleep() }
            },
            center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.resumeAfterSystemSleep() }
            }
        ]
        verifyHelper()
        startSamplingTimer()
        poll()
    }
    private var powerGeneration = UUID()
    private func prepareForSystemSleep() {
        suspended = true
        powerGeneration = UUID()
        timer?.invalidate(); timer = nil
        latestSnapshot = nil; sampleDate = nil; latestSamplePlan = nil
        lastPollUptime = nil
        restore()
    }
    private func resumeAfterSystemSleep() {
        guard !powerObservers.isEmpty else { return }
        suspended = false
        queue.async { [weak self] in self?.reader.invalidateDiscovery() }
        startSamplingTimer()
        poll()
    }
    private func startSamplingTimer() {
        guard timer == nil, !suspended else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollIfDue() }
        }
        timer?.tolerance = 0.15
    }
    func shutdown(completion: @escaping @Sendable () -> Void = {}) {
        if let proxy = connection?.remoteObjectProxyWithErrorHandler({ _ in completion() }) as? FanHelperProtocol {
            proxy.restore { _ in completion() }
        } else { completion() }
        powerObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }; powerObservers = []
        timer?.invalidate(); timer = nil; applying = false
        let oldConnection = connection
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { oldConnection?.invalidate() }
    }
    private let queue = DispatchQueue(label: "fan.monitor")
    private var timer: Timer?
    private var closeObserver: NSObjectProtocol?
    private let fanCards = FanMonitoringCards()
    private var monitoringVisible = false
    private var areaCards: [String: FanMonitoringCards] = [:]
    private var areaButtons: [String: NSButton] = [:]
    private var expandedAreas: Set<String> = []
    private let sensorSections = NSStackView()
    func setMonitoringVisible(_ visible: Bool) {
        guard monitoringVisible != visible else { return }
        monitoringVisible = visible
        if visible { lastMonitoringUpdate = nil; poll() }
    }
    @objc private func toggleArea(_ sender: NSButton) {
        let area = sender.identifier!.rawValue
        if sender.state == .on { expandedAreas.insert(area) } else { expandedAreas.remove(area) }
        areaCards[area]?.isHidden = sender.state != .on
        lastMonitoringUpdate = nil
        filterSensors(); poll()
    }
    private let showOther = NSButton(checkboxWithTitle: L10n.tr("Show Other sensors", zh: "显示其他传感器"), target: nil, action: nil)
    private let sensorSearch = NSSearchField()
    @objc private func filterSensors() { if monitoringVisible, let snapshot = latestSnapshot { updateReadingCards(snapshot) }; poll() }

    private var readingCards: [String: NSTextField] = [:]
    private let readings = NSTextField(wrappingLabelWithString: L10n.tr("Reading AppleSMC…", zh: "正在读取 AppleSMC…"))
    private let state = NSTextField(wrappingLabelWithString: L10n.tr("Helper unavailable. macOS automatic control.", zh: "Helper 不可用，当前由 macOS 自动控制。"))
    private let toggle = NSSwitch()
    private let serviceStatus = NSTextField(wrappingLabelWithString: L10n.tr("Installed: checking · Running: checking · Authenticated: no", zh: "已安装：检查中 · 运行中：检查中 · 已认证：否"))
    private var helperUpdateRequired = false
    private let helperVersions = NSTextField(wrappingLabelWithString: L10n.tr("Bundled protocol v2 · Checking helper fingerprints…", zh: "内置协议 v2 · 正在校验 Helper 指纹…"))
    private var updateButton: NSButton?
    private var installButton: NSButton?
    private var uninstallButton: NSButton?
    private var retryButton: NSButton?
    private var permissionsLabel: NSTextField?
    private var refreshRowLabel: NSTextField?
    private var controlRowLabel: NSTextField?
    private var enableRuleLabel: NSTextField?
    private var helperCardHeader: NSTextField?
    private var controlCardHeader: NSTextField?
    private var monitoringCardHeader: NSTextField?
    private var managementBusy = false
    private var managementResult: String?
    private var managementButtons: [NSButton] = []
    private var connection: NSXPCConnection?
    private var verified = false
    private var connectionGeneration = UUID()
    private var applying = false
    var onSnapshot: ((FanSnapshot?) -> Void)?
    func refreshEditors() { if monitoringVisible { onSnapshot?(latestSnapshot) }; rulesChanged() }
    private var acceptedDemands: [Int: Double] = [:]
    private var batchStatus = "Awaiting authenticated batch"
    var detectedFanIDs: [Int] { latestSnapshot?.fans.map(\.id) ?? [] }
    private var latestSamplePlan: FanReadPlan?
    private var latestSnapshot: FanSnapshot?
    private var sampleDate: Date?
    func rulesChanged() {
        guard applying, verified, !suspended else { return }
        guard settings.duplicateFanIDs.isEmpty else {
            restore(); state.stringValue = "Duplicate fan assignments: \(settings.duplicateFanIDs). Delete duplicate rules (including disabled rules) to resume control."; return
        }
        guard let snapshot = latestSnapshot, let sampleDate,
              let demands = settings.activeDemands(readings: snapshot.ruleReadings, now: Date(), sampleDate: sampleDate),
              demands.keys.allSatisfy({ id in snapshot.fans.contains { $0.id == id } }) else { restore(); return }
        sendDemands(demands)
    }
    private let reader = FanSMCReader()
    override init() {
        super.init()
        monitoringView.translatesAutoresizingMaskIntoConstraints = false
        fanCards.translatesAutoresizingMaskIntoConstraints = false
        sensorSections.orientation = .vertical; sensorSections.alignment = .leading
        sensorSections.translatesAutoresizingMaskIntoConstraints = false
        readings.isSelectable = true
        let permissions = NSTextField(wrappingLabelWithString: L10n.tr(
            "App updates include a new bundled helper. Update, reinstall, or uninstall below; only these buttons request administrator authorization. Accessibility permission does not grant fan access.",
            zh: "应用更新会包含新的内置 Helper。可在下方更新、重装或卸载，仅这些按钮会请求管理员授权。辅助功能权限不包含风扇控制权限。"
        ))
        permissions.font = .systemFont(ofSize: 11)
        permissionsLabel = permissions
        let setup = NSButton(title: L10n.tr("Install helper…", zh: "安装 Helper…"), target: self, action: #selector(installHelper))
        let reinstall = NSButton(title: L10n.tr("Reinstall…", zh: "重新安装…"), target: self, action: #selector(reinstallHelper))
        installButton = setup
        updateButton = reinstall
        let uninstall = NSButton(title: L10n.tr("Uninstall…", zh: "卸载…"), target: self, action: #selector(uninstallHelper))
        uninstallButton = uninstall
        managementButtons = [setup, reinstall, uninstall]
        let retry = NSButton(title: L10n.tr("Check helper again", zh: "重新检查 Helper"), target: self, action: #selector(retryHelper))
        retryButton = retry
        let actions = NSStackView(views: [setup, reinstall, uninstall, retry])
        actions.orientation = .horizontal
        showOther.target = self; showOther.action = #selector(filterSensors)
        sensorSearch.placeholderString = L10n.tr("Search sensors, raw IDs, or sources", zh: "搜索传感器、原始 ID 或来源")
        sensorSearch.target = self; sensorSearch.action = #selector(filterSensors)
        sensorSearch.sendsSearchStringImmediately = true
        sensorSearch.widthAnchor.constraint(equalToConstant: 400).isActive = true
        for seconds in [1, 2, 5, 10] {
            refreshIntervalPicker.addItem(withTitle: L10n.format("Every %d s", zh: "每 %d 秒", seconds))
            refreshIntervalPicker.lastItem?.tag = seconds
        }
        refreshIntervalPicker.selectItem(withTag: Int(monitoringInterval))
        refreshIntervalPicker.target = self
        refreshIntervalPicker.action = #selector(changeRefreshInterval)
        refreshIntervalPicker.setAccessibilityLabel(L10n.tr("Monitoring refresh interval", zh: "监控刷新间隔"))
        let refreshLabel = NSTextField(labelWithString: L10n.tr("Monitoring refresh", zh: "监控刷新频率"))
        refreshRowLabel = refreshLabel
        let refreshRow = NSStackView(views: [refreshLabel, refreshIntervalPicker])
        for seconds in [1, 2] {
            controlIntervalPicker.addItem(withTitle: L10n.format("Every %d s", zh: "每 %d 秒", seconds))
            controlIntervalPicker.lastItem?.tag = seconds
        }
        controlIntervalPicker.selectItem(withTag: Int(controlInterval))
        controlIntervalPicker.target = self
        controlIntervalPicker.action = #selector(changeControlInterval)
        controlIntervalPicker.setAccessibilityLabel(L10n.tr("Background control sampling interval", zh: "后台控制采样间隔"))
        controlIntervalPicker.toolTip = L10n.tr("Used while enabled rules run. Visible monitoring may require faster sampling.", zh: "在启用规则运行时生效；查看监控页面时可能需要更快采样。")
        let controlLabel = NSTextField(labelWithString: L10n.tr("Background control sampling", zh: "后台控制采样"))
        controlRowLabel = controlLabel
        let controlRow = NSStackView(views: [controlLabel, controlIntervalPicker])
        let filters = NSStackView(views: [showOther, sensorSearch])
        toggle.controlSize = .small
        toggle.setAccessibilityLabel(L10n.tr("Enable Rules", zh: "启用规则"))
        let enableLabel = NSTextField(labelWithString: L10n.tr("Enable Rules", zh: "启用风扇规则"))
        enableRuleLabel = enableLabel
        enableLabel.font = .systemFont(ofSize: 13)
        let enableSpacer = NSView()
        enableSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let enableRow = NSStackView(views: [enableLabel, enableSpacer, toggle])
        enableRow.orientation = .horizontal; enableRow.alignment = .centerY
        for label in [serviceStatus, helperVersions, state, readings] {
            label.font = .systemFont(ofSize: 11)
            label.textColor = .secondaryLabelColor
        }
        readings.textColor = .labelColor
        for control in [setup, reinstall, uninstall, retry] { control.controlSize = .small; control.font = .systemFont(ofSize: NSFont.systemFontSize(for: .small)) }
        for popup in [refreshIntervalPicker, controlIntervalPicker] { popup.controlSize = .small; popup.font = .systemFont(ofSize: NSFont.systemFontSize(for: .small)) }

        let (helperCard, helperHeader) = Self.card(header: L10n.tr("Helper", zh: "Helper 服务"), views: [serviceStatus, helperVersions, actions, permissions], fullWidth: [serviceStatus, helperVersions, permissions])
        let (controlCard, controlHeader) = Self.card(header: L10n.tr("Automatic control", zh: "自动控制"), views: [enableRow, controlRow, state], fullWidth: [enableRow, state])
        let (monitoringCard, monitoringHeader) = Self.card(header: L10n.tr("Monitoring", zh: "实时监控"), views: [refreshRow, readings, fanCards, filters, sensorSections], fullWidth: [readings, fanCards, sensorSections])
        helperCardHeader = helperHeader
        controlCardHeader = controlHeader
        monitoringCardHeader = monitoringHeader
        let stack = NSStackView(views: [helperCard, controlCard, monitoringCard])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false; monitoringView.addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: monitoringView.leadingAnchor), stack.trailingAnchor.constraint(equalTo: monitoringView.trailingAnchor), stack.topAnchor.constraint(equalTo: monitoringView.topAnchor), stack.bottomAnchor.constraint(equalTo: monitoringView.bottomAnchor)])
        for card in [helperCard, controlCard, monitoringCard] {
            card.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        toggle.target = self; toggle.action = #selector(change); toggle.isEnabled = true
    }
    @objc private func change() {
        onEnabledChange?(toggle.state == .on)
    }

    func refreshLocalizedStrings() {
        showOther.title = L10n.tr("Show Other sensors", zh: "显示其他传感器")
        sensorSearch.placeholderString = L10n.tr("Search sensors, raw IDs, or sources", zh: "搜索传感器、原始 ID 或来源")
        installButton?.title = L10n.tr("Install helper…", zh: "安装 Helper…")
        updateButton?.title = helperUpdateRequired ? L10n.tr("Update helper…", zh: "更新 Helper…") : L10n.tr("Reinstall…", zh: "重新安装…")
        uninstallButton?.title = L10n.tr("Uninstall…", zh: "卸载…")
        retryButton?.title = L10n.tr("Check helper again", zh: "重新检查 Helper")
        permissionsLabel?.stringValue = L10n.tr(
            "App updates include a new bundled helper. Update, reinstall, or uninstall below; only these buttons request administrator authorization. Accessibility permission does not grant fan access.",
            zh: "应用更新会包含新的内置 Helper。可在下方更新、重装或卸载，仅这些按钮会请求管理员授权。辅助功能权限不包含风扇控制权限。"
        )
        refreshRowLabel?.stringValue = L10n.tr("Monitoring refresh", zh: "监控刷新频率")
        controlRowLabel?.stringValue = L10n.tr("Background control sampling", zh: "后台控制采样")
        enableRuleLabel?.stringValue = L10n.tr("Enable Rules", zh: "启用风扇规则")
        helperCardHeader?.stringValue = L10n.tr("Helper", zh: "Helper 服务")
        controlCardHeader?.stringValue = L10n.tr("Automatic control", zh: "自动控制")
        monitoringCardHeader?.stringValue = L10n.tr("Monitoring", zh: "实时监控")
        for item in refreshIntervalPicker.itemArray {
            item.title = L10n.format("Every %d s", zh: "每 %d 秒", item.tag)
        }
        for item in controlIntervalPicker.itemArray {
            item.title = L10n.format("Every %d s", zh: "每 %d 秒", item.tag)
        }
        if let snapshot = latestSnapshot {
            updateReadingCards(snapshot)
        }
    }

    /// One Settings card: a section header followed by vertically stacked content.
    private static func card(header: String, views: [NSView], fullWidth: [NSView]) -> (NSView, NSTextField) {
        let title = NSTextField(labelWithString: header)
        title.font = .systemFont(ofSize: 12, weight: .semibold)
        title.textColor = .secondaryLabelColor
        let content = NSStackView(views: [title] + views)
        content.orientation = .vertical; content.alignment = .leading; content.spacing = 8
        content.translatesAutoresizingMaskIntoConstraints = false
        let card = SettingsCardView(cornerRadius: 10)
        card.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: card.topAnchor, constant: 13),
            content.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            content.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            content.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -13)
        ])
        for view in fullWidth {
            view.translatesAutoresizingMaskIntoConstraints = false
            view.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        }
        return (card, title)
    }
    private func restore() {
        acceptedDemands = [:]; batchStatus = "Automatic restoration requested"
        (connection?.remoteObjectProxy as? FanHelperProtocol)?.restore { _ in }
    }
    private func stop() {
        if let closeObserver { NotificationCenter.default.removeObserver(closeObserver); self.closeObserver = nil }
        applying = false; toggle.state = .off; timer?.invalidate(); timer = nil
        restore(); connectionGeneration = UUID(); connection?.invalidate(); connection = nil; verified = false; toggle.isEnabled = false
    }
    @objc private func installHelper() { manage("install") }
    @objc private func reinstallHelper() { manage("reinstall") }
    @objc private func uninstallHelper() { manage("uninstall") }
    private func manage(_ operation: String) {
        guard !managementBusy else { return }
        managementBusy = true
        applying = false; toggle.isEnabled = false
        restore(); connectionGeneration = UUID(); connection?.invalidate(); connection = nil; verified = false
        managementButtons.forEach { $0.isEnabled = false }
        state.stringValue = "Waiting for administrator authorization to \(operation) helper…"
        queue.async { [weak self] in
            let result = FanHelperInstallation.manage(operation)
            DispatchQueue.main.async {
                guard let self else { return }
                self.managementBusy = false
                self.managementButtons.forEach { $0.isEnabled = true }
                self.managementResult = result
                self.verifyHelper()
            }
        }
    }
    @objc private func retryHelper() {
        guard !managementBusy else { return }
        restore(); connectionGeneration = UUID(); connection?.invalidate(); connection = nil; verified = false
        verifyHelper()
    }
    private func verifyHelper() {
        state.stringValue = "Checking helper installation and signature…"
        let generation = UUID(); connectionGeneration = generation
        queue.async { [weak self] in
            let status = FanHelperInstallation.check()
            let running = FanHelperInstallation.runningStatus()
            let installedHash = FanHelperInstallation.fingerprint(FanHelperInstallation.installedPath)
            let bundledHash = FanHelperInstallation.fingerprint(FanHelperInstallation.bundledPath)
            let update = FanHelperUpdatePolicy.needsUpdate(installedHash: installedHash, bundledHash: bundledHash)
            DispatchQueue.main.async {
                guard let self, self.connectionGeneration == generation else { return }
                self.helperUpdateRequired = update
                self.updateButton?.title = update ? L10n.tr("Update helper…", zh: "更新 Helper…") : L10n.tr("Reinstall…", zh: "重新安装…")
                self.helperVersions.stringValue = "Installed: \(installedHash.map { String($0.prefix(12)) } ?? "missing / unverified") · Bundled v2: \(bundledHash.map { String($0.prefix(12)) } ?? "unverified") (CDHash)"
                self.serviceStatus.stringValue = "Installed: \(status == nil ? "verified" : "unavailable or unsafe") · \(running) · Authenticated: no"
                self.toggle.isEnabled = true
                guard status == nil else { self.state.stringValue = [self.managementResult, status].compactMap { $0 }.joined(separator: "\n"); return }
                self.connectHelper()
            }
        }
    }
    private var handshakeGeneration: UUID?
    private func connectHelper() {
        state.stringValue = "Helper installed and signed. Connecting and authenticating…"
        let xpc = NSXPCConnection(machServiceName: FanHelperIdentity.service, options: .privileged)
        xpc.setCodeSigningRequirement(FanHelperIdentity.helperRequirement)
        xpc.remoteObjectInterface = NSXPCInterface(with: FanHelperProtocol.self)
        let generation = UUID(); connectionGeneration = generation
        let lost: @Sendable () -> Void = { [weak self] in DispatchQueue.main.async {
            guard let self, self.connectionGeneration == generation else { return }
            self.verified = false; self.connection?.invalidate(); self.connection = nil; self.toggle.isEnabled = !self.managementBusy
            self.serviceStatus.stringValue = "Installed: verified · Running: check again · Authenticated: no"
            self.state.stringValue = "Helper connection/authentication failed. Check service logs, matching app signature, and supported hardware; then Check helper again."
        } }
        xpc.invalidationHandler = lost; xpc.interruptionHandler = lost
        connection = xpc; xpc.resume()
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self, weak xpc] in
            guard let self, self.connectionGeneration == generation, self.handshakeGeneration != generation else { return }
            xpc?.invalidate(); lost()
        }
        let proxy = xpc.remoteObjectProxyWithErrorHandler { @Sendable _ in lost() } as? FanHelperProtocol
        proxy?.status { @Sendable [weak self] response in DispatchQueue.main.async {
            guard let self, self.connectionGeneration == generation else { return }
            self.handshakeGeneration = generation
            self.helperUpdateRequired = self.helperUpdateRequired || FanHelperUpdatePolicy.needsUpdate(installedHash: "matched", bundledHash: "matched", runningStatus: response)
            self.updateButton?.title = self.helperUpdateRequired ? L10n.tr("Update helper…", zh: "更新 Helper…") : L10n.tr("Reinstall…", zh: "重新安装…")
            self.verified = response == FanHelperUpdatePolicy.protocolStatus && !self.helperUpdateRequired
            self.toggle.isEnabled = true
            self.applying = self.settings.enabled
            self.toggle.state = self.settings.enabled ? .on : .off
            self.rulesChanged()
            self.state.stringValue = [self.managementResult, self.helperUpdateRequired ? "Helper update required. Click Update helper to authorize replacement; automatic fan control remains active. Running protocol: \(response)." : (self.verified ? "Signed helper verified. Enabled rules run automatically while TSMacTools is running." : "Authenticated helper: \(response)")].compactMap { $0 }.joined(separator: "\n")
            self.serviceStatus.stringValue += self.verified ? " → yes (ready-v2 handshake)" : " → yes (control unavailable)"
        } }
    }
    private func publishControl() {
        guard var snapshot = latestSnapshot else { return }
        snapshot.controlEnabled = applying && verified && !suspended
        snapshot.acceptedDemands = acceptedDemands
        snapshot.controlStatus = batchStatus
        latestSnapshot = snapshot
        // Control acknowledgements update state independently; live editors refresh
        // with the next monitoring tick at the user's selected interval.
    }
    private func sendDemands(_ demands: [Int: Double]) {
        let sampleVersion = controlSampleVersion.generation
        let generation = connectionGeneration
        batchStatus = "Awaiting authenticated batch acceptance"
        publishControl()
        let proxy = connection?.remoteObjectProxyWithErrorHandler { @Sendable [weak self] error in
            DispatchQueue.main.async {
                guard let self, self.connectionGeneration == generation else { return }
                self.acceptedDemands = [:]; self.batchStatus = "Error: \(error.localizedDescription)"; self.publishControl()
            }
        } as? FanHelperProtocol
        proxy?.applyDemands(Dictionary(uniqueKeysWithValues: demands.map { (String($0.key), $0.value) })) { @Sendable [weak self] response in
            DispatchQueue.main.async {
                guard let self, self.connectionGeneration == generation, self.controlSampleVersion.accepts(sampleVersion) else { return }
                if response == "ok" {
                    self.acceptedDemands = demands
                    self.batchStatus = "Authenticated batch accepted at \(Date().formatted(date: .omitted, time: .standard))"
                } else {
                    self.restore(); self.batchStatus = response.hasPrefix("error: ") ? "Error: " + String(response.dropFirst(7)) : "Error: \(response)"
                }
                self.state.stringValue = self.batchStatus
                self.publishControl()
            }
        }
    }
    private func publishUnavailable() { if monitoringVisible { onSnapshot?(nil) } }
    private var polling = false
    private func updateReadingCards(_ snapshot: FanSnapshot) {
        let summary = snapshot.fans.isEmpty
            ? L10n.tr("No fans detected", zh: "未检测到风扇")
            : L10n.tr("Live monitoring", zh: "实时监控")
        if readings.stringValue != summary { readings.stringValue = summary }
        var values: [(String, String)] = snapshot.fans.map { fan in
            let fanName = fan.name ?? L10n.format("Fan %d", zh: "风扇 %d", fan.id)
            let modeText = fan.manual.map { $0 ? L10n.tr("Manual", zh: "手动") : L10n.tr("Automatic", zh: "自动") } ?? L10n.tr("Unavailable", zh: "不可用")
            let text = L10n.format(
                "%@ · Actual %d RPM · Target %@ RPM\nMin %d · Max %d RPM · Mode readback: %@",
                zh: "%@ · 当前 %d RPM · 目标 %@ RPM\n最低 %d · 最高 %d RPM · 模式回读：%@",
                fanName,
                Int(fan.current),
                fan.target.map { String(Int($0)) } ?? "—",
                Int(fan.minimum),
                Int(fan.maximum),
                modeText
            )
            return ("fan:\(fan.id)", text)
        }
        for area in Set(snapshot.descriptors.values.map(\.area)).union(["Aggregates"]).sorted() where areaCards[area] == nil {
            let button = NSButton(checkboxWithTitle: area, target: self, action: #selector(toggleArea(_:)))
            button.identifier = NSUserInterfaceItemIdentifier(area)
            let cards = FanMonitoringCards(); cards.translatesAutoresizingMaskIntoConstraints = false; cards.isHidden = true
            areaCards[area] = cards; areaButtons[area] = button
            sensorSections.addArrangedSubview(button); sensorSections.addArrangedSubview(cards)
            cards.widthAnchor.constraint(equalTo: sensorSections.widthAnchor).isActive = true
        }
        for (area, button) in areaButtons { button.isHidden = area == "Other" && showOther.state != .on }
        let query = sensorSearch.stringValue.lowercased()
        let ordered = snapshot.descriptors.values.sorted { ($0.area, $0.displayName, $0.id) < ($1.area, $1.displayName, $1.id) }
        var displayedLogical = Set<String>()
        for descriptor in ordered {
            guard expandedAreas.contains(descriptor.area), descriptor.curated || showOther.state == .on else { continue }
            let detail = "\(descriptor.area) · \(descriptor.displayName) · \(descriptor.id) · \(descriptor.source)"
            guard query.isEmpty || detail.lowercased().contains(query) else { continue }
            let identity = descriptor.source + ":" + descriptor.rawKey
            guard displayedLogical.insert(identity).inserted else { continue }
            let fresh = snapshot.temperatures.filter { snapshot.descriptors[$0.key]?.source == descriptor.source && snapshot.descriptors[$0.key]?.rawKey == descriptor.rawKey }.values.max()
            values.append(("sensor:" + descriptor.id, detail + " · " + (fresh.map { String(format: "%.1f °C", $0) } ?? "Unavailable")))
        }
        if expandedAreas.contains("Aggregates") {
            for key in ["Highest CPU", "Average CPU", "Highest GPU", "Average GPU", "Highest Computer", "Average Computer"] where query.isEmpty || key.lowercased().contains(query) {
                values.append(("aggregate:" + key, key + " · " + ((latestSamplePlan?.areas.contains("Aggregates") == true ? snapshot.ruleReadings[key] : nil).map { String(format: "%.1f °C", $0) } ?? "Unavailable")))
            }
        }
        let keys = Set(values.map { $0.0 })
        for key in Array(readingCards.keys) where !keys.contains(key) {
            readingCards.removeValue(forKey: key)?.removeFromSuperview()
        }
        for (key, value) in values {
            let card: NSTextField
            if let existing = readingCards[key] { card = existing }
            else {
                card = NSTextField(wrappingLabelWithString: "")
                card.isSelectable = true; card.wantsLayer = true
                card.layer?.cornerRadius = 8; card.layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
                card.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
                card.translatesAutoresizingMaskIntoConstraints = true
                readingCards[key] = card
            }
            if card.stringValue != value { card.stringValue = value; card.toolTip = value; card.setAccessibilityLabel(value) }
        }
        fanCards.setCards(values.filter { $0.0.hasPrefix("fan:") }.compactMap { readingCards[$0.0] })
        for (area, cards) in areaCards {
            cards.isHidden = !expandedAreas.contains(area) || (area == "Other" && showOther.state != .on)
            cards.setCards(values.filter { item in
                (area == "Aggregates" && item.0.hasPrefix("aggregate:")) || (item.0.hasPrefix("sensor:") && snapshot.descriptors[String(item.0.dropFirst(7))]?.area == area)
            }.compactMap { readingCards[$0.0] })
        }
    }

    private func currentReadPlan() -> FanReadPlan {
        let visibleAreas = expandedAreas.subtracting(showOther.state == .on ? [] : ["Other"])
        return FanReadPlan(settings: settings, monitoring: monitoringVisible, areas: visibleAreas)
    }
    private var lastPollUptime: TimeInterval?
    private func pollIfDue() {
        let plan = currentReadPlan()
        // Keep control samples comfortably inside the three-second freshness limit.
        // Read-only monitoring can refresh less often; user actions still poll immediately.
        let now = ProcessInfo.processInfo.systemUptime
        guard plan.needsSample else { return }
        let monitoringDemand = monitoringVisible ? monitoringInterval : TimeInterval.infinity
        let controlDemand = plan.sensors.isEmpty ? TimeInterval.infinity : controlInterval
        let interval = min(monitoringDemand, controlDemand)
        guard lastPollUptime.map({ now - $0 >= interval - 0.2 }) ?? true else { return }
        poll()
    }
    private func poll() {
        let plan = currentReadPlan()
        let version = controlSampleVersion.generation
        let powerVersion = powerGeneration
        let started = Date()
        guard !polling, !suspended, plan.needsSample else { return }; polling = true
        lastPollUptime = ProcessInfo.processInfo.systemUptime
        queue.async { [weak self] in
            guard let self else { return }
            // Storage is touched only by this queue; no main-thread IOKit calls.
            let result = Result { try self.reader.snapshot(plan: plan) }
            DispatchQueue.main.async {
                self.polling = false
                guard self.timer != nil, !self.suspended else { return }
                guard powerVersion == self.powerGeneration,
                      self.controlSampleVersion.accepts(version), plan == self.currentReadPlan() else {
                    self.poll(); return
                }
                switch result {
                case let .success(snapshot):
                    self.latestSamplePlan = plan
                    let now = ProcessInfo.processInfo.systemUptime
                    let refreshMonitoring = self.monitoringVisible && (self.lastMonitoringUpdate.map { now - $0 >= self.monitoringInterval - 0.2 } ?? true)
                    self.latestSnapshot = snapshot; self.sampleDate = started
                    if refreshMonitoring {
                        self.lastMonitoringUpdate = now
                        self.updateReadingCards(snapshot)
                        self.onSnapshot?(snapshot)
                    }
                    self.rulesChanged()
                case let .failure(error):
                    if self.monitoringVisible, var unavailable = self.latestSnapshot { unavailable.temperatures = [:]; self.updateReadingCards(unavailable) }
                    self.latestSnapshot = nil; self.sampleDate = nil; self.publishUnavailable(); self.readings.stringValue = error.localizedDescription; self.restore()
                }
            }
        }
    }
}

private final class FanSMCReader: @unchecked Sendable {
    private var smc: AppleSMC?
    private var keys: [String] = []
    private var registry = FanSensorRegistry()
    private var enumeratedAt: TimeInterval = 0
    private var keyCount: Double?
    func invalidateDiscovery() { enumeratedAt = 0 }
    func snapshot(plan: FanReadPlan) throws -> FanSnapshot {
        if smc == nil { smc = try AppleSMC() }
        let opened = smc!
        let now = ProcessInfo.processInfo.systemUptime
        let count = try? opened.read("#KEY").number
        if enumeratedAt == 0 || now - enumeratedAt >= 60 || count != keyCount {
            keys = try opened.keys().filter { key in
                guard FanSensorMetadata.eligible(key), let info = try? opened.metadata(key) else { return false }
                return (info.type == "flt " && info.size == 4) || (info.type == "sp78" && info.size == 2)
            }
            keyCount = count; enumeratedAt = now
        }
        registry.discover(keys: keys)
        let hid = FanHIDReader.read(plan: plan)
        registry.discover(keys: hid.keys)
        var result = try SMCMonitor.snapshot(io: opened, temperatureKeys: plan.keys(in: registry.descriptors).filter { !$0.hasPrefix("HID:") })
        result.temperatures.merge(hid.values) { smc, _ in smc }
        registry.update(&result)
        return result
    }
}

/// Optional read-only private API. Each sample owns its client and all returned CF objects.
private enum FanHIDReader {
    static func read(plan: FanReadPlan) -> (keys: [String], values: [String: Double]) {
        guard let library = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY) else { return ([], [:]) }
        defer { dlclose(library) }
        func symbol<T>(_ name: String, as type: T.Type) -> T? {
            dlsym(library, name).map { unsafeBitCast($0, to: type) }
        }
        typealias Create = @convention(c) (CFAllocator?) -> Unmanaged<CFTypeRef>?
        typealias Match = @convention(c) (CFTypeRef, CFDictionary) -> Void
        typealias Services = @convention(c) (CFTypeRef) -> Unmanaged<CFArray>?
        typealias Property = @convention(c) (CFTypeRef, CFString) -> Unmanaged<CFTypeRef>?
        typealias Event = @convention(c) (CFTypeRef, Int64, Int32, Int64) -> Unmanaged<CFTypeRef>?
        typealias Value = @convention(c) (CFTypeRef, Int32) -> Double
        guard let create = symbol("IOHIDEventSystemClientCreate", as: Create.self),
              let match = symbol("IOHIDEventSystemClientSetMatching", as: Match.self),
              let services = symbol("IOHIDEventSystemClientCopyServices", as: Services.self),
              let property = symbol("IOHIDServiceClientCopyProperty", as: Property.self),
              let event = symbol("IOHIDServiceClientCopyEvent", as: Event.self),
              let value = symbol("IOHIDEventGetFloatValue", as: Value.self),
              let client = create(nil)?.takeRetainedValue() else { return ([], [:]) }
        match(client, ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5] as CFDictionary)
        guard let array = services(client)?.takeRetainedValue() else { return ([], [:]) }
        var discovered: [String] = []
        var samples: [(product: String, location: String?, value: Double)] = []
        for service in (array as [AnyObject]) {
            guard let product = property(service, "Product" as CFString)?.takeRetainedValue() as? String,
                  !product.isEmpty else { continue }
            let location = property(service, "LocationID" as CFString)?.takeRetainedValue() as? NSNumber
            let key = "HID:\(product):\(location?.stringValue ?? "unknown")"
            discovered.append(key)
            guard let descriptor = FanSensorMetadata.descriptors(keys: [key])[key], plan.includes(descriptor),
                  let sample = event(service, 15, 0, 0)?.takeRetainedValue() else { continue }
            let temperature = value(sample, 15 << 16)
            guard FanSensorMetadata.valid(temperature) else { continue }
            samples.append((product, location?.stringValue, temperature))
        }
        return (discovered, FanSensorMetadata.mergeHID(samples))
    }
}

private enum FanHelperInstallation {
    static let installedPath = "/Library/PrivilegedHelperTools/TSMacToolsFanHelper/TSMacToolsFanHelper"
    static var bundledPath: String { Bundle.main.bundleURL.appendingPathComponent("Contents/Library/LaunchServices/TSMacToolsFanHelper").path }
    /// Validate the exact pinned identity before trusting the signed executable's content hash.
    static func fingerprint(_ path: String) -> String? {
        var code: SecStaticCode?, requirement: SecRequirement?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess,
              SecRequirementCreateWithString(FanHelperIdentity.helperRequirement as CFString, [], &requirement) == errSecSuccess,
              let code, let requirement,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), requirement) == errSecSuccess else { return nil }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let dictionary = information as? [String: Any],
              let hash = dictionary[kSecCodeInfoUnique as String] as? Data else { return nil }
        return hash.map { String(format: "%02x", $0) }.joined()
    }

    static func runningStatus() -> String {
        let process = Process(); let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = ["print", "system/" + FanHelperIdentity.service]
        process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
            let output = String(decoding: data, as: UTF8.self)
            if let line = output.split(separator: "\n").first(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("pid = ") }) {
                return "Running: yes (\(line.trimmingCharacters(in: .whitespaces)))"
            }
            let details = output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.hasPrefix("state =") || $0.hasPrefix("last exit code =") || $0.hasPrefix("runs =") }.joined(separator: "; ")
            return process.terminationStatus == 0 ? "Running: no (\(details))" : "Running: status unavailable (launchctl exit \(process.terminationStatus))"
        } catch { return "Running: status unavailable" }
    }
    static func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'" }
    static func manage(_ operation: String) -> String? {
        guard ["install", "reinstall", "uninstall"].contains(operation),
              let helper = Optional(Bundle.main.bundleURL.appendingPathComponent("Contents/Library/LaunchServices/TSMacToolsFanHelper")) else { return "Bundled helper is missing." }
        // Inline fixed bootstrap code is part of the signed application. Never execute
        // a checkout script as root. Verify the copied bytes in root-private staging.
        let script = """
        set -eu
        umask 077
        stage=$(/usr/bin/mktemp -d /private/var/tmp/tsmactools-helper.XXXXXX)
        trap '/bin/rm -rf "$stage"' EXIT
        /usr/bin/install -o root -g wheel -m 700 \(quote(helper.path)) "$stage/helper"
        /usr/bin/codesign --verify --strict -R \(quote("=" + FanHelperIdentity.helperRequirement)) "$stage/helper"
        "$stage/helper" --manage \(quote(operation))
        """
        let escaped = script.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "\n", with: "\\n")
        let source = "do shell script \"" + escaped + "\" with administrator privileges with prompt \"TSMacTools needs permission to " + operation + " its signed fan helper.\""
        var error: NSDictionary?
        guard let appleScript = NSAppleScript(source: source) else { return "Could not prepare administrator authorization." }
        appleScript.executeAndReturnError(&error)
        if let error {
            if (error[NSAppleScript.errorNumber] as? NSNumber)?.intValue == -128 { return "Administrator authorization cancelled. No helper operation was started." }
            return "Helper \(operation) failed: \(error[NSAppleScript.errorMessage] as? String ?? error.description)"
        }
        return nil
    }
    static func check() -> String? {
        let directory = "/Library/PrivilegedHelperTools/TSMacToolsFanHelper"
        let executable = directory + "/TSMacToolsFanHelper"
        let plist = "/Library/LaunchDaemons/local.clearain.MacTools.FanHelper.plist"
        guard FileManager.default.fileExists(atPath: executable) else {
            return "Helper not installed. Click Install helper to authorize installation of the signed bundled helper."
        }
        for path in ["/Library", "/Library/PrivilegedHelperTools", "/Library/LaunchDaemons", directory, executable, plist] {
            var info = stat()
            guard lstat(path, &info) == 0, info.st_uid == 0, info.st_mode & 0o022 == 0,
                  info.st_mode & S_IFMT != S_IFLNK else {
                return "Helper installation has unsafe ownership or permissions. Use Reinstall after repairing unsafe paths."
            }
        }
        for (path, rule) in [(executable, FanHelperIdentity.helperRequirement)] {
            var code: SecStaticCode?, requirement: SecRequirement?
            guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess,
                  SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
                  let code, let requirement,
                  SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), requirement) == errSecSuccess else {
                return "Helper signature is missing or does not match the required SurTeamCode certificate and identifier. Reinstall the signed bundled helper."
            }
        }
        return nil
    }
}

private struct SettingsSaveCancelled: LocalizedError {
    var errorDescription: String? { "The settings change was cancelled before it was saved." }
}

/// The store is only used from the serial settings-save queue after handoff.
private final class SettingsStoreBox: @unchecked Sendable {
    let store: UserConfigurationStore
    init(_ store: UserConfigurationStore) { self.store = store }
}

/// Set on the main actor when recording ends; read by the background save mutation.
private final class RecorderCommitCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }
}

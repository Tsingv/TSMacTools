import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import MacToolsCore
import Observation
import SwiftData
import UserNotifications

// MARK: - System Probe

@MainActor
enum TrackingSystemProbe {
    static var isAccessibilityTrusted: Bool { AXIsProcessTrusted() }

    static func requestAccessibility() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    static var frontmostApplication: NSRunningApplication? {
        NSWorkspace.shared.frontmostApplication
    }

    static func focusedWindowTitle(pid: pid_t) -> String? {
        guard AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)

        var window: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &window) == .success,
              let window, CFGetTypeID(window) == AXUIElementGetTypeID() else { return nil }

        var title: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window as! AXUIElement, kAXTitleAttribute as CFString, &title) == .success,
              let title = title as? String else { return nil }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static var secondsSinceLastInput: TimeInterval {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }

    static func appStoreCategory(bundleID: String) -> String? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID),
              let type = Bundle(url: url)?.object(forInfoDictionaryKey: "LSApplicationCategoryType") as? String,
              type.hasPrefix("public.app-category.") else { return nil }
        return String(type.dropFirst("public.app-category.".count))
    }
}

// MARK: - Browser URL Provider

enum BrowserURLScripts {
    static let safari: Set<String> = ["com.apple.Safari", "com.apple.SafariTechnologyPreview"]
    static let chromium: Set<String> = [
        "com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.dev", "com.google.Chrome.canary",
        "com.microsoft.edgemac", "com.microsoft.edgemac.Beta", "com.microsoft.edgemac.Dev",
        "com.brave.Browser", "com.brave.Browser.beta", "com.vivaldi.Vivaldi",
        "com.operasoftware.Opera", "com.operasoftware.OperaGX",
        "company.thebrowser.Browser", "company.thebrowser.dia", "ai.perplexity.comet", "org.chromium.Chromium",
    ]
    static let privateMarker = "__tsmactools_private__"

    static func isSupported(_ bundleID: String) -> Bool {
        safari.contains(bundleID) || chromium.contains(bundleID)
    }

    static func script(for bundleID: String) -> String? {
        if safari.contains(bundleID) {
            return """
            tell application id "\(bundleID)"
                if (count of windows) = 0 then return ""
                return URL of current tab of front window
            end tell
            """
        }
        if chromium.contains(bundleID) {
            return """
            tell application id "\(bundleID)"
                if (count of windows) = 0 then return ""
                set w to front window
                try
                    if mode of w is "incognito" then return "\(privateMarker)"
                end try
                return URL of active tab of w
            end tell
            """
        }
        return nil
    }
}

enum BrowserURLResult: Equatable, Sendable {
    case url(String)
    case privateWindow
    case unavailable
}

struct BrowserURLProvider: Sendable {
    var timeout: Duration = .seconds(2)

    func currentURL(bundleID: String) async -> BrowserURLResult {
        guard let source = BrowserURLScripts.script(for: bundleID) else { return .unavailable }
        guard let output = await run(source) else { return .unavailable }
        if output == BrowserURLScripts.privateMarker { return .privateWindow }
        return output.isEmpty ? .unavailable : .url(output)
    }

    private func run(_ source: String) async -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", source]
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice

        return await withCheckedContinuation { continuation in
            process.terminationHandler = { process in
                let data = stdout.fileHandleForReading.readDataToEndOfFile()
                guard process.terminationStatus == 0 else {
                    continuation.resume(returning: nil)
                    return
                }
                let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                continuation.resume(returning: text)
            }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                continuation.resume(returning: nil)
                return
            }
            let timeout = self.timeout
            Task.detached {
                try? await Task.sleep(for: timeout)
                if process.isRunning { process.terminate() }
            }
        }
    }
}

// MARK: - Event-Driven Window Observer

@MainActor
final class WindowEventObserver {
    enum Event {
        case appActivated
        case windowChanged
        case titleChanged(bundleID: String)
    }

    var onEvent: ((Event) -> Void)?

    private var workspaceToken: NSObjectProtocol?
    private var observer: AXObserver?
    private var appElement: AXUIElement?
    private var windowElement: AXUIElement?
    private var bundleID: String?
    private var titleMuted = false

    func start() {
        workspaceToken = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.observeFrontmostApp()
                self?.onEvent?(.appActivated)
            }
        }
        observeFrontmostApp()
    }

    func stop() {
        if let workspaceToken { NSWorkspace.shared.notificationCenter.removeObserver(workspaceToken) }
        workspaceToken = nil
        detach()
    }

    func refresh() {
        observeFrontmostApp()
    }

    func muteTitle() {
        guard !titleMuted, let observer, let windowElement else { return }
        AXObserverRemoveNotification(observer, windowElement, kAXTitleChangedNotification as CFString)
        titleMuted = true
    }

    func unmuteTitle() {
        guard titleMuted else { return }
        titleMuted = false
        observeTitle(of: windowElement)
    }

    private func observeFrontmostApp() {
        detach()
        guard AXIsProcessTrusted(),
              let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }

        var created: AXObserver?
        let callback: AXObserverCallback = { _, element, notification, refcon in
            guard let refcon else { return }
            let observer = Unmanaged<WindowEventObserver>.fromOpaque(refcon).takeUnretainedValue()
            let name = notification as String
            MainActor.assumeIsolated { observer.handle(name, element: element) }
        }
        guard AXObserverCreate(app.processIdentifier, callback, &created) == .success, let created else { return }

        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.5)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        AXObserverAddNotification(created, element, kAXFocusedWindowChangedNotification as CFString, refcon)
        AXObserverAddNotification(created, element, kAXMainWindowChangedNotification as CFString, refcon)
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .defaultMode)

        observer = created
        appElement = element
        bundleID = app.bundleIdentifier
        observeTitle(of: focusedWindow(of: element))
    }

    private func observeTitle(of window: AXUIElement?) {
        guard let observer else { return }
        if let windowElement, !titleMuted {
            AXObserverRemoveNotification(observer, windowElement, kAXTitleChangedNotification as CFString)
        }
        windowElement = window
        guard let window, !titleMuted else { return }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        AXObserverAddNotification(observer, window, kAXTitleChangedNotification as CFString, refcon)
    }

    private func handle(_ notification: String, element: AXUIElement) {
        switch notification {
        case kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification:
            guard let appElement else { return }
            observeTitle(of: focusedWindow(of: appElement))
            onEvent?(.windowChanged)
        case kAXTitleChangedNotification:
            onEvent?(.titleChanged(bundleID: bundleID ?? ""))
        default:
            break
        }
    }

    private func focusedWindow(of app: AXUIElement) -> AXUIElement? {
        var window: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &window) == .success,
              let window, CFGetTypeID(window) == AXUIElementGetTypeID() else { return nil }
        return (window as! AXUIElement)
    }

    private func detach() {
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        }
        observer = nil
        appElement = nil
        windowElement = nil
        bundleID = nil
        titleMuted = false
    }
}

// MARK: - Activity Tracker

@MainActor
@Observable
final class ActivityTracker {
    private(set) var current: ActivityContext?
    private(set) var currentCategory: CategoryDefinition?
    private(set) var isSuspendedBySystem = false

    @ObservationIgnored var heartbeat: TimeInterval = 60
    @ObservationIgnored var awayCheckInterval: TimeInterval = 10
    @ObservationIgnored private var listeners: [(TrackerSample) -> Void] = []
    @ObservationIgnored private let modelContext: ModelContext
    @ObservationIgnored private let classifier: ClassificationService
    @ObservationIgnored private let preferences: TimeTrackingPreferences
    @ObservationIgnored private let urlProvider: BrowserURLProvider
    @ObservationIgnored private var machine = TrackingStateMachine()
    @ObservationIgnored private var openSegment: ActivitySegment?
    @ObservationIgnored private let events = WindowEventObserver()
    @ObservationIgnored private var throttle = TitleChangeThrottle()
    @ObservationIgnored private var deferredTitle: (app: String, task: Task<Void, Never>)?
    @ObservationIgnored private var wakeTask: Task<Void, Never>?
    @ObservationIgnored private var nextWake: Date?
    @ObservationIgnored private var isSampling = false
    @ObservationIgnored private var needsSample = false
    @ObservationIgnored private var hadAccessibility = false
    @ObservationIgnored private var isRunning = false
    @ObservationIgnored private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    @ObservationIgnored private var lastSave = Date.distantPast
    @ObservationIgnored private var browserCache: (bundleID: String, title: String?, result: BrowserURLResult)?

    init(
        modelContext: ModelContext,
        classifier: ClassificationService,
        preferences: TimeTrackingPreferences,
        urlProvider: BrowserURLProvider = BrowserURLProvider()
    ) {
        self.modelContext = modelContext
        self.classifier = classifier
        self.preferences = preferences
        self.urlProvider = urlProvider
    }

    func addListener(_ listener: @escaping (TrackerSample) -> Void) {
        listeners.append(listener)
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        machine.maxTickGap = heartbeat * 2.5
        observeSystemEvents()
        observePauseSetting()
        events.onEvent = { [weak self] event in self?.handle(event) }
        events.start()
        hadAccessibility = TrackingSystemProbe.isAccessibilityTrusted
        sampleSoon()
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        wakeTask?.cancel()
        wakeTask = nil
        deferredTitle?.task.cancel()
        deferredTitle = nil
        events.stop()
        apply(machine.suspend(at: .now), category: nil)
        for (center, token) in observers { center.removeObserver(token) }
        observers.removeAll()
    }

    func requestSample(after seconds: TimeInterval) {
        scheduleWake(at: Date().addingTimeInterval(seconds))
    }

    private func handle(_ event: WindowEventObserver.Event) {
        switch event {
        case .appActivated, .windowChanged:
            if let deferred = deferredTitle {
                deferred.task.cancel()
                throttle.cancelPending(app: deferred.app)
                deferredTitle = nil
            }
            sampleSoon()
        case .titleChanged(let app):
            switch throttle.titleChanged(app: app, at: .now) {
            case .handleNow:
                sampleSoon()
            case .ignore:
                break
            case .deferUntil(let date):
                events.muteTitle()
                let task = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(max(0, date.timeIntervalSinceNow)))
                    guard !Task.isCancelled, let self else { return }
                    self.throttle.deferredHandled(app: app, at: .now)
                    self.deferredTitle = nil
                    self.events.unmuteTitle()
                    self.sampleSoon()
                }
                deferredTitle = (app, task)
            }
        }
    }

    private func sampleSoon() {
        guard isRunning else { return }
        if isSampling {
            needsSample = true
            return
        }
        isSampling = true
        Task { [weak self] in
            guard let self else { return }
            repeat {
                self.needsSample = false
                await self.tick()
            } while self.needsSample
            self.isSampling = false
        }
    }

    private func scheduleWake(at date: Date) {
        guard isRunning else { return }
        if let nextWake, wakeTask != nil, nextWake <= date { return }
        nextWake = date
        wakeTask?.cancel()
        wakeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, date.timeIntervalSinceNow)))
            guard !Task.isCancelled, let self else { return }
            self.wakeTask = nil
            self.nextWake = nil
            self.sampleSoon()
        }
    }

    private func observePauseSetting() {
        withObservationTracking {
            _ = preferences.trackingPaused
            _ = preferences.trackingEnabled
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.sampleSoon()
                self?.observePauseSetting()
            }
        }
    }

    private func tick() async {
        guard preferences.trackingEnabled, !preferences.trackingPaused, !isSuspendedBySystem else {
            suspend()
            return
        }
        let trusted = TrackingSystemProbe.isAccessibilityTrusted
        if trusted && !hadAccessibility { events.refresh() }
        hadAccessibility = trusted
        let idleSeconds = TrackingSystemProbe.secondsSinceLastInput
        let isOwnApp = TrackingSystemProbe.frontmostApplication?.bundleIdentifier == Bundle.main.bundleIdentifier
        var context = isOwnApp ? nil : await captureContext()

        guard preferences.trackingEnabled, !preferences.trackingPaused, !isSuspendedBySystem else {
            suspend()
            return
        }

        var category: CategoryDefinition?
        var classification: (categoryKey: String, source: ClassificationSource)?
        if let captured = context {
            let result = classifier.classify(captured)
            let definition = classifier.category(result.categoryKey)
            if definition.isDoNotTrack {
                context = nil
            } else {
                classification = result
                category = definition
            }
        }

        let now = Date()
        machine.idleThreshold = TimeInterval(preferences.idleThresholdMinutes * 60)
        let effects = machine.tick(
            now: now,
            context: context,
            idleSeconds: idleSeconds,
            idleExempt: category?.isMeeting ?? false
        )
        apply(effects, category: classification)

        let isAway = isOwnApp ? idleSeconds >= machine.idleThreshold : machine.current == nil
        if isOwnApp {
            if isAway { current = nil; currentCategory = nil }
            broadcast(TrackerSample(date: now, context: nil, category: nil, isAway: isAway, isOwnApp: true, idleSeconds: idleSeconds))
        } else {
            current = machine.current == nil ? nil : context
            currentCategory = machine.current == nil ? nil : category
            broadcast(TrackerSample(date: now, context: current, category: currentCategory, isAway: isAway, idleSeconds: idleSeconds))
        }

        if now.timeIntervalSince(lastSave) > 30 {
            try? modelContext.save()
            lastSave = now
        }

        var next = now.addingTimeInterval(heartbeat)
        if isAway {
            next = now.addingTimeInterval(awayCheckInterval)
        } else if !(category?.isMeeting ?? false) {
            let untilIdle = machine.idleThreshold - idleSeconds
            next = min(next, now.addingTimeInterval(max(1, untilIdle + 1)))
        }
        scheduleWake(at: next)
    }

    private func suspend() {
        apply(machine.suspend(at: .now), category: nil)
        if isSuspendedBySystem || !preferences.trackingEnabled {
            current = nil
            currentCategory = nil
        }
        broadcast(TrackerSample(date: .now, context: nil, category: nil, isAway: true))
    }

    private func captureContext() async -> ActivityContext? {
        guard let app = TrackingSystemProbe.frontmostApplication,
              let bundleID = app.bundleIdentifier,
              bundleID != "com.apple.loginwindow",
              bundleID != "com.apple.ScreenSaver.Engine",
              !preferences.excludedBundleIDs.contains(bundleID) else { return nil }

        var title = TrackingSystemProbe.focusedWindowTitle(pid: app.processIdentifier).map(ActivityBlock.stripStatusPrefix)
        var url: String?

        if preferences.trackBrowserURLs, BrowserURLScripts.isSupported(bundleID) {
            switch await browserURL(bundleID: bundleID, title: title) {
            case .privateWindow: return nil
            case .url(let value): url = ActivityContext.isWebURL(value) ? value : nil
            case .unavailable: break
            }
        }

        let domain = url.flatMap(ActivityContext.domain(from:))
        if let domain, preferences.excludedDomains.contains(where: { domain == $0 || domain.hasSuffix("." + $0) }) {
            return nil
        }
        if preferences.urlHostOnly { url = url.map(ActivityContext.hostOnly) }
        if preferences.stripTitles { title = nil }

        return ActivityContext(
            bundleID: bundleID,
            appName: app.localizedName ?? bundleID,
            title: title,
            url: url,
            domain: domain
        )
    }

    private func browserURL(bundleID: String, title: String?) async -> BrowserURLResult {
        if let cache = browserCache, cache.bundleID == bundleID, cache.title == title {
            return cache.result
        }
        let result = await urlProvider.currentURL(bundleID: bundleID)
        browserCache = (bundleID, title, result)
        return result
    }

    private func apply(_ effects: [TrackerEffect], category: (categoryKey: String, source: ClassificationSource)?) {
        for effect in effects {
            switch effect {
            case .open(let context, let date):
                let segment = ActivitySegment(
                    context: context,
                    start: date,
                    categoryKey: category?.categoryKey ?? CategoryDefinition.uncategorizedKey,
                    source: category?.source ?? .pending
                )
                modelContext.insert(segment)
                openSegment = segment
            case .extend(let date):
                openSegment?.end = date
            case .close(let date):
                guard let segment = openSegment else { continue }
                segment.end = max(segment.start, date)
                if segment.duration < 1 { modelContext.delete(segment) }
                openSegment = nil
                try? modelContext.save()
            }
        }
    }

    private func broadcast(_ sample: TrackerSample) {
        for listener in listeners { listener(sample) }
    }

    private func observeSystemEvents() {
        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()

        let pauses: [(NotificationCenter, Notification.Name)] = [
            (workspace, NSWorkspace.willSleepNotification),
            (workspace, NSWorkspace.screensDidSleepNotification),
            (workspace, NSWorkspace.sessionDidResignActiveNotification),
            (distributed, Notification.Name("com.apple.screenIsLocked")),
        ]
        let resumes: [(NotificationCenter, Notification.Name)] = [
            (workspace, NSWorkspace.didWakeNotification),
            (workspace, NSWorkspace.screensDidWakeNotification),
            (workspace, NSWorkspace.sessionDidBecomeActiveNotification),
            (distributed, Notification.Name("com.apple.screenIsUnlocked")),
        ]
        for (center, name) in pauses {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isSuspendedBySystem = true
                    self?.suspend()
                }
            }
            observers.append((center, token))
        }
        for (center, name) in resumes {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isSuspendedBySystem = false
                    self?.sampleSoon()
                }
            }
            observers.append((center, token))
        }
    }
}

// MARK: - Distraction Guard

struct DistractionIncident: Equatable, Sendable {
    var context: ActivityContext
    var category: CategoryDefinition

    var displayName: String { context.domain ?? context.appName }
}

@MainActor
@Observable
final class DistractionGuard {
    private(set) var incident: DistractionIncident? {
        didSet { if oldValue != incident { onIncidentChange?(incident) } }
    }
    private(set) var disabledForSession = false

    @ObservationIgnored var onIncidentChange: ((DistractionIncident?) -> Void)?
    @ObservationIgnored var requestRecheck: ((TimeInterval) -> Void)?

    @ObservationIgnored private let preferences: TimeTrackingPreferences
    @ObservationIgnored private let sessions: SessionEngine
    @ObservationIgnored private let notifier: any TrackingNotificationPosting
    @ObservationIgnored private var dwell: (key: String, since: Date)?
    @ObservationIgnored private var triggeredKey: String?
    @ObservationIgnored private var lastWorkBundleID: String?

    init(preferences: TimeTrackingPreferences, sessions: SessionEngine, notifier: any TrackingNotificationPosting) {
        self.preferences = preferences
        self.sessions = sessions
        self.notifier = notifier
    }

    func sessionStarted() {
        disabledForSession = false
        dwell = nil
        triggeredKey = nil
        incident = nil
    }

    func handle(_ sample: TrackerSample) {
        if sample.isOwnApp { return }
        if let context = sample.context, sample.category?.blockInFocus == false {
            lastWorkBundleID = context.bundleID
        }
        guard preferences.blockerEnabled,
              !disabledForSession,
              sessions.active?.isFocusLike == true,
              let context = sample.context,
              let category = sample.category,
              category.blockInFocus,
              !preferences.blockerAllowList.contains(context.classificationKey) else {
            dwell = nil
            triggeredKey = nil
            incident = nil
            return
        }

        let key = context.classificationKey
        if dwell?.key != key {
            dwell = (key, sample.date)
            triggeredKey = nil
            requestRecheck?(TimeInterval(preferences.refocusThresholdSeconds) + 0.5)
        }
        guard triggeredKey != key,
              let since = dwell?.since,
              sample.date.timeIntervalSince(since) >= TimeInterval(preferences.refocusThresholdSeconds) else {
            return
        }

        triggeredKey = key
        sessions.recordDistraction()
        let newIncident = DistractionIncident(context: context, category: category)
        switch preferences.blockerStyle {
        case .overlay:
            self.incident = newIncident
        case .notification:
            notifier.post(
                .distraction,
                title: "Getting distracted?",
                body: "\(newIncident.displayName) is \(category.displayName). You're in a focus session."
            )
        }
    }

    func backToWork() {
        let distracting = incident?.context.bundleID ?? dwell.map { String($0.key.split(separator: "|")[0]) }
        if let distracting {
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: distracting) { app.hide() }
        }
        if let lastWorkBundleID, lastWorkBundleID != distracting {
            NSRunningApplication.runningApplications(withBundleIdentifier: lastWorkBundleID).first?.activate()
        }
        incident = nil
    }

    func notADistraction() {
        let key = incident?.context.classificationKey ?? dwell?.key
        if let key, !preferences.blockerAllowList.contains(key) {
            preferences.blockerAllowList.append(key)
        }
        incident = nil
    }

    func disableForSession() {
        disabledForSession = true
        incident = nil
    }

    func ignore() {
        incident = nil
    }
}

// MARK: - Notification Center Wrapper

enum TrackingNotificationPermission: Sendable {
    case allowed
    case denied
    case notDetermined
}

@MainActor
final class TimeTrackingNotifier: NSObject, TrackingNotificationPosting, UNUserNotificationCenterDelegate {
    var onAction: ((TrackingNotificationAction) -> Void)?

    private var center: UNUserNotificationCenter? {
        // UNUserNotificationCenter crashes when launched outside a valid .app bundle (e.g. unit tests / CLI).
        guard Bundle.main.bundleURL.pathExtension == "app" else { return nil }
        return UNUserNotificationCenter.current()
    }

    override init() {
        super.init()
        guard let center else { return }
        center.delegate = self
        registerCategories(on: center)
    }

    private func registerCategories(on center: UNUserNotificationCenter) {
        let startBreak = UNNotificationAction(identifier: TrackingNotificationAction.startBreak.rawValue, title: "I'm Taking a Break")
        let snooze = UNNotificationAction(identifier: TrackingNotificationAction.snooze.rawValue, title: "Remind Me Later")
        let breakCategory = UNNotificationCategory(
            identifier: TrackingNotificationKind.breakReminder.rawValue,
            actions: [startBreak, snooze],
            intentIdentifiers: []
        )

        let backToWork = UNNotificationAction(identifier: TrackingNotificationAction.backToWork.rawValue, title: "Back to Work")
        let allow = UNNotificationAction(identifier: TrackingNotificationAction.notADistraction.rawValue, title: "Not a Distraction")
        let distractionCategory = UNNotificationCategory(
            identifier: TrackingNotificationKind.distraction.rawValue,
            actions: [backToWork, allow],
            intentIdentifiers: []
        )
        center.setNotificationCategories([breakCategory, distractionCategory])
    }

    func requestAuthorization() async {
        guard let center else { return }
        _ = try? await center.requestAuthorization(options: [.alert, .sound])
    }

    func permission() async -> TrackingNotificationPermission {
        guard let center else { return .notDetermined }
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral: return .allowed
        case .denied: return .denied
        case .notDetermined: return .notDetermined
        @unknown default: return .notDetermined
        }
    }

    func post(_ kind: TrackingNotificationKind, title: String, body: String) {
        guard let center else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.categoryIdentifier = kind.rawValue
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        center.add(request)
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let actionID = response.actionIdentifier
        Task { @MainActor [weak self] in
            if let action = TrackingNotificationAction(rawValue: actionID) {
                self?.onAction?(action)
            }
        }
        completionHandler()
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }
}

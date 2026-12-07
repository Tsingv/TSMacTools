import AppKit
import Foundation
import MacToolsCore
import Observation
import Security
import SwiftData
import SwiftUI

enum TimeTrackingPage: String, CaseIterable, Identifiable {
    case today
    case pomodoro
    case reports
    case review
    case categories
    case rules

    var id: String { rawValue }

    var title: String {
        switch self {
        case .today: L10n.tr("Today", zh: "今日")
        case .pomodoro: L10n.tr("Pomodoro & Timer", zh: "番茄钟与计时器")
        case .reports: L10n.tr("Reports", zh: "统计报告")
        case .review: L10n.tr("Review", zh: "待审核")
        case .categories: L10n.tr("Categories", zh: "分类")
        case .rules: L10n.tr("Rules", zh: "规则")
        }
    }

    var symbol: String {
        switch self {
        case .today: "clock"
        case .pomodoro: "timer"
        case .reports: "chart.bar.xaxis"
        case .review: "questionmark.bubble"
        case .categories: "square.grid.2x2"
        case .rules: "list.bullet.rectangle"
        }
    }
}

enum TimeTrackingKeychain {
    private static let service = "com.tsmactools.timetracking"

    static func string(for account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func set(_ value: String, for account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        guard !value.isEmpty, let data = value.data(using: .utf8) else { return }
        var item = query
        item[kSecValueData as String] = data
        SecItemAdd(item as CFDictionary, nil)
    }
}

enum TrackingFormat {
    static func duration(_ seconds: TimeInterval) -> String {
        let totalMinutes = Int((max(0, seconds) / 60).rounded())
        if totalMinutes < 1 {
            let secs = Int(max(0, seconds).rounded())
            return secs > 0 ? "\(secs)s" : "0m"
        }
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours == 0 { return "\(minutes)m" }
        if minutes == 0 { return "\(hours)h" }
        return "\(hours)h \(minutes)m"
    }

    static func countdown(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(ceil(seconds)))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }

    static func percent(_ ratio: Double) -> String {
        "\(Int((max(0, min(1, ratio)) * 100).rounded()))%"
    }
}

extension Color {
    init(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&int)
        let r, g, b: Double
        if cleaned.count == 6 {
            r = Double((int >> 16) & 0xFF) / 255
            g = Double((int >> 8) & 0xFF) / 255
            b = Double(int & 0xFF) / 255
        } else {
            r = 0.5; g = 0.5; b = 0.5
        }
        self.init(red: r, green: g, blue: b)
    }
}

@MainActor
enum TrackingAppIcons {
    private static var cache: [String: NSImage] = [:]

    static func icon(for bundleID: String) -> NSImage {
        if let cached = cache[bundleID] { return cached }
        let image: NSImage
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            image = NSWorkspace.shared.icon(forFile: url.path)
        } else {
            image = NSImage(systemSymbolName: "app.dashed", accessibilityDescription: nil) ?? NSImage()
        }
        cache[bundleID] = image
        return image
    }
}

/// Composition root for Time Tracking, Pomodoro, Sessions, Distraction Blocker, and Dashboard.
@MainActor
@Observable
final class TimeTrackingController: NSObject, NSWindowDelegate {
    static let apiKeyAccount = "remoteAPIKey"

    let container: ModelContainer
    let preferences: TimeTrackingPreferences
    let ai: ModelRouter
    let classifier: ClassificationService
    let tracker: ActivityTracker
    let sessions: SessionEngine
    let distractionGuard: DistractionGuard

    var selectedPage: TimeTrackingPage = .today
    var selectedDay: Date = Calendar.current.startOfDay(for: .now)
    var accessibilityGranted: Bool = TrackingSystemProbe.isAccessibilityTrusted
    var notificationPermission: TrackingNotificationPermission?
    var languageRevision: Int = 0

    @ObservationIgnored var onStatusBarStateChange: ((String?) -> Void)?
    @ObservationIgnored var onOpenSettings: (() -> Void)?

    @ObservationIgnored private let notifier = TimeTrackingNotifier()
    @ObservationIgnored private let breakReminder: BreakReminder
    @ObservationIgnored private let workHours: WorkHoursMonitor
    @ObservationIgnored private let overlays = TimeTrackingOverlayController()
    @ObservationIgnored private var dashboardWindow: NSWindow?
    @ObservationIgnored private var languageObserver: NSObjectProtocol?

    init(inMemory: Bool = false) {
        let prefs = TimeTrackingPreferences()
        self.preferences = prefs
        do {
            self.container = try TimeTrackingSchema.makeContainer(inMemory: inMemory)
        } catch {
            // Fall back to in-memory store so the app never crashes on launch.
            self.container = try! TimeTrackingSchema.makeContainer(inMemory: true)
        }

        let context = container.mainContext
        self.ai = ModelRouter(Self.chosenModel(prefs))
        self.classifier = ClassificationService(
            modelContext: context,
            ai: ai,
            appStoreCategoryProvider: { TrackingSystemProbe.appStoreCategory(bundleID: $0) }
        )
        self.tracker = ActivityTracker(modelContext: context, classifier: classifier, preferences: prefs)
        self.sessions = SessionEngine(modelContext: context, classifier: classifier, preferences: prefs)
        self.distractionGuard = DistractionGuard(preferences: prefs, sessions: sessions, notifier: notifier)
        self.breakReminder = BreakReminder(preferences: prefs, sessions: sessions, notifier: notifier, modelContext: context)
        self.workHours = WorkHoursMonitor(preferences: prefs, notifier: notifier, modelContext: context)

        super.init()
        wire()
    }

    func start() {
        Task {
            await notifier.requestAuthorization()
            notificationPermission = await notifier.permission()
        }
        tracker.start()
        classifier.retryPending()
    }

    func stop() {
        tracker.stop()
        overlays.hideAll()
    }

    var scoreConfig: FocusScoreConfig {
        var config = FocusScoreConfig()
        config.focusGoal = preferences.focusGoalHours * 3600
        return config
    }

    func todaySummaryText() -> String {
        let today = Calendar.current.startOfDay(for: .now)
        let segments = (try? container.mainContext.fetch(FetchDescriptor<ActivitySegment>(
            predicate: #Predicate { $0.end > today }
        ))) ?? []
        let samples = segments.map { segment -> SegmentSample in
            var s = SegmentSample(segment)
            s.start = max(s.start, today)
            return s
        }
        let metrics = DayMetrics.compute(samples, categories: classifier.categoryLookup, config: scoreConfig)
        let tracked = TrackingFormat.duration(metrics.trackedTime)
        if let current = tracker.current, let cat = tracker.currentCategory {
            return L10n.format(
                "Today: %@ · %@ (%@)",
                zh: "今日：%@ · %@（%@）",
                tracked,
                cat.displayName,
                current.domain ?? current.appName
            )
        }
        if preferences.trackingPaused {
            return L10n.format("Today: %@ · Paused", zh: "今日：%@ · 已暂停", tracked)
        }
        return L10n.format("Today: %@", zh: "今日：%@", tracked)
    }

    func statusBarTimerText() -> String? {
        guard preferences.showTimerInMenuBar, let session = sessions.active else { return nil }
        let remaining = TrackingFormat.countdown(session.remaining(at: sessions.now))
        let prefix: String
        switch session.kind {
        case .pomodoro:
            prefix = session.pomodoro?.phase.isBreak == true ? "☕" : "🍅"
        case .focus:
            prefix = "◉"
        case .meeting:
            prefix = "◎"
        case .breakTime:
            prefix = "☕"
        case .timer:
            prefix = "⏳"
        }
        return session.isPaused ? "\(prefix) \(remaining) ⏸" : "\(prefix) \(remaining)"
    }

    // MARK: Dashboard Window

    func showDashboard(page: TimeTrackingPage? = nil) {
        if let page { selectedPage = page }
        refreshPermissions()

        if dashboardWindow == nil {
            let rootView = TimeTrackingDashboardView()
                .environment(self)
                .modelContainer(container)
            let hosting = NSHostingController(rootView: rootView)
            let window = NSWindow(contentViewController: hosting)
            window.title = L10n.tr("TSMacTools — Time Tracker", zh: "TSMacTools — 时间追踪")
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            window.setContentSize(NSSize(width: 980, height: 680))
            window.contentMinSize = NSSize(width: 820, height: 540)
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            dashboardWindow = window
        }

        NSApp.setActivationPolicy(.regular)
        if dashboardWindow?.isMiniaturized == true { dashboardWindow?.deminiaturize(nil) }
        NSApp.activate(ignoringOtherApps: true)
        dashboardWindow?.makeKeyAndOrderFront(nil)
    }

    func toggleDashboard() {
        if let window = dashboardWindow, window.isVisible, NSApp.isActive {
            window.orderOut(nil)
        } else {
            showDashboard()
        }
    }

    var isDashboardPresented: Bool {
        dashboardWindow?.isVisible == true || dashboardWindow?.isMiniaturized == true
    }

    func windowWillClose(_ notification: Notification) {
        // AppDelegate manages activation policy; nothing special needed here.
    }

    // MARK: AI Model

    static func chosenModel(_ prefs: TimeTrackingPreferences) -> any AIClassifying {
        switch prefs.modelProvider {
        case .rulesOnly:
            return NoOpClassifier()
        case .appleIntelligence:
            return AppleIntelligenceClassifier()
        case .openAICompatible:
            return OpenAICompatibleClassifier(config: RemoteModelConfig(
                baseURL: prefs.remoteBaseURL,
                model: prefs.remoteModel,
                apiKey: TimeTrackingKeychain.string(for: apiKeyAccount) ?? ""
            ))
        }
    }

    func applyModelChoice() {
        ai.use(Self.chosenModel(preferences))
        classifier.retryPending()
    }

    func refreshPermissions() {
        accessibilityGranted = TrackingSystemProbe.isAccessibilityTrusted
        tracker.requestSample(after: 0)
        classifier.refreshAvailability()
        Task { notificationPermission = await notifier.permission() }
    }

    func enableNotifications() {
        if notificationPermission == .notDetermined {
            Task {
                await notifier.requestAuthorization()
                notificationPermission = await notifier.permission()
            }
        } else if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: Data Export & Clear

    func exportJSON() -> Data? {
        struct ExportSegment: Codable {
            let start: Date
            let end: Date
            let durationSeconds: Double
            let bundleID: String
            let appName: String
            let title: String?
            let url: String?
            let domain: String?
            let category: String
            let source: String
        }
        let segments = ((try? container.mainContext.fetch(FetchDescriptor<ActivitySegment>())) ?? []).sortedByStart()
        let rows = segments.map {
            ExportSegment(
                start: $0.start,
                end: $0.end,
                durationSeconds: $0.duration,
                bundleID: $0.bundleID,
                appName: $0.appName,
                title: $0.title,
                url: $0.url,
                domain: $0.domain,
                category: $0.categoryKey,
                source: $0.classificationSourceRaw
            )
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try? encoder.encode(rows)
    }

    func exportCSV() -> Data? {
        let formatter = ISO8601DateFormatter()
        let segments = ((try? container.mainContext.fetch(FetchDescriptor<ActivitySegment>())) ?? []).sortedByStart()
        func csvEscape(_ value: String) -> String {
            let escaped = value.replacingOccurrences(of: "\"", with: "\"\"")
            return "\"\(escaped)\""
        }
        var lines = ["start,end,duration_seconds,bundle_id,app_name,domain,title,category,source"]
        for s in segments {
            let fields = [
                formatter.string(from: s.start),
                formatter.string(from: s.end),
                String(format: "%.1f", s.duration),
                csvEscape(s.bundleID),
                csvEscape(s.appName),
                csvEscape(s.domain ?? ""),
                csvEscape(s.title ?? ""),
                csvEscape(s.categoryKey),
                csvEscape(s.classificationSourceRaw),
            ]
            lines.append(fields.joined(separator: ","))
        }
        return lines.joined(separator: "\n").data(using: .utf8)
    }

    func clearAllTrackingData() {
        let context = container.mainContext
        try? context.delete(model: ActivitySegment.self)
        try? context.delete(model: SessionRecord.self)
        try? context.delete(model: AIClassificationRecord.self)
        try? context.save()
    }

    // MARK: Wiring

    private func wire() {
        tracker.addListener { [weak self] sample in
            guard let self else { return }
            breakReminder.handle(sample)
            workHours.handle(sample)
            distractionGuard.handle(sample)
            if !accessibilityGranted, TrackingSystemProbe.isAccessibilityTrusted {
                accessibilityGranted = true
            }
        }

        sessions.onStart = { [weak self] session in
            guard let self else { return }
            distractionGuard.sessionStarted()
            if session.isBreakLike, preferences.fullScreenBreak {
                overlays.showBreak(controller: self)
            } else {
                overlays.hideBreak()
            }
            onStatusBarStateChange?(statusBarTimerText())
        }

        sessions.onTick = { [weak self] _, _ in
            guard let self else { return }
            onStatusBarStateChange?(statusBarTimerText())
        }

        sessions.onEnd = { [weak self] summary in
            guard let self else { return }
            overlays.hideBreak()
            onStatusBarStateChange?(statusBarTimerText())
            guard summary.completed else { return }
            switch summary.kind {
            case .breakTime:
                notifier.post(
                    .sessionEnded,
                    title: L10n.tr("Break is over", zh: "休息结束"),
                    body: L10n.tr("Ready to get back to work?", zh: "准备好回到工作状态了吗？")
                )
            case .timer:
                let title = summary.label ?? L10n.tr("Timer", zh: "计时器")
                notifier.post(
                    .sessionEnded,
                    title: L10n.format("%@ finished", zh: "%@ 已结束", title),
                    body: L10n.tr("Your countdown timer is complete.", zh: "倒计时已完成。")
                )
            case .pomodoro:
                if summary.pomodoroPhase?.isBreak == true {
                    notifier.post(
                        .sessionEnded,
                        title: L10n.tr("Pomodoro break complete", zh: "番茄钟休息结束"),
                        body: L10n.tr("Time for the next focus cycle.", zh: "开始下一轮专注周期吧。")
                    )
                } else {
                    var body = L10n.tr("Focus cycle complete.", zh: "专注周期已完成。")
                    if let score = summary.score {
                        body += L10n.format(" Focus Score %d (%@).", zh: " 专注评分 %d（%@）。", score.value, score.label)
                    }
                    notifier.post(.sessionEnded, title: L10n.tr("Pomodoro complete", zh: "番茄钟完成"), body: body)
                }
            case .focus, .meeting:
                var body = L10n.format("%@ session complete.", zh: "%@会话已完成。", summary.kind.title)
                if let score = summary.score {
                    body += L10n.format(" Focus Score %d (%@).", zh: " 专注评分 %d（%@）。", score.value, score.label)
                }
                if summary.distractions > 0 {
                    body += summary.distractions == 1
                        ? L10n.tr(" 1 distraction.", zh: " 分心 1 次。")
                        : L10n.format(" %d distractions.", zh: " 分心 %d 次。", summary.distractions)
                }
                notifier.post(.sessionEnded, title: L10n.tr("Session complete", zh: "会话完成"), body: body)
            }
        }

        distractionGuard.requestRecheck = { [weak self] seconds in
            self?.tracker.requestSample(after: seconds)
        }

        distractionGuard.onIncidentChange = { [weak self] incident in
            guard let self else { return }
            if incident != nil {
                overlays.showBlocker(controller: self)
            } else {
                overlays.hideBlocker()
            }
        }

        notifier.onAction = { [weak self] action in
            guard let self else { return }
            switch action {
            case .startBreak:
                breakReminder.confirmBreak()
                sessions.start(.breakTime)
            case .snooze: breakReminder.snooze()
            case .backToWork: distractionGuard.backToWork()
            case .notADistraction: distractionGuard.notADistraction()
            }
        }

        languageObserver = NotificationCenter.default.addObserver(
            forName: .macToolsLanguageDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.languageRevision += 1
                self.dashboardWindow?.title = L10n.tr("TSMacTools — Time Tracker", zh: "TSMacTools — 时间追踪")
            }
        }
    }
}

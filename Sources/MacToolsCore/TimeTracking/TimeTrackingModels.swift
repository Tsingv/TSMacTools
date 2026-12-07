import Foundation
import Observation
import SwiftData

// MARK: - Activity Context

/// What the user is looking at right now: the frontmost app, its focused window title and,
/// for browsers, the active tab URL.
public struct ActivityContext: Hashable, Sendable, Codable {
    public var bundleID: String
    public var appName: String
    public var title: String?
    public var url: String?
    public var domain: String?

    public init(bundleID: String, appName: String, title: String? = nil, url: String? = nil, domain: String? = nil) {
        self.bundleID = bundleID
        self.appName = appName
        self.title = title
        self.url = url
        self.domain = domain ?? url.flatMap(Self.domain(from:))
    }

    /// Key used to cache AI classifications. Browsers are classified per domain, every other
    /// app as a whole — titles change too often to be worth a model call each.
    public var classificationKey: String {
        if let domain { return "\(bundleID)|\(domain)" }
        return bundleID
    }

    /// Only http(s) pages have a meaningful site.
    public static func isWebURL(_ url: String) -> Bool {
        guard let scheme = URLComponents(string: url)?.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    /// Lowercased host without a leading `www.`, for http(s) URLs only.
    public static func domain(from url: String) -> String? {
        guard isWebURL(url), let host = URLComponents(string: url)?.host?.lowercased(), !host.isEmpty else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    /// `https://example.com/a/b?c` → `https://example.com`
    public static func hostOnly(_ url: String) -> String {
        guard var components = URLComponents(string: url), components.host != nil else { return url }
        components.path = ""
        components.query = nil
        components.fragment = nil
        components.user = nil
        components.password = nil
        return components.string ?? url
    }
}

// MARK: - Category Definition

/// Value snapshot of a category and the flags that drive metrics, idle detection and blocking.
public struct CategoryDefinition: Hashable, Sendable, Identifiable, Codable {
    public var key: String
    public var name: String
    public var colorHex: String
    public var isFocusTime: Bool
    public var isMeeting: Bool
    public var blockInFocus: Bool
    public var isDoNotTrack: Bool
    public var hint: String

    public var id: String { key }
    public var displayName: String {
        Self.localizedName(forKey: key, fallback: name)
    }
    public var isDistracting: Bool { blockInFocus }

    public static func localizedName(forKey key: String, fallback: String) -> String {
        switch key {
        case "code": L10n.tr("Code", zh: "编码")
        case "design": L10n.tr("Design", zh: "设计")
        case "writing": L10n.tr("Writing", zh: "写作")
        case "documenting": L10n.tr("Documenting", zh: "文档")
        case "research": L10n.tr("Research", zh: "研究")
        case "learning": L10n.tr("Learning", zh: "学习")
        case "product": L10n.tr("Product", zh: "产品")
        case "productivity": L10n.tr("Productivity", zh: "效率工具")
        case "admin": L10n.tr("Admin", zh: "行政事务")
        case "finance": L10n.tr("Finance", zh: "财务")
        case "marketing": L10n.tr("Marketing", zh: "市场营销")
        case "sales": L10n.tr("Sales", zh: "销售")
        case "customer_support": L10n.tr("Customer Support", zh: "客户支持")
        case "email": L10n.tr("Email", zh: "邮件")
        case "messaging": L10n.tr("Messaging", zh: "即时通讯")
        case "meetings": L10n.tr("Meetings", zh: "会议")
        case "video_conferencing": L10n.tr("Video Conferencing", zh: "视频会议")
        case "browsing": L10n.tr("Browsing", zh: "网页浏览")
        case "utility": L10n.tr("Utility", zh: "系统工具")
        case "entertainment": L10n.tr("Entertainment", zh: "娱乐")
        case "gaming": L10n.tr("Gaming", zh: "游戏")
        case "shopping": L10n.tr("Shopping", zh: "购物")
        case "social_media": L10n.tr("Social Media", zh: "社交媒体")
        case "personal": L10n.tr("Personal", zh: "个人事务")
        case "miscellaneous": L10n.tr("Miscellaneous", zh: "其他")
        case uncategorizedKey: L10n.tr("Uncategorized", zh: "未分类")
        default: fallback
        }
    }

    public init(
        key: String,
        name: String,
        colorHex: String,
        isFocusTime: Bool = false,
        isMeeting: Bool = false,
        blockInFocus: Bool = false,
        isDoNotTrack: Bool = false,
        hint: String = ""
    ) {
        self.key = key
        self.name = name
        self.colorHex = colorHex
        self.isFocusTime = isFocusTime
        self.isMeeting = isMeeting
        self.blockInFocus = blockInFocus
        self.isDoNotTrack = isDoNotTrack
        self.hint = hint
    }

    public static let uncategorizedKey = "uncategorized"

    public static let defaults: [CategoryDefinition] = [
        .init(key: "code", name: "Code", colorHex: "#4F7CFF", isFocusTime: true, hint: "IDEs, terminals, code review, developer docs"),
        .init(key: "design", name: "Design", colorHex: "#C356F0", isFocusTime: true, hint: "Figma, Sketch, image and video editing"),
        .init(key: "writing", name: "Writing", colorHex: "#2BB8A4", isFocusTime: true, hint: "Writing prose, notes, drafts"),
        .init(key: "documenting", name: "Documenting", colorHex: "#36A3D9", isFocusTime: true, hint: "Docs, wikis, specs"),
        .init(key: "research", name: "Research", colorHex: "#5FB760", isFocusTime: true, hint: "Searching, reading articles and papers for work"),
        .init(key: "learning", name: "Learning", colorHex: "#8DBF3E", isFocusTime: true, hint: "Courses, tutorials, studying"),
        .init(key: "product", name: "Product", colorHex: "#E58A2E", isFocusTime: true, hint: "Issue trackers, roadmaps, product management"),
        .init(key: "productivity", name: "Productivity", colorHex: "#E2B93B", isFocusTime: true, hint: "Calendars, todo lists, note apps, spreadsheets"),
        .init(key: "admin", name: "Admin", colorHex: "#9A8C7A", hint: "Account settings, HR, paperwork"),
        .init(key: "finance", name: "Finance", colorHex: "#3E9E73", hint: "Banking, accounting, invoices"),
        .init(key: "marketing", name: "Marketing", colorHex: "#EF6F8E", hint: "Ads, analytics, campaigns"),
        .init(key: "sales", name: "Sales", colorHex: "#D9534F", hint: "CRM, prospecting"),
        .init(key: "customer_support", name: "Customer Support", colorHex: "#E07B53", hint: "Help desks, support inboxes"),
        .init(key: "email", name: "Email", colorHex: "#5C6BC0", hint: "Mail clients and webmail"),
        .init(key: "messaging", name: "Messaging", colorHex: "#7E57C2", hint: "Chat apps for work and personal messaging"),
        .init(key: "meetings", name: "Meetings", colorHex: "#00ACC1", isMeeting: true, hint: "Calendar events in progress"),
        .init(key: "video_conferencing", name: "Video Conferencing", colorHex: "#0097A7", isMeeting: true, hint: "Zoom, Meet, Teams, FaceTime"),
        .init(key: "browsing", name: "Browsing", colorHex: "#90A4AE", hint: "General web browsing without a clear purpose"),
        .init(key: "utility", name: "Utility", colorHex: "#78909C", hint: "System settings, Finder, file managers, launchers"),
        .init(key: "entertainment", name: "Entertainment", colorHex: "#F44336", blockInFocus: true, hint: "Video streaming, music videos, news feeds for fun"),
        .init(key: "gaming", name: "Gaming", colorHex: "#E91E63", blockInFocus: true, hint: "Games and game launchers"),
        .init(key: "shopping", name: "Shopping", colorHex: "#FF7043", blockInFocus: true, hint: "Online stores"),
        .init(key: "social_media", name: "Social Media", colorHex: "#FF5252", blockInFocus: true, hint: "Twitter/X, Weibo, Reddit, Instagram, TikTok"),
        .init(key: "personal", name: "Personal", colorHex: "#BCAAA4", blockInFocus: true, hint: "Personal errands unrelated to work"),
        .init(key: "miscellaneous", name: "Miscellaneous", colorHex: "#B0BEC5", hint: "Anything that does not fit elsewhere"),
        .init(key: uncategorizedKey, name: "Uncategorized", colorHex: "#CFD8DC", hint: "Not classified yet"),
    ]
}

// MARK: - Enums

public enum ClassificationSource: String, Codable, Sendable {
    case builtin
    case rule
    case ai
    case pending
    case guess
    case manual
}

public enum AIConfidence: String, Codable, Sendable {
    case high
    case medium
    case low
}

public enum SessionKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case focus
    case meeting
    case breakTime = "break"
    case pomodoro
    case timer

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .focus: L10n.tr("Focus", zh: "专注")
        case .meeting: L10n.tr("Meeting", zh: "会议")
        case .breakTime: L10n.tr("Break", zh: "休息")
        case .pomodoro: L10n.tr("Pomodoro", zh: "番茄钟")
        case .timer: L10n.tr("Timer", zh: "计时器")
        }
    }

    public var symbol: String {
        switch self {
        case .focus: "scope"
        case .meeting: "person.2"
        case .breakTime: "cup.and.saucer"
        case .pomodoro: "timer"
        case .timer: "hourglass"
        }
    }

    public var isFocusLike: Bool {
        self == .focus || self == .pomodoro
    }

    /// The three quick-session types shown in the compact session strip.
    public static let quickCases: [SessionKind] = [.focus, .meeting, .breakTime]
}

public enum TrackingModelProvider: String, Codable, Sendable, CaseIterable, Identifiable {
    case rulesOnly = "rules_only"
    case appleIntelligence = "apple_intelligence"
    case openAICompatible = "openai_compatible"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .rulesOnly: L10n.tr("Rules & Heuristics Only", zh: "仅使用规则与启发式")
        case .appleIntelligence: L10n.tr("Apple Intelligence (On-Device)", zh: "Apple Intelligence（端侧）")
        case .openAICompatible: L10n.tr("OpenAI-Compatible API", zh: "OpenAI 兼容 API")
        }
    }
}

public enum DistractionBlockerStyle: String, Codable, Sendable, CaseIterable, Identifiable {
    case overlay
    case notification

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .overlay: L10n.tr("Full-screen overlay", zh: "全屏遮罩提醒")
        case .notification: L10n.tr("Notification", zh: "系统通知")
        }
    }
}

// MARK: - SwiftData Models

@Model
public final class ActivitySegment {
    public var start: Date
    public var end: Date
    public var bundleID: String
    public var appName: String
    public var title: String?
    public var url: String?
    public var domain: String?
    public var categoryKey: String
    public var classificationSourceRaw: String
    public var classificationKey: String

    public init(context: ActivityContext, start: Date, categoryKey: String, source: ClassificationSource) {
        self.start = start
        self.end = start
        self.bundleID = context.bundleID
        self.appName = context.appName
        self.title = context.title
        self.url = context.url
        self.domain = context.domain
        self.categoryKey = categoryKey
        self.classificationSourceRaw = source.rawValue
        self.classificationKey = context.classificationKey
    }

    public var classificationSource: ClassificationSource {
        get { ClassificationSource(rawValue: classificationSourceRaw) ?? .pending }
        set { classificationSourceRaw = newValue.rawValue }
    }

    public var duration: TimeInterval { max(0, end.timeIntervalSince(start)) }

    public var context: ActivityContext {
        ActivityContext(bundleID: bundleID, appName: appName, title: title, url: url, domain: domain)
    }
}

public extension Sequence where Element == ActivitySegment {
    func sortedByStart() -> [ActivitySegment] {
        map { (segment: $0, start: $0.start) }.sorted { $0.start < $1.start }.map(\.segment)
    }
}

@Model
public final class CategoryRecord {
    @Attribute(.unique) public var key: String
    public var name: String
    public var colorHex: String
    public var isFocusTime: Bool
    public var isMeeting: Bool
    public var blockInFocus: Bool
    public var isDoNotTrack: Bool
    public var hint: String
    public var sortOrder: Int

    public init(_ definition: CategoryDefinition, sortOrder: Int) {
        key = definition.key
        name = definition.name
        colorHex = definition.colorHex
        isFocusTime = definition.isFocusTime
        isMeeting = definition.isMeeting
        blockInFocus = definition.blockInFocus
        isDoNotTrack = definition.isDoNotTrack
        hint = definition.hint
        self.sortOrder = sortOrder
    }

    public var definition: CategoryDefinition {
        CategoryDefinition(
            key: key,
            name: name,
            colorHex: colorHex,
            isFocusTime: isFocusTime,
            isMeeting: isMeeting,
            blockInFocus: blockInFocus,
            isDoNotTrack: isDoNotTrack,
            hint: hint
        )
    }
}

@Model
public final class UserRule {
    public var fieldRaw: String
    public var pattern: String
    public var categoryKey: String
    public var createdAt: Date

    public init(field: RuleField, pattern: String, categoryKey: String) {
        fieldRaw = field.rawValue
        self.pattern = pattern
        self.categoryKey = categoryKey
        createdAt = .now
    }

    public var field: RuleField { RuleField(rawValue: fieldRaw) ?? .bundleID }

    public var rule: Rule {
        Rule(field: field, pattern: pattern, categoryKey: categoryKey, source: .user)
    }
}

@Model
public final class AIClassificationRecord {
    @Attribute(.unique) public var key: String
    public var categoryKey: String
    public var confidenceRaw: String
    public var createdAt: Date
    public var reviewed: Bool = false

    public init(key: String, categoryKey: String, confidence: AIConfidence) {
        self.key = key
        self.categoryKey = categoryKey
        confidenceRaw = confidence.rawValue
        createdAt = .now
    }

    public var confidence: AIConfidence { AIConfidence(rawValue: confidenceRaw) ?? .low }
}

@Model
public final class SessionRecord {
    public var kindRaw: String
    public var label: String?
    public var start: Date
    public var end: Date
    public var plannedDuration: TimeInterval
    public var focusScore: Int?
    public var focusPercent: Double?
    public var distractions: Int
    public var rating: Int?

    public init(kind: SessionKind, label: String? = nil, start: Date, end: Date, plannedDuration: TimeInterval) {
        kindRaw = kind.rawValue
        self.label = label
        self.start = start
        self.end = end
        self.plannedDuration = plannedDuration
        distractions = 0
    }

    public var kind: SessionKind { SessionKind(rawValue: kindRaw) ?? .focus }
    public var duration: TimeInterval { max(0, end.timeIntervalSince(start)) }
}

// MARK: - SwiftData Schema

public enum TimeTrackingSchema {
    public static let models: [any PersistentModel.Type] = [
        ActivitySegment.self,
        CategoryRecord.self,
        UserRule.self,
        AIClassificationRecord.self,
        SessionRecord.self,
    ]

    public static let folderName = "TSMacTools"
    public static let storeName = "TimeTracking.store"

    public static var dataFolder: URL {
        URL.applicationSupportDirectory.appending(path: folderName, directoryHint: .isDirectory)
    }

    public static var storeURL: URL {
        dataFolder.appending(path: storeName)
    }

    @MainActor
    public static func makeContainer(inMemory: Bool = false) throws -> ModelContainer {
        let schema = Schema(models)
        let configuration: ModelConfiguration
        if inMemory {
            configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        } else {
            try FileManager.default.createDirectory(at: dataFolder, withIntermediateDirectories: true)
            configuration = ModelConfiguration(schema: schema, url: storeURL)
        }
        return try ModelContainer(for: schema, configurations: configuration)
    }
}

// MARK: - Preferences

@MainActor
@Observable
public final class TimeTrackingPreferences {
    private let defaults: UserDefaults
    private let prefix = "tsmactools.tracking."

    public var trackingEnabled: Bool {
        didSet { defaults.set(trackingEnabled, forKey: prefix + "trackingEnabled") }
    }
    public var trackingPaused: Bool {
        didSet { defaults.set(trackingPaused, forKey: prefix + "trackingPaused") }
    }
    public var idleThresholdMinutes: Int {
        didSet { defaults.set(idleThresholdMinutes, forKey: prefix + "idleThresholdMinutes") }
    }
    public var trackBrowserURLs: Bool {
        didSet { defaults.set(trackBrowserURLs, forKey: prefix + "trackBrowserURLs") }
    }
    public var urlHostOnly: Bool {
        didSet { defaults.set(urlHostOnly, forKey: prefix + "urlHostOnly") }
    }
    public var stripTitles: Bool {
        didSet { defaults.set(stripTitles, forKey: prefix + "stripTitles") }
    }
    public var excludedBundleIDs: [String] {
        didSet { defaults.set(excludedBundleIDs, forKey: prefix + "excludedBundleIDs") }
    }
    public var excludedDomains: [String] {
        didSet { defaults.set(excludedDomains, forKey: prefix + "excludedDomains") }
    }

    // Work hours & goals
    public var workHoursTarget: Double {
        didSet { defaults.set(workHoursTarget, forKey: prefix + "workHoursTarget") }
    }
    public var focusGoalHours: Double {
        didSet { defaults.set(focusGoalHours, forKey: prefix + "focusGoalHours") }
    }
    public var workHoursNotifications: Bool {
        didSet { defaults.set(workHoursNotifications, forKey: prefix + "workHoursNotifications") }
    }
    public var workHoursTargetNotifiedAt: Date? {
        didSet { defaults.set(workHoursTargetNotifiedAt, forKey: prefix + "workHoursTargetNotifiedAt") }
    }
    public var overtimeNotifiedAt: Date? {
        didSet { defaults.set(overtimeNotifiedAt, forKey: prefix + "overtimeNotifiedAt") }
    }

    // Sessions & Pomodoro
    public var focusDefaultMinutes: Int {
        didSet { defaults.set(focusDefaultMinutes, forKey: prefix + "focusDefaultMinutes") }
    }
    public var meetingDefaultMinutes: Int {
        didSet { defaults.set(meetingDefaultMinutes, forKey: prefix + "meetingDefaultMinutes") }
    }
    public var breakDefaultMinutes: Int {
        didSet { defaults.set(breakDefaultMinutes, forKey: prefix + "breakDefaultMinutes") }
    }
    public var pomodoroWorkMinutes: Int {
        didSet { defaults.set(pomodoroWorkMinutes, forKey: prefix + "pomodoroWorkMinutes") }
    }
    public var pomodoroShortBreakMinutes: Int {
        didSet { defaults.set(pomodoroShortBreakMinutes, forKey: prefix + "pomodoroShortBreakMinutes") }
    }
    public var pomodoroLongBreakMinutes: Int {
        didSet { defaults.set(pomodoroLongBreakMinutes, forKey: prefix + "pomodoroLongBreakMinutes") }
    }
    public var pomodoroCyclesBeforeLongBreak: Int {
        didSet { defaults.set(pomodoroCyclesBeforeLongBreak, forKey: prefix + "pomodoroCyclesBeforeLongBreak") }
    }
    public var pomodoroAutoStartBreaks: Bool {
        didSet { defaults.set(pomodoroAutoStartBreaks, forKey: prefix + "pomodoroAutoStartBreaks") }
    }
    public var pomodoroAutoStartWork: Bool {
        didSet { defaults.set(pomodoroAutoStartWork, forKey: prefix + "pomodoroAutoStartWork") }
    }
    public var showTimerInMenuBar: Bool {
        didSet { defaults.set(showTimerInMenuBar, forKey: prefix + "showTimerInMenuBar") }
    }

    // Break reminders
    public var breakRemindersEnabled: Bool {
        didSet { defaults.set(breakRemindersEnabled, forKey: prefix + "breakRemindersEnabled") }
    }
    public var breakReminderMinutes: Int {
        didSet { defaults.set(breakReminderMinutes, forKey: prefix + "breakReminderMinutes") }
    }
    public var snoozeMinutes: Int {
        didSet { defaults.set(snoozeMinutes, forKey: prefix + "snoozeMinutes") }
    }
    public var fullScreenBreak: Bool {
        didSet { defaults.set(fullScreenBreak, forKey: prefix + "fullScreenBreak") }
    }

    // Distraction blocker
    public var blockerEnabled: Bool {
        didSet { defaults.set(blockerEnabled, forKey: prefix + "blockerEnabled") }
    }
    public var blockerStyle: DistractionBlockerStyle {
        didSet { defaults.set(blockerStyle.rawValue, forKey: prefix + "blockerStyle") }
    }
    public var refocusThresholdSeconds: Int {
        didSet { defaults.set(refocusThresholdSeconds, forKey: prefix + "refocusThresholdSeconds") }
    }
    public var blockerAllowList: [String] {
        didSet { defaults.set(blockerAllowList, forKey: prefix + "blockerAllowList") }
    }

    // AI Classification
    public var modelProvider: TrackingModelProvider {
        didSet { defaults.set(modelProvider.rawValue, forKey: prefix + "modelProvider") }
    }
    public var remoteBaseURL: String {
        didSet { defaults.set(remoteBaseURL, forKey: prefix + "remoteBaseURL") }
    }
    public var remoteModel: String {
        didSet { defaults.set(remoteModel, forKey: prefix + "remoteModel") }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let p = "tsmactools.tracking."
        func bool(_ key: String, default fallback: Bool) -> Bool {
            defaults.object(forKey: p + key) as? Bool ?? fallback
        }
        func int(_ key: String, default fallback: Int) -> Int {
            defaults.object(forKey: p + key) as? Int ?? fallback
        }
        func double(_ key: String, default fallback: Double) -> Double {
            defaults.object(forKey: p + key) as? Double ?? fallback
        }

        trackingEnabled = bool("trackingEnabled", default: true)
        trackingPaused = bool("trackingPaused", default: false)
        idleThresholdMinutes = max(1, int("idleThresholdMinutes", default: 5))
        trackBrowserURLs = bool("trackBrowserURLs", default: true)
        urlHostOnly = bool("urlHostOnly", default: false)
        stripTitles = bool("stripTitles", default: false)
        excludedBundleIDs = defaults.stringArray(forKey: p + "excludedBundleIDs") ?? []
        excludedDomains = defaults.stringArray(forKey: p + "excludedDomains") ?? []

        workHoursTarget = max(1, double("workHoursTarget", default: 8.0))
        focusGoalHours = max(1, double("focusGoalHours", default: 4.0))
        workHoursNotifications = bool("workHoursNotifications", default: true)
        workHoursTargetNotifiedAt = defaults.object(forKey: p + "workHoursTargetNotifiedAt") as? Date
        overtimeNotifiedAt = defaults.object(forKey: p + "overtimeNotifiedAt") as? Date

        focusDefaultMinutes = max(5, int("focusDefaultMinutes", default: 45))
        meetingDefaultMinutes = max(5, int("meetingDefaultMinutes", default: 30))
        breakDefaultMinutes = max(1, int("breakDefaultMinutes", default: 5))
        pomodoroWorkMinutes = max(1, int("pomodoroWorkMinutes", default: 25))
        pomodoroShortBreakMinutes = max(1, int("pomodoroShortBreakMinutes", default: 5))
        pomodoroLongBreakMinutes = max(5, int("pomodoroLongBreakMinutes", default: 15))
        pomodoroCyclesBeforeLongBreak = max(2, int("pomodoroCyclesBeforeLongBreak", default: 4))
        pomodoroAutoStartBreaks = bool("pomodoroAutoStartBreaks", default: true)
        pomodoroAutoStartWork = bool("pomodoroAutoStartWork", default: false)
        showTimerInMenuBar = bool("showTimerInMenuBar", default: true)

        breakRemindersEnabled = bool("breakRemindersEnabled", default: true)
        breakReminderMinutes = max(15, int("breakReminderMinutes", default: 50))
        snoozeMinutes = max(1, int("snoozeMinutes", default: 10))
        fullScreenBreak = bool("fullScreenBreak", default: false)

        blockerEnabled = bool("blockerEnabled", default: true)
        blockerStyle = DistractionBlockerStyle(rawValue: defaults.string(forKey: p + "blockerStyle") ?? "") ?? .overlay
        refocusThresholdSeconds = max(3, int("refocusThresholdSeconds", default: 10))
        blockerAllowList = defaults.stringArray(forKey: p + "blockerAllowList") ?? []

        let defaultProvider: TrackingModelProvider = {
            if #available(macOS 26.0, *) { return .appleIntelligence }
            return .rulesOnly
        }()
        modelProvider = TrackingModelProvider(rawValue: defaults.string(forKey: p + "modelProvider") ?? "") ?? defaultProvider
        remoteBaseURL = defaults.string(forKey: p + "remoteBaseURL") ?? "https://api.openai.com/v1"
        remoteModel = defaults.string(forKey: p + "remoteModel") ?? "gpt-4o-mini"
    }

    public func defaultMinutes(for kind: SessionKind) -> Int {
        switch kind {
        case .focus: focusDefaultMinutes
        case .meeting: meetingDefaultMinutes
        case .breakTime: breakDefaultMinutes
        case .pomodoro: pomodoroWorkMinutes
        case .timer: 10
        }
    }
}

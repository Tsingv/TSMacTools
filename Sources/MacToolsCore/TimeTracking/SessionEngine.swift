import Foundation
import Observation
import SwiftData

// MARK: - Notification Protocol & Sample

public enum TrackingNotificationKind: String, Sendable {
    case breakReminder
    case workHours
    case sessionEnded
    case distraction
}

public enum TrackingNotificationAction: String, Sendable {
    case startBreak
    case snooze
    case backToWork
    case notADistraction
}

@MainActor
public protocol TrackingNotificationPosting: AnyObject {
    func post(_ kind: TrackingNotificationKind, title: String, body: String)
}

public struct TrackerSample: Sendable {
    public var date: Date
    public var context: ActivityContext?
    public var category: CategoryDefinition?
    public var isAway: Bool
    public var isOwnApp: Bool
    public var idleSeconds: TimeInterval

    public init(
        date: Date,
        context: ActivityContext? = nil,
        category: CategoryDefinition? = nil,
        isAway: Bool = false,
        isOwnApp: Bool = false,
        idleSeconds: TimeInterval = 0
    ) {
        self.date = date
        self.context = context
        self.category = category
        self.isAway = isAway
        self.isOwnApp = isOwnApp
        self.idleSeconds = idleSeconds
    }
}

// MARK: - Pomodoro & Active Session Models

public enum PomodoroPhase: String, Codable, Sendable, CaseIterable, Identifiable {
    case work
    case shortBreak
    case longBreak

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .work: L10n.tr("Focus", zh: "专注")
        case .shortBreak: L10n.tr("Short Break", zh: "短休息")
        case .longBreak: L10n.tr("Long Break", zh: "长休息")
        }
    }

    public var isBreak: Bool {
        self != .work
    }
}

public struct PomodoroContext: Equatable, Sendable {
    public var phase: PomodoroPhase
    /// 1-based current work cycle index (1...totalCycles).
    public var currentCycle: Int
    public var totalCycles: Int
    public var completedWorkCycles: Int

    public init(phase: PomodoroPhase, currentCycle: Int, totalCycles: Int, completedWorkCycles: Int) {
        self.phase = phase
        self.currentCycle = currentCycle
        self.totalCycles = totalCycles
        self.completedWorkCycles = completedWorkCycles
    }
}

public struct ActiveSession: Equatable, Sendable {
    public var kind: SessionKind
    public var label: String?
    public var start: Date
    public var plannedEnd: Date
    public var pausedAt: Date?
    public var pomodoro: PomodoroContext?

    public var isPaused: Bool { pausedAt != nil }

    public var plannedDuration: TimeInterval { max(1, plannedEnd.timeIntervalSince(start)) }

    public func remaining(at date: Date) -> TimeInterval {
        let reference = pausedAt ?? date
        return max(0, plannedEnd.timeIntervalSince(reference))
    }

    public var displayTitle: String {
        if let label, !label.isEmpty { return label }
        if let pomodoro {
            return L10n.format("Pomodoro · %@ (%d/%d)", zh: "番茄钟 · %@ (%d/%d)", pomodoro.phase.title, pomodoro.currentCycle, pomodoro.totalCycles)
        }
        return L10n.format("%@ Session", zh: "%@会话", kind.title)
    }

    public var isFocusLike: Bool {
        switch kind {
        case .focus: true
        case .pomodoro: pomodoro?.phase == .work
        case .meeting, .breakTime, .timer: false
        }
    }

    public var isBreakLike: Bool {
        switch kind {
        case .breakTime: true
        case .pomodoro: pomodoro?.phase.isBreak == true
        case .focus, .meeting, .timer: false
        }
    }
}

public struct SessionSummary: Equatable, Sendable {
    public var kind: SessionKind
    public var label: String?
    public var start: Date
    public var end: Date
    public var completed: Bool
    public var focusPercent: Double?
    public var score: FocusScore?
    public var distractions: Int
    public var recordID: PersistentIdentifier?
    public var pomodoroPhase: PomodoroPhase?
}

// MARK: - Session Engine (Focus / Meeting / Break / Pomodoro / Custom Timer)

@MainActor
@Observable
public final class SessionEngine {
    public private(set) var active: ActiveSession?
    public private(set) var now = Date()
    public private(set) var lastSummary: SessionSummary?

    @ObservationIgnored public var onStart: ((ActiveSession) -> Void)?
    @ObservationIgnored public var onEnd: ((SessionSummary) -> Void)?
    @ObservationIgnored public var onTick: ((ActiveSession?, Date) -> Void)?

    @ObservationIgnored private let modelContext: ModelContext
    @ObservationIgnored private let classifier: ClassificationService
    @ObservationIgnored private let preferences: TimeTrackingPreferences
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var distractions = 0

    public static let minimumReviewDuration: TimeInterval = 5 * 60
    public static let presetMinutes = [5, 10, 15, 20, 25, 30, 45, 50, 60, 90, 120]

    public init(modelContext: ModelContext, classifier: ClassificationService, preferences: TimeTrackingPreferences) {
        self.modelContext = modelContext
        self.classifier = classifier
        self.preferences = preferences
    }

    // MARK: Standard Focus / Meeting / Break

    public func start(_ kind: SessionKind, minutes: Int? = nil, label: String? = nil) {
        if kind == .pomodoro {
            startPomodoro(workMinutes: minutes)
            return
        }
        let durationMinutes = max(1, minutes ?? preferences.defaultMinutes(for: kind))
        startInternal(
            kind: kind,
            label: label,
            seconds: TimeInterval(durationMinutes * 60),
            pomodoro: nil
        )
    }

    // MARK: Custom Countdown Timer

    public func startTimer(minutes: Int, seconds: Int = 0, label: String? = nil) {
        let totalSeconds = max(1, minutes * 60 + seconds)
        startInternal(
            kind: .timer,
            label: label?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? label : "Timer",
            seconds: TimeInterval(totalSeconds),
            pomodoro: nil
        )
    }

    // MARK: Pomodoro Mode

    public func startPomodoro(
        phase: PomodoroPhase = .work,
        cycle: Int = 1,
        completedWorkCycles: Int = 0,
        workMinutes: Int? = nil
    ) {
        let totalCycles = max(2, preferences.pomodoroCyclesBeforeLongBreak)
        let clampedCycle = min(max(1, cycle), totalCycles)
        let minutes: Int
        switch phase {
        case .work:
            minutes = max(1, workMinutes ?? preferences.pomodoroWorkMinutes)
        case .shortBreak:
            minutes = max(1, preferences.pomodoroShortBreakMinutes)
        case .longBreak:
            minutes = max(1, preferences.pomodoroLongBreakMinutes)
        }
        let context = PomodoroContext(
            phase: phase,
            currentCycle: clampedCycle,
            totalCycles: totalCycles,
            completedWorkCycles: completedWorkCycles
        )
        startInternal(
            kind: .pomodoro,
            label: nil,
            seconds: TimeInterval(minutes * 60),
            pomodoro: context
        )
    }

    public func skipPomodoroPhase() {
        guard let session = active, let pomo = session.pomodoro else { return }
        finish(completed: false, autoAdvancePomodoro: false)
        advancePomodoro(from: pomo, forceStart: true)
    }

    // MARK: Controls (Pause / Resume / Extend / Stop)

    public func togglePause() {
        guard var session = active else { return }
        let current = Date()
        if let pausedAt = session.pausedAt {
            let pausedDuration = current.timeIntervalSince(pausedAt)
            session.plannedEnd.addTimeInterval(pausedDuration)
            session.pausedAt = nil
            active = session
            now = current
            onTick?(active, now)
        } else {
            session.pausedAt = current
            active = session
            now = current
            onTick?(active, now)
        }
    }

    public func extend(minutes: Int) {
        guard var session = active else { return }
        session.plannedEnd.addTimeInterval(TimeInterval(minutes * 60))
        active = session
        onTick?(active, now)
    }

    public func stop() {
        guard active != nil else { return }
        finish(completed: false, autoAdvancePomodoro: false)
    }

    public func recordDistraction() {
        distractions += 1
    }

    public func rate(_ rating: Int, summary: SessionSummary) {
        guard let id = summary.recordID, let record = modelContext.model(for: id) as? SessionRecord else { return }
        record.rating = rating
        try? modelContext.save()
    }

    public func dismissSummary() {
        lastSummary = nil
    }

    // MARK: Internals

    private func startInternal(kind: SessionKind, label: String?, seconds: TimeInterval, pomodoro: PomodoroContext?) {
        if active != nil {
            finish(completed: false, autoAdvancePomodoro: false)
        }
        let start = Date()
        let session = ActiveSession(
            kind: kind,
            label: label,
            start: start,
            plannedEnd: start.addingTimeInterval(seconds),
            pausedAt: nil,
            pomodoro: pomodoro
        )
        active = session
        now = start
        distractions = 0
        lastSummary = nil
        startTicker()
        onStart?(session)
        onTick?(session, start)
    }

    private func startTicker() {
        ticker?.cancel()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self, let session = self.active else { return }
                let current = Date()
                self.now = current
                if !session.isPaused && current >= session.plannedEnd {
                    self.finish(completed: true, autoAdvancePomodoro: true)
                    return
                }
                self.onTick?(self.active, current)
            }
        }
    }

    private func finish(completed: Bool, autoAdvancePomodoro: Bool) {
        guard let session = active else { return }
        ticker?.cancel()
        ticker = nil
        active = nil
        let end = min(Date(), session.plannedEnd)
        let elapsed = max(0, end.timeIntervalSince(session.start))
        let isShort = elapsed < Self.minimumReviewDuration

        let shouldDiscard = isShort && !completed
        if shouldDiscard {
            lastSummary = nil
            let summary = SessionSummary(
                kind: session.kind,
                label: session.label,
                start: session.start,
                end: end,
                completed: false,
                distractions: distractions,
                pomodoroPhase: session.pomodoro?.phase
            )
            onEnd?(summary)
            onTick?(nil, Date())
            return
        }

        let record = SessionRecord(
            kind: session.kind,
            label: session.displayTitle,
            start: session.start,
            end: end,
            plannedDuration: session.plannedDuration
        )
        record.distractions = distractions

        var summary = SessionSummary(
            kind: session.kind,
            label: session.label,
            start: session.start,
            end: end,
            completed: completed,
            distractions: distractions,
            pomodoroPhase: session.pomodoro?.phase
        )

        if !session.isBreakLike && session.kind != .timer {
            let computed = metrics(from: session.start, to: end, planned: session.plannedDuration)
            if computed.activeTime > 0 {
                summary.focusPercent = computed.focusTime / computed.activeTime
                record.focusPercent = summary.focusPercent
            }
            if session.isFocusLike {
                summary.score = computed.score
                record.focusScore = computed.score?.value
            }
        }

        modelContext.insert(record)
        try? modelContext.save()
        summary.recordID = record.persistentModelID

        if !session.isBreakLike && session.kind != .timer && !isShort {
            lastSummary = summary
        } else {
            lastSummary = nil
        }

        onEnd?(summary)
        onTick?(nil, Date())

        if completed, autoAdvancePomodoro, let pomo = session.pomodoro {
            advancePomodoro(from: pomo, forceStart: false)
        }
    }

    private func advancePomodoro(from pomo: PomodoroContext, forceStart: Bool) {
        switch pomo.phase {
        case .work:
            let nextCompleted = pomo.completedWorkCycles + 1
            let isLongBreak = pomo.currentCycle >= pomo.totalCycles
            guard forceStart || preferences.pomodoroAutoStartBreaks else { return }
            startPomodoro(
                phase: isLongBreak ? .longBreak : .shortBreak,
                cycle: pomo.currentCycle,
                completedWorkCycles: nextCompleted
            )
        case .shortBreak:
            guard forceStart || preferences.pomodoroAutoStartWork else { return }
            startPomodoro(
                phase: .work,
                cycle: min(pomo.currentCycle + 1, pomo.totalCycles),
                completedWorkCycles: pomo.completedWorkCycles
            )
        case .longBreak:
            guard forceStart || preferences.pomodoroAutoStartWork else { return }
            startPomodoro(
                phase: .work,
                cycle: 1,
                completedWorkCycles: pomo.completedWorkCycles
            )
        }
    }

    private func metrics(from start: Date, to end: Date, planned: TimeInterval) -> DayMetrics {
        let segments = (try? modelContext.fetch(FetchDescriptor<ActivitySegment>(
            predicate: #Predicate { $0.end > start && $0.start < end }
        ))) ?? []
        let samples = segments.map { segment -> SegmentSample in
            var sample = SegmentSample(segment)
            sample.start = max(sample.start, start)
            sample.end = min(sample.end, end)
            return sample
        }
        var config = FocusScoreConfig()
        config.focusGoal = planned
        config.minimumActiveTime = 5 * 60
        config.deepWorkMinimum = min(config.deepWorkMinimum, max(60, end.timeIntervalSince(start) * 0.8))
        return DayMetrics.compute(samples, categories: classifier.categoryLookup, config: config)
    }
}

// MARK: - Break Reminder & Work Hours Monitor

@MainActor
public final class BreakReminder {
    public static let minimumBreak: TimeInterval = 5 * 60

    private let preferences: TimeTrackingPreferences
    private let sessions: SessionEngine
    private let notifier: any TrackingNotificationPosting
    private var streakStart: Date?
    private var awaySince: Date?
    private var nextReminder: Date?

    public init(
        preferences: TimeTrackingPreferences,
        sessions: SessionEngine,
        notifier: any TrackingNotificationPosting,
        modelContext: ModelContext? = nil,
        now: Date = .now
    ) {
        self.preferences = preferences
        self.sessions = sessions
        self.notifier = notifier
        if let modelContext {
            let since = now.addingTimeInterval(-12 * 3600)
            let segments = (try? modelContext.fetch(FetchDescriptor<ActivitySegment>(predicate: #Predicate { $0.end > since }))) ?? []
            streakStart = Self.stretchStart(segments.map { ($0.start, $0.end) }, now: now)
        }
    }

    public func handle(_ sample: TrackerSample) {
        if sessions.active?.isBreakLike == true {
            streakStart = nil
            awaySince = nil
            nextReminder = nil
            return
        }
        if sample.isAway {
            if awaySince == nil { awaySince = sample.date.addingTimeInterval(-sample.idleSeconds) }
            return
        }
        if let awaySince {
            self.awaySince = nil
            if sample.date.timeIntervalSince(awaySince) >= Self.minimumBreak {
                streakStart = nil
                nextReminder = nil
            }
        }
        let start = streakStart ?? sample.date
        streakStart = start
        guard preferences.breakRemindersEnabled else { return }

        let due = nextReminder ?? start.addingTimeInterval(TimeInterval(preferences.breakReminderMinutes * 60))
        guard sample.date >= due else { return }
        let minutes = Int(sample.date.timeIntervalSince(start) / 60)
        notifier.post(
            .breakReminder,
            title: L10n.tr("Time for a break", zh: "该休息一下了"),
            body: L10n.format("You've been using your Mac for %d minutes without a break.", zh: "你已经连续使用 Mac %d 分钟没有休息了。", minutes)
        )
        snooze(from: sample.date)
    }

    /// Confirms the user is taking a break now and resets the continuous-use streak.
    public func confirmBreak() {
        streakStart = nil
        awaySince = nil
        nextReminder = nil
    }

    public func snooze(from date: Date = .now) {
        nextReminder = date.addingTimeInterval(TimeInterval(preferences.snoozeMinutes * 60))
    }

    static func stretchStart(_ segments: [(start: Date, end: Date)], now: Date) -> Date? {
        let latestFirst = segments.sorted { $0.end > $1.end }
        guard let last = latestFirst.first, now.timeIntervalSince(last.end) < minimumBreak else { return nil }
        var start = last.start
        for segment in latestFirst.dropFirst() {
            guard start.timeIntervalSince(segment.end) < minimumBreak else { break }
            start = min(start, segment.start)
        }
        return start
    }
}

@MainActor
public final class WorkHoursMonitor {
    private let preferences: TimeTrackingPreferences
    private let notifier: any TrackingNotificationPosting
    private var day: Date
    private var worked: TimeInterval
    private var lastSample: Date?
    private var notifiedTarget = false
    private var notifiedOvertime = false

    public init(
        preferences: TimeTrackingPreferences,
        notifier: any TrackingNotificationPosting,
        modelContext: ModelContext,
        now: Date = .now
    ) {
        self.preferences = preferences
        self.notifier = notifier
        let today = Calendar.current.startOfDay(for: now)
        day = today
        let segments = (try? modelContext.fetch(FetchDescriptor<ActivitySegment>(predicate: #Predicate { $0.end > today }))) ?? []
        worked = segments.reduce(0) { $0 + max(0, $1.end.timeIntervalSince(max($1.start, today))) }
        let calendar = Calendar.current
        notifiedTarget = preferences.workHoursTargetNotifiedAt.map { calendar.isDate($0, inSameDayAs: today) } ?? false
        notifiedOvertime = preferences.overtimeNotifiedAt.map { calendar.isDate($0, inSameDayAs: today) } ?? false
    }

    public func handle(_ sample: TrackerSample) {
        let today = Calendar.current.startOfDay(for: sample.date)
        if today != day {
            day = today
            worked = 0
            notifiedTarget = false
            notifiedOvertime = false
        }
        defer { lastSample = sample.date }
        guard !sample.isAway, let lastSample else { return }
        worked += min(max(0, sample.date.timeIntervalSince(lastSample)), 90)

        guard preferences.workHoursNotifications else { return }
        let target = preferences.workHoursTarget * 3600
        if !notifiedTarget, worked >= target {
            notifiedTarget = true
            preferences.workHoursTargetNotifiedAt = sample.date
            notifier.post(
                .workHours,
                title: L10n.tr("Work hours target reached", zh: "已达成今日工作时长目标"),
                body: L10n.format("You've tracked %@ today. Consider wrapping up.", zh: "今天已追踪 %@，可以考虑收尾休息了。", Self.format(worked))
            )
        } else if !notifiedOvertime, worked >= target + 3600 {
            notifiedOvertime = true
            preferences.overtimeNotifiedAt = sample.date
            notifier.post(
                .workHours,
                title: L10n.tr("You're overworking", zh: "工作时间过长提醒"),
                body: L10n.format("%@ tracked today — an hour past your target.", zh: "今天已追踪 %@，已超出目标时长 1 小时。", Self.format(worked))
            )
        }
    }

    private static func format(_ interval: TimeInterval) -> String {
        let minutes = Int(interval / 60)
        return "\(minutes / 60)h \(minutes % 60)m"
    }
}

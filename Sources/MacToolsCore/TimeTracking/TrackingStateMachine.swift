import Foundation

public enum TrackerEffect: Equatable, Sendable {
    case open(ActivityContext, Date)
    case extend(Date)
    case close(Date)
}

/// Pure state machine that turns periodic/event samples of the frontmost context into segment
/// open/extend/close effects. Kept free of AppKit and storage so it can be unit tested.
public struct TrackingStateMachine: Sendable {
    public var idleThreshold: TimeInterval
    public var maxTickGap: TimeInterval

    public private(set) var current: ActivityContext?
    public private(set) var currentStart: Date?
    public private(set) var lastTick: Date?

    public init(idleThreshold: TimeInterval = 300, maxTickGap: TimeInterval = 150) {
        self.idleThreshold = idleThreshold
        self.maxTickGap = maxTickGap
    }

    public mutating func tick(
        now: Date,
        context: ActivityContext?,
        idleSeconds: TimeInterval,
        idleExempt: Bool = false
    ) -> [TrackerEffect] {
        defer { lastTick = now }
        var effects: [TrackerEffect] = []

        if let lastTick, current != nil, now.timeIntervalSince(lastTick) > maxTickGap {
            effects += finish(at: lastTick)
        }

        guard let context else {
            return effects + finish(at: now)
        }

        if !idleExempt && idleSeconds >= idleThreshold {
            let lastInput = now.addingTimeInterval(-idleSeconds)
            return effects + finish(at: max(lastInput, currentStart ?? lastInput))
        }

        if context == current {
            effects.append(.extend(now))
        } else {
            effects += finish(at: now)
            current = context
            currentStart = now
            effects.append(.open(context, now))
        }
        return effects
    }

    public mutating func suspend(at date: Date) -> [TrackerEffect] {
        lastTick = date
        return finish(at: date)
    }

    private mutating func finish(at date: Date) -> [TrackerEffect] {
        guard current != nil else { return [] }
        let end = max(date, currentStart ?? date)
        current = nil
        currentStart = nil
        return [.close(end)]
    }
}

/// Decides how to react to a window-title change so noisy apps (like terminal spinners) don't
/// trigger constant sampling.
public struct TitleChangeThrottle: Sendable {
    public enum Decision: Equatable, Sendable {
        case handleNow
        case deferUntil(Date)
        case ignore
    }

    public var burstCount = 4
    public var burstWindow: TimeInterval = 2
    public var interval: TimeInterval = 5
    public var calmAfter: TimeInterval = 30

    private var recent: [String: [Date]] = [:]
    private var noisyUntil: [String: Date] = [:]
    private var lastHandled: [String: Date] = [:]
    private var pending: Set<String> = []

    public init() {}

    public func isNoisy(_ app: String, at date: Date) -> Bool {
        (noisyUntil[app] ?? .distantPast) > date
    }

    public mutating func titleChanged(app: String, at date: Date) -> Decision {
        var times = (recent[app] ?? []).filter { date.timeIntervalSince($0) < burstWindow }
        times.append(date)
        recent[app] = times
        if times.count > burstCount { noisyUntil[app] = date.addingTimeInterval(calmAfter) }

        guard isNoisy(app, at: date) else {
            lastHandled[app] = date
            return .handleNow
        }
        if pending.contains(app) { return .ignore }
        let next = (lastHandled[app] ?? .distantPast).addingTimeInterval(interval)
        if next <= date {
            lastHandled[app] = date
            return .handleNow
        }
        pending.insert(app)
        return .deferUntil(next)
    }

    public mutating func deferredHandled(app: String, at date: Date) {
        pending.remove(app)
        lastHandled[app] = date
    }

    public mutating func cancelPending(app: String) {
        pending.remove(app)
    }
}

// MARK: - Activity Blocks (cleaned activity log rows)

public struct ActivityBlock: Identifiable, Sendable {
    public var id: String { "\(bundleID)-\(Int(start.timeIntervalSince1970))-\(Int(end.timeIntervalSince1970))" }
    public var start: Date
    public var end: Date
    public var bundleID: String
    public var appName: String
    public var domain: String?
    public var title: String?
    public var categoryKey: String
    public var duration: TimeInterval

    public var displayName: String { domain ?? appName }

    /// Strips animated spinner/status prefixes commonly emitted by terminals and CLI tools.
    public static func stripStatusPrefix(_ title: String) -> String {
        let spinners: Set<Character> = ["✳", "◐", "◓", "◑", "◒", "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏", "⣾", "⣽", "⣻", "⢿", "⡿", "⣟", "⣯", "⣷", "●", "•", "▸", "▶"]
        var s = title.trimmingCharacters(in: .whitespacesAndNewlines)
        while let first = s.first, spinners.contains(first) {
            s = String(s.dropFirst()).trimmingCharacters(in: .whitespaces)
        }
        return s
    }

    public static func clean(_ title: String, appName: String) -> String? {
        let stripped = stripStatusPrefix(title)
        if stripped.isEmpty || stripped.caseInsensitiveCompare(appName) == .orderedSame {
            return nil
        }
        return stripped
    }
}

public enum ActivityBlocks {
    /// Merges adjacent segments of the same app/domain/category separated by short gaps into clean log rows.
    public static func build(_ segments: [ActivitySegment], mergeGap: TimeInterval = 120) -> [ActivityBlock] {
        let sorted = segments.sortedByStart().filter { $0.duration >= 1 }
        var blocks: [ActivityBlock] = []
        for segment in sorted {
            let cleanedTitle = segment.title.flatMap { ActivityBlock.clean($0, appName: segment.appName) }
            if let last = blocks.last,
               last.bundleID == segment.bundleID,
               last.domain == segment.domain,
               last.categoryKey == segment.categoryKey,
               segment.start.timeIntervalSince(last.end) <= mergeGap {
                blocks[blocks.count - 1].end = max(last.end, segment.end)
                blocks[blocks.count - 1].duration += segment.duration
                if blocks[blocks.count - 1].title == nil, let cleanedTitle {
                    blocks[blocks.count - 1].title = cleanedTitle
                }
            } else {
                blocks.append(ActivityBlock(
                    start: segment.start,
                    end: segment.end,
                    bundleID: segment.bundleID,
                    appName: segment.appName,
                    domain: segment.domain,
                    title: cleanedTitle,
                    categoryKey: segment.categoryKey,
                    duration: segment.duration
                ))
            }
        }
        return blocks
    }
}

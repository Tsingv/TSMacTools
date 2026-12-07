import Foundation

// MARK: - Segment Sample

public struct SegmentSample: Sendable, Hashable {
    public var start: Date
    public var end: Date
    public var categoryKey: String
    public var bundleID: String
    public var appName: String
    public var domain: String?

    public init(start: Date, end: Date, categoryKey: String, bundleID: String, appName: String = "", domain: String? = nil) {
        self.start = start
        self.end = end
        self.categoryKey = categoryKey
        self.bundleID = bundleID
        self.appName = appName
        self.domain = domain
    }

    public var duration: TimeInterval { max(0, end.timeIntervalSince(start)) }
}

public extension SegmentSample {
    init(_ segment: ActivitySegment) {
        self.init(
            start: segment.start,
            end: segment.end,
            categoryKey: segment.categoryKey,
            bundleID: segment.bundleID,
            appName: segment.appName,
            domain: segment.domain
        )
    }
}

// MARK: - Focus Score & Day Metrics

public struct FocusScoreConfig: Sendable {
    public var focusGoal: TimeInterval = 4 * 3600
    public var deepWorkMinimum: TimeInterval = 25 * 60
    public var interruptionTolerance: TimeInterval = 3 * 60
    public var pauseTolerance: TimeInterval = 10 * 60
    public var minimumFocusShare: Double = 0.75
    public var distractionAllowance: Double = 0.02
    public var distractionLimit: Double = 0.12
    public var switchNoiseFloor: TimeInterval = 30
    public var minimumActiveTime: TimeInterval = 15 * 60

    public init() {}
}

public struct FocusScore: Sendable, Equatable, Codable {
    public struct Part: Sendable, Equatable, Codable {
        public var points: Int
        public var maximum: Int

        public init(maximum: Int, fraction: Double) {
            self.maximum = maximum
            self.points = Int((Double(maximum) * min(1, max(0, fraction))).rounded())
        }

        public var fraction: Double { Double(points) / Double(maximum) }
    }

    public var focusTime: Part
    public var continuity: Part
    public var distraction: Part
    public var focusGoal: TimeInterval
    public var sustainedRatio: Double
    public var distractionRatio: Double

    public var value: Int { focusTime.points + continuity.points + distraction.points }
    public var label: String { Self.label(for: value) }

    public static func label(for value: Int) -> String {
        switch value {
        case 96...: L10n.tr("Very High", zh: "极高")
        case 81...: L10n.tr("High", zh: "高")
        case 61...: L10n.tr("OK", zh: "良好")
        case 41...: L10n.tr("Low", zh: "较低")
        default: L10n.tr("Very Low", zh: "极低")
        }
    }

    public static func compute(_ metrics: DayMetrics, config: FocusScoreConfig) -> FocusScore? {
        let workTime = metrics.activeTime - metrics.meetingTime
        guard metrics.activeTime >= config.minimumActiveTime, workTime > 0 else { return nil }

        let sustainedRatio = metrics.focusTime > 0 ? min(1, metrics.sustainedFocusTime / metrics.focusTime) : 0
        let distractionRatio = min(1, metrics.distractingTime / workTime)
        let distractionLost = (distractionRatio - config.distractionAllowance) / (config.distractionLimit - config.distractionAllowance)
        return FocusScore(
            focusTime: Part(maximum: 50, fraction: metrics.focusTime / config.focusGoal),
            continuity: Part(maximum: 30, fraction: sustainedRatio),
            distraction: Part(maximum: 20, fraction: 1 - distractionLost),
            focusGoal: config.focusGoal,
            sustainedRatio: sustainedRatio,
            distractionRatio: distractionRatio
        )
    }
}

public struct DayMetrics: Sendable, Codable, Equatable {
    public var activeTime: TimeInterval = 0
    public var focusTime: TimeInterval = 0
    public var deepWorkTime: TimeInterval = 0
    public var sustainedFocusTime: TimeInterval = 0
    public var longestFocusStretch: TimeInterval = 0
    public var meetingTime: TimeInterval = 0
    public var distractingTime: TimeInterval = 0
    public var contextSwitches = 0
    public var byCategory: [String: TimeInterval] = [:]
    public var byApp: [String: TimeInterval] = [:]
    public var byDomain: [String: TimeInterval] = [:]
    public var byHour: [Int: TimeInterval] = [:]
    public var score: FocusScore?

    public init() {}

    public var trackedTime: TimeInterval { activeTime }

    public var switchesPerHour: Double {
        activeTime > 0 ? Double(contextSwitches) / (activeTime / 3600) : 0
    }

    public static func compute(
        _ samples: [SegmentSample],
        categories: [String: CategoryDefinition],
        config: FocusScoreConfig = FocusScoreConfig(),
        calendar: Calendar = .current
    ) -> DayMetrics {
        let sorted = samples.filter { $0.duration > 0 }.sorted { $0.start < $1.start }
        var metrics = DayMetrics()
        let isFocus = { (key: String) in categories[key]?.isFocusTime ?? false }

        for sample in sorted {
            let duration = sample.duration
            let category = categories[sample.categoryKey]
            metrics.activeTime += duration
            metrics.byCategory[sample.categoryKey, default: 0] += duration
            metrics.byApp[sample.appName.isEmpty ? sample.bundleID : sample.appName, default: 0] += duration
            if let domain = sample.domain { metrics.byDomain[domain, default: 0] += duration }
            if category?.isFocusTime == true { metrics.focusTime += duration }
            if category?.isMeeting == true { metrics.meetingTime += duration }
            if category?.isDistracting == true { metrics.distractingTime += duration }
            metrics.addToHours(sample, calendar: calendar)
        }

        metrics.contextSwitches = countSwitches(sorted, isFocus: isFocus, noiseFloor: config.switchNoiseFloor)
        let stretches = focusStretches(sorted, isFocus: isFocus, config: config)
        metrics.deepWorkTime = stretches.deepWork
        metrics.sustainedFocusTime = stretches.sustained
        metrics.longestFocusStretch = stretches.longest
        metrics.score = FocusScore.compute(metrics, config: config)
        return metrics
    }

    private mutating func addToHours(_ sample: SegmentSample, calendar: Calendar) {
        var cursor = sample.start
        while cursor < sample.end {
            let hourStart = calendar.dateInterval(of: .hour, for: cursor)?.start ?? cursor
            let hourEnd = hourStart.addingTimeInterval(3600)
            let sliceEnd = min(hourEnd, sample.end)
            byHour[calendar.component(.hour, from: cursor), default: 0] += sliceEnd.timeIntervalSince(cursor)
            cursor = sliceEnd
        }
    }

    static func countSwitches(_ samples: [SegmentSample], isFocus: (String) -> Bool, noiseFloor: TimeInterval) -> Int {
        var visits: [(kind: String?, duration: TimeInterval)] = []
        for sample in samples {
            let kind = isFocus(sample.categoryKey) ? nil : sample.categoryKey
            if let last = visits.last, last.kind == kind {
                visits[visits.count - 1].duration += sample.duration
            } else {
                visits.append((kind, sample.duration))
            }
        }
        let kinds = visits.filter { $0.duration >= noiseFloor }.map(\.kind)
        return zip(kinds, kinds.dropFirst()).filter { $0 != $1 }.count
    }

    static func focusStretches(
        _ samples: [SegmentSample],
        isFocus: (String) -> Bool,
        config: FocusScoreConfig
    ) -> (sustained: TimeInterval, deepWork: TimeInterval, longest: TimeInterval) {
        var sustained: TimeInterval = 0
        var deepWork: TimeInterval = 0
        var longest: TimeInterval = 0
        var stretch: TimeInterval = 0
        var detours: TimeInterval = 0
        var detour: TimeInterval = 0
        var lastEnd: Date?

        func flush() {
            if stretch > 0 {
                let share = stretch / (stretch + detours)
                let byLength = min(1, stretch / config.deepWorkMinimum)
                let byShare = min(1, max(0, 1 - (config.minimumFocusShare - share) / 0.25))
                sustained += stretch * byLength * byShare
                if share >= config.minimumFocusShare {
                    if stretch >= config.deepWorkMinimum { deepWork += stretch }
                    longest = max(longest, stretch)
                }
            }
            stretch = 0
            detours = 0
            detour = 0
        }

        for sample in samples {
            if let lastEnd, sample.start.timeIntervalSince(lastEnd) > config.pauseTolerance { flush() }
            if isFocus(sample.categoryKey) {
                stretch += sample.duration
                detours += detour
                detour = 0
            } else if stretch > 0 {
                detour += sample.duration
                if detour > config.interruptionTolerance { flush() }
            }
            lastEnd = max(lastEnd ?? sample.end, sample.end)
        }
        flush()
        return (sustained, deepWork, longest)
    }
}

// MARK: - Parallel Work Streams (TimeEntries)

public struct TimeEntry: Identifiable {
    public var categoryKey: String
    public private(set) var segments: [ActivitySegment]
    public let start: Date
    public private(set) var end: Date
    public private(set) var activeTime: TimeInterval

    init(categoryKey: String, segment: ActivitySegment, start: Date, end: Date) {
        self.categoryKey = categoryKey
        self.segments = [segment]
        self.start = start
        self.end = end
        self.activeTime = max(0, end.timeIntervalSince(start))
    }

    mutating func append(_ segment: ActivitySegment, start: Date, end: Date) {
        segments.append(segment)
        self.end = max(self.end, end)
        self.activeTime += max(0, end.timeIntervalSince(start))
    }

    public var key: String { "\(categoryKey)-\(Int(start.timeIntervalSince1970))" }
    public var id: String { key }

    public var usage: [(name: String, bundleID: String, time: TimeInterval)] {
        var time: [String: (String, TimeInterval)] = [:]
        for segment in segments {
            let name = segment.domain ?? segment.appName
            time[name, default: (segment.bundleID, 0)].1 += segment.duration
        }
        return time.map { (name: $0.key, bundleID: $0.value.0, time: $0.value.1) }.sorted { $0.time > $1.time }
    }

    public var summaryLine: String {
        let names = usage.prefix(3).map(\.name)
        switch names.count {
        case 0: return "Activity"
        case 1: return names[0]
        default:
            let head = names.dropLast().joined(separator: ", ")
            return "\(head) and \(names[names.count - 1])"
        }
    }
}

public struct TimeEntryConfig: Sendable {
    public var mergeGap: TimeInterval = 30 * 60
    public var maxSpan: TimeInterval = 2 * 3600
    public var minActiveTime: TimeInterval = 5 * 60

    public init() {}
}

public enum TimeEntries {
    public static func build(_ segments: [ActivitySegment], config: TimeEntryConfig = TimeEntryConfig()) -> [TimeEntry] {
        var entries: [TimeEntry] = []
        let spans = segments.map { (segment: $0, start: $0.start, end: $0.end, categoryKey: $0.categoryKey) }
        for (category, members) in Dictionary(grouping: spans, by: \.categoryKey) {
            var open: Int?
            for member in members.sorted(by: { $0.start < $1.start }) {
                if let index = open,
                   member.start.timeIntervalSince(entries[index].end) <= config.mergeGap,
                   member.end.timeIntervalSince(entries[index].start) <= config.maxSpan {
                    entries[index].append(member.segment, start: member.start, end: member.end)
                } else {
                    entries.append(TimeEntry(categoryKey: category, segment: member.segment, start: member.start, end: member.end))
                    open = entries.count - 1
                }
            }
        }
        return entries.sorted { $0.start < $1.start }
    }

    public static func significant(_ entries: [TimeEntry], config: TimeEntryConfig = TimeEntryConfig()) -> [TimeEntry] {
        entries.filter { $0.activeTime >= config.minActiveTime }
    }
}

// MARK: - Review List

public struct ReviewItem: Identifiable, Sendable {
    public var id: String { classificationKey }
    public var classificationKey: String
    public var bundleID: String
    public var appName: String
    public var domain: String?
    public var categoryKey: String
    public var source: ClassificationSource
    public var totalTime: TimeInterval

    public var displayName: String { domain ?? appName }
    public var ruleField: RuleField { domain != nil ? .domain : .bundleID }
    public var rulePattern: String { domain ?? bundleID }
}

public enum ReviewList {
    public static func build(_ segments: [ActivitySegment], reviewed: Set<String>, minDuration: TimeInterval = 60) -> [ReviewItem] {
        var grouped: [String: (segment: ActivitySegment, total: TimeInterval)] = [:]
        for segment in segments {
            let source = segment.classificationSource
            guard source == .pending || source == .guess || (source == .ai && !reviewed.contains(segment.classificationKey)) else {
                continue
            }
            let key = segment.classificationKey
            if let existing = grouped[key] {
                grouped[key] = (existing.segment, existing.total + segment.duration)
            } else {
                grouped[key] = (segment, segment.duration)
            }
        }
        return grouped.values
            .filter { $0.total >= minDuration }
            .map { pair in
                ReviewItem(
                    classificationKey: pair.segment.classificationKey,
                    bundleID: pair.segment.bundleID,
                    appName: pair.segment.appName,
                    domain: pair.segment.domain,
                    categoryKey: pair.segment.categoryKey,
                    source: pair.segment.classificationSource,
                    totalTime: pair.total
                )
            }
            .sorted { $0.totalTime > $1.totalTime }
    }
}

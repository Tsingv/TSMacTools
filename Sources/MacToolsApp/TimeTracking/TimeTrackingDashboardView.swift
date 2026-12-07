import Charts
import MacToolsCore
import SwiftData
import SwiftUI

struct TimeTrackingDashboardView: View {
    @Environment(TimeTrackingController.self) private var controller
    @Query private var unconfirmedSegments: [ActivitySegment]

    init() {
        let since = Calendar.current.date(byAdding: .day, value: -30, to: .now) ?? .now
        let pending = ClassificationSource.pending.rawValue
        let guess = ClassificationSource.guess.rawValue
        let ai = ClassificationSource.ai.rawValue
        _unconfirmedSegments = Query(filter: #Predicate<ActivitySegment> {
            $0.end > since && (
                $0.classificationSourceRaw == pending ||
                $0.classificationSourceRaw == guess ||
                $0.classificationSourceRaw == ai
            )
        })
    }

    var body: some View {
        @Bindable var model = controller
        let reviewCount = ReviewList.build(unconfirmedSegments, reviewed: controller.classifier.reviewedKeys).count

        NavigationSplitView {
            List(TimeTrackingPage.allCases, selection: $model.selectedPage) { page in
                Label(page.title, systemImage: page.symbol)
                    .badge(page == .review ? reviewCount : 0)
                    .tag(page)
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 180, ideal: 200)
            .safeAreaInset(edge: .bottom) {
                sidebarFooter
            }
        } detail: {
            switch controller.selectedPage {
            case .today:
                TodayDashboardView(day: controller.selectedDay)
                    .id(controller.selectedDay)
            case .pomodoro:
                PomodoroAndTimerView()
            case .reports:
                ReportsDashboardView()
            case .review:
                ReviewDashboardView(segments: unconfirmedSegments)
            case .categories:
                CategoriesDashboardView()
            case .rules:
                RulesDashboardView()
            }
        }
    }

    private var sidebarFooter: some View {
        @Bindable var prefs = controller.preferences
        return VStack(spacing: 8) {
            Divider()
            HStack(spacing: 8) {
                Button {
                    prefs.trackingPaused.toggle()
                } label: {
                    HStack(spacing: 6) {
                        if !prefs.trackingEnabled || prefs.trackingPaused {
                            Image(systemName: "pause.circle.fill").foregroundStyle(.orange)
                            Text(prefs.trackingEnabled ? "Paused" : "Disabled").foregroundStyle(.orange)
                        } else {
                            Circle().fill(.green).frame(width: 8, height: 8)
                            Text("Tracking")
                        }
                    }
                    .font(.callout)
                }
                .buttonStyle(.plain)
                Spacer()
                if let openSettings = controller.onOpenSettings {
                    Button {
                        openSettings()
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .buttonStyle(.borderless)
                    .help("Open Settings")
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 10)
        }
    }
}

// MARK: - Today View

private struct TodayDashboardView: View {
    @Environment(TimeTrackingController.self) private var controller
    @Query private var segments: [ActivitySegment]
    let day: Date

    init(day: Date) {
        self.day = day
        let nextDay = Calendar.current.date(byAdding: .day, value: 1, to: day) ?? day.addingTimeInterval(86400)
        _segments = Query(filter: #Predicate<ActivitySegment> { $0.end > day && $0.start < nextDay })
    }

    var body: some View {
        let dayEnd = Calendar.current.date(byAdding: .day, value: 1, to: day) ?? day.addingTimeInterval(86400)
        let samples = segments.map { segment -> SegmentSample in
            var s = SegmentSample(segment)
            s.start = max(s.start, day)
            s.end = min(s.end, dayEnd)
            return s
        }
        let metrics = DayMetrics.compute(samples, categories: controller.classifier.categoryLookup, config: controller.scoreConfig)
        let target = controller.preferences.workHoursTarget * 3600
        let entries = TimeEntries.significant(TimeEntries.build(segments))
        let blocks = ActivityBlocks.build(segments).reversed()
        let isToday = Calendar.current.isDateInToday(day)

        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                dayHeader(isToday: isToday)

                // Hero metrics + Focus Score
                HStack(alignment: .center, spacing: 20) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(TrackingFormat.duration(metrics.trackedTime))
                            .font(.system(size: 36, weight: .bold, design: .rounded))
                            .monospacedDigit()
                        Text("of \(TrackingFormat.duration(target)) daily target · \(TrackingFormat.percent(metrics.trackedTime / max(target, 1)))")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        GoalProgressBar(metrics: metrics, target: target)
                        HStack(spacing: 16) {
                            StatPill(color: .blue, label: "Focus", value: TrackingFormat.duration(metrics.focusTime))
                            StatPill(color: .teal, label: "Meetings", value: TrackingFormat.duration(metrics.meetingTime))
                            StatPill(color: .red, label: "Distracted", value: TrackingFormat.duration(metrics.distractingTime))
                            StatPill(color: .purple, label: "Deep Work", value: TrackingFormat.duration(metrics.deepWorkTime))
                        }
                        .padding(.top, 4)
                    }
                    Spacer()
                    FocusScoreRing(score: metrics.score, inProgress: isToday, size: 84)
                }
                .padding(18)
                .background(RoundedRectangle(cornerRadius: 12).fill(.background.secondary))

                // Current Activity & Quick Session Bar (only for Today)
                if isToday {
                    HStack(spacing: 12) {
                        CurrentActivityBanner()
                        QuickSessionStrip()
                    }
                }

                // Parallel Work Streams
                VStack(alignment: .leading, spacing: 10) {
                    Text("Work Streams")
                        .font(.headline)
                    if entries.isEmpty {
                        Text("No significant work streams yet (streams appear after 5+ minutes in a category).")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 8)
                    } else {
                        ForEach(entries) { entry in
                            let category = controller.classifier.category(entry.categoryKey)
                            HStack(spacing: 12) {
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(Color(hex: category.colorHex))
                                    .frame(width: 5, height: 34)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack {
                                        Text(category.displayName).font(.callout.weight(.semibold))
                                        Text("\(entry.start.formatted(date: .omitted, time: .shortened)) – \(entry.end.formatted(date: .omitted, time: .shortened))")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Text(entry.summaryLine)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Text(TrackingFormat.duration(entry.activeTime))
                                    .font(.callout.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            .padding(10)
                            .background(RoundedRectangle(cornerRadius: 8).fill(.background.secondary))
                        }
                    }
                }

                // Top Categories Breakdown
                if !metrics.byCategory.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Categories")
                            .font(.headline)
                        let sortedCats = metrics.byCategory.sorted { $0.value > $1.value }.prefix(8)
                        ForEach(Array(sortedCats), id: \.key) { key, duration in
                            let cat = controller.classifier.category(key)
                            let fraction = duration / max(metrics.activeTime, 1)
                            HStack(spacing: 10) {
                                Circle().fill(Color(hex: cat.colorHex)).frame(width: 9, height: 9)
                                Text(cat.displayName).frame(width: 130, alignment: .leading)
                                GeometryReader { proxy in
                                    RoundedRectangle(cornerRadius: 4)
                                        .fill(Color(hex: cat.colorHex).gradient)
                                        .frame(width: max(4, proxy.size.width * fraction))
                                }
                                .frame(height: 10)
                                Text(TrackingFormat.duration(duration))
                                    .font(.caption.monospacedDigit())
                                    .frame(width: 56, alignment: .trailing)
                                Text(TrackingFormat.percent(fraction))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .frame(width: 38, alignment: .trailing)
                            }
                        }
                    }
                    .padding(16)
                    .background(RoundedRectangle(cornerRadius: 12).fill(.background.secondary))
                }

                // Activity Log
                VStack(alignment: .leading, spacing: 8) {
                    Text("Activity Log")
                        .font(.headline)
                    if blocks.isEmpty {
                        Text("No activity recorded for this day.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 8)
                    } else {
                        ForEach(Array(blocks.prefix(60))) { block in
                            let cat = controller.classifier.category(block.categoryKey)
                            HStack(spacing: 10) {
                                Image(nsImage: TrackingAppIcons.icon(for: block.bundleID))
                                    .resizable()
                                    .frame(width: 20, height: 20)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(block.displayName).font(.callout.weight(.medium)).lineLimit(1)
                                    if let title = block.title {
                                        Text(title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                }
                                Spacer()
                                CategoryPill(category: cat)
                                Text(block.start.formatted(date: .omitted, time: .shortened))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .frame(width: 56, alignment: .trailing)
                                Text(TrackingFormat.duration(block.duration))
                                    .font(.caption.monospacedDigit())
                                    .frame(width: 48, alignment: .trailing)
                            }
                            .padding(.vertical, 4)
                            Divider()
                        }
                    }
                }
            }
            .padding(24)
        }
    }

    private func dayHeader(isToday: Bool) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(isToday ? "Today" : day.formatted(date: .abbreviated, time: .omitted))
                    .font(.title.weight(.bold))
                Text(day.formatted(.dateTime.weekday(.wide).month(.wide).day()))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            HStack(spacing: 6) {
                Button {
                    if let prev = Calendar.current.date(byAdding: .day, value: -1, to: day) {
                        controller.selectedDay = prev
                    }
                } label: {
                    Image(systemName: "chevron.left")
                }
                Button("Today") {
                    controller.selectedDay = Calendar.current.startOfDay(for: .now)
                }
                .disabled(isToday)
                Button {
                    if let next = Calendar.current.date(byAdding: .day, value: 1, to: day),
                       next <= Calendar.current.startOfDay(for: .now) {
                        controller.selectedDay = next
                    }
                } label: {
                    Image(systemName: "chevron.right")
                }
                .disabled(isToday)
            }
        }
    }
}

private struct CurrentActivityBanner: View {
    @Environment(TimeTrackingController.self) private var controller

    var body: some View {
        HStack(spacing: 10) {
            if let ctx = controller.tracker.current, let cat = controller.tracker.currentCategory {
                Image(nsImage: TrackingAppIcons.icon(for: ctx.bundleID))
                    .resizable()
                    .frame(width: 28, height: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(ctx.domain ?? ctx.appName).font(.callout.weight(.medium)).lineLimit(1)
                    Text(ctx.title ?? "Active now").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                CategoryPill(category: cat)
            } else {
                Image(systemName: controller.preferences.trackingPaused ? "pause.circle" : "moon.zzz")
                    .font(.title2).foregroundStyle(.secondary)
                Text(controller.preferences.trackingPaused ? "Tracking paused" : "Away / TSMacTools focused")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 10).fill(.background.secondary))
    }
}

private struct QuickSessionStrip: View {
    @Environment(TimeTrackingController.self) private var controller

    var body: some View {
        HStack(spacing: 8) {
            if let active = controller.sessions.active {
                Image(systemName: active.kind.symbol).foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 1) {
                    Text(active.displayTitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Text(TrackingFormat.countdown(active.remaining(at: controller.sessions.now)))
                        .font(.title3.weight(.semibold).monospacedDigit())
                }
                Spacer()
                Button(active.isPaused ? "Resume" : "Pause") { controller.sessions.togglePause() }
                Button("+5m") { controller.sessions.extend(minutes: 5) }
                Button("Stop") { controller.sessions.stop() }.buttonStyle(.borderedProminent)
            } else {
                Button {
                    controller.sessions.startPomodoro()
                } label: {
                    Label("Pomodoro", systemImage: "timer")
                }
                .buttonStyle(.borderedProminent)
                Button {
                    controller.sessions.start(.focus)
                } label: {
                    Label("Focus", systemImage: "scope")
                }
                Button {
                    controller.sessions.start(.breakTime)
                } label: {
                    Label("Break", systemImage: "cup.and.saucer")
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 10).fill(.background.secondary))
    }
}

// MARK: - Pomodoro & Timer View

private struct PomodoroAndTimerView: View {
    @Environment(TimeTrackingController.self) private var controller
    @Query(sort: \SessionRecord.start, order: .reverse) private var records: [SessionRecord]
    @State private var customMinutes = 10
    @State private var customSeconds = 0
    @State private var customLabel = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("Pomodoro & Timers")
                    .font(.title.weight(.bold))

                // Active Timer / Pomodoro Hero
                if let active = controller.sessions.active {
                    ActiveTimerHeroCard(session: active)
                } else {
                    idlePomodoroCard
                }

                // Last session summary & rating
                if let summary = controller.sessions.lastSummary {
                    SessionSummaryBanner(summary: summary)
                }

                // Quick Sessions (Focus / Meeting / Break)
                VStack(alignment: .leading, spacing: 10) {
                    Text("Timed Sessions")
                        .font(.headline)
                    HStack(spacing: 12) {
                        ForEach(SessionKind.quickCases) { kind in
                            QuickSessionTile(kind: kind)
                        }
                    }
                }

                // Custom Countdown Timer
                VStack(alignment: .leading, spacing: 12) {
                    Text("Custom Countdown Timer")
                        .font(.headline)
                    HStack(spacing: 8) {
                        ForEach([1, 3, 5, 10, 15, 20, 30, 45, 60], id: \.self) { mins in
                            Button("\(mins)m") {
                                controller.sessions.startTimer(minutes: mins, label: "\(mins)m Timer")
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    HStack(spacing: 12) {
                        TextField("Label (optional)", text: $customLabel)
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 220)
                        Stepper("Min: \(customMinutes)", value: $customMinutes, in: 0...240)
                            .frame(width: 130)
                        Stepper("Sec: \(customSeconds)", value: $customSeconds, in: 0...59, step: 5)
                            .frame(width: 130)
                        Button("Start Timer") {
                            controller.sessions.startTimer(
                                minutes: customMinutes,
                                seconds: customSeconds,
                                label: customLabel.isEmpty ? nil : customLabel
                            )
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(customMinutes == 0 && customSeconds == 0)
                    }
                }
                .padding(16)
                .background(RoundedRectangle(cornerRadius: 12).fill(.background.secondary))

                // Recent Sessions History
                VStack(alignment: .leading, spacing: 10) {
                    Text("Recent Sessions")
                        .font(.headline)
                    if records.isEmpty {
                        Text("Completed Pomodoro, Focus, Meeting, Break, and Timer sessions appear here.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(records.prefix(20)) { record in
                            HStack(spacing: 12) {
                                Image(systemName: record.kind.symbol)
                                    .frame(width: 24)
                                    .foregroundStyle(Color.accentColor)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(record.label ?? record.kind.title).font(.callout.weight(.medium))
                                    Text("\(record.start.formatted(date: .abbreviated, time: .shortened)) · \(TrackingFormat.duration(record.duration))")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if let score = record.focusScore {
                                    Text("Score \(score)")
                                        .font(.caption.weight(.medium))
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(Capsule().fill(Color.blue.opacity(0.16)))
                                        .foregroundStyle(.blue)
                                }
                                if let rating = record.rating {
                                    Text("★ \(rating)/10")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 4)
                            Divider()
                        }
                    }
                }
            }
            .padding(24)
        }
    }

    private var idlePomodoroCard: some View {
        let prefs = controller.preferences
        return HStack(spacing: 24) {
            ZStack {
                Circle().stroke(.quaternary, lineWidth: 10)
                VStack(spacing: 4) {
                    Text("\(prefs.pomodoroWorkMinutes):00")
                        .font(.system(size: 32, weight: .bold, design: .rounded))
                        .monospacedDigit()
                    Text("Pomodoro")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 140, height: 140)

            VStack(alignment: .leading, spacing: 10) {
                Text("Pomodoro Focus Cycle")
                    .font(.title3.weight(.semibold))
                Text("\(prefs.pomodoroWorkMinutes)m focus · \(prefs.pomodoroShortBreakMinutes)m short break · \(prefs.pomodoroLongBreakMinutes)m long break every \(prefs.pomodoroCyclesBeforeLongBreak) cycles")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    Button {
                        controller.sessions.startPomodoro(phase: .work)
                    } label: {
                        Label("Start Pomodoro", systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)

                    Button("Short Break (\(prefs.pomodoroShortBreakMinutes)m)") {
                        controller.sessions.startPomodoro(phase: .shortBreak)
                    }
                    .controlSize(.large)

                    Button("Long Break (\(prefs.pomodoroLongBreakMinutes)m)") {
                        controller.sessions.startPomodoro(phase: .longBreak)
                    }
                    .controlSize(.large)
                }
            }
            Spacer()
        }
        .padding(20)
        .background(RoundedRectangle(cornerRadius: 14).fill(.background.secondary))
    }
}

private struct ActiveTimerHeroCard: View {
    @Environment(TimeTrackingController.self) private var controller
    let session: ActiveSession

    var body: some View {
        let remaining = session.remaining(at: controller.sessions.now)
        let progress = max(0, min(1, 1 - remaining / session.plannedDuration))
        let ringColor: Color = session.isBreakLike ? .teal : (session.kind == .timer ? .orange : .accentColor)

        HStack(spacing: 24) {
            ZStack {
                Circle().stroke(.quaternary, lineWidth: 10)
                Circle()
                    .trim(from: 0, to: progress)
                    .stroke(ringColor, style: StrokeStyle(lineWidth: 10, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                VStack(spacing: 2) {
                    Text(TrackingFormat.countdown(remaining))
                        .font(.system(size: 32, weight: .bold, design: .rounded))
                        .monospacedDigit()
                    Text(session.isPaused ? "Paused" : session.kind.title)
                        .font(.caption)
                        .foregroundStyle(session.isPaused ? .orange : .secondary)
                }
            }
            .frame(width: 148, height: 148)

            VStack(alignment: .leading, spacing: 10) {
                Text(session.displayTitle)
                    .font(.title3.weight(.semibold))
                if let pomo = session.pomodoro {
                    HStack(spacing: 6) {
                        ForEach(1...pomo.totalCycles, id: \.self) { idx in
                            Circle()
                                .fill(idx <= pomo.currentCycle ? Color.accentColor : Color.secondary.opacity(0.25))
                                .frame(width: 10, height: 10)
                        }
                        Text("Cycle \(pomo.currentCycle) of \(pomo.totalCycles)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                HStack(spacing: 10) {
                    Button(session.isPaused ? "Resume" : "Pause") {
                        controller.sessions.togglePause()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)

                    Button("+5 min") {
                        controller.sessions.extend(minutes: 5)
                    }
                    .controlSize(.large)

                    if session.pomodoro != nil {
                        Button("Skip Phase") {
                            controller.sessions.skipPomodoroPhase()
                        }
                        .controlSize(.large)
                    }

                    Button("Stop") {
                        controller.sessions.stop()
                    }
                    .controlSize(.large)
                    .tint(.red)
                }
            }
            Spacer()
        }
        .padding(20)
        .background(RoundedRectangle(cornerRadius: 14).fill(.background.secondary))
    }
}

private struct QuickSessionTile: View {
    @Environment(TimeTrackingController.self) private var controller
    let kind: SessionKind

    var body: some View {
        let mins = controller.preferences.defaultMinutes(for: kind)
        VStack(spacing: 8) {
            Image(systemName: kind.symbol)
                .font(.title2)
                .foregroundStyle(Color.accentColor)
            Text(kind.title).font(.headline)
            HStack(spacing: 6) {
                Button("Start \(mins)m") {
                    controller.sessions.start(kind, minutes: mins)
                }
                .buttonStyle(.borderedProminent)
                Menu {
                    ForEach(SessionEngine.presetMinutes, id: \.self) { preset in
                        Button("\(preset) min") { controller.sessions.start(kind, minutes: preset) }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 12).fill(.background.secondary))
    }
}

private struct SessionSummaryBanner: View {
    @Environment(TimeTrackingController.self) private var controller
    let summary: SessionSummary
    @State private var rating: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("\(summary.kind.title) completed · \(TrackingFormat.duration(summary.end.timeIntervalSince(summary.start)))")
                    .font(.headline)
                Spacer()
                Button { controller.sessions.dismissSummary() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
            }
            HStack(spacing: 16) {
                if let score = summary.score {
                    FocusScoreRing(score: score, size: 46)
                }
                VStack(alignment: .leading, spacing: 2) {
                    if let pct = summary.focusPercent {
                        Text("Focused \(TrackingFormat.percent(pct)) of the time")
                    }
                    Text(summary.distractions == 0 ? "No distractions" : "\(summary.distractions) distraction(s)")
                        .foregroundStyle(.secondary)
                }
                .font(.callout)
            }
            HStack(spacing: 4) {
                Text("Rate focus:").font(.caption).foregroundStyle(.secondary)
                ForEach(1...10, id: \.self) { value in
                    Button("\(value)") {
                        rating = value
                        controller.sessions.rate(value, summary: summary)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(rating == value ? .accentColor : nil)
                }
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12).fill(.background.secondary))
    }
}

// MARK: - Reports View

private enum ReportRange: String, CaseIterable, Identifiable {
    case week = "7 Days"
    case month = "30 Days"
    case quarter = "90 Days"
    case all = "All Time"

    var id: String { rawValue }
    var days: Int? {
        switch self {
        case .week: 7
        case .month: 30
        case .quarter: 90
        case .all: nil
        }
    }
}

private struct ReportsDashboardView: View {
    @Environment(TimeTrackingController.self) private var controller
    @Query private var allSegments: [ActivitySegment]
    @State private var range: ReportRange = .week

    var body: some View {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: .now)
        let cutoff: Date = range.days.flatMap { calendar.date(byAdding: .day, value: -($0 - 1), to: today) } ?? .distantPast
        let filtered = allSegments.filter { $0.end > cutoff }
        let samples = filtered.map(SegmentSample.init)
        let metrics = DayMetrics.compute(samples, categories: controller.classifier.categoryLookup, config: controller.scoreConfig)

        let dailyPoints: [(day: Date, trackedHours: Double, focusHours: Double)] = {
            let grouped = Dictionary(grouping: samples) { calendar.startOfDay(for: $0.start) }
            let days = grouped.keys.sorted()
            return days.map { day in
                let m = DayMetrics.compute(grouped[day] ?? [], categories: controller.classifier.categoryLookup, config: controller.scoreConfig)
                return (day, m.trackedTime / 3600, m.focusTime / 3600)
            }
        }()

        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack {
                    Text("Reports").font(.title.weight(.bold))
                    Spacer()
                    Picker("Range", selection: $range) {
                        ForEach(ReportRange.allCases) { r in Text(r.rawValue).tag(r) }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 300)
                }

                // Summary KPIs
                HStack(spacing: 12) {
                    KPICard(title: "Total Tracked", value: TrackingFormat.duration(metrics.trackedTime), color: .primary)
                    KPICard(title: "Focus Time", value: TrackingFormat.duration(metrics.focusTime), color: .blue)
                    KPICard(title: "Meetings", value: TrackingFormat.duration(metrics.meetingTime), color: .teal)
                    KPICard(title: "Distracted", value: TrackingFormat.duration(metrics.distractingTime), color: .red)
                }

                // Daily Hours Chart
                VStack(alignment: .leading, spacing: 8) {
                    Text("Daily Tracked & Focus Hours").font(.headline)
                    if dailyPoints.isEmpty {
                        Text("No data in this range yet.").font(.callout).foregroundStyle(.secondary).padding(.vertical, 24)
                    } else {
                        Chart {
                            ForEach(dailyPoints, id: \.day) { point in
                                BarMark(
                                    x: .value("Day", point.day, unit: .day),
                                    y: .value("Tracked", point.trackedHours)
                                )
                                .foregroundStyle(Color.gray.opacity(0.3))
                                BarMark(
                                    x: .value("Day", point.day, unit: .day),
                                    y: .value("Focus", point.focusHours)
                                )
                                .foregroundStyle(Color.blue.gradient)
                            }
                        }
                        .chartYAxisLabel("Hours")
                        .frame(height: 220)
                    }
                }
                .padding(16)
                .background(RoundedRectangle(cornerRadius: 12).fill(.background.secondary))

                // Top Apps & Domains
                HStack(alignment: .top, spacing: 14) {
                    TopBreakdownCard(title: "Top Apps", items: Array(metrics.byApp.sorted { $0.value > $1.value }.prefix(10)))
                    TopBreakdownCard(title: "Top Websites", items: Array(metrics.byDomain.sorted { $0.value > $1.value }.prefix(10)))
                }
            }
            .padding(24)
        }
    }
}

private struct KPICard: View {
    let title: String
    let value: String
    let color: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title2.weight(.bold).monospacedDigit()).foregroundStyle(color)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(.background.secondary))
    }
}

private struct TopBreakdownCard: View {
    let title: String
    let items: [(key: String, value: TimeInterval)]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            if items.isEmpty {
                Text("None yet").font(.callout).foregroundStyle(.secondary)
            } else {
                ForEach(items, id: \.key) { item in
                    HStack {
                        Text(item.key).lineLimit(1)
                        Spacer()
                        Text(TrackingFormat.duration(item.value))
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(.background.secondary))
    }
}

// MARK: - Review View

private struct ReviewDashboardView: View {
    @Environment(TimeTrackingController.self) private var controller
    let segments: [ActivitySegment]

    var body: some View {
        let items = ReviewList.build(segments, reviewed: controller.classifier.reviewedKeys)
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Review Classifications").font(.title.weight(.bold))
                Text("Apps and websites without a rule appear here so you can confirm or assign a category.")
                    .font(.callout).foregroundStyle(.secondary)

                if items.isEmpty {
                    ContentUnavailableView("All Caught Up", systemImage: "checkmark.circle", description: Text("No unconfirmed apps or websites need review."))
                        .padding(.top, 40)
                } else {
                    ForEach(items) { item in
                        HStack(spacing: 12) {
                            Image(nsImage: TrackingAppIcons.icon(for: item.bundleID))
                                .resizable().frame(width: 24, height: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.displayName).font(.callout.weight(.medium))
                                Text("\(TrackingFormat.duration(item.totalTime)) · \(item.source.rawValue)")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Menu(controller.classifier.category(item.categoryKey).displayName) {
                                ForEach(controller.classifier.categories) { cat in
                                    Button(cat.displayName) {
                                        controller.classifier.addRule(
                                            field: item.ruleField,
                                            pattern: item.rulePattern,
                                            categoryKey: cat.key
                                        )
                                    }
                                }
                            }
                            .frame(width: 150)

                            Button("Keep") {
                                if item.source == .ai {
                                    controller.classifier.markReviewed([item.classificationKey])
                                } else {
                                    controller.classifier.addRule(
                                        field: item.ruleField,
                                        pattern: item.rulePattern,
                                        categoryKey: item.categoryKey
                                    )
                                }
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        .padding(12)
                        .background(RoundedRectangle(cornerRadius: 10).fill(.background.secondary))
                    }
                }
            }
            .padding(24)
        }
    }
}

// MARK: - Categories View

private struct CategoriesDashboardView: View {
    @Environment(TimeTrackingController.self) private var controller

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Categories").font(.title.weight(.bold))
                Text("Configure which categories count as Focus Time, Meetings, Distractions (blocked during focus), or Do Not Track.")
                    .font(.callout).foregroundStyle(.secondary)

                ForEach(controller.classifier.categories) { cat in
                    HStack(spacing: 12) {
                        Circle().fill(Color(hex: cat.colorHex)).frame(width: 12, height: 12)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(cat.displayName).font(.callout.weight(.medium))
                            if !cat.hint.isEmpty {
                                Text(cat.hint).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Toggle("Focus", isOn: binding(for: cat, \.isFocusTime))
                            .toggleStyle(.checkbox)
                        Toggle("Meeting", isOn: binding(for: cat, \.isMeeting))
                            .toggleStyle(.checkbox)
                        Toggle("Block", isOn: binding(for: cat, \.blockInFocus))
                            .toggleStyle(.checkbox)
                        Toggle("Ignore", isOn: binding(for: cat, \.isDoNotTrack))
                            .toggleStyle(.checkbox)
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 8).fill(.background.secondary))
                }
            }
            .padding(24)
        }
    }

    private func binding(for cat: CategoryDefinition, _ keyPath: WritableKeyPath<CategoryDefinition, Bool>) -> Binding<Bool> {
        Binding(
            get: { cat[keyPath: keyPath] },
            set: { newValue in
                var updated = cat
                updated[keyPath: keyPath] = newValue
                controller.classifier.updateCategory(updated)
            }
        )
    }
}

// MARK: - Rules View

private struct RulesDashboardView: View {
    @Environment(TimeTrackingController.self) private var controller
    @State private var field: RuleField = .domain
    @State private var pattern = ""
    @State private var categoryKey = "code"

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Classification Rules").font(.title.weight(.bold))
                Text("User rules override built-in rules and AI classifications, and immediately reclassify matching past activity.")
                    .font(.callout).foregroundStyle(.secondary)

                HStack(spacing: 10) {
                    Picker("Match", selection: $field) {
                        ForEach(RuleField.allCases) { f in Text(f.title).tag(f) }
                    }
                    .frame(width: 180)
                    TextField(field == .domain ? "e.g. github.com" : "Pattern", text: $pattern)
                        .textFieldStyle(.roundedBorder)
                    Picker("Category", selection: $categoryKey) {
                        ForEach(controller.classifier.categories) { cat in
                            Text(cat.displayName).tag(cat.key)
                        }
                    }
                    .frame(width: 160)
                    Button("Add Rule") {
                        controller.classifier.addRule(field: field, pattern: pattern, categoryKey: categoryKey)
                        pattern = ""
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 10).fill(.background.secondary))

                if controller.classifier.userRules.isEmpty {
                    Text("No custom rules yet. Built-in rules cover ~140 common developer, design, communication, and web apps.")
                        .font(.callout).foregroundStyle(.secondary).padding(.top, 8)
                } else {
                    ForEach(controller.classifier.userRules, id: \.persistentModelID) { rule in
                        HStack {
                            Text(rule.field.title)
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 8).padding(.vertical, 3)
                                .background(Capsule().fill(.quaternary))
                            Text(rule.pattern).font(.callout.monospaced())
                            Spacer()
                            CategoryPill(category: controller.classifier.category(rule.categoryKey))
                            Button(role: .destructive) {
                                controller.classifier.deleteRule(rule)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                        }
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 8).fill(.background.secondary))
                    }
                }
            }
            .padding(24)
        }
    }
}

// MARK: - Shared Reusable Components

struct FocusScoreRing: View {
    let score: FocusScore?
    var inProgress = false
    var size: CGFloat = 60

    var body: some View {
        let lineWidth = size * 0.11
        let isSoFar = inProgress && (score?.focusTime.fraction ?? 0) < 1
        let ringColor: Color = {
            guard let val = score?.value else { return .secondary }
            if isSoFar { return .blue }
            return val > 80 ? .green : val > 60 ? .orange : .indigo
        }()
        VStack(spacing: 4) {
            ZStack {
                Circle().inset(by: lineWidth / 2)
                    .stroke(.quaternary, lineWidth: lineWidth)
                if let score {
                    Circle().inset(by: lineWidth / 2)
                        .trim(from: 0, to: CGFloat(score.value) / 100)
                        .stroke(ringColor, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                Text(score.map { "\($0.value)" } ?? "–")
                    .font(.system(size: size * 0.34, weight: .bold, design: .rounded))
                    .monospacedDigit()
            }
            .frame(width: size, height: size)
            Text(score == nil ? "Collecting" : (isSoFar ? "So far" : score!.label))
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }
}

struct GoalProgressBar: View {
    let metrics: DayMetrics
    let target: TimeInterval

    var body: some View {
        let scale = max(target, metrics.trackedTime, 1)
        let other = max(0, metrics.activeTime - metrics.focusTime - metrics.meetingTime - metrics.distractingTime)
        let parts: [(String, TimeInterval, Color)] = [
            ("Focus", metrics.focusTime, .blue),
            ("Meetings", metrics.meetingTime, .teal),
            ("Other", other, .gray),
            ("Distracted", metrics.distractingTime, .red),
        ].filter { $0.1 > 0 }

        GeometryReader { proxy in
            HStack(spacing: 1) {
                ForEach(parts, id: \.0) { name, value, color in
                    Rectangle()
                        .fill(color.gradient)
                        .frame(width: max(2, proxy.size.width * value / scale))
                        .help("\(name): \(TrackingFormat.duration(value))")
                }
                Spacer(minLength: 0)
            }
        }
        .frame(height: 10)
        .background(Capsule().fill(.quaternary))
        .clipShape(Capsule())
    }
}

struct StatPill: View {
    let color: Color
    let label: String
    let value: String

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.caption.weight(.semibold).monospacedDigit())
        }
    }
}

struct CategoryPill: View {
    let category: CategoryDefinition

    var body: some View {
        Text(category.displayName)
            .font(.caption.weight(.medium))
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(Capsule().fill(Color(hex: category.colorHex).opacity(0.2)))
            .foregroundStyle(Color(hex: category.colorHex))
    }
}

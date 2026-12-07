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
        let _ = controller.languageRevision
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
                            Text(prefs.trackingEnabled ? L10n.tr("Paused", zh: "已暂停") : L10n.tr("Disabled", zh: "已禁用")).foregroundStyle(.orange)
                        } else {
                            Circle().fill(.green).frame(width: 8, height: 8)
                            Text(L10n.tr("Tracking", zh: "追踪中"))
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
                    .help(L10n.tr("Open Settings", zh: "打开设置"))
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
                        Text(L10n.format(
                            "of %@ daily target · %@",
                            zh: "每日目标 %@ · 已完成 %@",
                            TrackingFormat.duration(target),
                            TrackingFormat.percent(metrics.trackedTime / max(target, 1))
                        ))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        GoalProgressBar(metrics: metrics, target: target)
                        HStack(spacing: 16) {
                            StatPill(color: .blue, label: L10n.tr("Focus", zh: "专注"), value: TrackingFormat.duration(metrics.focusTime))
                            StatPill(color: .teal, label: L10n.tr("Meetings", zh: "会议"), value: TrackingFormat.duration(metrics.meetingTime))
                            StatPill(color: .red, label: L10n.tr("Distracted", zh: "分心"), value: TrackingFormat.duration(metrics.distractingTime))
                            StatPill(color: .purple, label: L10n.tr("Deep Work", zh: "深度工作"), value: TrackingFormat.duration(metrics.deepWorkTime))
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
                    Text(L10n.tr("Work Streams", zh: "工作流"))
                        .font(.headline)
                    if entries.isEmpty {
                        Text(L10n.tr("No significant work streams yet (streams appear after 5+ minutes in a category).", zh: "暂无主要工作流（单一分类累计 5 分钟以上后显示）。"))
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
                        Text(L10n.tr("Categories", zh: "分类统计"))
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
                    Text(L10n.tr("Activity Log", zh: "活动日志"))
                        .font(.headline)
                    if blocks.isEmpty {
                        Text(L10n.tr("No activity recorded for this day.", zh: "当日暂无活动记录。"))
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
                Text(isToday ? L10n.tr("Today", zh: "今日") : day.formatted(date: .abbreviated, time: .omitted))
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
                Button(L10n.tr("Today", zh: "今日")) {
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
                    Text(ctx.title ?? L10n.tr("Active now", zh: "当前活跃")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                CategoryPill(category: cat)
            } else {
                Image(systemName: controller.preferences.trackingPaused ? "pause.circle" : "moon.zzz")
                    .font(.title2).foregroundStyle(.secondary)
                Text(controller.preferences.trackingPaused
                     ? L10n.tr("Tracking paused", zh: "追踪已暂停")
                     : L10n.tr("Away / TSMacTools focused", zh: "离开 / TSMacTools 在前台"))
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
                Button(active.isPaused ? L10n.tr("Resume", zh: "继续") : L10n.tr("Pause", zh: "暂停")) { controller.sessions.togglePause() }
                Button(L10n.tr("+5m", zh: "+5分钟")) { controller.sessions.extend(minutes: 5) }
                Button(L10n.tr("Stop", zh: "停止")) { controller.sessions.stop() }.buttonStyle(.borderedProminent)
            } else {
                Button {
                    controller.sessions.startPomodoro()
                } label: {
                    Label(L10n.tr("Pomodoro", zh: "番茄钟"), systemImage: "timer")
                }
                .buttonStyle(.borderedProminent)
                Button {
                    controller.sessions.start(.focus)
                } label: {
                    Label(L10n.tr("Focus", zh: "专注"), systemImage: "scope")
                }
                Button {
                    controller.sessions.start(.breakTime)
                } label: {
                    Label(L10n.tr("Break", zh: "休息"), systemImage: "cup.and.saucer")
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
                Text(L10n.tr("Pomodoro & Timers", zh: "番茄钟与计时器"))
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
                    Text(L10n.tr("Timed Sessions", zh: "定时会话"))
                        .font(.headline)
                    HStack(spacing: 12) {
                        ForEach(SessionKind.quickCases) { kind in
                            QuickSessionTile(kind: kind)
                        }
                    }
                }

                // Custom Countdown Timer
                VStack(alignment: .leading, spacing: 12) {
                    Text(L10n.tr("Custom Countdown Timer", zh: "自定义倒计时"))
                        .font(.headline)
                    HStack(spacing: 8) {
                        ForEach([1, 3, 5, 10, 15, 20, 30, 45, 60], id: \.self) { mins in
                            Button(L10n.format("%dm", zh: "%d分钟", mins)) {
                                controller.sessions.startTimer(minutes: mins, label: L10n.format("%dm Timer", zh: "%d 分钟计时器", mins))
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    HStack(spacing: 12) {
                        TextField(L10n.tr("Label (optional)", zh: "标签（可选）"), text: $customLabel)
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 220)
                        Stepper(L10n.format("Min: %d", zh: "分：%d", customMinutes), value: $customMinutes, in: 0...240)
                            .frame(width: 130)
                        Stepper(L10n.format("Sec: %d", zh: "秒：%d", customSeconds), value: $customSeconds, in: 0...59, step: 5)
                            .frame(width: 130)
                        Button(L10n.tr("Start Timer", zh: "开始计时")) {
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
                    Text(L10n.tr("Recent Sessions", zh: "最近会话"))
                        .font(.headline)
                    if records.isEmpty {
                        Text(L10n.tr("Completed Pomodoro, Focus, Meeting, Break, and Timer sessions appear here.", zh: "已完成的番茄钟、专注、会议、休息与计时器记录将显示在这里。"))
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
                                    Text(L10n.format("Score %d", zh: "评分 %d", score))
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
                    Text(L10n.tr("Pomodoro", zh: "番茄钟"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 140, height: 140)

            VStack(alignment: .leading, spacing: 10) {
                Text(L10n.tr("Pomodoro Focus Cycle", zh: "番茄钟专注周期"))
                    .font(.title3.weight(.semibold))
                Text(L10n.format(
                    "%dm focus · %dm short break · %dm long break every %d cycles",
                    zh: "%d 分钟专注 · %d 分钟短休息 · %d 分钟长休息（每 %d 轮）",
                    prefs.pomodoroWorkMinutes,
                    prefs.pomodoroShortBreakMinutes,
                    prefs.pomodoroLongBreakMinutes,
                    prefs.pomodoroCyclesBeforeLongBreak
                ))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    Button {
                        controller.sessions.startPomodoro(phase: .work)
                    } label: {
                        Label(L10n.tr("Start Pomodoro", zh: "开始番茄钟"), systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)

                    Button(L10n.format("Short Break (%dm)", zh: "短休息（%d 分钟）", prefs.pomodoroShortBreakMinutes)) {
                        controller.sessions.startPomodoro(phase: .shortBreak)
                    }
                    .controlSize(.large)

                    Button(L10n.format("Long Break (%dm)", zh: "长休息（%d 分钟）", prefs.pomodoroLongBreakMinutes)) {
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
                    Text(session.isPaused ? L10n.tr("Paused", zh: "已暂停") : session.kind.title)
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
                        Text(L10n.format("Cycle %d of %d", zh: "第 %d / %d 轮", pomo.currentCycle, pomo.totalCycles))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                HStack(spacing: 10) {
                    Button(session.isPaused ? L10n.tr("Resume", zh: "继续") : L10n.tr("Pause", zh: "暂停")) {
                        controller.sessions.togglePause()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)

                    Button(L10n.tr("+5 min", zh: "+5 分钟")) {
                        controller.sessions.extend(minutes: 5)
                    }
                    .controlSize(.large)

                    if session.pomodoro != nil {
                        Button(L10n.tr("Skip Phase", zh: "跳过阶段")) {
                            controller.sessions.skipPomodoroPhase()
                        }
                        .controlSize(.large)
                    }

                    Button(L10n.tr("Stop", zh: "停止")) {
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
                Button(L10n.format("Start %dm", zh: "开始 %d 分钟", mins)) {
                    controller.sessions.start(kind, minutes: mins)
                }
                .buttonStyle(.borderedProminent)
                Menu {
                    ForEach(SessionEngine.presetMinutes, id: \.self) { preset in
                        Button(L10n.format("%d min", zh: "%d 分钟", preset)) { controller.sessions.start(kind, minutes: preset) }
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
                Text(L10n.format("%@ completed · %@", zh: "%@ 已完成 · %@", summary.kind.title, TrackingFormat.duration(summary.end.timeIntervalSince(summary.start))))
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
                        Text(L10n.format("Focused %@ of the time", zh: "专注占比 %@", TrackingFormat.percent(pct)))
                    }
                    Text(summary.distractions == 0
                         ? L10n.tr("No distractions", zh: "无分心记录")
                         : L10n.format("%d distraction(s)", zh: "分心 %d 次", summary.distractions))
                        .foregroundStyle(.secondary)
                }
                .font(.callout)
            }
            HStack(spacing: 4) {
                Text(L10n.tr("Rate focus:", zh: "专注自评：")).font(.caption).foregroundStyle(.secondary)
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
    case week
    case month
    case quarter
    case all

    var id: String { rawValue }
    var title: String {
        switch self {
        case .week: L10n.tr("7 Days", zh: "7 天")
        case .month: L10n.tr("30 Days", zh: "30 天")
        case .quarter: L10n.tr("90 Days", zh: "90 天")
        case .all: L10n.tr("All Time", zh: "全部")
        }
    }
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
                    Text(L10n.tr("Reports", zh: "统计报告")).font(.title.weight(.bold))
                    Spacer()
                    Picker(L10n.tr("Range", zh: "范围"), selection: $range) {
                        ForEach(ReportRange.allCases) { r in Text(r.title).tag(r) }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 300)
                }

                // Summary KPIs
                HStack(spacing: 12) {
                    KPICard(title: L10n.tr("Total Tracked", zh: "总追踪时长"), value: TrackingFormat.duration(metrics.trackedTime), color: .primary)
                    KPICard(title: L10n.tr("Focus Time", zh: "专注时长"), value: TrackingFormat.duration(metrics.focusTime), color: .blue)
                    KPICard(title: L10n.tr("Meetings", zh: "会议时长"), value: TrackingFormat.duration(metrics.meetingTime), color: .teal)
                    KPICard(title: L10n.tr("Distracted", zh: "分心时长"), value: TrackingFormat.duration(metrics.distractingTime), color: .red)
                }

                // Daily Hours Chart
                VStack(alignment: .leading, spacing: 8) {
                    Text(L10n.tr("Daily Tracked & Focus Hours", zh: "每日追踪与专注小时数")).font(.headline)
                    if dailyPoints.isEmpty {
                        Text(L10n.tr("No data in this range yet.", zh: "该时间范围内暂无数据。")).font(.callout).foregroundStyle(.secondary).padding(.vertical, 24)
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
                        .chartYAxisLabel(L10n.tr("Hours", zh: "小时"))
                        .frame(height: 220)
                    }
                }
                .padding(16)
                .background(RoundedRectangle(cornerRadius: 12).fill(.background.secondary))

                // Top Apps & Domains
                HStack(alignment: .top, spacing: 14) {
                    TopBreakdownCard(title: L10n.tr("Top Apps", zh: "常用应用"), items: Array(metrics.byApp.sorted { $0.value > $1.value }.prefix(10)))
                    TopBreakdownCard(title: L10n.tr("Top Websites", zh: "常访网站"), items: Array(metrics.byDomain.sorted { $0.value > $1.value }.prefix(10)))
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
                Text(L10n.tr("None yet", zh: "暂无记录")).font(.callout).foregroundStyle(.secondary)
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
                Text(L10n.tr("Review Classifications", zh: "审核分类")).font(.title.weight(.bold))
                Text(L10n.tr("Apps and websites without a rule appear here so you can confirm or assign a category.", zh: "尚未匹配规则的应用和网站会显示在此处，供你确认或指定分类。"))
                    .font(.callout).foregroundStyle(.secondary)

                if items.isEmpty {
                    ContentUnavailableView(
                        L10n.tr("All Caught Up", zh: "已全部审核"),
                        systemImage: "checkmark.circle",
                        description: Text(L10n.tr("No unconfirmed apps or websites need review.", zh: "没有待确认的应用或网站。"))
                    )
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

                            Button(L10n.tr("Keep", zh: "确认")) {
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
                Text(L10n.tr("Categories", zh: "分类管理")).font(.title.weight(.bold))
                Text(L10n.tr("Configure which categories count as Focus Time, Meetings, Distractions (blocked during focus), or Do Not Track.", zh: "设置各分类是否计入专注时长、会议时长、分心项（专注期间屏蔽）或不追踪。"))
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
                        Toggle(L10n.tr("Focus", zh: "专注"), isOn: binding(for: cat, \.isFocusTime))
                            .toggleStyle(.checkbox)
                        Toggle(L10n.tr("Meeting", zh: "会议"), isOn: binding(for: cat, \.isMeeting))
                            .toggleStyle(.checkbox)
                        Toggle(L10n.tr("Block", zh: "屏蔽"), isOn: binding(for: cat, \.blockInFocus))
                            .toggleStyle(.checkbox)
                        Toggle(L10n.tr("Ignore", zh: "忽略"), isOn: binding(for: cat, \.isDoNotTrack))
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
                Text(L10n.tr("Classification Rules", zh: "分类规则")).font(.title.weight(.bold))
                Text(L10n.tr("User rules override built-in rules and AI classifications, and immediately reclassify matching past activity.", zh: "自定义规则会覆盖内置规则和 AI 分类，并立即重新归类匹配的历史活动。"))
                    .font(.callout).foregroundStyle(.secondary)

                HStack(spacing: 10) {
                    Picker(L10n.tr("Match", zh: "匹配方式"), selection: $field) {
                        ForEach(RuleField.allCases) { f in Text(f.title).tag(f) }
                    }
                    .frame(width: 180)
                    TextField(field == .domain ? L10n.tr("e.g. github.com", zh: "例如 github.com") : L10n.tr("Pattern", zh: "匹配模式"), text: $pattern)
                        .textFieldStyle(.roundedBorder)
                    Picker(L10n.tr("Category", zh: "分类"), selection: $categoryKey) {
                        ForEach(controller.classifier.categories) { cat in
                            Text(cat.displayName).tag(cat.key)
                        }
                    }
                    .frame(width: 160)
                    Button(L10n.tr("Add Rule", zh: "添加规则")) {
                        controller.classifier.addRule(field: field, pattern: pattern, categoryKey: categoryKey)
                        pattern = ""
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 10).fill(.background.secondary))

                if controller.classifier.userRules.isEmpty {
                    Text(L10n.tr("No custom rules yet. Built-in rules cover ~140 common developer, design, communication, and web apps.", zh: "暂无自定义规则。内置规则已覆盖约 140 款常见的开发、设计、通讯和网页应用。"))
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
            Text(score == nil ? L10n.tr("Collecting", zh: "统计中") : (isSoFar ? L10n.tr("So far", zh: "当前") : score!.label))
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
            (L10n.tr("Focus", zh: "专注"), metrics.focusTime, .blue),
            (L10n.tr("Meetings", zh: "会议"), metrics.meetingTime, .teal),
            (L10n.tr("Other", zh: "其他"), other, .gray),
            (L10n.tr("Distracted", zh: "分心"), metrics.distractingTime, .red),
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

import AppKit
import MacToolsCore
import SwiftUI
import UniformTypeIdentifiers

/// Unified SwiftUI settings view hosted inside `SettingsWindowController`'s Tracking tab.
struct TimeTrackingSettingsView: View {
    private enum SectionTab: String, CaseIterable, Identifiable {
        case tracking
        case sessions
        case aiBlocker
        case data

        var id: String { rawValue }

        var title: String {
            switch self {
            case .tracking: L10n.tr("Tracking", zh: "追踪")
            case .sessions: L10n.tr("Sessions", zh: "会话与番茄钟")
            case .aiBlocker: L10n.tr("AI & Blocker", zh: "AI 与专注屏蔽")
            case .data: L10n.tr("Data", zh: "数据")
            }
        }
    }

    @Environment(TimeTrackingController.self) private var controller
    @State private var selectedTab: SectionTab = .tracking

    var body: some View {
        let _ = controller.languageRevision
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Picker("", selection: $selectedTab) {
                    ForEach(SectionTab.allCases) { tab in
                        Text(tab.title).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()

                Spacer(minLength: 8)

                Button {
                    controller.showDashboard()
                } label: {
                    Label(L10n.tr("Open Dashboard", zh: "打开仪表盘"), systemImage: "macwindow")
                }
                .fixedSize()
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 20)
            .padding(.top, 14)
            .padding(.bottom, 8)

            switch selectedTab {
            case .tracking:
                TrackingGeneralSettingsForm()
            case .sessions:
                PomodoroSessionsSettingsForm()
            case .aiBlocker:
                AIAndBlockerSettingsForm()
            case .data:
                TrackingDataSettingsForm()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear { controller.refreshPermissions() }
    }
}

// MARK: - Unified Editable Time / Number Row

/// Right-aligned, click-to-edit numeric row (no Stepper arrows or dropdown Picker) so every
/// time/count setting looks consistent and accepts any custom value within `range`.
private struct EditableIntRow: View {
    let title: String
    @Binding var value: Int
    let unit: String
    let range: ClosedRange<Int>

    @State private var text: String = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 4) {
                TextField("", text: $text)
                    .textFieldStyle(.plain)
                    .multilineTextAlignment(.trailing)
                    .monospacedDigit()
                    .frame(width: 44)
                    .focused($isFocused)
                    .onSubmit { commit() }
                Text(unit)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isFocused ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(isFocused ? Color.accentColor : Color.primary.opacity(0.10), lineWidth: 1)
            )
            .contentShape(Rectangle())
            .onTapGesture { isFocused = true }
            .help(L10n.format("Click to enter a custom value (%d–%d %@)", zh: "点击输入自定义数值（%d–%d %@）", range.lowerBound, range.upperBound, unit))
        }
        .onAppear { text = "\(value)" }
        .onChange(of: value) { _, newValue in
            if !isFocused { text = "\(newValue)" }
        }
        .onChange(of: isFocused) { _, focused in
            if !focused { commit() }
        }
    }

    private func commit() {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let parsed = Int(trimmed) {
            let clamped = min(max(parsed, range.lowerBound), range.upperBound)
            value = clamped
            text = "\(clamped)"
        } else {
            text = "\(value)"
        }
    }
}

private struct EditableDoubleRow: View {
    let title: String
    @Binding var value: Double
    let unit: String
    let range: ClosedRange<Double>

    @State private var text: String = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 4) {
                TextField("", text: $text)
                    .textFieldStyle(.plain)
                    .multilineTextAlignment(.trailing)
                    .monospacedDigit()
                    .frame(width: 44)
                    .focused($isFocused)
                    .onSubmit { commit() }
                Text(unit)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isFocused ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(isFocused ? Color.accentColor : Color.primary.opacity(0.10), lineWidth: 1)
            )
            .contentShape(Rectangle())
            .onTapGesture { isFocused = true }
            .help(L10n.format("Click to enter a custom value (%@–%@ %@)", zh: "点击输入自定义数值（%@–%@ %@）", format(range.lowerBound), format(range.upperBound), unit))
        }
        .onAppear { text = format(value) }
        .onChange(of: value) { _, newValue in
            if !isFocused { text = format(newValue) }
        }
        .onChange(of: isFocused) { _, focused in
            if !focused { commit() }
        }
    }

    private func format(_ number: Double) -> String {
        number.truncatingRemainder(dividingBy: 1) == 0 ? String(Int(number)) : String(format: "%.1f", number)
    }

    private func commit() {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let parsed = Double(trimmed) {
            let clamped = min(max(parsed, range.lowerBound), range.upperBound)
            value = clamped
            text = format(clamped)
        } else {
            text = format(value)
        }
    }
}

// MARK: - Tracking General

private struct TrackingGeneralSettingsForm: View {
    @Environment(TimeTrackingController.self) private var controller

    var body: some View {
        @Bindable var prefs = controller.preferences
        Form {
            Section(L10n.tr("Activity Tracking", zh: "活动追踪")) {
                Toggle(L10n.tr("Enable automatic time tracking", zh: "启用自动时间追踪"), isOn: $prefs.trackingEnabled)
                Toggle(L10n.tr("Pause tracking", zh: "暂停追踪"), isOn: $prefs.trackingPaused)
                    .disabled(!prefs.trackingEnabled)
                EditableIntRow(title: L10n.tr("Idle timeout", zh: "空闲判定时长"), value: $prefs.idleThresholdMinutes, unit: L10n.tr("min", zh: "分钟"), range: 1...120)
                Toggle(L10n.tr("Read active browser tab URL", zh: "读取当前浏览器标签页 URL"), isOn: $prefs.trackBrowserURLs)
                Toggle(L10n.tr("Store website host only (omit path)", zh: "仅保存网站域名（省略路径）"), isOn: $prefs.urlHostOnly)
                    .disabled(!prefs.trackBrowserURLs)
                Toggle(L10n.tr("Strip window titles for privacy", zh: "隐藏窗口标题以保护隐私"), isOn: $prefs.stripTitles)
            }

            Section(L10n.tr("Daily Goals & Work Hours", zh: "每日目标与工时")) {
                EditableDoubleRow(title: L10n.tr("Daily work-hours target", zh: "每日工作时长目标"), value: $prefs.workHoursTarget, unit: L10n.tr("h", zh: "小时"), range: 0.5...24)
                EditableDoubleRow(title: L10n.tr("Daily focus goal", zh: "每日专注目标"), value: $prefs.focusGoalHours, unit: L10n.tr("h", zh: "小时"), range: 0.5...24)
                Toggle(L10n.tr("Notify when reaching daily target or overworking", zh: "达成每日目标或超时工作时提醒"), isOn: $prefs.workHoursNotifications)
            }

            Section(L10n.tr("Permissions", zh: "系统权限")) {
                LabeledContent(L10n.tr("Accessibility", zh: "辅助功能")) {
                    if controller.accessibilityGranted {
                        Label(L10n.tr("Granted", zh: "已授权"), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    } else {
                        Button(L10n.tr("Grant Access", zh: "前往授权")) {
                            TrackingSystemProbe.requestAccessibility()
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    }
                }
                LabeledContent(L10n.tr("Notifications", zh: "通知")) {
                    switch controller.notificationPermission {
                    case .allowed?:
                        Label(L10n.tr("Granted", zh: "已授权"), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    case .notDetermined?:
                        Button(L10n.tr("Allow", zh: "允许")) { controller.enableNotifications() }
                    case .denied?:
                        Button(L10n.tr("Open Settings", zh: "打开设置")) { controller.enableNotifications() }
                    case nil:
                        ProgressView().controlSize(.small)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Pomodoro & Sessions

private struct PomodoroSessionsSettingsForm: View {
    @Environment(TimeTrackingController.self) private var controller

    var body: some View {
        @Bindable var prefs = controller.preferences
        Form {
            Section(L10n.tr("Pomodoro Timer", zh: "番茄钟")) {
                EditableIntRow(title: L10n.tr("Focus duration", zh: "专注时长"), value: $prefs.pomodoroWorkMinutes, unit: L10n.tr("min", zh: "分钟"), range: 1...240)
                EditableIntRow(title: L10n.tr("Short break", zh: "短休息"), value: $prefs.pomodoroShortBreakMinutes, unit: L10n.tr("min", zh: "分钟"), range: 1...120)
                EditableIntRow(title: L10n.tr("Long break", zh: "长休息"), value: $prefs.pomodoroLongBreakMinutes, unit: L10n.tr("min", zh: "分钟"), range: 1...180)
                EditableIntRow(title: L10n.tr("Cycles before long break", zh: "长休息前循环次数"), value: $prefs.pomodoroCyclesBeforeLongBreak, unit: L10n.tr("cycles", zh: "轮"), range: 1...12)
                Toggle(L10n.tr("Auto-start breaks after focus completes", zh: "专注结束后自动开始休息"), isOn: $prefs.pomodoroAutoStartBreaks)
                Toggle(L10n.tr("Auto-start next focus after break completes", zh: "休息结束后自动开始下一轮专注"), isOn: $prefs.pomodoroAutoStartWork)
                Toggle(L10n.tr("Show live countdown in menu bar", zh: "在菜单栏显示实时倒计时"), isOn: $prefs.showTimerInMenuBar)
            }

            Section(L10n.tr("Timed Sessions Defaults", zh: "默认会话时长")) {
                EditableIntRow(title: L10n.tr("Focus session", zh: "专注会话"), value: $prefs.focusDefaultMinutes, unit: L10n.tr("min", zh: "分钟"), range: 1...240)
                EditableIntRow(title: L10n.tr("Meeting session", zh: "会议会话"), value: $prefs.meetingDefaultMinutes, unit: L10n.tr("min", zh: "分钟"), range: 1...240)
                EditableIntRow(title: L10n.tr("Break session", zh: "休息会话"), value: $prefs.breakDefaultMinutes, unit: L10n.tr("min", zh: "分钟"), range: 1...120)
            }

            Section(L10n.tr("Break Reminders", zh: "休息提醒")) {
                Toggle(L10n.tr("Remind me to take breaks during continuous computer use", zh: "持续使用电脑时提醒休息"), isOn: $prefs.breakRemindersEnabled)
                EditableIntRow(title: L10n.tr("Remind after", zh: "提醒间隔"), value: $prefs.breakReminderMinutes, unit: L10n.tr("min", zh: "分钟"), range: 5...240)
                    .disabled(!prefs.breakRemindersEnabled)
                EditableIntRow(title: L10n.tr("Remind again after", zh: "稍后提醒间隔"), value: $prefs.snoozeMinutes, unit: L10n.tr("min", zh: "分钟"), range: 1...60)
                    .disabled(!prefs.breakRemindersEnabled)
                Toggle(L10n.tr("Show full-screen overlay during break sessions", zh: "休息期间显示全屏遮罩"), isOn: $prefs.fullScreenBreak)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - AI & Blocker

private struct AIAndBlockerSettingsForm: View {
    @Environment(TimeTrackingController.self) private var controller
    @State private var baseURL = ""
    @State private var modelName = ""
    @State private var apiKey = ""
    @State private var testStatus: String?
    @State private var isTesting = false

    var body: some View {
        @Bindable var prefs = controller.preferences
        Form {
            Section(L10n.tr("AI Categorization", zh: "AI 自动分类")) {
                Picker(L10n.tr("Provider", zh: "模型提供方"), selection: $prefs.modelProvider) {
                    ForEach(TrackingModelProvider.allCases) { provider in
                        Text(provider.title).tag(provider)
                    }
                }
                .onChange(of: prefs.modelProvider) { _, _ in
                    controller.applyModelChoice()
                }

                LabeledContent(L10n.tr("Status", zh: "状态")) {
                    switch controller.classifier.aiAvailability {
                    case .available:
                        Label(L10n.tr("Ready", zh: "已就绪"), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    case .unavailable(let reason):
                        Text(reason).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                    }
                }

                if prefs.modelProvider == .openAICompatible {
                    TextField("Base URL", text: $baseURL, prompt: Text(RemoteModelConfig.defaultBaseURL))
                    TextField(L10n.tr("Model", zh: "模型"), text: $modelName, prompt: Text("gpt-4o-mini"))
                    SecureField("API Key", text: $apiKey, prompt: Text(L10n.tr("Optional for Ollama / local servers", zh: "Ollama 或本地服务可留空")))
                    HStack {
                        if let testStatus {
                            Text(testStatus).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(L10n.tr("Save & Test", zh: "保存并测试")) {
                            saveAndTest()
                        }
                        .disabled(isTesting)
                    }
                }
            }

            Section(L10n.tr("Distraction Blocker", zh: "分心屏蔽")) {
                Toggle(L10n.tr("Block distracting apps & sites during Focus / Pomodoro", zh: "在专注或番茄钟期间屏蔽分心应用与网站"), isOn: $prefs.blockerEnabled)
                Picker(L10n.tr("Blocker style", zh: "提醒方式"), selection: $prefs.blockerStyle) {
                    ForEach(DistractionBlockerStyle.allCases) { style in
                        Text(style.title).tag(style)
                    }
                }
                .disabled(!prefs.blockerEnabled)
                EditableIntRow(title: L10n.tr("Grace period before blocking", zh: "触发屏蔽前宽限时间"), value: $prefs.refocusThresholdSeconds, unit: L10n.tr("sec", zh: "秒"), range: 1...300)
                    .disabled(!prefs.blockerEnabled)
                if !prefs.blockerAllowList.isEmpty {
                    LabeledContent(L10n.tr("Allowed exceptions", zh: "允许例外")) {
                        Button(L10n.format("Clear (%d)", zh: "清空 (%d)", prefs.blockerAllowList.count)) {
                            prefs.blockerAllowList = []
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            baseURL = prefs.remoteBaseURL
            modelName = prefs.remoteModel
            apiKey = TimeTrackingKeychain.string(for: TimeTrackingController.apiKeyAccount) ?? ""
        }
    }

    private func saveAndTest() {
        controller.preferences.remoteBaseURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        controller.preferences.remoteModel = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        TimeTrackingKeychain.set(apiKey.trimmingCharacters(in: .whitespacesAndNewlines), for: TimeTrackingController.apiKeyAccount)
        controller.applyModelChoice()

        isTesting = true
        testStatus = L10n.tr("Testing…", zh: "正在测试…")
        Task {
            do {
                let sample = ActivityContext(bundleID: "com.apple.dt.Xcode", appName: "Xcode", title: "AppDelegate.swift")
                let result = try await controller.ai.classify(sample, titles: ["AppDelegate.swift"], categories: controller.classifier.categories)
                testStatus = L10n.format("Connected (Xcode → %@)", zh: "连接成功（Xcode → %@）", result.categoryKey)
            } catch {
                testStatus = L10n.format("Error: %@", zh: "错误：%@", error.localizedDescription)
            }
            isTesting = false
        }
    }
}

// MARK: - Data

private struct TrackingDataSettingsForm: View {
    @Environment(TimeTrackingController.self) private var controller
    @State private var confirmClear = false
    @State private var exportMessage: String?

    var body: some View {
        Form {
            Section(L10n.tr("Local Storage", zh: "本地存储")) {
                LabeledContent(L10n.tr("Database", zh: "数据库")) {
                    Text(TimeTrackingSchema.storeURL.path)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                HStack {
                    Button(L10n.tr("Reveal in Finder", zh: "在 Finder 中显示")) {
                        NSWorkspace.shared.activateFileViewerSelecting([TimeTrackingSchema.storeURL])
                    }
                    Spacer()
                    Button(L10n.tr("Export JSON…", zh: "导出 JSON…")) { exportData(asJSON: true) }
                    Button(L10n.tr("Export CSV…", zh: "导出 CSV…")) { exportData(asJSON: false) }
                }
                if let exportMessage {
                    Text(exportMessage).font(.caption).foregroundStyle(.secondary)
                }
            }

            Section(L10n.tr("Danger Zone", zh: "危险操作")) {
                LabeledContent(L10n.tr("Clear all recorded activity and sessions", zh: "清空所有已记录的活动与会话")) {
                    Button(L10n.tr("Clear Data…", zh: "清空数据…"), role: .destructive) {
                        confirmClear = true
                    }
                }
            }
        }
        .formStyle(.grouped)
        .confirmationDialog(
            L10n.tr("Clear all time tracking data?", zh: "确定清空所有时间追踪数据吗？"),
            isPresented: $confirmClear,
            titleVisibility: .visible
        ) {
            Button(L10n.tr("Clear Everything", zh: "全部清空"), role: .destructive) {
                controller.clearAllTrackingData()
            }
            Button(L10n.tr("Cancel", zh: "取消"), role: .cancel) {}
        } message: {
            Text(L10n.tr(
                "This deletes all recorded activity segments, session history, and AI cache. Categories and custom rules are kept.",
                zh: "此操作将删除所有已记录的活动片段、会话历史与 AI 缓存，分类和自定义规则会保留。"
            ))
        }
    }

    private func exportData(asJSON: Bool) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [asJSON ? .json : .commaSeparatedText]
        panel.nameFieldStringValue = asJSON ? "tsmactools-tracking.json" : "tsmactools-tracking.csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let data = asJSON ? controller.exportJSON() : controller.exportCSV() else {
            exportMessage = L10n.tr("Nothing to export.", zh: "没有可导出的数据。")
            return
        }
        do {
            try data.write(to: url)
            exportMessage = L10n.format("Exported to %@.", zh: "已导出到 %@。", url.lastPathComponent)
        } catch {
            exportMessage = L10n.format("Export failed: %@", zh: "导出失败：%@", error.localizedDescription)
        }
    }
}

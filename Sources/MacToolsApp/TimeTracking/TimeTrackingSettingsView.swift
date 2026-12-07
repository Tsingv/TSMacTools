import AppKit
import MacToolsCore
import SwiftUI
import UniformTypeIdentifiers

/// Unified SwiftUI settings view hosted inside `SettingsWindowController`'s Tracking tab.
struct TimeTrackingSettingsView: View {
    private enum SectionTab: String, CaseIterable, Identifiable {
        case tracking = "Tracking"
        case sessions = "Sessions"
        case aiBlocker = "AI & Blocker"
        case data = "Data"

        var id: String { rawValue }
    }

    @Environment(TimeTrackingController.self) private var controller
    @State private var selectedTab: SectionTab = .tracking

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Picker("", selection: $selectedTab) {
                    ForEach(SectionTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()

                Spacer(minLength: 8)

                Button {
                    controller.showDashboard()
                } label: {
                    Label("Open Dashboard", systemImage: "macwindow")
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
            .help("Click to enter a custom value (\(range.lowerBound)–\(range.upperBound) \(unit))")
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
            .help("Click to enter a custom value (\(format(range.lowerBound))–\(format(range.upperBound)) \(unit))")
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
            Section("Activity Tracking") {
                Toggle("Enable automatic time tracking", isOn: $prefs.trackingEnabled)
                Toggle("Pause tracking", isOn: $prefs.trackingPaused)
                    .disabled(!prefs.trackingEnabled)
                EditableIntRow(title: "Idle timeout", value: $prefs.idleThresholdMinutes, unit: "min", range: 1...120)
                Toggle("Read active browser tab URL", isOn: $prefs.trackBrowserURLs)
                Toggle("Store website host only (omit path)", isOn: $prefs.urlHostOnly)
                    .disabled(!prefs.trackBrowserURLs)
                Toggle("Strip window titles for privacy", isOn: $prefs.stripTitles)
            }

            Section("Daily Goals & Work Hours") {
                EditableDoubleRow(title: "Daily work-hours target", value: $prefs.workHoursTarget, unit: "h", range: 0.5...24)
                EditableDoubleRow(title: "Daily focus goal", value: $prefs.focusGoalHours, unit: "h", range: 0.5...24)
                Toggle("Notify when reaching daily target or overworking", isOn: $prefs.workHoursNotifications)
            }

            Section("Permissions") {
                LabeledContent("Accessibility") {
                    if controller.accessibilityGranted {
                        Label("Granted", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    } else {
                        Button("Grant Access") {
                            TrackingSystemProbe.requestAccessibility()
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    }
                }
                LabeledContent("Notifications") {
                    switch controller.notificationPermission {
                    case .allowed?:
                        Label("Granted", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    case .notDetermined?:
                        Button("Allow") { controller.enableNotifications() }
                    case .denied?:
                        Button("Open Settings") { controller.enableNotifications() }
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
            Section("Pomodoro Timer") {
                EditableIntRow(title: "Focus duration", value: $prefs.pomodoroWorkMinutes, unit: "min", range: 1...240)
                EditableIntRow(title: "Short break", value: $prefs.pomodoroShortBreakMinutes, unit: "min", range: 1...120)
                EditableIntRow(title: "Long break", value: $prefs.pomodoroLongBreakMinutes, unit: "min", range: 1...180)
                EditableIntRow(title: "Cycles before long break", value: $prefs.pomodoroCyclesBeforeLongBreak, unit: "cycles", range: 1...12)
                Toggle("Auto-start breaks after focus completes", isOn: $prefs.pomodoroAutoStartBreaks)
                Toggle("Auto-start next focus after break completes", isOn: $prefs.pomodoroAutoStartWork)
                Toggle("Show live countdown in menu bar", isOn: $prefs.showTimerInMenuBar)
            }

            Section("Timed Sessions Defaults") {
                EditableIntRow(title: "Focus session", value: $prefs.focusDefaultMinutes, unit: "min", range: 1...240)
                EditableIntRow(title: "Meeting session", value: $prefs.meetingDefaultMinutes, unit: "min", range: 1...240)
                EditableIntRow(title: "Break session", value: $prefs.breakDefaultMinutes, unit: "min", range: 1...120)
            }

            Section("Break Reminders") {
                Toggle("Remind me to take breaks during continuous computer use", isOn: $prefs.breakRemindersEnabled)
                EditableIntRow(title: "Remind after", value: $prefs.breakReminderMinutes, unit: "min", range: 5...240)
                    .disabled(!prefs.breakRemindersEnabled)
                EditableIntRow(title: "Remind again after", value: $prefs.snoozeMinutes, unit: "min", range: 1...60)
                    .disabled(!prefs.breakRemindersEnabled)
                Toggle("Show full-screen overlay during break sessions", isOn: $prefs.fullScreenBreak)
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
            Section("AI Categorization") {
                Picker("Provider", selection: $prefs.modelProvider) {
                    ForEach(TrackingModelProvider.allCases) { provider in
                        Text(provider.title).tag(provider)
                    }
                }
                .onChange(of: prefs.modelProvider) { _, _ in
                    controller.applyModelChoice()
                }

                LabeledContent("Status") {
                    switch controller.classifier.aiAvailability {
                    case .available:
                        Label("Ready", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    case .unavailable(let reason):
                        Text(reason).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                    }
                }

                if prefs.modelProvider == .openAICompatible {
                    TextField("Base URL", text: $baseURL, prompt: Text(RemoteModelConfig.defaultBaseURL))
                    TextField("Model", text: $modelName, prompt: Text("gpt-4o-mini"))
                    SecureField("API Key", text: $apiKey, prompt: Text("Optional for Ollama / local servers"))
                    HStack {
                        if let testStatus {
                            Text(testStatus).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Save & Test") {
                            saveAndTest()
                        }
                        .disabled(isTesting)
                    }
                }
            }

            Section("Distraction Blocker") {
                Toggle("Block distracting apps & sites during Focus / Pomodoro", isOn: $prefs.blockerEnabled)
                Picker("Blocker style", selection: $prefs.blockerStyle) {
                    ForEach(DistractionBlockerStyle.allCases) { style in
                        Text(style.title).tag(style)
                    }
                }
                .disabled(!prefs.blockerEnabled)
                EditableIntRow(title: "Grace period before blocking", value: $prefs.refocusThresholdSeconds, unit: "sec", range: 1...300)
                    .disabled(!prefs.blockerEnabled)
                if !prefs.blockerAllowList.isEmpty {
                    LabeledContent("Allowed exceptions") {
                        Button("Clear (\(prefs.blockerAllowList.count))") {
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
        testStatus = "Testing…"
        Task {
            do {
                let sample = ActivityContext(bundleID: "com.apple.dt.Xcode", appName: "Xcode", title: "AppDelegate.swift")
                let result = try await controller.ai.classify(sample, titles: ["AppDelegate.swift"], categories: controller.classifier.categories)
                testStatus = "Connected (Xcode → \(result.categoryKey))"
            } catch {
                testStatus = "Error: \(error.localizedDescription)"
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
            Section("Local Storage") {
                LabeledContent("Database") {
                    Text(TimeTrackingSchema.storeURL.path)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                HStack {
                    Button("Reveal in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([TimeTrackingSchema.storeURL])
                    }
                    Spacer()
                    Button("Export JSON…") { exportData(asJSON: true) }
                    Button("Export CSV…") { exportData(asJSON: false) }
                }
                if let exportMessage {
                    Text(exportMessage).font(.caption).foregroundStyle(.secondary)
                }
            }

            Section("Danger Zone") {
                LabeledContent("Clear all recorded activity and sessions") {
                    Button("Clear Data…", role: .destructive) {
                        confirmClear = true
                    }
                }
            }
        }
        .formStyle(.grouped)
        .confirmationDialog(
            "Clear all time tracking data?",
            isPresented: $confirmClear,
            titleVisibility: .visible
        ) {
            Button("Clear Everything", role: .destructive) {
                controller.clearAllTrackingData()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes all recorded activity segments, session history, and AI cache. Categories and custom rules are kept.")
        }
    }

    private func exportData(asJSON: Bool) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [asJSON ? .json : .commaSeparatedText]
        panel.nameFieldStringValue = asJSON ? "tsmactools-tracking.json" : "tsmactools-tracking.csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let data = asJSON ? controller.exportJSON() : controller.exportCSV() else {
            exportMessage = "Nothing to export."
            return
        }
        do {
            try data.write(to: url)
            exportMessage = "Exported to \(url.lastPathComponent)."
        } catch {
            exportMessage = "Export failed: \(error.localizedDescription)"
        }
    }
}

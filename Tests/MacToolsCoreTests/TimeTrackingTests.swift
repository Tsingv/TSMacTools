import Foundation
import MacToolsCore
import SwiftData
import XCTest

final class TimeTrackingTests: XCTestCase {
    // MARK: - TrackingStateMachine

    func testStateMachineOpenExtendSwitchAndIdle() {
        var machine = TrackingStateMachine(idleThreshold: 300, maxTickGap: 150)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let xcode = ActivityContext(bundleID: "com.apple.dt.Xcode", appName: "Xcode", title: "AppDelegate.swift")
        let safari = ActivityContext(bundleID: "com.apple.Safari", appName: "Safari", title: "GitHub", url: "https://github.com/tiann/weft")

        XCTAssertEqual(machine.tick(now: t0, context: xcode, idleSeconds: 0), [.open(xcode, t0)])
        XCTAssertEqual(machine.tick(now: t0.addingTimeInterval(30), context: xcode, idleSeconds: 2), [.extend(t0.addingTimeInterval(30))])
        XCTAssertEqual(
            machine.tick(now: t0.addingTimeInterval(60), context: safari, idleSeconds: 0),
            [.close(t0.addingTimeInterval(60)), .open(safari, t0.addingTimeInterval(60))]
        )
        // Going idle cuts at last input time (t0 + 60 + 350 - 310 = t0 + 100)
        let idleNow = t0.addingTimeInterval(410)
        let idleEffects = machine.tick(now: idleNow, context: safari, idleSeconds: 310, idleExempt: false)
        // Gap > maxTickGap (350 > 150) closes at lastTick (t0 + 60) first!
        XCTAssertEqual(idleEffects, [.close(t0.addingTimeInterval(60))])
    }

    func testStateMachineMeetingExemptFromIdle() {
        var machine = TrackingStateMachine(idleThreshold: 300, maxTickGap: 600)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let zoom = ActivityContext(bundleID: "us.zoom.xos", appName: "Zoom", title: "Standup")

        _ = machine.tick(now: t0, context: zoom, idleSeconds: 0, idleExempt: true)
        let effects = machine.tick(now: t0.addingTimeInterval(400), context: zoom, idleSeconds: 380, idleExempt: true)
        XCTAssertEqual(effects, [.extend(t0.addingTimeInterval(400))])
    }

    // MARK: - TitleChangeThrottle

    func testTitleChangeThrottleMarksNoisyApp() {
        var throttle = TitleChangeThrottle()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        for i in 0..<4 {
            XCTAssertEqual(throttle.titleChanged(app: "com.mitchellh.ghostty", at: t0.addingTimeInterval(Double(i) * 0.2)), .handleNow)
        }
        // 5th change inside burst window triggers noisy state and defers
        let decision = throttle.titleChanged(app: "com.mitchellh.ghostty", at: t0.addingTimeInterval(0.8))
        if case .deferUntil = decision {
            // expected
        } else {
            XCTFail("Expected .deferUntil, got \(decision)")
        }
        XCTAssertEqual(throttle.titleChanged(app: "com.mitchellh.ghostty", at: t0.addingTimeInterval(1.0)), .ignore)
    }

    // MARK: - Rules & Classification

    func testRuleEnginePriorityAndDomainMatching() {
        let userRule = Rule(field: .domain, pattern: "docs.example.com", categoryKey: "documenting", source: .user)
        let engine = RuleEngine(rules: BuiltinRules.all + [userRule])

        let github = ActivityContext(bundleID: "com.apple.Safari", appName: "Safari", url: "https://gist.github.com/abc")
        XCTAssertEqual(engine.match(github)?.categoryKey, "code")

        let customDocs = ActivityContext(bundleID: "com.google.Chrome", appName: "Chrome", url: "https://docs.example.com/api")
        XCTAssertEqual(engine.match(customDocs)?.categoryKey, "documenting")

        // Unknown domain in Chrome should NOT match Chrome's builtin bundleID browsing rule
        let unknownSite = ActivityContext(bundleID: "com.google.Chrome", appName: "Chrome", url: "https://unknown-site.xyz/page")
        XCTAssertNil(engine.match(unknownSite))
        XCTAssertEqual(CategoryGuess.category(for: unknownSite), "browsing")
    }

    // MARK: - Metrics & Focus Score

    func testDayMetricsAndFocusScore() {
        let categories = Dictionary(uniqueKeysWithValues: CategoryDefinition.defaults.map { ($0.key, $0) })
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let samples = [
            SegmentSample(start: t0, end: t0.addingTimeInterval(3600), categoryKey: "code", bundleID: "com.apple.dt.Xcode", appName: "Xcode"),
            SegmentSample(start: t0.addingTimeInterval(3600), end: t0.addingTimeInterval(3660), categoryKey: "messaging", bundleID: "com.tinyspeck.slackmacgap", appName: "Slack"),
            SegmentSample(start: t0.addingTimeInterval(3660), end: t0.addingTimeInterval(7260), categoryKey: "code", bundleID: "com.apple.dt.Xcode", appName: "Xcode"),
        ]
        let metrics = DayMetrics.compute(samples, categories: categories)
        XCTAssertEqual(metrics.focusTime, 7200, accuracy: 0.1)
        XCTAssertEqual(metrics.deepWorkTime, 7200, accuracy: 0.1)
        XCTAssertNotNil(metrics.score)
        XCTAssertGreaterThan(metrics.score?.value ?? 0, 60)
    }

    // MARK: - SessionEngine (Pomodoro & Custom Timer)

    @MainActor
    func testPomodoroAndCustomTimerLifecycle() throws {
        let container = try TimeTrackingSchema.makeContainer(inMemory: true)
        let prefs = TimeTrackingPreferences(defaults: UserDefaults(suiteName: "TimeTrackingTests-\(UUID().uuidString)")!)
        prefs.pomodoroWorkMinutes = 25
        prefs.pomodoroShortBreakMinutes = 5
        prefs.pomodoroLongBreakMinutes = 15
        prefs.pomodoroCyclesBeforeLongBreak = 4

        let classifier = ClassificationService(modelContext: container.mainContext, ai: NoOpClassifier())
        let engine = SessionEngine(modelContext: container.mainContext, classifier: classifier, preferences: prefs)

        engine.startPomodoro()
        XCTAssertEqual(engine.active?.kind, .pomodoro)
        XCTAssertEqual(engine.active?.pomodoro?.phase, .work)
        XCTAssertEqual(engine.active?.pomodoro?.currentCycle, 1)

        engine.togglePause()
        XCTAssertEqual(engine.active?.isPaused, true)
        engine.togglePause()
        XCTAssertEqual(engine.active?.isPaused, false)

        engine.skipPomodoroPhase()
        XCTAssertEqual(engine.active?.pomodoro?.phase, .shortBreak)

        engine.startTimer(minutes: 10, seconds: 30, label: "Tea")
        XCTAssertEqual(engine.active?.kind, .timer)
        XCTAssertEqual(engine.active?.label, "Tea")
        XCTAssertEqual(engine.active?.plannedDuration ?? 0, 630, accuracy: 0.5)

        engine.extend(minutes: 5)
        XCTAssertEqual(engine.active?.plannedDuration ?? 0, 930, accuracy: 0.5)

        engine.stop()
        XCTAssertNil(engine.active)
    }
}

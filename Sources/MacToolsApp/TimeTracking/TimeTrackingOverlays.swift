import AppKit
import MacToolsCore
import SwiftUI

/// Manages full-screen Break and Distraction Blocker overlays across all displays.
@MainActor
final class TimeTrackingOverlayController {
    private var breakWindows: [NSPanel] = []
    private var blockerWindows: [NSPanel] = []

    func showBreak(controller: TimeTrackingController) {
        hideBreak()
        for screen in NSScreen.screens {
            let panel = makeOverlayPanel(for: screen)
            let view = BreakOverlayView().environment(controller)
            panel.contentView = NSHostingView(rootView: view)
            panel.orderFrontRegardless()
            breakWindows.append(panel)
        }
    }

    func hideBreak() {
        for window in breakWindows { window.orderOut(nil) }
        breakWindows.removeAll()
    }

    func showBlocker(controller: TimeTrackingController) {
        hideBlocker()
        for screen in NSScreen.screens {
            let panel = makeOverlayPanel(for: screen)
            let view = BlockerOverlayView().environment(controller)
            panel.contentView = NSHostingView(rootView: view)
            panel.orderFrontRegardless()
            blockerWindows.append(panel)
        }
    }

    func hideBlocker() {
        for window in blockerWindows { window.orderOut(nil) }
        blockerWindows.removeAll()
    }

    func hideAll() {
        hideBreak()
        hideBlocker()
    }

    private func makeOverlayPanel(for screen: NSScreen) -> NSPanel {
        let panel = NSPanel(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.setFrame(screen.frame, display: true)
        return panel
    }
}

private struct BreakOverlayView: View {
    @Environment(TimeTrackingController.self) private var controller

    var body: some View {
        ZStack {
            Rectangle().fill(.ultraThinMaterial)
            Color.black.opacity(0.45)

            VStack(spacing: 20) {
                Image(systemName: "cup.and.saucer.fill")
                    .font(.system(size: 52))
                    .foregroundStyle(.teal)
                Text("Take a Break")
                    .font(.system(size: 34, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                if let session = controller.sessions.active {
                    Text(TrackingFormat.countdown(session.remaining(at: controller.sessions.now)))
                        .font(.system(size: 64, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                }
                Text("Step away from the screen, stretch, and rest your eyes.")
                    .font(.title3)
                    .foregroundStyle(.white.opacity(0.8))

                HStack(spacing: 14) {
                    Button("+5 min") { controller.sessions.extend(minutes: 5) }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                    Button("End Break") { controller.sessions.stop() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                }
                .padding(.top, 8)
            }
            .padding(40)
        }
        .ignoresSafeArea()
    }
}

private struct BlockerOverlayView: View {
    @Environment(TimeTrackingController.self) private var controller

    var body: some View {
        ZStack {
            Rectangle().fill(.ultraThinMaterial)
            Color.black.opacity(0.55)

            if let incident = controller.distractionGuard.incident {
                VStack(spacing: 18) {
                    Image(systemName: "hand.raised.fill")
                        .font(.system(size: 48))
                        .foregroundStyle(.orange)
                    Text("Stay Focused")
                        .font(.system(size: 32, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                    Text("\(incident.displayName) is categorized as \(incident.category.displayName).")
                        .font(.title3)
                        .foregroundStyle(.white.opacity(0.85))
                    if let session = controller.sessions.active {
                        Text("\(TrackingFormat.countdown(session.remaining(at: controller.sessions.now))) left in \(session.displayTitle)")
                            .font(.callout)
                            .monospacedDigit()
                            .foregroundStyle(.white.opacity(0.7))
                    }

                    HStack(spacing: 12) {
                        Button("Back to Work") { controller.distractionGuard.backToWork() }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                        Button("Not a Distraction") { controller.distractionGuard.notADistraction() }
                            .buttonStyle(.bordered)
                            .controlSize(.large)
                        Button("Ignore Once") { controller.distractionGuard.ignore() }
                            .buttonStyle(.bordered)
                            .controlSize(.large)
                        Button("Disable for Session") { controller.distractionGuard.disableForSession() }
                            .buttonStyle(.borderless)
                            .foregroundStyle(.white.opacity(0.75))
                    }
                    .padding(.top, 8)
                }
                .padding(40)
            }
        }
        .ignoresSafeArea()
    }
}

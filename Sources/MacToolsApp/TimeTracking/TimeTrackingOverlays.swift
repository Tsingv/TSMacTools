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
                Text(L10n.tr("Take a Break", zh: "休息一下"))
                    .font(.system(size: 34, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                if let session = controller.sessions.active {
                    Text(TrackingFormat.countdown(session.remaining(at: controller.sessions.now)))
                        .font(.system(size: 64, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                }
                Text(L10n.tr("Step away from the screen, stretch, and rest your eyes.", zh: "离开屏幕片刻，伸展身体，让眼睛放松一下。"))
                    .font(.title3)
                    .foregroundStyle(.white.opacity(0.8))

                HStack(spacing: 14) {
                    Button(L10n.tr("+5 min", zh: "+5 分钟")) { controller.sessions.extend(minutes: 5) }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                    Button(L10n.tr("End Break", zh: "结束休息")) { controller.sessions.stop() }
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
                    Text(L10n.tr("Stay Focused", zh: "保持专注"))
                        .font(.system(size: 32, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                    Text(L10n.format("%@ is categorized as %@.", zh: "“%@”已被归类为“%@”。", incident.displayName, incident.category.displayName))
                        .font(.title3)
                        .foregroundStyle(.white.opacity(0.85))
                    if let session = controller.sessions.active {
                        Text(L10n.format(
                            "%@ left in %@",
                            zh: "%@ 剩余 %@",
                            TrackingFormat.countdown(session.remaining(at: controller.sessions.now)),
                            session.displayTitle
                        ))
                            .font(.callout)
                            .monospacedDigit()
                            .foregroundStyle(.white.opacity(0.7))
                    }

                    HStack(spacing: 12) {
                        Button(L10n.tr("Back to Work", zh: "回到工作")) { controller.distractionGuard.backToWork() }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                        Button(L10n.tr("Not a Distraction", zh: "并非分心")) { controller.distractionGuard.notADistraction() }
                            .buttonStyle(.bordered)
                            .controlSize(.large)
                        Button(L10n.tr("Ignore Once", zh: "本次忽略")) { controller.distractionGuard.ignore() }
                            .buttonStyle(.bordered)
                            .controlSize(.large)
                        Button(L10n.tr("Disable for Session", zh: "本次会话停用")) { controller.distractionGuard.disableForSession() }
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

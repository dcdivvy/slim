import AppKit
import SwiftUI

struct FullScreenTimelineOverlay: View {
    @Bindable var model: PlaybackModel
    @State private var isVisible = false
    @State private var hideTask: Task<Void, Never>?

    private static let hideDelay: Duration = .seconds(3)

    var body: some View {
        timeline
            .padding(.horizontal, 36)
            .padding(.bottom, 32)
            .background(alignment: .center) {
                PointerActivityTracker(onActivity: reveal)
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)
            }
            .opacity(isVisible ? 1 : 0)
            .animation(.easeInOut(duration: 0.35), value: isVisible)
            .allowsHitTesting(isVisible)
            .accessibilityHidden(!isVisible)
            .onAppear(perform: reveal)
            .onDisappear {
                hideTask?.cancel()
                hideTask = nil
            }
    }

    private var timeline: some View {
        RangeTimeline(model: model, onUserInteraction: reveal)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
    }

    private func reveal() {
        isVisible = true
        hideTask?.cancel()
        hideTask = Task { @MainActor in
            try? await Task.sleep(for: Self.hideDelay)
            guard !Task.isCancelled else { return }
            isVisible = false
        }
    }
}

private struct PointerActivityTracker: NSViewRepresentable {
    var onActivity: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> PointerActivityView {
        context.coordinator.onActivity = onActivity
        let view = PointerActivityView()
        view.onActivity = { context.coordinator.onActivity() }
        return view
    }

    func updateNSView(_ nsView: PointerActivityView, context: Context) {
        context.coordinator.onActivity = onActivity
        nsView.onActivity = { context.coordinator.onActivity() }
    }

    static func dismantleNSView(_ nsView: PointerActivityView, coordinator: Coordinator) {
        nsView.tearDown()
    }

    final class Coordinator {
        var onActivity: () -> Void = {}
    }
}

private final class PointerActivityView: NSView {
    var onActivity: (() -> Void)?
    private var monitor: Any?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            tearDown()
        } else {
            window?.acceptsMouseMovedEvents = true
            installMonitor()
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    func tearDown() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    private func installMonitor() {
        tearDown()
        monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDragged]
        ) { [weak self] event in
            guard let self, event.window == self.window else {
                return event
            }
            self.onActivity?()
            return event
        }
    }
}

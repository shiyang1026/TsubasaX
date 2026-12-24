import AppKit
import SwiftUI

struct MainWindowAccessor: NSViewRepresentable {
    let onResolve: @MainActor (NSWindow) -> Void

    func makeNSView(context _: Context) -> WindowResolvingView {
        let view = WindowResolvingView()
        view.onResolve = onResolve
        return view
    }

    func updateNSView(_ nsView: WindowResolvingView, context _: Context) {
        nsView.onResolve = onResolve
    }
}

final class WindowResolvingView: NSView {
    var onResolve: (@MainActor (NSWindow) -> Void)?
    private weak var resolvedWindow: NSWindow?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window, window !== resolvedWindow else { return }
        resolvedWindow = window
        onResolve?(window)
    }

    override func hitTest(_: NSPoint) -> NSView? {
        nil
    }
}

struct WindowDragRegion: NSViewRepresentable {
    func makeNSView(context _: Context) -> WindowDragRegionView {
        WindowDragRegionView()
    }

    func updateNSView(_: WindowDragRegionView, context _: Context) {}
}

final class WindowDragRegionView: NSView {
    override var mouseDownCanMoveWindow: Bool {
        false
    }

    override func acceptsFirstMouse(for _: NSEvent?) -> Bool {
        true
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        if event.clickCount == 2 {
            TitlebarDoubleClickAction.current().perform(on: window)
            return
        }
        window.performDrag(with: event)
    }
}

// Mirrors the user's System Settings choice (Desktop & Dock > double-click a window's title bar).
enum TitlebarDoubleClickAction: Equatable {
    case zoom
    case minimize
    case none

    static func current(defaults: UserDefaults = .standard) -> TitlebarDoubleClickAction {
        switch defaults.string(forKey: "AppleActionOnDoubleClick") {
        case "Minimize":
            return .minimize
        case "None":
            return .none
        case .some:
            return .zoom
        case .none:
            return defaults.bool(forKey: "AppleMiniaturizeOnDoubleClick") ? .minimize : .zoom
        }
    }

    @MainActor
    func perform(on window: NSWindow) {
        switch self {
        case .zoom:
            window.zoom(nil)
        case .minimize:
            window.miniaturize(nil)
        case .none:
            break
        }
    }
}

// Places the system traffic lights inside the floating sidebar card. AppKit re-lays out the
// titlebar on resize, key changes and full-screen transitions, so the layout is re-applied on
// those events and whenever the close button frame is reset.
@MainActor
final class TrafficLightPositioner {
    static let expandedOrigin = CGPoint(x: 23, y: 23)
    static let collapsedOrigin = CGPoint(x: 20, y: 19)
    private static let fallbackButtonPitch: CGFloat = 20

    private weak var window: NSWindow?
    private var observers: [NSObjectProtocol] = []
    private var origin = TrafficLightPositioner.expandedOrigin
    private var buttonPitch = TrafficLightPositioner.fallbackButtonPitch
    private var isApplying = false
    private var isAnimating = false
    private var animationGeneration: UInt64 = 0

    func attach(to window: NSWindow) {
        guard self.window !== window else {
            apply()
            return
        }
        detach()
        self.window = window
        if let close = window.standardWindowButton(.closeButton),
           let mini = window.standardWindowButton(.miniaturizeButton)
        {
            let measured = mini.frame.minX - close.frame.minX
            if measured > close.frame.width {
                buttonPitch = measured
            }
        }
        let center = NotificationCenter.default
        let windowEvents: [Notification.Name] = [
            NSWindow.didResizeNotification,
            NSWindow.didEndLiveResizeNotification,
            NSWindow.didExitFullScreenNotification,
            NSWindow.didBecomeKeyNotification,
            NSWindow.didResignKeyNotification,
            NSWindow.didChangeScreenNotification,
            NSWindow.didChangeBackingPropertiesNotification,
        ]
        for name in windowEvents {
            observers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.apply() }
            })
        }
        if let close = window.standardWindowButton(.closeButton) {
            close.postsFrameChangedNotifications = true
            observers.append(center.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: close,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.apply() }
            })
        }
        apply()
    }

    func setSidebarExpanded(_ expanded: Bool, animated: Bool) {
        let target = expanded ? Self.expandedOrigin : Self.collapsedOrigin
        guard target != origin else { return }
        origin = target
        animationGeneration &+= 1
        let generation = animationGeneration

        guard animated else {
            isAnimating = false
            apply()
            return
        }

        isApplying = true
        let buttons = layoutTargets()
        isApplying = false
        guard let buttons else {
            isAnimating = false
            return
        }

        isAnimating = true
        let curve = MacMotion.sidebarCurve
        NSAnimationContext.runAnimationGroup { context in
            context.duration = MacMotion.sidebarDuration
            context.timingFunction = CAMediaTimingFunction(controlPoints: curve.x1, curve.y1, curve.x2, curve.y2)
            for (button, point) in buttons {
                button.animator().setFrameOrigin(point)
            }
        } completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, animationGeneration == generation else { return }
                isAnimating = false
                apply()
            }
        }
    }

    func apply() {
        guard !isApplying, !isAnimating else { return }
        isApplying = true
        defer { isApplying = false }
        guard let targets = layoutTargets() else { return }
        for (button, point) in targets where button.frame.origin != point {
            button.setFrameOrigin(point)
        }
    }

    // The container keeps the expanded height in both states so buttons can travel between the two
    // origins without being clipped; positions are expressed from the top edge in either orientation.
    private func layoutTargets() -> [(NSButton, NSPoint)]? {
        guard let window,
              !window.styleMask.contains(.fullScreen),
              let close = window.standardWindowButton(.closeButton),
              let mini = window.standardWindowButton(.miniaturizeButton),
              let zoom = window.standardWindowButton(.zoomButton),
              let host = close.superview,
              let container = host.superview
        else { return nil }

        let size = close.frame.size
        let containerHeight = size.height + Self.expandedOrigin.y * 2
        var containerFrame = container.frame
        if abs(containerFrame.height - containerHeight) > 0.5
            || abs(containerFrame.minY - (window.frame.height - containerHeight)) > 0.5
        {
            containerFrame.size.height = containerHeight
            containerFrame.origin.y = window.frame.height - containerHeight
            container.frame = containerFrame
        }
        let y = host.isFlipped ? origin.y : host.bounds.height - origin.y - size.height
        return [close, mini, zoom].enumerated().map { index, button in
            (button, NSPoint(x: origin.x + CGFloat(index) * buttonPitch, y: y))
        }
    }

    private func detach() {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll()
    }
}

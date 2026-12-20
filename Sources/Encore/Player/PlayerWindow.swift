import AppKit
import SwiftUI

/// Hands back the NSWindow a view lives in.
struct WindowReader: NSViewRepresentable {
    let onWindow: (NSWindow) -> Void
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async { if let w = view.window { onWindow(w) } }
    }
}

/// The separate player window (Infuse-style). It shows whatever is playing and closes
/// itself when playback ends; closing it stops playback.
struct PlayerWindowContent: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        ZStack {
            Color.black
            if let request = app.playback {
                PlayerView(request: request).id(request.id)
            }
            if let status = app.playStatus, app.playback != nil {
                ComingUpScreen(status: status)
                    .transition(.loading(status))
                    .zIndex(5)
            }
        }
        .animation(.easeInOut(duration: 0.3), value: app.playStatus)
        .frame(minWidth: 480, minHeight: 270)
        .preferredColorScheme(.dark)
        .foregroundStyle(Theme.textPrimary)
        .ignoresSafeArea()
        .background(PlayerWindowConfigurator())
        .onAppear { if app.playback == nil { dismissWindow(id: "player") } }
        .onChange(of: app.playback == nil) { _, ended in if ended { dismissWindow(id: "player") } }
        .onDisappear { app.playback = nil } // red close button
    }
}

/// Where the player window is while something starts. "Finding streams" shows in the main
/// window, and the player's own "Starting" screen carries on from it, so the player window
/// opens exactly over the main one: nothing moves or changes shape until the video starts,
/// when the window goes to its usual place in the video's shape.
@MainActor
enum PlayerWindowPlacement {
    /// Its frame before it covered the main window.
    private static var usual: NSRect?
    private static var covering: NSRect?

    /// Before it's opened again: macOS keeps a closed window and shows it where it was. (A
    /// new one is placed when it's made; one already showing, for the next episode, stays.)
    static func prepare() {
        guard let w = NSApp.windows.first(where: { $0.title == "Player" }), !w.isVisible, !w.isMiniaturized else { return }
        coverMainWindow(w)
    }

    static func coverMainWindow(_ w: NSWindow) {
        guard !w.styleMask.contains(.fullScreen), let main = mainWindow(besides: w) else { return }
        if !isCovering(w) { usual = w.frame }
        w.setFrame(main.frame, display: true)
        covering = w.frame
    }

    /// Still where it was put (not moved or resized by hand since).
    private static func isCovering(_ w: NSWindow) -> Bool {
        guard usual != nil, let c = covering else { return false }
        return abs(c.minX - w.frame.minX) < 2 && abs(c.minY - w.frame.minY) < 2
            && abs(c.width - w.frame.width) < 2 && abs(c.height - w.frame.height) < 2
    }

    /// The frame to size the video from: the usual one if it's covering the main window.
    static func uncover(_ w: NSWindow) -> NSRect {
        defer { usual = nil; covering = nil }
        return isCovering(w) ? usual! : w.frame
    }

    /// Closed before the video started: the usual frame is the one to remember.
    static func restore(_ w: NSWindow) {
        guard isCovering(w) else { return }
        w.setFrame(uncover(w), display: false)
    }

    private static func mainWindow(besides w: NSWindow) -> NSWindow? {
        NSApp.windows.first {
            $0 !== w && $0.isVisible && !$0.isMiniaturized && $0.canBecomeMain
                && !$0.styleMask.contains(.fullScreen) && $0.title == "Encore"
        }
    }
}

/// Sets up the player window for real full screen and keeps it that way. AppKit rebuilds
/// the title-bar buttons and SwiftUI resets the window's full-screen behavior when the
/// window leaves full screen, so this re-applies everything after each change instead of
/// once (which only made the green button work the first time).
struct PlayerWindowConfigurator: NSViewRepresentable {
    func makeCoordinator() -> Coordinator { Coordinator() }

    /// Attaches when the view actually lands in its window. (Doing it from updateNSView
    /// depended on SwiftUI redrawing this view after the window existed, which stopped
    /// happening once the player redrew less, and the green button went back to "zoom".)
    final class WindowWatcher: NSView {
        var onWindow: ((NSWindow) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { onWindow?(window) }
        }
    }

    func makeNSView(context: Context) -> NSView {
        let view = WindowWatcher()
        let coordinator = context.coordinator
        view.onWindow = { w in MainActor.assumeIsolated { coordinator.attach(w) } }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        if let w = view.window { context.coordinator.attach(w) }
    }

    @MainActor
    final class Coordinator: NSObject {
        private weak var window: NSWindow?
        private var observers: [NSObjectProtocol] = []

        func attach(_ w: NSWindow) {
            configure(w)
            guard window !== w else { return }
            window = w
            // It appears at once, where the main window's loading screen was.
            w.animationBehavior = .none
            PlayerWindowPlacement.coverMainWindow(w)
            observers.forEach(NotificationCenter.default.removeObserver)
            let names: [Notification.Name] = [
                NSWindow.didExitFullScreenNotification, NSWindow.didEnterFullScreenNotification,
                NSWindow.didBecomeKeyNotification, NSWindow.didResizeNotification,
            ]
            observers = names.map { name in
                NotificationCenter.default.addObserver(forName: name, object: w, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, let w = self.window else { return }
                        self.configure(w)
                        // The exit animation swaps the buttons in late; catch the final ones too.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                            if let w = self?.window { self?.configure(w) }
                        }
                    }
                }
            }
        }

        private func configure(_ w: NSWindow) {
            w.backgroundColor = .black
            w.isMovableByWindowBackground = true
            w.titlebarAppearsTransparent = true
            fixBehavior(w)
            if let green = w.standardWindowButton(.zoomButton) {
                green.target = self
                green.action = #selector(toggle(_:))
                green.isEnabled = true
            }
        }

        /// SwiftUI marks single-instance windows full-screen *auxiliary*; with that set,
        /// macOS just fills the screen instead of giving the player its own space.
        private func fixBehavior(_ w: NSWindow) {
            w.collectionBehavior.remove(.fullScreenAuxiliary)
            w.collectionBehavior.remove(.fullScreenNone)
            w.collectionBehavior.insert(.fullScreenPrimary)
        }

        @objc func toggle(_ sender: Any?) {
            guard let w = window else { return }
            fixBehavior(w)
            w.makeKeyAndOrderFront(nil)
            w.toggleFullScreen(nil)
        }
    }
}

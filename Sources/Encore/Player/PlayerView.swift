import AppKit
import SwiftUI

struct VideoSurface: NSViewRepresentable {
    let controller: MPVController
    func makeNSView(context: Context) -> MPVVideoView { MPVVideoView(controller: controller) }
    func updateNSView(_ nsView: MPVVideoView, context: Context) {}
}

/// What the player does once for each file it opens (they wait for the file to load, or
/// for its tracks to be known). One value, so switching source resets them together.
struct OncePerFile {
    var addonSubtitles = false
    var dubbedAudio = false
    var segments = false
    var dolbyVision = false
    var subtitles = false
    var wrongFile = false
    var endOfFile = false
    var slowConnectionHint = false
}

/// What to do when a stream stops well before the end of the video.
struct CutoffRecovery: Equatable {
    enum Action: Equatable { case retrySameStream, tryAnotherStream, giveUp }

    var position: Double
    var attempts: Int

    /// How long to keep checking for a lost connection before giving up.
    static let connectionPatience: Double = 300

    /// Playing this far past the last cutoff counts as having recovered from it.
    static let progressThatCounts: Double = 30

    /// Stopping this close to the end is the end: containers often overstate the length
    /// by a few seconds, and losing the last moments of the credits costs nothing.
    static func isRealEnding(position: Double, duration: Double) -> Bool {
        guard duration > 0 else { return true } // no known length to compare with
        return duration - position <= max(15, duration * 0.02)
    }

    /// A stream that keeps playing for a while can be reconnected any number of times;
    /// one that dies at the same spot gets one retry, then two other sources.
    static func after(_ previous: CutoffRecovery?, position: Double) -> CutoffRecovery {
        guard let previous, position - previous.position < progressThatCounts else {
            return CutoffRecovery(position: position, attempts: 1)
        }
        return CutoffRecovery(position: previous.position, attempts: previous.attempts + 1)
    }

    var action: Action {
        switch attempts {
        case 1: .retrySameStream
        case 2, 3: .tryAnotherStream
        default: .giveUp
        }
    }
}

/// The player: the picture, its overlays and controls. The pieces live in extensions:
/// `+Overlays` (what's drawn), `+Housekeeping` (the twice-a-second upkeep, progress and
/// sync), `+Sources` (switching stream, segments, next episode), `+Previews` (scrub
/// thumbnails), `+Tracks` (audio/subtitle choices) and `+Window` (size, full screen, keys).
struct PlayerView: View {
    let request: PlaybackRequest
    @Environment(AppState.self) var app
    @State var player: MPVController?
    @State var stream: StreamItem
    @State var controlsVisible = true
    /// The player's height in points, for placing captions above the controls.
    @State var viewHeight: Double = 0
    @State var viewWidth: Double = 0
    /// A player menu (speed, source, audio, subtitles) is open: never auto-hide under it,
    /// or the menu loses its button and the pick is dropped.
    @State var menuOpen = false
    /// The stream chooser over the player (from the gear's Source…).
    @State var showSources = false
    /// The pointer is over the playbar panel.
    @State var pointerOnBar = false
    @State var lastActivity = Date()
    @State var seekFlashVisible = false
    @State var unloggedWatchTime: Double = 0
    @State var markedWatched = false
    @State var skipPromptFresh = false
    @State var skipPromptTask: Task<Void, Never>?
    /// "4K", "Dolby Vision", "BluRay", "5.1"…, shown beside the year/episode under the title.
    @State var qualityTags: [String] = []
    @State var seekFlashTask: Task<Void, Never>?
    @State var showInfo = false
    @State var info: [(String, String)] = []
    @State var scrubbing: Double?
    @State var upNextDismissed = false
    /// The next episode has been got ready (once per episode, near the end).
    @State var nextPrepared = false
    /// Where the Up Next buttons appeared, for the autoplay fill.
    @State var upNextFrom: Double?
    @State var upNextFresh = false
    @State var upNextTask: Task<Void, Never>?
    @State var advancing = false
    /// The first frame is up: the start cover (the loading screen's artwork) goes.
    @State var started = false
    /// The file is open but paused, until it's known which audio to start on.
    @State var holdingForLanguage = false
    /// The audio languages to go by, once the original one is found (see `settleLanguage`).
    @State var foundLanguages: String?
    /// An audio track was picked by hand.
    @State var pickedAudio = false
    /// Where the position was when the file opened; moving past it means frames are showing.
    @State var openedAt: Double?
    /// The end screen for an episode that isn't out yet ("You're all caught up").
    @State var caughtUp: Video?
    @State var caughtUpLeft = PlayerView.caughtUpSeconds
    @State var caughtUpTask: Task<Void, Never>?
    /// What has been done for the file that's open; starts over when the source changes.
    @State var once = OncePerFile()
    /// The last time the stream cut out before the end, and how often it has there.
    @State var cutoff: CutoffRecovery?
    /// Offline (or close to it): checking for the connection to come back.
    @State var waitingForConnection = false
    @State var wasBuffering = false
    /// When playback recently ran out of buffer.
    @State var rebuffers: [Date] = []
    @State var currentURL: URL
    @State var checkingStream: StreamItem?
    @State var triedURLs: Set<String> = []
    @State var segments: [SkipSegment] = []
    @State var autoSkipped: Set<String> = []
    @State var toast: String?
    @State var thumbs: ThumbnailGenerator?
    @State var thumbsSweeping = false
    @State var preview: CGImage?
    @State var dolbyVisionWarning = false
    @State var playingSince: Date?
    @State var nowPlaying: NowPlaying?
    @State var hostWindow: NSWindow?
    @State var videoShape: CGSize?
    /// True from will-enter/exit full screen until shortly after it finishes.
    @State var fullScreenTransition = false

    var inWindow: Bool { app.settings.playerInWindow }
    @State var reportedPaused: Bool?
    @FocusState var focused: Bool
    /// Where on the timeline the pointer is.
    @State var hoverTime: Double?
    /// The preview bucket of the frame in the bubble.
    @State var previewTime: Double?
    /// That frame's real time: the bubble's label, and where a click lands.
    @State var previewFrameTime: Double?
    /// Saved, reported and shut down already (leaving the player, or quitting).
    @State var tornDown = false

    init(request: PlaybackRequest) {
        self.request = request
        _stream = State(initialValue: request.stream)
        _currentURL = State(initialValue: request.url)
        _triedURLs = State(initialValue: [request.stream.url ?? ""])
    }

    var activeSegment: SkipSegment? {
        guard let p = player, p.fileLoaded else { return nil }
        return segments.first { $0.contains(p.position) }
    }

    /// The episode after this one, once it has aired: an unaired one gets no Up Next card,
    /// Next button or auto-advance. No air date counts as aired.
    var nextVideo: Video? {
        guard let next = app.nextVideo(in: request.meta, after: request.video) else { return nil }
        return next.hasAired() ? next : nil
    }

    /// The episode after this one when it hasn't aired yet but has an air date.
    var upcomingVideo: Video? {
        guard let next = app.nextVideo(in: request.meta, after: request.video),
              let airs = next.released, airs > .now else { return nil }
        return next
    }

    /// How long the end screen stays before the player closes.
    nonisolated static let caughtUpSeconds = 15

    var body: some View {
        ZStack {
            Color.black
            if let player {
                VideoSurface(controller: player)
                    .onChange(of: player.endedNaturally) { _, ended in
                        if ended, !tornDown { finishIfEnded(player) }
                    }
                // Click to pause, double-click for full screen: on the picture only. On the
                // whole player, every playbar click first waited out the double-click delay.
                // Dims the picture while you look through the timeline, like Infuse.
                Color.black
                    .opacity(hoverTime != nil && controlsVisible ? 0.4 : 0)
                    .animation(.easeOut(duration: 0.2), value: hoverTime != nil)
                    .allowsHitTesting(false)
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { toggleFullScreen() }
                    .onTapGesture { player.togglePause(); poke() }
                overlays(player)
            }
            if let next = caughtUp {
                CaughtUpScreen(
                    meta: request.meta, next: next, secondsLeft: caughtUpLeft,
                    canOpenCalendar: next.released.map { AppState.calendarWindow(now: .now).contains($0) } ?? false,
                    onBackToShow: { let meta = request.meta; close(); app.show(meta) },
                    onCalendar: { let day = next.released ?? .now; close(); app.openCalendar(day: day) },
                    onClose: { close() })
                .transition(.opacity)
                .zIndex(5)
            }
        }
        .animation(.easeInOut(duration: 0.4), value: caughtUp)
        .ignoresSafeArea()
        .background(WindowReader { hostWindow = $0 })
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        // Repeats too, so holding an arrow keeps skipping (other keys act once per press).
        .onKeyPress(phases: [.down, .repeat]) { press in handleKey(press) }
        .onContinuousHover { _ in if caughtUp == nil { poke() } }
        // No aspect-ratio lock on the window (macOS applies it to full screen too, which
        // left the video stretched to the top and bottom edges only). Instead, when a
        // manual resize ends, the window snaps back to the video's shape.
        // Going on to the next episode was cancelled: Next episode works again.
        .onChange(of: player?.fileLoaded ?? false) { _, loaded in
            if loaded, openedAt == nil { openedAt = player?.position ?? 0 }
            if loaded, let player { settleLanguage(player) }
        }
        .onChange(of: player.map(showingFrames) ?? false) { _, showing in
            if showing, !started { DispatchQueue.main.async { reveal() } }
        }
        // A stream that stops or won't play is marked in the stream pickers.
        .onChange(of: player?.problem) { _, problem in
            guard let problem, problem.blamesStream else { return }
            app.noteStreamFailed(stream, reason: problem.title)
        }
        // The info panel and the Source chooser share the right side: opening one closes the other.
        .onChange(of: showSources) { _, open in
            if open, showInfo { withAnimation(.easeOut(duration: 0.15)) { showInfo = false } }
        }
        .onChange(of: showInfo) { _, open in
            if open, showSources { withAnimation(.easeOut(duration: 0.15)) { showSources = false } }
        }
        .onReceive(NotificationCenter.default.publisher(for: DebugHooks.sourceMenu)) { _ in
            let alts = request.alternatives.filter { $0.isPlayable && $0.url != stream.url }
            if alts.count > 0 { app.noteStreamFailed(alts[0], reason: "HTTP 404") }
            if alts.count > 1 { app.noteStreamFailed(alts[1], reason: "Got a 414 KB file instead of the video") }
            guard let p = player else { return }
            let gear = gearMenu(p)
            let items: [MenuEntry] = gear.sources.prefix(25).map { s in
                .item(String(s.menuLabel.prefix(90)), checked: s.url == stream.url, warning: app.streamFailure(s) != nil) {}
            }
            DispatchQueue.main.async { NativeMenu.show(items, in: hostWindow) }
        }
        .onReceive(NotificationCenter.default.publisher(for: DebugHooks.openSources)) { _ in
            let alts = request.alternatives.filter { $0.isPlayable && $0.url != stream.url }
            if alts.count > 0 { app.noteStreamFailed(alts[0], reason: "HTTP 404") }
            if alts.count > 1 { app.noteStreamFailed(alts[1], reason: "Got a 414 KB file instead of the video") }
            withAnimation { showSources = true }
            poke()
        }
        .onReceive(NotificationCenter.default.publisher(for: DebugHooks.dumpGear)) { _ in
            guard let p = player else { return }
            print("[gear]\n" + NativeMenu.describe(gearMenu(p).entries())); fflush(stdout)
        }
        .onReceive(NotificationCenter.default.publisher(for: DebugHooks.nextSource)) { _ in
            guard let p = player,
                  let alt = request.alternatives.filter(\.isPlayable).first(where: { $0.url != stream.url && !triedURLs.contains($0.url ?? "") })
            else { print("[source] no other source"); fflush(stdout); return }
            print("[source] switching to \(alt.oneLine)"); fflush(stdout)
            switchStream(to: alt, player: p)
        }
        .onReceive(NotificationCenter.default.publisher(for: DebugHooks.pickTrack)) { n in
            // Test runs: pick a track the way the audio/subtitle menus do.
            guard let p = player, let kind = n.userInfo?["kind"] as? String, let lang = n.userInfo?["lang"] as? String else { return }
            let tracks = kind == "audio" ? p.audioTracks : p.subtitleTracks
            let id = lang == "off" ? nil : tracks.first { $0.lang.map(normalizeLang) == normalizeLang(lang) }?.id
            if kind == "audio" { if let id { p.selectAudio(id); rememberAudio(id, p) } }
            else { p.selectSubtitle(id); rememberSubtitles(id, p) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndLiveResizeNotification)) { n in
            guard inWindow, !fullScreenTransition, let w = n.object as? NSWindow, w === hostWindow,
                  !w.styleMask.contains(.fullScreen), let size = videoShape else { return }
            snap(w, to: size)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in
            menuOpen = true
            poke()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { _ in
            menuOpen = false
            poke()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willEnterFullScreenNotification)) { n in
            if (n.object as? NSWindow) === hostWindow { fullScreenTransition = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willExitFullScreenNotification)) { n in
            if (n.object as? NSWindow) === hostWindow { fullScreenTransition = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { n in
            if (n.object as? NSWindow) === hostWindow { endFullScreenTransition() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { n in
            if (n.object as? NSWindow) === hostWindow { endFullScreenTransition() }
        }
        .onAppear(perform: start)
        .onDisappear(perform: teardown)
        .task { await housekeeping() }
        // The next episode didn't start (or that was cancelled): the buttons work again.
        .onChange(of: app.playStatus?.phase) { _, phase in if phase != .working { advancing = false } }
        // Captions move up out of the controls' way while they show, and back down after.
        .onChange(of: controlsVisible) { placeSubtitles() }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { viewWidth = $0.width; viewHeight = $0.height; placeSubtitles() }
    }

    /// Playing (the position has moved on since the file opened), or paused with the file
    /// ready: either way there's a picture, so the start cover can go.
    func showingFrames(_ p: MPVController) -> Bool {
        guard !holdingForLanguage, p.fileLoaded, !p.buffering, !p.seeking, let from = openedAt else { return false }
        return p.position > from + 0.15 || p.paused
    }

    /// Playback has started: the window takes the video's shape as the start cover fades, so
    /// neither the artwork nor the picture sits in a window shaped for the other.
    private func reveal() {
        guard !started, !tornDown else { return }
        if let p = player { fitWindowOnce(p) }
        withAnimation(.easeOut(duration: Self.revealTime)) { started = true }
    }

    var startEyebrow: String {
        if request.comingUp { return "COMING UP" }
        return (request.startAt ?? 0) > 0 ? "RESUMING" : "STARTING"
    }

    /// How much of the bottom the controls take while they show: the bar and a little air.
    static let controlsCover: Double = 110

    /// The playbar and its buttons are sized for a laptop; on a big screen they grow with
    /// the player (see `ScreenScale`) so they don't end up a sliver in the middle.
    var controlScale: Double { ScreenScale.factor(width: viewWidth, height: viewHeight) }
    /// `controlsCover` at the playbar's current size.
    var controlsHeight: Double { Self.controlsCover * controlScale }

    func placeSubtitles() {
        player?.placeSubtitles(covered: controlsVisible ? controlsHeight : 0, height: viewHeight)
    }

    // MARK: Lifecycle

    func start() {
        focused = true
        let p = MPVController(settings: app.settings)
        player = p
        placeSubtitles()
        let skip = Double(app.settings.skipInterval)
        nowPlaying = NowPlaying(
            title: request.title, subtitle: request.video.map { _ in request.subtitle ?? "" },
            // An episode shows its own still, a movie its poster; the show's art if those fail.
            artworkURLs: [request.video?.thumbnail, request.meta.poster, request.meta.background],
            skipInterval: skip,
            actions: .init(
                togglePause: { p.togglePause(); poke() },
                setPaused: { p.setPaused($0); poke() },
                seekBy: { p.seek(by: $0); poke() },
                seekTo: { p.seek(to: $0); poke() },
                next: nextVideo.map { next in { playNext(next) } }
            )
        )
        if languageUnsettled {
            holdingForLanguage = true
            p.setPaused(true)
        }
        p.load(url: currentURL.absoluteString, headers: stream.requestHeaders, startAt: request.startAt,
               audioLanguages: audioLanguages)
        // Quitting never makes this view disappear; the app runs the teardown itself.
        let id = request.id
        app.playerTeardown = (id, { teardown() })
    }

    /// Runs once: when the view goes away, or when the app quits, whichever is first.
    func teardown() {
        guard !tornDown else { return }
        tornDown = true
        caughtUpTask?.cancel() // or it would close whatever plays next
        if app.playerTeardown?.id == request.id { app.playerTeardown = nil }
        saveProgress()
        if let p = player, playingSince != nil {
            let finished = markedWatched || reachedEnd(p)
            app.jellyfin.playbackStopped(meta: request.meta, video: request.video, position: finished ? p.duration : p.position, finished: finished)
            app.simkl.scrobble("stop", meta: request.meta, video: request.video, position: finished ? p.duration : p.position, duration: p.duration)
        }
        app.watch.logWatchTime(unloggedWatchTime, isMovie: request.video == nil)
        unloggedWatchTime = 0
        nowPlaying?.end()
        thumbs?.shutdown()
        player?.shutdown()
        NSCursor.setHiddenUntilMouseMoves(false)
        if !started, inWindow, app.playback == nil, let w = hostWindow { PlayerWindowPlacement.restore(w) }
    }

    func close() {
        // In its own window, clearing playback closes the window (full screen or not).
        if !inWindow, let w = hostWindow ?? NSApp.keyWindow, w.styleMask.contains(.fullScreen) { w.toggleFullScreen(nil) }
        app.playback = nil
    }
}

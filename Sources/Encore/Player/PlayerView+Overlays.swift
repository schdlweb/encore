import AppKit
import SwiftUI

extension PlayerView {
    // MARK: Overlays

    @ViewBuilder
    func overlays(_ p: MPVController) -> some View {
        // Until the first frame: the loading screen's artwork, not a spinner on black.
        if !started, p.problem == nil {
            PlayerStartCover(meta: request.meta, video: request.video, eyebrow: startEyebrow, bottomInset: controlsHeight)
                .transition(.opacity)
        }
        if started, (!p.fileLoaded || p.buffering || p.seeking || checkingStream != nil || waitingForConnection) && p.problem == nil {
            VStack(spacing: 14) {
                ProgressView().controlSize(.large).tint(.white)
                if waitingForConnection {
                    Text("Waiting for the connection…").font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
                    Text("Playback continues from here when it's back.").font(.system(size: 12)).foregroundStyle(.white.opacity(0.6))
                } else if let s = checkingStream {
                    Text("Checking stream…").font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
                    Text(s.oneLine).font(.system(size: 12)).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
                } else if !p.fileLoaded {
                    Text(stream.headline.components(separatedBy: "\n").first ?? "")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white.opacity(0.7))
                }
                if p.fileLoaded, p.buffering, !waitingForConnection {
                    Text("Buffering…").font(.system(size: 13)).foregroundStyle(.white.opacity(0.7))
                }
            }
            .allowsHitTesting(false)
        }

        ZStack {
            if let problem = p.problem {
                problemScreen(problem).transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.25), value: p.problem)

        VStack(spacing: 0) {
            topBar
            Spacer()
            bottomBar(p).scaleEffect(controlScale, anchor: .bottom)
        }
        .opacity(controlsVisible ? 1 : 0)
        .animation(.easeInOut(duration: 0.25), value: controlsVisible)
        .allowsHitTesting(controlsVisible)

        if showSources {
            // A click outside closes it.
            Color.black.opacity(0.001).contentShape(Rectangle())
                .onTapGesture { withAnimation(.easeOut(duration: 0.15)) { showSources = false } }
            sourceChooser(p)
                .scaleEffect(controlScale, anchor: .bottomTrailing)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                .padding(.trailing, 24)
                .padding(.bottom, controlsHeight + 8)
                .padding(.top, 90)
                .transition(.opacity.combined(with: .scale(scale: 0.97, anchor: .bottomTrailing)))
        }

        // Up Next (which also stands in for Skip Credits): shown when the credits start,
        // fades after a few seconds, and comes back with the controls when you move.
        VStack {
            Spacer()
            HStack(alignment: .bottom) {
                Spacer()
                upNextCard(p).scaleEffect(controlScale, anchor: .bottomTrailing)
            }
            .padding(.horizontal, 40)
            .padding(.bottom, overlayButtonsLift)
        }
        // Out of the way while the Source chooser is open (they share the corner).
        .opacity((upNextFresh || controlsVisible) && !showSources ? 1 : 0)
        .allowsHitTesting((upNextFresh || controlsVisible) && !showSources)
        .animation(.easeInOut(duration: 0.4), value: upNextFresh)
        .animation(.easeInOut(duration: 0.25), value: controlsVisible)
        .onChange(of: upNextDue) { _, due in
            upNextTask?.cancel()
            guard due else { upNextFresh = false; upNextFrom = nil; return }
            upNextFrom = p.position
            upNextFresh = true
            upNextTask = Task {
                try? await Task.sleep(for: .seconds(8))
                if !Task.isCancelled { upNextFresh = false }
            }
        }

        VStack {
            Spacer()
            seekFlash(p).scaleEffect(controlScale, anchor: .bottom)
        }
        .opacity(seekFlashVisible && !controlsVisible ? 1 : 0)
        .animation(.easeInOut(duration: 0.2), value: seekFlashVisible)
        .allowsHitTesting(false)

        VStack {
            Spacer()
            HStack {
                Spacer()
                skipButton.scaleEffect(controlScale, anchor: .bottomTrailing)
            }
            .padding(.horizontal, 40)
            .padding(.bottom, overlayButtonsLift)
        }
        // Shown for a few seconds when an intro/credits starts, then only with the controls
        // (moving the mouse brings it back).
        .opacity((skipPromptFresh || controlsVisible) && !showSources ? 1 : 0)
        .allowsHitTesting((skipPromptFresh || controlsVisible) && !showSources)
        .animation(.easeInOut(duration: 0.4), value: skipPromptFresh)
        .onChange(of: activeSegment?.id) { _, id in
            skipPromptTask?.cancel()
            guard id != nil else { skipPromptFresh = false; return }
            skipPromptFresh = true
            skipPromptTask = Task {
                try? await Task.sleep(for: .seconds(5))
                if !Task.isCancelled { skipPromptFresh = false }
            }
        }
        .animation(.easeInOut(duration: 0.25), value: controlsVisible)
        .animation(.easeInOut(duration: 0.2), value: activeSegment?.id)
        .animation(.easeInOut(duration: 0.15), value: showSources)

        if dolbyVisionWarning {
            HStack(spacing: 12) {
                Image(systemName: "paintpalette").foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Dolby Vision–only video").font(.system(size: 13, weight: .semibold))
                    Text("This file has no HDR10/SDR layer, so colors may look green or purple on Mac.")
                        .font(.system(size: 12)).foregroundStyle(.white.opacity(0.7))
                }
                if let alt = request.alternatives.first(where: { $0.isPlayable && !$0.isDolbyVisionOnly && !triedURLs.contains($0.url ?? "") }),
                   let p = player {
                    Button("Switch Version") {
                        dolbyVisionWarning = false
                        switchStream(to: alt, player: p)
                    }
                    .buttonStyle(PillButtonStyle(kind: .primary))
                }
                Button { withAnimation { dolbyVisionWarning = false } } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain)
            }
            .padding(14)
            .glass(cornerRadius: 16, tint: .black.opacity(0.45))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .padding(.top, 100)
            .transition(.opacity)
        }

        if let toast {
            Text(toast)
                .font(.system(size: 14, weight: .semibold))
                .padding(.horizontal, 18).padding(.vertical, 10)
                .glass(tint: .black.opacity(0.4))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .padding(.top, 50)
                .transition(.opacity)
                .allowsHitTesting(false)
        }

        if showInfo {
            infoPanel
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .padding(.top, 90)
                .padding(.trailing, 40)
                .transition(.opacity)
        }
    }

    @ViewBuilder
    var topBar: some View {
        if inWindow {
            // "✕ Close" under the traffic lights, the show's name and episode below it,
            // and the info button on the right.
            ZStack(alignment: .top) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 10) {
                        Button { close() } label: {
                            HStack(spacing: 7) {
                                Image(systemName: "xmark").font(.system(size: 13, weight: .semibold))
                                Text("Close").font(.system(size: 13, weight: .medium))
                            }
                            .padding(.horizontal, 8).padding(.vertical, 5)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(request.title).font(.system(size: 22, weight: .bold))
                            subtitleLine(opacity: 0.75)
                        }
                        .padding(.leading, 8)
                        .shadow(color: .black.opacity(0.5), radius: 6)
                    }
                    .scaleEffect(controlScale, anchor: .topLeading)
                    Spacer()
                    circleButton("info.circle", help: "Media info (I)") { withAnimation { showInfo.toggle() } }
                        .padding(.top, 2)
                        .scaleEffect(controlScale, anchor: .topTrailing)
                }
                .padding(.horizontal, 12)
                .padding(.trailing, 8)
                .padding(.top, 38)
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .padding(.bottom, 50)
            .background(LinearGradient(colors: [.black.opacity(0.55), .clear], startPoint: .top, endPoint: .bottom))
        } else {
            HStack(alignment: .center, spacing: 16) {
                HStack(alignment: .center, spacing: 16) {
                    circleButton("chevron.left", help: "Close") { close() }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(request.title).font(.system(size: 20, weight: .bold))
                        subtitleLine(opacity: 0.7)
                    }
                }
                .scaleEffect(controlScale, anchor: .topLeading)
                Spacer()
                circleButton("info.circle", help: "Media info (I)") { withAnimation { showInfo.toggle() } }
                    .scaleEffect(controlScale, anchor: .topTrailing)
            }
            .padding(.horizontal, 40)
            .padding(.top, 44)
            .padding(.bottom, 50)
            .background(LinearGradient(colors: [.black.opacity(0.55), .clear], startPoint: .top, endPoint: .bottom))
        }
    }

    /// Compact floating panel like Infuse's: volume left, transport centred, track menus,
    /// a gear menu and full screen right; timeline with times on either side below.
    func bottomBar(_ p: MPVController) -> some View {
        let skip = app.settings.skipInterval
        return VStack(spacing: 8) {
            ZStack {
                HStack(spacing: 6) {
                    controlIcon(p.muted || p.volume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill", size: 13, help: "Mute (M)") { p.toggleMute() }
                    Slider(value: Binding(get: { p.volume }, set: { p.setVolume($0) }), in: 0...130)
                        .frame(width: 84)
                        .controlSize(.mini)
                        .tint(.white)
                    Spacer()
                }
                HStack(spacing: 20) {
                    controlIcon("gobackward", size: 16, help: "Back \(skip)s (←)") { p.seek(by: -Double(skip)) }
                    controlIcon(p.paused ? "play.fill" : "pause.fill", size: 22, help: "Play/Pause (Space)") { p.togglePause() }
                        .frame(width: 26)
                    controlIcon("goforward", size: 16, help: "Forward \(skip)s (→)") { p.seek(by: Double(skip)) }
                    if let next = nextVideo {
                        controlIcon("forward.end.fill", size: 14, help: "Next episode (N)") { playNext(next) }
                    }
                }
                HStack(spacing: 12) {
                    Spacer()
                    SubtitleMenu(tracks: p.subtitleTracks, selected: p.selectedSubtitle,
                                 select: { p.selectSubtitle($0); rememberSubtitles($0, p) }, setDelay: { p.setSubtitleDelay($0) })
                        .equatable()
                    AudioMenu(tracks: p.audioTracks, selected: p.selectedAudio,
                              select: { p.selectAudio($0); rememberAudio($0, p) }, setDelay: { p.setAudioDelay($0) })
                        .equatable()
                    gearMenu(p).equatable()
                    controlIcon(isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                                size: 13, help: "Full screen (F)") { toggleFullScreen() }
                }
            }
            .frame(height: 26)

            timeline(p)
        }
        .playerPanel(onHover: { pointerOnBar = $0 })
    }

    /// Elapsed | seek bar | remaining.
    func timeline(_ p: MPVController) -> some View {
        HStack(spacing: 10) {
            Text(formatClock(scrubbing ?? p.position))
                .frame(width: 50, alignment: .leading)
            Scrubber(
                position: scrubbing ?? p.position, duration: p.duration, buffered: p.position + p.cacheSeconds,
                segments: segments, preview: preview, previewsEnabled: app.settings.scrubPreviews,
                previewLoading: previewIsStale,
                previewLabel: preview != nil ? previewFrameTime : nil,
                onSeek: { value, done in
                    scrubbing = done ? nil : value
                    // Seek to the same moment the preview was made from, so the click
                    // lands on the scene the preview showed.
                    if done {
                        // Land on the frame the bubble is showing (what you see is where
                        // you go); without one, on the keyframe for that spot.
                        if let frame = previewFrameTime, preview != nil, abs(frame - value) <= snapWindow {
                            p.seekExact(to: frame)
                        } else if let frame = thumbs?.frameTime(value) {
                            p.seekExact(to: frame)
                        } else {
                            p.seek(to: thumbs?.bucketed(value) ?? value)
                        }
                    }
                    poke()
                },
                onHover: { t in hoverPreview(t, player: p) }
            )
            Text("-" + formatClock(max(0, p.duration - (scrubbing ?? p.position))))
                .frame(width: 56, alignment: .trailing)
        }
        .font(.system(size: 11, weight: .medium))
        .monospacedDigit()
        .foregroundStyle(.white.opacity(0.85))
    }

    /// Just the timeline, flashed briefly when skipping with the arrow keys so you can see
    /// where you landed without the whole playbar covering the picture.
    func seekFlash(_ p: MPVController) -> some View {
        timeline(p)
            .allowsHitTesting(false)
            .playerPanel()
    }

    var isFullScreen: Bool { hostWindow?.styleMask.contains(.fullScreen) ?? false }

    // MARK: Panels

    var infoPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Now Playing").font(.system(size: 15, weight: .bold))
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 6) {
                ForEach(info, id: \.0) { row in
                    GridRow {
                        Text(row.0).foregroundStyle(.white.opacity(0.55))
                        Text(row.1).foregroundStyle(.white)
                    }
                }
            }
            .font(.system(size: 12))
            Divider().overlay(Color.white.opacity(0.2))
            Text(stream.headline + "\n" + stream.details)
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.6))
                .lineLimit(8)
        }
        .padding(20)
        .frame(width: 380, alignment: .leading)
        .glass(cornerRadius: 18, tint: .black.opacity(0.35))
    }

    /// At the credits (or the last 45 s): the next episode is up.
    var upNextDue: Bool {
        guard let p = player, nextVideo != nil, !upNextDismissed, p.duration > 120 else { return false }
        return p.duration - p.position < 45 || activeSegment?.kind == .outro
    }

    /// At the credits: Watch credits and Next episode, two buttons in the corner like
    /// Netflix. With autoplay on, Next episode fills up as the episode runs out, which
    /// is when it starts. Hovering it names the episode.
    @ViewBuilder
    func upNextCard(_ p: MPVController) -> some View {
        if let next = nextVideo, upNextDue {
            let words = Self.upNextWords(next)
            HStack(spacing: 10) {
                Button {
                    OverlayCursor.hide() // the button fades away under the pointer
                    withAnimation(.easeOut(duration: 0.25)) { upNextDismissed = true }
                } label: {
                    Text("Watch credits")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(.horizontal, 18)
                        .frame(height: 38)
                        .background(Capsule().fill(.black.opacity(0.45)))
                        .overlay(Capsule().strokeBorder(.white.opacity(0.18)))
                        .contentShape(Capsule())
                }
                .buttonStyle(OverlayButtonStyle())
                .overlayHover { pointerOnBar = $0 }
                Button { playNext(next) } label: {
                    HStack(spacing: 7) {
                        Image(systemName: advancing ? "hourglass" : "play.fill")
                            .font(.system(size: 12, weight: .bold))
                        Text(advancing ? "Loading…" : "Next episode")
                            .font(.system(size: 14, weight: .semibold))
                    }
                    .foregroundStyle(.black)
                    .padding(.horizontal, 20)
                    .frame(height: 38)
                    .background {
                        GeometryReader { g in
                            ZStack(alignment: .leading) {
                                Color.white.opacity(autoplayFill(p) == nil ? 1 : 0.55)
                                if let f = autoplayFill(p) {
                                    // The position only updates every quarter second; gliding
                                    // across each step makes the fill move continuously.
                                    Color.white.frame(width: g.size.width * f)
                                        .animation(.linear(duration: Self.positionStep), value: f)
                                }
                            }
                        }
                    }
                    .clipShape(Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(OverlayButtonStyle())
                .overlayHover { pointerOnBar = $0 }
                .disabled(advancing)
                .help(words.label + ": " + words.title)
            }
            // One picture, so it fades as a whole (each button used to fade on its own,
            // leaving Watch credits' outline behind).
            .compositingGroup()
            .shadow(color: .black.opacity(0.3), radius: 10, y: 2)
            .transition(.opacity)
        }
    }

    /// Skip Intro and Up Next sit at one height whether or not the controls show, so
    /// they only fade, never slide: above the controls, and at least Netflix's height.
    var overlayButtonsLift: Double { max(controlsHeight + 10, Self.upNextLift(height: viewHeight)) }

    /// How often the player reports its position (MPVController skips smaller changes).
    nonisolated static let positionStep: Double = 0.25

    /// Netflix keeps these about an eighth of the way up the picture, not at the edge.
    nonisolated static func upNextLift(height: Double) -> Double { max(40, height * 0.125) }

    /// How far the episode has run from when the buttons appeared to the end, which is
    /// when autoplay takes over. Nil with autoplay off.
    func autoplayFill(_ p: MPVController) -> CGFloat? {
        guard app.settings.autoplayNext, let from = upNextFrom, p.duration > from else { return nil }
        return CGFloat(min(1, max(0, (p.position - from) / (p.duration - from))))
    }

    /// What Next episode is, for its hover text. The season and episode go with the
    /// label; with no episode name, they become the title instead.
    nonisolated static func upNextWords(_ v: Video) -> (label: String, title: String) {
        let number: String? = switch (v.season, v.episode) {
        case let (s?, e?) where s > 0: "S\(s) · E\(e)"
        case let (_, e?): "E\(e)"
        default: nil
        }
        let name = v.title.trimmingCharacters(in: .whitespaces)
        let generic = name.isEmpty || name.range(of: #"^(episode|ep\.?)\s*\d+$"#, options: [.regularExpression, .caseInsensitive]) != nil
        if !generic { return (["Next episode", number].compactMap { $0 }.joined(separator: " · "), name) }
        let title: String = switch (v.season, v.episode) {
        case let (s?, e?) where s > 0: "Season \(s), Episode \(e)"
        case let (_, e?): "Episode \(e)"
        default: name.isEmpty ? "Next episode" : name
        }
        return ("Next episode", title)
    }

    /// Shown over the last frame, darkened from the left so the words read and the
    /// picture stays where you left it.
    func problemScreen(_ problem: PlaybackProblem) -> some View {
        ZStack(alignment: .leading) {
            LinearGradient(colors: [.black.opacity(0.86), .black.opacity(0.4)], startPoint: .leading, endPoint: .trailing)
                .contentShape(Rectangle())
                .onTapGesture { poke() } // a click here doesn't reach the pause layer underneath
            VStack(alignment: .leading, spacing: 10) {
                Text(problem.title)
                    .font(.system(size: 34, weight: .bold))
                    .fixedSize(horizontal: false, vertical: true)
                Text(problem.detail)
                    .font(.system(size: 16))
                    .foregroundStyle(.white.opacity(0.72))
                    .fixedSize(horizontal: false, vertical: true)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { problemButtons(problem) }
                    VStack(alignment: .leading, spacing: 10) { problemButtons(problem) }
                }
                .padding(.top, 18)
            }
            .frame(maxWidth: 520, alignment: .leading)
            .padding(.horizontal, Theme.gutter)
        }
    }

    @ViewBuilder
    private func problemButtons(_ problem: PlaybackProblem) -> some View {
        if problem.canRetry, let p = player {
            Button { cutoff = nil; switchStream(to: stream, player: p) } label: {
                Label("Try again", systemImage: "arrow.clockwise")
            }
            .buttonStyle(PillButtonStyle(kind: .primary))
            .keyboardShortcut(.defaultAction)
        }
        if let alt = nextUntriedStream, let p = player {
            Button("Try another source") { switchStream(to: alt, player: p) }
                .buttonStyle(PillButtonStyle())
        }
        Button("Close") { close() }.buttonStyle(PillButtonStyle())
    }

    /// The sources, as in the stream picker: the one playing marked, ones that didn't work
    /// outlined in red with why. Picking one switches to it.
    func sourceChooser(_ p: MPVController) -> some View {
        let sources = request.alternatives.filter(\.isPlayable)
        let rows = VStack(spacing: 8) {
            ForEach(sources.indices, id: \.self) { i in
                let s = sources[i]
                StreamRow(stream: s, failure: app.streamFailure(s), headlineWidth: 92, current: s.url == stream.url) {
                    withAnimation(.easeOut(duration: 0.15)) { showSources = false }
                    if s.url != stream.url { switchStream(to: s, player: p) }
                }
            }
        }
        .padding(.horizontal, 10).padding(.bottom, 10)
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Source").font(.system(size: 15, weight: .semibold))
                Spacer()
                Button { withAnimation(.easeOut(duration: 0.15)) { showSources = false } } label: {
                    Image(systemName: "xmark").font(.system(size: 11, weight: .bold))
                        .frame(width: 24, height: 24)
                        .background(.white.opacity(0.12), in: Circle())
                }
                .buttonStyle(.plain)
                .help("Close (Esc)")
            }
            .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 10)
            ViewThatFits(in: .vertical) {
                rows
                // A long list opens on the one playing.
                ScrollViewReader { proxy in
                    ScrollView { rows }
                        .onAppear {
                            if let i = sources.firstIndex(where: { $0.url == stream.url }) {
                                proxy.scrollTo(i, anchor: .center)
                            }
                        }
                }
            }
        }
        .frame(width: 470)
        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .glass(cornerRadius: 16)
        .foregroundStyle(.white)
    }

    func gearMenu(_ p: MPVController) -> GearMenu {
        GearMenu(speed: p.speed, sources: request.alternatives.filter(\.isPlayable), current: stream,
                 failed: Set(request.alternatives.compactMap { app.streamFailure($0) == nil ? nil : $0.id }),
                 showInfo: showInfo, setSpeed: { p.setSpeed($0) },
                 switchTo: { switchStream(to: $0, player: p) },
                 toggleInfo: { withAnimation { showInfo.toggle() } },
                 openSources: { withAnimation(.easeOut(duration: 0.15)) { showSources = true } })
    }

    func circleButton(_ icon: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .bold))
                .frame(width: 40, height: 40)
                .glass()
        }
        .buttonStyle(.plain)
        .help(help)
    }

    func controlIcon(_ icon: String, size: CGFloat = 19, help: String, action: @escaping () -> Void) -> some View {
        Button(action: { action(); poke() }) {
            Image(systemName: icon)
                .font(.system(size: size, weight: .semibold))
                .frame(minWidth: 28, minHeight: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    /// The year (or episode) with the quality tags beside it on the same line.
    func subtitleLine(opacity: Double) -> some View {
        HStack(spacing: 8) {
            if let s = request.subtitle, !s.isEmpty {
                Text(s).font(.system(size: 13)).foregroundStyle(.white.opacity(opacity)).lineLimit(1)
            }
            ForEach(qualityTags, id: \.self) { tag in
                // Soft filled chips (no outline), like the badges on a store page.
                Text(tag)
                    .font(.system(size: 10.5, weight: .bold))
                    .kerning(0.2)
                    .foregroundStyle(.white.opacity(0.92))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .fixedSize()
            }
        }
        .animation(.easeOut(duration: 0.2), value: qualityTags)
    }

    @ViewBuilder
    var skipButton: some View {
        if let seg = activeSegment, let p = player {
            if seg.kind == .outro, nextVideo != nil {
                // The Up Next card covers the credits (Play Next skips them).
                EmptyView()
            } else {
                Button { OverlayCursor.hide(); skip(seg, player: p) } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "forward.fill").font(.system(size: 12, weight: .bold))
                        Text(seg.buttonTitle).font(.system(size: 14, weight: .semibold))
                    }
                    .foregroundStyle(.black)
                    .padding(.horizontal, 20)
                    .frame(height: 38)
                    .background(Capsule().fill(.white))
                    .contentShape(Capsule())
                }
                .buttonStyle(OverlayButtonStyle())
                .overlayHover { pointerOnBar = $0 }
                .compositingGroup()
                .shadow(color: .black.opacity(0.3), radius: 10, y: 2)
                .help("Times from \(seg.source)")
                .transition(.opacity)
            }
        }
    }
}

/// The player's overlay buttons (Skip Intro, Watch credits, Next episode): a little
/// larger and brighter under the pointer, and smaller while pressed.
struct OverlayButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

private struct OverlayHover: ViewModifier {
    let changed: (Bool) -> Void
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .brightness(hovering ? 0.12 : 0)
            .scaleEffect(hovering ? 1.05 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.8), value: hovering)
            .onHover { inside in
                guard inside != hovering else { return }
                hovering = inside
                inside ? OverlayCursor.show() : OverlayCursor.hide()
                changed(inside)
            }
            // Gone while under the pointer (pressed, or the segment ended): put the cursor back.
            .onDisappear { if hovering { hovering = false; OverlayCursor.hide(); changed(false) } }
    }
}

/// The hand over an overlay button. Showing and hiding are idempotent, so a button can
/// put the arrow back the moment it's pressed and its own disappearing later is harmless.
@MainActor
enum OverlayCursor {
    private static var shown = false
    static func show() { guard !shown else { return }; shown = true; NSCursor.pointingHand.push() }
    static func hide() { guard shown else { return }; shown = false; NSCursor.pop() }
}

extension View {
    /// Hover feedback for an overlay button: grows, brightens, and shows the hand.
    /// `changed` hears it too (to keep the button up while the pointer is on it).
    func overlayHover(_ changed: @escaping (Bool) -> Void = { _ in }) -> some View {
        modifier(OverlayHover(changed: changed))
    }
}

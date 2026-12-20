import AppKit
import SwiftUI

/// How long until an episode airs, in the words the end screen uses: "in 3 days",
/// "tomorrow", "in 5 hours". Date-only air dates (midnight UTC) count whole days on the
/// calendar day they name, and never show a time.
struct AirCountdown: Equatable {
    /// The line above: "Next episode in" (before a number) or "Next episode".
    var lead: String
    /// The big number, if there is one ("3").
    var number: String?
    /// After the number, or the big word on its own ("days", "Tomorrow").
    var unit: String

    nonisolated static func until(_ date: Date, now: Date = .now, calendar: Calendar = .current) -> AirCountdown {
        let dateOnly = CalendarView.isDateOnly(date)
        let day = calendar.startOfDay(for: CalendarView.airDay(date, calendar: calendar))
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: day).day ?? 0
        if !dateOnly {
            let seconds = date.timeIntervalSince(now)
            if seconds < 3600 {
                let minutes = max(1, Int((seconds / 60).rounded(.up)))
                return AirCountdown(lead: "Next episode in", number: "\(minutes)", unit: minutes == 1 ? "minute" : "minutes")
            }
            // Later today, or overnight: hours read better than "tomorrow" at 1 AM.
            if days == 0 || seconds < 12 * 3600 {
                let hours = Int((seconds / 3600).rounded(.up))
                return AirCountdown(lead: "Next episode in", number: "\(hours)", unit: hours == 1 ? "hour" : "hours")
            }
        }
        switch days {
        case ...0: return AirCountdown(lead: "Next episode", number: nil, unit: "Today")
        case 1: return AirCountdown(lead: "Next episode", number: nil, unit: "Tomorrow")
        default: return AirCountdown(lead: "Next episode in", number: "\(days)", unit: "days")
        }
    }

    /// "Sunday, December 14 at 9:00 AM", or without the time for a date-only air date.
    nonisolated static func when(_ date: Date, calendar: Calendar = .current) -> String {
        let f = DateFormatter()
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.setLocalizedDateFormatFromTemplate("EEEEMMMMd")
        if CalendarView.isDateOnly(date) { return f.string(from: CalendarView.airDay(date, calendar: calendar)) }
        let t = DateFormatter()
        t.calendar = calendar
        t.timeZone = calendar.timeZone
        t.timeStyle = .short
        return f.string(from: date) + " at " + t.string(from: date)
    }

    /// "S3 · E12 · The Banquet"; a generic name ("Episode 12") is left off.
    nonisolated static func episodeLine(_ v: Video) -> String {
        let number: String? = switch (v.season, v.episode) {
        case let (s?, e?) where s > 0: "S\(s) · E\(e)"
        case let (_, e?): "Episode \(e)"
        default: nil
        }
        let name = v.title.trimmingCharacters(in: .whitespaces)
        let generic = name.isEmpty || name.range(of: #"^(episode|ep\.?)\s*\d+$"#, options: [.regularExpression, .caseInsensitive]) != nil
        return ([number] + [generic ? nil : name]).compactMap { $0 }.joined(separator: " · ")
    }
}

/// The light that swings along a thin line while something loads (the connecting
/// screen's, and the Coming up screen's). macOS moves it, not the app: it keeps swinging
/// while the app is busy opening the player or drawing the first frame. Every copy keeps
/// the same time, so the player's start cover carries on exactly where the loading screen was.
struct SwingLine: View {
    var width: CGFloat = 132
    var light: CGFloat = 48

    var body: some View {
        SwingLineLayer(light: light).frame(width: width, height: 2)
    }
}

private struct SwingLineLayer: NSViewRepresentable {
    var light: CGFloat

    func makeNSView(context: Context) -> SwingLineView { SwingLineView() }
    func updateNSView(_ view: SwingLineView, context: Context) { view.light = light }
}

final class SwingLineView: NSView {
    var light: CGFloat = 48 { didSet { if light != oldValue { needsLayout = true } } }

    private let track = CALayer()
    private let glow = CAGradientLayer()
    private let ends = CAGradientLayer()
    /// When every light's first swing began.
    private static let epoch = CACurrentMediaTime()
    /// Where the light is along the line, 60 times over one swing there and back.
    private static let stops: [Double] = (0...60).map { ConnectingView.swing(at: Double($0) / 60 * ConnectingView.swingPeriod) }

    override init(frame: NSRect) {
        super.init(frame: frame)
        let root = CALayer()
        layer = root
        wantsLayer = true
        track.backgroundColor = NSColor.white.withAlphaComponent(0.10).cgColor
        glow.colors = [0, 0.8, 0].map { NSColor.white.withAlphaComponent($0).cgColor }
        glow.startPoint = CGPoint(x: 0, y: 0.5)
        glow.endPoint = CGPoint(x: 1, y: 0.5)
        // The line fades out at both ends, so the light dims softly as it turns there.
        ends.colors = [0, 1, 1, 0].map { NSColor.black.withAlphaComponent($0).cgColor }
        ends.locations = [0, 0.18, 0.82, 1]
        ends.startPoint = CGPoint(x: 0, y: 0.5)
        ends.endPoint = CGPoint(x: 1, y: 0.5)
        root.addSublayer(track)
        root.addSublayer(glow)
        root.mask = ends
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { needsLayout = true } // an animation is dropped when its view leaves a window
    }

    override func layout() {
        super.layout()
        guard let layer, window != nil, bounds.width > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        track.frame = bounds
        ends.frame = bounds
        glow.bounds = CGRect(x: 0, y: 0, width: light, height: bounds.height)
        glow.position = CGPoint(x: 0, y: bounds.midY)
        let swing = CAKeyframeAnimation(keyPath: "position.x")
        swing.values = Self.stops.map { $0 * bounds.width }
        swing.calculationMode = .linear
        swing.duration = ConnectingView.swingPeriod
        swing.repeatCount = .infinity
        swing.isRemovedOnCompletion = false
        swing.beginTime = layer.convertTime(Self.epoch, from: nil)
        glow.add(swing, forKey: "swing")
        CATransaction.commit()
    }

    /// Where the light is now (for checking that copies agree), from 0 to 1.
    var lightPosition: Double? {
        guard bounds.width > 0, let x = glow.presentation()?.position.x else { return nil }
        return x / bounds.width
    }
}

/// The show's logo, or its name when there's no logo.
private struct ShowTitle: View {
    let meta: Meta
    var width: CGFloat

    var body: some View {
        if meta.logo != nil {
            RemoteImage(url: meta.logo, contentMode: .fit, alignment: .bottomLeading, maxPixel: 900, showsEmpty: false)
                .frame(maxWidth: width, maxHeight: width * 0.4, alignment: .bottomLeading)
        } else {
            Text(meta.name).font(.system(size: 44, weight: .heavy)).lineLimit(2)
                .frame(maxWidth: width * 1.6, alignment: .leading)
        }
    }
}

/// At the end of the last episode that's out, when the next one has an air date: when
/// it's coming, then the player closes by itself. Any key or click closes it sooner.
struct CaughtUpScreen: View {
    let meta: Meta
    let next: Video
    let secondsLeft: Int
    /// The calendar covers the air day (it only looks a few weeks ahead).
    let canOpenCalendar: Bool
    var onBackToShow: () -> Void
    var onCalendar: () -> Void
    var onClose: () -> Void

    var body: some View {
        let airs = next.released ?? .now
        let countdown = AirCountdown.until(airs)
        GeometryReader { geo in
            let compact = geo.size.width < 900
            // A short window (a wide film's shape): tighter spacing and a smaller countdown.
            let short = geo.size.height < 620
            ZStack {
                RemoteImage(url: meta.background ?? next.thumbnail ?? meta.poster, maxPixel: 1600, showsEmpty: false)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .blur(radius: 40).scaleEffect(1.1)
                    .overlay(Color.black.opacity(0.55))
                    .clipped()
                LinearGradient(colors: [.black.opacity(0.85), .clear], startPoint: .leading, endPoint: .trailing)
                // A click anywhere else closes it.
                Color.clear.contentShape(Rectangle()).onTapGesture(perform: onClose)

                HStack(alignment: .center, spacing: 60) {
                    VStack(alignment: .leading, spacing: short ? 12 : 22) {
                        Text("YOU'RE ALL CAUGHT UP")
                            .font(.system(size: 13, weight: .bold)).kerning(1.6)
                            .foregroundStyle(Theme.accent)
                        ShowTitle(meta: meta, width: short ? 200 : compact ? 260 : 360)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(countdown.lead)
                                .font(.system(size: 20, weight: .medium)).foregroundStyle(.white.opacity(0.7))
                            HStack(alignment: .firstTextBaseline, spacing: 12) {
                                if let n = countdown.number {
                                    Text(n).font(.system(size: short ? 56 : compact ? 72 : 96, weight: .bold, design: .rounded))
                                }
                                Text(countdown.unit)
                                    .font(.system(size: countdown.number == nil ? (short ? 44 : compact ? 56 : 72) : (short ? 26 : compact ? 32 : 40),
                                                  weight: .bold, design: .rounded))
                            }
                            .foregroundStyle(.white)
                            .monospacedDigit()
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text(AirCountdown.episodeLine(next))
                                .font(.system(size: 18, weight: .semibold)).foregroundStyle(.white)
                            Text(AirCountdown.when(airs))
                                .font(.system(size: 16)).foregroundStyle(.white.opacity(0.6))
                        }
                        HStack(spacing: 12) {
                            pill("Back to show", icon: "chevron.left", white: true, action: onBackToShow)
                            if canOpenCalendar {
                                pill("Open calendar", icon: "calendar", white: false, action: onCalendar)
                            }
                        }
                        .padding(.top, short ? 4 : 10)
                        Text("Closing in \(secondsLeft)s")
                            .font(.system(size: 13)).foregroundStyle(.white.opacity(0.45))
                            .monospacedDigit()
                            .contentTransition(.numericText(countsDown: true))
                            .animation(.default, value: secondsLeft)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if !compact { card(airs) }
                }
                .padding(.horizontal, compact ? 50 : 90)
                // Clear of the title bar (traffic lights) in a window.
                .padding(.top, short ? 28 : 0)
            }
        }
        .foregroundStyle(.white)
    }

    /// The episode, dimmed: it isn't out yet.
    private func card(_ airs: Date) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ZStack(alignment: .bottomLeading) {
                // An unaired episode's still usually doesn't exist yet: the show's art then.
                RemoteImage(url: next.thumbnail ?? meta.background, maxPixel: 900,
                            fallbackURL: meta.background ?? meta.poster)
                    .frame(width: 420, height: 236).clipped()
                    .saturation(0.6).overlay(Color.black.opacity(0.35))
                HStack(spacing: 6) {
                    Image(systemName: "clock")
                    Text(airs.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()))
                }
                .font(.system(size: 14, weight: .semibold))
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(.black.opacity(0.6), in: Capsule())
                .padding(14)
            }
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.white.opacity(0.15)))
            .shadow(color: .black.opacity(0.5), radius: 30, y: 10)
            Text("UP NEXT").font(.system(size: 13, weight: .bold)).kerning(1.2)
                .foregroundStyle(.white.opacity(0.5))
        }
        .allowsHitTesting(false)
    }

    private func pill(_ title: String, icon: String, white: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) { Image(systemName: icon); Text(title) }
                .font(.system(size: 16, weight: .semibold))
                .padding(.horizontal, 22).frame(height: 44)
                .foregroundStyle(white ? .black : .white)
                .background(white ? AnyShapeStyle(.white) : AnyShapeStyle(.white.opacity(0.16)), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(OverlayButtonStyle())
        .overlayHover { _ in }
    }
}

/// How much bigger than designed (for a laptop) full-screen layouts draw on a big screen:
/// up to half again as big, by whichever of width and height has less room to spare, so
/// a wide but short window doesn't get oversized controls.
enum ScreenScale {
    nonisolated static func factor(width: Double, height: Double) -> Double {
        min(1.5, max(1, min(width / 1500, height / 940)))
    }
}

/// The loading screen's look: the title over its artwork, what's loading, and a footer.
/// Shared by the loading screen and the player's cover until its first frame shows.
struct LoadingBackdrop<Footer: View>: View {
    let meta: Meta
    let video: Video?
    let eyebrow: String
    /// Room kept clear at the bottom (the player's controls, when they're over it).
    var bottomInset: CGFloat = 0
    /// Room kept clear on the right (a list of streams over it).
    var trailingInset: CGFloat = 0
    var eyebrowColor: Color = Theme.accent
    /// The footer, given how much bigger than usual to draw (see `ScreenScale`).
    @ViewBuilder var footer: (CGFloat) -> Footer

    var body: some View {
        GeometryReader { geo in
            // A short window (a wide film's shape, or a small one): the title and what's
            // loading only, smaller, so nothing runs into the controls.
            let short = geo.size.height - bottomInset < 460
            let narrow = geo.size.width < 900
            let k = ScreenScale.factor(width: geo.size.width, height: geo.size.height)
            ZStack {
                Color.black
                RemoteImage(url: meta.background ?? video?.thumbnail ?? meta.poster,
                            maxPixel: 2600, showsEmpty: false)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
                    .overlay(Color.black.opacity(0.45))
                LinearGradient(colors: [.black.opacity(0.9), .black.opacity(0.3), .clear],
                               startPoint: .bottom, endPoint: .center)
                // Clicks stop here, not on the player underneath.
                Color.clear.contentShape(Rectangle())

                VStack(alignment: .leading, spacing: 0) {
                    Spacer()
                    Text(eyebrow)
                        .font(.system(size: 13 * k, weight: .bold)).kerning(1.6 * k)
                        .foregroundStyle(eyebrowColor)
                    ShowTitle(meta: meta, width: (short ? 180 : narrow ? 220 : 300) * k)
                        .padding(.top, (short ? 10 : 14) * k)
                    if let v = video {
                        Text(AirCountdown.episodeLine(v))
                            .font(.system(size: (short ? 18 : 24) * k, weight: .bold))
                            .lineLimit(1)
                            .padding(.top, (short ? 12 : 22) * k)
                        if !short, let overview = v.overview, !overview.isEmpty {
                            Text(overview)
                                .font(.system(size: 16 * k)).foregroundStyle(.white.opacity(0.7))
                                .lineLimit(2)
                                .frame(maxWidth: 620 * k, alignment: .leading)
                                .padding(.top, 8 * k)
                        }
                    } else if !short, let about = meta.description, !about.isEmpty {
                        Text(about)
                            .font(.system(size: 16 * k)).foregroundStyle(.white.opacity(0.7))
                            .lineLimit(2)
                            .frame(maxWidth: 620 * k, alignment: .leading)
                            .padding(.top, 22 * k)
                    }
                    footer(k).padding(.top, (short ? 18 : 34) * k)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, (narrow ? 50 : 90) * k)
                .padding(.trailing, trailingInset)
                .padding(.bottom, bottomInset + (short ? 24 : geo.size.height < 600 ? 40 : 80))
            }
        }
        .foregroundStyle(.white)
    }
}

/// Over the player until the first frame shows: the loading screen's artwork carries on
/// (no spinner on black) while the file opens and buffers.
struct PlayerStartCover: View {
    let meta: Meta
    let video: Video?
    let eyebrow: String
    var bottomInset: CGFloat = 0

    var body: some View {
        LoadingBackdrop(meta: meta, video: video, eyebrow: eyebrow, bottomInset: bottomInset) { k in
            HStack(spacing: 16 * k) {
                SwingLine(width: 220 * k, light: 80 * k)
                Text("Starting playback…")
                    .font(.system(size: 14 * k, weight: .medium)).foregroundStyle(.white.opacity(0.6))
                // As tall as the loading screen's row, so nothing moves when this takes over.
                Button("Cancel") {}.buttonStyle(PillButtonStyle()).hidden()
            }
        }
        .allowsHitTesting(false)
    }
}

/// While something loads to play: what it is, over its artwork. "Coming up" between
/// episodes (autoplay or Next episode), "Starting" or "Resuming" otherwise. A failure
/// shows here too, with what was tried.
struct ComingUpScreen: View {
    let status: PlayStatus
    @Environment(AppState.self) private var app
    @State private var escapeMonitor: Any?

    /// A failure with streams to choose from: they're listed on the right, to pick another.
    private var showsStreams: Bool { status.phase == .failed && status.streams.contains(where: \.isPlayable) }

    var body: some View {
        GeometryReader { geo in
            let listWidth = min(560, max(360, geo.size.width * 0.42))
            LoadingBackdrop(meta: status.meta, video: status.video,
                            eyebrow: showsStreams ? "COULDN'T START" : eyebrow,
                            // As high as on the player's start cover, which comes next.
                            bottomInset: showsStreams ? 0 : PlayerView.controlsCover
                                * ScreenScale.factor(width: geo.size.width, height: geo.size.height),
                            trailingInset: showsStreams ? listWidth : 0,
                            eyebrowColor: showsStreams ? Self.failureOrange : Theme.accent) { k in footer(k) }
                // "✕ Close" under the window buttons, as in the player.
                .overlay(alignment: .topLeading) {
                    if showsStreams {
                        Button { app.cancelPlay() } label: {
                            HStack(spacing: 7) {
                                Image(systemName: "xmark").font(.system(size: 13, weight: .semibold))
                                Text("Close").font(.system(size: 13, weight: .medium))
                            }
                            .padding(.horizontal, 8).padding(.vertical, 5)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Close (Esc)")
                        .keyboardShortcut(.cancelAction)
                        .shadow(color: .black.opacity(0.5), radius: 6)
                        .padding(.leading, 12).padding(.top, 38)
                    }
                }
                .overlay(alignment: .trailing) {
                    if showsStreams {
                        streamList
                            .frame(width: listWidth - 40)
                            .padding(.vertical, 40)
                            .padding(.trailing, 32)
                            .transition(.opacity)
                    }
                }
        }
        .foregroundStyle(.white)
        // Escape leaves, as Cancel (or Dismiss) does. Caught ahead of the player, whose own
        // Escape would close it or leave full screen instead.
        .onAppear {
            escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                guard event.keyCode == 53 else { return event }
                app.cancelPlay()
                return nil
            }
        }
        .onDisappear {
            if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
            escapeMonitor = nil
        }
    }

    private var streamList: some View {
        // Only ones that can play here; by position, since an addon's error entries can
        // share an id. A short list takes only the room it needs; a long one scrolls.
        let playable = status.streams.filter(\.isPlayable)
        let rows = VStack(spacing: 8) {
            ForEach(playable.indices, id: \.self) { i in
                StreamRow(stream: playable[i], failure: app.streamFailure(playable[i]), headlineWidth: 112) { choose(playable[i]) }
            }
        }
        .padding(.horizontal, 12).padding(.bottom, 12)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 17)).foregroundStyle(Self.failureOrange)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 4) {
                    Text(status.message).font(.system(size: 19, weight: .bold))
                    if let d = status.detail {
                        Text(d).font(.system(size: 13)).foregroundStyle(.white.opacity(0.65)).lineLimit(2)
                    }
                }
                Spacer(minLength: 8)
            }
            .padding(.horizontal, 18).padding(.top, 18).padding(.bottom, 16)
            Rectangle().fill(.white.opacity(0.1)).frame(height: 1).padding(.horizontal, 18)
            Text("CHOOSE ANOTHER")
                .font(.system(size: 11, weight: .bold)).kerning(1.2)
                .foregroundStyle(.white.opacity(0.5))
                .padding(.horizontal, 18).padding(.top, 14).padding(.bottom, 10)
            ViewThatFits(in: .vertical) {
                rows
                ScrollView { rows }
            }
        }
        .background(.black.opacity(0.5), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .glass(cornerRadius: 18)
    }

    private func choose(_ s: StreamItem) {
        guard s.isPlayable else { return }
        app.requestPlay(meta: status.meta, video: status.video, stream: s, alternatives: status.streams)
    }

    static let failureOrange = Color(red: 1, green: 0.62, blue: 0.25)

    /// What went wrong, in type that reads from across the room, with what was tried.
    private func failureMessage(_ k: CGFloat) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12 * k) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 22 * k))
                .foregroundStyle(.orange)
                .frame(width: 26 * k)
            VStack(alignment: .leading, spacing: 6 * k) {
                Text(status.message).font(.system(size: 26 * k, weight: .bold))
                if let d = status.detail {
                    Text(d).font(.system(size: 16 * k)).foregroundStyle(.white.opacity(0.7)).lineLimit(2)
                }
                ForEach(status.failures.prefix(4), id: \.self) { f in
                    Text("• " + f).font(.system(size: 12 * k)).foregroundStyle(.white.opacity(0.45)).lineLimit(1)
                }
            }
        }
    }

    private var eyebrow: String {
        if status.comingUp { return "COMING UP" }
        let resumeAt = app.watch.resumePosition(metaId: status.meta.id, videoId: status.videoId) ?? 0
        return resumeAt > 0 ? "RESUMING" : "STARTING"
    }

    @ViewBuilder
    private func footer(_ k: CGFloat) -> some View {
        if status.phase == .failed && showsStreams {
            // The panel on the right says what went wrong and how to go on.
            EmptyView()
        } else if status.phase == .failed {
            HStack(alignment: .top, spacing: 16) {
                failureMessage(k)
                Spacer()
                Button("Choose Stream…") {
                    let target = PickerTarget(meta: status.meta, video: status.video)
                    app.cancelPlay()
                    app.picker = target
                }
                .buttonStyle(PillButtonStyle(kind: .primary))
                Button("Dismiss") { app.cancelPlay() }
                    .buttonStyle(PillButtonStyle())
                    .keyboardShortcut(.cancelAction)
            }
        } else {
            HStack(spacing: 16 * k) {
                SwingLine(width: 220 * k, light: 80 * k)
                Text(status.message)
                    .font(.system(size: 14 * k, weight: .medium)).foregroundStyle(.white.opacity(0.6))
                    .lineLimit(1)
                Spacer()
                Button("Cancel") { app.cancelPlay() }
                    .buttonStyle(PillButtonStyle())
                    .keyboardShortcut(.cancelAction)
            }
        }
    }
}

extension AnyTransition {
    /// The loading screen between episodes fades in only after a moment: when the next
    /// episode was got ready ahead of time it starts before then, and the screen never
    /// flashes up. Other plays show it at once, since there's nothing else on screen yet.
    static func loading(_ status: PlayStatus) -> AnyTransition {
        status.comingUp ? comingUp : .opacity
    }

    static var comingUp: AnyTransition {
        .asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.3).delay(0.6)), removal: .opacity)
    }
}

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
/// screen's, and the Coming up screen's).
struct SwingLine: View {
    var width: CGFloat = 132
    var light: CGFloat = 48

    var body: some View {
        TimelineView(.animation) { context in
            let center = ConnectingView.swing(at: context.date.timeIntervalSinceReferenceDate)
            ZStack(alignment: .leading) {
                Rectangle().fill(.white.opacity(0.10))
                Rectangle()
                    .fill(LinearGradient(colors: [.white.opacity(0), .white.opacity(0.8), .white.opacity(0)],
                                         startPoint: .leading, endPoint: .trailing))
                    .frame(width: light)
                    .offset(x: center * width - light / 2)
            }
            .frame(width: width, height: 2)
            // The line fades out at both ends, so the light dims softly as it turns there.
            .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.18),
                                         .init(color: .black, location: 0.82), .init(color: .clear, location: 1)],
                                 startPoint: .leading, endPoint: .trailing))
        }
        .frame(width: width, height: 2)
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
                    VStack(alignment: .leading, spacing: 22) {
                        Text("YOU'RE ALL CAUGHT UP")
                            .font(.system(size: 13, weight: .bold)).kerning(1.6)
                            .foregroundStyle(Theme.accent)
                        ShowTitle(meta: meta, width: compact ? 260 : 360)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(countdown.lead)
                                .font(.system(size: 20, weight: .medium)).foregroundStyle(.white.opacity(0.7))
                            HStack(alignment: .firstTextBaseline, spacing: 12) {
                                if let n = countdown.number {
                                    Text(n).font(.system(size: compact ? 72 : 96, weight: .bold, design: .rounded))
                                }
                                Text(countdown.unit)
                                    .font(.system(size: countdown.number == nil ? (compact ? 56 : 72) : (compact ? 32 : 40),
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
                        .padding(.top, 10)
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

/// While the next episode loads (autoplay or Next episode): what's coming, over its
/// artwork, in place of the small status card. A failure shows here too.
struct ComingUpScreen: View {
    let status: PlayStatus
    @Environment(AppState.self) private var app

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black
                RemoteImage(url: status.meta.background ?? status.video?.thumbnail ?? status.meta.poster,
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
                    Text("COMING UP")
                        .font(.system(size: 13, weight: .bold)).kerning(1.6)
                        .foregroundStyle(Theme.accent)
                    ShowTitle(meta: status.meta, width: geo.size.width < 900 ? 220 : 300)
                        .padding(.top, 14)
                    if let v = status.video {
                        Text(AirCountdown.episodeLine(v))
                            .font(.system(size: 24, weight: .bold))
                            .padding(.top, 22)
                        if let overview = v.overview, !overview.isEmpty {
                            Text(overview)
                                .font(.system(size: 16)).foregroundStyle(.white.opacity(0.7))
                                .lineLimit(2)
                                .frame(maxWidth: 620, alignment: .leading)
                                .padding(.top, 8)
                        }
                    }
                    footer.padding(.top, 34)
                }
                .padding(.horizontal, geo.size.width < 900 ? 50 : 90)
                .padding(.bottom, geo.size.height < 600 ? 40 : 80)
            }
        }
        .foregroundStyle(.white)
    }

    @ViewBuilder
    private var footer: some View {
        if status.phase == .failed {
            HStack(alignment: .top, spacing: 16) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 3) {
                    Text(status.message).font(.system(size: 15, weight: .semibold))
                    if let d = status.detail {
                        Text(d).font(.system(size: 13)).foregroundStyle(.white.opacity(0.6)).lineLimit(2)
                    }
                }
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
            HStack(spacing: 16) {
                SwingLine(width: 220, light: 80)
                Text(status.message)
                    .font(.system(size: 14, weight: .medium)).foregroundStyle(.white.opacity(0.6))
                    .lineLimit(1)
                Spacer()
                Button("Cancel") { app.cancelPlay() }
                    .buttonStyle(PillButtonStyle())
                    .keyboardShortcut(.cancelAction)
            }
        }
    }
}

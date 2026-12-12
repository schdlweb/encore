import SwiftUI

/// Episodes airing from the shows you watch, saved, or watched, as day columns from last
/// week to five weeks out: a week fits the window, and it scrolls sideways (trackpad,
/// shift-scroll, or the arrows a week at a time), snapping to days. Opens on this week.
/// Opened from the Upcoming row's heading on Home.
struct CalendarView: View {
    @Environment(AppState.self) private var app
    /// The first day showing at the left (scrolling moves it; the arrows set it).
    @State private var leadingDay: Date?
    private static let columnSpacing: CGFloat = 12

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                header
                if !app.calendarLoaded {
                    ProgressView().controlSize(.small)
                        .frame(maxWidth: .infinity, minHeight: 240)
                } else if app.calendar.isEmpty {
                    empty
                } else {
                    days
                }
            }
            .padding(.top, 90)
            .padding(.bottom, 60)
        }
        .task { await app.loadUpcoming() }
        .onAppear {
            // Opened for a day (from the player's end screen): that day's week.
            if let day = app.calendarDay {
                app.calendarDay = nil
                leadingDay = Self.weekStart(of: day)
            } else if leadingDay == nil {
                leadingDay = Self.thisWeek
            }
        }
    }

    private var days: some View {
        GeometryReader { geo in
            let column = max(150, (geo.size.width - Theme.gutter * 2 - Self.columnSpacing * 6) / 7)
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: Self.columnSpacing) {
                    ForEach(Self.allDays, id: \.self) { day in
                        CalendarDay(day: day, episodes: episodes(on: day))
                            .frame(width: column)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollIndicators(.hidden)
            .contentMargins(.horizontal, Theme.gutter, for: .scrollContent)
            .scrollTargetBehavior(.viewAligned)
            .scrollPosition(id: $leadingDay, anchor: .leading)
        }
        .frame(minHeight: 560)
    }

    /// Every day the calendar was looked up for.
    static var allDays: [Date] {
        let cal = Calendar.current
        let window = AppState.calendarWindow(now: .now)
        let count = cal.dateComponents([.day], from: window.lowerBound, to: window.upperBound).day ?? 0
        return (0..<count).compactMap { cal.date(byAdding: .day, value: $0, to: window.lowerBound) }
    }

    static var thisWeek: Date { weekStart(of: .now) }

    /// The first day of the calendar's week holding `day`, within the days it shows.
    static func weekStart(of day: Date) -> Date {
        let cal = Calendar.current
        let start = cal.dateInterval(of: .weekOfYear, for: airDay(day))?.start ?? cal.startOfDay(for: day)
        guard let first = allDays.first, let last = allDays.last else { return start }
        return min(max(start, first), last)
    }

    /// Weeks from this one to the week showing.
    private var week: Int {
        let cal = Calendar.current
        let start = cal.dateInterval(of: .weekOfYear, for: leadingDay ?? Self.thisWeek)?.start ?? Self.thisWeek
        return cal.dateComponents([.weekOfYear], from: Self.thisWeek, to: start).weekOfYear ?? 0
    }

    private func go(toWeek target: Int) {
        let cal = Calendar.current
        guard let day = cal.date(byAdding: .weekOfYear, value: target, to: Self.thisWeek),
              let first = Self.allDays.first, let last = Self.allDays.last else { return }
        withAnimation(.easeInOut(duration: 0.35)) { leadingDay = min(max(day, first), last) }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 16) {
            Button { app.back() } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 16, weight: .bold))
                    .frame(width: 40, height: 40)
                    .glass()
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.escape, modifiers: [])
            VStack(alignment: .leading, spacing: 2) {
                Text("Calendar").font(.system(size: 28, weight: .bold))
                Text("New episodes from the shows you're watching")
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.textTertiary)
            }
            Spacer()
            HStack(spacing: 8) {
                arrow("chevron.left", to: week - 1)
                Button { go(toWeek: 0) } label: {
                    Text(Self.weekTitle(offset: week, start: Calendar.current.date(byAdding: .weekOfYear, value: week, to: Self.thisWeek) ?? .now))
                        .font(.system(size: 13, weight: .semibold))
                        .frame(minWidth: 110)
                        .padding(.horizontal, 14)
                        .frame(height: 32)
                        .glass()
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(week == 0 ? "" : "Back to this week")
                arrow("chevron.right", to: week + 1)
            }
        }
        .padding(.horizontal, Theme.gutter)
    }

    private func arrow(_ icon: String, to target: Int) -> some View {
        Button { go(toWeek: target) } label: {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .bold))
                .frame(width: 32, height: 32)
                .glass()
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!(-1...5).contains(target))
        .opacity((-1...5).contains(target) ? 1 : 0.35)
    }

    private var empty: some View {
        VStack(spacing: 10) {
            Image(systemName: "calendar").font(.system(size: 34)).foregroundStyle(Theme.textTertiary)
            Text("Nothing scheduled").font(.system(size: 17, weight: .semibold))
            Text("Episodes of shows you watch or add to My List show up here once they have air dates.")
                .font(.system(size: 13))
                .foregroundStyle(Theme.textTertiary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
        }
        .frame(maxWidth: .infinity, minHeight: 300)
    }

    private func episodes(on day: Date) -> [UpcomingEpisode] {
        app.calendar.filter { item in
            item.video.released.map { Calendar.current.isDate(Self.airDay($0), inSameDayAs: day) } ?? false
        }
    }

    /// "This week", "Next week", "Last week", else "Dec 22 – 28".
    static func weekTitle(offset: Int, start: Date) -> String {
        switch offset {
        case 0: return "This week"
        case 1: return "Next week"
        case -1: return "Last week"
        default:
            let end = Calendar.current.date(byAdding: .day, value: 6, to: start) ?? start
            let f = DateFormatter()
            f.dateFormat = "MMM d"
            let sameMonth = Calendar.current.isDate(start, equalTo: end, toGranularity: .month)
            let g = DateFormatter()
            g.dateFormat = sameMonth ? "d" : "MMM d"
            return f.string(from: start) + " – " + g.string(from: end)
        }
    }

    /// A date given without a time (midnight UTC) is that calendar day wherever you are;
    /// one with a time is the day it airs here.
    nonisolated static func airDay(_ date: Date, calendar: Calendar = .current) -> Date {
        guard isDateOnly(date) else { return date }
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let ymd = utc.dateComponents([.year, .month, .day], from: date)
        return calendar.date(from: ymd) ?? date
    }

    nonisolated static func isDateOnly(_ date: Date) -> Bool {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let c = utc.dateComponents([.hour, .minute, .second], from: date)
        return c.hour == 0 && c.minute == 0 && c.second == 0
    }
}

/// One day's column: weekday, date (today in a filled circle), then its episodes.
private struct CalendarDay: View {
    let day: Date
    let episodes: [UpcomingEpisode]

    private var isToday: Bool { Calendar.current.isDateInToday(day) }
    private var isPast: Bool { day < Calendar.current.startOfDay(for: .now) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(day.formatted(.dateTime.weekday(.abbreviated)).uppercased())
                    .font(.system(size: 11, weight: .bold))
                    .kerning(0.8)
                    .foregroundStyle(isToday ? Theme.accent : Theme.textTertiary)
                Text(day.formatted(.dateTime.day()))
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(isToday ? .black : (isPast ? Theme.textTertiary : Theme.textPrimary))
                    // Other days line up with the weekday; today's sits in a circle.
                    .frame(minWidth: isToday ? 38 : nil, minHeight: 38, alignment: isToday ? .center : .leading)
                    .background { if isToday { Circle().fill(Theme.accent) } }
                    .padding(.leading, isToday ? -6 : 0)
            }
            .frame(height: 64, alignment: .bottomLeading)

            Rectangle().fill(.white.opacity(isToday ? 0.35 : 0.1)).frame(height: 1)

            if episodes.isEmpty {
                Text("—").font(.system(size: 13)).foregroundStyle(.white.opacity(0.18))
                    .padding(.top, 2)
            } else {
                ForEach(episodes) { CalendarEpisodeCard(item: $0) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}

/// An episode in a day column: art with its air time (or Watched / Out now), then the
/// show and episode.
private struct CalendarEpisodeCard: View {
    let item: UpcomingEpisode
    @Environment(AppState.self) private var app
    @State private var hovering = false

    var body: some View {
        let watched = app.watch.isWatched(item.video.id)
        Button { app.open(item.meta) } label: {
            VStack(alignment: .leading, spacing: 7) {
                Color.clear
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .overlay { RemoteImage(url: art, maxPixel: 600) }
                    .overlay(LinearGradient(colors: [.clear, .black.opacity(0.6)], startPoint: .center, endPoint: .bottom))
                    .overlay(alignment: .bottomLeading) { badge(watched: watched).padding(7) }
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.white.opacity(hovering ? 0.35 : 0.08)))
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.meta.name)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    Text(episodeLine)
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textTertiary)
                        .lineLimit(1)
                }
            }
            .opacity(watched ? 0.55 : 1)
            .scaleEffect(hovering ? 1.03 : 1)
            .animation(.spring(response: 0.3, dampingFraction: 0.8), value: hovering)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .contextMenu { DropButton(metaId: item.meta.id) }
        .help([item.meta.name, episodeLine].joined(separator: "\n"))
    }

    /// The show's art: unaired episodes rarely have a still yet, and it reads at a glance.
    private var art: String? { item.meta.background ?? item.video.thumbnail ?? item.meta.poster }

    private var episodeLine: String {
        let v = item.video
        let number = v.season.flatMap { s in v.episode.map { "S\(s) · E\($0)" } }
        let name = v.title.trimmingCharacters(in: .whitespaces)
        let generic = name.isEmpty || name.range(of: #"^episode\s*\d+$"#, options: [.regularExpression, .caseInsensitive]) != nil
        return [number, generic ? nil : name].compactMap { $0 }.joined(separator: " · ")
    }

    @ViewBuilder
    private func badge(watched: Bool) -> some View {
        let date = item.video.released
        let aired = date.map { $0 <= .now } ?? false
        let text: String? = if watched { "Watched" }
            else if aired { "Out now" }
            else if let date, !CalendarView.isDateOnly(date) { date.formatted(date: .omitted, time: .shortened) }
            else { nil }
        if let text {
            HStack(spacing: 4) {
                if watched { Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)) }
                Text(text).font(.system(size: 10.5, weight: .bold))
            }
            .foregroundStyle(aired && !watched ? .black : .white)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(Capsule().fill(aired && !watched ? Theme.accent : .black.opacity(0.55)))
        }
    }
}

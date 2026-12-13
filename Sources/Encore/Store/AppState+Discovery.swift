import AppKit
import Foundation
import SwiftUI

extension AppState {
    // MARK: Upcoming

    /// Shows you're watching, saved, or have watched (not dropped): the next episode of
    /// each with a future air date. Up to 25 shows, refreshed at most every 30 minutes.
    func loadUpcoming() async {
        guard client != nil else { return }
        if let t = upcomingCheckedAt, Date().timeIntervalSince(t) < 30 * 60 { return }
        upcomingCheckedAt = Date()
        var seen = Set<String>()
        let followed = (watch.continueWatching.map(\.title) + watch.favorites + watch.watchHistory.map(\.title))
            .filter { $0.type != "movie" && !watch.isDropped($0.id) && seen.insert($0.id).inserted }
            .prefix(25)
        var found: [UpcomingEpisode] = []
        var fresh: [WatchEntry] = []
        var scheduled: [UpcomingEpisode] = []
        var unavailable = Set<String>()
        let window = Self.calendarWindow(now: Date())
        struct Found { var next: UpcomingEpisode?; var fresh: WatchEntry?; var scheduled: [UpcomingEpisode] = []; var failed: String? }
        await withTaskGroup(of: Found.self) { group in
            for title in followed {
                group.addTask { @MainActor in
                    guard let meta = await self.fullMeta(type: title.type, id: title.id, mustBeFresh: true) else { return Found(failed: title.id) }
                    let now = Date()
                    let newEpisode = self.newEpisode(of: meta, now: now)
                    let regular = meta.videos.filter { ($0.season ?? 1) > 0 }
                    let next = regular
                        .filter { !$0.hasAired(now: now) }
                        .min { ($0.released ?? .distantFuture) < ($1.released ?? .distantFuture) }
                    let inWindow = regular.filter { $0.released.map(window.contains) ?? false }
                    // Upcoming is for shows you're caught up on: one you're behind on goes
                    // on from Continue Watching instead (the calendar still has them all).
                    let caughtUp = self.nextToWatch(in: meta).map { !$0.hasAired(now: now) } ?? true
                    let upNext = caughtUp ? next : nil
                    guard upNext != nil || !inWindow.isEmpty else { return Found(fresh: newEpisode) }
                    let lengths = await DiscoveryService.episodeDetails(for: meta)
                    func item(_ v: Video) -> UpcomingEpisode {
                        UpcomingEpisode(meta: meta, video: v, runtime: lengths.minutes(season: v.season, episode: v.episode))
                    }
                    return Found(next: upNext.map(item), fresh: newEpisode, scheduled: inWindow.map(item))
                }
            }
            for await f in group {
                if let n = f.next { found.append(n) }
                if let n = f.fresh { fresh.append(n) }
                scheduled += f.scheduled
                if let id = f.failed { unavailable.insert(id) }
            }
        }
        // Titles that couldn't be looked up keep what they had, and it's tried again soon.
        if !unavailable.isEmpty {
            found += upcoming.filter { unavailable.contains($0.meta.id) }
            fresh += newEpisodes.filter { unavailable.contains($0.title.id) }
            scheduled += calendar.filter { unavailable.contains($0.meta.id) }
            upcomingCheckedAt = Date().addingTimeInterval(-28 * 60)
        }
        // The same show can be followed under two ids (an IMDb one and an anime one) that
        // lead to the same episodes: each episode counts once.
        upcoming = Self.uniqueEpisodes(found).sorted { ($0.video.released ?? .distantFuture) < ($1.video.released ?? .distantFuture) }
        var freshSeen = Set<String>()
        newEpisodes = fresh.filter { !hiddenNewEpisodes.contains($0.videoId) && freshSeen.insert($0.videoId).inserted }
        calendar = Self.uniqueEpisodes(scheduled).sorted { ($0.video.released ?? .distantFuture) < ($1.video.released ?? .distantFuture) }
        calendarLoaded = true
    }

    /// Each episode once, keeping the first: by its id, and by show name, season and
    /// number (the same show under another id can name its episodes differently).
    nonisolated static func uniqueEpisodes(_ items: [UpcomingEpisode]) -> [UpcomingEpisode] {
        var seen = Set<String>()
        return items.filter { item in
            let named = "\(item.meta.name.lowercased())|\(item.video.season ?? -1)|\(item.video.episode ?? -1)"
            let isNew = !seen.contains(item.id) && !seen.contains(named)
            seen.insert(item.id); seen.insert(named)
            return isNew
        }
    }

    /// The calendar's span: from the start of last week to five weeks out.
    nonisolated static func calendarWindow(now: Date, calendar: Calendar = .current) -> ClosedRange<Date> {
        let thisWeek = calendar.dateInterval(of: .weekOfYear, for: now)?.start ?? calendar.startOfDay(for: now)
        let start = calendar.date(byAdding: .weekOfYear, value: -1, to: thisWeek) ?? thisWeek
        let end = calendar.date(byAdding: .weekOfYear, value: 6, to: thisWeek) ?? now
        return start...end
    }

    func hideNewEpisode(_ entry: WatchEntry) {
        hiddenNewEpisodes.insert(entry.videoId)
        newEpisodes.removeAll { $0.videoId == entry.videoId }
    }

    /// The next episode to watch, for Continue Watching, when it isn't already there:
    /// - you were caught up and it has since come out (a new episode), or
    /// - you're partway through a show that's still airing and watched some in the last
    ///   60 days (so a show you're behind on doesn't vanish, and turn up in Upcoming instead).
    /// Where you are is the furthest episode finished: checked off here or elsewhere (Simkl,
    /// Jellyfin), or the title's entry if that one was finished. An episode just opened
    /// doesn't count, so opening an old one by accident doesn't move you back.
    func newEpisode(of meta: Meta, now: Date) -> WatchEntry? {
        guard let e = watch.entry(for: meta.id),
              Self.furthestWatched(meta.videos, entry: e.isFinished ? e.videoId : "", isWatched: watch.isWatched) != nil,
              let next = nextToWatch(in: meta),
              let aired = next.released, next.hasAired(now: now), !watch.isWatched(next.id) else { return nil }
        let cameOutSince = aired > e.updatedAt
        let stillAiring = meta.videos.contains { ($0.season ?? 1) > 0 && !$0.hasAired(now: now) }
        let recent = now.timeIntervalSince(e.updatedAt) < 60 * 24 * 3600
        guard cameOutSince || (stillAiring && recent) else { return nil }
        return WatchEntry(title: SavedTitle(meta), videoId: next.id, season: next.season, episode: next.episode,
                          episodeTitle: next.title.isEmpty ? nil : next.title, episodeThumbnail: next.thumbnail,
                          position: 0, duration: 0, updatedAt: cameOutSince ? aired : e.updatedAt)
    }

    /// The regular episode after the furthest one finished (see `newEpisode`); the first
    /// episode when none is; nil after the last one.
    func nextToWatch(in meta: Meta) -> Video? {
        let finishedEntry = watch.entry(for: meta.id).flatMap { $0.isFinished ? $0.videoId : nil } ?? ""
        return Self.nextToWatch(meta.videos, finishedEntry: finishedEntry, isWatched: watch.isWatched)
    }

    nonisolated static func nextToWatch(_ videos: [Video], finishedEntry: String, isWatched: (String) -> Bool) -> Video? {
        let ordered = videos.filter { ($0.season ?? 1) > 0 }
            .sorted { ($0.season ?? 1, $0.episode ?? 0) < ($1.season ?? 1, $1.episode ?? 0) }
        guard let last = furthestWatched(ordered, entry: finishedEntry, isWatched: isWatched) else { return ordered.first }
        guard let i = ordered.firstIndex(where: { $0.id == last.id }), i + 1 < ordered.count else { return nil }
        return ordered[i + 1]
    }

    /// The latest regular episode that's watched (or is the title's entry).
    nonisolated static func furthestWatched(_ videos: [Video], entry: String, isWatched: (String) -> Bool) -> Video? {
        videos
            .filter { ($0.season ?? 1) > 0 && ($0.id == entry || isWatched($0.id)) }
            .max { ($0.season ?? 1, $0.episode ?? 0) < ($1.season ?? 1, $1.episode ?? 0) }
    }

    // MARK: Recommendations

    /// "Recommended for You": related titles of what you've watched lately (and My List),
    /// scored by how strongly and how often they're suggested, minus anything you've
    /// already seen or dropped. Built at most every 6 hours.
    func loadRecommendations(force: Bool = false) async {
        guard client != nil else { return }
        if !force, let t = recommendationsBuiltAt, Date().timeIntervalSince(t) < 6 * 3600 { return }
        recommendationsBuiltAt = Date()

        // Starting points: loved and liked titles first, then what you've watched lately and
        // My List. Disliked titles never seed, and pull their relatives down instead.
        var seenIds = Set<String>()
        let rated = watch.ratedTitles
        let positive = rated.filter { $0.rating != .dislike }.sorted { $0.rating.rawValue > $1.rating.rawValue }.map(\.title)
        let disliked = rated.filter { $0.rating == .dislike }.map(\.title)
        let seeds = (positive + watch.continueWatching.map(\.title) + watch.watchHistory.map(\.title) + watch.favorites)
            .filter { !watch.isDropped($0.id) && watch.rating(for: $0.id) != .dislike && seenIds.insert($0.id).inserted }
            .prefix(10)
        let negativeSeeds = Array(disliked.prefix(4))
        guard !seeds.isEmpty else { return }
        let watchedIds = Set(watch.watchHistory.map(\.title.id) + watch.history.map(\.title.id) + watch.favorites.map(\.id))
        let watchedNames = Set((watch.watchHistory.map(\.title.name) + watch.history.map(\.title.name)).map(Self.normalizedName))

        // How much a section counts: AniList's crowd recommendations most, franchise next.
        func weight(_ section: String) -> Double {
            switch section {
            case "You Might Also Like": 3
            case "Seasons & Related", "In This Franchise": 2
            default: 1
            }
        }
        var scores: [String: (meta: Meta, score: Double, because: String, best: Double)] = [:]
        await withTaskGroup(of: (SavedTitle, [DiscoveryService.Section]).self) { group in
            for seed in Array(seeds) + negativeSeeds {
                group.addTask { @MainActor in
                    guard let meta = await self.fullMeta(type: seed.type, id: seed.id) else { return (seed, []) }
                    return (seed, await DiscoveryService.related(to: meta))
                }
            }
            for await (seed, sections) in group {
                // More recent seeds count a little more; your rating scales it (negative for
                // titles you didn't like, which aren't in `seeds` and get no recency boost).
                let recency = seeds.firstIndex(of: seed).map { 1 + 0.5 * Double(seeds.count - $0) / Double(seeds.count) } ?? 1
                let ratingWeight = watch.rating(for: seed.id)?.weight ?? 1
                for section in sections {
                    for (i, m) in section.items.prefix(20).enumerated() {
                        guard !watchedIds.contains(m.id), !watch.isDropped(m.id), !watch.isNotInterested(m.id),
                              !watchedNames.contains(Self.normalizedName(m.name)), m.poster != nil else { continue }
                        guard watch.rating(for: m.id) == nil else { continue }
                        let s = weight(section.title) * recency * ratingWeight * (1 - Double(i) / 25)
                        var entry = scores[m.id] ?? (m, 0, seed.name, 0)
                        entry.score += s
                        if s > entry.best { entry.best = s; entry.because = seed.name }
                        scores[m.id] = entry
                    }
                }
            }
        }
        let built = scores.values
            .filter { $0.score > 0 }
            .sorted { $0.score > $1.score }
            .prefix(48)
            .map { Recommendation(meta: $0.meta, because: $0.because) }
        // Nothing at all usually means the lookups failed: keep the row, try again in 5 minutes.
        if built.isEmpty, !recommendations.isEmpty {
            recommendationsBuiltAt = Date().addingTimeInterval(-6 * 3600 + 300)
            return
        }
        if built.isEmpty { recommendationsBuiltAt = Date().addingTimeInterval(-6 * 3600 + 300) }
        recommendations = built
        await refreshHeroPicks()
    }

    /// Rates a title and rebuilds recommendations around it.
    func rate(_ meta: SavedTitle, _ rating: Rating?) {
        watch.setRating(rating, for: meta)
        Task { await loadRecommendations(force: true) }
    }

    /// Hides a recommendation now and from future ones.
    func notInterested(in rec: Recommendation) {
        watch.markNotInterested(rec.meta.id)
        withAnimation(.easeOut(duration: 0.25)) { recommendations.removeAll { $0.id == rec.id } }
        heroPicks.removeAll { $0.id == rec.id }
        deriveHeroes()
    }

    nonisolated static func normalizedName(_ s: String) -> String {
        s.lowercased().filter { $0.isLetter || $0.isNumber }
    }
}

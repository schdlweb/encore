import Foundation

/// IMDb-keyed titles get their backdrop from metahub, which collects it from public
/// artwork sites, and an anime's there can be fan art that's anything but safe (My Teen
/// Romantic Comedy SNAFU's was explicit). The addon's anime entry for the same show uses
/// curated art (TVDB's), so for anime that one is shown instead.
///
/// Done where images load, so every screen gets it (rows, the hero, details, saved
/// titles) and the metahub image is never drawn first. Each title is looked up once (ARM
/// says whether it's anime) and the answer is kept on disk.
actor BackdropSwap {
    static let shared = BackdropSwap()

    /// The addon's backdrop for a MyAnimeList id (set by AppState once it can ask).
    private var lookup: (@Sendable (Int) async -> String?)?
    /// IMDb id → the anime entry's backdrop, or "" for "keep metahub's" (not anime).
    private var known: [String: String]
    private var running: [String: Task<String?, Never>] = [:]
    private static let storeKey = "animeBackdrops"
    /// The addon's entries to ask for an anime's backdrop, in order.
    static let entryTypes = ["anime", "movie", "series"]
    /// An anime whose anime-entry backdrop couldn't be fetched (not kept).
    private static let unavailable = "-"

    private init() {
        known = UserDefaults.standard.dictionary(forKey: Self.storeKey) as? [String: String] ?? [:]
    }

    func setLookup(_ f: @escaping @Sendable (Int) async -> String?) { lookup = f }

    /// The IMDb id in a metahub backdrop URL (…/background/<size>/tt123/img), if it is one.
    nonisolated static func imdbId(inMetahubBackdrop url: URL) -> String? {
        guard url.host() == "images.metahub.space" else { return nil }
        let parts = url.pathComponents   // ["/", "background", "medium", "tt123", "img"]
        guard parts.count >= 4, parts[1] == "background", parts[3].hasPrefix("tt") else { return nil }
        return parts[3]
    }

    /// The URL to load in place of `url`: the anime entry's backdrop for an anime's
    /// metahub one, otherwise `url` itself. Nil: an anime whose own backdrop couldn't be
    /// had just now, so nothing is shown rather than metahub's.
    func source(for url: URL) async -> URL? {
        guard let imdb = Self.imdbId(inMetahubBackdrop: url) else { return url }
        let swap: String?
        if let k = known[imdb] {
            swap = k
        } else if let t = running[imdb] {
            swap = await t.value
        } else {
            let t = Task { await self.resolve(imdb) }
            running[imdb] = t
            swap = await t.value
            running[imdb] = nil
        }
        switch swap {
        case nil, "": return url                    // couldn't ask ARM, or not anime
        case Self.unavailable: return nil
        case let s?: return URL(string: s) ?? url
        }
    }

    /// Asks ARM which anime this is, then the addon for that entry's backdrop. An answer
    /// is kept; a failed lookup isn't, so it's tried again next time.
    private func resolve(_ imdb: String) async -> String? {
        guard let lookup else { return nil }   // before Encore can ask the addon
        guard let mapping = await DiscoveryService.animeEntry(imdb: imdb) else { return nil }
        guard let mal = mapping.mal else { remember(imdb, ""); return "" }   // not anime
        guard let bg = await lookup(mal) else { return Self.unavailable }
        // The anime entry pointing back at metahub would gain nothing.
        let keep = URL(string: bg).flatMap { Self.imdbId(inMetahubBackdrop: $0) } != nil ? "" : bg
        remember(imdb, keep)
        return keep
    }

    private func remember(_ imdb: String, _ value: String) {
        known[imdb] = value
        UserDefaults.standard.set(known, forKey: Self.storeKey)
    }
}

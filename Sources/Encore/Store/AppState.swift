import AppKit
import Foundation
import Observation
import SwiftUI

enum Tab: String, CaseIterable, Identifiable {
    case home = "Home", library = "Library", search = "Search", settings = "Settings"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .home: "house"
        case .library: "books.vertical"
        case .search: "magnifyingglass"
        case .settings: "gearshape"
        }
    }
}

enum Route: Hashable {
    case detail(Meta)
    case catalog(CatalogDef)
    /// A person, plus the IMDb id of the title they were found on (to identify them).
    case person(CastMember, context: String?)
    /// Upcoming episodes, a week at a time (from Home's Upcoming row).
    case calendar
}

struct TrailerRequest: Equatable {
    var youTubeId: String
    var title: String
}

enum LoadState: Equatable {
    case idle, loading, loaded, failed(String)
}

/// One catalog row; loads its first page the first time it scrolls into view.
@Observable
@MainActor
final class CatalogRowModel: Identifiable {
    let def: CatalogDef
    var items: [Meta] = []
    var state: LoadState = .idle
    var reachedEnd = false

    nonisolated var id: String { def.key }

    init(def: CatalogDef) { self.def = def }

    /// The first-page request. The row owns it, not the view that asked: scrolling a row
    /// out of view cancels the view's task, and that must not cancel (and fail) the load.
    @ObservationIgnored private var firstPage: Task<Void, Never>?

    func loadIfNeeded(_ client: AddonClient?) async {
        guard let client else { return }
        if state == .idle {
            state = .loading
            firstPage = Task { [def] in
                do {
                    let metas = try await client.catalog(def)
                    // The posters a row shows first, prepared before it scrolls into view.
                    ImagePipeline.shared.prefetch(metas.prefix(10).compactMap(\.poster), maxPixel: 450)
                    items = metas
                    state = .loaded
                    reachedEnd = metas.isEmpty
                } catch {
                    state = .failed(error.localizedDescription)
                }
            }
        }
        await firstPage?.value
    }

    func retry(_ client: AddonClient?, force: Bool = false) {
        switch state {
        case .failed: break
        case .loaded where force && items.isEmpty: break
        default: return
        }
        state = .idle
        Task { await loadIfNeeded(client) }
    }

    /// After a page fails to load, how soon scrolling to the end may ask again.
    @ObservationIgnored private var nextPageAllowedAt = Date.distantPast

    func loadMore(_ client: AddonClient?) async {
        guard state == .loaded, !reachedEnd, def.supports("skip"), let client, Date() >= nextPageAllowedAt else { return }
        state = .loading
        do {
            let page = try await client.catalog(def, skip: items.count)
            let seen = Set(items.map(\.id))
            let fresh = page.filter { !seen.contains($0.id) }
            items += fresh
            reachedEnd = fresh.isEmpty
        } catch {
            nextPageAllowedAt = Date().addingTimeInterval(10)
        }
        state = .loaded
    }
}

struct PlaybackRequest: Identifiable {
    let id = UUID()
    var meta: Meta
    var video: Video?
    var stream: StreamItem
    /// Where the stream's link resolved to when it was checked; mpv opens this.
    var url: URL
    var alternatives: [StreamItem]
    var startAt: Double?
    /// mpv `alang` list for this title, e.g. "jpn,ja" for original-language audio.
    var audioLanguages: String?
    /// Recognises files that belong to a different season/entry, for the after-open check.
    var matcher: EpisodeMatcher = .none
    /// Started from the player going on to the next episode (the cover says "Coming up").
    var comingUp = false
    /// `AppState.addonSwitches` when the alternatives were listed.
    var addonSwitches = 0

    var videoId: String { video?.id ?? meta.id }
    var title: String { meta.name }
    var subtitle: String? {
        guard let v = video else { return meta.year }
        let label = v.season.flatMap { s in v.episode.map { String(format: "S%d · E%d", s, $0) } }
        return [label, v.title.isEmpty ? nil : v.title].compactMap { $0 }.joined(separator: "  ")
    }
}

/// What the play-progress panel shows while a title is being started.
struct PlayStatus: Equatable {
    enum Phase: Equatable { case working, failed }
    var meta: Meta
    var video: Video?
    var phase: Phase = .working
    var message: String
    var detail: String?
    var failures: [String] = []
    /// After a failure: the streams to pick another from, right on the loading screen.
    var streams: [StreamItem] = []
    /// Going on to the next episode from the player: shown full screen ("Coming up").
    var comingUp = false

    var videoId: String { video?.id ?? meta.id }
    var label: String {
        guard let v = video, let s = v.season, let e = v.episode else { return meta.name }
        return "\(meta.name) · S\(s) E\(e)"
    }
}

/// The app's shared state. This file has the addon connection, catalogs, title details
/// and navigation; `AppState+Playback` finds, checks and starts streams, and
/// `AppState+Discovery` builds Upcoming and Recommended for You.
@Observable
@MainActor
final class AppState {
    let settings = Settings()
    let watch = WatchStore()
    let downloads = DownloadManager()
    let updater = Updater()
    /// Watch progress shared with AIOStreams' Jellyfin profile (Odin etc.), and Simkl.
    let jellyfin: JellyfinSync
    let simkl: SimklSync

    var tab: Tab = .home { didSet { if tab != oldValue { routes = [] } } }
    var routes: [Route] = []
    var playback: PlaybackRequest?
    var playStatus: PlayStatus?
    var picker: PickerTarget?
    var trailer: TrailerRequest?
    @ObservationIgnored var playTask: Task<Void, Never>?
    @ObservationIgnored var prewarmTask: Task<Void, Never>?
    /// Getting the next episode ready near the end of this one (see `prepareNext`).
    @ObservationIgnored var nextPrepTask: Task<Void, Never>?
    /// Stream lists fetched ahead of Play, by video id (the addon takes ~7 s per lookup).
    @ObservationIgnored var prepared: [String: (task: Task<PreparedStreams, Error>, at: Date)] = [:]
    /// Streams already checked, by addon URL → the resolved file URL mpv can open directly.
    @ObservationIgnored var probed: [String: (url: URL, at: Date)] = [:]
    /// Streams that didn't work lately, by link: why, and when. The stream pickers mark
    /// them so a dead one isn't picked again by mistake (see `noteStreamFailed`).
    var streamFailures: [String: (reason: String, at: Date)] = [:]
    @ObservationIgnored var languageCache: [String: String?] = [:]

    var client: AddonClient?
    /// The manifest of the addon in use.
    var manifest: Manifest?
    /// Which addon is in use: 0 is the main one, then the backups in order.
    var addonInUse = 0
    /// How the main addon and each backup are doing (empty without backups).
    var addonStatuses: [AddonPool.Status] = []
    /// How many times Encore has gone over to another addon. Stream links belong to the
    /// addon that gave them, so a list from before the last switch is out of date.
    var addonSwitches = 0
    @ObservationIgnored private var lastAddonReport = 0
    /// Starts the current Play over, while it's working through a stream list.
    @ObservationIgnored var restartPlay: (() -> Void)?
    var connection: LoadState = .idle
    var rows: [CatalogRowModel] = []
    /// The hero carousel: catalog titles with a few personal picks blended in (see `deriveHeroes`).
    var heroes: [Meta] = []
    /// "Because you watched …" for each hero title that's a personal pick, by id.
    var heroReasons: [String: String] = [:]
    /// The catalogs' hero titles, filled in with their full metas as those arrive.
    @ObservationIgnored var heroCatalog: [Meta] = []
    /// Recommendations with artwork, strongest first, ready for the hero.
    @ObservationIgnored var heroPicks: [Recommendation] = []
    /// Next unaired episode of each show being followed, soonest first.
    var upcoming: [UpcomingEpisode] = []
    /// Every episode of those shows airing from last week to five weeks out, by air time.
    var calendar: [UpcomingEpisode] = []
    /// The calendar has been looked up at least once (so empty means nothing's on).
    var calendarLoaded = false
    /// The day the calendar opens on, when it's opened for one (then cleared).
    var calendarDay: Date?
    /// The next episode of shows you were caught up on (once it's out), or are partway
    /// through while they're still airing, as Continue Watching entries that haven't been
    /// started (duration 0). Found with `upcoming`; see `newEpisode(of:now:)`.
    var newEpisodes: [WatchEntry] = [] {
        didSet { Self.saveNewEpisodes(newEpisodes) }
    }

    /// The last list of next episodes, kept between launches: finding them means looking
    /// up every show you follow, so without it Continue Watching would appear only after
    /// all of that (well after the catalogs). It's checked again right away.
    private static let newEpisodesKey = "encore.newEpisodes"
    private static let isTestRun = ProcessInfo.processInfo.environment["ENCORE_ROUTE"] != nil

    private static func saveNewEpisodes(_ list: [WatchEntry]) {
        guard !isTestRun, let data = try? JSONEncoder().encode(list) else { return }
        UserDefaults.standard.set(data, forKey: newEpisodesKey)
    }

    private static func savedNewEpisodes() -> [WatchEntry] {
        guard let data = UserDefaults.standard.data(forKey: newEpisodesKey) else { return [] }
        return (try? JSONDecoder().decode([WatchEntry].self, from: data)) ?? []
    }

    /// Continue Watching: titles in progress, plus the next episode of shows you're caught
    /// up on or partway through, most recent first. A new episode drops out once you start or hide it.
    var continueRow: [WatchEntry] {
        let inProgress = watch.continueWatching
        let ids = Set(inProgress.map(\.title.id))
        let fresh = newEpisodes.filter {
            !ids.contains($0.title.id) && !watch.isDropped($0.title.id) && !watch.isWatched($0.videoId)
                && watch.entry(for: $0.title.id)?.videoId != $0.videoId
        }
        return Self.oneCardPerEpisode((inProgress + fresh).sorted { $0.updatedAt > $1.updatedAt })
    }

    /// A show can be saved under two ids (an anime one and an IMDb one) for the same
    /// episode: it shows once, the most recent. Matched by episode id, or by name, season
    /// and episode when the ids differ too.
    nonisolated static func oneCardPerEpisode(_ entries: [WatchEntry]) -> [WatchEntry] {
        var seen = Set<String>()
        return entries.filter { e in
            let named = "\(normalizedName(e.title.name))|\(e.season ?? -1)|\(e.episode ?? -1)"
            let isNew = !seen.contains(e.videoId) && !seen.contains(named)
            seen.insert(e.videoId); seen.insert(named)
            return isNew
        }
    }
    @ObservationIgnored var upcomingCheckedAt: Date?
    /// Titles picked from what you've watched, best first.
    var recommendations: [Recommendation] = []
    @ObservationIgnored var recommendationsBuiltAt: Date?
    var ambientImage: String?

    /// Full title details by id, with when they were fetched. Shows are asked for again
    /// after an hour (that's how a new episode is noticed while Encore stays open);
    /// movies after a day.
    private var metaCache: [String: (meta: Meta, at: Date)] = [:]
    @ObservationIgnored private var metaFetches: [String: Task<Meta?, Never>] = [:]
    /// A title's details as the addon gave them, while Encore is still adding to them
    /// (missing anime seasons, exact air times): a page can show these meanwhile.
    var partialMeta: [String: Meta] = [:]

    private func cachedMeta(_ id: String, allowStale: Bool = false) -> Meta? {
        guard let hit = metaCache[id] else { return nil }
        let lifetime: TimeInterval = hit.meta.isSeriesLike ? 3600 : 24 * 3600
        return allowStale || Date().timeIntervalSince(hit.at) < lifetime ? hit.meta : nil
    }

    /// The running app, for the app delegate (quitting) and nothing else.
    @ObservationIgnored static weak var current: AppState?
    /// Set by the player while it's up: saves progress and reports the stop. Run on quit,
    /// where the player's view never gets to disappear.
    @ObservationIgnored var playerTeardown: (id: UUID, run: () -> Void)?
    private var rowModels: [String: CatalogRowModel] = [:]

    init() {
        jellyfin = JellyfinSync(settings: settings, watch: watch)
        simkl = SimklSync(settings: settings)
        newEpisodes = Self.savedNewEpisodes()
        Self.current = self
        // Anime backdrops: the addon's anime entry stands in for metahub's (BackdropSwap).
        let app = self   // lives as long as Encore does
        Task {
            await BackdropSwap.shared.setLookup { mal in
                // The anime entry first; some (films especially) have no backdrop there
                // but do as a movie or series entry. Last, AniList's banner.
                for type in BackdropSwap.entryTypes {
                    if let bg = await app.fullMeta(type: type, id: "mal:\(mal)")?.background, !bg.isEmpty { return bg }
                }
                return await DiscoveryService.anilistBanner(mal: mal)
            }
        }
        if !settings.manifestURL.isEmpty { Task { await connect() } }
        // Pick up what the other app played: on launch (after connecting), whenever Encore
        // comes to the front, and every 5 minutes.
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { _ = Task { await self?.checkAddons(); await self?.pullSync() } }
        }
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { _ = Task { await self?.checkAddons() } }
        }
        Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { _ = Task { await self?.pullSync() } }
        }
    }

    /// Before quitting: the player saves and reports its stop, the library is written
    /// out, and sync reports still on their way get a moment to arrive.
    func prepareToQuit() async {
        playerTeardown?.run()
        playerTeardown = nil
        watch.flushNow()
        await Outbox.shared.drain(timeout: 2.5)
    }

    // MARK: Sync (AIOStreams Jellyfin, Simkl)

    func pullSync() async {
        guard client != nil, ProcessInfo.processInfo.environment["ENCORE_ROUTE"] == nil else { return }
        // The profile lives on the main addon's server.
        if addonInUse == 0 { await jellyfin.pull { [weak self] type, id in await self?.fullMeta(type: type, id: id) } }
        await simkl.pull(watch: watch) { [weak self] type, id in await self?.fullMeta(type: type, id: id) }
    }

    func setWatched(_ meta: Meta, videos: [Video], watched: Bool) {
        watch.setWatched(meta, videos: videos, watched: watched)
        jellyfin.setWatched(meta: meta, videos: videos, watched: watched)
        simkl.setWatched(meta: meta, videos: videos, watched: watched)
    }

    /// Watched through this episode (and every regular one before it).
    func markWatched(upTo video: Video, in meta: Meta, episodes: [Video]) {
        watch.setWatched(meta, videos: episodes, watched: true)
        jellyfin.playedUpTo(meta: meta, video: video)
        simkl.setWatched(meta: meta, videos: episodes, watched: true)
    }

    func removeFromContinue(_ entry: WatchEntry) {
        // Its twins too (the same episode saved under another id), or one would take its place.
        let named = "\(Self.normalizedName(entry.title.name))|\(entry.season ?? -1)|\(entry.episode ?? -1)"
        let twins = watch.continueWatching.filter {
            $0.videoId == entry.videoId || "\(Self.normalizedName($0.title.name))|\($0.season ?? -1)|\($0.episode ?? -1)" == named
        }
        for id in Set(twins.map(\.title.id) + [entry.title.id]) { watch.removeFromContinue(id) }
        let imdb = cachedMeta(entry.title.id, allowStale: true)?.imdbId ?? entry.title.id
        jellyfin.clearResume(imdb: imdb, type: entry.title.type, season: entry.season, episode: entry.episode)
    }

    /// Subtitles were turned off for this title (and are on by default).
    func trackChoiceSubtitlesOff(_ metaId: String) -> Bool {
        watch.trackChoice(for: metaId)?.subtitles == TrackChoice.off
    }

    func setDropped(_ metaId: String, _ dropped: Bool) {
        watch.setDropped(metaId, dropped)
        if let meta = cachedMeta(metaId, allowStale: true) { jellyfin.setDropped(meta: meta, dropped: dropped) }
    }

    // MARK: Addon

    @ObservationIgnored private var connectRetry: Task<Void, Never>?
    @ObservationIgnored private var connectRetryDelay: Double = 5

    /// `quietly` is the automatic retry: the screen doesn't change unless it works.
    func connect(quietly: Bool = false) async {
        if !quietly {
            connectRetry?.cancel()
            connectRetryDelay = 5
            connection = .loading
        }
        do {
            let client = try AddonClient(manifestURL: settings.manifestURL, backups: settings.backupManifestURLs)
            let manifest = try await client.manifest()
            self.client = client
            self.manifest = manifest
            addonSwitches += 1
            await follow(client)
            metaCache = [:]
            metaFetches = [:]
            prepared = [:]
            probed = [:]
            rowModels = [:]
            heroes = []
            heroCatalog = []
            rebuildRows()
            connection = .loaded
            await loadHeroes()
            // The show you were last watching is the likeliest thing to be played next.
            await pullSync()
            if let latest = watch.continueWatching.first { prewarm(latest) }
        } catch {
            connection = .failed(error.localizedDescription)
            // Opened before the network was up (or waking from sleep): keep trying.
            if manifest == nil, AddonError.isTemporary(error) {
                let delay = connectRetryDelay
                connectRetryDelay = min(delay * 2, 60)
                connectRetry = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(delay))
                    guard !Task.isCancelled else { return }
                    await self?.connect(quietly: true)
                }
            }
        }
    }

    // MARK: Backup addons

    var hasBackups: Bool { client?.pool != nil }

    /// The manifest URL of the addon in use.
    var manifestURLInUse: String {
        ([settings.manifestURL] + settings.backupManifestURLs.filter { (try? AddonClient(manifestURL: $0)) != nil })[safe: addonInUse]
            ?? settings.manifestURL
    }

    /// Looks whether the addon in use should change, unless that was just done.
    func checkAddons(maxAge: Double = 5) async { await client?.pool?.check(maxAge: maxAge) }

    /// The link leads to the server of an addon that's down (one that proxies its streams).
    func isFromDeadAddon(_ url: URL) -> Bool {
        guard addonSwitches > 0, let bases = client?.pool?.bases else { return false }
        return Self.isFromDeadAddon(url, bases: bases, isUp: addonStatuses.map(\.isUp))
    }

    nonisolated static func isFromDeadAddon(_ url: URL, bases: [URL], isUp: [Bool?]) -> Bool {
        func same(_ base: URL) -> Bool { base.host() == url.host() && base.port == url.port }
        // One server can host several configurations; any of them answering means it's up.
        let there = bases.indices.filter { same(bases[$0]) }.map { isUp[safe: $0] ?? nil }
        return there.contains(false) && !there.contains(true)
    }

    /// Keeps up with which of the client's addons is in use.
    private func follow(_ client: AddonClient) async {
        lastAddonReport = 0
        guard let pool = client.pool else { addonInUse = 0; addonStatuses = []; return }
        let now = await pool.snapshot()
        (addonInUse, addonStatuses, lastAddonReport) = (now.inUse, now.statuses, now.number)
        logAddon()
        await pool.follow { [weak self] report in
            guard let self, self.client?.pool === pool, report.number > self.lastAddonReport else { return }
            self.lastAddonReport = report.number
            self.addonStatuses = report.statuses
            if report.inUse != self.addonInUse, let m = report.manifest { self.switched(to: report.inUse, m) }
        }
    }

    /// Another addon took over. What's on screen stays; rows that failed are asked for
    /// again, and stream lists too (their links lead to the other one).
    private func switched(to i: Int, _ new: Manifest) {
        addonInUse = i
        manifest = new
        addonSwitches += 1
        prepared = [:]
        logAddon()
        rebuildRows()
        for row in rows { row.retry(client) }
        if heroes.isEmpty { Task { await loadHeroes() } }
        if playStatus?.phase == .working { restartPlay?() }
        if i == 0 { Task { await pullSync() } }
    }

    private func logAddon() {
        guard Self.isTestRun else { return }
        print("[addon] using \(addonInUse) (\(manifest?.name ?? "-"))"); fflush(stdout)
    }

    /// The list of addons was edited: goes by the new one without starting Home over.
    func addonsChanged() async {
        guard client != nil, let new = try? AddonClient(manifestURL: settings.manifestURL, backups: settings.backupManifestURLs) else {
            await connect()
            return
        }
        guard let m = try? await new.manifest() else { client = new; await follow(new); return }
        client = new
        await follow(new)
        switched(to: addonInUse, m)
    }

    /// Why a backup can't be added, or nil once it has been.
    func addBackup(_ raw: String) -> String? {
        let url = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let base = try? AddonClient(manifestURL: url).base else { return "That doesn't look like an addon manifest URL." }
        let have = ([settings.manifestURL] + settings.backupManifestURLs).compactMap { try? AddonClient(manifestURL: $0).base }
        guard !have.contains(base) else { return "That addon is already here." }
        settings.backupManifestURLs.append(url)
        Task { await addonsChanged() }
        return nil
    }

    func removeBackup(_ url: String) {
        settings.backupManifestURLs.removeAll { $0 == url }
        Task { await addonsChanged() }
    }

    /// Swaps a backup with the main addon.
    func makeMain(_ url: String) {
        guard let i = settings.backupManifestURLs.firstIndex(of: url) else { return }
        settings.backupManifestURLs[i] = settings.manifestURL
        settings.manifestURL = url
        Task { await addonsChanged() }
    }

    /// `keys` in front, then the saved ones it doesn't have: catalogs of an addon that
    /// isn't in use right now keep their place for when it is.
    nonisolated static func keepingOrder(_ keys: [String], saved: [String]) -> [String] {
        let have = Set(keys)
        return keys + saved.filter { !have.contains($0) }
    }

    /// Every browsable catalog, in the user's chosen order.
    var orderedCatalogs: [CatalogDef] {
        let all = (manifest?.catalogs ?? []).filter(\.isBrowsable)
        let rank = Dictionary(settings.catalogOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        return all.enumerated().sorted { a, b in
            let ra = rank[a.element.key] ?? Int.max
            let rb = rank[b.element.key] ?? Int.max
            return ra != rb ? ra < rb : a.offset < b.offset
        }.map(\.element)
    }

    /// Addon catalogs worth searching: movie/show/anime ones, not debrid stores or libraries.
    var addonSearchCatalogs: [CatalogDef] {
        (manifest?.catalogs ?? []).filter { c in
            c.isSearchable && ["movie", "series", "anime", "anime.series", "anime.movie"].contains(c.type)
        }
    }

    func rebuildRows() {
        rows = orderedCatalogs
            .filter { !settings.hiddenCatalogs.contains($0.key) }
            .map { def in
                if let m = rowModels[def.key] { return m }
                let m = CatalogRowModel(def: def)
                rowModels[def.key] = m
                return m
            }
    }

    /// Loads the next few Home rows' first pages ahead of time (they load once each).
    func prefetchRows(after row: CatalogRowModel, count: Int = 3) {
        guard let client, let i = rows.firstIndex(where: { $0 === row }) else { return }
        for next in rows.dropFirst(i + 1).prefix(count) where next.state == .idle {
            Task { await next.loadIfNeeded(client) }
        }
    }

    func row(for def: CatalogDef) -> CatalogRowModel {
        if let m = rowModels[def.key] { return m }
        let m = CatalogRowModel(def: def)
        rowModels[def.key] = m
        return m
    }

    func moveCatalogs(from: IndexSet, to: Int) {
        var keys = orderedCatalogs.map(\.key)
        keys.move(fromOffsets: from, toOffset: to)
        settings.catalogOrder = Self.keepingOrder(keys, saved: settings.catalogOrder)
        rebuildRows()
    }

    func moveCatalog(_ def: CatalogDef, toTop: Bool) {
        var keys = orderedCatalogs.map(\.key)
        keys.removeAll { $0 == def.key }
        if toTop { keys.insert(def.key, at: 0) } else { keys.append(def.key) }
        settings.catalogOrder = Self.keepingOrder(keys, saved: settings.catalogOrder)
        rebuildRows()
    }

    func setCatalog(_ def: CatalogDef, visible: Bool) {
        if visible { settings.hiddenCatalogs.remove(def.key) } else { settings.hiddenCatalogs.insert(def.key) }
        rebuildRows()
    }

    /// The hero's catalog half: titles with artwork from the first rows that have any.
    private func loadHeroes() async {
        var picked: [Meta] = []
        for row in rows.prefix(4) {
            await row.loadIfNeeded(client)
            picked += row.items.filter { $0.background != nil }.prefix(3)
            if picked.count >= 6 { break }
        }
        heroCatalog = Array(picked.prefix(6))
        deriveHeroes()
        ambientImage = heroes.first?.background
        // Logos and cast usually only come with the full meta.
        await withTaskGroup(of: Meta?.self) { group in
            for h in heroCatalog { group.addTask { await self.fullMeta(h) } }
            for await full in group {
                guard let full, let i = heroCatalog.firstIndex(where: { $0.id == full.id }) else { continue }
                heroCatalog[i] = heroCatalog[i].merged(with: full)
                deriveHeroes()
            }
        }
    }

    /// The hero's personal half: the strongest recommendations, one per watched title they
    /// come from, that have a backdrop once their full details are in (a related title
    /// often arrives with a poster only).
    func refreshHeroPicks() async {
        let candidates = Self.distinctReasons(recommendations.filter { isHeroCandidate($0.meta) }, limit: 8)
        var full: [String: Meta] = [:]
        await withTaskGroup(of: Meta?.self) { group in
            for c in candidates { group.addTask { await self.fullMeta(c.meta) } }
            for await m in group { if let m { full[m.id] = m } }
        }
        heroPicks = candidates.compactMap { c in
            let m = full[c.meta.id].map { c.meta.merged(with: $0) } ?? c.meta
            return m.background == nil ? nil : Recommendation(meta: m, because: c.because)
        }
        deriveHeroes()
    }

    /// Rebuilds the carousel from its two halves. Picks are checked again here: the
    /// recommendations can be a few hours old, and since then you may have watched,
    /// rated or hidden one.
    func deriveHeroes() {
        let picks = settings.showRecommendations ? heroPicks.filter { isHeroCandidate($0.meta) } : []
        let blended = Self.blendHeroes(catalog: heroCatalog, picks: picks)
        heroes = blended.map(\.meta)
        heroReasons = Dictionary(blended.compactMap { b in b.because.map { (b.meta.id, $0) } }, uniquingKeysWith: { a, _ in a })
    }

    /// Not watched, rated, dropped or hidden.
    func isHeroCandidate(_ m: Meta) -> Bool {
        if watch.isDropped(m.id) || watch.isNotInterested(m.id) || watch.rating(for: m.id) != nil { return false }
        let watched = watch.watchHistory.map(\.title) + watch.history.map(\.title)
        let name = Self.normalizedName(m.name)
        return !watched.contains { $0.id == m.id || Self.normalizedName($0.name) == name }
    }

    /// The first recommendation from each watched title, in order, up to `limit`.
    nonisolated static func distinctReasons(_ recs: [Recommendation], limit: Int) -> [Recommendation] {
        var seen = Set<String>()
        return Array(recs.filter { seen.insert($0.because).inserted }.prefix(limit))
    }

    /// The carousel: catalog titles with up to `personal` picks in every other slot from the
    /// second on, so the first slide (the one on screen while recommendations build) never
    /// changes. Picks come one per watched title; nothing shows twice, matched by id or by
    /// name (a catalog and a related list can use different ids for one show). Either
    /// half fills the other's empty slots.
    nonisolated static func blendHeroes(catalog: [Meta], picks: [Recommendation], limit: Int = 6, personal: Int = 3)
        -> [(meta: Meta, because: String?)] {
        var ids = Set<String>(), names = Set<String>()
        func fresh(_ m: Meta) -> Bool {
            let n = normalizedName(m.name)
            guard !ids.contains(m.id), n.isEmpty || !names.contains(n) else { return false }
            ids.insert(m.id); if !n.isEmpty { names.insert(n) }
            return true
        }
        // The catalog goes first: a pick that's already in it is the one dropped, so a
        // slide on screen never disappears when the picks arrive.
        let theirs = catalog.filter { fresh($0) }
        let mine = distinctReasons(picks.filter { fresh($0.meta) }, limit: personal)
        var out: [(meta: Meta, because: String?)] = []
        var c = 0, p = 0
        while out.count < limit, c < theirs.count || p < mine.count {
            let personalSlot = out.count % 2 == 1
            if (personalSlot || c >= theirs.count), p < mine.count {
                out.append((mine[p].meta, mine[p].because)); p += 1
            } else {
                out.append((theirs[c], nil)); c += 1
            }
        }
        return out
    }

    func fullMeta(_ preview: Meta) async -> Meta? {
        await meta(id: preview.id, type: preview.type, preview: preview, mustBeFresh: false)
    }

    /// `mustBeFresh` waits for a refresh of details that have expired; otherwise the
    /// earlier copy comes back at once and the refresh happens behind it.
    func fullMeta(type: String, id: String, mustBeFresh: Bool = false) async -> Meta? {
        await meta(id: id, type: type, preview: nil, mustBeFresh: mustBeFresh)
    }

    private func meta(id: String, type: String, preview: Meta?, mustBeFresh: Bool) async -> Meta? {
        if let m = cachedMeta(id) { return m }
        if !mustBeFresh, let stale = cachedMeta(id, allowStale: true) {
            _ = fetchMeta(id: id, type: type, preview: preview)
            return stale
        }
        return await fetchMeta(id: id, type: type, preview: preview).value
    }

    /// One request per title, however many things are waiting for it.
    private func fetchMeta(id: String, type: String, preview: Meta?) -> Task<Meta?, Never> {
        if let running = metaFetches[id] { return running }
        let task = Task<Meta?, Never> { [client] in
            defer { metaFetches[id] = nil; partialMeta[id] = nil }
            guard let client else { return nil }
            // The English title is a nicety; the details shouldn't wait long for it.
            async let title = withinTime(3, fallback: nil) { await SearchService.imdbTitle(id) }
            // Couldn't refresh (offline, addon down): the copy from earlier is better than nothing.
            guard var full = try? await client.meta(type: type, id: id) else {
                return cachedMeta(id, allowStale: true)
            }
            // The addon names some titles by their original title; IMDb's is the English one.
            if let t = await title { full.name = t }
            let base = preview?.merged(with: full) ?? full
            partialMeta[id] = base
            var (merged, complete) = await addingMissingAnimeSeasons(base)
            // Anime episodes' real broadcast times; the details shouldn't wait long for them.
            let found = merged
            let airTimes = await withinTime(3, fallback: [String: Date]()) { await DiscoveryService.animeAirTimes(for: found) }
            for i in merged.videos.indices { if let t = airTimes[merged.videos[i].id] { merged.videos[i].released = t } }
            // A season that didn't come in time: kept for two minutes instead of an hour,
            // so it's asked for again soon (the addon will usually have it ready by then).
            metaCache[id] = (merged, complete ? Date() : Date().addingTimeInterval(-3600 + 120))
            return merged
        }
        metaFetches[id] = task
        return task
    }

    /// IMDb-keyed listings of anime often stop at the first season while anime databases
    /// already have the next (The Ramparts of Ice: Season 2 is its own MyAnimeList entry).
    /// Seasons with no episodes here are filled from the addon's anime entry for them,
    /// numbered as that season with IMDb-style ids, so streams resolve the same way.
    /// The seasons are asked for all at once, each given `Self.seasonWait` seconds (the
    /// addon can take that long building a big franchise the first time); `complete` is
    /// false when one didn't make it.
    private func addingMissingAnimeSeasons(_ meta: Meta) async -> (meta: Meta, complete: Bool) {
        guard meta.isSeriesLike, let imdb = meta.imdbId, meta.id.hasPrefix("tt"), let client,
              meta.isAnimeLike || meta.genres.contains(where: { $0.lowercased() == "animation" }) else { return (meta, true) }
        let have = Set(meta.videos.compactMap(\.season))
        let missing = await DiscoveryService.animeSeasons(imdb: imdb).filter { !have.contains($0.key) }
        guard !missing.isEmpty else { return (meta, true) }
        var entries: [Int: Meta] = [:]
        var complete = true
        await withTaskGroup(of: (Int, Meta?, Bool).self) { group in
            for (season, mal) in missing {
                group.addTask {
                    // nil, false: it didn't answer in time; nil, true: it answered, with nothing.
                    let r: (Meta?, Bool) = await withinTime(Self.seasonWait, fallback: (nil, false)) {
                        ((try? await client.meta(type: "anime", id: "mal:\(mal)")) ?? nil, true)
                    }
                    return (season, r.0, r.1)
                }
            }
            for await (season, entry, answered) in group {
                if !answered { complete = false }
                if let entry { entries[season] = entry }
            }
        }
        var added: [Video] = []
        for season in entries.keys.sorted() {
            for v in entries[season]!.videos where (v.season ?? 1) > 0 {
                var ep = v
                ep.season = season
                if let e = v.episode { ep.id = "\(imdb):\(season):\(e)" }
                added.append(ep)
            }
        }
        guard !added.isEmpty else { return (meta, complete) }
        var m = meta
        var seen = Set(m.videos.map(\.id))
        m.videos += added.filter { seen.insert($0.id).inserted }
        return (m, complete)
    }

    /// How long a missing season may take (see `addingMissingAnimeSeasons`).
    nonisolated static let seasonWait: Double = 6

    func streams(for meta: Meta, video: Video?) async throws -> [StreamItem] {
        guard let client else { return [] }
        return try await client.streams(type: meta.type, videoId: video?.id ?? meta.id)
    }

    // MARK: Getting a title page ready

    /// Hidden from Continue Watching for this session (right-click → Hide).
    @ObservationIgnored var hiddenNewEpisodes: Set<String> = []

    @ObservationIgnored private var warmTask: Task<Void, Never>?

    /// On hovering a poster: fetch the title's details and decode its full-size background
    /// and logo, so its page opens already sharp. Only the latest hover is worked on.
    func warmDetail(_ preview: Meta) {
        warmTask?.cancel()
        warmTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let full = await fullMeta(preview), !Task.isCancelled else { return }
            if let bg = full.background ?? preview.background { ImagePipeline.shared.prefetch([bg], maxPixel: 2600) }
            if let logo = full.logo { ImagePipeline.shared.prefetch([logo], maxPixel: 900) }
        }
    }

    // MARK: Navigation

    func open(_ meta: Meta) { routes.append(.detail(meta)) }
    func open(_ catalog: CatalogDef) { routes.append(.catalog(catalog)) }
    func open(_ person: CastMember, context: String? = nil) { routes.append(.person(person, context: context)) }
    func openCalendar() { routes.append(.calendar) }
    /// The calendar, scrolled to the week of `day`.
    func openCalendar(day: Date) {
        calendarDay = day
        if routes.last != .calendar { routes.append(.calendar) }
    }
    /// A title's page, unless it's the page already showing.
    func show(_ meta: Meta) {
        if case .detail(let current)? = routes.last, current.id == meta.id { return }
        open(meta)
    }
    func back() { _ = routes.popLast() }

    /// Opens the page straight away with what's saved; it fills in as the details arrive.
    func open(_ saved: SavedTitle) {
        if case .detail(let current)? = routes.last, current.id == saved.id { return }
        if let preview = Meta.preview(of: saved) { open(preview) }
    }
}

struct Recommendation: Identifiable {
    let meta: Meta
    /// The watched title that led here, for "Because you watched …".
    let because: String
    var id: String { meta.id }
}

struct UpcomingEpisode: Identifiable {
    let meta: Meta
    let video: Video
    var runtime: Int?
    var id: String { video.id }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

struct PreparedStreams {
    let streams: [StreamItem]
    let matcher: EpisodeMatcher
}

func formatRemaining(_ seconds: Double) -> String {
    let m = Int(seconds / 60)
    return m >= 60 ? "\(m / 60)h \(m % 60)m" : "\(max(1, m))m"
}

func formatClock(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "--:--" }
    let s = Int(seconds)
    return s >= 3600
        ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
        : String(format: "%d:%02d", s / 60, s % 60)
}

/// The ways files tag one language (ISO 639-2, its two-letter code, other spellings), for
/// mpv's `alang`.
func languageCodes(_ code: String) -> [String] {
    var codes = [code]
    if let two = Locale.LanguageCode(code).identifier(.alpha2) { codes.append(two) }
    switch code {
    case "chi", "zho": codes += ["zho", "chi", "zh", "cmn"]
    case "fil", "tgl": codes += ["fil", "tgl", "tl"]
    case "fre", "fra": codes += ["fra", "fre"]
    case "ger", "deu": codes += ["deu", "ger"]
    case "dut", "nld": codes += ["nld", "dut"]
    case "per", "fas": codes += ["fas", "per"]
    case "rum", "ron": codes += ["ron", "rum"]
    case "gre", "ell": codes += ["ell", "gre"]
    case "cze", "ces": codes += ["ces", "cze"]
    default: break
    }
    var seen = Set<String>()
    return codes.filter { seen.insert($0).inserted }
}

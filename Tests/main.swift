// Checks for Encore's pure logic and its on-disk stores. Built and run by
// scripts/test.sh: every source file except the app's entry point, plus this file.
// Nothing here touches the network, the real library, or the user's settings.
import Foundation

var failures = 0
var checks = 0

func expect(_ condition: @autoclosure () -> Bool, _ what: String, file: StaticString = #file, line: UInt = #line) {
    checks += 1
    if !condition() {
        failures += 1
        print("  FAIL \(what)  (\(file):\(line))")
    }
}

func expectEqual<T: Equatable>(_ a: T, _ b: T, _ what: String, file: StaticString = #file, line: UInt = #line) {
    checks += 1
    if a != b {
        failures += 1
        print("  FAIL \(what): got \(a), expected \(b)  (\(file):\(line))")
    }
}

func section(_ name: String, _ body: () throws -> Void) {
    print(name)
    do { try body() } catch { failures += 1; print("  FAIL threw \(error)") }
}

func decode<T: Decodable>(_ json: String, as: T.Type = T.self) -> T {
    try! JSONDecoder().decode(T.self, from: Data(json.utf8))
}

func stream(_ filename: String, url: String? = nil, group: String? = nil, size: Int64? = nil, name: String? = nil) -> StreamItem {
    var hints: [String: Any] = ["filename": filename]
    if let group { hints["bingeGroup"] = group }
    if let size { hints["videoSize"] = size }
    var obj: [String: Any] = ["url": url ?? "https://example.invalid/\(filename)", "behaviorHints": hints]
    if let name { obj["name"] = name }
    return try! JSONDecoder().decode(StreamItem.self, from: JSONSerialization.data(withJSONObject: obj))
}

func tempDir() -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("encore-tests-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

func files(in dir: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
}

// MARK: Versions and checksums

section("Calendar days") {
    var ny = Calendar(identifier: .gregorian); ny.timeZone = TimeZone(identifier: "America/New_York")!
    let iso = ISO8601DateFormatter()
    // A date-only air date (midnight UTC) stays on its day, not the evening before.
    let dateOnly = iso.date(from: "2026-12-17T00:00:00Z")!
    expect(CalendarView.isDateOnly(dateOnly), "midnight UTC is a date without a time")
    expectEqual(ny.component(.day, from: CalendarView.airDay(dateOnly, calendar: ny)), 17, "date-only keeps its day")
    // A timed one is the day it airs here.
    let timed = iso.date(from: "2026-12-10T14:45:00Z")!
    expect(!CalendarView.isDateOnly(timed), "a real air time")
    expectEqual(ny.component(.day, from: CalendarView.airDay(timed, calendar: ny)), 10, "timed: local day")
    let w = AppState.calendarWindow(now: timed, calendar: ny)
    expect(w.contains(iso.date(from: "2026-12-01T12:00:00Z")!), "covers last week")
    expect(w.contains(iso.date(from: "2027-01-15T12:00:00Z")!), "and five weeks out")
    expect(!w.contains(iso.date(from: "2027-02-15T12:00:00Z")!), "not beyond")
}

section("Next episode countdown") {
    var ny = Calendar(identifier: .gregorian); ny.timeZone = TimeZone(identifier: "America/New_York")!
    let iso = ISO8601DateFormatter()
    let now = iso.date(from: "2026-12-11T15:00:00Z")! // Thu Dec 11, 10 AM in New York
    func c(_ s: String) -> AirCountdown { AirCountdown.until(iso.date(from: s)!, now: now, calendar: ny) }
    expectEqual(c("2026-12-14T14:00:00Z"), AirCountdown(lead: "Next episode in", number: "3", unit: "days"), "three days out")
    expectEqual(c("2026-12-12T14:00:00Z").unit, "Tomorrow", "tomorrow morning")
    expectEqual(c("2026-12-11T20:00:00Z"), AirCountdown(lead: "Next episode in", number: "5", unit: "hours"), "later today, in hours")
    expectEqual(c("2026-12-11T15:20:00Z"), AirCountdown(lead: "Next episode in", number: "20", unit: "minutes"), "within the hour")
    expectEqual(c("2026-12-11T16:00:00Z").unit, "hour", "one hour, singular")
    // Late at night, an early-morning episode is hours away, not "tomorrow".
    let late = iso.date(from: "2026-12-12T04:00:00Z")! // 11 PM
    expectEqual(AirCountdown.until(iso.date(from: "2026-12-12T11:00:00Z")!, now: late, calendar: ny).unit, "hours", "overnight in hours")
    // Date-only: whole days on the day it names.
    expectEqual(c("2026-12-12T00:00:00Z").unit, "Tomorrow", "date-only tomorrow")
    expectEqual(c("2026-12-18T00:00:00Z").number, "7", "date-only a week out")
    expect(!AirCountdown.when(iso.date(from: "2026-12-18T00:00:00Z")!, calendar: ny).contains(" at "), "date-only shows no time")
    expect(AirCountdown.when(iso.date(from: "2026-12-14T14:00:00Z")!, calendar: ny).contains(" at "), "timed shows the time")
    func v(_ json: String) -> Video { try! JSONDecoder().decode(Video.self, from: Data(json.utf8)) }
    expectEqual(AirCountdown.episodeLine(v(#"{"id":"a","title":"The Banquet","season":3,"episode":11}"#)), "S3 · E11 · The Banquet", "number and name")
    expectEqual(AirCountdown.episodeLine(v(#"{"id":"a","title":"Episode 11","season":3,"episode":11}"#)), "S3 · E11", "generic name left off")
}

section("New episodes after a remote check-off") {
    func v(_ s: Int, _ e: Int) -> Video {
        try! JSONDecoder().decode(Video.self, from: Data("{\"id\":\"tt1:\(s):\(e)\",\"title\":\"\",\"season\":\(s),\"episode\":\(e)}".utf8))
    }
    let eps = [v(0, 1), v(1, 1), v(2, 8), v(2, 9), v(2, 10), v(2, 11)]
    let watched: Set = ["tt1:1:1", "tt1:2:8", "tt1:2:9", "tt1:2:10"]
    // The Ramparts of Ice: the entry stayed on 2:9, but 2:10 was checked off from Simkl.
    expectEqual(AppState.furthestWatched(eps, entry: "tt1:2:9", isWatched: watched.contains)?.id, "tt1:2:10", "furthest watched, not the entry")
    expectEqual(AppState.furthestWatched(eps, entry: "tt1:2:9", isWatched: { _ in false })?.id, "tt1:2:9", "the entry when nothing else")
    expectEqual(AppState.furthestWatched(eps, entry: "tt1:1:1", isWatched: { $0 == "tt1:0:1" })?.id, "tt1:1:1", "specials don't count")
}

section("Versions behind") {
    let tags = ["1.0.31", "1.0.30", "1.0.29", "1.0.14", "1.0.13", "1.0.12"]
    expectEqual(Updater.versionsBehind(tags, current: "1.0.13"), 4, "counts only newer releases")
    expectEqual(Updater.versionsBehind(tags, current: "1.0.30"), 1, "one behind")
    expectEqual(Updater.versionsBehind(["1.0.31", "1.0.31"], current: "1.0.2"), 1, "duplicates count once")
    expectEqual(Updater.version(of: "v1.0.31"), "1.0.31", "tag to version")
    expect(Updater.isTranslocated("/private/var/folders/x1/T/AppTranslocation/3F2A-11/d/Encore.app"), "translocated copy is spotted")
    expect(!Updater.isTranslocated("/Applications/Encore.app"), "Applications copy isn't translocated")

    expectEqual(Updater.Release(version: "1.0.31", notes: "", zip: URL(string: "https://x")!, sha256: nil, behind: 18).behindText, "18 versions behind", "plural")
    expectEqual(Updater.Release(version: "1.0.31", notes: "", zip: URL(string: "https://x")!, sha256: nil).behindText, "1 version behind", "singular")
}

section("Continue Watching: one card per episode") {
    func entry(_ id: String, _ name: String, _ video: String, s: Int?, e: Int?, at: Double) -> WatchEntry {
        let json = #"{"title":{"id":"\#(id)","name":"\#(name)","type":"series"},"videoId":"\#(video)","season":\#(s.map(String.init) ?? "null"),"episode":\#(e.map(String.init) ?? "null"),"position":53,"duration":1500,"updatedAt":\#(at)}"#
        return try! JSONDecoder().decode(WatchEntry.self, from: Data(json.utf8))
    }
    let anime = entry("mal:59978", "Frieren: Beyond Journey's End", "tt22248376:1:2", s: 1, e: 2, at: 200)
    let imdb = entry("tt22248376", "Frieren: Beyond Journey's End", "tt22248376:1:2", s: 1, e: 2, at: 100)
    let kitsu = entry("kitsu:1", "Frieren: Beyond Journey's End", "kitsu:1:2", s: 1, e: 2, at: 50)
    let other = entry("tt1", "Blue Box", "tt1:2:6", s: 2, e: 6, at: 150)
    let row = AppState.oneCardPerEpisode([anime, other, imdb, kitsu])
    expectEqual(row.map(\.title.id), ["mal:59978", "tt1"], "the same episode under other ids shows once, the most recent")
}

section("Streams that didn't work") {
    let first = stream("Show.S01E01.mkv", url: "https://x.invalid/token-a", size: 1_000, name: "Comet 1080p")
    let refetched = stream("Show.S01E01.mkv", url: "https://x.invalid/token-b", size: 1_000, name: "Comet 1080p")
    let other = stream("Show.S01E01.720p.mkv", url: "https://x.invalid/token-c", size: 500, name: "Comet 720p")
    let a = Set(AppState.failureKeys(first)), b = Set(AppState.failureKeys(refetched))
    expect(!a.isDisjoint(with: b), "the same file under a fresh link is still recognized")
    expect(a.isDisjoint(with: Set(AppState.failureKeys(other))), "a different file isn't")
    expect(!PlaybackProblem.sourceFailed("HTTP 404").blamesStream, "a failed switch doesn't blame the stream still playing")
    expect(PlaybackProblem.streamStopped(at: 60).blamesStream && PlaybackProblem.couldNotPlay.blamesStream, "a stop or a dead file blames the stream playing")
}

section("Next to watch") {
    func ep(_ e: Int) -> Video {
        try! JSONDecoder().decode(Video.self, from: Data(#"{"id":"bb:2:\#(e)","title":"x","season":2,"episode":\#(e)}"#.utf8))
    }
    let eps = (1...10).map(ep)
    let watched: Set = ["bb:2:4", "bb:2:5"]
    expectEqual(AppState.nextToWatch(eps, finishedEntry: "", isWatched: watched.contains)?.id, "bb:2:6", "after the furthest watched")
    expectEqual(AppState.nextToWatch(eps, finishedEntry: "bb:2:9", isWatched: watched.contains)?.id, "bb:2:10", "a finished entry counts")
    expectEqual(AppState.nextToWatch(eps, finishedEntry: "", isWatched: { _ in false })?.id, "bb:2:1", "nothing watched: the first")
    expect(AppState.nextToWatch(eps, finishedEntry: "bb:2:10", isWatched: watched.contains) == nil, "after the last: none")
}

section("Upcoming without repeats") {
    func meta(_ id: String) -> Meta {
        try! JSONDecoder().decode(Meta.self, from: Data(#"{"id":"\#(id)","type":"series","name":"The Apothecary Diaries"}"#.utf8))
    }
    func video(_ id: String, _ e: Int) -> Video {
        try! JSONDecoder().decode(Video.self, from: Data(#"{"id":"\#(id)","title":"x","season":3,"episode":\#(e)}"#.utf8))
    }
    let a = UpcomingEpisode(meta: meta("tt26743760"), video: video("tt26743760:3:12", 12))
    let sameId = UpcomingEpisode(meta: meta("tt26743760"), video: video("tt26743760:3:12", 12))
    let otherId = UpcomingEpisode(meta: meta("kitsu:46474"), video: video("kitsu:46474:12", 12))
    let next = UpcomingEpisode(meta: meta("tt26743760"), video: video("tt26743760:3:13", 13))
    expectEqual(AppState.uniqueEpisodes([a, sameId]).count, 1, "same episode id once")
    expectEqual(AppState.uniqueEpisodes([a, otherId]).count, 1, "same show under another id once")
    expectEqual(AppState.uniqueEpisodes([a, next]).count, 2, "different episodes both kept")
}

section("Player control size") {
    expect(ScreenScale.factor(width: 1512, height: 945) < 1.01, "laptop full screen: as designed")
    expectEqual(ScreenScale.factor(width: 2560, height: 1440), 1.5, "27-inch full screen: half again")
    expect(abs(ScreenScale.factor(width: 1920, height: 1080) - 1.15) < 0.01, "1080p: a little bigger")
    expectEqual(ScreenScale.factor(width: 2400, height: 850), 1, "wide but short: as designed")
    expectEqual(ScreenScale.factor(width: 6000, height: 4000), 1.5, "never more than half again")
}

section("Episode lengths") {
    expectEqual(DiscoveryService.EpisodeDetails.exactMinutes(47), 47, "a real length is kept")
    expectEqual(DiscoveryService.EpisodeDetails.exactMinutes(60), nil, "an hour slot is dropped")
    expectEqual(DiscoveryService.EpisodeDetails.exactMinutes(30), nil, "a half-hour slot is dropped")
    expectEqual(DiscoveryService.EpisodeDetails.exactMinutes(nil), nil, "no length stays none")
    var lengths = DiscoveryService.EpisodeDetails()
    lengths.runtimes["1:2"] = 52
    expectEqual(lengths.minutes(season: 1, episode: 2), 52, "the episode's own length")
    expectEqual(lengths.minutes(season: 1, episode: 3), nil, "no stand-in for a missing one")
}

section("HTML entities in metadata") {
    expectEqual("Jun&apos;ya Ellis".htmlEntitiesDecoded, "Jun'ya Ellis", "&apos;")
    expectEqual("Tom &amp; Jerry &#39;s &#x27;x&#x27;".htmlEntitiesDecoded, "Tom & Jerry 's 'x'", "&amp; and numeric")
    expectEqual("AT&T & co; R&D".htmlEntitiesDecoded, "AT&T & co; R&D", "bare ampersands stay")
    expectEqual("&bogus; &#xZZ;".htmlEntitiesDecoded, "&bogus; &#xZZ;", "unknown entities stay")
    let json = #"{"id":"tt1","type":"series","name":"Fool Night","app_extras":{"cast":[{"name":"Jun&apos;ya Ellis","character":"A&amp;B"}]}}"#
    let m = try! JSONDecoder().decode(Meta.self, from: Data(json.utf8))
    expectEqual(m.cast.first?.name, "Jun'ya Ellis", "cast names decoded")
    expectEqual(m.cast.first?.character, "A&B", "characters decoded")
}

section("Up Next words") {
    func v(_ title: String, _ s: Int?, _ e: Int?) -> Video {
        var o: [String: Any] = ["id": "x", "title": title]
        if let s { o["season"] = s }
        if let e { o["episode"] = e }
        return try! JSONDecoder().decode(Video.self, from: JSONSerialization.data(withJSONObject: o))
    }
    func w(_ x: Video) -> String { let r = PlayerView.upNextWords(x); return r.label + " | " + r.title }
    expectEqual(w(v("Starting Line", 2, 13)), "Next episode · S2 · E13 | Starting Line", "named: number shares the label line")
    expectEqual(w(v("", 2, 13)), "Next episode | Season 2, Episode 13", "no name: the number is the title")
    expectEqual(w(v("Episode 13", 2, 13)), "Next episode | Season 2, Episode 13", "a placeholder name counts as none")
    expectEqual(w(v("Pilot", 0, 3)), "Next episode · E3 | Pilot", "specials: episode only")
    expectEqual(w(v("", nil, 5)), "Next episode | Episode 5", "no season")
    expectEqual(PlayerView.upNextLift(height: 1080), 135, "an eighth of the way up")
    expectEqual(PlayerView.upNextLift(height: 240), 40, "never at the very edge")
}

section("Anime backdrops") {
    func id(_ s: String) -> String? { BackdropSwap.imdbId(inMetahubBackdrop: URL(string: s)!) }
    expect(id("https://images.metahub.space/background/medium/tt2703720/img") == "tt2703720", "metahub backdrop: its IMDb id")
    expect(id("https://images.metahub.space/background/large/tt0944947/img") == "tt0944947", "any size")
    expect(id("https://images.metahub.space/poster/medium/tt2703720/img") == nil, "posters stay as they are")
    expect(id("https://artworks.thetvdb.com/banners/fanart/original/267435-7.jpg") == nil, "other hosts untouched")
    // SNAFU in ARM: season 1 is MyAnimeList 14813; OVAs (season 0) don't count.
    let snafu: [(mal: Int?, media: String?, season: Int?)] = [(14813, "TV", 1), (18753, "OVA", 0), (23847, "TV", 2), (39547, "TV", 3)]
    expect(DiscoveryService.firstSeasonMAL(snafu) == 14813, "first TV season's entry")
    expect(DiscoveryService.firstSeasonMAL([(23847, "TV", 2), (14813, "TV", 1)]) == 14813, "whatever the order")
    expect(DiscoveryService.firstSeasonMAL([(5114, nil, nil)]) == 5114, "no seasons marked: the entry there is")
    expect(DiscoveryService.firstSeasonMAL([]) == nil, "no entries: not anime")
}

section("Hero blend") {
    func m(_ id: String, _ name: String? = nil) -> Meta { Meta(id: id, type: "series", name: name ?? id.uppercased()) }
    func r(_ id: String, _ because: String, _ name: String? = nil) -> Recommendation { Recommendation(meta: m(id, name), because: because) }
    let catalog = ["c1", "c2", "c3", "c4", "c5", "c6"].map { m($0) }
    let ids = { (b: [(meta: Meta, because: String?)]) in b.map(\.meta.id) }

    expect(ids(AppState.blendHeroes(catalog: catalog, picks: [])) == ["c1", "c2", "c3", "c4", "c5", "c6"], "no picks: catalog only")
    let mixed = AppState.blendHeroes(catalog: catalog, picks: [r("p1", "A"), r("p2", "B"), r("p3", "C"), r("p4", "D")])
    expect(ids(mixed) == ["c1", "p1", "c2", "p2", "c3", "p3"], "picks every other slot from the second, at most 3")
    expect(mixed[1].because == "A" && mixed[0].because == nil, "picks carry their reason")
    expect(ids(AppState.blendHeroes(catalog: catalog, picks: [r("p1", "A"), r("p2", "A"), r("p3", "B")])) == ["c1", "p1", "c2", "p3", "c3", "c4"],
           "one pick per watched title")
    expect(ids(AppState.blendHeroes(catalog: catalog, picks: [r("p1", "A", "C2")])) == ["c1", "c2", "c3", "c4", "c5", "c6"],
           "same show under another id isn't shown twice (the catalog's copy stays)")
    expect(ids(AppState.blendHeroes(catalog: catalog, picks: [r("p1", "A", "C1"), r("p2", "B")]))[0] == "c1",
           "a pick matching the first slide doesn't replace it")
    expect(ids(AppState.blendHeroes(catalog: [m("c1")], picks: [r("p1", "A"), r("p2", "B")])) == ["c1", "p1", "p2"],
           "thin catalog: picks fill in")
    expect(ids(AppState.blendHeroes(catalog: [], picks: [])).isEmpty, "nothing at all: empty")
}

section("Caption placement") {
    expect(MPVController.subtitleMargin(covered: 0, height: 900) == MPVController.restingSubtitleMargin, "nothing covering: at rest")
    expect(MPVController.subtitleMargin(covered: 110, height: 720) == 110, "110 pt of a 720 pt view: 110 units")
    expect(MPVController.subtitleMargin(covered: 110, height: 1440) == 55, "scales with the view")
    expect(MPVController.subtitleMargin(covered: 110, height: 3000) == MPVController.restingSubtitleMargin, "never below rest")
    expect(MPVController.subtitleMargin(covered: 110, height: 0) == MPVController.restingSubtitleMargin, "no height yet: at rest")
}

section("Subtitle fonts") {
    let log = "fontselect: Using default font family: (Noto Sans, 700, 0) -> EncoreSans-Bold, 0, EncoreSans-Bold"
    expect(SubtitleFonts.missingFamily(inLog: log) == "Noto Sans", "reads the missing font")
    expect(SubtitleFonts.missingFamily(inLog: "fontselect: (Trebuchet MS, 400, 0) -> TrebuchetMS, -1, TrebuchetMS") == nil, "a font that was found isn't missing")
    let header = """
    [Script Info]\r
    PlayResY: 360\r
    [V4+ Styles]\r
    Format: Name, Fontname, Fontsize, Bold\r
    Style: Default,Noto Sans,24,-1\r
    Style: Italics,Trebuchet MS,24,0\r
    Style: Sign_Default,Noto Sans,30,-1\r
    """
    let o = SubtitleFonts.plainOverrides(header: header, missing: ["noto sans"], font: "Encore Sans", fontSize: 38).components(separatedBy: ",")
    expect(o.contains("Default.Fontname=Encore Sans") && o.contains("Default.Bold=0"), "dialogue without its font: plain Encore Sans")
    expect(o.contains("Default.Fontsize=19.00"), "sized for the script's own height")
    expect(o.contains("Default.ScaleX=1") && o.contains("Default.ScaleY=1"), "at normal scale (a multiplier, not a percentage)")
    expect(!o.contains { $0.hasPrefix("Italics.") }, "dialogue that has its font is left alone")
    expect(!o.contains { $0.hasPrefix("Sign_Default.") }, "signs are left alone")
    expect(["Default Above", "Gen_Italics_top", "Internal", "Overlap", "Narrator", "Subtitle"].allSatisfy(SubtitleFonts.isDialogue), "releases' names for dialogue")
    expect(!["Cart_Main", "Cart_EpTitle", "Credits", "Song_Main", "5-normal"].contains(where: SubtitleFonts.isDialogue), "signs, songs and credits aren't dialogue")
    expect(SubtitleFonts.plainOverrides(header: header, missing: [], font: "Encore Sans", fontSize: 38) == "", "nothing missing: no overrides")
}

section("Applications folder") {
    let folders = [URL(fileURLWithPath: "/Applications"), URL(fileURLWithPath: "/Users/me/Applications")]
    func decide(_ path: String, installed: [(url: URL, version: String)] = []) -> ApplicationsFolder.Decision {
        ApplicationsFolder.decide(app: URL(fileURLWithPath: path), folders: folders, installed: installed, version: "1.2.0")
    }
    let there = URL(fileURLWithPath: "/Applications/Encore.app")
    expect(decide("/Applications/Encore.app") == .run, "in Applications: runs")
    expect(decide("/Applications/Video/Encore.app") == .run, "in a folder inside it: runs")
    expect(decide("/Users/me/Applications/Encore.app") == .run, "in the user's own Applications: runs")
    expect(decide("/Users/me/Downloads/Encore.app") == .offerMove, "in Downloads: offers to move")
    expect(decide("/Applications Old/Encore.app") == .offerMove, "a folder that only starts the same doesn't count")
    expect(decide("/Users/me/Downloads/Encore.app", installed: [(there, "1.1.9")]) == .offerMove, "an older one installed: replaces it")
    expect(decide("/Users/me/Downloads/Encore.app", installed: [(there, "1.2.0")]) == .openInstalled(there), "already installed: opens that one")
    expect(decide("/Users/me/Downloads/Encore.app", installed: [(there, "1.3.0")]) == .openInstalled(there), "a newer one installed: never replaced")
}

section("Updater.isNewer") {
    expect(Updater.isNewer("1.10.0", than: "1.9.2"), "1.10.0 > 1.9.2")
    expect(!Updater.isNewer("1.9.2", than: "1.10.0"), "1.9.2 < 1.10.0")
    expect(!Updater.isNewer("1.0.10", than: "1.0.10"), "same version isn't newer")
    expect(Updater.isNewer("2", than: "1.9.9"), "short version")
    expect(!Updater.isNewer("1.0", than: "1.0.0"), "1.0 == 1.0.0")
    expect(Updater.isNewer("1.0.1", than: "1.0"), "1.0.1 > 1.0")
}

section("Updater.sha256") {
    let dir = tempDir()
    let file = dir.appendingPathComponent("abc.bin")
    try Data("abc".utf8).write(to: file)
    expectEqual(try Updater.sha256(of: file), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", "SHA-256 of \"abc\"")
    let big = dir.appendingPathComponent("big.bin")
    try Data(repeating: 0x61, count: 3_000_000).write(to: big) // spans several read chunks
    let again = try Updater.sha256(of: big)
    expectEqual(again.count, 64, "hex length")
    expectEqual(again, try Updater.sha256(of: big), "stable across reads")
    let small = try Updater.sha256(of: file)
    expect(again != small, "different files differ")
}

// MARK: Stream checks

section("StreamProbe.errorVideoReason") {
    func reason(_ s: String) -> String? { StreamProbe.errorVideoReason(URL(string: s)!) }
    expectEqual(reason("https://aio.example/static/download_failed.mp4"), "Debrid download failed", "AIOStreams failure clip")
    expectEqual(reason("https://aio.example/static/downloading.mp4"), "Not cached yet (debrid is still downloading it)", "still downloading")
    expectEqual(reason("https://torrentio.example/videos/failed_rar_v2.mp4"), "Release is a RAR archive", "Torrentio clip")
    expect(reason("https://aio.example/static/something_new.mp4")?.contains("something_new") == true, "unknown clip is still an error")
    expect(reason("https://aio.example/static/200.mp4") == nil, "200.mp4 is not an error")
    expect(reason("https://cdn.example/files/Show.S01E01.mp4") == nil, "an ordinary mp4")
    expect(reason("https://cdn.example/static/Show.S01E01.mkv") == nil, "an mkv in /static")
}

// MARK: Reading file names

section("EpisodeMatcher.markers") {
    func m(_ s: String) -> (Int?, Int?, ClosedRange<Int>?) {
        let x = EpisodeMatcher.markers(in: s)
        return (x.season, x.episode, x.seasonRange)
    }
    expect(m("Show.S01E05.1080p.mkv") == (1, 5, nil), "S01E05")
    expect(m("Show S3 - 01 [1080p]") == (3, 1, nil), "S3 - 01")
    expect(m("Kaguya 2 - 01.mkv") == (2, 1, nil), "trailing season number")
    expect(m("[Group] Show - 05v2 [1080p].mkv") == (nil, 5, nil), "bare episode with version")
    expect(m("Show.S01-S03.Complete") == (nil, nil, 1...3), "season range")
    expect(m("Show Seasons 1 to 3") == (nil, nil, 1...3), "season range in words")
    expect(m("Show Season 2 Batch") == (2, nil, nil), "Season 2")
    expect(m("Show 2nd Season") == (2, nil, nil), "2nd Season")
    expect(m("Just A Movie 2019 1080p") == (nil, nil, nil), "no markers")
}

section("EpisodeMatcher.isMismatch") {
    let s1e1 = EpisodeMatcher(season: 1, episode: 1, foreignPhrases: ["the first kiss that never ends"])
    expect(!s1e1.isMismatch("Show.S01E01.mkv"), "the episode itself")
    expect(s1e1.isMismatch("Show.S02E01.mkv"), "another season")
    expect(s1e1.isMismatch("Show.S01E02.mkv"), "another episode")
    expect(s1e1.isMismatch("Kaguya 2 - 01.mkv"), "season 2 numbered in the name")
    expect(s1e1.isMismatch("Kaguya-sama - The First Kiss Never Ends - S01E01.mkv"), "another entry by its title")
    expect(!s1e1.isMismatch("Show.S01-S03.Complete"), "a pack covering the season")
    expect(s1e1.isMismatch("Show.S02-S03.Complete"), "a pack not covering it")
    expect(!s1e1.isMismatch("Show 1080p BluRay"), "nothing to go on")
    let s3e1 = EpisodeMatcher(season: 3, episode: 1, foreignPhrases: [], absoluteEpisode: 49)
    expect(!s3e1.isMismatch("Show - 49 [1080p].mkv"), "absolute numbering")
    expect(s3e1.isMismatch("Show - 48 [1080p].mkv"), "wrong absolute number")
    expect(!EpisodeMatcher.none.isMismatch("Show.S09E09.mkv"), "movies never mismatch")
}

section("StreamItem name checks") {
    expect(StreamItem.isExtraName("Show - OVA 1 [BD].mkv"), "OVA")
    expect(StreamItem.isExtraName("Show NCED 01"), "creditless ending")
    expect(StreamItem.isExtraName("Show.S01E00.Special.mkv"), "a special")
    expect(!StreamItem.isExtraName("Show.S01E01.1080p.mkv"), "regular episode")
    expect(stream("Movie.2160p.DV.WEB-DL.mkv").isDolbyVisionOnly, "DV without HDR")
    expect(!stream("Movie.2160p.DV.HDR10.WEB-DL.mkv").isDolbyVisionOnly, "DV with an HDR10 layer")
    expectEqual(stream("Movie.2160p.BluRay.REMUX.mkv").sourceTag, "Remux", "source tag prefers Remux")
    expectEqual(stream("Movie.1080p.WEB-DL.mkv").sourceTag, "WEB-DL", "WEB-DL")
}

// MARK: Ranking

section("StreamRanking.order") {
    let ep: Video = decode(#"{"id":"tt1:1:1","season":1,"episode":1,"title":"Pilot"}"#)
    let matcher = EpisodeMatcher(season: 1, episode: 1, foreignPhrases: [])
    func names(_ s: [StreamItem]) -> [String] { s.map { $0.filename ?? "?" } }
    func rank(_ s: [StreamItem], remembered: StreamChoice? = nil, group: String? = nil) -> [String] {
        names(StreamRanking.order(s, matcher: matcher, video: ep, videoId: ep.id, remembered: remembered, preferBingeGroup: group))
    }

    let a = stream("Show.S01E01.A.mkv", group: "A", size: 1_500_000_000)
    let b = stream("Show.S01E01.B.mkv", group: "B", size: 1_400_000_000)
    let wrongSeason = stream("Show.S02E01.mkv", size: 1_500_000_000)
    let ova = stream("Show.OVA.01.mkv", size: 700_000_000)
    let dv = stream("Show.S01E01.DV.mkv", size: 4_000_000_000)
    let pack = stream("Show.Complete.BluRay", size: 33_000_000_000)
    var torrentOnly = stream("Show.S01E01.torrent.mkv")
    torrentOnly.url = nil

    expectEqual(rank([a, b]), ["Show.S01E01.A.mkv", "Show.S01E01.B.mkv"], "the addon's order is kept")
    expectEqual(rank([wrongSeason, ova, dv, pack, a]),
                ["Show.S01E01.A.mkv", "Show.S01E01.DV.mkv", "Show.OVA.01.mkv", "Show.Complete.BluRay", "Show.S02E01.mkv"],
                "last resorts go last, worst last")
    expectEqual(rank([a, b], group: "B"), ["Show.S01E01.B.mkv", "Show.S01E01.A.mkv"], "the last episode's release group first")
    expectEqual(rank([a, b], remembered: StreamChoice(videoId: "tt1:1:9", url: nil, filename: nil, bingeGroup: "B")),
                ["Show.S01E01.B.mkv", "Show.S01E01.A.mkv"], "the group last used for the title")
    expectEqual(rank([a, b], remembered: StreamChoice(videoId: ep.id, url: b.url, filename: nil, bingeGroup: nil)),
                ["Show.S01E01.B.mkv", "Show.S01E01.A.mkv"], "the exact stream last played for this episode")
    expectEqual(rank([a, wrongSeason], remembered: StreamChoice(videoId: ep.id, url: wrongSeason.url, filename: nil, bingeGroup: nil)),
                ["Show.S01E01.A.mkv", "Show.S02E01.mkv"], "a remembered wrong file doesn't stick")
    expectEqual(rank([a, a, torrentOnly, b]), ["Show.S01E01.A.mkv", "Show.S01E01.B.mkv"], "duplicates and unplayable streams dropped")
    expectEqual(rank([]), [], "nothing in, nothing out")
}

section("CutoffRecovery") {
    func ending(_ p: Double, _ d: Double) -> Bool { CutoffRecovery.isRealEnding(position: p, duration: d) }
    expect(!ending(18, 90), "stopping at 18 of 90 s is a cutoff")
    expect(!ending(700, 1440), "mid-episode is a cutoff")
    expect(ending(1439, 1440), "the last second is the ending")
    expect(ending(1420, 1440), "within the last 2% is the ending")
    expect(!ending(1380, 1440), "a minute short of an episode's end is a cutoff")
    expect(ending(7100, 7200), "a film's credits stretch")
    expect(ending(12, 0), "no known duration can't be judged a cutoff")

    let first = CutoffRecovery.after(nil, position: 600)
    expectEqual(first.action, .retrySameStream, "the first cutoff retries the same stream")
    let second = CutoffRecovery.after(first, position: 601)
    expectEqual(second.action, .tryAnotherStream, "dying at the same spot moves on")
    let third = CutoffRecovery.after(second, position: 602)
    expectEqual(third.action, .tryAnotherStream, "a second other source")
    expectEqual(CutoffRecovery.after(third, position: 603).action, .giveUp, "then it stops trying")
    expectEqual(third.position, 600, "small gains don't reset the count")
    expectEqual(CutoffRecovery.after(third, position: 900), CutoffRecovery(position: 900, attempts: 1),
                "playing on for a while starts over")
}

section("Connection problems and downloads") {
    expect(StreamProbe.isConnectionProblem(.notConnectedToInternet), "offline")
    expect(StreamProbe.isConnectionProblem(.timedOut), "timed out")
    expect(StreamProbe.isConnectionProblem(.cannotConnectToHost), "refused")
    expect(!StreamProbe.isConnectionProblem(.badServerResponse), "a bad answer is the server's problem")
    expect(!StreamProbe.isConnectionProblem(.cancelled), "cancelled")
    expect(formatSpeed(12_300_000).hasSuffix("/s"), "speed unit")
    expect(formatSpeed(12_300_000).contains("12.3"), "speed value")
    expectEqual(formatTimeLeft(20), "under a minute left", "short")
    expectEqual(formatTimeLeft(5400), "1h 30m left", "long")

    var item = DownloadManager.Item(name: "x")
    expect(item.secondsLeft == nil, "no estimate without a speed")
    item.total = 1000; item.received = 400; item.speed = 100
    expectEqual(item.secondsLeft, 6, "time left")
    item.state = .reconnecting
    expect(item.isActive, "reconnecting is still active")
    item.state = .failed("x")
    expect(!item.isActive, "failed isn't")
}

section("withinTime") {
    func run(_ body: @escaping @Sendable () async -> String) -> String {
        let done = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable { var v = "" }
        let box = Box()
        Task.detached { box.v = await body(); done.signal() }
        done.wait()
        return box.v
    }
    expectEqual(run { await withinTime(2, fallback: "late") { "ready" } }, "ready", "a quick answer")
    expectEqual(run { await withinTime(0.05, fallback: "late") {
        try? await Task.sleep(for: .seconds(1)); return "ready"
    } }, "late", "a slow one gets the fallback")
}

section("Error screen wording") {
    expectEqual(PlaybackProblem.streamStopped(at: 1041).title, "Playback stopped at 17:21", "says where")
    expectEqual(PlaybackProblem.sourceFailed("HTTP 404").detail, "HTTP 404.", "reason becomes a sentence")
    expectEqual(PlaybackProblem.sourceFailed("Timed out.").detail, "Timed out.", "no doubled period")
    expect(!PlaybackProblem.engineFailed.canRetry, "retrying can't restart the engine")
}

section("Saved title previews") {
    let saved: SavedTitle = decode(#"{"id":"tt1","type":"series","name":"Show","poster":"http://p","releaseInfo":"2020"}"#)
    let m = Meta.preview(of: saved)
    expectEqual(m?.id, "tt1", "id")
    expectEqual(m?.type, "series", "type")
    expectEqual(m?.name, "Show", "name")
    expectEqual(m?.poster, "http://p", "poster")
}

// MARK: Ids, languages, formatting

section("JellyfinSync item ids") {
    let id = JellyfinSync.itemId(imdb: "tt0903747", type: "series", season: 2, episode: 13)
    expect(id != nil, "an id is made")
    if let id, let back = JellyfinSync.decode(id) {
        expectEqual(back.imdb, "tt0903747", "IMDb id round-trips")
        expectEqual(back.season, 2, "season")
        expectEqual(back.episode, 13, "episode")
    } else { expect(false, "decodes its own id") }
    if let movie = JellyfinSync.itemId(imdb: "tt0111161", type: "movie"), let back = JellyfinSync.decode(movie) {
        expect(back.season == nil && back.episode == nil, "a movie has no season or episode")
    } else { expect(false, "movie id") }
    expect(JellyfinSync.itemId(imdb: "mal:5114", type: "anime") == nil, "non-IMDb ids are refused")
    expect(JellyfinSync.decode("not-an-id") == nil, "junk doesn't decode")
}

section("Languages and clocks") {
    expectEqual(normalizeLang("en"), "eng", "en → eng")
    expectEqual(normalizeLang("ENG"), "eng", "case")
    expectEqual(normalizeLang("ja"), "jpn", "ja → jpn")
    expect(languageCodes("jpn").contains("ja"), "jpn also matches ja")
    expect(Set(languageCodes("chi")).isSuperset(of: ["chi", "zho", "zh"]), "Chinese spellings")
    expectEqual(languageCodes("fre").count, Set(languageCodes("fre")).count, "no duplicates")
    expectEqual(formatClock(59), "0:59", "under a minute")
    expectEqual(formatClock(3725), "1:02:05", "over an hour")
    expectEqual(formatClock(-1), "--:--", "negative")
    expectEqual(formatRemaining(20), "1m", "at least a minute")
    expectEqual(formatRemaining(5400), "1h 30m", "hours and minutes")
}

section("AddonClient manifest URLs") {
    expectEqual(try AddonClient(manifestURL: " https://a.example/x/manifest.json \n").base.absoluteString, "https://a.example/x", "https manifest")
    expectEqual(try AddonClient(manifestURL: "stremio://a.example/x/manifest.json").base.absoluteString, "https://a.example/x", "stremio:// link")
    expectEqual(try AddonClient(manifestURL: "https://a.example/x///").base.absoluteString, "https://a.example/x", "trailing slashes")
    expect((try? AddonClient(manifestURL: "ftp://a.example")) == nil, "other schemes are refused")
    expect((try? AddonClient(manifestURL: "not a url")) == nil, "junk is refused")
}

section("Backup addons") {
    final class Box<T>: @unchecked Sendable { var v: T? }
    func run<T>(_ body: @escaping @Sendable () async -> T) -> T {
        let done = DispatchSemaphore(value: 0)
        let box = Box<T>()
        Task.detached { box.v = await body(); done.signal() }
        done.wait()
        return box.v!
    }
    /// Two pretend addons; `home` can be up, refusing, hanging, a proxy's error page, or
    /// up but failing everything except its manifest.
    final class Net: @unchecked Sendable {
        private let lock = NSLock()
        private var _home = "up", _asked: [String] = []
        var home: String { get { lock.withLock { _home } } set { lock.withLock { _home = newValue } } }
        var asked: [String] { get { lock.withLock { _asked } } set { lock.withLock { _asked = newValue } } }
        var backup = "up"
        @Sendable func fetch(_ r: URLRequest) async throws -> Data {
            let host = r.url!.host()!, file = r.url!.lastPathComponent
            lock.withLock { _asked.append("\(host)/\(file)") }
            switch host == "home" ? home : backup {
            case "refusing": throw URLError(.cannotConnectToHost)
            case "hanging": try await Task.sleep(for: .seconds(file == "manifest.json" ? 0.2 : 30)); throw URLError(.timedOut)
            case "page": return Data("<html>Tunnel error</html>".utf8)
            case "failing" where file != "manifest.json": throw AddonError.http(500, file)
            case "404" where file != "manifest.json": throw AddonError.http(404, file)
            default: break
            }
            return Data((file == "manifest.json" ? #"{"id":"x","name":"\#(host)","resources":["stream"]}"#
                                                 : #"{"streams":[{"name":"\#(host)","url":"https://\#(host)/a.mkv"}]}"#).utf8)
        }
        func pool() -> AddonPool {
            AddonPool(bases: [URL(string: "https://home")!, URL(string: "https://backup")!], suspicion: 0.1, fetch: { try await self.fetch($0) })
        }
    }
    func from(_ pool: AddonPool) async -> String {
        do { return try await pool.get("/stream/movie/tt1.json", as: StreamsResponse.self).streams.first?.name ?? "none" }
        catch { return "error" }
    }
    for (down, what) in [("refusing", "server off"), ("hanging", "never answers"), ("page", "a tunnel's error page")] {
        let net = Net()
        net.home = down
        let r = run { () -> [String] in
            let pool = net.pool()
            let name = (try? await pool.connect())?.name ?? "error"
            let first = await from(pool)
            net.asked = []
            let second = await from(pool)
            return [name, first, second, net.asked.joined(separator: ",")]
        }
        expectEqual(r, ["backup", "backup", "backup", "backup/tt1.json"], "down at launch (\(what)): the backup, asked directly")

        let mid = Net()
        let m = run { () -> [String] in
            let pool = mid.pool()
            _ = try? await pool.connect()
            let before = await from(pool)
            mid.home = down
            // Long enough since the launch's look for another.
            await pool.check(maxAge: 0)
            let after = await from(pool)
            mid.home = "up"
            await pool.check(maxAge: 0)
            return [before, after, await from(pool)]
        }
        expectEqual(m, ["home", "backup", "home"], "goes down later (\(what)): over to the backup and back")
    }
    let hang = Net()
    let began = Date()
    expectEqual(run {
        let pool = hang.pool()
        hang.home = "hanging"
        return await from(pool)
    }, "backup", "a request left hanging is dropped and asked of the backup")
    expect(Date().timeIntervalSince(began) < 5, "without waiting for it to time out")

    let failing = Net(); failing.home = "failing"
    expectEqual(run { () -> [String] in
        let pool = failing.pool(); _ = try? await pool.connect()
        // The backup's own check finishes behind the main one's.
        try? await Task.sleep(for: .milliseconds(100))
        return [await from(pool), String(await pool.current)]
    }, ["backup", "0"], "main is up but fails one request: the backup answers it, main stays in use")

    let missing = Net(); missing.home = "404"
    expectEqual(run { () -> [String] in
        let pool = missing.pool(); _ = try? await pool.connect(); missing.asked = []
        return [await from(pool), missing.asked.joined(separator: ",")]
    }, ["error", "home/tt1.json"], "a plain not found isn't taken elsewhere")

    let offline = Net()
    expectEqual(run { () -> Int in
        let pool = offline.pool(); _ = try? await pool.connect()
        offline.home = "refusing"; offline.backup = "refusing"
        await pool.check(maxAge: 0)
        return await pool.current
    }, 0, "nothing answers (offline): stays with the main one")

    let homeURL = URL(string: "http://home:3000/x")!, other = URL(string: "https://backup/x")!
    expect(AppState.isFromDeadAddon(URL(string: "http://home:3000/proxy/a.mkv")!, bases: [homeURL, other], isUp: [false, true]), "a stream through the server that's down")
    expect(!AppState.isFromDeadAddon(URL(string: "https://debrid/a.mkv")!, bases: [homeURL, other], isUp: [false, true]), "a debrid link outlives the addon")
    expect(!AppState.isFromDeadAddon(URL(string: "http://home:3000/a.mkv")!, bases: [homeURL, other], isUp: [true, nil]), "its server is up: just buffering")
    expect(!AddonPool.maybeDown(URLError(.notConnectedToInternet)), "offline isn't the addon")
    expect(AddonPool.maybeDown(AddonError.http(530, "")), "a tunnel with nothing behind it is")
    expectEqual(AppState.keepingOrder(["b", "a"], saved: ["a", "x", "b", "y"]), ["b", "a", "x", "y"], "other addons' catalogs keep their place")
    expect((try? AddonClient(manifestURL: "https://a.example", backups: ["junk"]))?.pool == nil, "no usable backups: no pool")
}

section("Episode air dates") {
    func video(_ released: String?) -> Video {
        decode(released.map { #"{"id":"tt1:1:9","released":"\#($0)"}"# } ?? #"{"id":"tt1:1:9"}"#)
    }
    let now = parseISODate("2026-12-04T21:26:00Z")!
    expect(!video("2026-12-04T23:30:00.000Z").hasAired(now: now), "later today hasn't aired yet")
    expect(video("2026-12-04T14:30:00.000Z").hasAired(now: now), "earlier today has")
    expect(video(nil).hasAired(now: now), "no air date counts as out")

    // AniList's broadcast times replace listed ones that are off by a time zone.
    func ep(_ e: Int, _ released: String, season: Int = 1) -> Video {
        decode(#"{"id":"tt1:\#(season):\#(e)","season":\#(season),"episode":\#(e),"released":"\#(released)"}"#)
    }
    let schedule = [9: parseISODate("2026-12-04T14:30:00Z")!, 10: parseISODate("2026-12-11T14:30:00Z")!,
                    11: parseISODate("2027-03-01T14:30:00Z")!]
    let fixed = DiscoveryService.correctedAirTimes(
        videos: [ep(9, "2026-12-04T23:30:00Z"), ep(10, "2026-12-11T14:30:00Z"), ep(11, "2026-12-18T23:30:00Z"),
                 ep(9, "2026-12-04T23:30:00Z", season: 2)],
        season: 1, schedule: schedule)
    expectEqual(fixed, ["tt1:1:9": parseISODate("2026-12-04T14:30:00Z")!], "only the wrong time, within two days, in that season")
}

section("AIOStreams error stand-ins") {
    var stub = Meta(id: "x", type: "movie", name: "[❌] AIOMetadata")
    stub.description = "429 - Too Many Requests"
    let fansub = Meta(id: "y", type: "other", name: "[DragsterPS] Kaguya-sama S01 [720p]")
    let real = Meta(id: "z", type: "movie", name: "Dune")
    expectEqual(stub.upstreamError?.errorDescription, "AIOMetadata didn't respond: 429 - Too Many Requests", "names the addon and the error")
    expect(fansub.upstreamError == nil, "a fansub group in brackets is a real title")
    expectEqual((try? AddonClient.realTitles([real, stub]))?.map(\.id), ["z"], "stand-ins are dropped from real results")
    expect((try? AddonClient.realTitles([stub])) == nil, "only a stand-in: the catalog failed")
    expectEqual((try? AddonClient.realTitles([]))?.count, 0, "empty stays empty")
}

// MARK: Disk

struct Sample: Codable, Equatable, Sendable {
    var n: Int
    var items: [String: Int] = [:]

    init(n: Int, items: [String: Int] = [:]) { self.n = n; self.items = items }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        n = c.lenientValue(.n, default: 0)
        items = c.lenientDictionary(.items)
    }
}

section("DiskStore") {
    let dir = tempDir()
    let store = DiskStore(file: dir.appendingPathComponent("sample.json"))
    expect(store.load(Sample.self) == nil, "no file yet")
    expectEqual(files(in: dir), [], "nothing set aside for a missing file")

    // Many writes in a row: the last one handed over is the one on disk.
    for i in 1...300 { store.write(Sample(n: i)) }
    store.writeNow(Sample(n: 301, items: ["a": 1]))
    expectEqual(store.load(Sample.self), Sample(n: 301, items: ["a": 1]), "writes land in order")
    expectEqual(files(in: dir), ["sample.json"], "a clean read sets nothing aside")

    // One damaged entry: the rest still loads, and the original is kept.
    try Data(#"{"n": 7, "items": {"good": 1, "bad": "oops", "also": 3}}"#.utf8).write(to: store.file)
    expectEqual(store.load(Sample.self), Sample(n: 7, items: ["good": 1, "also": 3]), "only the damaged entry is dropped")
    let afterPartial = files(in: dir)
    expectEqual(afterPartial.filter { $0.hasPrefix("sample.unreadable-") }.count, 1, "the file with the damaged entry is set aside")

    // Not JSON at all: nothing loads, the file is kept, and saving doesn't destroy the copy.
    let junk = Data("{ this is not json".utf8)
    try junk.write(to: store.file)
    Thread.sleep(forTimeInterval: 1.1) // copies are named to the second
    expect(store.load(Sample.self) == nil, "an unreadable file loads as nothing")
    let copies = files(in: dir).filter { $0.hasPrefix("sample.unreadable-") }
    expectEqual(copies.count, 2, "the unreadable file is set aside too")
    store.writeNow(Sample(n: 1))
    let kept = copies.contains { (try? Data(contentsOf: dir.appendingPathComponent($0))) == junk }
    expect(kept, "its contents survive the next save")
}

@MainActor func watchStoreChecks() {
    section("WatchStore on disk") {
        let dir = tempDir()
        let title: SavedTitle = decode(#"{"id":"tt1","type":"series","name":"Show"}"#)
        func entry(_ video: String, position: Double) -> WatchEntry {
            WatchEntry(title: title, videoId: video, season: 1, episode: 1, episodeTitle: nil, episodeThumbnail: nil,
                       position: position, duration: 1000, updatedAt: .now)
        }

        let first = WatchStore(directory: dir)
        for p in stride(from: 100.0, through: 500, by: 100) { first.record(entry("tt1:1:1", position: p)) }
        first.setDropped("tt9", true)
        first.flushNow()

        let second = WatchStore(directory: dir)
        expectEqual(second.entry(for: "tt1")?.position, 500, "the latest position is the one saved")
        expectEqual(second.progress(videoId: "tt1:1:1"), 0.5, "progress")
        expect(second.isDropped("tt9"), "stats saved too")
        expectEqual(second.continueWatching.count, 1, "Continue Watching")
        expectEqual(second.watchHistory.count, 1, "history logged once per video")

        // Opening an episode and closing it within 30 s.
        let brief = WatchStore(directory: tempDir())
        brief.record(entry("tt1:1:3", position: 400))
        brief.record(entry("tt1:1:8", position: 6))
        expectEqual(brief.entry(for: "tt1")?.videoId, "tt1:1:3", "a brief look at another episode keeps the one in progress")
        brief.record(entry("tt1:1:3", position: 1000))
        brief.record(entry("tt1:1:4", position: 6))
        expectEqual(brief.entry(for: "tt1")?.videoId, "tt1:1:4", "after finishing one, the next episode takes its place")
        expectEqual(brief.continueWatching.map(\.videoId), ["tt1:1:4"], "and stays in Continue Watching though barely started")
        brief.record(entry("tt1:1:9", position: 6))
        expect(brief.continueWatching.isEmpty, "a barely started episode after an unwatched one doesn't count")
        expectEqual(WatchStore.previousEpisodeId("tt1:2:5"), "tt1:2:4", "previous episode")
        expect(WatchStore.previousEpisodeId("tt1:2:1") == nil && WatchStore.previousEpisodeId("tt1") == nil, "none before a first episode or for a movie")

        // A library that can't be read: Encore starts empty, but the file isn't lost.
        let library = dir.appendingPathComponent("library.json")
        let original = try Data(contentsOf: library)
        var damaged = original
        damaged.removeLast(original.count / 2) // cut off mid-write
        try damaged.write(to: library)
        let third = WatchStore(directory: dir)
        expect(third.entry(for: "tt1") == nil, "nothing loads from a cut-off file")
        third.record(entry("tt2:1:1", position: 50))
        third.flushNow()
        let copies = files(in: dir).filter { $0.hasPrefix("library.unreadable-") }
        expectEqual(copies.count, 1, "the cut-off library is set aside before anything is saved")
        expect(copies.first.map { (try? Data(contentsOf: dir.appendingPathComponent($0))) == damaged } == true, "untouched")

        // One entry of the wrong shape among good ones.
        try Data(#"""
        {"entries": {"tt1": {"title": {"id":"tt1","type":"series","name":"Show"}, "videoId": "tt1:1:2",
                             "position": 40, "duration": 100, "updatedAt": 700000000},
                     "tt5": {"videoId": 12}},
         "progress": {"tt1:1:2": 0.4, "tt5:1:1": "half"},
         "favorites": [{"id":"tt1","type":"series","name":"Show"}, 17]}
        """#.utf8).write(to: library)
        let fourth = WatchStore(directory: dir)
        expectEqual(fourth.entry(for: "tt1")?.videoId, "tt1:1:2", "good entries survive a bad neighbour")
        expect(fourth.entry(for: "tt5") == nil, "the bad one is dropped")
        expectEqual(fourth.progress(videoId: "tt1:1:2"), 0.4, "good progress survives")
        expectEqual(fourth.favorites.count, 1, "good favourites survive")
    }
}

MainActor.assumeIsolated { watchStoreChecks() }

print(failures == 0 ? "\nAll \(checks) checks passed." : "\n\(failures) of \(checks) checks failed.")
exit(failures == 0 ? 0 : 1)

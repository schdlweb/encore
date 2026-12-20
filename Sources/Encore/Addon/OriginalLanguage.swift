import Foundation

/// The language a title was made in, from Wikidata, by IMDb id. Each answer is saved for
/// good (it doesn't change), so a title is looked up once. A lookup that fails isn't
/// saved, and is tried again the next time it's needed.
@MainActor
final class OriginalLanguages {
    private static let key = "encore.originalLanguages"
    /// nil keeps the answers in memory only (scripted test runs).
    private let defaults: UserDefaults?
    private let lookUp: @Sendable (_ imdb: String, _ guess: String?) async -> String?
    private var saved: [String: String]
    /// Lookups under way: a title's page and Play share one.
    private var underWay: [String: Task<String?, Never>] = [:]

    init(defaults: UserDefaults?, lookUp: @escaping @Sendable (String, String?) async -> String? = OriginalLanguage.lookUp) {
        self.defaults = defaults
        self.lookUp = lookUp
        saved = defaults?.dictionary(forKey: Self.key) as? [String: String] ?? [:]
    }

    /// The answer, if it has been looked up before.
    func known(_ meta: Meta) -> String? { meta.imdbId.flatMap { saved[$0] } }

    /// Looks it up (or joins a lookup under way). nil: not known, or Wikidata didn't answer.
    func find(_ meta: Meta) async -> String? {
        guard let imdb = meta.imdbId else { return nil }
        if let hit = saved[imdb] { return hit }
        if let running = underWay[imdb] { return await running.value }
        let guess = OriginalLanguage.guess(meta)
        // Its own task: leaving the page doesn't throw away a lookup that's half done.
        let task = Task { [lookUp] in await lookUp(imdb, guess) }
        underWay[imdb] = task
        let code = await task.value
        underWay[imdb] = nil
        if let code {
            saved[imdb] = code
            defaults?.set(saved, forKey: Self.key)
        }
        return code
    }
}

/// Looking up, and guessing, the language a title was made in (ISO 639-2 codes).
enum OriginalLanguage {
    // MARK: Guessing

    /// Without asking anyone: Japanese for anime, otherwise the (first) country's main language.
    static func guess(_ meta: Meta) -> String? {
        meta.isAnimeLike ? "jpn" : meta.country.flatMap(forCountry)
    }

    /// For a country as addons write it: "South Korea", "US", or several ("France, Germany").
    static func forCountry(_ raw: String) -> String? {
        let first = raw.lowercased().split(whereSeparator: { ",/|;".contains($0) }).first
            .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        if let code = countries[first] { return code }
        // Some addons put a language code there ("jpn").
        return first.count == 3 && Locale.LanguageCode(first).isISOLanguage ? first : nil
    }

    private static let countries: [String: String] = {
        let byLanguage: [String: [String]] = [
            "jpn": ["japan", "jp"],
            "kor": ["south korea", "korea", "republic of korea", "korea, south", "kr"],
            "chi": ["china", "cn", "taiwan", "tw", "hong kong", "hk"],
            "tha": ["thailand", "th"], "fil": ["philippines", "ph"], "hin": ["india", "in"],
            "ind": ["indonesia", "id"], "vie": ["vietnam", "vn"],
            "fre": ["france", "fr"], "ger": ["germany", "de", "west germany", "austria", "at"], "ita": ["italy", "it"],
            "spa": ["spain", "es", "mexico", "mx", "argentina", "ar", "colombia", "co", "chile", "cl"],
            "por": ["brazil", "br", "portugal", "pt"],
            "dan": ["denmark", "dk"], "swe": ["sweden", "se"], "nor": ["norway", "no"], "fin": ["finland", "fi"],
            "ice": ["iceland", "is"], "dut": ["netherlands", "the netherlands", "nl"], "pol": ["poland", "pl"],
            "rus": ["russia", "ru", "soviet union"], "tur": ["turkey", "türkiye", "tr"],
            "per": ["iran", "ir"], "heb": ["israel", "il"],
            "eng": ["united states", "united states of america", "usa", "us", "united kingdom", "uk", "gb",
                    "canada", "ca", "australia", "au", "new zealand", "nz", "ireland", "ie"],
        ]
        return Dictionary(uniqueKeysWithValues: byLanguage.flatMap { code, names in names.map { ($0, code) } })
    }()

    // MARK: Asking Wikidata

    /// Two small requests: the title's item, then its original language. (The query service,
    /// which answers in one, is often too busy to answer at all.)
    @Sendable static func lookUp(imdb: String, guess: String?) async -> String? {
        guard let found: Search = await get(["action": "query", "list": "search", "srlimit": "1", "srprop": "",
                                             "srsearch": "haswbstatement:P345=\(imdb)"]),
              let item = found.query.search.first?.title else { return nil }
        let ids = await claims("P364", of: item).compactMap(\.id)
        guard let id = choose(ids, guess: guess) else { return nil }
        if let code = languages[id] { return code }
        let codes = await claims("P219", of: id).compactMap(\.text)
        return codes.first { !["mul", "und", "zxx", "mis"].contains($0) }
    }

    /// Several original languages (a film partly in English): the one the guess agrees
    /// with, else the first listed.
    static func choose(_ ids: [String], guess: String?) -> String? {
        guard ids.count > 1, let guess else { return ids.first }
        return ids.first { languages[$0].flatMap(PlayerView.languageToRemember) == PlayerView.languageToRemember(guess) } ?? ids.first
    }

    /// Wikidata's ids for the usual languages, which saves a request. Varieties that have no
    /// code of their own there (American English, Mandarin) are only known from here.
    static let languages: [String: String] = [
        "Q1860": "eng", "Q7976": "eng", "Q7979": "eng", "Q44676": "eng", "Q5287": "jpn", "Q9176": "kor",
        "Q7850": "chi", "Q9192": "chi", "Q727694": "chi", "Q9186": "chi",
        "Q1321": "spa", "Q150": "fre", "Q188": "ger", "Q652": "ita", "Q5146": "por", "Q750553": "por", "Q7737": "rus",
        "Q1568": "hin", "Q5885": "tam", "Q8097": "tel", "Q36236": "mal", "Q33673": "kan", "Q9610": "ben",
        "Q1571": "mar", "Q58635": "pan", "Q1617": "urd", "Q9217": "tha", "Q9240": "ind", "Q9199": "vie",
        "Q33298": "fil", "Q34057": "fil", "Q13955": "ara", "Q9288": "heb", "Q9168": "per", "Q256": "tur",
        "Q809": "pol", "Q8798": "ukr", "Q9056": "cze", "Q9067": "hun", "Q7913": "rum", "Q9129": "gre",
        "Q7411": "dut", "Q9035": "dan", "Q9027": "swe", "Q9043": "nor", "Q1412": "fin", "Q294": "ice", "Q7026": "cat",
    ]

    private struct Search: Decodable {
        struct Hit: Decodable { var title: String }
        struct Query: Decodable { var search: [Hit] }
        var query: Query
    }

    struct Claims: Decodable {
        struct Value: Decodable {
            /// A linked item's id, or plain text.
            var id: String?, text: String?
            private enum K: CodingKey { case id }
            init(from decoder: Decoder) throws {
                text = try? decoder.singleValueContainer().decode(String.self)
                id = try? decoder.container(keyedBy: K.self).decode(String.self, forKey: .id)
            }
        }
        struct DataValue: Decodable { var value: Value }
        struct Snak: Decodable { var datavalue: DataValue? }
        struct Claim: Decodable { var mainsnak: Snak; var rank: String? }
        /// An empty list, not an empty dictionary, when there are none.
        var claims: [String: [Claim]]

        private enum K: CodingKey { case claims }
        init(from decoder: Decoder) throws {
            claims = (try? decoder.container(keyedBy: K.self).decode([String: [Claim]].self, forKey: .claims)) ?? [:]
        }

        /// The preferred values if any are marked so, else all that aren't withdrawn.
        func values(_ property: String) -> [Value] {
            let all = claims[property] ?? []
            let preferred = all.filter { $0.rank == "preferred" }
            return (preferred.isEmpty ? all.filter { $0.rank != "deprecated" } : preferred).compactMap { $0.mainsnak.datavalue?.value }
        }
    }

    private static func claims(_ property: String, of item: String) async -> [Claims.Value] {
        let found: Claims? = await get(["action": "wbgetclaims", "entity": item, "property": property])
        return found?.values(property) ?? []
    }

    private static let pause = Pause()
    /// Asked to slow down: leaves Wikidata alone for as long as it said.
    private actor Pause {
        private var until = Date.distantPast
        var isOn: Bool { until > .now }
        func hold(_ seconds: Double) { until = Date(timeIntervalSinceNow: min(max(seconds, 30), 3600)) }
    }

    private static func get<T: Decodable>(_ query: [String: String]) async -> T? {
        guard await !pause.isOn else { return nil }
        var c = URLComponents(string: "https://www.wikidata.org/w/api.php")!
        c.queryItems = query.merging(["format": "json"]) { a, _ in a }.map { URLQueryItem(name: $0, value: $1) }
        guard let url = c.url else { return nil }
        var req = URLRequest(url: url)
        // Wikimedia asks clients to identify themselves.
        req.setValue("Encore/0.1 (personal media player)", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 8
        guard let (data, resp) = try? await DiscoveryService.session.data(for: req),
              let http = resp as? HTTPURLResponse else { return nil }
        if http.statusCode == 429 || http.statusCode == 503 {
            await pause.hold(http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) ?? 60)
        }
        guard http.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
}

import Foundation

enum AddonError: LocalizedError {
    case badURL(String)
    case http(Int, String)
    /// An addon behind AIOStreams failed (timed out, rate limited, down).
    case upstream(addon: String, message: String?)

    /// Likely to clear up by itself, so worth trying again.
    static func isTemporary(_ error: Error) -> Bool {
        switch error {
        case is URLError: true
        case AddonError.http(let code, _): code >= 500
        default: false
        }
    }

    var errorDescription: String? {
        switch self {
        case .badURL(let s): "That doesn't look like an addon manifest URL: \(s)"
        case .http(let code, let path): "The addon returned HTTP \(code) for \(path)"
        case .upstream(let addon, let message):
            message.map { "\(addon) didn't respond: \($0)" } ?? "\(addon) didn't respond"
        }
    }
}

extension Meta {
    /// AIOStreams answers for an addon that failed with a stand-in item named
    /// "[❌] <addon>", the error in its description, instead of an error. It isn't a title.
    var upstreamError: AddonError? {
        guard name.hasPrefix("[❌]") else { return nil }
        let addon = name.dropFirst("[❌]".count).trimmingCharacters(in: .whitespaces)
        let message = description?.trimmingCharacters(in: .whitespacesAndNewlines)
        return .upstream(addon: addon.isEmpty ? "The addon" : addon,
                         message: message?.isEmpty == false ? message : nil)
    }
}

/// Talks the Stremio addon protocol to one addon (in practice, an AIOStreams manifest),
/// or to whichever of it and its backups is up (see `AddonPool`).
struct AddonClient: Sendable {
    let base: URL
    /// Only when there are backups.
    private(set) var pool: AddonPool?

    /// Backups that aren't URLs are left out; a main one that isn't is an error.
    init(manifestURL raw: String, backups: [String]) throws {
        self = try AddonClient(manifestURL: raw)
        let others = backups.compactMap { try? AddonClient(manifestURL: $0).base }
        if !others.isEmpty { pool = AddonPool(bases: [base] + others, fetch: Self.data) }
    }

    /// Accepts `https://…/manifest.json`, `stremio://…/manifest.json`, or the bare base URL.
    init(manifestURL raw: String) throws {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("stremio://") { s = "https://" + s.dropFirst("stremio://".count) }
        if s.hasSuffix("/manifest.json") { s.removeLast("/manifest.json".count) }
        while s.hasSuffix("/") { s.removeLast() }
        guard let url = URL(string: s), let scheme = url.scheme, ["http", "https"].contains(scheme) else {
            throw AddonError.badURL(raw)
        }
        base = url
    }

    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 45
        cfg.requestCachePolicy = .useProtocolCachePolicy
        return URLSession(configuration: cfg)
    }()

    /// Path components are encoded like the reference SDK's encodeURIComponent.
    private static func enc(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.!~*'():")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    private func get<T: Decodable>(_ path: String, as: T.Type) async throws -> T {
        if let pool { return try await pool.get(path, as: T.self) }
        guard let url = URL(string: base.absoluteString + path) else { throw AddonError.badURL(path) }
        return try JSONDecoder().decode(T.self, from: try await Self.data(URLRequest(url: url)))
    }

    @Sendable private static func data(_ request: URLRequest) async throws -> Data {
        let (data, resp) = try await session.data(for: request)
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            // Just the last part: what comes before can be the config's secret.
            throw AddonError.http(http.statusCode, request.url?.lastPathComponent ?? "")
        }
        return data
    }

    func manifest() async throws -> Manifest {
        if let pool { return try await pool.connect() }
        return try await get("/manifest.json", as: Manifest.self)
    }

    func catalog(_ c: CatalogDef, search: String? = nil, genre: String? = nil, skip: Int = 0) async throws -> [Meta] {
        var extras: [(String, String)] = []
        if let search { extras.append(("search", search)) }
        if let g = genre ?? c.defaultGenre { extras.append(("genre", g)) }
        if skip > 0 { extras.append(("skip", String(skip))) }
        var path = "/catalog/\(Self.enc(c.type))/\(Self.enc(c.id))"
        if !extras.isEmpty {
            path += "/" + extras.map { "\(Self.enc($0.0))=\(Self.enc($0.1))" }.joined(separator: "&")
        }
        return try await Self.realTitles(get(path + ".json", as: CatalogResponse.self).metas)
    }

    /// Drops AIOStreams' error stand-ins; when that leaves nothing, the catalog failed.
    static func realTitles(_ metas: [Meta]) throws -> [Meta] {
        let real = metas.filter { $0.upstreamError == nil }
        if real.isEmpty, let error = metas.lazy.compactMap(\.upstreamError).first { throw error }
        return real
    }

    func meta(type: String, id: String) async throws -> Meta? {
        let meta = try await get("/meta/\(Self.enc(type))/\(Self.enc(id)).json", as: MetaResponse.self).meta
        if let error = meta?.upstreamError { throw error }
        return meta
    }

    func streams(type: String, videoId: String) async throws -> [StreamItem] {
        try await get("/stream/\(Self.enc(type))/\(Self.enc(videoId)).json", as: StreamsResponse.self).streams
    }

    func subtitles(type: String, videoId: String) async throws -> [SubtitleItem] {
        try await get("/subtitles/\(Self.enc(type))/\(Self.enc(videoId)).json", as: SubtitlesResponse.self).subtitles
    }
}

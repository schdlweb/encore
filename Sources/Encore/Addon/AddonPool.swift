import Foundation

/// The main addon and its backups, in order of preference, and which one is in use: the
/// first that answers. Every `AddonClient` copy shares one pool, so when the addon in use
/// goes down they all move to the next together, and back once it answers again.
///
/// An addon is "up" when its manifest loads. A request that fails, or takes suspiciously
/// long (a server that's off often just never answers), has that looked at again; the app
/// also looks every minute, which is how it finds its way back to the main one.
actor AddonPool {
    struct Status: Equatable, Sendable {
        var name: String?
        /// nil until it has been looked at.
        var isUp: Bool?
    }

    struct Snapshot: Sendable {
        /// Goes up with every report, so one that arrives late can be ignored.
        var number: Int
        var inUse: Int
        var manifest: Manifest?
        var statuses: [Status]
    }

    typealias Fetch = @Sendable (URLRequest) async throws -> Data

    /// How long an addon gets to show it's up. The main one's is what a launch waits when
    /// its server is off.
    static let mainPatience: Double = 6
    static let backupPatience: Double = 15

    nonisolated let bases: [URL]
    private let fetch: Fetch
    /// How long a request may go unanswered before the addon's health is questioned. The
    /// request carries on meanwhile: looking up streams can rightly take longer.
    private let suspicion: Double

    private var inUse: Int?
    private var manifests: [Int: Manifest] = [:]
    private var isUp: [Int: Bool] = [:]
    private var errors: [Int: Error] = [:]
    private var looking: Task<Void, Never>?
    private var lookedAt = Date.distantPast
    private var reports = 0
    private var onUpdate: (@MainActor @Sendable (Snapshot) -> Void)?

    init(bases: [URL], suspicion: Double = 4, fetch: @escaping Fetch) {
        self.bases = bases
        self.suspicion = suspicion
        self.fetch = fetch
    }

    var current: Int { inUse ?? 0 }

    func follow(_ update: @escaping @MainActor @Sendable (Snapshot) -> Void) { onUpdate = update }

    func snapshot() -> Snapshot {
        reports += 1
        return Snapshot(number: reports, inUse: current, manifest: manifests[current],
                        statuses: bases.indices.map { Status(name: manifests[$0]?.name, isUp: isUp[$0]) })
    }

    /// The first look: the manifest of the first addon that answers, or why none did
    /// (a passing problem over a permanent one, so it's tried again).
    func connect() async throws -> Manifest {
        await check(maxAge: 0)
        if let i = inUse, let m = manifests[i] { return m }
        let failed = bases.indices.compactMap { errors[$0] }
        throw failed.first { AddonError.isTemporary($0) } ?? failed.first ?? URLError(.cannotConnectToHost)
    }

    /// Looks at which addons are up, unless that was done in the last `maxAge` seconds, and
    /// uses the first that is. If none answers, it's more likely this Mac's connection:
    /// nothing changes.
    func check(maxAge: Double = 5) async {
        if let looking { await looking.value; return }
        guard Date().timeIntervalSince(lookedAt) >= maxAge else { return }
        let look = Task { await self.look() }
        looking = look
        await look.value
    }

    private func look() async {
        defer { looking = nil; lookedAt = Date() }
        let probes = bases.enumerated().map { i, base in
            Task { [fetch] in try await Self.manifest(of: base, patience: i == 0 ? Self.mainPatience : Self.backupPatience, fetch) }
        }
        for (i, probe) in probes.enumerated() {
            guard note(i, await probe.result) else { continue }
            inUse = i
            // The ones after it don't hold anything up; their answers are for Settings.
            Task {
                for j in probes.indices.dropFirst(i + 1) { _ = note(j, await probes[j].result) }
                await report()
            }
            break
        }
        await report()
    }

    /// Records how a look at addon `i` went; true if it's up.
    private func note(_ i: Int, _ result: Result<Manifest, Error>) -> Bool {
        switch result {
        case .success(let m): manifests[i] = m; isUp[i] = true; errors[i] = nil; return true
        case .failure(let e): isUp[i] = false; errors[i] = e; return false
        }
    }

    private func report() async {
        guard let onUpdate else { return }
        await onUpdate(snapshot())
    }

    private static func manifest(of base: URL, patience: Double, _ fetch: @escaping Fetch) async throws -> Manifest {
        guard let url = URL(string: base.absoluteString + "/manifest.json") else { throw AddonError.badURL(base.absoluteString) }
        // Never the cached copy: a server that's off would look fine.
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: patience)
        let m = try JSONDecoder().decode(Manifest.self, from: try await fetch(request))
        // Some other JSON (a proxy's error) decodes too, into a manifest with nothing in it.
        guard !m.resources.isEmpty || !m.catalogs.isEmpty else { throw URLError(.cannotParseResponse) }
        return m
    }

    // MARK: Requests

    /// Asks the addon in use, and another if that one turns out to be down or can't answer.
    nonisolated func get<T: Decodable>(_ path: String, as: T.Type) async throws -> T {
        let first = await current
        do {
            return try JSONDecoder().decode(T.self, from: try await watched(first, path))
        } catch {
            guard !Task.isCancelled, Self.maybeDown(error) else { throw error }
            await check()
            let now = await current
            if now != first { return try await ask(now, path) }
            // The addon is there, but not for this.
            for other in await others(than: first) {
                if let answer: T = try? await ask(other, path) { return answer }
            }
            throw error
        }
    }

    private func others(than i: Int) -> [Int] { bases.indices.filter { $0 != i && isUp[$0] == true } }

    private nonisolated func data(_ i: Int, _ path: String) async throws -> Data {
        guard let url = URL(string: bases[i].absoluteString + path) else { throw AddonError.badURL(path) }
        return try await fetch(URLRequest(url: url))
    }

    private nonisolated func ask<T: Decodable>(_ i: Int, _ path: String) async throws -> T {
        try JSONDecoder().decode(T.self, from: try await data(i, path))
    }

    /// A request that's dropped if, while it waits, the addon it went to turns out to be down.
    private nonisolated func watched(_ i: Int, _ path: String) async throws -> Data {
        let request = Task { try await self.data(i, path) }
        let watchdog = Task { [suspicion] in
            try await Task.sleep(for: .seconds(suspicion))
            await self.check()
            if await self.current != i { request.cancel() }
        }
        defer { watchdog.cancel() }
        return try await withTaskCancellationHandler { try await request.value } onCancel: { request.cancel() }
    }

    /// Whether a failure could mean the addon is down, rather than that it said no (a 404 for
    /// a title it doesn't have) or that this Mac is offline.
    static func maybeDown(_ error: Error) -> Bool {
        switch error {
        case AddonError.http(let code, _): code >= 500 || code == 429
        case let e as URLError: e.code != .notConnectedToInternet
        default: true // a web page instead of an answer, or dropped by the watchdog
        }
    }
}

import Foundation

// MARK: - Every pool, read through pearlhub.net (app and widget alike)
//
// The app no longer asks the pools itself. POST /v1/pool/stats {pool, addr, acct?} to our server,
// which reads the pool's own endpoints (one read per address every 5 minutes, shared with the website
// and the Android app) and answers in one pool-agnostic shape — alerts/src/poolstats.js parseStats,
// raw H/s throughout:
//
//   200 {ok, windows, rates, pending, pendingKind, paid, workers: [{name, online, rates}], partial}
//   200 {ok, missing: true}   the pool has never seen this identifier (未在此矿池)
//   400                       not an identifier the server takes
//   410                       a pool delisted at its own request
//   429 {retry_after}         the server's reads of that pool are spent until the next minute
//   502                       the pool didn't answer

enum PearlHubPools {
    static let endpoint = URL(string: "https://pearlhub.net/v1/pool/stats")!

    /// The request body for a watch, in the form the server's sanitizeTarget takes: a lowercase PRL
    /// address, or F2Pool's read-only key plus the account the page was shared under. nil when the
    /// identifier isn't one.
    static func target(_ pool: PoolKind, _ id: String) -> [String: String]? {
        if pool.isAddressBased {
            let a = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return a.isEmpty ? nil : ["pool": pool.rawValue, "addr": a]
        }
        guard let ref = F2PoolRef(id) else { return nil }
        var body = ["pool": pool.rawValue, "addr": ref.key]
        if !ref.account.isEmpty { body["acct"] = ref.account }
        return body
    }

    /// This miner's stats. nil = the pool has never seen this identifier (未在此矿池); throws =
    /// couldn't tell — `PoolHTTPError` for a status (`.busy` with the wait the server gave), a
    /// transport error, or an undecodable reply.
    static func miner(_ pool: PoolKind, _ id: String, timeout: TimeInterval) async throws -> PoolMinerStats? {
        guard let body = target(pool, id) else { return nil }
        let (data, code) = try await PoolHTTP.post(endpoint, json: body, timeout: timeout)
        switch code {
        case 200: return try parse(data)
        case 410: throw DelistedPool()
        case 429:
            struct Busy: Decodable { let retry_after: Double? }
            if let wait = (try? JSONDecoder().decode(Busy.self, from: data))?.retry_after, wait > 0 {
                throw PoolHTTPError.busy(retryAfter: wait)
            }
            throw PoolHTTPError.status(code)
        default: throw PoolHTTPError.status(code)
        }
    }

    private struct Reply: Decodable {
        struct Worker: Decodable {
            let name: String?
            let online: Bool?
            let rates: [String: Double?]?
        }
        let ok: Bool?
        let missing: Bool?
        let windows: [String]?
        let rates: [String: Double?]?
        let pending, paid: Double?
        let pendingKind: String?
        let workers: [Worker]?
    }

    /// A 200 reply → the stats; nil for `missing`. A window this build doesn't know, or a rate
    /// JSON couldn't carry (null), is left out.
    static func parse(_ data: Data) throws -> PoolMinerStats? {
        let r = try PoolHTTP.decode(Reply.self, from: data)
        guard r.ok == true else { throw URLError(.badServerResponse) }
        if r.missing == true { return nil }
        func rates(_ raw: [String: Double?]?) -> [SpeedWindow: Double] {
            Dictionary((raw ?? [:]).compactMap { k, v in v.flatMap { v in SpeedWindow(rawValue: k).map { ($0, v) } } },
                       uniquingKeysWith: { a, _ in a })
        }
        var s = PoolMinerStats()
        let known = Set((r.windows ?? []).compactMap(SpeedWindow.init(rawValue:)))
        s.windows = SpeedWindow.allCases.filter(known.contains)
        s.rates = rates(r.rates)
        s.pending = r.pending ?? 0
        s.paid = r.paid ?? 0
        s.pendingKind = r.pendingKind.flatMap(PendingKind.init(rawValue:)) ?? .pending
        s.workers = (r.workers ?? []).map { w in
            WatchWorker(name: w.name.flatMap { $0.isEmpty ? nil : $0 } ?? "—",
                        online: w.online ?? false, rates: rates(w.rates))
        }
        .sorted(by: onlineFirst)
        return s
    }
}

/// A pool delisted at its own request (PoolKind.isDelisted): nothing is asked of it.
struct DelistedPool: Error {}

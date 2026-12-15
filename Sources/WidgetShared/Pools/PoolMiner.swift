import Foundation

// MARK: - One miner on one pool — the pool-agnostic shape both the app and the widget read
//
// Each pool publishes a different set of endpoints, units and windows. Our server reads them and
// turns each into this one shape (PearlHubPools), so the app's monitor card, the widget, the
// website and the Android app all show the same numbers from the same parsing.

/// A user-added per-miner watch = (pool, address). Pools with a public per-miner-by-address
/// API: AlphaPool, Lucky Pool, HeroMiners, Pearl Fortune, Kryptex, Jetski, Peryn, Pearlhash.io. F2Pool is the
/// exception — it has no by-address API, so its watches are keyed by the account's read-only
/// page URL instead. See F2PoolRef.
enum PoolKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case alphaPool = "AlphaPool"
    case luckyPool = "Lucky Pool"
    case heroMiners = "HeroMiners"
    case pearlFortune = "Pearl Fortune"
    case pearlHash = "PearlHash"
    case kryptex = "Kryptex"
    /// Jetski Pool's Pearl pool (pearl.jetskipool.ai; the site itself is titled PEARLSKI).
    case jetski = "Jetski"
    /// Peryn (peryn.ai).
    case peryn = "Peryn"
    /// pearlhash.io (listed 2026-12-10). It calls itself "Pearlhash", but that name is the delisted PearlHash
    /// (pearlhash.xyz) to `isDelistedRow` in every build already out, so the domain is in its name.
    case pearlhashIO = "Pearlhash.io"
    case f2pool = "F2Pool"
    var id: String { rawValue }
    var label: String { rawValue }

    /// Taken down at the pool's own request (PearlHash, 2026-11-17). The case stays so a stored or
    /// synced watch still decodes; it is never offered for a new watch, never read, and its card says so.
    var isDelisted: Bool { self == .pearlHash }
    /// The pools a new watch can pick.
    static var offered: [PoolKind] { allCases.filter { !$0.isDelisted } }
    /// Domains of the delisted pools: an overview row under one of them is left out too.
    static let delistedHosts = ["pearlhash.xyz"]
    /// An overview row of a delisted pool, under its own name or, from a directory, its domain.
    static func isDelistedRow(name: String, urls: [String?]) -> Bool {
        if allCases.contains(where: { $0.isDelisted && $0.rawValue.caseInsensitiveCompare(name) == .orderedSame }) { return true }
        return urls.contains { url in
            guard let url, let host = URL(string: url)?.host?.lowercased() else { return false }
            return delistedHosts.contains { host == $0 || host.hasSuffix("." + $0) }
        }
    }

    /// False for pools whose watches are keyed by something other than a PRL address,
    /// so the PRL-address rules (lowercasing, bech32 validation) must not be applied.
    var isAddressBased: Bool { self != .f2pool }

    /// This miner's stats on this pool, read through our server (PearlHubPools). nil = the pool has
    /// never seen this identifier (未在此矿池); throws = couldn't tell — the app retries a transient
    /// failure, and the widget keeps its last snapshot either way. A delisted pool is never asked.
    func miner(_ id: String, timeout: TimeInterval = 20) async throws -> PoolMinerStats? {
        if isDelisted { throw DelistedPool() }
        return try await PearlHubPools.miner(self, id, timeout: timeout)
    }
}

/// A hashrate averaging window. Ordered freshest → smoothest, which is the order the
/// card's picker renders and the order `nearest(in:)` falls back through.
///
/// No pool publishes all of them: the four by-address pools report a live rate but no
/// 15-minute one, F2Pool is the mirror image — its freshest figure IS a 15-minute average
/// and it has no instantaneous rate at all — Kryptex publishes its own trio (30m / 3h /
/// 24h), Jetski stops at 6h, Peryn publishes only 1h and 24h, and Pearlhash.io 5m / 30m / 3h /
/// 24h. So a window is only ever
/// OFFERED for a pool that actually publishes it (`PoolMinerStats.windows`); nothing is faked
/// into a slot it doesn't fit.
enum SpeedWindow: String, CaseIterable, Sendable {
    case live, m15, m30, hour, h3, h6, day

    /// The closest window this pool DOES publish. Ties (one step either way) go to the
    /// fresher one, so a user parked on 实时 lands on F2Pool's 15分 rather than its 24h.
    func nearest(in available: [SpeedWindow]) -> SpeedWindow? {
        guard !available.isEmpty else { return nil }
        if available.contains(self) { return self }
        let mine = Self.allCases.firstIndex(of: self) ?? 0
        return available.min { a, b in
            let ia = Self.allCases.firstIndex(of: a) ?? 0, ib = Self.allCases.firstIndex(of: b) ?? 0
            return (abs(ia - mine), ia) < (abs(ib - mine), ib)
        }
    }
}

struct WatchWorker: Identifiable, Sendable {
    let name: String
    let online: Bool
    /// Raw H/s per window. A window this pool doesn't publish PER RIG is absent (not 0) —
    /// an absent window renders "—", while a real 0 means the rig is idle. PearlHash,
    /// for instance, publishes only a live rate per rig even though the account has a 1h.
    var rates: [SpeedWindow: Double] = [:]
    var id: String { name }

    func rate(_ w: SpeedWindow) -> Double { rates[w] ?? 0 }

    /// Freshest published rate — "what this rig is doing now", whatever the pool calls it.
    /// (F2Pool's freshest is its 15-minute average; Kryptex's is a 30-minute one; Peryn's, which
    /// publishes nothing under an hour, its 1-hour one.) Drives the live totals elsewhere —
    /// including the widget, which would otherwise fall all the way back to a 24h average for a
    /// pool that publishes no instantaneous rate.
    var instant: Double {
        let fresh = rate(.live).nonZeroOr(rate(.m15)).nonZeroOr(rate(.m30))
        // The hour only stands in where the rig has no sub-hour figure at all: a pool that has
        // one and reads 0 there (the rig just stopped) must not show its hourly average instead.
        let subHour: [SpeedWindow] = [.live, .m15, .m30]
        return fresh > 0 || subHour.contains { rates[$0] != nil } ? fresh : rate(.hour)
    }
    /// 24h average where published, else the freshest figure. Used for the device sync.
    var hashrate: Double { rate(.day).nonZeroOr(instant) }
}

/// What the pool's "unpaid" figure actually is — the card labels it accordingly. Raw values are
/// the server's `pendingKind`.
enum PendingKind: String, Sendable {
    /// Earned, not yet paid out (matured + still-maturing where the pool splits them).
    case pending
    /// Lucky Pool: withdrawable + still-confirming, which it reports as two figures.
    case withdrawableAndUnconfirmed
    /// F2Pool before its 00:00 UTC settlement: the day's PPS estimate, not a balance.
    case todayEstimate
}

/// One miner's stats on one pool, pool-agnostic.
struct PoolMinerStats: Sendable {
    /// The windows THIS pool publishes, freshest first — exactly what the card offers.
    var windows: [SpeedWindow] = []
    /// Account-level raw H/s per window, as the pool reports it.
    var rates: [SpeedWindow: Double] = [:]
    var pending: Double = 0
    var pendingKind: PendingKind = .pending
    var paid: Double = 0
    var workers: [WatchWorker] = []

    /// The headline number for a window: Σ per-rig where the pool publishes it per rig (a
    /// true total that actually moves between refreshes), else the account-level figure.
    func value(_ w: SpeedWindow) -> Double {
        let sum = workers.reduce(0) { $0 + $1.rate(w) }
        return sum > 0 ? sum : (rates[w] ?? 0)
    }

    /// H/s for the efficiency comparison (每 P·天) and the device sync: the SMOOTHEST published
    /// window that actually carries a value — 24h wherever the pool publishes one, else the
    /// next-smoothest, and only then the freshest. Smoothest-first matters for PearlHash, whose
    /// live figure is what the miner REPORTS while its 1h is what the pool actually credited;
    /// falling through to the freshest still covers a rig that started minutes ago and has
    /// nothing but a live rate yet. (`windows` is ordered freshest → smoothest.)
    var hr24hRaw: Double {
        windows.reversed().first { value($0) > 0 }.map { value($0) } ?? 0
    }

    /// REAL-TIME (瞬时) total for the widget: Σ per-rig freshest rate, falling back to the
    /// smoothest published figure only for a pool whose rigs report nothing live. The app
    /// writes the widget snapshot with this and the widget re-computes it on its own refresh,
    /// so the two can no longer disagree about the same rig.
    var liveRate: Double {
        let live = workers.reduce(0) { $0 + $1.instant }
        return live > 0 ? live : hr24hRaw
    }

    /// `liveRate` as the widget prints it — "—" when there is nothing to show.
    var liveRateText: String { liveRate > 0 ? formatHashrate(liveRate) : "—" }

    var onlineCount: Int { workers.filter(\.online).count }
}

/// Stable rig order: online first, then by name — so rows don't reshuffle between refreshes.
func onlineFirst(_ a: WatchWorker, _ b: WatchWorker) -> Bool {
    a.online != b.online ? a.online : a.name < b.name
}

import Foundation

/// The public snapshot used by both Web and the app. Upstream parsing, measurement
/// windows and yield calculations belong to the service; personal miner data does not.
struct SharedOverview: Decodable, Sendable {
    struct Network: Decodable, Sendable {
        let ts: Double?
        let difficulty, hashrate, blockTime, reward, prlPerTHDay: Double?
        let difficulty24h, difficulty3d, difficulty7d: Double?

        /// Figures the calculator can use, however old: our server bounds how old a snapshot it serves.
        var isValid: Bool {
            guard let ts, ts > 0, let difficulty, difficulty > 0,
                  let hashrate, hashrate > 1e12, hashrate < 1e24 else { return false }
            return true
        }

        func isUsable(at date: Date) -> Bool {
            guard let ts, isValid, date.timeIntervalSince1970 - ts <= 900,
                  ts <= date.timeIntervalSince1970 + 60 else { return false }
            return true
        }
    }
    struct Row: Decodable, Sendable {
        struct Point: Decodable, Sendable { let ts: Double; let hashrate: Double? }
        struct Payout: Decodable, Sendable {
            /// The window the service measured a Real Cost over (unix seconds).
            struct Period: Decodable, Sendable { let start, end: Double }
            /// Same-window multiplicative breakdown for effort-based PPLNS / PROP Real Cost
            /// (fee + (1 − fee) × orphanRate + other = total), avoiding 7d-orphan vs 30d-cost mismatch.
            struct Breakdown: Decodable, Sendable, Equatable {
                let feePercent: Double
                let orphans, blocks: Int
                let orphanPercent, otherPercent, totalPercent: Double
                let days: Int?
                let capped: Bool?
            }
            let scheme: String?
            let fee, grossPerPH: Double?
            let estimated, solo: Bool
            /// The service's Real Cost for this payout: a PPS settlement measurement, or the
            /// shared-reward estimate from pool output (PPLNS, PROP). Lossy: a field
            /// the app can't read leaves the payout without one, never drops the snapshot.
            var realFeePercent: Double? = nil
            var realFeeEstimated: Bool? = nil
            var realFeePeriod: Period? = nil
            var realFeeEstimate: RollingPoolCost? = nil
            var realFeeBreakdown: Breakdown? = nil
            var hasRollingEstimate = false
            /// A second coin paid on the same work (F2Pool's NOCK). Lossy like the Real Cost: a
            /// malformed one is dropped, never the payout.
            var mergeBonus: PoolMergeBonus? = nil
            /// Founding members' fee for this payout (Peryn's Founding Miners). Lossy like the bonus.
            var founding: PoolFounding? = nil
            /// Real Cost measured per fee tier (Peryn's PPS+): which tier `realFeePercent` is, and both. Lossy.
            var feeTiers: PoolFeeTiers? = nil

            private enum CodingKeys: String, CodingKey {
                case scheme, fee, grossPerPH, estimated, solo, realFeePercent, realFeeEstimated, realFeePeriod, mergeBonus, founding,
                     realFeeTier, realFeeTiers, realFeeEstimate, realFeeBreakdown
            }
            private struct FeeTiersWire: Decodable {
                let founding, standard: Double?
            }
            private struct MergeBonusWire: Decodable {
                let coin: String?
                let minPercent, maxPercent: Double?
            }
            private struct FoundingWire: Decodable {
                let fee, afterFP8Months: Double?
            }

            init(scheme: String?, fee: Double?, grossPerPH: Double?, estimated: Bool, solo: Bool,
                 realFeePercent: Double? = nil, realFeeEstimated: Bool? = nil, realFeePeriod: Period? = nil,
                 mergeBonus: PoolMergeBonus? = nil) {
                self.scheme = scheme; self.fee = fee; self.grossPerPH = grossPerPH
                self.estimated = estimated; self.solo = solo
                self.realFeePercent = realFeePercent; self.realFeeEstimated = realFeeEstimated
                self.realFeePeriod = realFeePeriod
                self.mergeBonus = mergeBonus
            }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                scheme = try c.decodeIfPresent(String.self, forKey: .scheme)
                fee = try c.decodeIfPresent(Double.self, forKey: .fee)
                grossPerPH = try c.decodeIfPresent(Double.self, forKey: .grossPerPH)
                estimated = try c.decode(Bool.self, forKey: .estimated)
                solo = try c.decode(Bool.self, forKey: .solo)
                realFeePercent = (try? c.decodeIfPresent(Double.self, forKey: .realFeePercent)) ?? nil
                realFeeEstimated = (try? c.decodeIfPresent(Bool.self, forKey: .realFeeEstimated)) ?? nil
                realFeePeriod = (try? c.decodeIfPresent(Period.self, forKey: .realFeePeriod)) ?? nil
                hasRollingEstimate = c.contains(.realFeeEstimate)
                realFeeEstimate = (try? c.decodeIfPresent(RollingPoolCost.self, forKey: .realFeeEstimate)) ?? nil
                realFeeBreakdown = (try? c.decodeIfPresent(Breakdown.self, forKey: .realFeeBreakdown)) ?? nil
                let bonus = (try? c.decodeIfPresent(MergeBonusWire.self, forKey: .mergeBonus)) ?? nil
                mergeBonus = bonus.flatMap { PoolMergeBonus(coin: $0.coin, minPercent: $0.minPercent, maxPercent: $0.maxPercent) }
                let founding = (try? c.decodeIfPresent(FoundingWire.self, forKey: .founding)) ?? nil
                self.founding = founding.flatMap { PoolFounding(fee: $0.fee, afterFP8Months: $0.afterFP8Months) }
                let tier = (try? c.decodeIfPresent(String.self, forKey: .realFeeTier)) ?? nil
                let tiers = (try? c.decodeIfPresent(FeeTiersWire.self, forKey: .realFeeTiers)) ?? nil
                feeTiers = tiers.flatMap { PoolFeeTiers(shown: tier, founding: $0.founding, standard: $0.standard) }
            }
        }
        let id, name, url: String
        let hashrate, share, fee: Double?
        let scheme: String?
        let solo: Bool
        let miners, blocksSample: Int?
        let blocksPerDay, sampleDays, earningsPerPH, theoreticalEarningsPerPH: Double?
        let trustworthy: Bool
        let source: String
        let hashFromPoolAPI, feeFromPoolAPI: Bool?
        let history: [Point]?
        let averageHashrate7d, lastBlockTime: Double?
        let lifetimeBlocks: Int?
        let payouts: [Payout]?
        var realFeeMeasurement: PPSFeeMeasurement? = nil
        /// Block luck the service measured from five-minute samples, by window: "24h", "7d", "14d".
        let luck: [String: Luck]?
        /// The pool's blocks that lost the race over the last week.
        var orphans: Orphans? = nil
    }
    /// A pool's orphans over the last week: `orphans` of its `blocks` (those included) never made
    /// the chain. Lossy like Luck: a window the app can't read is dropped, never the snapshot.
    struct Orphans: Decodable, Sendable {
        let blocks, orphans: Int?

        private enum CodingKeys: String, CodingKey { case blocks, orphans }

        init(blocks: Int?, orphans: Int?) { self.blocks = blocks; self.orphans = orphans }

        init(from decoder: Decoder) throws {
            let c = try? decoder.container(keyedBy: CodingKeys.self)
            blocks = try? c?.decodeIfPresent(Int.self, forKey: .blocks)
            orphans = try? c?.decodeIfPresent(Int.self, forKey: .orphans)
        }
    }
    /// One window of block luck: the pool's blocks ÷ the blocks its reported work should have
    /// found. Lossy on purpose — a window the app can't read is dropped, never the snapshot.
    struct Luck: Decodable, Sendable {
        let ratio, expectedBlocks, grossPerPH, theoreticalPerPH: Double?
        let blocks: Int?

        private enum CodingKeys: String, CodingKey { case ratio, expectedBlocks, grossPerPH, theoreticalPerPH, blocks }

        init(ratio: Double?, expectedBlocks: Double?, blocks: Int?, grossPerPH: Double? = nil, theoreticalPerPH: Double? = nil) {
            self.ratio = ratio; self.expectedBlocks = expectedBlocks; self.blocks = blocks
            self.grossPerPH = grossPerPH; self.theoreticalPerPH = theoreticalPerPH
        }

        init(from decoder: Decoder) throws {
            let c = try? decoder.container(keyedBy: CodingKeys.self)
            ratio = try? c?.decodeIfPresent(Double.self, forKey: .ratio)
            expectedBlocks = try? c?.decodeIfPresent(Double.self, forKey: .expectedBlocks)
            grossPerPH = try? c?.decodeIfPresent(Double.self, forKey: .grossPerPH)
            theoreticalPerPH = try? c?.decodeIfPresent(Double.self, forKey: .theoreticalPerPH)
            blocks = try? c?.decodeIfPresent(Int.self, forKey: .blocks)
        }

        /// Usable as a luck figure: a finite, non-negative ratio over some expected work.
        var isUsable: Bool {
            guard let ratio, ratio.isFinite, ratio >= 0, ratio < 100,
                  let expectedBlocks, expectedBlocks.isFinite, expectedBlocks > 0 else { return false }
            return true
        }
    }
    let ok: Bool
    let ts: Double
    let source: String
    let network: Network?
    let rows: [Row]
    let partial, stale: Bool

    /// Something to show. The server keeps serving its last snapshot for a while when the pools
    /// don't answer (marked `stale`), and bounds how old that gets.
    var isValid: Bool { ok && ts > 0 && (!rows.isEmpty || network?.isValid == true) }

    /// Fresh enough to reuse without asking again.
    func isUsable(at date: Date) -> Bool {
        isValid && !stale && ts <= date.timeIntervalSince1970 + 60 &&
            date.timeIntervalSince1970 - ts <= 900 &&
            (!rows.isEmpty || network?.isUsable(at: date) == true)
    }
}

/// Output against the pool's accepted share work. The count interval includes
/// block luck and excludes errors in the pool's reporting or miner telemetry.
struct RollingPoolCost: Decodable, Sendable, Equatable {
    let sourceVersion: Int
    let id, pool, theoryBasis, confidenceMethod: String
    let start, end, measuredAt, targetDays: Double
    let poolBlocks, blocksSample, orphans: Int
    let work, feePercent, foundYield, ratio, confidence: Double
    let foundYield95, cost95: [Double]
    var days: Int { Int((end - start) / 86400) }
    var lossUnconfirmed: Bool { foundYield95.count == 2 && foundYield95[1] >= 1 }

    func validated(percent: Double?, period: SharedOverview.Row.Payout.Period?) -> RollingPoolCost? {
        let hero = id == "https://pearl.herominers.com/" && pool == "HeroMiners" && theoryBasis == "accepted_share_rounds"
        guard let percent, percent.isFinite, let period,
              hero,
              sourceVersion == 2, confidenceMethod == "poisson_count_only", confidence == 0.95,
              start.isFinite, end.isFinite, start > 0, end - start >= 5 * 86400, end - start <= 30 * 86400,
              start.truncatingRemainder(dividingBy: 86400) == 0, end.truncatingRemainder(dividingBy: 86400) == 0,
              targetDays == 30, measuredAt.isFinite, measuredAt >= end, period.start == start, period.end == end,
              poolBlocks >= 100, poolBlocks <= 10_000, orphans >= 0, orphans <= poolBlocks, blocksSample == poolBlocks - orphans,
              work.isFinite, work > 0, feePercent.isFinite, (0...100).contains(feePercent),
              foundYield.isFinite, abs(foundYield - Double(poolBlocks) / work) < 1e-9,
              ratio.isFinite, (0...2).contains(ratio),
              abs(ratio - (1 - feePercent / 100) * Double(blocksSample) / work) < 1e-9,
              abs(percent - (1 - ratio) * 100) < 1e-6,
              foundYield95.count == 2, foundYield95.allSatisfy(\.isFinite), foundYield95[0] >= 0,
              foundYield95[0] <= foundYield, foundYield95[1] >= foundYield,
              cost95.count == 2, cost95.allSatisfy(\.isFinite), cost95[0] <= percent, cost95[1] >= percent else { return nil }
        return self
    }
}

/// `/v1/network/history?span=7d`: the service's sampled blocks over the last 7 days, the reply the
/// Web's Market page reads. The calculator only takes each sample's time and difficulty, to read
/// 近7天 / 7天前 against the difficulty that long ago (difficultyAgo). Samples without both are
/// skipped; an unreadable reply has none, and the window means stand in.
struct SharedNetworkHistory: Decodable, Sendable {
    struct Point: Decodable, Sendable {
        let ts: Double
        let difficulty: Double
        init(ts: Double, difficulty: Double) { self.ts = ts; self.difficulty = difficulty }
    }
    let points: [Point]

    init(points: [Point]) { self.points = points }

    private enum CodingKeys: String, CodingKey { case points }
    private struct Wire: Decodable { let ts: Double?; let difficulty: Double? }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let wire = (try? c.decode([Wire?].self, forKey: .points)) ?? []
        points = wire.compactMap { w in
            guard let ts = w?.ts, ts > 0, let d = w?.difficulty, d > 0, d.isFinite else { return nil }
            return Point(ts: ts, difficulty: d)
        }
    }
}

/// Pool overview and the calculator share one request and a five-minute cache.
/// An explicit refresh bypasses the local TTL, while the service controls upstream polling.
/// The 7-day network history has its own request and cache, same rules.
actor SharedPublicData {
    static let shared = SharedPublicData()
    private let load: @Sendable () async throws -> SharedOverview
    private let loadHistory: @Sendable () async throws -> SharedNetworkHistory
    private var cached: SharedOverview?
    private var fetchedAt: Date?
    private var inFlight: Task<SharedOverview, Error>?
    private var history: (value: SharedNetworkHistory, at: Date)?
    private var historyInFlight: Task<SharedNetworkHistory, Error>?

    init(load: @escaping @Sendable () async throws -> SharedOverview = { try await SharedPublicData.fetch() },
         loadHistory: @escaping @Sendable () async throws -> SharedNetworkHistory = { try await SharedPublicData.fetchHistory() }) {
        self.load = load
        self.loadHistory = loadHistory
    }

    func networkHistory(force: Bool = false, at date: Date = Date()) async throws -> SharedNetworkHistory {
        if !force, let history, date.timeIntervalSince(history.at) < 300 { return history.value }
        if let historyInFlight { return try await historyInFlight.value }
        let task = Task { try await loadHistory() }
        historyInFlight = task
        defer { historyInFlight = nil }
        let value = try await task.value
        history = (value, date)
        return value
    }

    func overview(force: Bool = false, at date: Date = Date()) async throws -> SharedOverview {
        if !force, let cached, let fetchedAt, date.timeIntervalSince(fetchedAt) < 300,
           cached.isUsable(at: date) { return cached }
        if let inFlight { return try await inFlight.value }
        let task = Task {
            let value = try await load()
            guard value.isValid else { throw URLError(.badServerResponse) }
            return value
        }
        inFlight = task
        defer { inFlight = nil }
        let value = try await task.value
        // Our server is the only source: an old snapshot is still shown, under its own time, but
        // never kept as a fresh one — the next caller asks again.
        if value.isUsable(at: date) {
            cached = value
            fetchedAt = date
        }
        return value
    }

    private static func fetch() async throws -> SharedOverview {
        var request = URLRequest(url: URL(string: "https://pearlhub.net/v1/pools?real_cost=rolling")!)
        request.timeoutInterval = 12
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 2_000_000 else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(SharedOverview.self, from: data)
    }

    private static func fetchHistory() async throws -> SharedNetworkHistory {
        var request = URLRequest(url: URL(string: "https://pearlhub.net/v1/network/history?span=7d")!)
        request.timeoutInterval = 12
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 2_000_000 else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(SharedNetworkHistory.self, from: data)
    }
}

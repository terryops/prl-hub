import SwiftUI
import Combine
import Charts

/// Public, address-free overview of every Pearl mining pool.
///
/// Built from our server's snapshot (GET /v1/pools, the website's and the Android app's too): it
/// reads every pool's own API on one 5-minute cadence and counts each pool's blocks ON-CHAIN, from
/// our own node, by coinbase attribution — so the rows are comparable and the 出块 column doesn't
/// rest on the pools' self-reporting.

/// One sample of a pool's hashrate history (the server's 5-minute samples).
struct PoolHashratePoint: Identifiable, Sendable {
    let time: Double
    let hashrate: Double?
    var id: Double { time }
}

struct PoolOverview: Identifiable {
    let id: String          // unique per row (the pool's URL — 2Miners lists PPLNS and SOLO separately)
    let name: String
    let site: String
    let gradient: LinearGradient
    /// PPLNS · PPS · PROP · SOLO — shown next to the name, because it is what explains an
    /// outlying 收益/PH: a SOLO pool's payout is a lottery, not a rate.
    var feeType: String?
    var isSolo = false
    var poolHashrate: Double?      // raw H/s
    var networkHashrate: Double?   // raw H/s
    var miners: Int?
    var workers: Int?
    /// Blocks/day, measured over the sample window (not a raw count over an odd window).
    var blocksPerDay: Double?
    /// How many blocks the measurement rests on. Under ~20 the luck noise swamps the signal,
    /// so the row is marked "~" and can never take the green "best" badge.
    var blocksSample: Int = 0
    /// Measured earnings per PH·day (PRL), gross of fee: pool's blocks × reward ÷ hashrate.
    var earningsPerPH: Double?
    /// Gross theoretical PRL/PH·day on the same source/window as the observed yield.
    var theoreticalEarningsPerPH: Double?
    var blocksEstimated = false
    var feePercent: Double?
    /// True when the hashrate had to come from the pool's own API because the overview
    /// source doesn't carry one for it — footnoted, so the row isn't silently mixed-basis.
    var hashFromPoolAPI = false
    /// True for a row the primary source doesn't list at all and that was merged in from
    /// miningpoolstats (F2Pool). Also footnoted: its window is that source's, not this one's.
    var fromMiningPoolStats = false
    /// True when the row's fee / payout scheme was taken from the pool's OWN API because the
    /// aggregator has them wrong (Kryptex). Footnoted, since it changes how 收益/PH is derived.
    var feeFromPoolAPI = false
    var error: String?
    var hashrateHistory: [PoolHashratePoint] = []
    var averageHashrate7d: Double?
    var lastBlockDate: Date?
    var lifetimeBlocks: Int?
    var ppsMeasurement: PPSFeeMeasurement?
    var sharedPayouts: [PoolPayoutComparison]?
    var sharedTrustworthy: Bool?
    /// The service's 7-day block luck: the pool's blocks ÷ the blocks its reported work should
    /// have found, from five-minute samples. Nil until a week has been observed.
    var luck7d: SharedOverview.Luck?

    /// The blocks a PPLNS / PROP Real Cost needs the week's work to be worth before the service
    /// estimates it (MIN_PPLNS_BLOCKS in alerts/src/pplns.js). Web: REAL_COST_MIN_BLOCKS.
    static let realCostMinBlocks = 100.0

    /// Pools whose PPLNS / PROP Real Cost reaches back up to 30 days when the week is worth too few blocks
    /// (the `span` of their source in alerts/src/pplns.js): Jetski and Pearlhash.io. Web: realCostLongSpan.
    var realCostLongSpan: Bool { ["https://pearl.jetskipool.ai/", "https://pearlhash.io/"].contains(id) }

    /// Why a PPLNS / PROP Real Cost shows "—" when the week is the reason: the blocks the pool's
    /// hashrate was worth over its 7-day luck window, for the ⓘ beside the dash. Nil with a figure
    /// or a week big enough. Web: realCostFewBlocks.
    func realCostFewBlocks(_ payout: PoolPayoutComparison) -> Double? {
        let name = payout.scheme.trimmingCharacters(in: .whitespaces).uppercased()
        guard !isSolo, !payout.solo, !payout.rollingRequired, name == "PPLNS" || name == "PROP", payout.realFeePercent == nil,
              let blocks = luck7d?.expectedBlocks, blocks.isFinite, blocks > 0,
              blocks < Self.realCostMinBlocks else { return nil }
        return blocks
    }

    /// True when 预估收益 rests on the week rather than on one day of blocks.
    var usesWeekLuck: Bool {
        guard !isPPS, !isSolo, luck7d?.isUsable == true, let theory = theoreticalEarningsPerPH else { return false }
        return theory.isFinite && theory > 0
    }

    /// 预估收益 per PH·day, gross of fee. With a week of samples: today's theoretical yield ×
    /// the pool's 7-day luck — the luck is the pool's (a PPLNS miner gets it), the price is
    /// today's difficulty, the one PPS rows are quoted at. A day of ~20 blocks swings ±20% on
    /// luck alone, a week ~8%. Without the week, the 24h measurement.
    var estimatedEarningsPerPH: Double? {
        guard usesWeekLuck, let ratio = luck7d?.ratio, let theory = theoreticalEarningsPerPH else { return earningsPerPH }
        return ratio * theory
    }

    /// Observed block yield relative to the expected yield over the same window.
    /// A PPS contract's payout is independent of pool luck, so leave that comparison blank.
    var yieldRatio: Double? {
        guard !isPPS, !isSolo, let actual = earningsPerPH,
              let expected = theoreticalEarningsPerPH, expected > 0 else { return nil }
        return actual / expected
    }

    var share: Double? {
        guard let p = poolHashrate, let n = networkHashrate, n > 0 else { return nil }
        return p / n
    }
    /// PPS · PPS+ · FPPS — the pool pays a fixed rate per share, so its OWN luck never reaches
    /// the miner: it eats the variance and keeps the surplus. Deriving such a pool's yield
    /// from the blocks it happened to find therefore measures the wrong thing entirely —
    /// F2Pool's 4-block sample would price a 2% PPS contract as a lottery ticket. These rows
    /// carry the network's expected yield instead (see `networkYield` in build).
    var isPPS: Bool { (feeType ?? "").uppercased().hasPrefix("PPS") || (feeType ?? "").uppercased().hasPrefix("FPPS") }
    /// True when the measured yield rests on enough blocks to mean something. A PPS row's
    /// figure isn't measured at all, so it can't take the "best measured yield" badge either.
    var yieldTrustworthy: Bool {
        // The week's sample is the blocks its work should have found: a small pool that
        // found many by luck is still a small sample.
        if usesWeekLuck { return (luck7d?.expectedBlocks ?? 0) >= 20 }
        return sharedTrustworthy ?? (!isSolo && !isPPS && blocksSample >= 20 && earningsPerPH != nil)
    }

    /// The row's Real Cost for sorting: its first payout that has one (PF: PPS, then PPLNS),
    /// as on the Web.
    var realFeePercent: Double? {
        payoutComparisons.lazy.compactMap(\.realFeePercent).first
    }

    /// The row's best take-home yield across its payout schemes — what 预估收益 sorts by.
    var netYield: Double? { isSolo ? nil : payoutComparisons.compactMap(\.netPerPH).max() }

    /// A payout's take-home yield when it may take the green "best" mark: trustworthy
    /// shared-reward payouts only — a PPS figure is the network's, a SOLO one a lottery.
    func rankedYield(_ payout: PoolPayoutComparison) -> Double? {
        guard yieldTrustworthy, !isPPS, !isSolo, !payout.solo, !payout.isPPS else { return nil }
        return payout.netPerPH
    }

    /// The green mark: the highest `rankedYield` in the table, nil when nothing qualifies.
    static func bestYield(_ pools: [PoolOverview]) -> Double? {
        pools.flatMap { pool in pool.payoutComparisons.compactMap { pool.rankedYield($0) } }.max()
    }

    /// Keep PF as one physical pool, so its two contracts never double-count hashrate.
    var payoutComparisons: [PoolPayoutComparison] {
        if let sharedPayouts, !sharedPayouts.isEmpty {
            return sharedPayouts.map { original in
                var value = original
                if value.isPPS { value.measurement = ppsMeasurement }
                else if !value.solo, usesWeekLuck {
                    value.grossPerPH = estimatedEarningsPerPH
                    value.estimated = !yieldTrustworthy
                    value.weekly = true
                }
                return value
            }
        }
        if name == "Pearl Fortune", !isSolo {
            return [
                PoolPayoutComparison(scheme: "PPS", feePercent: Self.fortunePPSFee,
                                     grossPerPH: theoreticalEarningsPerPH,
                                     theoreticalPerPH: theoreticalEarningsPerPH, estimated: true,
                                     measurement: ppsMeasurement),
                PoolPayoutComparison(scheme: "PPLNS", feePercent: feePercent ?? 2,
                                     grossPerPH: earningsPerPH,
                                     theoreticalPerPH: theoreticalEarningsPerPH,
                                     estimated: blocksEstimated || blocksSample < 20),
            ]
        }
        return [PoolPayoutComparison(scheme: feeType ?? "—", feePercent: feePercent,
                                     grossPerPH: earningsPerPH,
                                     theoreticalPerPH: theoreticalEarningsPerPH,
                                     estimated: isPPS || blocksEstimated || blocksSample < 20,
                                     solo: isSolo, measurement: ppsMeasurement,
                                     poolWarning: !isSolo ? PoolPayoutComparison.poolWarning(id: id, name: name, isPPS: isPPS) : nil,
                                     mergeBonus: name == "F2Pool" && !isSolo ? .f2poolNOCK : nil)]
    }

    /// PF's PPS fee when the service is unreachable (its own API said 4% on 2026-10-23, down
    /// from 5%). The service reads the live figure; the PF summary this app falls back to has none.
    static let fortunePPSFee: Double = 4
}

/// Founding members' terms on a payout (Peryn's Founding Miners, while its sign-ups are open): their fee and, if it
/// ends, how many months after Pearl's FP8 upgrade. An ⓘ beside the fee; the figure stays everyone's fee.
struct PoolFounding: Equatable, Sendable {
    let fee: Double
    let afterFP8Months: Int?

    init?(fee: Double?, afterFP8Months: Double?) {
        guard let fee, fee.isFinite, fee >= 0, fee <= 100 else { return nil }
        self.fee = fee
        if let months = afterFP8Months, months.isFinite, months == months.rounded(), months > 0, months <= 60 {
            self.afterFP8Months = Int(months)
        } else {
            self.afterFP8Months = nil
        }
    }
}

/// Real Cost measured per fee tier (Peryn's PPS+, where Founding Miners pay less): which tier the figure is, and each
/// tier's figure, for the ⓘ beside it. The service shows the Founding tier while sign-ups are open.
struct PoolFeeTiers: Equatable, Sendable {
    enum Tier: String, Sendable { case founding, standard }
    struct Entry: Identifiable, Equatable, Sendable {
        let tier: Tier
        let percent: Double?
        var id: Tier { tier }
    }
    let shown: Tier
    let founding, standard: Double?

    init?(shown: String?, founding: Double?, standard: Double?) {
        guard let shown, let tier = Tier(rawValue: shown) else { return nil }
        self.shown = tier
        self.founding = founding.flatMap { $0.isFinite ? $0 : nil }
        self.standard = standard.flatMap { $0.isFinite ? $0 : nil }
    }

    /// The tier shown first, then the other.
    var entries: [Entry] {
        let all = [Entry(tier: .founding, percent: founding), Entry(tier: .standard, percent: standard)]
        return shown == .founding ? all : all.reversed()
    }
}

/// A second coin the pool pays on the same work (merged mining), quoted as roughly what share
/// of the PRL income it adds. Shown as a note under 预估收益 only: it is paid in another coin,
/// to an address the miner adds at the pool, so the yield, 真实费用 and the ranking leave it out.
struct PoolMergeBonus: Equatable, Sendable {
    let coin: String
    let minPercent: Double
    let maxPercent: Double

    init?(coin: String?, minPercent: Double?, maxPercent: Double?) {
        guard let coin = coin?.trimmingCharacters(in: .whitespaces), (1...12).contains(coin.count),
              coin.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }),
              let minPercent, let maxPercent, minPercent.isFinite, maxPercent.isFinite,
              minPercent >= 0, minPercent <= maxPercent, maxPercent <= 100 else { return nil }
        self.coin = coin; self.minPercent = minPercent; self.maxPercent = maxPercent
    }

    /// F2Pool's NOCK merged mining (from 2026-10-21; NOCK paid PPLNS at 1%), for the rows the app
    /// builds itself when the service is down. The service sends the same figures.
    static let f2poolNOCK = PoolMergeBonus(coin: "NOCK", minPercent: 1, maxPercent: 2)!
}

/// A dated, paired observation. Actual credits and independent theoretical work earnings
/// are inputs; the advertised commission is deliberately absent.
struct PPSFeeMeasurement: Codable, Sendable {
    static let defaultsKey = "pool.ppsMeasuredFees"
    let pool: String
    let scheme: String
    let netPRL: Double
    let expectedPRL: Double
    let start: Double
    let end: Double
    let measuredAt: Double
    let estimated: Bool
    let sampleCount: Int
    var theoryBasis: String? = nil
    /// Peryn's PPS+ is measured per fee tier: "founding" or "standard".
    var tier: String? = nil
    /// Peryn's per-address median Real Cost (matches the server's realFeePercent).
    var medianPercent: Double? = nil
    /// Actual mined days within the window, and their active span when narrower than start..end.
    var activeDays: Int? = nil
    var from: Double? = nil
    var to: Double? = nil

    var realFeePercent: Double? {
        guard theoryBasis == "hashrate_chain",
              netPRL.isFinite, netPRL >= 0, expectedPRL.isFinite, expectedPRL > 0,
              netPRL / expectedPRL <= 2,
              start.isFinite, end.isFinite, start > 0, end > start,
              measuredAt.isFinite, measuredAt >= end, sampleCount > 0 else { return nil }
        if pool == "Peryn", let median = medianPercent, median.isFinite, median >= -100, median <= 100 {
            return median
        }
        let value = (1 - netPRL / expectedPRL) * 100
        return value.isFinite ? value : nil
    }

    var period: (start: Double, end: Double) {
        if let from, let to, from.isFinite, to.isFinite, from >= start, to > from, to <= end {
            return (from, to)
        }
        return (start, end)
    }
}

/// A shared-reward output estimate. Conventional estimates use the pool's effort
/// correction. Rolling accepted-share estimates retain block luck in an explicit
/// count interval; their method and sample window travel with the value.
struct SharedRealFee: Sendable, Equatable {
    let percent: Double
    let start: Double
    let end: Double
    let rolling: RollingPoolCost?

    init?(percent: Double?, period: SharedOverview.Row.Payout.Period?, rolling: RollingPoolCost? = nil) {
        guard let percent, percent.isFinite, let period, period.start.isFinite, period.end.isFinite,
              period.start > 0, period.end > period.start else { return nil }
        self.percent = percent; self.start = period.start; self.end = period.end
        self.rolling = rolling
    }
}

/// A pool's orphans over the last week, from the service: `orphans` of its `blocks` never made it.
struct PoolOrphans: Sendable, Equatable {
    let orphans: Int
    let blocks: Int

    init?(_ wire: SharedOverview.Orphans?) {
        guard let orphans = wire?.orphans, let blocks = wire?.blocks,
              blocks > 0, orphans >= 0, orphans <= blocks else { return nil }
        self.orphans = orphans; self.blocks = blocks
    }

    var percent: Double { Double(orphans) / Double(blocks) * 100 }
}

/// What a shared-reward Real Cost is made of, in the ⓘ beside it: the fee, the same-window
/// multiplicative orphan cost `(1 − fee) × orphanRate`, and the rest (lost work and measurement
/// error). Each part is rounded to 2 decimals and `other` absorbs rounding so parts add up to total.
struct RealFeeBreakdown: Equatable {
    let fee: Double
    let orphans: PoolOrphans?
    let orphanPercent: Double?
    let other: Double
    let total: Double
    let days: Int?
    let capped: Bool

    init?(_ wire: SharedOverview.Row.Payout.Breakdown?) {
        guard let wire,
              wire.feePercent.isFinite, wire.orphanPercent.isFinite, wire.otherPercent.isFinite, wire.totalPercent.isFinite,
              wire.blocks > 0, wire.orphans >= 0, wire.orphans <= wire.blocks else { return nil }
        let round = { (x: Double) -> Double in let r = (x * 100).rounded() / 100; return r == 0 ? 0 : r }
        self.fee = round(wire.feePercent)
        self.total = round(wire.totalPercent)
        self.orphans = PoolOrphans(SharedOverview.Orphans(blocks: wire.blocks, orphans: wire.orphans))
        self.orphanPercent = round(wire.orphanPercent)
        self.other = round(total - self.fee - (self.orphanPercent ?? 0))
        self.days = wire.days.flatMap { $0 > 0 ? $0 : nil }
        self.capped = wire.capped == true
    }

    init?(fee: Double?, realCost: Double?, orphans: PoolOrphans?) {
        guard let fee, fee.isFinite, let realCost, realCost.isFinite else { return nil }
        let round = { (x: Double) -> Double in let r = (x * 100).rounded() / 100; return r == 0 ? 0 : r }
        self.fee = round(fee)
        self.total = round(realCost)
        self.orphans = orphans
        self.orphanPercent = orphans.map { round((1 - fee / 100) * $0.percent) }
        self.other = round(total - self.fee - (orphanPercent ?? 0))
        self.days = nil
        self.capped = false
    }
}

/// Income shortfall against theory: a PPS settlement measurement, or the service's estimate
/// for a shared-reward payout. SOLO leaves real cost blank.
struct PoolPayoutComparison {
    enum RealCostWarning: Equatable, Sendable { case negative, peryn, f2pool }

    static func poolWarning(id: String, name: String, isPPS: Bool = true) -> RealCostWarning? {
        if isPPS, id == "https://peryn.ai/" || name == "Peryn" { return .peryn }
        if id == "https://www.f2pool.com/" || name == "F2Pool" { return .f2pool }
        return nil
    }

    let scheme: String
    let feePercent: Double?
    var grossPerPH: Double?
    let theoreticalPerPH: Double?
    var estimated: Bool
    var solo = false
    var measurement: PPSFeeMeasurement?
    /// `grossPerPH` is today's theory × the pool's 7-day luck, not one day's blocks.
    var weekly = false
    /// Shared-reward payouts only; a PPS payout's Real Cost is its `measurement`.
    var sharedEstimate: SharedRealFee? = nil
    var rollingRequired = false
    var poolWarning: RealCostWarning? = nil
    /// Merged-mining income shown under 预估收益 ("另得 NOCK 约 1–2%"); never part of the yield or cost.
    var mergeBonus: PoolMergeBonus? = nil
    /// Founding members' fee, in an ⓘ beside the fee (Peryn).
    var founding: PoolFounding? = nil
    /// Real Cost per fee tier (Peryn's PPS+), listed in the Real Cost's ⓘ.
    var feeTiers: PoolFeeTiers? = nil
    /// The row's orphans over the last week, for fallback breakdown when server omits `serverBreakdown`.
    var orphans: PoolOrphans? = nil
    /// Same-window multiplicative breakdown sent by the server for effort-based PPLNS / PROP payouts.
    var serverBreakdown: SharedOverview.Row.Payout.Breakdown? = nil

    var isPPS: Bool { scheme.uppercased().hasPrefix("PPS") || scheme.uppercased().hasPrefix("FPPS") }

    /// The percentage the pool keeps from this payout. PPS-family: the measured Real Cost when
    /// non-negative, or the stated fee when unmeasured or negative — private rebates / cross-day
    /// adjustments on large sampled addresses must not inflate general Est. yield above 100%.
    /// Shared-reward: the fee only; luck is already in the gross figure. Same rule as Web's `payoutCost`.
    var costPercent: Double? {
        let measured = realFeePercent.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        guard let cost = isPPS ? (measured ?? feePercent) : feePercent, cost.isFinite else { return nil }
        return cost
    }

    var realCostWarning: RealCostWarning? {
        guard !solo, let cost = realFeePercent, cost.isFinite else { return nil }
        if cost < 0 { return .negative }
        return poolWarning
    }

    /// 预估收益 as shown: what a miner keeps, PRL per PH·day — the gross figure less
    /// `costPercent`. Unknown when either is missing, and for SOLO. Web's `netPerPH`.
    var netPerPH: Double? {
        guard !solo, let gross = grossPerPH, gross.isFinite, let cost = costPercent else { return nil }
        return gross * (1 - cost / 100)
    }

    var realFeePercent: Double? {
        guard !solo else { return nil }
        guard isPPS else { return sharedEstimate?.percent }
        guard let measurement, measurement.scheme.uppercased() == scheme.uppercased() else { return nil }
        return measurement.realFeePercent
    }

    /// Shown with "≈": every shared-reward estimate, and a PPS measurement that interpolated.
    var realFeeEstimated: Bool {
        realFeePercent != nil && (isPPS ? measurement?.estimated == true : true)
    }

    /// The window the Real Cost was measured over.
    var realFeePeriod: (start: Double, end: Double)? {
        guard realFeePercent != nil else { return nil }
        if isPPS, let measurement { return measurement.period }
        return sharedEstimate.map { ($0.start, $0.end) }
    }

    /// Both fee tiers' Real Cost, when the shown one was measured per tier.
    var realFeeTiers: PoolFeeTiers? {
        guard isPPS, realFeePercent != nil else { return nil }
        return feeTiers
    }

    /// PPLNS and PROP only: a PPS Real Cost is a settlement, with no parts to show.
    var realFeeBreakdown: RealFeeBreakdown? {
        guard !isPPS, !solo, sharedEstimate?.rolling == nil else { return nil }
        if let wire = RealFeeBreakdown(serverBreakdown) { return wire }
        return RealFeeBreakdown(fee: feePercent, realCost: realFeePercent, orphans: orphans)
    }
}

/// Which window the server's rows were measured over — it decides the footnotes: a 24h window
/// ("lordofpearls", the name the snapshot keeps for older apps) or a 1000-block one.
enum PoolsSource { case lordOfPearls, miningPoolStats, poolAPIs }

@MainActor
final class PoolsOverviewStore: ObservableObject {
    /// One store for the app's lifetime: the 矿池 section is rebuilt every time the user
    /// switches to it, and a per-view store refetched ~6 feeds from scratch on every switch.
    static let shared = PoolsOverviewStore()

    @Published var pools: [PoolOverview] = []
    @Published var loading = false
    /// Days the measured columns span (1 for lordofpearls' 24h window, ≈2.5 for
    /// miningpoolstats' 1000 blocks). Shown in the footnote so the numbers are legible.
    @Published var sampleDays: Double = 0
    /// Drives the footnotes; .poolAPIs until the server answers.
    @Published var source: PoolsSource = .poolAPIs
    @Published private(set) var updatedAt: Date?

    /// The server rebuilds its snapshot every 5 minutes, so re-entering the section within that
    /// shows what's here.
    private static let ttl: TimeInterval = 300
    private var fetchedAt: Date?

    /// `force`: pull-to-refresh — skip the TTL. Our server's snapshot (the website's and the
    /// Android app's too) is the one source: when it can't be had, the rows on screen stay, and the
    /// next visit asks again.
    func refresh(force: Bool = false) async {
        if loading { return }
        if !force, !pools.isEmpty, let t = fetchedAt, Date().timeIntervalSince(t) < Self.ttl { return }
        loading = true
        defer { loading = false }
        guard let snapshot = try? await SharedPublicData.shared.overview(force: force), !snapshot.rows.isEmpty,
              !Task.isCancelled else { return }
        pools = Self.listed(Self.build(snapshot))
        source = snapshot.source == "lordofpearls" ? .lordOfPearls : .miningPoolStats
        sampleDays = snapshot.source == "lordofpearls" ? 1 : (snapshot.rows.first?.sampleDays ?? 1)
        fetchedAt = Date()
        updatedAt = Date(timeIntervalSince1970: snapshot.ts)
    }

    // MARK: the server's snapshot → the table

    /// The table as shown: a pool delisted at its own request (PoolKind.isDelisted) gets no row, under its
    /// name or, from a directory, its domain; its hashrate is the network's rest.
    static func listed(_ rows: [PoolOverview]) -> [PoolOverview] {
        rows.filter { !PoolKind.isDelistedRow(name: $0.name, urls: [$0.id, $0.site]) }
    }

    /// Use the same normalized rows as Web, including each source's actual window.
    static func build(_ snapshot: SharedOverview) -> [PoolOverview] {
        snapshot.rows.map { row in
            var pool = PoolOverview(id: row.id, name: row.name, site: row.url,
                                    gradient: gradients[row.name] ?? Pearl.wash,
                                    feeType: row.scheme, isSolo: row.solo,
                                    poolHashrate: row.hashrate, networkHashrate: snapshot.network?.hashrate,
                                    miners: row.miners, blocksPerDay: row.blocksPerDay,
                                    blocksSample: row.blocksSample ?? 0,
                                    earningsPerPH: row.earningsPerPH,
                                    theoreticalEarningsPerPH: row.theoreticalEarningsPerPH,
                                    blocksEstimated: row.payouts?.first(where: { $0.scheme == row.scheme })?.estimated ?? ((row.blocksSample ?? 0) < 20),
                                    feePercent: row.fee, hashFromPoolAPI: row.hashFromPoolAPI ?? false,
                                    fromMiningPoolStats: row.source == "miningpoolstats",
                                    feeFromPoolAPI: row.feeFromPoolAPI ?? false)
            pool.hashrateHistory = (row.history ?? []).map { PoolHashratePoint(time: $0.ts, hashrate: $0.hashrate) }
            pool.averageHashrate7d = row.averageHashrate7d
            pool.lastBlockDate = row.lastBlockTime.map { Date(timeIntervalSince1970: $0) }
            pool.lifetimeBlocks = row.lifetimeBlocks
            pool.sharedTrustworthy = row.trustworthy
            pool.luck7d = row.luck?["7d"]
            // A payout without a scheme follows its row: on a PPS row it is the PPS contract, so
            // its Real Cost applies (Web's `payoutCost` reads the row's PPS flag the same way).
            let rowScheme = pool.isPPS ? pool.feeType : nil
            pool.sharedPayouts = row.payouts?.map {
                let own = $0.scheme?.trimmingCharacters(in: .whitespaces).isEmpty == false ? $0.scheme : nil
                var payout = PoolPayoutComparison(scheme: own ?? rowScheme ?? "—", feePercent: $0.fee,
                                     grossPerPH: $0.grossPerPH, theoreticalPerPH: row.theoreticalEarningsPerPH,
                                     estimated: $0.estimated, solo: $0.solo)
                payout.mergeBonus = $0.mergeBonus
                payout.founding = $0.founding
                payout.feeTiers = $0.feeTiers
                payout.poolWarning = !row.solo && !$0.solo ? PoolPayoutComparison.poolWarning(id: row.id, name: row.name, isPPS: payout.isPPS) : nil
                // A shared-reward payout's Real Cost is the service's estimate; a PPS one keeps
                // coming from the dated settlement measurement below.
                if !payout.isPPS, !payout.solo, !row.solo {
                    payout.rollingRequired = row.name == "HeroMiners"
                    let rolling = $0.realFeeEstimate?.validated(percent: $0.realFeePercent, period: $0.realFeePeriod)
                    if (!payout.rollingRequired && !$0.hasRollingEstimate) || rolling != nil {
                        payout.sharedEstimate = SharedRealFee(percent: $0.realFeePercent, period: $0.realFeePeriod, rolling: rolling)
                        payout.serverBreakdown = $0.realFeeBreakdown
                    }
                    payout.orphans = PoolOrphans(row.orphans)
                }
                return payout
            }
            if let observation = row.realFeeMeasurement, observation.pool == row.name,
               observation.realFeePercent != nil,
               pool.payoutComparisons.contains(where: { $0.isPPS && $0.scheme == observation.scheme }) {
                pool.ppsMeasurement = observation
            }
            return pool
        }
    }

    /// Each pool's own colour — the same in either palette (配色), so from `Pearl.classic`.
    private static let gradients: [String: LinearGradient] = [
        "AlphaPool": Pearl.classic.brand, "Lucky Pool": Pearl.classic.mint, "HeroMiners": Pearl.classic.positive,
        "Pearl Fortune": Pearl.classic.sunrise, "Kryptex": Pearl.classic.negative,
        // Teal-led, matching the slice the donut already gives F2Pool.
        "F2Pool": LinearGradient(colors: [Pearl.classic.teal, Pearl.classic.accent],
                                 startPoint: .topLeading, endPoint: .bottomTrailing),
    ]
}

/// Pool overview rendered as a section inside the PRL monitor's segmented control.
struct PoolsOverviewSection: View {
    @ObservedObject private var store = PoolsOverviewStore.shared
    @Environment(\.locale) private var locale
    @State private var showingNotes = false
    @State private var showingShare = false

    var body: some View {
        GeometryReader { geometry in
            // The phone's table (PoolComparisonTable.mobileTable) takes the same cut.
            let compact = geometry.size.width - 60 < 720
            ScrollView {
                VStack(alignment: .leading, spacing: compact ? 14 : 20) {
                    // No page title: the 矿池 pill right above already names the page.
                    updateStatus
                    if store.pools.isEmpty && store.loading {
                        ProgressView().frame(maxWidth: .infinity, minHeight: 200)
                    } else if store.pools.isEmpty {
                        PearlEmptyState(systemImage: "server.rack", title: Loc("暂时无法获取矿池数据")) {
                            Button { Task { await store.refresh(force: true) } } label: {
                                Label(Loc("重试"), systemImage: "arrow.clockwise")
                            }
                            .buttonStyle(.bordered)
                        }
                    } else {
                        PoolComparisonTable(pools: store.pools, source: store.source,
                                            availableWidth: min(geometry.size.width - 60, 1500))
                        DisclosureGroup(Loc("数据说明"), isExpanded: $showingNotes) {
                            PoolComparisonNotes(pools: store.pools, sampleDays: store.sampleDays,
                                                source: store.source)
                                .padding(.top, 12)
                        }
                        .font(.callout)
                        .pearlCard(padding: 16, radius: 12)
                        DisclosureGroup(Loc("算力占比"), isExpanded: $showingShare) {
                            HashShareChart(pools: store.pools).padding(.top, 12)
                        }
                        .font(.callout)
                        .pearlCard(padding: 16, radius: 12)
                    }
                }
                .padding(compact ? 16 : 20)
                .frame(maxWidth: 1540)
                .frame(maxWidth: .infinity)
            }
            .refreshable { await store.refresh(force: true) }
        }
        .task { await store.refresh() }
    }

    private var updateStatus: some View {
        HStack(spacing: 12) {
            if let updated = store.updatedAt {
                Text(Loc("更新于 %@", updated.formatted(.dateTime.hour().minute().locale(locale))))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text(store.source == .miningPoolStats ? f(store.sampleDays, 1) + "d" : "24h")
                .font(.callout.weight(.semibold).monospacedDigit())
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(Pearl.surface, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Pearl.surfaceEdge))
            Button { Task { await store.refresh(force: true) } } label: {
                if store.loading { ProgressView().controlSize(.small) }
                else { Image(systemName: "arrow.clockwise") }
            }
            .buttonStyle(.plain)
            .disabled(store.loading)
            .accessibilityLabel(Loc("刷新矿池数据"))
        }
    }
}

/// A roomy comparison table on iPad/Mac; the same metrics stack on a narrow phone.
/// Missing figures stay missing, and the existing PPS / low-sample distinctions remain visible.
private struct PoolComparisonTable: View {
    let pools: [PoolOverview]
    let source: PoolsSource
    let availableWidth: CGFloat
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.locale) private var locale
    @State private var sortColumn: Column = .hashrate
    @State private var ascending = false

    private enum Column: CaseIterable {
        case name, hashrate, trend, earnings, blocks, fee, realFee, lastBlock

        var fraction: CGFloat {
            switch self {
            case .name: 0.18
            case .hashrate: 0.14
            case .trend: 0.105
            case .earnings: 0.14
            case .blocks: 0.11
            case .fee: 0.08
            case .realFee: 0.12
            case .lastBlock: 0.125
            }
        }
    }

    private var tableWidth: CGFloat { max(availableWidth, 1080) }
    /// The phone's table. Each cell keeps to its figure and one line under it, so a
    /// row stays short and the eye can run down a column.
    private var compact: Bool { availableWidth < 720 }
    /// 预估收益 cell heights of the rows that carry a merged-mining bonus (see `rowHeight`).
    @State private var bonusCellHeights: [String: CGFloat] = [:]
    private var lineGap: CGFloat { compact ? 3 : 8 }
    private var best: Double? { PoolOverview.bestYield(pools) }
    private func isBest(_ pool: PoolOverview, _ payout: PoolPayoutComparison) -> Bool {
        guard let mark = pool.rankedYield(payout) else { return false }
        return mark == best
    }
    /// The arithmetic behind a 预估收益 figure, for the pointer tooltip (Web's title).
    private func yieldFormula(_ payout: PoolPayoutComparison) -> String {
        guard let net = payout.netPerPH, let gross = payout.grossPerPH, let cost = payout.costPercent else { return "" }
        return "\(f(gross, 4)) × (1 − \(f(cost, 2))%) = \(f(net, 4)) PRL"
    }
    private var sortedPools: [PoolOverview] {
        let selectedColumn = sortColumn
        let ascending = ascending
        return pools.sorted { a, b in
            if selectedColumn == .name {
                return ascending ? a.name < b.name : a.name > b.name
            }
            func value(_ pool: PoolOverview) -> Double? {
                switch selectedColumn {
                case .hashrate: pool.poolHashrate
                case .earnings: pool.netYield
                case .blocks: pool.blocksPerDay
                case .fee: pool.feePercent
                case .realFee: pool.realFeePercent
                case .lastBlock: pool.lastBlockDate?.timeIntervalSince1970
                default: nil
                }
            }
            // Missing values always sort to the end, including in ascending order.
            guard let av = value(a) else { return value(b) == nil ? a.name < b.name : false }
            guard let bv = value(b) else { return true }
            if av == bv { return a.name < b.name }
            return ascending ? av < bv : av > bv
        }
    }

    var body: some View {
        table.onPreferenceChange(BonusCellHeightKey.self) { bonusCellHeights = $0 }
    }

    @ViewBuilder private var table: some View {
        if availableWidth < 720 {
            mobileTable
        } else {
            ScrollView(.horizontal) {
                VStack(spacing: 0) {
                    headerRow
                    ForEach(sortedPools) { pool in
                        Divider()
                        dataRow(pool)
                    }
                }
                .frame(width: tableWidth)
            }
            .background(Pearl.surface)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Pearl.surfaceEdge, lineWidth: 1))
        }
    }

    // One shared horizontal scroll keeps every pool's columns aligned. The name
    // column stays outside it, so the pool remains identifiable at any offset.
    private var mobileColumns: [Column] { [.hashrate, .realFee, .fee, .earnings, .blocks, .trend, .lastBlock] }
    private func mobileWidth(_ column: Column) -> CGFloat {
        switch column {
        case .name: 120
        case .hashrate: 128
        case .realFee: 118
        case .fee: 90
        case .earnings: 132
        case .blocks: 116
        case .trend: 110
        case .lastBlock: 124
        }
    }
    private func rowHeight(_ pool: PoolOverview) -> CGFloat {
        let schemes = pool.payoutComparisons.count > 1
        let base: CGFloat = compact ? (schemes ? 108 : 76) : (schemes ? 126 : 100)
        // A row with 另得 NOCK… grows to its measured 预估收益 cell when that outgrows the fixed
        // height (two lines of French or Hindi at the largest text size did, by a point or two).
        guard let cell = bonusCellHeights[pool.id] else { return base }
        return max(base, (cell + (compact ? 16 : 24)).rounded(.up))
    }

    private var mobileTable: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 0) {
                VStack(spacing: 0) {
                    heading(.name, width: mobileWidth(.name))
                    ForEach(sortedPools) { pool in
                        Divider()
                        VStack(alignment: .leading, spacing: lineGap) {
                            HStack(spacing: 4) {
                                if let url = URL(string: pool.site), ["http", "https"].contains(url.scheme ?? "") {
                                    Link(pool.name, destination: url).foregroundStyle(.primary)
                                } else { Text(pool.name) }
                                if pool.id == "https://pearlhash.io/" {
                                    PoolNoteHelpButton(label: pool.name, text: Loc("Pearlhash.io 是新上线的 PearlHash 矿池，公开了更完整的统计数据，并支持多种第三方客户端软件接入。"))
                                }
                            }
                            Text(pool.share.map { f($0 * 100, 1) + "%" } ?? "—")
                                .font(.caption2).foregroundStyle(.secondary)
                            if pool.isSolo { Text("SOLO").font(.caption2).foregroundStyle(.orange) }
                        }
                        .font(.system(size: 14, weight: .semibold))
                        .multilineTextAlignment(.leading)   // a Link that wraps centres its lines
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 10)
                        .frame(width: mobileWidth(.name), height: rowHeight(pool), alignment: .leading)
                    }
                }
                .frame(width: mobileWidth(.name))
                .accessibilityIdentifier("pool-comparison-names")
                Rectangle().fill(Pearl.surfaceEdge).frame(width: 1)
                ScrollView(.horizontal) {
                    VStack(spacing: 0) {
                        HStack(spacing: 0) {
                            ForEach(mobileColumns, id: \.self) { heading($0, width: mobileWidth($0)) }
                        }
                        ForEach(sortedPools) { pool in
                            Divider()
                            HStack(spacing: 0) {
                                ForEach(mobileColumns, id: \.self) { column in
                                    cell(pool, column: column)
                                        .padding(.horizontal, 8)
                                        .frame(width: mobileWidth(column), alignment: .trailing)
                                }
                            }
                            .frame(height: rowHeight(pool))
                        }
                    }
                }
                .accessibilityIdentifier("pool-comparison-metrics")
            }
        }
        .background(Pearl.surface)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Pearl.surfaceEdge))
        .accessibilityIdentifier("pool-comparison-table")
    }

    private func columnTitle(_ column: Column) -> String {
        switch column {
        case .name: Loc("矿池")
        case .hashrate: Loc("总算力")
        case .trend: Loc("7 天算力")
        case .earnings: Loc("预估收益")
        case .blocks: Loc(source == .miningPoolStats ? "出块/天" : "24h 出块")
        case .fee: Loc("手续费")
        case .realFee: Loc("真实费用")
        case .lastBlock: Loc("最近出块")
        }
    }

    private var headerRow: some View {
        HStack(spacing: 0) {
            ForEach(Column.allCases, id: \.self) { column in
                heading(column, width: tableWidth * column.fraction)
            }
        }
    }

    private func heading(_ column: Column, width: CGFloat) -> some View {
        HStack(spacing: 4) {
            if column == .trend {
                Text(columnTitle(column)).frame(maxWidth: .infinity)
            } else {
                Button {
                    if sortColumn == column { ascending.toggle() }
                    else { sortColumn = column; ascending = column == .fee || column == .realFee || column == .name }
                } label: {
                    HStack(spacing: 5) {
                        Text(columnTitle(column))
                        if sortColumn == column {
                            Image(systemName: ascending ? "arrow.up" : "arrow.down").font(.caption2)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: column == .name ? .leading : .trailing)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            if column == .realFee, availableWidth >= 720 { RealFeeHelpButton() }
        }
        .padding(.horizontal, availableWidth < 720 ? 8 : 16)
        .frame(width: width)
        .foregroundStyle(sortColumn == column ? Color.primary : .secondary)
        .font(.caption.weight(.medium))
        .frame(height: 46)
        .background(Color.primary.opacity(0.025))
    }


    private func dataRow(_ pool: PoolOverview) -> some View {
        HStack(spacing: 0) {
            ForEach(Column.allCases, id: \.self) { column in
                cell(pool, column: column)
                    .padding(.horizontal, 16)
                    .frame(width: tableWidth * column.fraction,
                           alignment: column == .name ? .leading : .trailing)
            }
        }
        .frame(height: rowHeight(pool))
        .background(alignment: .leading) {
            Color.cyan.opacity(colorScheme == .dark ? 0.10 : 0.07)
                .frame(width: tableWidth * min(max(pool.share ?? 0, 0), 1))
        }
    }

    @ViewBuilder private func cell(_ pool: PoolOverview, column: Column) -> some View {
        switch column {
        case .name: poolName(pool)
        case .hashrate:
            VStack(alignment: .trailing, spacing: lineGap) {
                value(pool.poolHashrate.map(formatHashrate))
                if let average = pool.averageHashrate7d {
                    secondary(Loc("7 天均值 %@", formatHashrate(average)))
                } else if let miners = pool.miners {
                    secondary("\(Loc("矿工")) · \(miners.formatted())")
                }
            }
        case .trend:
            PoolHashrateSparkline(points: pool.hashrateHistory).frame(height: 42)
        case .earnings:
            VStack(alignment: .trailing, spacing: lineGap) {
                ForEach(pool.payoutComparisons.indices, id: \.self) { index in
                    let comparison = pool.payoutComparisons[index]
                    let contract = comparison.scheme.hasPrefix("PPS") || comparison.scheme.hasPrefix("FPPS")
                    // What a miner keeps: the gross figure less the pool's cut (`costPercent`).
                    value(comparison.netPerPH.map {
                        (contract ? "≈" : (comparison.estimated ? "~" : "")) + f($0, 1) + " PRL"
                    }, color: isBest(pool, comparison) ? .green : .primary)
                    .help(yieldFormula(comparison))
                    if pool.payoutComparisons.count > 1 { secondary(comparison.scheme) }
                }
                secondary(pool.usesWeekLuck ? Loc("每 PH/天 · 7 天") : Loc("每 PH/天"))
                // Income on top of the PRL figure, so it sits with the yield, not the fee — and in
                // grey: green in this column means the best yield, and the bonus never counts there.
                if let bonus = pool.payoutComparisons.lazy.compactMap(\.mergeBonus).first {
                    // Up to two lines, broken between words and right-aligned, never shrunk or cut:
                    // the phone's cell is 116 pt and French/Turkish run past it. "约 1–2%" is glued
                    // in the string table and the range here, so the figure never splits.
                    Text(Loc("另得 %@ 约 %@%%", bonus.coin, mergeBonusRange(bonus)))
                        .font(.caption).foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .background {
                if pool.payoutComparisons.contains(where: { $0.mergeBonus != nil }) {
                    GeometryReader { g in
                        Color.clear.preference(key: BonusCellHeightKey.self, value: [pool.id: g.size.height])
                    }
                }
            }
        case .blocks:
            VStack(alignment: .trailing, spacing: lineGap) {
                value(pool.blocksPerDay.map {
                    (pool.fromMiningPoolStats || source == .miningPoolStats ? "≈" : "") +
                        f($0, $0 < 10 && $0 != $0.rounded() ? 1 : 0)
                })
                if pool.fromMiningPoolStats { secondary(Loc("出块/天")) }
                else if let ratio = pool.yieldRatio {
                    secondary(Loc("%@ 的理论值", f(ratio * 100, 0) + "%"))
                }
            }
        case .fee, .realFee:
            VStack(alignment: .trailing, spacing: lineGap) {
                // Every payout gets its line, as on the Web: PF shows its PPS settlement and
                // its PPLNS estimate one above the other.
                ForEach(pool.payoutComparisons.indices, id: \.self) { index in
                    let comparison = pool.payoutComparisons[index]
                    let amount = column == .fee ? comparison.feePercent : comparison.realFeePercent
                    HStack(spacing: 4) {
                        if column == .realFee, amount != nil || comparison.rollingRequired {
                            RealFeeHelpButton(payout: comparison)
                        }
                        // A "—" whose week is worth too few blocks to take luck out (Jetski, Pearlhash.io): why, in an ⓘ beside it.
                        if column == .realFee, amount == nil, let blocks = pool.realCostFewBlocks(comparison) {
                            PearlInfoTip(pool.realCostLongSpan
                                ? Loc("%1$@ 近 7 天的算力只够出约 %2$@ 块，块太少，扣不准出块运气。统计期会往前放宽，最多 30 天，满 %3$@ 块就显示真实费用。",
                                      pool.name, f(blocks, 0), f(PoolOverview.realCostMinBlocks, 0))
                                : Loc("%1$@ 近 7 天的算力只够出约 %2$@ 块，块太少，扣不准出块运气。满 %3$@ 块才显示真实费用。",
                                      pool.name, f(blocks, 0), f(PoolOverview.realCostMinBlocks, 0)))
                                .accessibilityLabel(Loc("真实费用说明"))
                        }
                        // Founding members' fee (Peryn) beside everyone's, as the Real Cost's ⓘ sits beside its figure.
                        if column == .fee, amount != nil, let founding = comparison.founding {
                            PearlInfoTip(foundingText(founding))
                                .accessibilityLabel([Loc("创始矿工费率"), comparison.scheme].joined(separator: " · "))
                        }
                        value(amount.map {
                            (column == .realFee && comparison.realFeeEstimated ? "≈" : "") +
                                (column == .realFee ? f($0, 2) + "%" : percent($0))
                        })
                    }
                    secondary(pool.payoutComparisons.count > 1 ? comparison.scheme : (pool.feeType ?? "—"))
                    // On a phone, and on a row with two schemes (which has no room for two
                    // more lines), the sample period is left to the ⓘ beside the figure.
                    if column == .realFee, !compact, pool.payoutComparisons.count == 1,
                       let period = comparison.realFeePeriod {
                        // One line, shrunk if it must: wrapped, it filled the row.
                        Text(Loc("样本 %@", samplePeriod(period)))
                            .font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1).minimumScaleFactor(0.7)
                    }
                }
            }
        case .lastBlock:
            VStack(alignment: .trailing, spacing: lineGap) {
                if let date = pool.lastBlockDate {
                    value(relativeDate(date))
                } else { value(nil) }
                if let count = pool.lifetimeBlocks { secondary(Loc("累计 %@ 块", count.formatted())) }
            }
        }
    }

    private func poolName(_ pool: PoolOverview) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(pool.name).font(.system(size: 20, weight: .semibold))
                if pool.id == "https://pearlhash.io/" {
                    PoolNoteHelpButton(label: pool.name, text: Loc("Pearlhash.io 是新上线的 PearlHash 矿池，公开了更完整的统计数据，并支持多种第三方客户端软件接入。"))
                }
                if let url = URL(string: pool.site), ["http", "https"].contains(url.scheme ?? "") {
                    Link(destination: url) {
                        Image(systemName: "arrow.up.right.square").font(.caption)
                            .foregroundStyle(.secondary)
                    }.accessibilityLabel(pool.name)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            secondary(pool.share.map { Loc("全网占比 %@", f($0 * 100, 1) + "%") } ?? "—")
            if pool.isSolo { Text("SOLO").font(.caption2.weight(.medium)).foregroundStyle(.orange) }
        }
    }

    private func value(_ text: String?, color: Color = .primary) -> some View {
        Text(text ?? "—")
            .font(.system(size: availableWidth < 720 ? 15 : availableWidth < 1280 ? 18 : 20, weight: .semibold).monospacedDigit())
            .foregroundStyle(text == nil ? .secondary : color)
            .fixedSize(horizontal: true, vertical: false)
    }

    private func secondary(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary)
            .lineLimit(compact ? 1 : nil).minimumScaleFactor(compact ? 0.8 : 1)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func foundingText(_ founding: PoolFounding) -> String {
        guard let months = founding.afterFP8Months else { return Loc("创始矿工 %@。报名到 Pearl FP8 升级截止。", percent(founding.fee)) }
        return Loc("创始矿工 %@，到 Pearl FP8 升级后 %@ 个月。报名到 Pearl FP8 升级截止。", percent(founding.fee), months.formatted())
    }

    private func percent(_ amount: Double) -> String {
        let rounded = (amount * 10).rounded() / 10
        return f(rounded == 0 ? 0 : rounded, rounded == rounded.rounded() ? 0 : 1) + "%"
    }

    /// The "1–2" of "另得 NOCK 约 1–2%" (each language places the % itself): one figure when
    /// the range is a single value.
    private func mergeBonusRange(_ bonus: PoolMergeBonus) -> String {
        let number = { (x: Double) in String(self.percent(x).dropLast()) }
        // Word joiners: a line may break after an en dash, and "1–" / "2%" must stay together.
        return bonus.minPercent == bonus.maxPercent ? number(bonus.minPercent)
            : number(bonus.minPercent) + "\u{2060}–\u{2060}" + number(bonus.maxPercent)
    }

    /// Month and day only ("10/14 – 10/20"): with the year the column wrapped it onto a
    /// second line and filled the row. The ⓘ beside the figure gives the full window.
    private func samplePeriod(_ period: (start: Double, end: Double)) -> String {
        let formatter = DateIntervalFormatter()
        formatter.locale = locale
        formatter.dateTemplate = "Md"
        return formatter.string(from: Date(timeIntervalSince1970: period.start),
                                to: Date(timeIntervalSince1970: period.end))
    }

    private func relativeDate(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = locale
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}

/// A blue question-mark popover button next to a pool name (e.g. Pearlhash.io).
private struct PoolNoteHelpButton: View {
    let label: String
    let text: String
    @State private var showing = false

    var body: some View {
        Button { showing = true } label: {
            Image(systemName: "questionmark.circle")
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(Color.accentColor)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .help(text)
        .popover(isPresented: $showing, arrowEdge: .top) {
            HStack(alignment: .top, spacing: 10) {
                Text(text)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                Button { showing = false } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Loc("关闭"))
            }
            .foregroundStyle(.primary)
            .padding(16)
            .frame(width: 280)
            .fixedSize(horizontal: false, vertical: true)
            .presentationCompactAdaptation(.popover)
        }
    }
}

/// Shared explanation next to the desktop column title and each phone metric.
/// Its button stays separate from sorting so opening help never reorders pools.
private struct RealFeeHelpButton: View {
    var payout: PoolPayoutComparison? = nil
    @Environment(\.locale) private var locale
    @State private var showingExplanation = false

    private var period: String? {
        guard let window = payout?.realFeePeriod else { return nil }
        let formatter = DateIntervalFormatter()
        formatter.locale = locale
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter.string(from: Date(timeIntervalSince1970: window.start),
                                to: Date(timeIntervalSince1970: window.end))
    }

    private var warningText: String? {
        switch payout?.realCostWarning {
        case .negative:
            Loc("公开样本取自链上大额收款地址，可能含大额补贴或跨日补结，且该池未公开逐日结算明细；普通地址按公示费率扣费，预估收益仍按公示费率计算。")
        case .peryn:
            Loc("Peryn 对大算力地址设有非公开返点分层（重算已剔除 > 50 PH/s 及标有特殊返点身份的地址），且不提供历史 API，地址页面仅保留近期每日算力，无法对早期窗口回溯复核。")
        case .f2pool:
            Loc("F2Pool 不公开任何账户页面、区块列表或逐笔结算明细；该数值仅基于单一只读账户的每日汇总测算，不含逐小时算力明细，与首页价格的差额来源未公开。")
        case nil:
            nil
        }
    }

    private func withWarning(_ base: String) -> String {
        guard let warn = warningText else { return base }
        return warn + "\n\n" + base
    }

    private var baseExplanation: String {
        if payout?.rollingRequired == true, payout?.sharedEstimate == nil {
            return Loc("暂无可用的滚动估计；需要至少五个完整 UTC 日、100 个块及其工作量记录。")
        }
        guard let payout, let period else {
            return Loc("这是按各矿池标注的样本时间段，计算的实际结算收益相对理论收益的折损率。")
        }
        if let rolling = payout.sharedEstimate?.rolling { return rollingExplanation(rolling, period: period) }
        if let parts = payout.realFeeBreakdown {
            // The hover text on the Mac: the same parts on one line.
            var terms = ["\(Loc("手续费")) \(Self.percent(parts.fee))"]
            if let orphans = parts.orphanPercent { terms.append("\(Loc("孤块")) \(Self.percent(orphans))") }
            terms.append("\(Loc("其他")) \(Self.percent(parts.other))")
            return Loc("%@ · 已扣除出块运气", period) + "\n" + terms.joined(separator: " + ") + " ≈ " + Self.percent(parts.total)
        }
        if let tiers = payout.realFeeTiers {
            return Loc("这是 %@ 期间，实际结算收益相对理论收益的折损率。", period) + "\n" +
                tiers.entries.map { "\(Self.tierName($0.tier)) \(Self.tierValue($0.percent))" }.joined(separator: " · ")
        }
        return payout.isPPS
            ? Loc("这是 %@ 期间，实际结算收益相对理论收益的折损率。", period)
            : Loc("这是 %@ 期间按矿池出块和公示池费估算的折损率，已扣除出块运气，剩下的是池费和矿池损耗的算力。", period)
    }

    private var explanation: String { withWarning(baseExplanation) }

    private static func percent(_ value: Double) -> String { f(value, 2) + "%" }
    private static func tierName(_ tier: PoolFeeTiers.Tier) -> String { Loc(tier == .founding ? "创始矿工地址" : "普通地址") }
    private static func tierValue(_ percent: Double?) -> String { percent.map { "≈" + Self.percent($0) } ?? "—" }

    private func rollingExplanation(_ value: RollingPoolCost, period: String) -> String {
        let sampleLine = value.theoryBasis == "accepted_share_work"
            ? Loc("主链出块 %1$@ 个；已接受 share 工作量对应约 %2$@ 个理论块。", value.blocksSample.formatted(), f(value.work, 2))
            : Loc("发现 %1$@ 个块，其中 %2$@ 个孤块；已接受 share 工作量对应约 %3$@ 个理论块。",
                  value.poolBlocks.formatted(), value.orphans.formatted(), f(value.work, 2))
        var lines = [Loc("%@ 天统计估计", value.days.formatted()), period, sampleLine,
            Loc("发现块效率：%1$@；95%% 计数误差参考区间：%2$@～%3$@。", Self.percent(value.foundYield * 100),
                Self.percent(value.foundYield95[0] * 100), Self.percent(value.foundYield95[1] * 100)),
            Loc("成本的 95%% 计数误差参考区间：%1$@～%2$@。", Self.percent(value.cost95[0]), Self.percent(value.cost95[1]))]
        if value.lossUnconfirmed { lines.append(Loc("尚未确认长期折损；观测产出仍包含出块运气的影响。")) }
        lines.append(Loc("以矿池记录的已接受 share 工作量为基准，手续费 %@ 与孤块损失各计一次。区间不包含算力上报和矿池计数误差。", Self.percent(value.feePercent)))
        return lines.joined(separator: "\n\n")
    }

    @ViewBuilder private var content: some View {
        if let payout, let period, let rolling = payout.sharedEstimate?.rolling {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let warn = warningText {
                        Text(warn).font(.callout).foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text(rollingExplanation(rolling, period: period))
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }.frame(maxHeight: 400)
        } else if let payout, let period, let tiers = payout.realFeeTiers {
            // Peryn: measured per fee tier, the figure's tier first and bold.
            VStack(alignment: .leading, spacing: 12) {
                if let warn = warningText {
                    Text(warn).font(.callout).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(Loc("这是 %@ 期间，实际结算收益相对理论收益的折损率。", period))
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(spacing: 6) {
                    ForEach(tiers.entries) { entry in
                        part(Self.tierName(entry.tier), value: Self.tierValue(entry.percent), emphasized: entry.tier == tiers.shown)
                    }
                }
            }
        } else if let payout, let period, let parts = payout.realFeeBreakdown {
            VStack(alignment: .leading, spacing: 12) {
                if let warn = warningText {
                    Text(warn).font(.callout).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(Loc("%@ · 已扣除出块运气", period))
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(spacing: 6) {
                    part(Loc("手续费"), value: Self.percent(parts.fee))
                    if let orphans = parts.orphans, let percent = parts.orphanPercent {
                        part(Loc("孤块"), detail: Loc("%1$@/%2$@ 块", orphans.orphans.formatted(), orphans.blocks.formatted()),
                             value: Self.percent(percent))
                    }
                    part(Loc("其他"), value: Self.percent(parts.other))
                    Divider()
                    part(Loc("真实费用"), value: "≈" + Self.percent(parts.total), emphasized: true)
                }
                VStack(alignment: .leading, spacing: 4) {
                    if parts.orphans != nil { Text(Loc("孤块：统计期内该池找到、但没被链收录的块，没有奖励。")) }
                    Text(Loc("其他：矿池损耗的算力和统计误差。"))
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        } else {
            VStack(alignment: .leading, spacing: 10) {
                if let warn = warningText {
                    Text(warn).font(.callout).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(baseExplanation)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func part(_ label: String, detail: String? = nil, value: String, emphasized: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            // The count goes under the name when both don't fit on one line ("Orphan-Blöcke 7/671 Blöcke").
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(label).fixedSize()
                    if let detail { Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize() }
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(label)
                    if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
                }
            }
            Spacer(minLength: 8)
            Text(value).monospacedDigit().fixedSize()
        }
        .font(.callout.weight(emphasized ? .semibold : .regular))
        .accessibilityElement(children: .combine)
    }

    var body: some View {
        let hasWarning = payout?.realCostWarning != nil
        Button { showingExplanation = true } label: {
            Image(systemName: hasWarning ? "exclamationmark.circle" : "info.circle")
                .font(.system(size: 14, weight: hasWarning ? .medium : .regular))
                .foregroundStyle(hasWarning ? Color.orange : .secondary)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Loc("真实费用说明"))
        .accessibilityIdentifier("pool-real-fee-help")
        .help(explanation)
        .popover(isPresented: $showingExplanation, arrowEdge: .top) {
            HStack(alignment: .top, spacing: 10) {
                content
                Button { showingExplanation = false } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Loc("关闭"))
            }
            .foregroundStyle(.primary)
            .padding(16)
            .frame(width: 280)
            .fixedSize(horizontal: false, vertical: true)
            .presentationCompactAdaptation(.popover)
        }
    }
}

/// The chart uses source timestamps and preserves gaps in the delta-encoded feed.
private struct PoolHashrateSparkline: View {
    let points: [PoolHashratePoint]

    var body: some View {
        if points.compactMap(\.hashrate).count >= 2 {
            Canvas { context, size in
                let valid = points.compactMap(\.hashrate)
                guard let first = points.first, let last = points.last, last.time > first.time,
                      let low = valid.min(), let high = valid.max() else { return }
                let range = max(high - low, max(high * 0.02, 1))
                var line = Path()
                var connected = false
                var lastPosition: CGPoint?
                for sample in points {
                    guard let rate = sample.hashrate else { connected = false; continue }
                    let x = 2 + (size.width - 4) * (sample.time - first.time) / (last.time - first.time)
                    let y = 3 + (size.height - 6) * (high == low ? 0.5 : 1 - (rate - low) / range)
                    let position = CGPoint(x: x, y: y)
                    if connected { line.addLine(to: position) } else { line.move(to: position) }
                    connected = true
                    lastPosition = position
                }
                var baseline = Path()
                baseline.move(to: CGPoint(x: 2, y: size.height - 1))
                baseline.addLine(to: CGPoint(x: size.width - 2, y: size.height - 1))
                context.stroke(baseline, with: .color(.secondary.opacity(0.18)), lineWidth: 1)
                context.stroke(line, with: .color(.cyan), style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                if let end = lastPosition, points.last?.hashrate != nil {
                    context.fill(Path(ellipseIn: CGRect(x: end.x - 2.5, y: end.y - 2.5, width: 5, height: 5)),
                                 with: .color(.cyan))
                }
            }
            .accessibilityLabel(Loc("7 天算力"))
        } else {
            Text("—").font(.callout).foregroundStyle(.tertiary).frame(maxWidth: .infinity)
        }
    }
}

/// The 预估收益 cell height of each row with a merged-mining bonus, keyed by row id.
private struct BonusCellHeightKey: PreferenceKey {
    static let defaultValue: [String: CGFloat] = [:]
    static func reduce(value: inout [String: CGFloat], nextValue: () -> [String: CGFloat]) {
        value.merge(nextValue()) { max($0, $1) }
    }
}

private struct PoolComparisonNotes: View {
    let pools: [PoolOverview]
    let sampleDays: Double
    let source: PoolsSource
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if pools.contains(where: \.usesWeekLuck) {
                Text(Loc("预估收益 = 当前理论收益 × 该池近 7 天出块运气（实际出块 ÷ 按其算力应出的块，每 5 分钟采样）×（1 − 手续费）；PRL/PH·天，为到手值；绿色 = 最高。"))
                if pools.contains(where: { !$0.usesWeekLuck && !$0.isPPS && !$0.isSolo && $0.earningsPerPH != nil }) {
                    Text(Loc("未标「7 天」的矿池不足 7 天样本，按实际挖到的块 × 单块奖励 ÷ 算力计算。"))
                }
            } else {
                Text(Loc("收益/PH·天 = 该池实际挖到的块 × 单块奖励 ÷ 算力 ×（1 − 手续费），即到手 PRL；绿色 = 最高。"))
            }
            if pools.contains(where: { $0.name == "HeroMiners" }) {
                Text(Loc("HeroMiners 使用最近 30 天内的完整 UTC 日记录，至少需要五天和 100 个块，区间包含出块运气。其他 PPLNS／PROP 估算需要最近七天内至少五天观测、逐块 effort，且理论工作量足够产生至少 100 个块（Jetski、Pearlhash.io 七天不够时往前放宽，最多 30 天）。"))
            } else {
                Text(Loc("真实费用 =（1 − 扣池费后收益 ÷ 理论收益）× 100%；负值表示收益高于理论。PPS、PPS+ 与 FPPS 使用有统计区间的结算样本。PPLNS、PROP 根据统计期内的矿池出块和公示池费估算，并扣除出块运气：矿池自己公布的每块工作量（effort）说明这些块用了多少算力，剩下的就是池费和矿池损耗的算力。不公布每块工作量的矿池显示「—」，数据不足或其他方案同样显示「—」。不含矿工软件抽水及转账费。PF 分别展示 PPS 与 PPLNS。PPLNS 与 PROP 需要最近 7 天内至少 5 天的数据、矿池自己公布的这段时间每个块的工作量（effort），且这段时间按矿池算力应出至少 100 个块（Jetski、Pearlhash.io 7 天不够时往前放宽，最多 30 天）；否则显示「—」。"))
            }
            if source == .lordOfPearls {
                Text(Loc("出块为最近 24 小时链上实测（按 coinbase 归属统计），算力取自各矿池自身 API。"))
            }
            if source == .miningPoolStats {
                Text(Loc("出块与收益按最近 1000 个区块（≈%@ 天）实测，比 24h 更抗运气波动。", f(sampleDays, 1)))
            }
            if pools.contains(where: { $0.blocksEstimated || $0.payoutComparisons.contains { !$0.isPPS && !$0.solo && $0.estimated } }) {
                Text(Loc("「~」= 样本区块太少（<20），该数字运气成分大，仅供参考。"))
            }
            if pools.contains(where: \.isSolo) {
                Text(Loc("SOLO 池为「彩票式」收益，不参与最高收益的比较。"))
            }
            if pools.contains(where: { $0.payoutComparisons.contains(where: \.isPPS) }) {
                Text(Loc("PPS 池按份额固定结算，收益/PH·天 = 全网期望值（与该池运气无关）×（1 − 真实费用；尚未测出时用手续费），不参与最高收益的比较。"))
            }
            if pools.contains(where: { $0.payoutComparisons.contains(where: \.realFeeEstimated) }) {
                Text(Loc("「≈」表示估算，可能包含算力统计、观测缺口补估和链上历史插值误差；结果反映样本期收益折损，不等同于矿池公示手续费或额外抽水。"))
            }
            let bonusCoins = Array(Set(pools.flatMap { $0.payoutComparisons.compactMap(\.mergeBonus?.coin) })).sorted()
            if !bonusCoins.isEmpty {
                let coins = bonusCoins.joined(separator: " / ")
                Text(Loc("「另得 %1$@」：该矿池对同一份算力另发 %1$@（联合挖矿），百分比约为占 PRL 收益的比例；需在矿池账户里另填 %1$@ 收款地址才会发放。未计入预估收益和真实费用。", coins))
            }
        }
        .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - 算力占比饼图

/// Donut of each pool's share of the network. Tail pools (<1%) collapse into 其他小池 so the
/// legend stays readable, and whatever the listed pools don't account for becomes 独立/未知.
private struct HashShareChart: View {
    let pools: [PoolOverview]

    private struct Slice: Identifiable {
        let id: String
        let name: String
        let hps: Double
        let share: Double
        let color: Color
    }

    private static let colors: [String: Color] = [
        "AlphaPool": Pearl.classic.accent, "Lucky Pool": .mint, "HeroMiners": .green,
        "Pearl Fortune": .orange, "Kryptex": .purple,
        "F2Pool": Pearl.classic.teal,
    ]

    private var slices: [Slice] {
        let known = pools.compactMap { p -> (PoolOverview, Double)? in
            guard let h = p.poolHashrate, h > 0 else { return nil }
            return (p, h)
        }
        guard !known.isEmpty else { return [] }
        let knownSum = known.reduce(0) { $0 + $1.1 }
        let network = pools.compactMap(\.networkHashrate).max() ?? 0
        let total = max(network, knownSum)

        var out: [Slice] = []
        var tail = 0.0
        for (p, h) in known.sorted(by: { $0.1 > $1.1 }) {
            if h / total < 0.01 { tail += h; continue }   // sub-1% pools would be unreadable slivers
            out.append(Slice(id: p.id, name: p.name, hps: h, share: h / total,
                             color: Self.colors[p.name] ?? .gray.opacity(0.6)))
        }
        if tail / total > 0.002 {
            out.append(Slice(id: "_tail", name: Loc("其他小池"), hps: tail,
                             share: tail / total, color: Color.gray.opacity(0.55)))
        }
        let rest = total - knownSum
        if rest / total > 0.005 {
            out.append(Slice(id: "_other", name: Loc("独立/未知"), hps: rest,
                             share: rest / total, color: Color.gray.opacity(0.3)))
        }
        return out
    }

    var body: some View {
        let slices = self.slices
        if !slices.isEmpty {
            // No title or card of its own: it opens inside the 算力占比 disclosure card.
            VStack(alignment: .leading, spacing: Pearl.Space.sm) {
                Chart(slices) { s in
                    SectorMark(angle: .value(Loc("算力"), s.hps),
                               innerRadius: .ratio(0.62), angularInset: 1.5)
                        .cornerRadius(3)
                        .foregroundStyle(s.color)
                        .annotation(position: .overlay) {
                            if s.share >= 0.08 {
                                Text(f(s.share * 100, 0) + "%")
                                    .font(.caption2.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(.white)
                            }
                        }
                }
                .frame(height: 210)
                .overlay {
                    VStack(spacing: 2) {
                        Text(Loc("全网算力")).font(.caption2).foregroundStyle(.secondary)
                        Text(formatHashrate(slices.reduce(0) { $0 + $1.hps }))
                            .font(.callout.weight(.semibold).monospacedDigit())
                    }
                }
                VStack(spacing: 6) {
                    ForEach(slices) { s in
                        HStack(spacing: 8) {
                            Circle().fill(s.color).frame(width: 8, height: 8)
                            Text(s.name).font(.caption).lineLimit(1)
                            Spacer(minLength: 8)
                            Text(formatHashrate(s.hps))
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            Text(f(s.share * 100, 1) + "%")
                                .font(.caption.monospacedDigit().weight(.medium))
                                .frame(width: 52, alignment: .trailing)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

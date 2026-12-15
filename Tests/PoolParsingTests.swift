import Foundation
import Testing
@testable import Pearl

/// What the app makes of /v1/pool/stats replies. Tests/Fixtures/pearlhub_stats_*.json are the
/// server's parseStats run over the recorded pool payloads (alerts/test/web.test.js keeps them in
/// step), and the expected values are the ones the app's own per-pool parsers produced from those
/// payloads before the reads moved to the server — so these pin the move as behaviour-preserving.
struct PoolParsingTests {
    private func stats(_ pool: String) throws -> PoolMinerStats {
        try #require(try PearlHubPools.parse(try Fixture.data("pearlhub_stats_\(pool).json")))
    }

    @Test func alphaPoolIdleMiner() throws {
        let s = try stats("alphapool")
        #expect(s.windows == [.live, .hour, .day])
        #expect(close(s.pending, 0.92900789))
        #expect(close(s.paid, 13.19344688))
        #expect(s.workers.count == 1)
        #expect(s.onlineCount == 0)
        #expect(s.value(.live) == 0)
    }

    @Test func luckyPool() throws {
        let s = try stats("luckypool")
        #expect(close(s.pending, 13.29889069))
        #expect(close(s.paid, 3039.00403603))
        #expect(s.pendingKind == .withdrawableAndUnconfirmed)
        #expect(s.workers.count == 3)
        #expect(s.onlineCount == 3)
        #expect(close(s.rates[.live] ?? 0, 1_896_897_765_508_319))
        #expect(close(s.rates[.hour] ?? 0, 1_590_254_225_893_836))
        #expect(close(s.rates[.day] ?? 0, 1_665_315_710_915_441))
        #expect(close(s.value(.live), 1_896_897_765_508_319))
        #expect(close(s.value(.day), 1_665_315_710_915_441))
    }

    @Test func heroMinersScaledBy2To32() throws {
        let s = try stats("herominers")
        #expect(close(s.pending, 13.54228383))
        #expect(close(s.paid, 510.91818277))
        #expect(s.workers.count == 3)
        #expect(s.onlineCount == 3)
        #expect(close(s.rates[.live] ?? 0, 1_651_320_436_031_488))
        #expect(close(s.rates[.hour] ?? 0, 1_569_755_571_106_611.2))
        #expect(close(s.rates[.day] ?? 0, 1_415_611_950_790_519.5))
        #expect(close(s.value(.live), 1_651_320_436_031_488))
        #expect(close(s.value(.day), 1_415_614_134_065_561.8))
    }

    @Test func pearlFortune() throws {
        let s = try stats("pearlfortune")
        #expect(close(s.pending, 1.10506955))
        #expect(close(s.paid, 63.40524874))
        #expect(s.workers.count == 8)
        #expect(s.onlineCount == 8)
        #expect(close(s.rates[.live] ?? 0, 2_183_690_777_336_575.8))
        #expect(close(s.rates[.hour] ?? 0, 1_436_805_857_609_719))
        #expect(close(s.rates[.day] ?? 0, 1_146_779_915_064_822.2))
        // Per rig: live from the connections, 1h / 24h as the pool measured them.
        #expect(close(s.value(.live), 2_183_690_777_336_575.8))
        #expect(close(s.value(.hour), 2_138_171_915_226_689.5))
        #expect(close(s.value(.day), 2_263_271_839_527_266))
        // A rig on two connections: both reports add up.
        let storage = try #require(s.workers.first { $0.name == "storage01" })
        #expect(close(storage.rate(.live), 230_952_662_098_890.88))
        #expect(close(storage.rate(.hour), 225_055_001_718_919.88))
        #expect(close(storage.rate(.day), 238_843_688_127_861.56))
    }

    @Test func kryptex() throws {
        let s = try stats("kryptex")
        #expect(close(s.pending, 39.809957971072265))
        #expect(close(s.paid, 2903.8023297))
        #expect(s.windows == [.m30, .h3, .day])
        #expect(s.onlineCount == 1)
        #expect(close(s.value(.m30), 6_805_439_436_915_416))
        #expect(close(s.value(.h3), 6_539_393_458_928_159))
        #expect(close(s.value(.day), 8_277_240_815_138_024))
        // Kryptex's freshest window is 30 minutes — that IS its live figure.
        #expect(close(s.liveRate, 6_805_439_436_915_416))
    }

    /// Jetski: the pool's calculated 5m / 1h / 6h, grains → PRL, and a worker stale 10 min after
    /// its last share like the pool's page.
    @Test func jetski() throws {
        let s = try stats("jetski")
        #expect(s.windows == [.live, .hour, .h6])
        #expect(close(s.pending, 4.19832521))
        #expect(close(s.paid, 348.29822081))
        #expect(s.pendingKind == .pending)
        #expect(s.workers.map(\.name) == ["AP201", "C4000F", "NZXTH3", "P3630"])
        #expect(s.workers.map(\.online) == [true, true, true, false])
        #expect(close(s.value(.live), 658_561_652_053_333.4))
        #expect(close(s.value(.hour), 634_700_722_631_111.1))
        #expect(close(s.value(.h6), 659_754_698_524_444.5))
        // 6h is the smoothest it publishes, so it's what the efficiency comparison uses.
        #expect(close(s.hr24hRaw, 659_754_698_524_444.5))
        #expect(s.workers[3].rate(.live) == 0)
        #expect(close(s.workers[3].rate(.h6), 75_957_291_994_074.08))
    }

    /// Peryn: 1h and 24h only, per account and per rig; the pool's own `online` flag (RIG004 is
    /// offline though it shared six minutes earlier); owed + still confirming = pending.
    @Test func peryn() throws {
        let s = try stats("peryn")
        #expect(s.windows == [.hour, .day])
        #expect(close(s.pending, 0.83860819))
        #expect(close(s.paid, 24.1883303))
        #expect(s.pendingKind == .pending)
        #expect(s.workers.map(\.name) == ["4090", "Rig001", "Rig003", "RIG004"])
        #expect(s.workers.map(\.online) == [true, true, true, false])
        #expect(s.onlineCount == 3)
        #expect(close(s.value(.hour), 2_374_365_596_771_335.5))   // Σ rigs (the account says 2.338e15)
        #expect(close(s.value(.day), 2_243_537_486_614_917.2))
        #expect(close(s.hr24hRaw, 2_243_537_486_614_917.2))
        // Nothing under an hour is published: the hour is the live figure, not the 24h average.
        #expect(close(s.workers[0].instant, 290_310_298_295_937.75))
        #expect(close(s.liveRate, 2_374_365_596_771_335.5))
    }

    /// Pearlhash.io: its own 5-minute, 30-minute, 3-hour and 24-hour averages, per account and per
    /// rig; the pool's own `online` flag; owed + pending = pending, the lifetime total = paid.
    @Test func pearlhashIO() throws {
        let s = try stats("pearlhashio")
        #expect(s.windows == [.live, .m30, .h3, .day])
        #expect(close(s.pending, 27.49746798))
        #expect(close(s.paid, 359.04214001))
        #expect(s.pendingKind == .pending)
        #expect(s.workers.map(\.name) == ["rig-a", "rig-b", "rig-c", "rig-d"])
        #expect(s.workers.map(\.online) == [true, true, true, false])
        #expect(s.onlineCount == 3)
        #expect(close(s.value(.live), 795_635_934_168_787.6))
        #expect(close(s.value(.m30), 685_547_943_277_508.8))
        #expect(close(s.value(.h3), 821_698_432_012_366.9))
        #expect(close(s.value(.day), 913_125_674_447_642.9))
        #expect(close(s.hr24hRaw, 913_125_674_447_642.9))
        // The offline rig: 0 now, still in the 3h and 24h averages.
        #expect(s.workers[3].instant == 0)
        #expect(close(s.workers[3].rate(.h3), 89_446_492_599_164.02))
        #expect(close(s.liveRate, 795_635_934_168_787.6))
    }

    /// Per-worker TH/s vs account raw H/s — the server sends both as raw H/s.
    @Test func f2pool() throws {
        let s = try stats("f2pool")
        #expect(s.windows == [.m15, .day])
        #expect(s.workers.map(\.name) == ["rig-a", "rig-b", "—"])
        #expect(s.workers.map(\.online) == [true, false, false])
        #expect(close(s.workers[0].rate(.m15), 12.51e12))
        #expect(close(s.workers[1].rate(.day), 1234.5e12))
        #expect(close(s.rates[.m15] ?? 0, 12_509_998_964_918.04))
        #expect(close(s.value(.m15), (12.51 + 3.2) * 1e12))
        #expect(close(s.pending, 0.43125))
        #expect(s.pendingKind == .pending)
        #expect(close(s.paid, 1003.90106604))
    }

    /// `missing` is the pool's definitive "never seen this identifier" (未在此矿池); anything that
    /// isn't a well-formed ok reply is "couldn't tell", never an empty card.
    @Test func missingAndMalformedReplies() throws {
        #expect(try PearlHubPools.parse(Data(#"{"ok":true,"missing":true}"#.utf8)) == nil)
        #expect(throws: (any Error).self) { try PearlHubPools.parse(Data(#"{"ok":false,"error":"upstream"}"#.utf8)) }
        #expect(throws: (any Error).self) { try PearlHubPools.parse(Data(#"{"windows":["live"]}"#.utf8)) }
        #expect(throws: (any Error).self) { try PearlHubPools.parse(Data(#"{"ok":true,"workers":"x"}"#.utf8)) }
        #expect(throws: (any Error).self) { try PearlHubPools.parse(Data("<html>".utf8)) }
    }

    /// A newer server may add a window or a pending kind this build doesn't know, or carry a rate
    /// as null: the rest still reads; an unnamed worker still gets a row, online ones first.
    @Test func unknownFieldsDegradeGracefully() throws {
        let json = #"""
        {"ok":true,"windows":["m5","live","day"],"rates":{"live":2,"m5":9,"day":null},
         "pending":2.5,"pendingKind":"someday","paid":1,
         "workers":[{"name":"z","online":false,"rates":{"live":0}},{"name":"","online":true,"rates":{"live":2,"m5":9}}]}
        """#
        let s = try #require(try PearlHubPools.parse(Data(json.utf8)))
        #expect(s.windows == [.live, .day])
        #expect(s.rates == [.live: 2])
        #expect(s.pendingKind == .pending)
        #expect(s.workers.map(\.name) == ["—", "z"])
        #expect(s.workers[0].rates == [.live: 2])
        #expect(s.liveRate == 2)
        let estimate = try #require(try PearlHubPools.parse(Data(#"{"ok":true,"pendingKind":"todayEstimate","pending":2.5}"#.utf8)))
        #expect(estimate.pendingKind == .todayEstimate && estimate.workers.isEmpty)
    }

    /// The hour stands in for "now" only on a pool with no sub-hour figure: a rig that HAS a live
    /// rate and reads 0 there has stopped, whatever its hourly average still says.
    @Test func hourIsLiveOnlyWithoutSubHourRates() {
        #expect(WatchWorker(name: "a", online: false, rates: [.live: 0, .hour: 7]).instant == 0)
        #expect(WatchWorker(name: "b", online: true, rates: [.hour: 7, .day: 9]).instant == 7)
        #expect(WatchWorker(name: "c", online: true, rates: [.m30: 0, .h3: 7]).instant == 0)
    }

    @Test func f2poolRefAcceptsSharedLinks() {
        let ref = F2PoolRef("我的只读页 www.f2pool.com/mining-user/0123456789abcdef0123456789ABCDEF?user_name=My Rig 请查收")
        #expect(ref?.key == "0123456789abcdef0123456789abcdef")
        #expect(ref?.pageURL.hasPrefix("https://www.f2pool.com/mining-user-prl/0123456789abcdef0123456789abcdef") == true)
        #expect(F2PoolRef("https://example.com/mining-user/0123456789abcdef") == nil)
    }

    /// The card never shows an F2Pool link: its key is the capability to read the account.
    @Test func f2poolWatchShowsAccountNotLink() {
        let key = "0123456789abcdef0123456789abcdef"
        let named = PoolWatch(pool: .f2pool, address: "https://www.f2pool.com/mining-user-prl/\(key)?user_name=My%20Rig")
        #expect(named.displayAddress == "My Rig")
        let bare = PoolWatch(pool: .f2pool, address: "https://www.f2pool.com/mining-user-prl/\(key)")
        #expect(bare.displayAddress == "F2Pool")
        #expect(!named.displayAddress.contains(key) && !bare.displayAddress.contains(key))
        let addr = "prl1pexampleexampleexampleexampleexampleexampleexample"
        #expect(PoolWatch(pool: .kryptex, address: addr).displayAddress == addr)
    }

    /// The widget total and the app's snapshot total are the same function now.
    @Test func liveRateFallsBackToSmoothestWindow() {
        var s = PoolMinerStats()
        s.windows = [.live, .hour, .day]
        s.rates = [.day: 5e12]
        s.workers = [WatchWorker(name: "a", online: false, rates: [.live: 0, .day: 0])]
        #expect(s.liveRate == 5e12)
        #expect(s.liveRateText == formatHashrate(5e12))
        s.workers = [WatchWorker(name: "a", online: true, rates: [.live: 2e12])]
        #expect(s.liveRate == 2e12)
        #expect(PoolMinerStats().liveRateText == "—")
    }
}

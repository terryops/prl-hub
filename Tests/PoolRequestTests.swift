import Foundation
import Testing
@testable import Pearl

struct HashrateFormatTests {
    @Test func formatsOneWayForAppAndWidget() {
        #expect(formatHashrate(270.123e12) == "270.12 TH/s")
        #expect(formatHashrate(1.5e18) == "1.50 EH/s")
        #expect(formatHashrate(52_000) == "52.00 kH/s")
        #expect(formatHashrate(0) == "0 H/s")
    }

    @Test func parsesWhatEitherSideWrites() {
        #expect(parseHashrate("240.30 TH/s") == 240.30e12)
        #expect(parseHashrate("1,234.56 TH/s") == 1234.56e12)
        #expect(parseHashrate("52 KH/s") == 52e3)     // the old widget spelling
        #expect(parseHashrate("52 kH/s") == 52e3)
        #expect(parseHashrate("7") == 7)
        #expect(parseHashrate("—") == 0)
        #expect(close(parseHashrate(formatHashrate(123.45e15)), 123.45e15))
    }
}

/// Every pool read goes to our server (POST pearlhub.net/v1/pool/stats): the request it sends, and
/// what each answer means for the card — over a stubbed URLSession.shared. Serialized: the stub
/// registry is global.
@Suite(.serialized)
struct PoolRequestTests {
    init() {
        URLProtocol.registerClass(StubURLProtocol.self)
        StubURLProtocol.reset()
    }

    private let stats = "pearlhub.net/v1/pool/stats"
    private let addr = "prl1pk4y24f9qm3pvuzus8qncgpfyuxv79f2xwtfhdmmyfu5k5emurg0shvwtrz"

    private func reply(_ status: Int, _ json: String = "") -> StubURLProtocol.Reply {
        .init(status: status, body: Data(json.utf8))
    }
    private func fixture(_ pool: String) throws -> StubURLProtocol.Reply {
        .init(status: 200, body: try Fixture.data("pearlhub_stats_\(pool).json"))
    }
    private func sent() throws -> [String: String]? {
        try JSONSerialization.jsonObject(with: try #require(StubURLProtocol.bodies(stats).last)) as? [String: String]
    }

    @Test func transientClassification() {
        #expect(PoolHTTP.isTransient(PoolHTTPError.status(503)))
        #expect(PoolHTTP.isTransient(PoolHTTPError.status(429)))
        #expect(PoolHTTP.isTransient(PoolHTTPError.busy(retryAfter: 1)))
        #expect(PoolHTTP.isTransient(URLError(.timedOut)))
        #expect(PoolHTTP.isTransient(URLError(.networkConnectionLost)))
        #expect(!PoolHTTP.isTransient(PoolHTTPError.status(400)))
        #expect(!PoolHTTP.isTransient(PoolHTTPError.status(404)))
        #expect(!PoolHTTP.isTransient(URLError(.cancelled)))
        #expect(!PoolHTTP.isTransient(DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: ""))))
    }

    /// Every pool the app offers is one the server reads, under the same name (alerts/src/pools.js SOURCES).
    @Test func everyOfferedPoolIsOneTheServerReads() {
        let server: Set = ["AlphaPool", "Lucky Pool", "HeroMiners", "Pearl Fortune", "Kryptex", "Jetski", "Peryn", "Pearlhash.io", "F2Pool"]
        #expect(Set(PoolKind.offered.map(\.rawValue)) == server)
    }

    /// The pool and the address, nothing else.
    @Test func sendsPoolAndAddress() async throws {
        StubURLProtocol.stub(stats, [try fixture("jetski")])
        let d = try #require(await fetchWatchData(PoolWatch(pool: .jetski, address: addr)))
        #expect(d.found && d.error == nil)
        #expect(StubURLProtocol.hits(stats) == 1)
        #expect(try sent() == ["pool": "Jetski", "addr": addr])
    }

    /// F2Pool: the read-only key and the account the page was shared under — not the page link.
    @Test func f2poolSendsKeyAndAccount() async throws {
        let key = "0123456789abcdef0123456789abcdef"
        StubURLProtocol.stub(stats, [try fixture("f2pool")])
        let watch = PoolWatch(pool: .f2pool, address: "https://www.f2pool.com/mining-user-prl/\(key)?user_name=My%20Rig")
        let d = try #require(await fetchWatchData(watch))
        #expect(d.found)
        #expect(try sent() == ["pool": "F2Pool", "addr": key, "acct": "My Rig"])
        #expect(PearlHubPools.target(.f2pool, "https://www.f2pool.com/mining-user-prl/\(key)") == ["pool": "F2Pool", "addr": key])
        #expect(PearlHubPools.target(.f2pool, "https://example.com/mining-user/\(key)") == nil)
    }

    /// `missing` is the pool's own "never seen this address" (未在此矿池) — not 查询失败.
    @Test func missingIsNotFoundNotAFailure() async throws {
        StubURLProtocol.stub(stats, [reply(200, #"{"ok":true,"missing":true}"#)])
        let d = try #require(await fetchWatchData(PoolWatch(pool: .luckyPool, address: addr)))
        #expect(!d.found && d.error == nil)
        #expect(StubURLProtocol.hits(stats) == 1)
    }

    /// A 400 is the server's definitive "not an identifier I take" — asked once, not retried.
    @Test func definitiveFailureIsNotRetried() async {
        StubURLProtocol.stub(stats, [reply(400, #"{"ok":false,"error":"bad target"}"#)])
        let d = await fetchWatchData(PoolWatch(pool: .alphaPool, address: addr))
        #expect(StubURLProtocol.hits(stats) == 1)
        #expect(d?.found == false)
        #expect(d?.error != nil)
    }

    /// 502: the pool didn't answer the server — worth another try.
    @Test func transientFailureIsRetriedThenSucceeds() async throws {
        StubURLProtocol.stub(stats, [reply(503), reply(502, #"{"ok":false,"error":"upstream"}"#), try fixture("alphapool")])
        let d = await fetchWatchData(PoolWatch(pool: .alphaPool, address: addr))
        #expect(StubURLProtocol.hits(stats) == 3)
        #expect(d?.found == true)
        #expect(d?.error == nil)
    }

    /// 429 with `retry_after`: the server's reads of that pool are spent until the minute turns,
    /// and the retry waits exactly that long — still inside the watch's deadline.
    @Test func busyWaitsAsLongAsTheServerSays() async throws {
        StubURLProtocol.stub(stats, [reply(429, #"{"ok":false,"error":"busy","retry_after":1}"#), try fixture("alphapool")])
        let start = Date()
        let d = await fetchWatchData(PoolWatch(pool: .alphaPool, address: addr))
        #expect(Date().timeIntervalSince(start) >= 1)
        #expect(StubURLProtocol.hits(stats) == 2)
        #expect(d?.found == true)

        StubURLProtocol.stub(stats, [reply(429, #"{"retry_after":7}"#)])
        await #expect(throws: PoolHTTPError.busy(retryAfter: 7)) { _ = try await PoolKind.alphaPool.miner(addr) }
        StubURLProtocol.stub(stats, [reply(429)])
        await #expect(throws: PoolHTTPError.status(429)) { _ = try await PoolKind.alphaPool.miner(addr) }
    }

    @Test func retriesStopAtTheWatchDeadline() async {
        StubURLProtocol.stub(stats, [reply(503)])
        var start = Date()
        var d = await fetchWatchData(PoolWatch(pool: .alphaPool, address: addr), deadline: 0.3)
        #expect(Date().timeIntervalSince(start) < 2)
        #expect(d?.error != nil)
        // A busy wait past the deadline doesn't hold the card either.
        StubURLProtocol.stub(stats, [reply(429, #"{"retry_after":30}"#)])
        start = Date()
        d = await fetchWatchData(PoolWatch(pool: .alphaPool, address: addr), deadline: 0.3)
        #expect(Date().timeIntervalSince(start) < 2)
        #expect(d?.error != nil)
    }

    /// PearlHash is delisted (2026-11-17): a stored watch still decodes, is never offered, and its read
    /// asks nothing — the card says why instead. The server refuses it too (410).
    @Test func delistedPoolIsNeverAsked() async throws {
        #expect(PoolKind(rawValue: "PearlHash") == .pearlHash)
        #expect(PoolKind.pearlHash.isDelisted)
        #expect(!PoolKind.offered.contains(.pearlHash))
        #expect(PoolKind.offered.count == PoolKind.allCases.count - 1)
        StubURLProtocol.stub(stats, [try fixture("alphapool")])
        await #expect(throws: DelistedPool.self) { _ = try await PoolKind.pearlHash.miner(addr) }
        let watch = PoolWatch(pool: .pearlHash, address: addr, alias: "PH")
        let data = try #require(await fetchWatchData(watch))
        #expect(!data.found)
        #expect(data.error?.contains("PearlHash") == true)
        #expect(StubURLProtocol.hits(stats) == 0)
        StubURLProtocol.stub(stats, [reply(410, #"{"ok":false,"error":"delisted"}"#)])
        await #expect(throws: DelistedPool.self) { _ = try await PoolKind.alphaPool.miner(addr) }
        #expect(PoolKind.isDelistedRow(name: "PearlHash", urls: []))
        #expect(PoolKind.isDelistedRow(name: "pearlhash.xyz SOLO", urls: ["https://solo.pearlhash.xyz/"]))
        #expect(!PoolKind.isDelistedRow(name: "Kryptex", urls: ["https://prl.kryptex.network/"]))
        // pearlhash.io is another pool, listed: its name carries the domain because "Pearlhash" alone is the delisted one.
        #expect(!PoolKind.isDelistedRow(name: PoolKind.pearlhashIO.rawValue, urls: ["https://pearlhash.io/"]))
        #expect(!PoolKind.pearlhashIO.isDelisted && PoolKind.offered.contains(.pearlhashIO))
    }

    /// The widget reads the same endpoint by the stored kind name: Peryn's hourly total (its
    /// freshest), Kryptex's 30-minute one; nothing at all when the server can't tell.
    @Test func widgetReadsTheServer() async throws {
        StubURLProtocol.stub(stats, [try fixture("peryn")])
        let peryn = try #require(await WidgetFetch.poolLive(kind: "Peryn", address: addr))
        #expect(peryn.online == 3 && peryn.total == 4)
        #expect(close(peryn.hashrateRaw, 2_374_365_596_771_335.5))
        #expect(try sent() == ["pool": "Peryn", "addr": addr])

        StubURLProtocol.stub(stats, [try fixture("pearlhashio")])
        let io = try #require(await WidgetFetch.poolLive(kind: "Pearlhash.io", address: addr))
        #expect(io.online == 3 && io.total == 4)
        #expect(close(io.hashrateRaw, 795_635_934_168_787.6))
        #expect(try sent() == ["pool": "Pearlhash.io", "addr": addr])

        StubURLProtocol.stub(stats, [try fixture("kryptex")])
        let kryptex = try #require(await WidgetFetch.poolLive(kind: "Kryptex", address: addr))
        #expect(kryptex.hashrate == formatHashrate(6_805_439_436_915_416))
        #expect(kryptex.online == 1 && kryptex.total == 1)

        StubURLProtocol.stub(stats, [reply(200, #"{"ok":true,"missing":true}"#)])
        #expect(await WidgetFetch.poolLive(kind: "Kryptex", address: addr) == nil)
        StubURLProtocol.stub(stats, [reply(502)])
        #expect(await WidgetFetch.poolLive(kind: "Kryptex", address: addr) == nil)
    }
}

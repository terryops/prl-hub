#if canImport(ActivityKit) && os(iOS)
import Foundation
import Testing
@testable import Pearl

// 锁屏盯盘 against the 2026-10-27 Android audit (docs/bugfixes-2026-10-27.md, L01–L12 in
// prl-hub-android): activity sessions and the worker registration, with a fake
// ActivityKit, a fake worker and a throwaway UserDefaults suite. Nothing here touches
// the network, the real activity or the app's own defaults.
// Since 2.1.17 also the iOS 18 broadcast path (docs/live-activity-broadcast-plan.md, Task 3):
// a broadcast channel first, the activity's own token as the fallback, the quiet 4 h refresh
// in the foreground and 停止's ordered withdrawal (FakeSubWorker = /v1/live-sub).

private typealias State = PriceActivityAttributes.ContentState

/// Holds async work until released.
@MainActor
private final class Gate {
    private var open = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !open else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func release() {
        open = true
        waiting.forEach { $0.resume() }
        waiting.removeAll()
    }
}

/// The worker's `live` table, as far as the app can change it.
@MainActor
private final class FakeWorker {
    /// Tokens the worker would push to.
    var rows: Set<String> = []
    /// "PUT <token>" / "DELETE <token>", in the order they were sent.
    private(set) var log: [String] = []
    /// A request held on the wire until its gate opens (first one per key only).
    var holds: [String: Gate] = [:]
    /// Requests that answer 500.
    var failing: Set<String> = []

    func handle(_ req: URLRequest) async -> Int? {
        let token = req.url?.lastPathComponent ?? ""
        let key = "\(req.httpMethod ?? "") \(token)"
        log.append(key)
        if let gate = holds.removeValue(forKey: key) { await gate.wait() }
        if failing.contains(key) { return 500 }
        if req.httpMethod == "PUT" { rows.insert(token) } else { rows.remove(token) }
        return 200
    }

    func count(_ key: String) -> Int { log.filter { $0 == key }.count }
}

/// The worker's `live_subs` row for this install (PUT / DELETE /v1/live-sub/<install id>).
@MainActor
private final class FakeSubWorker {
    /// The worker would renew (push-to-start) and broadcast for the install.
    var subscribed = false
    /// "PUT" / "DELETE", in the order they were sent.
    private(set) var log: [String] = []
    /// Every PUT's JSON body, in order.
    private(set) var bodies: [[String: Any]] = []
    private(set) var paths: Set<String> = []
    /// A request held on the wire until its gate opens (first one per method only).
    var holds: [String: Gate] = [:]
    /// Methods that answer 500.
    var failing: Set<String> = []
    /// No answer at all (offline).
    var offline = false
    /// What a PUT answers.
    var status = 200
    var mode = "broadcast"
    var channel: String? = "CH3"
    var bucketHour = 500_000   // 1_800_000_000 = the harness's clock, on the hour

    func handle(_ req: URLRequest) async -> (status: Int, body: Data)? {
        let method = req.httpMethod ?? ""
        log.append(method)
        paths.insert(req.url?.path ?? "")
        if method == "PUT", let data = req.httpBody,
           let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            bodies.append(body)
        }
        if let gate = holds.removeValue(forKey: method) { await gate.wait() }
        if offline { return nil }
        if failing.contains(method) { return (500, Data()) }
        if method == "DELETE" {
            subscribed = false
            return (200, Data(#"{"ok":true}"#.utf8))
        }
        guard status == 200 else { return (status, Data(#"{"error":"no"}"#.utf8)) }
        subscribed = true
        let reply: [String: Any] = mode == "token"
            ? ["ok": true, "mode": "token", "channel_id": NSNull()]
            : ["ok": true, "mode": "broadcast", "channel_id": channel ?? NSNull(), "bucket_hour": bucketHour]
        return (200, try! JSONSerialization.data(withJSONObject: reply))
    }

    func count(_ method: String) -> Int { log.filter { $0 == method }.count }
}

/// What happened to the activities, in order ("request A1 channel:CH3", "end A1").
@MainActor
private final class Journal {
    var entries: [String] = []
}

@MainActor
private final class FakeActivity: PriceActivityHandle {
    let id: String
    var state: State
    var pushToken: String?
    private(set) var updates: [State] = []
    private(set) var ended = false
    /// Holds end() after iOS has reported the activity gone (as the state stream can).
    var endGate: Gate?
    var journal: Journal?
    private var onToken: (@MainActor @Sendable (String) -> Void)?
    private var onGone: (@MainActor @Sendable () -> Void)?

    init(id: String, state: State = State(usd: 0.5, change1h: nil, change24h: nil, at: 1_800_000_000),
         pushToken: String? = nil) {
        self.id = id
        self.state = state
        self.pushToken = pushToken
    }

    func update(_ state: State, staleDate: Date) async {
        updates.append(state)
        self.state = state
    }

    func redraw() async {}

    func end() async {
        ended = true
        journal?.entries.append("end \(id)")
        onGone?()
        if let endGate { await endGate.wait() }
    }

    func observe(token: @escaping @MainActor @Sendable (String) -> Void,
                 gone: @escaping @MainActor @Sendable () -> Void) -> [Task<Void, Never>] {
        onToken = token
        onGone = gone
        return []   // no cancellation: a late callback has to be ignored by the app itself
    }

    /// iOS issues (or rotates) the push token.
    func issue(_ token: String) {
        pushToken = token
        onToken?(token)
    }

    /// The user swipes it away / iOS ends it.
    func dismiss() {
        ended = true
        onGone?()
    }
}

@MainActor
private final class Harness {
    let suite = "audit-live-\(UUID().uuidString)"
    let defaults: UserDefaults
    let worker = FakeWorker()
    let sub = FakeSubWorker()
    let journal = Journal()
    var pro = true
    /// iOS 18+ (broadcast channels); off: iOS 17, the token path only.
    var channels = false
    /// iOS refuses `.channel` requests.
    var refuseChannel = false
    /// The modes activities were requested with, in order.
    private(set) var modes: [LivePushMode] = []
    /// Ended activities still on screen.
    var endedOnScreen: [FakeActivity] = []
    var readingGate: Gate?
    private(set) var readings = 0
    private(set) var requested: [FakeActivity] = []
    var alive: [FakeActivity] = []
    private(set) var sleeps: [Duration] = []
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    private(set) var registrar: LiveRegistrar?
    private(set) var subscription: LiveSubscription?

    init() { defaults = UserDefaults(suiteName: suite)! }

    func cleanup() { defaults.removePersistentDomain(forName: suite) }

    func makeRegistrar(_ d: UserDefaults) -> LiveRegistrar {
        let worker = self.worker
        let r = LiveRegistrar(defaults: d,
                              send: { await worker.handle($0) },
                              sleep: { [unowned self] in self.sleeps.append($0) },
                              now: { [unowned self] in self.now },
                              proJWS: { nil })
        registrar = r
        return r
    }

    /// A PriceLiveActivity on this harness — a fresh one is an app relaunch.
    func live() -> PriceLiveActivity {
        var deps = PriceLiveActivity.Dependencies()
        deps.defaults = defaults
        deps.isPro = { [unowned self] in self.pro }
        deps.enabled = { true }
        deps.reading = { [unowned self] in
            self.readings += 1
            if let gate = self.readingGate { await gate.wait() }
            return State(usd: 0.5, change1h: 1, change24h: 2, at: self.now.timeIntervalSince1970)
        }
        deps.request = { [unowned self] _, state, mode in
            if case .channel = mode, self.refuseChannel { throw CocoaError(.featureUnsupported) }
            let a = FakeActivity(id: "A\(self.requested.count + 1)", state: state)
            a.journal = self.journal
            self.requested.append(a)
            self.modes.append(mode)
            self.journal.entries.append("request \(a.id) \(mode == .token ? "token" : "channel:\(mode.stored)")")
            return a
        }
        deps.alive = { [unowned self] in self.alive }
        deps.ended = { [unowned self] in self.endedOnScreen }
        deps.channels = { [unowned self] in self.channels }
        deps.now = { [unowned self] in self.now }
        deps.registrar = { [unowned self] in self.makeRegistrar($0) }
        deps.subscription = { [unowned self] d in
            let sub = self.sub
            let s = LiveSubscription(defaults: d, send: { await sub.handle($0) }, proJWS: { "jws" })
            self.subscription = s
            return s
        }
        deps.followsApp = false
        return PriceLiveActivity(deps)
    }

    func settle() async {
        await registrar?.settle()
        await subscription?.settle()
    }

    /// Let queued main-actor work run until `condition` holds (or give up).
    func until(_ condition: () -> Bool) async {
        var n = 0
        while !condition() && n < 500 { await Task.yield(); n += 1 }
    }

    var withdrawn: [String: Double] {
        defaults.dictionary(forKey: LiveRegistrar.withdrawnKey) as? [String: Double] ?? [:]
    }
}

@MainActor
struct AuditLiveActivityTests {
    // MARK: sessions (L04 / L05)

    /// L05: 停止 while start() still waits for its price used to be ignored (no activity
    /// yet) — the activity then went up anyway.
    @Test func stopWhileStartLoadsThePriceWins() async {
        let h = Harness(); defer { h.cleanup() }
        let gate = Gate(); h.readingGate = gate
        let live = h.live()
        let starting = Task { await live.start() }
        await h.until { h.readings == 1 }
        await live.stop()
        gate.release()
        await starting.value
        #expect(h.requested.isEmpty)
        #expect(!live.running)
    }

    /// L05: two starts in flight (a double tap on 锁屏盯盘 in the Trade tab, which has no
    /// busy state) used to put up two activities.
    @Test func twoStartsInFlightMakeOneActivity() async {
        let h = Harness(); defer { h.cleanup() }
        let gate = Gate(); h.readingGate = gate
        let live = h.live()
        let first = Task { await live.start() }
        let second = Task { await live.start() }
        await h.until { h.readings == 2 }
        gate.release()
        await first.value
        await second.value
        #expect(h.requested.count == 1)
        #expect(live.running)
    }

    /// L05: Pro gone (refund) while the price loads: no activity.
    @Test func proLapsingWhileStartLoadsCancelsIt() async {
        let h = Harness(); defer { h.cleanup() }
        let gate = Gate(); h.readingGate = gate
        let live = h.live()
        let starting = Task { await live.start() }
        await h.until { h.readings == 1 }
        h.pro = false
        gate.release()
        await starting.value
        #expect(h.requested.isEmpty)
    }

    /// L04: the old activity's end (and its "ended" state) arriving after a new session
    /// started — a style change is stop + start — used to detach the new one: left on
    /// screen, toggle off, its token withdrawn.
    @Test func lateEndOfTheOldActivityLeavesTheNewSessionAlone() async throws {
        let h = Harness(); defer { h.cleanup() }
        let live = h.live()
        await live.start()
        let a = try #require(h.requested.first)
        a.issue("aa01")
        await h.settle()
        let endGate = Gate(); a.endGate = endGate
        let stopping = Task { await live.stop() }
        await h.until { a.ended }
        await live.start()
        try #require(h.requested.count == 2)
        let b = h.requested[1]
        b.issue("bb01")
        endGate.release()
        await stopping.value
        a.dismiss()       // and once more, late
        a.issue("aa02")   // a token from an activity let go of registers nothing
        await h.settle()
        #expect(live.running)
        #expect(!b.ended)
        #expect(h.worker.rows == ["bb01"])
        #expect(h.worker.count("PUT aa02") == 0)
    }

    // MARK: content (L02)

    /// L02: the app's price only replaces the shown one when it's at least as recent,
    /// and keeps its own time (the cached price at launch can be hours old).
    @Test func olderAppPriceNeverReplacesANewerPush() {
        let pushed = State(usd: 0.50, change1h: 1, change24h: 2, at: 2000)
        #expect(PriceLiveActivity.merged(pushed, usd: 0.45, at: 1500) == nil)
        let newer = PriceLiveActivity.merged(pushed, usd: 0.47, at: 2100)
        #expect(newer == State(usd: 0.47, change1h: 1, change24h: 2, at: 2100))
        // 1h / 24h figures update without making the price look newer.
        let changes = PriceLiveActivity.merged(pushed, change1h: .some(3), change24h: .some(nil))
        #expect(changes == State(usd: 0.50, change1h: 3, change24h: nil, at: 2000))
        #expect(PriceLiveActivity.merged(pushed, change1h: .some(1)) == nil)
    }

    /// L02 end to end: re-attached at launch to an activity the worker kept updating, the
    /// app's cached price used to go on top stamped "now".
    @Test func relaunchKeepsTheWorkersNewerPrice() async {
        let h = Harness(); defer { h.cleanup() }
        let a = FakeActivity(id: "A1", state: State(usd: 0.50, change1h: 1, change24h: 2, at: 2000))
        h.alive = [a]
        h.defaults.set("A1", forKey: "live.activityID")
        let live = h.live()
        #expect(live.running)
        await live.show(usd: 0.45, at: 1500)
        #expect(a.updates.isEmpty)
        await live.show(usd: 0.47, at: 2100)
        #expect(a.updates == [State(usd: 0.47, change1h: 1, change24h: 2, at: 2100)])
    }

    // MARK: worker registration (L06–L12)

    /// L06 / L12: a registration that never got through before the app was killed is sent
    /// again at relaunch (the pending flag used to live in memory only).
    @Test func relaunchResendsARegistrationThatNeverGotThrough() async {
        let h = Harness(); defer { h.cleanup() }
        h.defaults.set("aa01", forKey: LiveRegistrar.tokenKey)
        h.defaults.set(true, forKey: LiveRegistrar.pendingKey)
        h.defaults.set("A1", forKey: "live.activityID")
        h.alive = [FakeActivity(id: "A1", pushToken: "aa01")]
        let live = h.live()
        await h.settle()
        #expect(live.running)
        #expect(h.worker.rows == ["aa01"])
        #expect(h.registrar?.pending == false)
        #expect(h.defaults.object(forKey: LiveRegistrar.pendingKey) == nil)
    }

    /// L06 / L07: a token issued after the start registers; a rotated one replaces it.
    @Test func lateAndRotatedTokensReplaceTheRegistration() async throws {
        let h = Harness(); defer { h.cleanup() }
        let live = h.live()
        await live.start()
        let a = try #require(h.requested.first)
        a.issue("aa01")
        await h.settle()
        #expect(h.worker.rows == ["aa01"])
        a.issue("aa02")
        await h.settle()
        #expect(h.worker.rows == ["aa02"])
        #expect(h.registrar?.token == "aa02")
    }

    /// L08 / L09: a rotated token while the old PUT is still on the wire — the old PUT
    /// used to land after its DELETE (row left behind) and, answering OK, cleared the new
    /// token's "pending" so a failed new registration was never retried.
    @Test func supersededPutCantClearTheNewTokensPending() async throws {
        let h = Harness(); defer { h.cleanup() }
        let live = h.live()
        await live.start()
        let a = try #require(h.requested.first)
        let gate = Gate(); h.worker.holds["PUT aa01"] = gate
        a.issue("aa01")
        await h.until { h.worker.log == ["PUT aa01"] }
        h.worker.failing = ["PUT aa02"]
        a.issue("aa02")
        gate.release()
        await h.settle()
        #expect(h.worker.rows.isEmpty)
        #expect(Array(h.worker.log.prefix(2)) == ["PUT aa01", "DELETE aa01"])
        #expect(h.registrar?.token == "aa02")
        #expect(h.registrar?.pending == true)
        #expect(h.defaults.bool(forKey: LiveRegistrar.pendingKey))
    }

    /// L09: 停止 while the PUT is on the wire — the DELETE waits for it instead of
    /// overtaking it and leaving the worker pushing to an ended activity.
    @Test func deleteWaitsForThePutOnTheWire() async throws {
        let h = Harness(); defer { h.cleanup() }
        let live = h.live()
        await live.start()
        let a = try #require(h.requested.first)
        let gate = Gate(); h.worker.holds["PUT aa01"] = gate
        a.issue("aa01")
        await h.until { h.worker.log == ["PUT aa01"] }
        await live.stop()
        for _ in 0..<50 { await Task.yield() }
        #expect(h.worker.log == ["PUT aa01"])
        gate.release()
        await h.settle()
        #expect(h.worker.log == ["PUT aa01", "DELETE aa01"])
        #expect(h.worker.rows.isEmpty)
        #expect(a.ended)
    }

    /// L10: a failed DELETE used to be forgotten (token already cleared). It's kept, sent
    /// again on foreground and at the next launch.
    @Test func failedDeleteIsRetriedOnForegroundAndRelaunch() async throws {
        let h = Harness(); defer { h.cleanup() }
        let live = h.live()
        await live.start()
        let a = try #require(h.requested.first)
        a.issue("aa01")
        await h.settle()
        h.worker.failing = ["DELETE aa01"]
        await live.stop()
        await h.settle()
        #expect(h.worker.rows == ["aa01"])
        #expect(h.withdrawn["aa01"] != nil)
        live.foreground()   // still failing
        await h.settle()
        #expect(h.worker.count("DELETE aa01") == 2)
        #expect(h.withdrawn["aa01"] != nil)

        h.worker.failing = []
        let relaunched = h.live()   // the app was killed; the activity is gone
        await h.settle()
        #expect(!relaunched.running)
        #expect(h.worker.rows.isEmpty)
        #expect(h.withdrawn.isEmpty)
    }

    /// L10: a withdrawal older than the worker keeps rows (12 h) is let go, not retried.
    @Test func withdrawalsPastTheWorkersKeepAreDropped() async {
        let h = Harness(); defer { h.cleanup() }
        h.defaults.set(["aa09": h.now.timeIntervalSince1970 - 13 * 3600,
                        "aa08": h.now.timeIntervalSince1970 - 3600], forKey: LiveRegistrar.withdrawnKey)
        _ = h.live()
        await h.settle()
        #expect(h.worker.log == ["DELETE aa08"])
        #expect(h.withdrawn.isEmpty)
    }

    /// L11: one attempt plus four retries after 5 / 10 / 20 / 40 s — it used to make four
    /// requests in all and then still wait out the last 40 s.
    @Test func putRetriesFourTimesWithoutATrailingWait() async throws {
        let h = Harness(); defer { h.cleanup() }
        h.worker.failing = ["PUT aa01"]
        let live = h.live()
        await live.start()
        let a = try #require(h.requested.first)
        a.issue("aa01")
        await h.settle()
        #expect(h.worker.count("PUT aa01") == 5)
        #expect(h.sleeps == [.seconds(5), .seconds(10), .seconds(20), .seconds(40)])
        #expect(h.registrar?.pending == true)
        h.worker.failing = []
        live.foreground()
        await h.settle()
        #expect(h.worker.rows == ["aa01"])
        #expect(h.registrar?.pending == false)
    }

    /// L12: the activity ended while the app wasn't running → the registration is
    /// withdrawn at launch; an activity swiped away while running → withdrawn at once.
    @Test func endedActivitiesWithdrawTheirRegistration() async throws {
        let h = Harness(); defer { h.cleanup() }
        h.worker.rows = ["aa01"]
        h.defaults.set("aa01", forKey: LiveRegistrar.tokenKey)
        let live = h.live()
        await h.settle()
        #expect(h.worker.rows.isEmpty)
        #expect(h.defaults.string(forKey: LiveRegistrar.tokenKey) == nil)

        await live.start()
        let a = try #require(h.requested.first)
        a.issue("bb01")
        await h.settle()
        #expect(h.worker.rows == ["bb01"])
        a.dismiss()
        await h.settle()
        #expect(!live.running)
        #expect(h.worker.rows.isEmpty)
        #expect(h.defaults.string(forKey: "live.activityID") == nil)
    }

    // MARK: broadcast channels (iOS 18+, 2.1.17)

    /// iOS 18 with channels on the worker: the install is registered first (push-to-start token,
    /// texts, style, Pro) and the activity listens on the channel the worker named — no
    /// per-activity token registration at all.
    @Test func channelIsChosenFirst() async throws {
        let h = Harness(); defer { h.cleanup() }
        h.channels = true
        h.now = Date(timeIntervalSince1970: 1_800_000_000 + 1500)
        h.defaults.set("ab12", forKey: LiveSubscription.ptsKey)
        let live = h.live()
        await live.start()
        await h.settle()
        #expect(live.running)
        #expect(h.modes == [.channel("CH3")])
        #expect(h.sub.log == ["PUT"])
        let body = try #require(h.sub.bodies.first)
        #expect(body["want_live"] as? Bool == true)
        #expect(body["start"] as? Bool == true)
        #expect(body["pts_token"] as? String == "ab12")
        #expect(body["pro_jws"] as? String == "jws")
        #expect(body["style"] as? String == "full")
        for key in ["title", "label_1h", "label_24h", "env", "topic"] { #expect(body[key] is String) }
        let id = try #require(h.defaults.string(forKey: LiveSubscription.installKey))
        #expect(UUID(uuidString: id) != nil && id == id.lowercased())
        #expect(h.sub.paths == ["/v1/live-sub/\(id)"])
        // Renewals go by the bucket's hour, not the tap.
        #expect(h.defaults.double(forKey: "live.startedAt") == 1_800_000_000)
        #expect(h.defaults.string(forKey: PriceLiveActivity.modeKey) == "CH3")
        #expect(h.worker.log.isEmpty)
        // The same install id after a relaunch.
        _ = h.live()
        #expect(h.subscription?.installID == id)
    }

    /// The activity's own token whenever there's no channel to listen on: iOS 17, the worker
    /// without channels, a purchase it can't check, offline, or iOS refusing the channel
    /// (then the subscription is withdrawn: no renewals for a token activity).
    @Test func tokenIsTheFallback() async throws {
        func run(_ setup: (Harness) -> Void) async -> (Harness, PriceLiveActivity) {
            let h = Harness()
            h.channels = true
            setup(h)
            let live = h.live()
            await live.start()
            if let a = h.requested.last { a.issue("aa01") }
            await h.settle()
            return (h, live)
        }
        let setups: [(Harness) -> Void] = [
            { $0.channels = false },      // iOS 17
            { $0.sub.mode = "token" },    // no channels on the worker
            { $0.sub.status = 403 },      // not Pro as far as the worker can check
            { $0.sub.offline = true },
        ]
        for setup in setups {
            let (h, live) = await run(setup)
            #expect(live.running)
            #expect(h.modes == [.token])
            #expect(h.worker.rows == ["aa01"])
            #expect(h.defaults.string(forKey: PriceLiveActivity.modeKey) == "")
            h.cleanup()
        }
        let (h, live) = await run { $0.refuseChannel = true }
        defer { h.cleanup() }
        #expect(live.running)
        #expect(h.modes == [.token])
        #expect(h.worker.rows == ["aa01"])
        #expect(h.sub.log == ["PUT", "DELETE"])
        #expect(!h.sub.subscribed)
        // iOS 17 never talks to /v1/live-sub, 停止 included.
        let old = Harness(); defer { old.cleanup() }
        let l17 = old.live()
        await l17.start()
        await l17.stop()
        await old.settle()
        #expect(old.sub.log.isEmpty)
    }

    /// Back in the foreground after 4 h, the activity is replaced quietly: the new one goes up
    /// first, then the old one is ended — never a gap. Under 4 h nothing happens.
    @Test func foregroundAfterFourHoursRefreshesQuietly() async throws {
        for channels in [false, true] {
            let h = Harness(); defer { h.cleanup() }
            h.channels = channels
            let live = h.live()
            await live.start()
            let a = try #require(h.requested.first)
            if !channels { a.issue("aa01") }
            h.alive = [a]
            await h.settle()
            h.now = h.now.addingTimeInterval(4 * 3600 - 60)
            await live.foreground().value
            #expect(h.requested.count == 1)

            h.now = h.now.addingTimeInterval(60)
            h.sub.bucketHour = 500_004
            await live.foreground().value
            try #require(h.requested.count == 2)
            let b = h.requested[1]
            h.alive = [b]
            // The new one is up before the old one goes: never a gap.
            let requestedAt = try #require(h.journal.entries.firstIndex(of: "request A2 \(channels ? "channel:CH3" : "token")"))
            let endedAt = try #require(h.journal.entries.firstIndex(of: "end A1"))
            #expect(requestedAt < endedAt)
            #expect(live.running)
            #expect(!b.ended)
            #expect(live.error == nil)
            #expect(h.defaults.string(forKey: "live.activityID") == "A2")
            #expect(h.defaults.double(forKey: "live.startedAt") == h.now.timeIntervalSince1970)
            if channels {
                #expect(h.sub.count("PUT") == 2)
                #expect(h.sub.bodies.last?["start"] as? Bool == true)
                #expect(h.worker.log.isEmpty)
            } else {
                b.issue("bb01")
                await h.settle()
                #expect(h.worker.rows == ["bb01"])
                #expect(h.sub.log.isEmpty)
            }
            // Fresh again: no second refresh.
            await live.foreground().value
            #expect(h.requested.count == 2)
        }
    }

    /// 停止 while a PUT is on the wire: the DELETE waits for it (the worker would otherwise
    /// keep renewing), and one that fails is sent again on foreground and at relaunch.
    @Test func stopWithdrawsInOrderAndRetries() async throws {
        let h = Harness(); defer { h.cleanup() }
        h.channels = true
        let live = h.live()
        await live.start()
        #expect(h.sub.subscribed)
        // iOS rotates the push-to-start token: a PUT, held on the wire.
        let gate = Gate(); h.sub.holds["PUT"] = gate
        live.pushToStartTokenChanged("cd34")
        await h.until { h.sub.log.count == 2 }
        await live.stop()
        for _ in 0..<50 { await Task.yield() }
        #expect(h.sub.log == ["PUT", "PUT"])
        gate.release()
        await h.settle()
        #expect(h.sub.log == ["PUT", "PUT", "DELETE"])
        #expect(h.sub.bodies.last?["pts_token"] as? String == "cd34")
        #expect(!h.sub.subscribed)
        #expect(!live.running)
        #expect(h.requested.first?.ended == true)
        #expect(!h.defaults.bool(forKey: PriceLiveActivity.enabledKey))

        // A failed DELETE is kept: foreground and the next launch send it again.
        await live.start()
        h.sub.failing = ["DELETE"]
        await live.stop()
        await h.settle()
        #expect(h.sub.subscribed)
        #expect(h.defaults.bool(forKey: LiveSubscription.withdrawKey))
        await live.foreground().value
        await h.settle()
        #expect(h.sub.count("DELETE") == 3)
        h.sub.failing = []
        let relaunched = h.live()
        await h.settle()
        #expect(h.sub.count("DELETE") == 4)
        #expect(!h.sub.subscribed)
        #expect(h.defaults.object(forKey: LiveSubscription.withdrawKey) == nil)
        // Started again before an owed DELETE got through: the DELETE is moot, the row stays.
        h.sub.failing = ["DELETE"]
        await relaunched.start()
        await relaunched.stop()
        await h.settle()
        h.sub.failing = []
        await relaunched.start()
        await h.settle()
        #expect(relaunched.running)
        #expect(h.sub.subscribed)
        #expect(h.sub.log.last == "PUT")
        #expect(h.defaults.object(forKey: LiveSubscription.withdrawKey) == nil)
    }

    /// The worker's push-to-start successor is taken over (the old activity ended, the
    /// toggle stays on, its channel learned from the worker); after 停止 one still arriving is
    /// taken down. Ended activities left on screen are cleared in the foreground.
    @Test func successorsAreTakenOverOnlyWhileWanted() async throws {
        let h = Harness(); defer { h.cleanup() }
        h.channels = true
        let live = h.live()
        await live.start()
        let a = try #require(h.requested.first)
        let leftover = FakeActivity(id: "OLD")
        h.endedOnScreen = [leftover]
        // At rollover the worker moved the install to bucket +7 and started a successor.
        h.sub.channel = "CH1"; h.sub.bucketHour = 500_007
        h.now = h.now.addingTimeInterval(7 * 3600 + 50 * 60)
        let s = FakeActivity(id: "S1")
        h.alive = [a, s]
        await live.foreground().value
        #expect(live.running)
        #expect(a.ended && !s.ended && leftover.ended)
        #expect(h.defaults.string(forKey: "live.activityID") == "S1")
        #expect(h.defaults.string(forKey: PriceLiveActivity.modeKey) == "CH1")
        #expect(h.sub.bodies.last?["start"] as? Bool == false)
        #expect(h.requested.count == 1)   // nothing requested: no refresh of the successor

        // A relaunch keeps the successor, not the activity the app last requested.
        h.alive = [s]
        let relaunched = h.live()
        #expect(relaunched.running)
        await relaunched.stop()
        #expect(s.ended)
        // Stopped: a renewal already on its way is taken down, not shown.
        let late = FakeActivity(id: "S2")
        relaunched.arrived(late)
        await h.until { late.ended }
        #expect(late.ended)
        #expect(!relaunched.running)
    }
}
#endif

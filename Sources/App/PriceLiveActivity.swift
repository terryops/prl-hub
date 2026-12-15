import SwiftUI
import Combine
#if canImport(ActivityKit) && os(iOS)
// Activity isn't marked Sendable; every use here stays on the main actor.
@preconcurrency import ActivityKit
#endif

// ============================================================
// 锁屏盯盘 — live PRL price on the Lock Screen / Dynamic Island (Pro)
// ------------------------------------------------------------
// The user starts it from the Trade tab or the price-alerts page.
// While the app runs, every new app-wide price (PRLPriceManager,
// refreshed every 5 s on the Trade tab) updates the activity
// directly. For the rest of the time the price-alert worker updates it
// whenever its once-a-minute price moves:
//  - iOS 18+ (2.1.17+): the activity listens on one of the worker's
//    broadcast channels (alerts/src/live-broadcast.js). The install's
//    push-to-start token is registered too (PUT /v1/live-sub/<install id>),
//    so shortly before iOS's 8 h are up the worker starts a successor
//    and ends the old one: it runs until the user stops it.
//  - iOS 17, or no channels on the worker yet: the activity's own push
//    token (PUT /v1/live/<token>), as before. iOS ends it after 8 h.
// Either way, back in the foreground an activity 4 h old is quietly
// replaced by a fresh one.
// ============================================================

@MainActor
final class PriceLiveActivity: ObservableObject {
    static let shared = PriceLiveActivity()

    /// An activity is currently showing.
    @Published private(set) var running = false
    /// Why the last start failed (Live Activities off in Settings, …).
    @Published var error: String?

    /// Which presentation carries the price — see PriceActivityAttributes.Style.
    /// Raw value so the property exists on macOS too (no ActivityKit there).
    /// A style is fixed for an activity's lifetime, so changing it while one is
    /// running restarts it.
    @Published var styleRaw: String = UserDefaults.standard.string(forKey: "live.style") ?? "full" {
        didSet {
            guard styleRaw != oldValue else { return }
            UserDefaults.standard.set(styleRaw, forKey: "live.style")
            #if canImport(ActivityKit) && os(iOS)
            restyle()
            #endif
        }
    }

    /// Live Activities exist on iPhone only (iOS 16.1+, Dynamic Island on newer models).
    static var supported: Bool {
        #if canImport(ActivityKit) && os(iOS)
        return true
        #else
        return false
        #endif
    }

    #if canImport(ActivityKit) && os(iOS)
    typealias State = PriceActivityAttributes.ContentState

    /// What the activity is built from: ActivityKit, the app-wide price and the worker
    /// in the app; fakes in the tests (Tests/AuditLiveActivityTests.swift).
    struct Dependencies {
        var defaults: UserDefaults = .standard
        var isPro: @MainActor () -> Bool = { ProStore.shared.isPro }
        var enabled: @MainActor () -> Bool = { ActivityAuthorizationInfo().areActivitiesEnabled }
        /// The price to open an activity with.
        var reading: @MainActor () async -> State? = { await PriceLiveActivity.currentReading() }
        var request: @MainActor (PriceActivityAttributes, State, LivePushMode) throws -> any PriceActivityHandle = { attributes, state, mode in
            let content = ActivityContent(state: state, staleDate: Date(timeIntervalSince1970: state.at + 15 * 60))
            if case .channel(let id) = mode, #available(iOS 18.0, *) {
                return SystemPriceActivity(try Activity<PriceActivityAttributes>.request(
                    attributes: attributes, content: content, pushType: .channel(id)))
            }
            return SystemPriceActivity(try Activity<PriceActivityAttributes>.request(
                attributes: attributes, content: content, pushType: .token))
        }
        /// Activities can listen on a broadcast channel (iOS 18+): the app registers the
        /// install with the worker (LiveSubscription) and asks it for a channel.
        var channels: @MainActor () -> Bool = {
            if #available(iOS 18.0, *) { return true } else { return false }
        }
        var subscription: @MainActor (UserDefaults) -> LiveSubscription = { LiveSubscription(defaults: $0) }
        var now: @MainActor () -> Date = { Date() }
        /// Activities still on screen (a relaunch re-attaches to one).
        var alive: @MainActor () -> [any PriceActivityHandle] = {
            Activity<PriceActivityAttributes>.activities
                .filter { $0.activityState == .active || $0.activityState == .stale }
                .map { SystemPriceActivity($0) }
        }
        /// Ended ones still on screen (iOS's 8 h are up), to clear away.
        var ended: @MainActor () -> [any PriceActivityHandle] = {
            Activity<PriceActivityAttributes>.activities
                .filter { $0.activityState == .ended }
                .map { SystemPriceActivity($0) }
        }
        var registrar: @MainActor (UserDefaults) -> LiveRegistrar = { LiveRegistrar(defaults: $0) }
        /// Follow the app-wide price, the 1h / 24h figures and the Pro state (off in tests).
        var followsApp = true
    }

    private let deps: Dependencies
    private let defaults: UserDefaults
    private let registrar: LiveRegistrar
    private let subscription: LiveSubscription
    private var activity: (any PriceActivityHandle)?
    /// pushToStartTokenUpdates / activityUpdates (launch()).
    private var listeners: [Task<Void, Never>] = []
    private var watchers: [Task<Void, Never>] = []
    private var priceSub: AnyCancellable?
    private var proSub: AnyCancellable?
    private var changeTask: Task<Void, Never>?
    /// The state this app last showed. The activity's own can be newer (a worker push),
    /// or lag behind an update still on its way in.
    private var last: State?
    /// Bumped by every start and stop. A start still waiting for its price gives up
    /// once it no longer matches: stopped meanwhile, or started again (two taps).
    private var epoch = 0

    private static let activityKey = "live.activityID"
    private static let startedKey = "live.startedAt"
    /// How the current activity gets the worker's updates: a broadcast channel id, "" for its
    /// own push token (LivePushMode.token); absent while not known (one the worker started).
    static let modeKey = "live.mode"
    /// The user wants 锁屏盯盘: from start() until stop(), whatever becomes of each activity.
    static let enabledKey = "live.userEnabled"
    /// Back in the foreground, an activity this old is replaced by a fresh one (iOS ends one at 8 h).
    static let refreshAfter: TimeInterval = 4 * 3600
    /// The last activities this app requested or took over: any other one on screen was
    /// started by the worker (push-to-start).
    static let knownKey = "live.knownIDs"

    init(_ deps: Dependencies = Dependencies()) {
        self.deps = deps
        defaults = deps.defaults
        registrar = deps.registrar(deps.defaults)
        subscription = deps.subscription(deps.defaults)
        let d = defaults
        // Re-attach to an activity that survived an app relaunch — a stale one too
        // (no update for 15 min, e.g. the phone was offline): it's still on screen and
        // the worker still pushes to it. Left unattached, the toggle read "off" and
        // turning it on started a second activity. Extra copies are ended.
        let alive = deps.alive()
        // Up to 2.1.16 there was no switch of its own: an activity on screen means it was on.
        if d.object(forKey: Self.enabledKey) == nil, !alive.isEmpty { d.set(true, forKey: Self.enabledKey) }
        let saved = d.string(forKey: Self.activityKey)
        if userEnabled, let keep = pick(alive, current: saved) {
            for extra in alive where extra.id != keep.id {
                Task { await extra.end() }
            }
            if keep.id != saved {
                adopt(keep)
            } else {
                remember(keep.id)
                attach(keep)
            }
        } else {
            // Stopped, but a renewal the worker had already started got through: take it down.
            for stray in alive { Task { await stray.end() } }
            // Its activity ended while the app wasn't running: stop the worker pushing.
            registrar.unregister()
        }
        registrar.flush()   // DELETEs an earlier launch couldn't get through
        subscription.flush()
        // Pro lapsed (refund): take the activity down.
        if deps.followsApp {
            proSub = ProStore.shared.$isPro.removeDuplicates().sink { [weak self] isPro in
                if !isPro { Task { await self?.stop() } }
            }
        }
    }

    func start() async {
        error = nil
        epoch &+= 1
        let mine = epoch
        guard deps.isPro(), activity == nil else { return }
        guard deps.enabled() else {
            error = Loc("实时活动已在系统设置中关闭：设置 → Pearl Hub → 实时活动。")
            return
        }
        await open(mine, replacing: nil, quietly: false)
    }

    func stop() async {
        epoch &+= 1
        userEnabled = false
        // No more renewals: the worker forgets this install (in order after any PUT on the wire).
        if deps.channels() { subscription.withdraw() }
        guard let a = activity else { return }
        // Let go before ending it: a start while end() is still running gets a session
        // of its own, which this stop used to tear down once end() returned.
        detach(a.id)
        await a.end()
    }

    /// Foreground hook: retry a token registration / withdrawal that never got through,
    /// then keep 锁屏盯盘 going (maintain()). The task is for the tests.
    @discardableResult
    func foreground() -> Task<Void, Never> {
        registrar.flush()
        subscription.flush()
        if activity != nil, registrar.pending, let token = registrar.token {
            registrar.register(token, startedAt: startedAt)
        }
        return Task { await maintain() }
    }

    /// App launch: follow the push-to-start token (iOS 17.2+) and the activities iOS starts
    /// for the worker's push-to-start while the app runs.
    func launch() {
        guard listeners.isEmpty, deps.followsApp else { return }
        if #available(iOS 17.2, *) {
            listeners.append(Task { [weak self] in
                for await data in Activity<PriceActivityAttributes>.pushToStartTokenUpdates {
                    self?.pushToStartTokenChanged(SystemPriceActivity.hex(data))
                }
            })
        }
        listeners.append(Task { [weak self] in
            for await a in Activity<PriceActivityAttributes>.activityUpdates {
                self?.arrived(SystemPriceActivity(a))
            }
        })
    }

    /// iOS issued or rotated the install's push-to-start token: the worker renews activities with it.
    func pushToStartTokenChanged(_ token: String) {
        guard token != defaults.string(forKey: LiveSubscription.ptsKey) else { return }
        defaults.set(token, forKey: LiveSubscription.ptsKey)
        if userEnabled { Task { await sync() } }
    }

    /// An activity iOS just started — the worker's renewal (push-to-start), or the app's own.
    func arrived(_ a: any PriceActivityHandle) {
        guard a.id != activity?.id else { return }
        guard userEnabled, deps.isPro() else {
            // Stopped (or Pro gone) while a renewal was on its way.
            Task { await a.end() }
            return
        }
        // The successor takes over; the worker ends the old one with its bucket anyway.
        adopt(a)
        Task { await sync() }
    }

    /// Keep 锁屏盯盘 going while the user wants it: take over an activity the worker started
    /// meanwhile (ending the rest, and ended ones still on screen), and replace one 4 h old
    /// with a fresh one — before iOS's 8 h, without a gap.
    func maintain() async {
        for gone in deps.ended() where gone.id != activity?.id { await gone.end() }
        let alive = deps.alive()
        guard userEnabled else {
            for stray in alive where stray.id != activity?.id { await stray.end() }
            return
        }
        guard deps.isPro() else { return }
        var adopted = false
        if let next = pick(alive, current: activity?.id ?? defaults.string(forKey: Self.activityKey)), next.id != activity?.id {
            adopt(next)
            adopted = true
        }
        for extra in alive where extra.id != activity?.id { await extra.end() }
        guard let a = activity else { return }
        if let started = startedAt, deps.now().timeIntervalSince1970 - started >= Self.refreshAfter {
            epoch &+= 1
            await open(epoch, replacing: a, quietly: true)
            return
        }
        // Taken over, a PUT that never got through, or an activity found at launch whose mode isn't known.
        if adopted || subscription.pending || defaults.string(forKey: Self.modeKey) == nil { await sync() }
    }

    /// Ask the surviving activity to redraw after a theme / icon change, preserving
    /// the price's original timestamp and staleness deadline.
    func refreshAppearance() {
        guard let a = activity else { return }
        Task { await a.redraw() }
    }

    /// The price to open an activity with: the app-wide one (refreshed first) at the time
    /// it was fetched — after a failed refresh that's the cached price, which mustn't
    /// pass for one from just now.
    static func currentReading() async -> State? {
        let m = PRLPriceManager.shared
        await m.refreshIfStale()
        let quote = await AlertQuote.fetch()
        if let usd = m.usd {
            return State(usd: usd, change1h: quote?.change1h, change24h: quote?.change24h,
                         at: (m.lastUpdated ?? Date()).timeIntervalSince1970)
        }
        guard let q = quote else { return nil }
        return State(usd: q.usd, change1h: q.change1h, change24h: q.change24h,
                     at: (q.at ?? Date()).timeIntervalSince1970)
    }

    /// The state to show after a reading from the app, or nil to leave the activity as
    /// it is. A price only replaces one at least as recent — the activity may already
    /// show a worker push the app never saw, and at launch the app's cached price can
    /// be hours old — and keeps its own time instead of being stamped "now". The 1h /
    /// 24h figures come from the latest quote and don't make the price any newer.
    nonisolated static func merged(_ shown: State, usd: Double? = nil, at: Double? = nil,
                                   change1h: Double?? = nil, change24h: Double?? = nil) -> State? {
        var s = shown
        if let usd, let at, at >= shown.at { s.usd = usd; s.at = at }
        if let change1h { s.change1h = change1h }
        if let change24h { s.change24h = change24h }
        return s == shown ? nil : s
    }

    private var startedAt: Double? {
        let v = defaults.double(forKey: Self.startedKey)
        return v > 0 ? v : nil
    }

    private var userEnabled: Bool {
        get { defaults.bool(forKey: Self.enabledKey) }
        set { defaults.set(newValue, forKey: Self.enabledKey) }
    }

    private func attributes() -> PriceActivityAttributes {
        PriceActivityAttributes(title: Loc("PRL 实时价格"), label1h: Loc("1小时"), label24h: Loc("24小时"),
                                style: PriceActivityAttributes.Style(rawValue: styleRaw) ?? .full)
    }

    /// Which of the activities on screen to show: one the worker started (push-to-start — not
    /// one this app asked for), which takes over from the current one (the worker ends that
    /// with its bucket); else the current one; else the newest.
    private func pick(_ alive: [any PriceActivityHandle], current: String?) -> (any PriceActivityHandle)? {
        let known = Set(defaults.stringArray(forKey: Self.knownKey) ?? [])
        return alive.last(where: { $0.id != current && !known.contains($0.id) })
            ?? alive.first(where: { $0.id == current })
            ?? alive.last
    }

    private func remember(_ id: String) {
        var known = (defaults.stringArray(forKey: Self.knownKey) ?? []).filter { $0 != id }
        known.append(id)
        defaults.set(Array(known.suffix(16)), forKey: Self.knownKey)
    }

    /// Put up a new activity — on the worker's broadcast channel when it has one, else with
    /// its own push token — and only then end `old` (a refresh, a new style): never a gap.
    /// `quietly`: the app did this on its own (foreground), so a failure shows nothing.
    private func open(_ mine: Int, replacing old: (any PriceActivityHandle)?, quietly: Bool) async {
        let state = await deps.reading()
        // Stopped, started again or Pro gone while the price loaded: this start is void —
        // going on put an activity up after 停止, or a second one beside the first.
        guard mine == epoch, activity?.id == old?.id, deps.isPro() else { return }
        guard let state else {
            if !quietly { error = Loc("暂时拿不到价格，请稍后再试。") }
            return
        }
        let attrs = attributes()
        var mode = LivePushMode.token
        var since: Double?
        if deps.channels() {
            let reply = await subscription.put(attrs, start: true, pts: defaults.string(forKey: LiveSubscription.ptsKey))
            guard mine == epoch, activity?.id == old?.id, deps.isPro() else { return }
            // No channel (none on the worker yet, not Pro as far as it can check, offline):
            // the activity's own push token, as on iOS 17.
            if case .broadcast(let channel?, let bucket) = reply { mode = .channel(channel); since = bucket }
        }
        let a: any PriceActivityHandle
        do {
            a = try deps.request(attrs, state, mode)
        } catch {
            // A channel iOS won't take: its own push token then, and no renewals for it.
            guard mode != .token, let fallback = try? deps.request(attrs, state, .token) else {
                if !quietly { self.error = Loc("无法开启锁屏盯盘：%@", error.localizedDescription) }
                return
            }
            subscription.withdraw()
            a = fallback
            mode = .token
        }
        if let old { detach(old.id) }
        userEnabled = true
        remember(a.id)
        defaults.set(a.id, forKey: Self.activityKey)
        // Its bucket's hour when the worker gave one: renewals go by that.
        let now = deps.now().timeIntervalSince1970
        defaults.set(min(now, since ?? now), forKey: Self.startedKey)
        defaults.set(mode.stored, forKey: Self.modeKey)
        last = state
        attach(a)
        if let old { await old.end() }
    }

    /// Show `a` from now on (started by the worker, or found at launch); the previous one is ended.
    private func adopt(_ a: any PriceActivityHandle) {
        if let old = activity {
            detach(old.id)
            Task { await old.end() }
        }
        forgetSession()
        remember(a.id)
        defaults.set(a.id, forKey: Self.activityKey)
        // Not known yet (sync() asks the worker); till then the 4 h count from now.
        defaults.set(deps.now().timeIntervalSince1970, forKey: Self.startedKey)
        if a.pushToken != nil { defaults.set(LivePushMode.token.stored, forKey: Self.modeKey) }
        attach(a)
    }

    private func forgetSession() {
        defaults.removeObject(forKey: Self.startedKey)
        defaults.removeObject(forKey: Self.modeKey)
    }

    /// A new style: a fresh activity in it (the style is fixed for an activity's life), and
    /// the worker's renewals in it too.
    private func restyle() {
        if let a = activity {
            epoch &+= 1
            let mine = epoch
            Task { await open(mine, replacing: a, quietly: false) }
        } else if userEnabled {
            Task { await sync() }
        }
    }

    /// Tell the worker what renewals need now (push-to-start token, texts, style, Pro), and
    /// line the activity up with its answer.
    private func sync() async {
        guard deps.channels(), userEnabled, deps.isPro() else { return }
        let shown = activity?.id
        let reply = await subscription.put(attributes(), start: false, pts: defaults.string(forKey: LiveSubscription.ptsKey))
        guard let a = activity, a.id == shown, userEnabled else { return }
        var mode = defaults.string(forKey: Self.modeKey)
        if mode == nil, a.pushToken != nil {
            // One with a push token of its own (an earlier version's): not on a channel.
            mode = LivePushMode.token.stored
            defaults.set(mode, forKey: Self.modeKey)
        }
        switch reply {
        case .broadcast(let channel?, let bucket):
            if mode == nil {
                // One the worker started: it listens on the install's bucket channel.
                defaults.set(channel, forKey: Self.modeKey)
                if let bucket { defaults.set(min(startedAt ?? bucket, bucket), forKey: Self.startedKey) }
            } else if mode != LivePushMode.token.stored && mode != channel {
                // The worker moved the install to another bucket: nothing reaches this one any more.
                epoch &+= 1
                await open(epoch, replacing: a, quietly: true)
            }
        case .token where mode != nil && mode != LivePushMode.token.stored:
            // The worker has no channels any more: its own push token from now on.
            epoch &+= 1
            await open(epoch, replacing: a, quietly: true)
        default:
            break
        }
    }

    private func attach(_ a: any PriceActivityHandle) {
        watchers.forEach { $0.cancel() }
        activity = a
        running = true
        let id = a.id
        watchers = a.observe(
            token: { [weak self] token in self?.tokenChanged(token, of: id) },
            gone: { [weak self] in self?.detach(id) })
        // A registration a relaunch interrupted (or a token the stream won't repeat).
        if let token = a.pushToken, token != registrar.token || registrar.pending {
            registrar.register(token, startedAt: startedAt)
        }
        guard deps.followsApp else { return }
        // Foreground: push every new app-wide price straight into the activity.
        priceSub = PRLPriceManager.shared.$usd.compactMap { $0 }.removeDuplicates()
            .sink { [weak self] usd in Task { await self?.appPriceChanged(usd) } }
        // …and refresh the 1h / 24h figures once a minute while the app is up.
        changeTask = Task { [weak self] in
            while !Task.isCancelled {
                if let q = await AlertQuote.fetch() { await self?.show(change1h: q.change1h, change24h: q.change24h) }
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    /// Let go of activity `id` (ended, dismissed or stopped). Anything still arriving
    /// for an activity let go of earlier is ignored: it mustn't end a newer session.
    private func detach(_ id: String) {
        guard activity?.id == id else { return }
        watchers.forEach { $0.cancel() }; watchers = []
        changeTask?.cancel(); changeTask = nil
        priceSub = nil
        activity = nil
        last = nil
        running = false
        registrar.unregister()
        defaults.removeObject(forKey: Self.activityKey)
        forgetSession()
    }

    private func tokenChanged(_ token: String, of id: String) {
        guard activity?.id == id else { return }
        registrar.register(token, startedAt: startedAt)
    }

    /// A new app-wide price (Trade tab ticker, a refresh), at the time it was fetched.
    private func appPriceChanged(_ usd: Double) async {
        await show(usd: usd, at: (PRLPriceManager.shared.lastUpdated ?? Date()).timeIntervalSince1970)
    }

    /// Put a reading from the app on the activity, unless it's older than what's shown.
    func show(usd: Double? = nil, at: Double? = nil, change1h: Double?? = nil, change24h: Double?? = nil) async {
        guard let a = activity else { return }
        let current = a.state
        let shown = last.map { $0.at >= current.at ? $0 : current } ?? current
        guard let s = Self.merged(shown, usd: usd, at: at, change1h: change1h, change24h: change24h) else { return }
        last = s
        await a.update(s, staleDate: Date(timeIntervalSince1970: s.at + 15 * 60))
    }
    #else
    func start() async {}
    func stop() async {}
    func foreground() {}
    func launch() {}
    func refreshAppearance() {}
    #endif
}

#if canImport(ActivityKit) && os(iOS)
/// How an activity gets the worker's updates.
enum LivePushMode: Equatable, Sendable {
    /// Its own push token (PUT /v1/live/<token>): iOS 17, or no channels on the worker.
    case token
    /// A broadcast channel (iOS 18+), one per hourly bucket (alerts/src/live-broadcast.js).
    case channel(String)

    /// As kept in UserDefaults (PriceLiveActivity.modeKey).
    var stored: String {
        switch self {
        case .token: return ""
        case .channel(let id): return id
        }
    }
}

/// One 锁屏盯盘 activity, as PriceLiveActivity uses it: ActivityKit's in the app
/// (SystemPriceActivity), a fake in the tests.
@MainActor
protocol PriceActivityHandle: AnyObject, Sendable {
    var id: String { get }
    /// What it shows now — a worker push included.
    var state: PriceActivityAttributes.ContentState { get }
    /// Its push token (hex), once iOS has issued one.
    var pushToken: String? { get }
    func update(_ state: PriceActivityAttributes.ContentState, staleDate: Date) async
    /// Draw again as is (theme / icon change): same price, same stale date.
    func redraw() async
    func end() async
    /// Report every push token and the activity going away (ended / dismissed); the
    /// returned tasks are cancelled when the app lets go of it.
    func observe(token: @escaping @MainActor @Sendable (String) -> Void,
                 gone: @escaping @MainActor @Sendable () -> Void) -> [Task<Void, Never>]
}

@MainActor
final class SystemPriceActivity: PriceActivityHandle {
    private let activity: Activity<PriceActivityAttributes>

    init(_ activity: Activity<PriceActivityAttributes>) { self.activity = activity }

    var id: String { activity.id }
    var state: PriceActivityAttributes.ContentState { activity.content.state }
    var pushToken: String? { activity.pushToken.map(Self.hex) }

    func update(_ state: PriceActivityAttributes.ContentState, staleDate: Date) async {
        await activity.update(.init(state: state, staleDate: staleDate))
    }

    func redraw() async { await activity.update(activity.content) }

    func end() async { await activity.end(nil, dismissalPolicy: .immediate) }

    func observe(token: @escaping @MainActor @Sendable (String) -> Void,
                 gone: @escaping @MainActor @Sendable () -> Void) -> [Task<Void, Never>] {
        let a = activity
        return [
            Task { for await data in a.pushTokenUpdates { token(Self.hex(data)) } },
            Task { for await state in a.activityStateUpdates where state == .ended || state == .dismissed { gone() } },
        ]
    }

    nonisolated static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
}

/// The worker side of 锁屏盯盘: the activity push token the worker pushes to.
///
/// PUTs and DELETEs go out one at a time, in the order they were made, so a DELETE
/// never overtakes a PUT still on the wire — that left the worker pushing to an ended
/// activity for the rest of its 8 h. A registration superseded mid-flight (stopped, a
/// rotated token) can't mark the current one done. A DELETE that fails is kept and
/// retried (foreground, next launch) until the worker would have dropped the row anyway.
@MainActor
final class LiveRegistrar {
    typealias Send = @MainActor @Sendable (URLRequest) async -> Int?
    typealias Sleep = @MainActor @Sendable (Duration) async -> Void

    /// The registered token (hex), persisted so a relaunch can resend or withdraw it.
    private(set) var token: String?
    /// `token` hasn't had an OK from the worker yet.
    private(set) var pending: Bool
    /// Tokens still to DELETE → when they were withdrawn (Unix seconds).
    private(set) var withdrawn: [String: Double]

    private let defaults: UserDefaults
    private let send: Send
    private let sleep: Sleep
    private let now: @MainActor () -> Date
    private let proJWS: @MainActor () -> String?
    private var generation = 0
    private var retries: Task<Void, Never>?
    private var tail: Task<Bool, Never>?
    private var deleting: Set<String> = []

    static let tokenKey = "live.token"
    static let pendingKey = "live.pending"
    static let withdrawnKey = "live.withdrawn"
    /// The worker forgets a live row 12 h after its activity started (LIVE_KEEP).
    static let withdrawFor: TimeInterval = 12 * 3600
    /// Waits before each retry of a failed PUT: one attempt plus four retries.
    static let retryDelays = [5, 10, 20, 40]

    init(defaults: UserDefaults = .standard,
         send: @escaping Send = { await LiveRegistrar.viaWorker($0) },
         sleep: @escaping Sleep = { try? await Task.sleep(for: $0) },
         now: @escaping @MainActor () -> Date = { Date() },
         proJWS: @escaping @MainActor () -> String? = { ProStore.shared.jws }) {
        self.defaults = defaults
        self.send = send
        self.sleep = sleep
        self.now = now
        self.proJWS = proJWS
        token = defaults.string(forKey: Self.tokenKey)
        pending = token != nil && defaults.bool(forKey: Self.pendingKey)
        withdrawn = defaults.dictionary(forKey: Self.withdrawnKey) as? [String: Double] ?? [:]
    }

    /// (Re)register `token`, retrying with backoff; a different token registered before
    /// is withdrawn (a rotated token).
    func register(_ token: String, startedAt: Double?) {
        if let old = self.token, old != token { withdraw(old) }
        self.token = token
        pending = true
        withdrawn[token] = nil
        save()
        generation &+= 1
        let g = generation
        retries?.cancel()
        retries = Task {
            for attempt in 0...Self.retryDelays.count {
                if attempt > 0 { await self.sleep(.seconds(Self.retryDelays[attempt - 1])) }
                guard self.generation == g, !Task.isCancelled else { return }
                let ok = await self.enqueue {
                    // Superseded while queued behind another request: nothing to send.
                    guard self.generation == g else { return false }
                    return await self.put(token, startedAt: startedAt)
                }.value
                guard self.generation == g else { return }
                if ok { self.pending = false; self.save(); return }
            }
        }
    }

    /// Stop the worker pushing to the registered token (its activity is gone).
    func unregister() {
        generation &+= 1
        retries?.cancel(); retries = nil
        guard let t = token else { return }
        token = nil
        pending = false
        withdraw(t)
    }

    /// Send every DELETE still owed; the ones the worker has dropped by now are let go.
    func flush() {
        let cutoff = now().timeIntervalSince1970 - Self.withdrawFor
        withdrawn = withdrawn.filter { $0.value > cutoff }
        save()
        for t in withdrawn.keys.sorted() where !deleting.contains(t) {
            deleting.insert(t)
            enqueue {
                let done: Bool
                if self.token == t {
                    done = true   // registered again meanwhile; its PUT is queued after this
                } else {
                    done = await self.delete(t)
                }
                self.deleting.remove(t)
                if done { self.withdrawn[t] = nil; self.save() }
                return done
            }
        }
    }

    /// Wait until nothing is retrying or on the wire (tests).
    func settle() async {
        while true {
            let r = retries, t = tail
            await r?.value
            _ = await t?.value
            if r == retries && t == tail { return }
        }
    }

    private func withdraw(_ t: String) {
        if withdrawn[t] == nil { withdrawn[t] = now().timeIntervalSince1970 }
        save()
        flush()
    }

    /// Run `op` after every request made before it.
    @discardableResult
    private func enqueue(_ op: @escaping @MainActor @Sendable () async -> Bool) -> Task<Bool, Never> {
        let previous = tail
        let task = Task {
            _ = await previous?.value
            return await op()
        }
        tail = task
        return task
    }

    /// PUT the token to the worker. `started_at` lets it stop pushing once iOS has
    /// ended the activity (8 h) even when the token rotated; `pro_jws` lets it verify
    /// the Pro purchase itself.
    private func put(_ token: String, startedAt: Double?) async -> Bool {
        var body: [String: Any] = [
            "env": PriceAlertStore.apnsEnvironment,
            "topic": Bundle.main.bundleIdentifier ?? "com.prl.wizard",
        ]
        if let startedAt, startedAt > 0 { body["started_at"] = Int(startedAt) }
        if let jws = proJWS() { body["pro_jws"] = jws }
        var req = URLRequest(url: PriceAlertStore.endpoint.appendingPathComponent("live/\(token)"))
        req.httpMethod = "PUT"
        req.timeoutInterval = 15
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        return await send(req) == 200
    }

    private func delete(_ token: String) async -> Bool {
        var req = URLRequest(url: PriceAlertStore.endpoint.appendingPathComponent("live/\(token)"))
        req.httpMethod = "DELETE"
        req.timeoutInterval = 15
        guard let status = await send(req) else { return false }
        // 400: not a token the worker would ever have stored; retrying can't help.
        return (200..<300).contains(status) || status == 400 || status == 404
    }

    private func save() {
        if let token { defaults.set(token, forKey: Self.tokenKey) } else { defaults.removeObject(forKey: Self.tokenKey) }
        if pending { defaults.set(true, forKey: Self.pendingKey) } else { defaults.removeObject(forKey: Self.pendingKey) }
        if withdrawn.isEmpty { defaults.removeObject(forKey: Self.withdrawnKey) } else { defaults.set(withdrawn, forKey: Self.withdrawnKey) }
    }

    static func viaWorker(_ req: URLRequest) async -> Int? {
        guard let (_, resp) = try? await WebLinkStore.shared.data(for: req) else { return nil }
        return (resp as? HTTPURLResponse)?.statusCode
    }
}

/// The worker side of 锁屏盯盘 on iOS 18+: this install's subscription (PUT / DELETE
/// /v1/live-sub/<install id>) — the push-to-start token the worker renews the activity with
/// before iOS's 8 h, the texts and style to renew it in, and the Pro purchase to check.
///
/// Requests go out one at a time in the order they were made, so a DELETE (停止) never
/// overtakes a PUT still on the wire and leaves the worker renewing. A DELETE that fails is
/// kept and sent again (foreground, next launch) until a later PUT makes it moot.
@MainActor
final class LiveSubscription {
    typealias Send = @MainActor @Sendable (URLRequest) async -> (status: Int, body: Data)?

    enum Reply: Equatable, Sendable {
        /// Run the activity on `channel` (nil: switched off); its bucket opened at `bucket` (unix s).
        case broadcast(channel: String?, bucket: Double?)
        /// No broadcast channels on the worker (yet): the activity's own push token.
        case token
        /// Not Pro as far as the worker can check.
        case refused
        /// Offline, or the worker failed.
        case unreachable
    }

    /// This install, as the worker knows it (a UUID made once, lowercase).
    let installID: String
    /// A DELETE still owed.
    private(set) var withdrawing: Bool
    /// The last PUT got no answer: sync again (foreground).
    private(set) var pending = false

    private let defaults: UserDefaults
    private let send: Send
    private let proJWS: @MainActor () -> String?
    private var tail: Task<Void, Never>?
    private var deleting = false

    static let installKey = "live.installID"
    static let withdrawKey = "live.sub.withdraw"
    /// The install's push-to-start token (hex), as iOS last issued it.
    static let ptsKey = "live.ptsToken"

    init(defaults: UserDefaults = .standard,
         send: @escaping Send = { await LiveSubscription.viaWorker($0) },
         proJWS: @escaping @MainActor () -> String? = { ProStore.shared.jws }) {
        self.defaults = defaults
        self.send = send
        self.proJWS = proJWS
        if let id = defaults.string(forKey: Self.installKey), UUID(uuidString: id) != nil {
            installID = id.lowercased()
        } else {
            installID = UUID().uuidString.lowercased()
            defaults.set(installID, forKey: Self.installKey)
        }
        withdrawing = defaults.bool(forKey: Self.withdrawKey)
    }

    /// Register (or update) the install: `start` for a fresh activity (this hour's bucket),
    /// otherwise it keeps the bucket its activity listens on.
    func put(_ attrs: PriceActivityAttributes, start: Bool, pts: String?) async -> Reply {
        // Wanted again: a DELETE still owed would only undo this.
        if withdrawing { withdrawing = false; save() }
        var body: [String: Any] = [
            "env": PriceAlertStore.apnsEnvironment,
            "topic": Bundle.main.bundleIdentifier ?? "com.prl.wizard",
            "want_live": true,
            "start": start,
            "title": attrs.title,
            "label_1h": attrs.label1h,
            "label_24h": attrs.label24h,
            "style": attrs.resolvedStyle.rawValue,
        ]
        if let pts { body["pts_token"] = pts }
        if let jws = proJWS() { body["pro_jws"] = jws }
        var req = URLRequest(url: PriceAlertStore.endpoint.appendingPathComponent("live-sub/\(installID)"))
        req.httpMethod = "PUT"
        req.timeoutInterval = 15
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        let request = req
        let reply = await enqueue { await Self.reply(to: self.send(request)) }.value
        pending = reply == .unreachable
        return reply
    }

    /// The user stopped 锁屏盯盘: the worker forgets the install, so no more renewals.
    func withdraw() {
        withdrawing = true
        pending = false
        save()
        flush()
    }

    /// Send the DELETE still owed, if any.
    func flush() {
        guard withdrawing, !deleting else { return }
        deleting = true
        var req = URLRequest(url: PriceAlertStore.endpoint.appendingPathComponent("live-sub/\(installID)"))
        req.httpMethod = "DELETE"
        req.timeoutInterval = 15
        let request = req
        _ = enqueue {
            defer { self.deleting = false }
            // A PUT made since: the user wants it again, nothing to withdraw.
            guard self.withdrawing else { return }
            let status = await self.send(request)?.status
            // 400: an id the worker would never have stored; retrying can't help.
            if let status, (200..<300).contains(status) || status == 400 || status == 404, self.withdrawing {
                self.withdrawing = false
                self.save()
            }
        }
    }

    /// Wait until nothing is on the wire (tests).
    func settle() async {
        while let t = tail {
            await t.value
            if t == tail { return }
        }
    }

    /// Run `op` after every request made before it.
    private func enqueue<T: Sendable>(_ op: @escaping @MainActor @Sendable () async -> T) -> Task<T, Never> {
        let previous = tail
        let task = Task { await previous?.value; return await op() }
        tail = Task { _ = await task.value }
        return task
    }

    private func save() {
        if withdrawing { defaults.set(true, forKey: Self.withdrawKey) } else { defaults.removeObject(forKey: Self.withdrawKey) }
    }

    nonisolated static func reply(to response: (status: Int, body: Data)?) -> Reply {
        guard let response else { return .unreachable }
        switch response.status {
        case 200:
            guard let o = (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any] else { return .unreachable }
            if o["mode"] as? String == "token" { return .token }
            guard o["mode"] as? String == "broadcast" else { return .unreachable }
            let bucket = (o["bucket_hour"] as? NSNumber).map { $0.doubleValue * 3600 }
            return .broadcast(channel: o["channel_id"] as? String, bucket: bucket)
        case 403:
            return .refused
        default:
            return .unreachable
        }
    }

    static func viaWorker(_ req: URLRequest) async -> (status: Int, body: Data)? {
        guard let (data, resp) = try? await WebLinkStore.shared.data(for: req),
              let http = resp as? HTTPURLResponse else { return nil }
        return (http.statusCode, data)
    }
}
#endif

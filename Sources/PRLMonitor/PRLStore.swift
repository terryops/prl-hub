import Foundation
import Combine
#if os(iOS)
import UIKit
#else
import AppKit
#endif

// ============================================================
// 联网（async/await，跨平台；替换原版阻塞式 URLSession+DispatchSemaphore）
// ============================================================

func num(_ v: Any?) -> Double? {
    if let d = v as? Double { return d }
    if let i = v as? Int { return Double(i) }
    if let n = v as? NSNumber { return n.doubleValue }
    if let s = v as? String { return Double(s.replacingOccurrences(of: ",", with: "")) }
    return nil
}

/// Live PRL price (USD) straight from SafeTrade's PEARL/USDT ticker — the real market price,
/// when our server's quote is not fresh.
func fetchPRLUsdSafeTrade() async -> Double? {
    guard let url = URL(string: "https://safetrade.com/api/v2/peatio/public/markets/pearlusdt/tickers") else { return nil }
    var req = URLRequest(url: url); req.timeoutInterval = 10
    req.setValue("application/json", forHTTPHeaderField: "Accept")
    guard let (data, resp) = try? await URLSession.shared.data(for: req),
          (resp as? HTTPURLResponse)?.statusCode == 200,
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    let t = (obj["ticker"] as? [String: Any]) ?? obj
    if let s = t["last"] as? String, let v = Double(s), v > 0 { return v }
    if let n = t["last"] as? NSNumber, n.doubleValue > 0 { return n.doubleValue }
    return nil
}

private func ehOf(_ hs: Double) -> Double { hs / 1e18 }
private func saneEH(_ eh: Double) -> Bool { eh > 1e-6 && eh < 1e6 }

/// 链上数字（难度及其走势 / 全网算力 / 单位日产）——我们服务器的快照（网页和安卓用的同一份），
/// 加上它的 7 天出块样本（近7天 / 7天前 读那时的难度，见 applyDifficultyTrend）。
/// 返回已更新的字段名；空数组 = 没取到。
private func applyServerNetwork(_ c: inout Config, live: Bool) async -> [String] {
    async let history = try? SharedPublicData.shared.networkHistory(force: live)
    guard let snapshot = try? await SharedPublicData.shared.overview(force: live),
          let network = snapshot.network, network.isValid else { return [] }
    return applySharedNetwork(&c, network, history: await history?.points ?? [])
}

/// The calculator consumes the same chain snapshot and units as the pool table/Web.
func applySharedNetwork(_ c: inout Config, _ network: SharedOverview.Network,
                        history: [SharedNetworkHistory.Point] = []) -> [String] {
    guard let diff = network.difficulty, diff > 0,
          let hash = network.hashrate, saneEH(ehOf(hash)) else { return [] }
    applyDifficultyTrend(&c, now: diff, at: network.ts ?? Date().timeIntervalSince1970,
                         means: (network.difficulty24h, network.difficulty3d, network.difficulty7d),
                         history: history)
    c.nethashEH = ehOf(hash)
    c.diffConst = hash / diff
    var got = [Loc("全网算力")]
    if let v = network.prlPerTHDay, v > 1e-6, v < 100 {
        c.perUnit = v
        got.append(Loc("出币"))
    }
    return got
}

/// The difficulty `window` seconds before `ts`. The server's difficulty24h / 3d / 7d (alerts/src/
/// overview.js averageDifficulty) is a time-weighted MEAN over the window, not the difficulty that
/// long ago: while difficulty climbs the mean sits near the window's midpoint, so reading it as the
/// start roughly halved every change (2026-10-25: 近7天 +10.4% shown, 37.5M → 45.9M = +22.4%).
/// Prefer the history sample nearest that time (within a twentieth of the window); without one, the
/// start of a steady trend with that mean, 2 × mean − now (exact on a straight line). nil when
/// neither gives a positive difficulty. Same rule as the Web's difficultyAgo (web/src/market.ts).
func difficultyAgo(now: Double, mean: Double?, window: Double, at ts: Double,
                   history: [SharedNetworkHistory.Point] = []) -> Double? {
    let target = ts - window
    if let near = history.filter({ $0.difficulty > 0 && $0.ts < ts })
        .min(by: { abs($0.ts - target) < abs($1.ts - target) }),
       abs(near.ts - target) <= window / 20 { return near.difficulty }
    guard let mean, mean > 0, 2 * mean > now else { return nil }
    return 2 * mean - now
}

/// One source's difficulty trend: the current difficulty and its 24h / 3d / 7d window means become
/// diff24 / diff3 / diff7 = the difficulty that long ago (difficultyAgo), and the 7 days' change,
/// linear over 30 days, the monthly growth (联网时自动填入；手动模式下用户仍可拖动覆盖；0 = 恒定).
/// A window with neither a sample nor a mean keeps its last value; one whose mean is under half of
/// now has no start (0, not shown) — a climb that steep is past the growth cap anyway.
func applyDifficultyTrend(_ c: inout Config, now diff: Double, at ts: Double,
                          means: (day: Double?, threeDays: Double?, week: Double?),
                          history: [SharedNetworkHistory.Point] = []) {
    c.diffNow = diff
    let windows: [(Double, Double?, WritableKeyPath<Config, Double>)] = [
        (86_400, means.day, \.diff24), (3 * 86_400, means.threeDays, \.diff3), (7 * 86_400, means.week, \.diff7)]
    for (window, mean, key) in windows {
        if let ago = difficultyAgo(now: diff, mean: mean, window: window, at: ts, history: history) {
            c[keyPath: key] = ago
        } else if let mean, mean > 0 {
            c[keyPath: key] = 0
        }
    }
    if c.diff7 > 0 {
        c.diffGrowthMonthly = min(200, max(-20, (diff / c.diff7 - 1) * (30.0 / 7.0) * 100))
    } else if let mean = means.week, mean > 0 {
        c.diffGrowthMonthly = 200
    }
}

/// 联网刷新行情；返回更新后的 Config + 成功标志 + 状态文案。
/// `live` = 手动刷新：绕过 HTTP 缓存；自动刷新则按站点自己的 Cache-Control（max-age 60）走缓存。
func fetchLive(_ input: Config, live: Bool = true) async -> (Config, Bool, String) {
    var c = input
    var got = await applyServerNetwork(&c, live: live)
    // 「难度月增长 %」由 applyDifficultyTrend 填入（近7天的变化线性折算到 30 天）。
    // Price: the app-wide PRL price (our server's quote, then SafeTrade), so the
    // monitor shows the same number as the wallet, Trade tab and widgets.
    // Count it as fetched only if it is actually fresh — offline, the manager still
    // holds its disk-cached price, which must not read as a successful refresh.
    await PRLPriceManager.shared.refreshIfStale()
    if let p = await PRLPriceManager.shared.usd, let at = await PRLPriceManager.shared.lastUpdated,
       Date().timeIntervalSince(at) < 180 {
        c.price = p; got.append(Loc("币价"))
    }
    // 成功时不再回传啰嗦的「已更新 全网算力/出币/币价」——头部只用绿点表示联网即可。
    return got.isEmpty ? (c, false, Loc("行情数据源无响应")) : (c, true, "")
}

// MARK: - Store

@MainActor
final class PRLStore: ObservableObject {
    private let defaults: UserDefaults
    private let onChange: (String) -> Void
    private var configurationOwner: String?
    private var poolGeneration = 0
    private var cloudSub: AnyCancellable?
    private var accountSub: AnyCancellable?
    @Published var cfg = Config() { didSet { savePrefs() } }
    @Published var devices: [Device] = [] { didSet { saveDevices() } }
    /// Sites (data centre / home / rack) with their own power pricing: prl.groups, synced with
    /// the account as fleetSettings.groups (iCloud when signed out), like the devices.
    @Published var groups: [DeviceGroup] = [] { didSet { rebuildGroupIndex(); saveGroups() } }
    @Published var rentByGPU: [String: Double] = [:] { didSet { saveRents() } }
    @Published var powerBudgetW: Double = 3000 { didSet { savePrefs() } }
    @Published var powerBudgetEnabled = false { didSet { savePrefs() } }
    @Published var live = true { didSet { savePrefs() } }
    @Published var status = Loc("未刷新")
    @Published var lastUpdate = "—"
    @Published var loading = false
    /// True only after a successful live fetch THIS session. Until then the
    /// online-sourced numbers (币价/全网算力/单位日产 + everything derived) are shown
    /// blank rather than as stale defaults. (Manual mode counts as ready.)
    @Published var liveReady = false
    @Published var autoRefresh = false
    @Published var sortKey: SortKey = .ownNet { didSet { savePrefs() } }
    @Published var selected: String? = "RTX 5070" { didSet { savePrefs() } }
    @Published var rentEnabled = true { didSet { savePrefs() } }
    @Published var rentCoversPower = true { didSet { savePrefs() } }
    @Published var selfDilution = false { didSet { savePrefs() } }
    /// false = the local-currency rate (cfg.fx) auto-follows the live secondary
    /// currency rate (daily-updated); true = user pinned a custom rate via slider.
    @Published var fxManual = false { didSet { savePrefs() } }
    /// Suppresses savePrefs() during init() — otherwise the first loaded field
    /// triggers a save that overwrites the not-yet-loaded fields with defaults.
    private var initializing = true
    /// True only while adopting an incoming iCloud change, so reloadDevices()'s
    /// assignment doesn't bounce the same data straight back up to the cloud.
    private var applyingRemote = false
    /// ISO code the stored rents are denominated in (the user's secondary currency
    /// at entry time). Synced alongside the rents so another device converts them
    /// correctly even when ITS own resolved secondary currency differs.
    private var rentCurrency = ""
    private var savedRentFX: Double?

    // MARK: 币价历史（行情趋势图）
    /// Daily PEARL/USDT candles for the 行情 price-trend chart. Reuses SafeTrade's
    /// PUBLIC k-line endpoint, so no API keys are required.
    @Published var priceHistory: [STCandle] = []
    private let stClient = SafeTradeClient()
    private var lastPriceFetch: Date?
    private var priceSub: AnyCancellable?

    init(defaults: UserDefaults = .standard, onChange: @escaping (String) -> Void = CloudSync.push) {
        self.defaults = defaults
        self.onChange = onChange
        configurationOwner = defaults.string(forKey: "account.current")
        devices = PRLStore.loadDevices(defaults)
        groups = PRLStore.loadGroups(defaults)
        rentByGPU = PRLStore.loadRents(defaults)
        loadPrefsFromDefaults()
        #if DEBUG
        // Screenshot / verification seam: a believable fleet in three sites. Not saved.
        if ProcessInfo.processInfo.environment["SHOT_FLEET_DEMO"] == "1" { seedDemoFleet() }
        #endif
        initializing = false
        // Don't lose a still-pending coalesced save if the app is backgrounded right
        // after a slider drag.
        #if os(iOS)
        let resign = UIApplication.willResignActiveNotification
        #else
        let resign = NSApplication.willResignActiveNotification
        #endif
        resignSub = NotificationCenter.default.publisher(for: resign).sink { [weak self] _ in
            guard let self else { return }
            self.flushPending()
        }
        accountSub = NotificationCenter.default.publisher(for: .accountPreferencesWillChange).sink { [weak self] _ in
            self?.flushPending()
        }
        // The store can remain alive while Settings is open. Reload here so a
        // hidden mining tab cannot later save the previous account's devices.
        cloudSub = NotificationCenter.default.publisher(for: .cloudSyncDidUpdate).sink { [weak self] _ in
            self?.reloadDevices()
            self?.reloadPrefs()
            self?.syncFx()
        }
        syncFx()   // align cfg.fx with the live secondary rate when in auto mode
        // Live mode shows the app-wide price the moment anything refreshes it (the
        // Trade tab every 5 s), not just on this screen's own 60 s fetch. Manual
        // mode keeps the user's slider value.
        priceSub = PRLPriceManager.shared.$usd.dropFirst().sink { [weak self] v in
            guard let self, self.live, let v, v != self.cfg.price else { return }
            self.cfg.price = v
        }
    }

    /// Read all persisted prefs (cfg fields + toggles) from UserDefaults into the
    /// published state. Used at launch and when adopting an incoming iCloud change.
    private func loadPrefsFromDefaults() {
        let d = defaults, fallback = Config()
        cfg.price = d.object(forKey: "prl.price") as? Double ?? fallback.price
        cfg.nethashEH = d.object(forKey: "prl.neth") as? Double ?? fallback.nethashEH
        cfg.perUnit = d.object(forKey: "prl.pu") as? Double ?? fallback.perUnit
        cfg.elec = d.object(forKey: "prl.elec") as? Double ?? fallback.elec
        cfg.poolFee = d.object(forKey: "prl.fee") as? Double ?? fallback.poolFee
        cfg.fx = d.object(forKey: "prl.fx") as? Double ?? fallback.fx
        cfg.diffGrowthMonthly = d.object(forKey: "prl.diffGrowth") as? Double ?? fallback.diffGrowthMonthly
        cfg.diffConst = d.object(forKey: "prl.diffConst") as? Double ?? fallback.diffConst
        cfg.syncWPerTH = d.object(forKey: "prl.syncW") as? Double ?? fallback.syncWPerTH
        selfDilution = d.object(forKey: "prl.selfDilution") as? Bool ?? false
        powerBudgetW = d.object(forKey: "prl.budget") as? Double ?? 3000
        powerBudgetEnabled = d.object(forKey: "prl.budgetEnabled") as? Bool ?? false
        live = d.object(forKey: "prl.live") as? Bool ?? true
        rentEnabled = d.object(forKey: "prl.rentEnabled") as? Bool ?? true
        rentCoversPower = d.object(forKey: "prl.rentCovers") as? Bool ?? true
        fxManual = d.object(forKey: "prl.fxManual") as? Bool ?? false
        rentCurrency = d.string(forKey: "prl.rentCcy") ?? ""
        savedRentFX = d.object(forKey: "prl.rentFX") as? Double
        sortKey = d.string(forKey: "prl.sort").flatMap(SortKey.init(rawValue:)) ?? .ownNet
        if let value = d.string(forKey: "prl.selected") { selected = value.isEmpty ? nil : value }
        else { selected = "RTX 5070" }
        setAuto(d.object(forKey: "prl.auto") as? Bool ?? false)
    }

    /// Adopt PRL config (cfg fields + rents + toggles) pushed in from another
    /// device. CloudSync has already written the fresh values into UserDefaults;
    /// we read them into the published state without bouncing them back up.
    func reloadPrefs() {
        applyingRemote = true
        let owner = defaults.string(forKey: "account.current")
        if owner != configurationOwner {
            configurationOwner = owner
            prefsSave?.cancel(); prefsSave = nil
            devicesSave?.cancel(); devicesSave = nil
            groupsSave?.cancel(); groupsSave = nil
            rentsSave?.cancel(); rentsSave = nil
            liveGeneration += 1; incomeGeneration += 1
            poolGeneration += 1; syncing = false
            cfg = Config(); liveReady = false; loading = false
            actualIncome = []
        }
        rentByGPU = PRLStore.loadRents(defaults)
        groups = PRLStore.loadGroups(defaults)
        loadPrefsFromDefaults()
        applyingRemote = false
    }

    static func loadDevices(_ defaults: UserDefaults = .standard) -> [Device] {
        if let data = defaults.data(forKey: "prl.devices"),
           let ds = try? JSONDecoder().decode([Device].self, from: data) { return ds }
        return []   // 新用户从空设备清单开始（不预置任何示例设备）
    }
    static func loadRents(_ defaults: UserDefaults = .standard) -> [String: Double] {
        if let data = defaults.data(forKey: "prl.rents"),
           let m = try? JSONDecoder().decode([String: Double].self, from: data) { return m }
        var def: [String: Double] = [:]
        for g in GPUS { def[g.name] = g.rentDefault }
        return def
    }
    /// Coalesced like savePrefs(): the device-name field and the rent stepper are bound straight
    /// to this data, so an unthrottled save JSON-encoded the whole list and pushed it to iCloud
    /// on every keystroke / step.
    func saveDevices() {
        guard !initializing && !applyingRemote else { return }   // skip during load / remote-adopt
        devicesSave?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.writeDevices() }
        devicesSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }
    private var devicesSave: DispatchWorkItem?

    private func writeDevices() {
        devicesSave = nil
        if let d = try? JSONEncoder().encode(devices) { defaults.set(d, forKey: "prl.devices") }
        onChange("prl.devices")
    }

    /// Re-read 设备资料 after an incoming iCloud change from another device.
    /// CloudSync has already written the fresh value into UserDefaults; we only
    /// adopt it into the published `devices` (without pushing it back up).
    func reloadDevices() {
        applyingRemote = true
        devices = PRLStore.loadDevices(defaults)
        applyingRemote = false
    }
    nonisolated static let groupsKey = "prl.groups"
    static func loadGroups(_ defaults: UserDefaults = .standard) -> [DeviceGroup] {
        guard let data = defaults.data(forKey: groupsKey),
              let gs = try? JSONDecoder().decode([DeviceGroup].self, from: data) else { return [] }
        return gs
    }
    /// Coalesced like saveDevices(): the name and price fields are bound straight to this.
    func saveGroups() {
        guard !initializing && !applyingRemote else { return }
        groupsSave?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.writeGroups() }
        groupsSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }
    private var groupsSave: DispatchWorkItem?

    private func writeGroups() {
        groupsSave = nil
        if let d = try? JSONEncoder().encode(groups) { defaults.set(d, forKey: Self.groupsKey) }
        onChange(Self.groupsKey)
    }

    func saveRents() {
        guard !initializing && !applyingRemote else { return }
        rentsSave?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.writeRents() }
        rentsSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }
    private var rentsSave: DispatchWorkItem?

    private func writeRents() {
        rentsSave = nil
        if let d = try? JSONEncoder().encode(rentByGPU) { defaults.set(d, forKey: "prl.rents") }
        // Stamp the currency the rents are entered in so a device whose own secondary
        // currency differs still converts these numbers correctly.
        rentCurrency = localCode
        defaults.set(rentCurrency, forKey: "prl.rentCcy")
        savedRentFX = rentCurrency == "USD" ? 1 : cfg.fx
        defaults.set(savedRentFX, forKey: "prl.rentFX")
        onChange("prl.rents")
        onChange("prl.rentCcy")
        onChange("prl.rentFX")
    }
    func savePrefs() {
        // Skip during init AND while adopting an incoming iCloud change: every
        // assignment in loadPrefsFromDefaults() fires a didSet → savePrefs(),
        // which would write the still-stale in-memory values back over the
        // freshly-pulled defaults before they're read — silently discarding the
        // synced config (and later pushing the stale values back to iCloud,
        // reverting the other device too).
        guard !initializing && !applyingRemote else { return }
        // Coalesced: a slider drag changes cfg on every tick, and writing ~18 defaults
        // plus an iCloud synchronize() per tick made the sliders lag. The write runs
        // once the values stop moving and always stores the CURRENT state.
        prefsSave?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.writePrefs() }
        prefsSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }
    private var prefsSave: DispatchWorkItem?
    private var resignSub: AnyCancellable?

    func flushPending() {
        if let work = prefsSave { work.cancel(); writePrefs() }
        if let work = devicesSave { work.cancel(); writeDevices() }
        if let work = groupsSave { work.cancel(); writeGroups() }
        if let work = rentsSave { work.cancel(); writeRents() }
    }

    private func writePrefs() {
        prefsSave = nil
        let d = defaults
        d.set(cfg.price, forKey: "prl.price"); d.set(cfg.nethashEH, forKey: "prl.neth"); d.set(cfg.perUnit, forKey: "prl.pu")
        d.set(cfg.elec, forKey: "prl.elec"); d.set(cfg.poolFee, forKey: "prl.fee"); d.set(cfg.fx, forKey: "prl.fx")
        d.set(cfg.diffGrowthMonthly, forKey: "prl.diffGrowth"); d.set(cfg.diffConst, forKey: "prl.diffConst")
        d.set(cfg.syncWPerTH, forKey: "prl.syncW")
        d.set(selfDilution, forKey: "prl.selfDilution")
        d.set(powerBudgetW, forKey: "prl.budget")
        d.set(powerBudgetEnabled, forKey: "prl.budgetEnabled")
        d.set(live, forKey: "prl.live"); d.set(rentEnabled, forKey: "prl.rentEnabled")
        d.set(rentCoversPower, forKey: "prl.rentCovers"); d.set(autoRefresh, forKey: "prl.auto")
        d.set(fxManual, forKey: "prl.fxManual")
        d.set(sortKey.rawValue, forKey: "prl.sort"); d.set(selected ?? "", forKey: "prl.selected")
        // Mirror user config to iCloud — but NOT the live market numbers
        // (price/neth/pu/diffConst), which each device refetches. push() no-ops
        // when a value is unchanged, so this is cheap even on every refresh.
        for key in ["prl.price", "prl.neth", "prl.pu", "prl.elec", "prl.fee", "prl.fx", "prl.diffGrowth", "prl.syncW",
                    "prl.selfDilution", "prl.budget", "prl.budgetEnabled", "prl.live", "prl.rentEnabled",
                    "prl.rentCovers", "prl.fxManual", "prl.auto", "prl.sort", "prl.selected"] {
            onChange(key)
        }
    }

    // MARK: - 本地货币（= 全局副货币；无副货币时回退 USD）
    // cfg.fx 的语义 = 1 USD → 本地货币。挖矿盈亏里的「本地货币」金额、租金录入都以此为基准。

    /// The display currency for the mining monitor — the user's global secondary
    /// currency, or nil (→ USD) when they chose "none".
    var localCurrency: FiatCurrency? { CurrencyManager.shared.secondary }
    var localSymbol: String { localCurrency?.symbol ?? "$" }
    var localCode: String { localCurrency?.code ?? "USD" }
    var localName: String { localCurrency?.localizedName ?? Loc("美元") }
    /// Live 1 USD → local rate (falls back to the stored fx, or 1 when no secondary).
    var liveFx: Double {
        guard let c = localCurrency else { return 1 }
        return CurrencyManager.shared.rate(c.code) ?? cfg.fx
    }
    /// In auto mode, pull cfg.fx to the live secondary rate (or 1 when no secondary).
    /// No-op while the user has pinned a manual rate. Call on appear / after a rate
    /// refresh / when the secondary currency changes.
    func syncFx() {
        guard !fxManual else { return }
        let target = (localCurrency == nil) ? 1 : liveFx
        if abs(cfg.fx - target) > 1e-9 { cfg.fx = target }
    }
    /// Replace the ¥ placeholder symbol in a localized string with the active
    /// local-currency symbol (used for copy that bakes in a currency symbol).
    func sym(_ s: String) -> String {
        localSymbol == "¥" ? s : s.replacingOccurrences(of: "¥", with: localSymbol)
    }

    /// 1 USD → the currency the rents are stored in. Falls back to the device's own
    /// fx when untagged (legacy / never-edited), so behavior is unchanged for the
    /// single-device case but a cross-region second device converts via the rent's
    /// OWN currency rather than its own (possibly different) secondary rate.
    private var rentFxRate: Double {
        let ccy = rentCurrency.isEmpty ? localCode : rentCurrency
        if ccy == "USD" { return 1 }
        return CurrencyManager.shared.rate(ccy) ?? savedRentFX ?? cfg.fx
    }

    func rent(for name: String) -> Double { rentByGPU[name] ?? gpu(name)?.rentDefault ?? 0 }
    func setRent(_ name: String, _ v: Double) { rentByGPU[name] = max(0, v) }
    // 云设备租金按「每小时」录入/展示（云算力通常按时计费）；内部仍以「日」为单位
    // 参与收益计算（日 = 时×24，可用h 会再按比例缩放），故无需迁移已存数据。
    func rentHour(for name: String) -> Double { rent(for: name) / 24 }
    func setRentHour(_ name: String, _ hourly: Double) { setRent(name, max(0, hourly) * 24) }
    func rentNetUSD(_ k: Calc) -> Double {
        let r = rent(for: k.g.name) / rentFxRate
        return k.netRev - r - (rentCoversPower ? 0 : k.power)
    }
    func beRentDayUSD(_ k: Calc) -> Double { k.netRev - (rentCoversPower ? 0 : k.power) }
    func ownNetUSD(_ g: GPU, perUnit pu: Double) -> Double {
        g.pearl * pu * cfg.price * (1 - cfg.poolFee) - g.watts / 1000.0 * 24.0 * cfg.elec
    }

    func calcs() -> [Calc] {
        var cs = GPUS.map { compute($0, cfg) }
        switch sortKey {
        case .ownNet:  cs.sort { $0.ownNet > $1.ownNet }
        case .rentNet: cs.sort { rentNetUSD($0) > rentNetUSD($1) }
        case .beRent:  cs.sort { beRentDayUSD($0) > beRentDayUSD($1) }
        case .pearl:   cs.sort { $0.g.pearl > $1.g.pearl }
        case .effic:   cs.sort { ($0.g.pearl / $0.g.watts) > ($1.g.pearl / $1.g.watts) }
        }
        return cs
    }

    // Economics inputs. A synced (pool) device keeps its real 24h hashrate for
    // revenue, but its watts/rent/hardware-cost come from the assigned chip,
    // scaled by a card-equivalent count = real hashrate ÷ that chip's hashrate.
    func devPearl(_ dv: Device) -> Double { dv.customPearl ?? (gpu(dv.gpu)?.pearl ?? 0) }
    /// Card-equivalent count for cost scaling (synced rig ÷ chosen chip).
    func devCards(_ dv: Device) -> Double {
        if dv.synced, let g = gpu(dv.gpu), g.pearl > 0 { return (dv.customPearl ?? 0) / g.pearl }
        return Double(dv.count)
    }
    /// Power draw of one unit of the device (W): the user's own figure when set, else the
    /// chip's estimate below. A synced rig the pool credits nothing for a day is off: 0 W.
    func devWatts(_ dv: Device) -> Double {
        if dv.synced, (dv.customPearl ?? 0) <= 0 { return 0 }
        if let w = dv.watts { return w }
        return defaultWatts(dv)
    }
    /// The chip-based estimate a power override replaces.
    func defaultWatts(_ dv: Device) -> Double {
        if dv.synced {
            // Power = the chip's rated draw × card-equivalent count, floored at one card.
            // A single mining GPU pulls ~its full TDP regardless of how little hashrate
            // the pool credits it (a 0.32× 4090 still draws ~450W, not 142W) — hence the
            // max(1.0, …) floor. But a multi-card rig / whole-address aggregate
            // (devCards ≫ 1, e.g. 2000 TH/s ≈ 8× a 4090) draws ALL its cards' power, so
            // we must still scale up: dropping devCards entirely under-counts power ~Nx,
            // inflating net profit and letting the cabinet power-budget bar read "safe"
            // while the real rig is far over. Rent / hardware-cost also scale by devCards.
            if let g = gpu(dv.gpu) { return max(1.0, devCards(dv)) * g.watts }
            return (dv.customPearl ?? 0) * cfg.syncWPerTH              // no chip → efficiency estimate
        }
        return gpu(dv.gpu)?.watts ?? 0
    }
    func devPrice(_ dv: Device) -> Double {
        if dv.synced { return gpu(dv.gpu).map { devCards(dv) * $0.price } ?? 0 }
        return gpu(dv.gpu)?.price ?? 0
    }
    /// Daily rent (¥) for the whole device-unit. A per-device override wins;
    /// otherwise fall back to the chip's rent (× card-equivalent for synced rigs).
    func devRent(_ dv: Device) -> Double {
        if let r = dv.rentDaily {
            let rate = dv.rentCurrency.flatMap { CurrencyManager.shared.rate($0) } ?? dv.rentFX ?? rentFxRate
            return r / max(0.0001, rate) * rentFxRate
        }
        return dv.synced ? devCards(dv) * rent(for: dv.gpu) : rent(for: dv.gpu)
    }

    /// Per unit of a device (× count for the whole entry), USD/day.
    struct DevEcon { var prl = 0.0, rev = 0.0, power = 0.0, rent = 0.0, hosting = 0.0, net = 0.0 }
    func deviceEcon(_ dv: Device, perUnit pu: Double) -> DevEcon {
        let duty = max(0, min(24, dv.hoursPerDay)) / 24.0
        let prl   = devPearl(dv) * pu * duty
        let rev   = prl * cfg.price * (1 - cfg.poolFee)
        if dv.rented {
            // 租用云设备：日租为全包价，不另计电费/功率，也不受分组电价 / 托管费影响。
            let r = devRent(dv) / rentFxRate * duty
            return DevEcon(prl: prl, rev: rev, power: 0, rent: r, net: rev - r)
        }
        let power = devWatts(dv) / 1000.0 * 24.0 * elecRate(dv) * duty
        // A per-card hosting fee is owed whether or not the card runs all day.
        var hosting = 0.0
        if let g = group(of: dv), g.fee == .perCard { hosting = groupFeeUSD(g) / 30 * hostedCards(dv) }
        return DevEcon(prl: prl, rev: rev, power: power, rent: 0, hosting: hosting, net: rev - power - hosting)
    }

    /// The whole fleet, every group's flat monthly fee included.
    func fleet() -> Fleet {
        tally(devices, perUnit: effPerUnit(myHashPearl: totalPearl), flatFees: groups)
    }
    /// One group's devices (nil = the ungrouped ones), at the whole fleet's per-unit yield.
    func fleet(group id: UUID?) -> Fleet {
        let flat = groups.filter { $0.id == id }
        return tally(devices(in: id), perUnit: effPerUnit(myHashPearl: totalPearl), flatFees: flat)
    }
    private var totalPearl: Double { devices.reduce(0) { $0 + devPearl($1) * Double($1.count) } }

    private func tally(_ devs: [Device], perUnit pu: Double, flatFees: [DeviceGroup]) -> Fleet {
        var fl = Fleet()
        for dv in devs {
            let n = Double(dv.count); let e = deviceEcon(dv, perUnit: pu)
            fl.devices += 1; fl.cards += dv.count
            fl.pearl += devPearl(dv) * n
            fl.prlDay += e.prl * n; fl.revDay += e.rev * n
            fl.powerDay += e.power * n; fl.rentDay += e.rent * n; fl.hostingDay += e.hosting * n
            fl.netDay += e.net * n
            if dv.rented { fl.rentedCards += dv.count }
            else { fl.ownCards += dv.count; fl.cost += devPrice(dv) * n; fl.watts += devWatts(dv) * n }
        }
        // A group's flat monthly fee, once, while it has a device here (an empty group set up
        // ahead of time isn't charged yet).
        let present = Set(devices.map(\.id))
        for g in flatFees where g.fee == .monthly && g.members.contains(where: present.contains) {
            let day = groupFeeUSD(g) / 30
            fl.hostingDay += day; fl.netDay -= day
        }
        return fl
    }

    // MARK: groups (sites)

    /// Device id → index into `groups`. A device listed by two groups (an edit from two
    /// places at once) counts in the first.
    private var groupOfDevice: [UUID: Int] = [:]
    private func rebuildGroupIndex() {
        var m: [UUID: Int] = [:]
        for (i, g) in groups.enumerated() { for id in g.members where m[id] == nil { m[id] = i } }
        groupOfDevice = m
    }
    func group(of dv: Device) -> DeviceGroup? { groupOfDevice[dv.id].map { groups[$0] } }
    /// Devices in a group (nil = ungrouped), in list order.
    func devices(in id: UUID?) -> [Device] {
        devices.filter { dv in groupOfDevice[dv.id].map { groups[$0].id } == id }
    }

    /// USD per kWh an owned device pays: its group's own price, nothing, or the 参数 page's 电价.
    func elecRate(_ dv: Device) -> Double {
        guard let g = group(of: dv) else { return cfg.elec }
        switch g.power {
        case .standard: return cfg.elec
        case .free:     return 0
        case .perKWh:   return g.kwhPrice / groupRate(g)
        }
    }
    /// The group's fee per month (or per card per month) in USD.
    func groupFeeUSD(_ g: DeviceGroup) -> Double { g.feeAmount / groupRate(g) }
    /// Cards a per-card fee is charged for: the count, or for a synced rig its card-equivalent
    /// on the chosen chip (at least one; one when no chip is set).
    func hostedCards(_ dv: Device) -> Double {
        dv.synced ? (gpu(dv.gpu) == nil ? 1 : max(1, devCards(dv))) : 1
    }
    /// 1 USD → the currency a group's amounts are in. The local currency uses this screen's
    /// own rate (cfg.fx, which may be pinned), so a figure typed here reads back unchanged.
    private func groupRate(_ g: DeviceGroup) -> Double {
        let code = g.currency ?? localCode
        if code == localCode { return max(0.0001, cfg.fx) }
        if code == "USD" { return 1 }
        return max(0.0001, CurrencyManager.shared.rate(code) ?? g.fx ?? cfg.fx)
    }
    /// A group's price per kWh / fee in this screen's local currency (display and editing).
    func groupKWhLocal(_ g: DeviceGroup) -> Double { g.kwhPrice / groupRate(g) * cfg.fx }
    func groupFeeLocal(_ g: DeviceGroup) -> Double { groupFeeUSD(g) * cfg.fx }
    /// Set one amount in the local currency. The other is re-expressed in it too, so the
    /// pair keeps one currency tag without changing what the other is worth.
    func setGroupAmounts(_ id: UUID, kwh: Double? = nil, fee: Double? = nil) {
        guard let i = groups.firstIndex(where: { $0.id == id }) else { return }
        var g = groups[i]
        let k = kwh ?? groupKWhLocal(g), f = fee ?? groupFeeLocal(g)
        g.kwhPrice = max(0, k.isFinite ? k : 0); g.feeAmount = max(0, f.isFinite ? f : 0)
        g.currency = localCode; g.fx = localCode == "USD" ? 1 : cfg.fx
        groups[i] = g
    }
    /// Owned watts of a group's devices against its budget.
    func groupWatts(_ id: UUID?) -> Double {
        devices(in: id).filter { !$0.rented }.reduce(0) { $0 + devWatts($1) * Double($1.count) }
    }

    @discardableResult
    func addGroup(name: String) -> DeviceGroup {
        let g = DeviceGroup(name: name, currency: localCode, fx: localCode == "USD" ? 1 : cfg.fx)
        groups.append(g)
        return g
    }
    /// Its devices stay, ungrouped.
    func deleteGroup(_ id: UUID) { groups.removeAll { $0.id == id } }
    /// Move devices into a group (nil = out of every group).
    func move(_ ids: Set<UUID>, to group: UUID?) {
        var gs = groups
        for i in gs.indices {
            gs[i].members.removeAll { ids.contains($0) }
            if gs[i].id == group {
                gs[i].members += devices.map(\.id).filter(ids.contains)
            }
        }
        groups = gs
    }
    /// A group's exact membership (the group editor's checklist).
    func setMembers(_ ids: Set<UUID>, of group: UUID) {
        var gs = groups
        for i in gs.indices {
            if gs[i].id == group {
                // Keep list order; ids of devices no longer here are dropped.
                gs[i].members = devices.map(\.id).filter(ids.contains)
            } else {
                gs[i].members.removeAll { ids.contains($0) }
            }
        }
        groups = gs
    }
    func removeDevice(_ id: UUID) {
        devices.removeAll { $0.id == id }
        if groups.contains(where: { $0.members.contains(id) }) {
            var gs = groups
            for i in gs.indices { gs[i].members.removeAll { $0 == id } }
            groups = gs
        }
    }

    /// After a pool sync: a worker seen for the first time joins the group its siblings on
    /// the same pool address are in (a new rig in the same data centre), and ids of devices
    /// that are gone are dropped from every group.
    func reconcileGroups(previous: [Device]) {
        guard !groups.isEmpty else { return }
        let known = Set(previous.map(\.id))
        let addressOf = { (d: Device) -> String? in
            guard let key = d.sourceKey, let cut = key.lastIndex(of: "|") else { return nil }
            return String(key[..<cut])
        }
        var siteOf: [String: UUID] = [:]   // pool|address → group of a device already there
        for dv in previous {
            if let a = addressOf(dv), siteOf[a] == nil, let g = group(of: dv) { siteOf[a] = g.id }
        }
        let present = Set(devices.map(\.id))
        var gs = groups
        for i in gs.indices { gs[i].members.removeAll { !present.contains($0) } }
        for dv in devices where dv.synced && !known.contains(dv.id) {
            if let a = addressOf(dv), let gid = siteOf[a], let i = gs.firstIndex(where: { $0.id == gid }) {
                gs[i].members.append(dv.id)
            }
        }
        if gs != groups { groups = gs }
    }

    #if DEBUG
    private func seedDemoFleet() {
        let a = Device(name: "Rack A-01", gpu: "RTX 5090", count: 8)
        let b = Device(name: "Rack A-02", gpu: "RTX 4090", count: 6)
        let c = Device(name: "Home rig", gpu: "RTX 5080", count: 2, hoursPerDay: 20)
        let d = Device(name: "Office", gpu: "RTX 4090", count: 1)
        let e = Device(name: "Cloud 4090", gpu: "RTX 4090", count: 4, rented: true)
        devices = [a, b, c, d, e]
        let code = localCode, fx = code == "USD" ? 1 : cfg.fx
        groups = [
            DeviceGroup(name: "Data centre", power: .perKWh, kwhPrice: 0.06 * fx, fee: .perCard, feeAmount: 4 * fx,
                        currency: code, fx: fx, budgetW: 9000, members: [a.id, b.id]),
            DeviceGroup(name: "Office", power: .free, currency: code, fx: fx, members: [d.id]),
        ]
    }
    #endif

    // MARK: sync devices from the pool watch cards

    @Published var syncing = false
    /// One-shot guard so the “要不要同步” prompt is offered at most once per launch.
    var didOfferSync = false
    /// How many pool watches the user set up in 我的监控 — the source for syncing.
    var poolWatchCount: Int { PoolStore.storedWatches().count }
    /// True once at least one device came from a pool sync (so we don't re-ask).
    var hasSyncedDevices: Bool { devices.contains { $0.synced } }
    /// Pull every pool watch's miners (workers) and turn them into synced devices,
    /// keyed by their 24h hashrate (1 Pearl = 1 TH/s). Replaces previously-synced
    /// devices; manual GPU devices are kept.
    func syncFromPools() {
        guard !syncing else { return }
        syncing = true
        poolGeneration += 1
        let generation = poolGeneration
        Task { [weak self] in
            guard let self else { return }
            // Lenient read: one watch this build can't decode (a newer pool) must not empty
            // the whole list — that used to make every synced device look orphaned.
            let watches = PoolStore.storedWatches()
            let previousSynced = self.devices.filter(\.synced)
            var previousByKey: [String: Device] = [:]
            for dev in previousSynced {
                if let key = dev.sourceKey, previousByKey[key] == nil {
                    previousByKey[key] = dev
                }
            }
            var previousByName: [String: Device] = [:]
            for dev in previousSynced where previousByName[dev.name] == nil {
                previousByName[dev.name] = dev
            }
            var synced: [Device] = []
            var syncedKeys = Set<String>()
            for w in watches where w.isEnabled && !w.pool.isDelisted {   // paused or delisted → no devices, no fetch
                // The watch's normalized identifier — a PRL address for the address pools,
                // the read-only page URL for F2Pool. Only used to KEY the synced devices, so
                // an F2Pool watch syncs its rigs like any other (gating on PRLAddress.isValid
                // here silently dropped every F2Pool rig from the device list).
                guard let address = normalizeWatchAddress(w.pool, w.address)?.lowercased() else { continue }
                guard let d = await fetchWatchData(w), d.error == nil else {
                    // nil = cancelled, or a real error → keep the previously-synced devices
                    // for this watch rather than dropping them.
                    Self.preservePreviousSyncedDevices(pool: w.pool, address: address,
                                                       previousByKey: previousByKey,
                                                       previousByName: previousByName,
                                                       syncedKeys: &syncedKeys,
                                                       synced: &synced)
                    continue
                }
                for rig in Self.syncRigs(pool: w.pool, address: address, data: d) {
                    // Same (pool, address, worker name) = one device. Skip a repeat so
                    // two identically-named workers can't both reuse the SAME previous
                    // device (→ duplicate Device.id → ForEach crash on the next refresh).
                    guard syncedKeys.insert(rig.key).inserted else { continue }
                    synced.append(Self.mergedSyncedDevice(name: rig.name, key: rig.key, pearl: rig.pearl,
                                                          previousByKey: previousByKey,
                                                          previousByName: previousByName))
                }
            }
            guard generation == self.poolGeneration else { return }
            let manual = self.devices.filter { !$0.synced }
            // Safety net: guarantee no two devices share an id before publishing — a
            // name collision across different addresses can still make mergedSyncedDevice
            // reuse one previous device twice, and a duplicate id crashes ForEach($devices).
            self.devices = Self.withUniqueIDs(manual + synced)
            self.reconcileGroups(previous: previousSynced)
            self.syncing = false
            self.hashrateRefreshedAt = Date()
            self.refreshActualIncome()
        }
    }

    private static func syncedDeviceKey(pool: PoolKind, address: String, worker: String?) -> String {
        [pool.rawValue, address.lowercased(), worker ?? "_address"].joined(separator: "|")
    }

    /// One rig as the pool reports it: its device key, default name and hashrate (Pearl).
    struct SyncRig: Equatable { let key: String; let name: String; let pearl: Double }
    /// A watch's rigs, each at its 24h average where the pool publishes one per rig (else its
    /// freshest figure); a pool without per-rig figures gives one rig for the address.
    /// `idle` keeps rigs the pool lists at 0 — the refresh's view; a sync leaves them out.
    static func syncRigs(pool: PoolKind, address: String, data d: WatchData, idle: Bool = false) -> [SyncRig] {
        let workers = d.workers.filter { idle || $0.hashrate > 0 }
        if !workers.isEmpty {
            return workers.map {
                SyncRig(key: syncedDeviceKey(pool: pool, address: address, worker: $0.name),
                        name: "\(pool.label)·\($0.name)", pearl: $0.hashrate / 1e12)
            }
        }
        guard idle || d.hr24hRaw > 0 else { return [] }   // (idle: no rigs listed at all)
        return [SyncRig(key: syncedDeviceKey(pool: pool, address: address, worker: nil),
                        name: "\(pool.label)·\(address.suffix(6))", pearl: d.hr24hRaw / 1e12)]
    }

    // MARK: keep synced devices' hashrate current

    private var hashrateRefreshedAt: Date?
    private var refreshingHashrates = false
    /// Re-read each synced device's 24h hashrate — what its earnings are computed from — from
    /// its pool, at most every 10 minutes, so the figures don't freeze at the day of the sync.
    /// Only rigs already in the list change: adding new ones and dropping gone ones is still
    /// 从矿池同步's. A rig the pool no longer lists, or a pool that fails, keeps its figure.
    func refreshSyncedHashrates(force: Bool = false) {
        guard hasSyncedDevices, !syncing, !refreshingHashrates else { return }
        if !force, let at = hashrateRefreshedAt, Date().timeIntervalSince(at) < 600 { return }
        let prefixes = Set(devices.compactMap { d in d.sourceKey.flatMap { k in k.lastIndex(of: "|").map { String(k[..<$0]) } } })
        let watches: [(PoolWatch, String)] = PoolStore.storedWatches().compactMap { w in
            guard w.isEnabled, !w.pool.isDelisted, let a = normalizeWatchAddress(w.pool, w.address)?.lowercased(),
                  prefixes.contains(w.pool.rawValue + "|" + a) else { return nil }
            return (w, a)
        }
        guard !watches.isEmpty else { return }
        refreshingHashrates = true
        let generation = poolGeneration
        Task { [weak self] in
            var read: [(PoolWatch, String, WatchData)] = []
            await withTaskGroup(of: (PoolWatch, String, WatchData?).self) { group in
                for (w, a) in watches { group.addTask { (w, a, await fetchWatchData(w)) } }
                for await (w, a, d) in group { if let d, d.error == nil, d.found { read.append((w, a, d)) } }
            }
            guard let self else { return }
            self.refreshingHashrates = false
            // A sync (or an account switch) since then owns the list now.
            guard generation == self.poolGeneration, !self.syncing else { return }
            self.hashrateRefreshedAt = Date()
            var rates: [String: Double] = [:]
            for (w, a, d) in read {
                for rig in Self.syncRigs(pool: w.pool, address: a, data: d, idle: true) where rates[rig.key] == nil {
                    rates[rig.key] = rig.pearl
                }
            }
            if let next = Self.withHashrates(self.devices, rates) { self.devices = next }
        }
    }
    /// `devs` with each synced device's hashrate replaced by its key's in `rates`; nil when
    /// nothing changes (so an unchanged refresh writes nothing and syncs nothing).
    static func withHashrates(_ devs: [Device], _ rates: [String: Double]) -> [Device]? {
        var changed = false
        let next = devs.map { d -> Device in
            guard d.synced, let key = d.sourceKey, let p = rates[key], p.isFinite, p >= 0,
                  abs(p - (d.customPearl ?? 0)) > 1e-9 else { return d }
            var d = d; d.customPearl = p; changed = true
            return d
        }
        return changed ? next : nil
    }

    private static func preservePreviousSyncedDevices(pool: PoolKind, address: String,
                                                      previousByKey: [String: Device],
                                                      previousByName: [String: Device],
                                                      syncedKeys: inout Set<String>,
                                                      synced: inout [Device]) {
        let prefix = [pool.rawValue, address.lowercased()].joined(separator: "|") + "|"
        for (key, device) in previousByKey where key.hasPrefix(prefix) && !syncedKeys.contains(key) {
            syncedKeys.insert(key)
            synced.append(device)
        }
        let legacyPrefix = pool.label + "·"
        for device in previousByName.values where device.sourceKey == nil && device.name.hasPrefix(legacyPrefix) {
            if !synced.contains(where: { $0.id == device.id || $0.name == device.name }) {
                synced.append(device)
            }
        }
    }

    private static func mergedSyncedDevice(name: String, key: String, pearl: Double,
                                           previousByKey: [String: Device],
                                           previousByName: [String: Device]) -> Device {
        if var existing = previousByKey[key] ?? previousByName[name] {
            existing.customPearl = pearl
            existing.sourceKey = key
            if existing.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                existing.name = name
            }
            return existing
        }
        return Device(name: name, gpu: "RTX 4090", count: 1, customPearl: pearl, sourceKey: key)
    }

    /// Return `devs` with every id guaranteed unique — reassigns a fresh UUID to any
    /// device whose id already appeared. The device-list `ForEach($devices)` is keyed
    /// by Device.id, and a duplicate id is a hard SwiftUI crash; this is the last line
    /// of defense so a pool that reports colliding worker names can never take the app down.
    private static func withUniqueIDs(_ devs: [Device]) -> [Device] {
        var seen = Set<UUID>()
        return devs.map { d in
            var d = d
            while !seen.insert(d.id).inserted { d.id = UUID() }
            return d
        }
    }

    // MARK: actual pool income (on-chain "以矿池为准") for 24h / 7d

    /// One mining address's on-chain income. nil figures = the lookup failed: shown as "—" and
    /// left out of the totals, never counted as a real 0 PRL.
    struct ActualIncome: Identifiable { let pool: String; let addr: String; let prl24h: Double?; let prl7d: Double?; var id: String { pool + addr } }
    @Published var actualIncome: [ActualIncome] = []
    /// Bumped per income refresh; a slower, older one can't overwrite a newer result.
    private var incomeGeneration = 0

    /// Same service, same self-transfer exclusion and same addresses as the 我的监控 cards'
    /// 链上到账 — the two screens now agree, and share each fetch when they refresh together.
    func refreshActualIncome(force: Bool = false) {
        incomeGeneration += 1
        let generation = incomeGeneration
        Task { [weak self] in
            var seen = Set<String>(); var items: [(pool: String, addr: String)] = []
            for w in PoolStore.storedWatches() where w.isEnabled && w.pool.isAddressBased {
                let a = PoolStore.cleanAddr(w.address).lowercased()
                guard PRLAddress.isValid(a, network: .mainnet), !seen.contains(a) else { continue }
                seen.insert(a); items.append((w.pool.label, a))
            }
            let recent = await ChainIncome.shared.recent(items.map(\.addr), force: force)
            guard let self, generation == self.incomeGeneration else { return }
            self.actualIncome = items.map {
                ActualIncome(pool: $0.pool, addr: $0.addr, prl24h: recent[$0.addr]?.h24, prl7d: recent[$0.addr]?.d7)
            }
        }
    }
    func effPerUnit(myHashPearl: Double) -> Double {
        guard selfDilution, myHashPearl > 0, cfg.nethashEH > 0 else { return cfg.perUnit }
        let netPearl = cfg.nethashEH * 1e6
        return cfg.perUnit * netPearl / (netPearl + myHashPearl)
    }

    /// Pull daily PEARL/USDT candles for the price-trend chart. Public k-line, no
    /// keys needed. Daily candles barely move intraday, so skip refetching within
    /// 5 min unless forced (the 60s auto-timer would otherwise hammer it).
    func loadPriceHistory(force: Bool = false) {
        if !force, !priceHistory.isEmpty, let t = lastPriceFetch, Date().timeIntervalSince(t) < 300 { return }
        let market = SafeTradeMarket.defaultValue   // the market setting is gone; always PEARL/USDT
        Task { [weak self] in
            guard let self else { return }
            if let cs = try? await self.stClient.kline(market: market, period: 1440, limit: 90), !cs.isEmpty {
                self.priceHistory = cs
                self.lastPriceFetch = Date()
            }
        }
    }

    /// Bumped per market refresh; only the newest one may write `cfg` (a slow older fetch
    /// finishing last used to overwrite fresher numbers).
    private var liveGeneration = 0

    /// `force` = the user asked (refresh button): bypass the on-chain cache and HTTP caching.
    /// The 60s auto-refresh passes false and lets both caches absorb a burst.
    func refresh(force: Bool = true) {
        refreshActualIncome(force: force)   // pool actual income is independent of the market fetch
        loadPriceHistory()      // price-trend candles (SafeTrade public k-line)
        guard live else { status = Loc("本地参数(手动)"); lastUpdate = nowHMS(); return }
        loading = true; status = Loc("联网中…")
        liveGeneration += 1
        let generation = liveGeneration
        let snap = cfg
        Task { [weak self] in
            let (c, ok, msg) = await fetchLive(snap, live: force)
            guard let self, generation == self.liveGeneration else { return }
            if ok {
                self.cfg.price = c.price; self.cfg.nethashEH = c.nethashEH; self.cfg.perUnit = c.perUnit; self.cfg.diffConst = c.diffConst
                self.cfg.diffNow = c.diffNow; self.cfg.diff24 = c.diff24; self.cfg.diff3 = c.diff3; self.cfg.diff7 = c.diff7
                self.cfg.diffGrowthMonthly = c.diffGrowthMonthly   // 难度月增长：按近7天趋势自动估算
                self.liveReady = true
            }
            self.status = ok ? msg : Loc("失败 · 沿用本地")
            self.lastUpdate = nowHMS(); self.loading = false
        }
    }
    /// The 60s auto-refresh itself is a `.task` on PRLMonitorView, keyed on this flag and the
    /// scene phase — so it runs only while the monitor tab is on screen and the app is in the
    /// foreground. (A Timer on this store kept polling from every other tab, and one left
    /// behind by a rebuilt view tree ticked on forever.)
    func setAuto(_ on: Bool) {
        // Idempotent: reloadPrefs() re-applies prefs on EVERY incoming iCloud change
        // (including unrelated keys) — only a real change is persisted.
        guard on != autoRefresh else { return }
        autoRefresh = on
        savePrefs()
    }
}

import SwiftUI
import Combine

struct TradeView: View {
    @StateObject private var store = SafeTradeStore()
    @ObservedObject private var upsell = UpsellPrompt.shared
    @EnvironmentObject private var contacts: ContactsStore
    @State private var openAlerts = false      // after buying Pro from the upsell, land on 价格提醒
    @Environment(\.horizontalSizeClass) private var hsc
    @Environment(\.scenePhase) private var scenePhase

    @State private var orderToCancel: STOrder?
    @State private var showingKeyGuide = TradeView.shotKeyGuide  // 如何获取 API 密钥
    @State private var showingKeySetup = false                  // the key fields (设置 → 交易) in a sheet
    @State private var pendingKeySetupExchange: TradeExchange?
    @State private var keySetupExchange: TradeExchange = TradeExchange.saved
    @State private var withdrawing: WithdrawCurrency? = TradeView.shotWithdraw
    @State private var depositing: WithdrawCurrency? = TradeView.shotDeposit
    @State private var sideColumnWidth: CGFloat = 20   // measured width of the 买/卖 column
    @State private var pageWidth: CGFloat?             // measured; nil before the first layout

    /// Which balance the withdraw / deposit sheet is for (`.sheet(item:)` needs Identifiable).
    struct WithdrawCurrency: Identifiable { let id: String }

    /// DEBUG-only: SHOT_WITHDRAW=pearl|usdt opens that withdraw sheet on launch (with
    /// SHOT_TAB=1) so a verification run can reach it without API keys.
    private static var shotWithdraw: WithdrawCurrency? {
        #if DEBUG
        if AppFeatures.tradeAccount, let c = ProcessInfo.processInfo.environment["SHOT_WITHDRAW"], [SafeTradeMarket.base, "usdt"].contains(c) {
            return WithdrawCurrency(id: c)
        }
        #endif
        return nil
    }

    /// DEBUG-only: SHOT_DEPOSIT=pearl|usdt opens that deposit sheet on launch (with
    /// SHOT_TAB=1). With SHOT_TRADE_DEMO it shows a demo address.
    private static var shotDeposit: WithdrawCurrency? {
        #if DEBUG
        if AppFeatures.tradeAccount, let c = ProcessInfo.processInfo.environment["SHOT_DEPOSIT"], [SafeTradeMarket.base, "usdt"].contains(c) {
            return WithdrawCurrency(id: c)
        }
        #endif
        return nil
    }

    /// DEBUG-only: the demo account (SHOT_TRADE_DEMO) hides 充值 / 提现, so the App
    /// Store captures stay as they are; SHOT_FUNDS_BUTTONS=1 (or SHOT_DEPOSIT) shows them.
    private static var shotFundsButtons: Bool {
        #if DEBUG
        let env = ProcessInfo.processInfo.environment
        return env["SHOT_FUNDS_BUTTONS"] == "1" || env["SHOT_DEPOSIT"] != nil
        #else
        return false
        #endif
    }

    /// DEBUG-only: SHOT_KEY_GUIDE=1 opens 如何获取 API 密钥 on launch (with SHOT_TAB=1).
    private static var shotKeyGuide: Bool {
        #if DEBUG
        return AppFeatures.tradeAccount && ProcessInfo.processInfo.environment["SHOT_KEY_GUIDE"] == "1"
        #else
        return false
        #endif
    }

    /// 现价 poll interval: every 5 s in front; every 30 s while visible but not
    /// frontmost (a Mac window behind another app); not at all in the background.
    private static func pollSeconds(_ phase: ScenePhase) -> Int? {
        switch phase {
        case .active: return 5
        case .inactive: return 30
        default: return nil
        }
    }

    private var usdt: STBalance? { store.balance("usdt") }
    private var pearl: STBalance? { store.balance(SafeTradeMarket.base) }
    /// Market beside the order form only when both get room: the order column is a fixed
    /// 360pt and the chart wants ~380pt. Decided by the measured width, not the size class
    /// — an iPhone Duo's open screen held upright is "regular" yet only ~670pt wide.
    private var wide: Bool {
        guard let w = pageWidth else { return hsc != .compact }
        return w >= 360 + Pearl.Space.lg + 380 + 2 * Pearl.Space.screen
    }

    /// A refresh the user asked for (pull-to-refresh or the toolbar button). Only these
    /// count toward the Pro upsell — automatic loads and iCloud-sync refreshes must not
    /// (see UpsellPrompt).
    private func manualRefresh() async {
        async let r: Void = store.refresh()
        async let m: Void = TradeMarketsStore.shared.refresh()
        await r; await m
        upsell.tradeRefreshed()
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                content
                    .padding(Pearl.Space.screen)
                    .frame(maxWidth: wide ? 1100 : 560)
                    .frame(maxWidth: .infinity)
                    // Natural height, top-aligned. The trade screen's content (market +
                    // order form + chart + open orders) is usually TALLER than the viewport,
                    // so it must NOT be clamped to viewport height: containerRelativeFrame /
                    // minHeight: geo.size.height force an exact height that compresses tall
                    // content and wrecks the layout (and also breaks pull-to-refresh).
            }
            .onGeometryChange(for: CGFloat.self, of: \.size.width) { pageWidth = $0 }
            // 下拉滚动即可收起数字键盘（decimalPad 没有回车键）。
            #if os(iOS)
            .scrollDismissesKeyboard(.interactively)
            #endif
            .pearlScreenBackground()
            .navigationTitle(AppFeatures.tradeAccount ? "\(Loc("交易")) · \(store.exchange.displayName)" : Loc("行情"))
            .navigationDestination(isPresented: $openAlerts) { AlertsView() }
            .sheet(item: $withdrawing) { WithdrawView(trade: store, currency: $0.id).environmentObject(contacts) }
            .sheet(item: $depositing) { DepositView(trade: store, currency: $0.id).environmentObject(contacts) }
            .sheet(isPresented: $showingKeyGuide, onDismiss: {
                if let target = pendingKeySetupExchange {
                    pendingKeySetupExchange = nil
                    if store.exchange != target { store.setExchange(target) }
                    keySetupExchange = target
                    showingKeySetup = true
                }
            }) {
                TradeKeyGuide(initialExchange: store.exchange) { target in
                    pendingKeySetupExchange = target
                    showingKeyGuide = false
                }
            }
            // The same page as 设置 → 交易, ordered with the active exchange first, so the
            // missing-key card or tutorial can open it directly. Closing it picks up whatever was saved.
            .sheet(isPresented: $showingKeySetup, onDismiss: { Task { await store.refresh() } }) {
                NavigationStack {
                    TradeSettingsView(preferred: keySetupExchange)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button(Loc("完成")) { showingKeySetup = false }
                            }
                            .noGlassBackground()
                        }
                }
                #if os(macOS)
                .frame(minWidth: 460, minHeight: 420)
                #endif
            }
            .sheet(isPresented: $upsell.showing, onDismiss: {
                if ProStore.shared.isPro { openAlerts = true }
            }) { ProUpsellSheet() }
            .toolbar {
                ToolbarItem {
                    Button { Task { await manualRefresh() } } label: {
                        if store.refreshing { ProgressView().controlSize(.small) }
                        else { Image(systemName: "arrow.clockwise") }
                    }
                    .disabled(store.refreshing)
                }
                .noGlassBackground()
            }
            .refreshable { await manualRefresh() }
            // The chart period may have synced in. (API keys sync through the iCloud
            // Keychain, which posts nothing here — refresh() re-reads them instead.)
            .onReceive(NotificationCenter.default.publisher(for: .cloudSyncDidUpdate)) { _ in
                store.adoptSyncedPeriod()
            }
            .onReceive(NotificationCenter.default.publisher(for: .tradeExchangeDidChange)) { _ in
                store.adoptSavedExchange()
            }
            // The blocking overlay: an order in flight, or a first load with nothing
            // on screen yet. Later refreshes run quietly (toolbar spinner).
            .processingOverlay(store.placing || (store.refreshing && store.balances.isEmpty && store.ticker == nil))
            // Catch up once on appearing / returning to the foreground, then keep 现价
            // fresh — only while the scene is visible. The catch-up waits for .active:
            // .inactive is the half-second on the way in (or out, where a refresh begun
            // would be suspended mid-flight).
            .task(id: scenePhase) {
                guard let seconds = Self.pollSeconds(scenePhase) else { return }
                if scenePhase == .active { await store.refreshIfStale() }
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(seconds))
                    if Task.isCancelled { break }
                    await store.refreshTickerOnly()
                    if scenePhase == .active { await store.refreshAccountIfOrdersOpen() }
                }
            }
            // One-time, order-triggered Pro offer: a limit order fills around the moment
            // PRL touches its price, which is exactly what a price alert reports.
            .alert(Loc("成交时通知你？"),
                   isPresented: Binding(get: { upsell.orderPrompt != nil },
                                        set: { if !$0 { upsell.orderPrompt = nil } }),
                   presenting: upsell.orderPrompt) { _ in
                Button(Loc("解锁高级版")) { upsell.openFromOrderPrompt() }
                Button(Loc("暂不"), role: .cancel) { upsell.orderPrompt = nil }
            } message: { p in
                Text(Loc("PRL 到达 %@ USDT 时给你推送通知，也就是这笔限价单大概率成交的时候。价格提醒是高级版功能。", p))
            }
            .alert(Loc("撤销订单"),
                   isPresented: Binding(get: { orderToCancel != nil },
                                        set: { if !$0 { orderToCancel = nil } }),
                   presenting: orderToCancel) { o in
                Button(Loc("确认撤单"), role: .destructive) {
                    Task { await store.cancelOrder(o) }
                    orderToCancel = nil
                }
                Button(Loc("取消"), role: .cancel) { orderToCancel = nil }
            } message: { o in
                Text(Loc("确认撤销此订单？%@ %@ PEARL @ %@",
                         o.side == "buy" ? Loc("买入") : Loc("卖出"),
                         o.origin_amount ?? "", o.displayPrice ?? "—"))
            }
        }
    }

    // MARK: layout

    private var exchangePicker: some View { TradeExchangeSwitch(store: store) }

    @ViewBuilder private var content: some View {
        if !AppFeatures.tradeAccount {
            marketOnly
        } else if wide {
            VStack(spacing: Pearl.Space.lg) {
                exchangePicker
                notices
                HStack(alignment: .top, spacing: Pearl.Space.lg) {
                    VStack(spacing: Pearl.Space.lg) {
                        balancesRow
                        MarketSection(store: store)
                        DepthSection(store: store)
                        PriceAlertPromoCard()
                        TradeVolumeShareSection(store: store)
                    }
                        .frame(maxWidth: .infinity)
                    VStack(spacing: Pearl.Space.lg) { orderSection; statusMessages; ordersList }
                        .frame(width: 360)
                }
            }
        } else {
            VStack(spacing: Pearl.Space.lg) {
                exchangePicker
                notices
                balancesRow
                MarketSection(store: store)
                DepthSection(store: store)
                orderSection
                statusMessages
                ordersList
                PriceAlertPromoCard()
                TradeVolumeShareSection(store: store)
            }
        }
    }

    /// A build without the exchange account (App Store, guideline 3.1.5(iii)): the
    /// public market only — price, K-line, depth, and global volume share. No keys, balances, orders or funds.
    @ViewBuilder private var marketOnly: some View {
        if wide {
            VStack(spacing: Pearl.Space.lg) {
                exchangePicker
                HStack(alignment: .top, spacing: Pearl.Space.lg) {
                    VStack(spacing: Pearl.Space.lg) {
                        MarketSection(store: store)
                        PriceAlertPromoCard()
                        TradeVolumeShareSection(store: store)
                    }
                    .frame(maxWidth: .infinity)
                    VStack(spacing: Pearl.Space.lg) { DepthSection(store: store); statusMessages }
                        .frame(width: 360)
                }
            }
        } else {
            VStack(spacing: Pearl.Space.lg) {
                exchangePicker
                MarketSection(store: store)
                DepthSection(store: store)
                PriceAlertPromoCard()
                TradeVolumeShareSection(store: store)
                statusMessages
            }
        }
    }

    // MARK: pieces

    /// Why the account can't be used right now: no keys, or the key refused for this IP.
    @ViewBuilder private var notices: some View {
        if !store.hasCredentials { credWarning }
        if let issue = store.ipIssue { UntrustedIPCard(issue: issue, exchange: store.exchange) }
    }

    /// No keys yet: the button opens the key fields themselves, so nothing has to
    /// say where they live; the guide is the way to get a key in the first place.
    private var credWarning: some View {
        HStack(spacing: Pearl.Space.md) {
            PearlIconBadge(systemImage: "exclamationmark.triangle.fill", gradient: Pearl.sunrise, size: 40)
            VStack(alignment: .leading, spacing: Pearl.Space.xxs) {
                Text(store.exchange == .gate ? Loc("未配置 Gate API 密钥") : Loc("未配置 SafeTrade API 密钥"))
                    .font(.subheadline.weight(.semibold)).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                Button(Loc("如何获取 API 密钥")) { showingKeyGuide = true }
                    .buttonStyle(.borderless).font(.caption.weight(.semibold)).tint(Pearl.accent)
            }
            Spacer(minLength: Pearl.Space.sm)
            Button(Loc("添加")) {
                keySetupExchange = store.exchange
                showingKeySetup = true
            }
                .buttonStyle(.borderedProminent).tint(Pearl.plate)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .pearlCard(padding: Pearl.Space.md, radius: Pearl.Radius.md)
    }

    /// The order form, or — while an order's outcome is unknown — the form plus the
    /// banner that explains why its button is locked.
    @ViewBuilder private var orderSection: some View {
        if store.unverifiedOrder != nil {
            UnverifiedBanner(text: Loc("上一笔订单的结果还没确认，核对清楚前暂停下单。"),
                             checking: store.verifyingOrder,
                             recheck: { Task { await store.verifyUnverifiedOrder() } },
                             dismiss: { store.dismissUnverifiedOrder() })
        }
        OrderFormView(store: store)
    }

    /// Both exchange balances in ONE card, side by side — two half-empty cards with
    /// a coloured dot each read as filler; one quiet row reads as a ledger line.
    private var balancesRow: some View {
        let canMoveFunds = (store.hasCredentials && !SafeTradeStore.shotDemo) || Self.shotFundsButtons
        // Both columns reserve the locked line or neither, so they line up.
        let footer = (usdt?.lockedValue ?? 0) > 0 || (pearl?.lockedValue ?? 0) > 0
        // "余额" once, as the card's title; each column is then just the coin.
        return VStack(alignment: .leading, spacing: Pearl.Space.sm) {
            HStack {
                Text(Loc("余额")).font(.caption).foregroundStyle(.secondary)
                Spacer()
                // A failed refresh keeps the last balances — say they may be old.
                if store.accountStale && !store.balances.isEmpty {
                    Label(Loc("刷新失败，显示的是上次的数据"), systemImage: "clock.arrow.circlepath")
                        .font(.caption2).foregroundStyle(.orange)
                }
            }
            HStack(alignment: .top, spacing: 0) {
                balanceColumn("USDT", id: "usdt", usdt, funds: canMoveFunds, footer: footer)
                Divider().padding(.horizontal, Pearl.Space.lg)
                balanceColumn(SafeTradeMarket.baseTicker, id: SafeTradeMarket.base, pearl, funds: canMoveFunds, footer: footer)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .pearlCard(padding: Pearl.Space.md, radius: Pearl.Radius.md)
    }

    private var statusMessages: some View {
        TradeStatusLines(notice: store.lastOrder, errors: [store.error, store.accountError])
    }

    /// Every open (cancellable) order pinned to the top — they're the actionable ones
    /// — then recent finished ones up to 10 rows in all. Each group keeps the API's
    /// own recency order.
    private var displayOrders: [STOrder] {
        let open = store.orders.filter { $0.isOpen }
        let rest = store.orders.filter { !$0.isOpen }
        return open + rest.prefix(max(0, 10 - open.count))
    }

    @ViewBuilder private var ordersList: some View {
        if !store.orders.isEmpty {
            let rows = displayOrders
            VStack(alignment: .leading, spacing: Pearl.Space.sm) {
                HStack {
                    Text(Loc("我的订单")).font(.headline)
                    Spacer()
                    let open = store.orders.filter(\.isOpen).count
                    if open > 0 {
                        Text(Loc("%@ 笔挂单", "\(open)")).font(.caption).foregroundStyle(.secondary)
                    }
                }
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(rows, id: \.id) { o in
                        HStack(spacing: Pearl.Space.sm) {
                            sideWord(o)
                            orderSummary(o)
                            // Fixed-width state column so the dates line up down the list.
                            orderTrailing(o).frame(minWidth: 44, alignment: .trailing)
                        }
                        .padding(.vertical, Pearl.Space.xs + 2)
                        if o.id != rows.last?.id {
                            Divider().padding(.leading, sideColumnWidth + Pearl.Space.sm)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .pearlCard()
        }
    }

    /// Side as a small coloured word, not a pill — the pills stacked down the list were
    /// the loudest thing on the page. Both localized words sit hidden underneath so every
    /// row's column is as wide as the wider one: a fixed 20pt fit 买/卖 but clipped
    /// "Sell" (21.7pt at iOS caption) and "Продать" (52pt). The width feeds the divider inset.
    private func sideWord(_ o: STOrder) -> some View {
        ZStack(alignment: .leading) {
            Text(Loc("买")).hidden()
            Text(Loc("卖")).hidden()
            Text(o.side == "buy" ? Loc("买") : Loc("卖"))
                .foregroundStyle(o.side == "buy" ? Color.green : Color.red)
        }
        .font(.caption.weight(.semibold))
        .frame(minWidth: 20, alignment: .leading)
        .fixedSize()
        .onGeometryChange(for: CGFloat.self, of: \.size.width) { sideColumnWidth = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(o.side == "buy" ? Loc("买入") : Loc("卖出"))
    }

    /// Amount @ price with the order's date beneath — always two lines, so every row
    /// in the list has the same shape (a per-row "fit on one line if you can" made
    /// neighbouring rows alternate between one and two lines and read as a mess).
    @ViewBuilder private func orderSummary(_ o: STOrder) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(Loc("%@ PEARL @ %@", o.origin_amount ?? "", o.displayPrice ?? "—"))
                .font(.callout.monospacedDigit())
            if let at = o.placedAt {
                // Text(date, format:) follows the app's chosen language (environment
                // locale); Date.formatted() follows the SYSTEM locale, which is how an
                // English UI was showing "晚上8:00".
                Text(at, format: .dateTime.month(.defaultDigits).day().hour().minute())
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Trailing accessory for an order row: a spinner while this order is being
    /// canceled, a 撤单 button for open orders, or the plain state for terminal ones.
    @ViewBuilder private func orderTrailing(_ o: STOrder) -> some View {
        if store.cancelingOrderID == o.id {
            ProgressView().controlSize(.small)
        } else if o.isOpen {
            Button { orderToCancel = o } label: {
                Text(Loc("撤单")).font(.caption.weight(.semibold))
            }
            .buttonStyle(.borderless)
            .tint(.red)
            .disabled(store.cancelingOrderID != nil)
        } else {
            Text(stateLabel(o.state)).font(.caption).foregroundStyle(.secondary)
        }
    }

    /// The exchange's order state as a word, not its API token ("done" → 已成交).
    private func stateLabel(_ state: String?) -> String {
        switch state?.lowercased() {
        case "done":   return Loc("已成交")
        case "cancel": return Loc("已撤销")
        case "reject": return Loc("已拒绝")
        case "wait", "pending": return Loc("挂单中")
        default: return state ?? ""
        }
    }

    /// One balance. With keys set, the whole column is a menu: tap it for 充值 / 提现
    /// (the card stays a quiet ledger line instead of carrying four buttons).
    @ViewBuilder private func balanceColumn(_ name: String, id: String, _ b: STBalance?, funds: Bool, footer: Bool) -> some View {
        if funds {
            Menu {
                Button { depositing = WithdrawCurrency(id: id) } label: {
                    Label(Loc("充值"), systemImage: "arrow.down.circle")
                }
                Button { withdrawing = WithdrawCurrency(id: id) } label: {
                    Label(Loc("提现"), systemImage: "arrow.up.circle")
                }
            } label: {
                balanceFigures(name, b, footer: footer, tappable: true)
                    .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
        } else {
            balanceFigures(name, b, footer: footer, tappable: false)
        }
    }

    private func balanceFigures(_ name: String, _ b: STBalance?, footer: Bool, tappable: Bool) -> some View {
        let locked = b?.lockedValue ?? 0
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                CoinBadge(symbol: name)
                Text(verbatim: name).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    .lineLimit(1)
                // The hint that the balance opens 充值 / 提现.
                if tappable {
                    Image(systemName: "chevron.down").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                }
            }
            Text(b.map { String(format: "%.4f", $0.balanceValue) } ?? "—")
                .font(.system(.title3, design: .rounded).weight(.semibold).monospacedDigit())
                .foregroundStyle(.primary)
                .opacity(store.balancesAreCached ? 0.55 : 1)   // last session's, until refreshed
                .lineLimit(1).minimumScaleFactor(0.6)
            // Locked amount on its own line, reserved in both columns when either has
            // one, so they line up.
            if footer {
                Text(Loc("锁定 %@", String(format: "%.4f", locked)))
                    .font(.caption2).foregroundStyle(.secondary)
                    .lineLimit(1).minimumScaleFactor(0.8)
                    .opacity(locked > 0 ? 1 : 0)
                    .accessibilityHidden(locked <= 0)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

}

extension SafeTradeStore {
    /// The last price of `ex` — the active exchange's is the one the market card shows.
    func lastPrice(_ ex: TradeExchange) -> Double? {
        (ex == exchange ? ticker : quotes[ex])?.last.flatMap(Double.init)
    }

    /// How far `ex` trades from the active exchange, in percent of the active price.
    func priceGap(_ ex: TradeExchange) -> Double? {
        guard ex != exchange else { return nil }
        return Self.gapPercent(lastPrice(ex), from: lastPrice(exchange))
    }

    nonisolated static func gapPercent(_ price: Double?, from base: Double?) -> Double? {
        guard let price, let base, base > 0, price > 0 else { return nil }
        return (price - base) / base * 100
    }
}

/// The exchange switch, each side with its exchange's last price: SafeTrade and Gate
/// often trade several percent apart, so the other price — and how far it is from the
/// picked one — stays in view.
struct TradeExchangeSwitch: View {
    @ObservedObject var store: SafeTradeStore
    @Namespace private var thumb
    @Environment(\.colorScheme) private var scheme

    /// Higher than the picked exchange in the chart's green, lower in its red; a gap
    /// that rounds to 0.0% stays grey.
    private func gapColor(_ gap: Double) -> Color {
        abs(gap) < 0.05 ? .secondary : CandleChart.directionColor(up: gap > 0, scheme: scheme)
    }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(TradeExchange.allCases) { segment($0) }
        }
        .padding(2)
        .background(Color.secondary.opacity(0.12),
                    in: RoundedRectangle(cornerRadius: Pearl.Radius.xs, style: .continuous))
        .animation(.snappy(duration: 0.25), value: store.exchange)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Loc("交易所"))
        .accessibilityIdentifier("trade-exchange-picker")
    }

    private func segment(_ ex: TradeExchange) -> some View {
        let selected = ex == store.exchange
        // The pair is quoted in USDT; written as dollars, as price apps do.
        let price = store.lastPrice(ex).map { "$" + String(format: "%.4f", $0) }
        let gap = store.priceGap(ex)
        let gapWords = gap.map { g in
            let pct = String(format: "%.1f%%", abs(g))
            return g < 0 ? Loc("比 %@ 低 %@", store.exchange.displayName, pct)
                         : Loc("比 %@ 高 %@", store.exchange.displayName, pct)
        }
        return Button { store.setExchange(ex) } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: ex.displayName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(selected ? .primary : .secondary)
                HStack(alignment: .firstTextBaseline, spacing: Pearl.Space.xxs + 2) {
                    Text(verbatim: price ?? "—")
                        .font(.system(.callout, design: .rounded).weight(.semibold).monospacedDigit())
                        .foregroundStyle(selected ? .primary : .secondary)
                        .contentTransition(.numericText())
                    if let gap {
                        Text(verbatim: String(format: "%+.1f%%", gap))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(gapColor(gap))
                    }
                }
                .lineLimit(1).minimumScaleFactor(0.7)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Pearl.Space.sm)
            .padding(.vertical, Pearl.Space.xs - 2)
            .background {
                if selected {
                    let shape = RoundedRectangle(cornerRadius: Pearl.Radius.xs - 2, style: .continuous)
                    shape.fill(Pearl.surface)
                        .overlay(shape.strokeBorder(Pearl.surfaceEdge, lineWidth: 0.5))
                        .shadow(color: .black.opacity(0.08), radius: 2, x: 0, y: 1)
                        .matchedGeometryEffect(id: "thumb", in: thumb)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(gapWords ?? "")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([ex.displayName, price, gapWords].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("trade-exchange-\(ex.rawValue)")
    }
}

/// Small coin mark shown before a balance label: USDT as a Tether-green disc
/// with ₮; PRL as the widgets' pearl symbol (custom SF Symbol "pearl", shared
/// with the lock-screen widget) in the brand gradient. Vector, so it stays crisp
/// at caption size and follows Dynamic Type.
struct CoinBadge: View {
    let symbol: String
    @ScaledMetric(relativeTo: .caption) private var size: CGFloat = 15

    var body: some View {
        Group {
            if symbol.uppercased() == "USDT" {
                ZStack {
                    Circle().fill(Color(red: 0.149, green: 0.631, blue: 0.482))   // #26A17B
                    Text(verbatim: "₮")
                        .font(.system(size: size * 0.62, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                }
            } else {
                Image("pearl")
                    .resizable().scaledToFit()
                    .foregroundStyle(Pearl.brand)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

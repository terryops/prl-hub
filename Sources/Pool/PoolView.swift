import SwiftUI
import Combine
import UniformTypeIdentifiers

/// Mining monitor: per-miner watches you add (AlphaPool / Lucky Pool, by address),
/// plus pool-level overview + an efficiency comparison across all pools.
struct PoolView: View {
    @StateObject private var store = PoolStore()
    @EnvironmentObject private var wallet: WalletStore
    @Environment(\.scenePhase) private var scenePhase

    /// The add / edit sheet, and what it opens with; nil = closed.
    @State private var draft: WatchDraft?
    @State private var draggingWatch: PoolWatch?
    @ObservedObject private var offlineAlerts = OfflineAlertStore.shared
    /// The 掉线提醒 pointer above the cards was opened or closed: it never comes back.
    @AppStorage("pool.alertHintDismissed") private var alertHintDismissed = false
    @State private var showingOfflineAlerts = false
    /// 卡片 (a full card per monitor) or 一览 (a row per monitor under a summary).
    @AppStorage(MonitorLayout.key) private var layout: MonitorLayout = .cards
    /// The monitor opened from 一览, shown as its full card; nil = none.
    @State private var openWatch: UUID?
    /// The 网页版 card above the cards was opened or closed: it never comes back.
    @AppStorage(WebVersion.hintDismissedKey) private var webHintDismissed = false
    @State private var showingWebVersion = false
    /// The 掉线提醒 card was up at some point this session: the 网页版 card waits for a later
    /// launch rather than taking its place the moment it's closed.
    @State private var alertHintSeen = false

    /// Point at 掉线提醒 while the user has monitors and hasn't found it yet — until the
    /// card is opened or closed, or an alert is switched on (here or on another device).
    private var showsAlertHint: Bool {
        #if DEBUG
        // App Store captures seed their monitor with SHOT_WATCH_ADDR: keep those as they are.
        if ProcessInfo.processInfo.environment["SHOT_WATCH_ADDR"] != nil { return false }
        #endif
        return !alertHintDismissed && !offlineAlerts.hasAnyAlert && !store.watches.isEmpty
    }

    /// Say the web version exists — on iPhone / iPad (a Mac is the computer already), to
    /// someone with monitors to look at, one hint card at a time.
    private var showsWebHint: Bool {
        #if os(iOS)
        #if DEBUG
        if ProcessInfo.processInfo.environment["SHOT_WATCH_ADDR"] != nil { return false }
        #endif
        return !webHintDismissed && !store.watches.isEmpty && !showsAlertHint && !alertHintSeen
        #else
        return false
        #endif
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Pearl.Space.lg) {
                    if store.watches.isEmpty {
                        PearlEmptyState(systemImage: "square.stack.3d.up",
                                        title: Loc("添加挖矿监控")) {
                            VStack(spacing: Pearl.Space.md) {
                                Button { draft = WatchDraft() } label: {
                                    Label(Loc("添加"), systemImage: "plus")
                                }
                                .buttonStyle(.borderedProminent).tint(Pearl.plate)
                                .controlSize(.large)
                                // Says plainly what this screen is: a reader of pool APIs. The
                                // device does no mining of any kind (App Store 3.1.5(ii)).
                                Text(Loc("Pearl Hub 本身不挖矿，仅读取矿池公开数据。"))
                                    .font(.caption).foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    } else {
                        // No section title: the navigation title already says 我的监控.
                        HStack(spacing: Pearl.Space.sm) {
                            MonitorLayoutPicker(layout: $layout)
                            Spacer(minLength: 0)
                            Button { draft = WatchDraft() } label: {
                                Label(Loc("添加"), systemImage: "plus")
                            }.font(.callout)
                        }
                        if showsAlertHint {
                            OfflineAlertHintCard(onOpen: { alertHintDismissed = true; showingOfflineAlerts = true },
                                                 onDismiss: { alertHintDismissed = true })
                        } else if showsWebHint {
                            WebVersionHintCard(onOpen: { webHintDismissed = true; showingWebVersion = true },
                                               onDismiss: { webHintDismissed = true })
                        }
                        // Cards: at most 2 per row, laid out by hand (an HStack per row)
                        // rather than LazyVGrid — a grid sizes each cell to its own
                        // content and never stretches a short cell up to the row height,
                        // so two cards with different miner counts couldn't bottom-align
                        // their 链上到账 footers. HStack(alignment:.top) proposes the
                        // row's tallest height to both cards, so each card
                        // (maxHeight:.infinity) fills it and pins its footer to the
                        // bottom. ViewThatFits picks the 2-up form (each card ≥440pt, so
                        // two need ≥902pt) and falls back to 1-up when too narrow (iPhone).
                        if layout == .compact {
                            WatchCompactList(store: store, dragging: $draggingWatch,
                                             onOpen: { openWatch = $0.id }, onEdit: beginEdit)
                        } else {
                            ViewThatFits(in: .horizontal) {
                                cardColumns(2)
                                cardColumns(1)
                            }
                        }
                    }

                }
                .animation(.snappy, value: store.watches)
                .animation(.snappy, value: store.loading)
                .animation(.snappy, value: showsAlertHint)
                .animation(.snappy, value: showsWebHint)
                .animation(.snappy, value: layout)
                .padding(Pearl.Space.screen).frame(maxWidth: 1200).frame(maxWidth: .infinity)
            }
            // A drop anywhere in the scroll area — not just onto a card (that's the card's own
            // DropDelegate) — ends the drag and persists the order immediately. This is the
            // fast path only: PoolStore.moveWatch also debounce-commits, so an order still
            // survives a drag the system cancels without calling anyone back.
            .onDrop(of: [.text], isTargeted: nil) { _ in
                let reordered = draggingWatch != nil
                draggingWatch = nil
                if reordered { store.commitWatchOrder() }
                return reordered
            }
            .pearlScreenBackground()
            .navigationTitle(Loc("我的监控"))
            .toolbar { PoolRefreshButton(store: store) }
            .refreshable { await store.refresh(force: true) }
            // The good moment for the 评分提醒: the user's own rigs just reported in, so the
            // app has visibly done its job. Every other gate (launches, days installed, once
            // per version) lives in ReviewPrompt.
            .reviewPrompt(whenSucceeded: store.watches.contains {
                store.watchData[$0.id]?.found == true
            })
            .navigationDestination(isPresented: $showingOfflineAlerts) { OfflineAlertsView() }
            .onChange(of: showsAlertHint, initial: true) { _, shown in if shown { alertHintSeen = true } }
            .sheet(isPresented: $showingWebVersion) {
                NavigationStack {
                    WebVersionView()
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) { Button(Loc("完成")) { showingWebVersion = false } }
                                .noGlassBackground()
                        }
                }
            }
            .navigationDestination(item: $openWatch) { id in
                WatchDetailView(store: store, id: id, onEdit: beginEdit,
                                onDelete: { openWatch = nil; store.removeWatch($0.id) })
            }
        }
        // The modifiers below sit on the stack, not on the list: a monitor opened from 一览
        // is pushed over the list, and the list's own modifiers stop with it (its .task is
        // cancelled on disappear) — the opened card would stop refreshing, and 编辑监控 in
        // its menu would have no sheet to open.
        //
        // Auto-refresh while the tab is on screen: load immediately, then every 60s.
        // SwiftUI cancels this .task when the view disappears (another tab), which both
        // ends the loop and cancels an in-flight fetch (fetchWatchData returns nil on
        // cancellation, so cards keep their last state). Keyed on the background state so
        // the loop also stops while the app is backgrounded / the Mac window minimized,
        // and restarts — with a fresh load — when it comes back.
        .task(id: scenePhase == .background) {
            guard scenePhase != .background else { return }
            while !Task.isCancelled {
                await store.refresh()
                try? await Task.sleep(for: .seconds(60))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .cloudSyncDidUpdate)) { _ in
            store.reloadWatches()   // a watch was added/removed on another device
        }
        // The opened monitor was deleted (here, or on another device): back to the list.
        .onChange(of: store.watches) { _, watches in
            if let id = openWatch, !watches.contains(where: { $0.id == id }) { openWatch = nil }
        }
        .sheet(item: $draft) { WatchSheet(store: store, draft: $0, walletAddress: wallet.address) }
    }

    /// Lay the monitor cards out in `cols` equal-width columns. Each row is a
    /// CardRow that equalizes its own cards' heights so their 链上到账 footers line
    /// up — row-scoped, so a lone trailing card isn't stretched to match other rows.
    @ViewBuilder private func cardColumns(_ cols: Int) -> some View {
        let rows = stride(from: 0, to: store.watches.count, by: cols).map {
            Array(store.watches[$0 ..< min($0 + cols, store.watches.count)])
        }
        VStack(spacing: Pearl.Space.lg) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                CardRow(watches: row, cols: cols, store: store, dragging: $draggingWatch, onEdit: beginEdit)
            }
        }
    }

    /// Open the sheet in edit mode, pre-filled with this watch's pool/address/alias.
    private func beginEdit(_ w: PoolWatch) {
        draft = WatchDraft(editingID: w.id, pool: w.pool, address: w.address, alias: w.alias ?? "")
    }
}

// MARK: add / edit sheet

/// What the add / edit sheet opens with — a new one per presentation.
private struct WatchDraft: Identifiable {
    let id = UUID()
    /// nil = the sheet is adding a new watch; non-nil = editing this watch in place.
    var editingID: UUID?
    var pool: PoolKind = .alphaPool
    var address = ""
    var alias = ""
}

/// Add a watch, or edit one in place. The fields are this view's OWN state. As PoolView's
/// state, read only inside its `.sheet` content, a change to them re-rendered nothing: 编辑监控
/// opened as 添加监控 with 添加 greyed out, and stayed that way while only the alias was edited.
private struct WatchSheet: View {
    let store: PoolStore
    let walletAddress: String?
    private let editingID: UUID?
    @State private var newPool: PoolKind
    @State private var newAddr: String
    @State private var newAlias: String
    @Environment(\.dismiss) private var dismiss

    init(store: PoolStore, draft: WatchDraft, walletAddress: String?) {
        self.store = store
        self.walletAddress = walletAddress
        editingID = draft.editingID
        // A delisted pool's watch, edited, has to move to a pool that is still read.
        _newPool = State(initialValue: draft.pool.isDelisted ? PoolKind.offered[0] : draft.pool)
        _newAddr = State(initialValue: draft.address)
        _newAlias = State(initialValue: draft.alias)
    }

    /// F2Pool is the one pool a user can't just paste an address into — the link has to be
    /// generated, and generated with the right coin + permissions, so the sheet walks them
    /// through it rather than leaving a dead end. Permission "收益数据（不含付款信息）" hides the
    /// payout table we sum for 累计已付, hence the ⓘ on that step.
    @ViewBuilder
    private var readOnlyPageGuide: some View {
        Section(Loc("如何获取只读页链接")) {
            VStack(alignment: .leading, spacing: 8) {
                guideStep(1, Loc("登录 f2pool 网站，点右上角头像 →「账户设置」。"))
                guideStep(2, Loc("左侧选「只读页面」，点「生成」。"))
                guideStep(3, Loc("币种勾选 PRL；权限勾选「算力与矿机列表」和「收益数据（含付款信息）」。"),
                          info: Loc("权限若只给「不含付款信息」，其余都能看，但「累计已付」会显示 0。"))
            }
            .padding(.vertical, 2)
            if let u = URL(string: "https://f2pool.zendesk.com/hc/en-us/articles/360058722231") {
                Link(Loc("查看 F2Pool 官方图文教程"), destination: u).font(.caption)
            }
        }
    }

    private func guideStep(_ n: Int, _ text: String, info: String? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(n)")
                .font(.caption2.monospacedDigit().bold())
                .foregroundStyle(Pearl.onAccent)
                .frame(width: 16, height: 16)
                .background(Circle().fill(Pearl.plate))
            Text(text).font(.subheadline).fixedSize(horizontal: false, vertical: true)
            if let info { PearlInfoTip(info) }
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                // No section title: the picker's own label already says 矿池.
                Section {
                    // .menu rather than .segmented — with 4+ pools the long names
                    // overflow a segmented control on iPhone.
                    Picker(Loc("矿池"), selection: $newPool) {
                        ForEach(PoolKind.offered) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.menu)
                }
                Section {
                    // Explicit row label + prompt: in a macOS grouped Form the
                    // TextField TITLE renders as the leading label, so a
                    // placeholder-as-title reads as row content with no visible
                    // input — keep the two roles separate.
                    TextField(newPool.isAddressBased ? Loc("地址") : Loc("链接"), text: $newAddr,
                              prompt: Text(verbatim: newPool.isAddressBased
                                           ? "prl1…" : "https://www.f2pool.com/mining-user/…"))
                        .font(.body.monospaced())
                        #if os(macOS)
                        .textFieldStyle(.roundedBorder)   // visible box so the input is obvious
                        #endif
                        #if os(iOS)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        #endif
                    // Say WHY 添加 is greyed out. A silently-disabled confirm button is a dead
                    // end: the user sees their link sitting in the field and nothing to press.
                    if !newAddr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       normalizeWatchAddress(newPool, newAddr) == nil {
                        Label(newPool.isAddressBased
                              ? Loc("地址格式不正确")
                              : Loc("没认出只读页链接，请粘贴 F2Pool 生成的完整链接。"),
                              systemImage: "exclamationmark.triangle.fill")
                            .font(.caption).foregroundStyle(.red)
                    }
                    if newPool.isAddressBased, let w = walletAddress {
                        Button(Loc("用我的钱包地址")) { newAddr = w }.font(.caption)
                    }
                    Button(Loc("粘贴")) {
                        #if os(iOS)
                        if let s = UIPasteboard.general.string { newAddr = s }
                        #else
                        if let s = NSPasteboard.general.string(forType: .string) { newAddr = s }
                        #endif
                    }.font(.caption)
                } header: {
                    HStack(spacing: 4) {
                        Text(newPool.isAddressBased ? Loc("挖矿地址") : Loc("只读页链接"))
                        if !newPool.isAddressBased {
                            PearlInfoTip(Loc("链接是只读的，不能动用资金，且可随时在 F2Pool 撤销。"))
                        }
                    }
                }
                if !newPool.isAddressBased { readOnlyPageGuide }
                // Alias LAST and de-emphasized — it's the only optional field.
                // The prompt shows the current pool's name to make the fallback
                // obvious: leave it empty and the card is titled after the pool.
                Section(Loc("别名（可选）")) {
                    TextField(Loc("别名"), text: $newAlias, prompt: Text(newPool.label))
                        #if os(macOS)
                        .textFieldStyle(.roundedBorder)
                        #endif
                        #if os(iOS)
                        .autocorrectionDisabled()
                        #endif
                }
            }
            .formStyle(.grouped)
            .navigationTitle(editingID == nil ? Loc("添加监控") : Loc("编辑监控"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(Loc("取消")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(editingID == nil ? Loc("添加") : Loc("保存")) {
                        if let id = editingID {
                            store.updateWatch(id, pool: newPool, address: newAddr, alias: newAlias)
                        } else {
                            store.addWatch(pool: newPool, address: newAddr, alias: newAlias)
                        }
                        dismiss()
                    }
                    .disabled(normalizeWatchAddress(newPool, newAddr) == nil)
                }
            }
            .frame(minWidth: 360, minHeight: 280)
        }
    }
}

/// Tallest monitor-card body in a row, so the others can match it (equal-height
/// cards → their bottom-pinned 链上到账 footers line up). Reduces to the max.
private struct CardBodyHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// One row of up to `cols` monitor cards, kept to a shared height so their
/// bottom-pinned 链上到账 footers line up. The height is measured from this row's
/// own cards (CardBodyHeightKey) — row-scoped, so a lone trailing card or a taller
/// neighbouring row never stretches it. A vertical ScrollView proposes unbounded
/// height, so HStack/grid never hand a short card a concrete height; the measured
/// `rowHeight` fed back as each card's minHeight is what actually equalizes them.
private struct CardRow: View {
    let watches: [PoolWatch]
    let cols: Int
    @ObservedObject var store: PoolStore
    @ObservedObject private var alerts = OfflineAlertStore.shared
    @Binding var dragging: PoolWatch?
    let onEdit: (PoolWatch) -> Void
    @State private var rowHeight: CGFloat = 0

    var body: some View {
        HStack(alignment: .top, spacing: Pearl.Space.lg) {
            ForEach(watches) { w in
                // ≥440pt per card only in 2-up, so ViewThatFits can reject it when
                // narrow; 0 (= no min) in 1-up so the card fits an iPhone's width.
                card(w).frame(minWidth: cols > 1 ? 440 : 0, maxWidth: .infinity)
            }
            // Hold a lone trailing card to one column's width, not the whole row.
            if watches.count < cols { Color.clear.frame(maxWidth: .infinity) }
        }
        .onPreferenceChange(CardBodyHeightKey.self) { rowHeight = $0 }
    }

    @ViewBuilder private func card(_ w: PoolWatch) -> some View {
        // Equal heights only matter for side-by-side cards, so only pin in 2-up.
        let addr = store.chainAddress(for: w)
        WatchCard(watch: w, data: store.watchData[w.id],
                  onchain: addr.flatMap { store.onchain[$0] },
                  addressHr24hRaw: addr.map { store.addressHashrate24h($0) } ?? 0,
                  prlUsd: store.prlUsd, minBodyHeight: cols > 1 ? rowHeight : 0,
                  alertMinutes: alerts.threshold(for: w.id),
                  alertAgain: alerts.reminder(for: w.id),
                  onEdit: { onEdit(w) },
                  onDelete: { store.removeWatch(w.id) },
                  onRename: { store.renameWatch(w.id, alias: $0) },
                  onSetEnabled: { store.setEnabled(w.id, $0) })
        // NO source-dimming here, deliberately. It used to render at 0.5 opacity while
        // `dragging` pointed at this card — but `dragging` is only ever cleared from a drop
        // callback, and the system fires none when it CANCELS a drag (released where nothing
        // accepts it, or over the window chrome), so the card stayed grey until relaunch.
        // The drag is already legible without it: the system carries a floating preview and
        // the cards reorder live under it (dropEntered), which is the better signal anyway.
        .onDrag {
            dragging = w
            return NSItemProvider(object: w.id.uuidString as NSString)
        }
        .onDrop(of: [.text],
                delegate: WatchDropDelegate(item: w, store: store, dragging: $dragging))
    }
}

// MARK: - drag-to-reorder

/// Live-reorders `store.watches` as a dragged card hovers over another card, then
/// persists the new order when the drop lands. Drives drag-to-reorder in “我的监控”.
struct WatchDropDelegate: DropDelegate {
    let item: PoolWatch
    let store: PoolStore
    @Binding var dragging: PoolWatch?

    func dropEntered(info: DropInfo) {
        guard let dragging, dragging.id != item.id,
              let from = store.watches.firstIndex(where: { $0.id == dragging.id }),
              let to = store.watches.firstIndex(where: { $0.id == item.id }) else { return }
        withAnimation(.snappy) {
            store.moveWatch(from: from, to: to > from ? to + 1 : to)
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }

    func performDrop(info: DropInfo) -> Bool {
        dragging = nil
        store.commitWatchOrder()
        return true
    }
}

// MARK: - per-watch card

/// "≈ $52.96 · ¥359" for a PRL amount — the secondary part follows the user's
/// chosen secondary currency (omitted when set to "none"). Returns nil if the
/// live PRL price isn't in yet (caller then shows nothing — never a default).
@MainActor
fileprivate func fiatLabel(_ prl: Double, prlUsd: Double?, currency: CurrencyManager) -> String? {
    guard let prlUsd, prl > 0 else { return nil }
    return "≈ " + currency.dual(prl * prlUsd)
}

struct WatchCard: View {
    let watch: PoolWatch
    let data: WatchData?
    /// This watch's payout address's on-chain income (shared by every watch on that address).
    let onchain: OnchainIncome?
    /// 24h hashrate of every enabled watch paying into that address — the 每 P·天 denominator.
    let addressHr24hRaw: Double
    let prlUsd: Double?
    /// The tallest card's body height in the row, so every card matches it and
    /// their bottom-pinned 链上到账 footers line up. 0 = size to own content.
    var minBodyHeight: CGFloat = 0
    /// 掉线提醒 for this monitor: minutes offline before the push, nil = none.
    var alertMinutes: Int?
    /// …and its reminder (minutes after the first push), if any.
    var alertAgain: Int? = nil
    let onEdit: () -> Void
    let onDelete: () -> Void
    let onRename: (String) -> Void
    let onSetEnabled: (Bool) -> Void

    @EnvironmentObject private var currency: CurrencyManager
    @ObservedObject private var pro = ProStore.shared
    @State private var alertUpsell = false
    @State private var renaming = false
    @State private var aliasDraft = ""
    /// Hide offline rigs in the miner list. One shared, persisted flag — toggling
    /// it on any card applies to all of them.
    @AppStorage("pool.minerOnlineOnly") private var onlineOnly = false
    /// 实时(瞬时) vs 每小时(1h) hashrate for the headline stat + per-miner rows.
    /// Shared & persisted across all cards, like `onlineOnly`.
    @AppStorage("pool.speedWindow") private var speedWindow: SpeedWindow = .live

    var body: some View {
        VStack(alignment: .leading, spacing: Pearl.Space.sm) {
            HStack(spacing: Pearl.Space.sm) {
                PoolIcon(pool: watch.pool).opacity(watch.isEnabled ? 1 : 0.5)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(watch.displayName).font(.headline)
                        if !watch.isEnabled {
                            Text(Loc("已暂停"))
                                .font(.caption2.weight(.medium)).foregroundStyle(.secondary)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Color.primary.opacity(0.08), in: Capsule())
                        } else {
                            // 掉线提醒 sits beside the name, in the open — not inside the ⋯ menu.
                            // (A paused monitor has none: nothing is watched while it is paused.)
                            alertControl
                        }
                    }
                    // When aliased, keep the underlying pool visible as a hint.
                    if watch.hasAlias {
                        Text(watch.pool.label).font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Menu {
                    Button { onSetEnabled(!watch.isEnabled) } label: {
                        watch.isEnabled
                            ? Label(Loc("暂停监控"), systemImage: "pause.circle")
                            : Label(Loc("恢复监控"), systemImage: "play.circle")
                    }
                    Button(action: onEdit) { Label(Loc("编辑监控"), systemImage: "square.and.pencil") }
                    Button { aliasDraft = watch.alias ?? ""; renaming = true } label: {
                        Label(Loc("改别名"), systemImage: "pencil")
                    }
                    Button(role: .destructive, action: onDelete) { Label(Loc("删除监控"), systemImage: "trash") }
                } label: {
                    Image(systemName: "ellipsis.circle").foregroundStyle(.secondary)
                }
                .accessibilityLabel(Loc("监控选项"))
            }
            Text(watch.displayAddress).font(.caption.monospaced()).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle).textSelection(.enabled)

            if !watch.isEnabled {
                // Paused: no stats, and crucially NO spinner — `data` is nil for a paused watch
                // (the store drops it), and the loading branch below would spin forever. The
                // 已暂停 tag beside the name says what state it's in; this is the way out.
                Button { onSetEnabled(true) } label: {
                    Label(Loc("恢复监控"), systemImage: "play.fill").font(.caption)
                }
                .buttonStyle(.bordered).controlSize(.small)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, Pearl.Space.xs)
            } else if let d = data {
                if d.found {
                    let sel = window(d)
                    speedPicker(d)
                    StatGrid(minimum: 140) {
                        hashStatCard(d, sel, primary: true)
                        // The second slot is the fixed reference. Normally that's 24h — but if
                        // 24h IS what's selected, showing it twice is just a duplicate, so the
                        // pool's freshest window takes the slot instead.
                        if let other = secondary(d, selected: sel) {
                            hashStatCard(d, other, primary: false)
                        }
                        StatCard(title: d.pendingLabel, value: f(d.pending, 4), sub: "PRL", color: .green)
                        StatCard(title: Loc("累计已付"), value: f(d.paid, 4), sub: "PRL")
                    }
                    if !d.workers.isEmpty { workerGroup(d.workers, sel) }
                } else if let e = d.error, watch.pool.isDelisted {
                    // Not a failure: the pool was taken down at its request (PoolKind.isDelisted).
                    Label(e, systemImage: "info.circle").font(.callout).foregroundStyle(.secondary)
                } else if let e = d.error {
                    Label(e, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.red)
                } else {
                    Label(Loc("该地址未在 %@ 挖矿", watch.pool.label), systemImage: "info.circle")
                        .font(.callout).foregroundStyle(.secondary)
                }
                // This pool's income, INCLUDING not-yet-paid (待支付). Pool-specific
                // by construction — on-chain can't isolate one pool when several
                // pay into the same address. Pinned to the card's bottom (flexible
                // frame, .bottom) so two cards sharing a grid row line their 链上到账
                // blocks up despite differing miner counts — cards stretch to equal
                // height via .maxHeight:.infinity below + the grid's .top cells.
                //
                // Address-keyed pools only: an F2Pool watch is keyed by a read-only page
                // link, which never reveals the payout address — so there is nothing to
                // look up on-chain, and rendering the block would strand it on the
                // "链上查询中…" placeholder forever.
                if watch.pool.isAddressBased, d.found || d.paid > 0 || d.pending > 0 {
                    VStack(alignment: .leading, spacing: Pearl.Space.sm) {
                        Divider().padding(.vertical, 1)
                        VStack(alignment: .leading, spacing: Pearl.Space.xs) {
                            HStack(spacing: 6) {
                                Image(systemName: "link").font(.caption).foregroundStyle(.green)
                                Text(Loc("链上到账")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                Spacer()
                            }
                            onchainRow(Loc("近 24h"), onchain?.h24, big: true)
                            onchainRow(Loc("近 7 天"), onchain?.d7, big: false)
                            onchainRow(Loc("累计"), onchain?.total, big: false, plus: false)
                            perPRow(hr24hRaw: max(addressHr24hRaw, d.hr24hRaw))
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel(((onchain?.h24).map { Loc("链上近 24h 到账 %@ PRL", f($0, 2)) } ?? Loc("链上到账"))
                            + ((onchain?.d7).map { Loc("，近 7 天 %@ PRL", f($0, 2)) } ?? "")
                            + ((onchain?.total).map { Loc("，累计 %@ PRL", f($0, 2)) } ?? ""))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 60)
            }
        }
        // Match the row's tallest card (minBodyHeight, measured by the parent) so a
        // shorter card grows and its bottom-pinned 链上到账 block aligns across the
        // row. A vertical ScrollView proposes unbounded height, so HStack/grid never
        // hand a short card a concrete height — only this explicit minHeight does.
        // The background measures the natural/grown body height back up to the parent.
        .frame(maxWidth: .infinity, minHeight: minBodyHeight, alignment: .topLeading)
        .background(GeometryReader { g in
            Color.clear.preference(key: CardBodyHeightKey.self, value: g.size.height)
        })
        .pearlCard()
        .alert(Loc("改别名"), isPresented: $renaming) {
            TextField(Loc("别名"), text: $aliasDraft)
            Button(Loc("保存")) { onRename(aliasDraft) }
            Button(Loc("取消"), role: .cancel) {}
        } message: {
            Text(Loc("给「%@」起个好记的别名；留空恢复默认。", watch.pool.label))
        }
        .sheet(isPresented: $alertUpsell) {
            ProUpsellSheet(headline: Loc("新功能：掉线提醒"), headlineIcon: "wifi.exclamationmark")
        }
    }

    /// 掉线提醒 for this monitor, as a chip beside its name: it shows whether an alert is on
    /// (and after how long), and tapping it opens the choice — Pro; without Pro, what it is.
    @ViewBuilder private var alertControl: some View {
        Group {
            if pro.isPro {
                OfflineAlertPicker(watch: watch, store: OfflineAlertStore.shared) { alertChip }
                    .menuIndicator(.hidden)
            } else {
                Button { alertUpsell = true } label: { alertChip }
            }
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityLabel(Loc("掉线提醒"))
        .accessibilityValue(alertMinutes.map { OfflineAlertStore.summary(minutes: $0, again: alertAgain) } ?? Loc("不提醒"))
    }

    private var alertChip: some View {
        let on = alertMinutes != nil && pro.isPro
        return HStack(spacing: 3) {
            Image(systemName: on ? "bell.fill" : "bell.slash")
            if on, let alertMinutes {
                Text(OfflineAlertStore.durationText(alertMinutes)).monospacedDigit()
                // A reminder is set: the chip says so with a glyph, the menu says when.
                if alertAgain != nil { Image(systemName: "repeat").imageScale(.small) }
            }
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(on ? Pearl.accent : Color.secondary)
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(on ? Pearl.accent.opacity(0.13) : Color.primary.opacity(0.08), in: Capsule())
        .contentShape(Capsule())
    }

    /// The window this card is actually showing: the shared choice when this pool publishes
    /// it, else the nearest one it does (a user parked on 实时 sees F2Pool's 15分, not its 24h).
    private func window(_ d: WatchData) -> SpeedWindow {
        speedWindow.nearest(in: d.windows) ?? .day
    }

    /// The fixed second stat: 24h, unless 24h is the one selected — then the freshest window.
    private func secondary(_ d: WatchData, selected: SpeedWindow) -> SpeedWindow? {
        selected == .day ? d.windows.first(where: { $0 != .day }) : (d.windows.contains(.day) ? .day : nil)
    }

    /// 算力口径 switch for the headline stat + per-rig rows. Only the windows THIS pool
    /// publishes appear — F2Pool has no instantaneous rate (its freshest is a 15-minute
    /// average) and no 1h series, so its card offers 15分/24h and never a dead 实时 tab.
    /// Hidden entirely when the pool publishes just one window (nothing to switch between).
    @ViewBuilder private func speedPicker(_ d: WatchData) -> some View {
        if d.windows.count > 1 {
            // Bound to the RESOLVED window, not the raw shared choice: the shared choice may be
            // one this pool doesn't publish (default 实时, on an F2Pool card), and a selection
            // that matches no tag leaves a segmented control with nothing highlighted. Writing
            // still goes through to the shared value, so switching on one card moves them all.
            let sel = Binding(get: { window(d) }, set: { speedWindow = $0 })
            Picker(Loc("算力口径"), selection: sel) {
                ForEach(d.windows, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
        }
    }

    /// One 算力 stat card for a window. The value is Σ per-rig where the pool reports it per
    /// rig — a true total that moves on every refresh — else the account-level figure.
    @ViewBuilder private func hashStatCard(_ d: WatchData, _ w: SpeedWindow, primary: Bool) -> some View {
        let v = d.value(w)
        StatCard(title: Loc("%@ 算力", w.label), value: v > 0 ? formatHashrate(v) : "—",
                 sub: w.sub, color: primary ? .orange : .primary)
    }

    /// Grouped, gridded miner list (instead of a scattered flat list). Each row shows that
    /// rig's hashrate for the selected window — "—" when this pool publishes that window only
    /// for the account and not per rig (Pearl Fortune). Tapping the green "N 在线" chip
    /// toggles hiding offline rigs (shared across all cards, persisted).
    @ViewBuilder private func workerGroup(_ workers: [WatchWorker], _ sel: SpeedWindow) -> some View {
        let shown = onlineOnly ? workers.filter(\.online) : workers
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Label(Loc("矿机 %@ 台", "\(workers.count)"), systemImage: "cpu")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Button { onlineOnly.toggle() } label: {
                    HStack(spacing: 3) {
                        Image(systemName: onlineOnly
                              ? "line.3.horizontal.decrease.circle.fill"
                              : "line.3.horizontal.decrease.circle")
                        Text(Loc("%@ 在线", "\(workers.filter(\.online).count)"))
                    }
                    .font(.caption2).foregroundStyle(.green)
                }
                .buttonStyle(.plain)
                .help(Loc("只看在线矿机"))
                .accessibilityLabel(Loc("只看在线矿机"))
            }
            if shown.isEmpty {
                Text(Loc("没有在线矿机")).font(.caption2).foregroundStyle(.secondary)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 8)], alignment: .leading, spacing: 8) {
                    // Index-keyed: pools often report several workers with the SAME name
                    // (unnamed rigs all collapse to "—"), and WatchWorker.id == name, so a
                    // name-keyed ForEach hits duplicate IDs → SwiftUI crash on refresh.
                    ForEach(Array(shown.enumerated()), id: \.offset) { _, w in
                        HStack(spacing: 6) {
                            Circle().fill(w.online ? .green : .gray).frame(width: 7, height: 7)
                            Text(w.name).font(.caption).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 4)
                            let raw = w.rate(sel)
                            Text(raw > 0 ? formatHashrate(raw) : "—")
                                .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 9).padding(.vertical, 6)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7))
                    }
                }
            }
        }
        .padding(10)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
    }

    /// 每 P·天: on-chain daily income normalised to the 24h hashrate of EVERY watch paying into
    /// this address (P = PH/s = H/s ÷ 1e15 = 1000 T — bigger, more readable than per-T): the
    /// income is the whole address's, so one card's hashrate alone over-stated the yield of an
    /// address mined on several pools. Lumpy payouts are smoothed exactly as the monitor's
    /// 实测每 P·天 is (ChainIncome.dailyAverage). Hidden when there's no hashrate or income yet.
    @ViewBuilder private func perPRow(hr24hRaw: Double) -> some View {
        let ph = hr24hRaw / 1e15
        let daily = ChainIncome.dailyAverage(h24: onchain?.h24 ?? 0, d7: onchain?.d7 ?? 0)
        if ph > 0 && daily > 0 {
            HStack(alignment: .firstTextBaseline, spacing: Pearl.Space.xs) {
                Text(Loc("每 P·天")).font(.caption2).foregroundStyle(.secondary)
                    .lineLimit(1).minimumScaleFactor(0.7)
                    .frame(width: 62, alignment: .leading)
                Text(f(daily / ph, 2) + " PRL/P")
                    .font(.caption.monospacedDigit()).foregroundStyle(Pearl.teal)
                    .lineLimit(1).minimumScaleFactor(0.6)
                Spacer(minLength: 0)
            }
        }
    }

    /// One clean on-chain income row: fixed-width period label, the PRL amount
    /// (scaled to fit one line, never wrapped), then the fiat estimate trailing.
    @ViewBuilder private func onchainRow(_ label: String, _ prl: Double?, big: Bool, plus: Bool = true) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Pearl.Space.xs) {
            Text(label)
                .font(.caption2).foregroundStyle(.secondary)
                .lineLimit(1).minimumScaleFactor(0.7)
                .frame(width: 62, alignment: .leading)
            if let prl {
                // Precision tracks magnitude, not the row's `big` flag, so equal-sized
                // amounts render at the SAME dp (no +23.3691 next to 23.37). 4 dp only
                // for sub-0.01 dust, where 2 dp would collapse to a useless 0.00.
                Text((plus ? "+" : "") + f(prl, abs(prl) < 0.01 ? 4 : 2) + " PRL")
                    .font((big ? Font.callout.bold() : Font.caption).monospacedDigit())
                    .foregroundStyle(big ? Color.green : .primary)
                    .lineLimit(1).minimumScaleFactor(0.6)
                Spacer(minLength: Pearl.Space.xs)
                if let fx = fiatLabel(prl, prlUsd: prlUsd, currency: currency) {
                    Text(fx.replacingOccurrences(of: "≈ ", with: ""))
                        .font(.caption2).foregroundStyle(.secondary)
                        .lineLimit(1).minimumScaleFactor(0.7)
                }
            } else if onchain?.failed == true {
                // The lookup answered nothing — say so, rather than spin on 查询中 forever or
                // print a 0 that reads as "nothing arrived".
                Text(verbatim: "—").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Spacer(minLength: 0)
            } else {
                Text(Loc("链上查询中…")).font(.caption2).foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
        }
    }
}

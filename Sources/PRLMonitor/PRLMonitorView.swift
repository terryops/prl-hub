import SwiftUI

// ============================================================
// PRL Monitor 根视图。
// 原版用 TabView 装 4 个子页；在本 App 里 PRL Monitor 本身已是一个顶层 Tab，
// 再嵌 TabView 在 iPhone 上会出现双层 tab bar，故改用顶部 segmented 切换 4 个分区。
// 布局自适应：iPhone 紧凑、iPad/Mac 宽屏（由 horizontalSizeClass 驱动）。
// ============================================================

struct PRLMonitorView: View {
    @StateObject private var store = PRLStore()
    @EnvironmentObject private var currency: CurrencyManager
    @Environment(\.scenePhase) private var scenePhase
    // DEBUG-only: a launch env var can pin the opening section, so a screenshot /
    // verification run lands on it without driving the pill strip (see RootView.SHOT_TAB).
    @State private var section: Section = {
        #if DEBUG
        if let s = ProcessInfo.processInfo.environment["SHOT_SECTION"],
           let sec = Section(rawValue: s) { return sec }
        #endif
        return .dashboard
    }()
    // 参数（测算输入）不再占一个胶囊：改从导航栏右上角以 sheet 弹出。胶囊条因此
    // 从 5 → 4（长翻译不再挤），参数仍归挖矿 tab、与仪表盘相邻——调完一关即见卡片变化。
    @State private var showingParams = false
    // 矿池页嵌入 WebView：首次点开后常驻内存，切换分区不重载、保留滚动位置与详情页。
    @State private var poolsMounted = false
    @State private var poolsRefreshNonce = 0
    @State private var poolsPopNonce = 0

    enum Section: String, CaseIterable, Identifiable {
        case dashboard = "概览", pools = "矿池", devices = "我的设备", catalog = "显卡对比"
        var id: String { rawValue }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // A scrollable pill strip instead of a fixed 5-way segmented
                // control: equal-width segments cram long non-CJK labels
                // ("Perangkat" / "Parameter" / "Сравнение") edge-to-edge and
                // segmented text can't shrink. Pills size to their content and
                // scroll, so every language reads cleanly.
                SectionTabBar(section: $section) { tapped in
                    if tapped == .pools { poolsPopNonce += 1 }
                }

                Divider()

                ZStack {
                    if poolsMounted {
                        EmbeddedPoolsSection(
                            refreshNonce: poolsRefreshNonce,
                            popToRootNonce: poolsPopNonce,
                            onUseFee: { fraction in
                                if let fraction {
                                    store.cfg.poolFee = min(max(fraction, 0), 1)
                                    store.savePrefs()
                                }
                                withAnimation(.snappy) { section = .dashboard }
                            }
                        )
                        .opacity(section == .pools ? 1 : 0)
                        .allowsHitTesting(section == .pools)
                        .accessibilityHidden(section != .pools)
                    }

                    switch section {
                    case .dashboard:
                        DashboardSection(store: store) { withAnimation(.snappy) { section = .devices } }
                    case .pools:
                        EmptyView()
                    case .devices:   DevicesSection(store: store)
                    case .catalog:   CatalogSection(store: store)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .pearlScreenBackground()
            .navigationTitle(Loc("PRL 挖矿监控"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                // App Review has misread this tab as on-device mining (3.1.5(ii)); the
                // statement stays reachable on this screen, one tap away. Both items opt
                // out of the system's glass capsule (user preference), as in 钱包.
                #if os(iOS)
                ToolbarItem(placement: .topBarLeading) {
                    PearlInfoTip(Loc("Pearl Hub 本身不挖矿，仅读取矿池公开数据。"))
                }
                .noGlassBackground()
                #else
                ToolbarItem(placement: .navigation) {
                    PearlInfoTip(Loc("Pearl Hub 本身不挖矿，仅读取矿池公开数据。"))
                }
                .noGlassBackground()
                #endif
                #if os(macOS)
                if section == .pools {
                    ToolbarItem(placement: .automatic) {
                        Button { poolsRefreshNonce += 1 } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .accessibilityLabel(Loc("刷新矿池数据"))
                    }
                    .noGlassBackground()
                }
                #endif
                // 参数入口。用 slider.horizontal.3 而非齿轮：内容就是一组滑块，
                // 也避免与底部「设置」tab 的 gearshape 撞图标（两个齿轮会让人分不清）。
                ToolbarItem(placement: .primaryAction) {
                    Button { showingParams = true } label: {
                        Image(systemName: "slider.horizontal.3")
                    }
                    .accessibilityLabel(Loc("参数"))
                }
                .noGlassBackground()
            }
            .sheet(isPresented: $showingParams) {
                NavigationStack {
                    SettingsSection(store: store)
                        .navigationTitle(Loc("参数"))
                        #if os(iOS)
                        .navigationBarTitleDisplayMode(.inline)
                        #endif
                        .pearlListBackground()
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button(Loc("完成")) { showingParams = false }
                            }
                        }
                }
            }
        }
        .onAppear {
            if section == .pools { poolsMounted = true }
            store.refresh(force: false); store.syncFx()
        }
        .onChange(of: section) { _, new in
            if new == .pools {
                if poolsMounted { poolsRefreshNonce += 1 }
                else { poolsMounted = true }
            }
        }
        // 「自动」: every 60s, but only while this tab is on screen (SwiftUI cancels the task
        // when it disappears) and the app is in the foreground — toggling either restarts it.
        .task(id: store.autoRefresh && scenePhase != .background) {
            guard store.autoRefresh, scenePhase != .background else { return }
            while true {
                try? await Task.sleep(for: .seconds(60))
                if Task.isCancelled { return }
                store.refresh(force: false)
            }
        }
        // Keep the local-currency rate in step with the global secondary currency
        // and the daily rate refresh (no-op while the user pinned a manual rate).
        .onChange(of: currency.secondaryPref) { _, _ in store.syncFx() }
        .onChange(of: currency.lastUpdated) { _, _ in store.syncFx() }
    }
}

// MARK: - 分区标签条（可横向滚动的胶囊；替换原 5 段等宽 segmented）

/// Horizontally-scrollable pill selector for the monitor's 5 sections. Pills
/// size to their content (so long translations breathe instead of being crammed
/// into equal segments), scroll when they overflow, and auto-center the
/// selected pill. CJK labels are short enough to all fit without scrolling.
private struct SectionTabBar: View {
    @Binding var section: PRLMonitorView.Section
    var onReselect: (PRLMonitorView.Section) -> Void = { _ in }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Pearl.Space.xs) {
                    ForEach(PRLMonitorView.Section.allCases) { s in
                        let on = section == s
                        Button {
                            if on { onReselect(s) }
                            else { withAnimation(.snappy) { section = s } }
                        } label: {
                            Text(Loc(s.rawValue))
                                .font(.subheadline.weight(on ? .semibold : .regular))
                                .foregroundStyle(on ? Pearl.onAccent : Color.primary)
                                .lineLimit(1)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 7)
                                .background(
                                    Capsule().fill(on ? AnyShapeStyle(Pearl.plate)
                                                      : AnyShapeStyle(Color.primary.opacity(0.06)))
                                )
                        }
                        .buttonStyle(.plain)
                        .id(s)
                    }
                }
                .padding(.horizontal, Pearl.Space.md)
                .padding(.vertical, Pearl.Space.sm)
            }
            .onChange(of: section) { _, new in
                withAnimation(.snappy) { proxy.scrollTo(new, anchor: .center) }
            }
        }
    }
}

// MARK: - 通用组件

struct StatCard: View {
    /// `sub` carries a unit / source / data qualifier; "" = no line at all.
    let title: String, value: String, sub: String
    var color: Color = .primary
    var body: some View {
        VStack(alignment: .leading, spacing: Pearl.Space.xxs) {
            Text(title).font(.subheadline).foregroundColor(.secondary)
            Text(value).font(.system(.title2, design: .rounded).weight(.bold))
                .foregroundColor(color).monospacedDigit().lineLimit(1).minimumScaleFactor(0.5)
            if !sub.isEmpty {
                Text(sub).font(.caption).foregroundColor(.secondary)
            }
        }
        .padding(Pearl.Space.md)
        // Fill the grid row's height so cards side by side line up even when one
        // label wraps to a second line.
        .frame(maxWidth: .infinity, minHeight: 76, maxHeight: .infinity, alignment: .topLeading)
        // Clean, flat surface — the colored value carries the meaning, no shadow/dot/bar clutter.
        .background(Pearl.surface, in: RoundedRectangle(cornerRadius: Pearl.Radius.sm, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Pearl.Radius.sm, style: .continuous)
                .strokeBorder(Pearl.surfaceEdge, lineWidth: 1)
        )
    }
}

/// 自适应的 StatCard 网格：按可用宽度回流为 1–3 列（替换原版固定 3 列 GridRow）。
struct StatGrid<Content: View>: View {
    /// Min column width: lower it for cards nested inside a padded card (less width
    /// available) so they still reflow into 2 columns instead of a tall 1-column stack.
    var minimum: CGFloat = 165
    @ViewBuilder var content: Content
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: minimum), spacing: Pearl.Space.md)],
                  alignment: .leading, spacing: Pearl.Space.md) {
            content
        }
    }
}

#Preview {
    PRLMonitorView()
}

/// Green for a gain, red for a loss, neutral for exactly zero (e.g. no devices yet —
/// a red "¥0" read as a loss).
func profitColor(_ v: Double) -> Color { v > 0 ? .green : v < 0 ? .red : .primary }

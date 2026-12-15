import SwiftUI
import Charts

// MARK: - 概览

struct DashboardSection: View {
    @ObservedObject var store: PRLStore
    /// Opens 我的设备 — offered while there are no devices yet, so the zeros below lead somewhere.
    var onAddDevice: (() -> Void)? = nil
    @State private var trendMetric: MarketTrendCard.Metric? = nil   // nil = 趋势图收起；点卡片展开
    var body: some View {
        let c = store.cfg
        let fl = store.fleet()
        // Online data in yet? Manual mode shows its (intentional) values; live mode
        // stays blank until the first successful fetch — never a stale default.
        let ready = !store.live || store.liveReady
        ScrollView {
            VStack(alignment: .leading, spacing: Pearl.Space.lg) {
                // 行情头部 + 刷新（单行紧凑：状态文字截断而非换行，避免在 iPhone 上撑高）
                marketHeader(c)

                // Loading / manual state is told once, by the 行情 header — the cards carry
                // only units and data (source, trend).
                StatGrid {
                    trendCard(.price) {
                        StatCard(title: Loc("PRL 币价"), value: ready ? "$" + f(c.price, 2) : "—",
                                 sub: store.live && ready ? Loc("SafeTrade 实时") : "", color: .orange)
                    }
                    trendCard(.hashrate) {
                        StatCard(title: Loc("全网算力"), value: ready ? f(c.nethashEH, 2) + " EH/s" : "—",
                                 sub: ready && c.hasDiffTrend ? Loc("近7天 %@ · 24h %@", pctSigned(c.diffChange(vs: c.diff7)), pctSigned(c.diffChange(vs: c.diff24))) : "",
                                 color: ready && c.hasDiffTrend && c.diffChange(vs: c.diff7) > 0 ? .orange : .primary)
                    }
                    trendCard(.perUnit) {
                        // Shown per P(=1000 TH)·day — same unit as the fleet total and the
                        // 实测每 P·天 row — so theory/measured are directly comparable. The model
                        // keeps perUnit per-TH (compute() uses g.pearl×perUnit), so ×1000 here only.
                        StatCard(title: Loc("单位日产"), value: ready ? f(c.perUnit * 1000, 2) : "—", sub: Loc("PRL/P·天"))
                    }
                    trendCard(.difficulty) {
                        StatCard(title: Loc("难度"), value: ready ? f(c.diffNow / 1e6, 2) + "M" : "—",
                                 sub: "",
                                 color: ready && c.hasDiffTrend && c.diffChange(vs: c.diff7) > 0 ? .orange : .primary)
                    }
                }

                if let m = trendMetric {
                    MarketTrendCard(store: store, metric: Binding(get: { m }, set: { trendMetric = $0 }))
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }

                // What the user's own rigs make comes right after the market numbers it rests
                // on; the network chart (reference) goes to the bottom.
                HStack(spacing: Pearl.Space.sm) {
                    PearlSectionHeader(Loc("我的设备"), systemImage: "rectangle.stack.fill",
                                       subtitle: store.devices.isEmpty ? nil
                                           : Loc("%@ 台 · %@ 张卡 · %@", "\(fl.devices)", "\(fl.cards)", formatHashrate(fl.pearl * 1e12)))
                    if store.devices.isEmpty, let onAddDevice {
                        Button(action: onAddDevice) {
                            Label(Loc("添加设备"), systemImage: "plus")
                        }
                        .buttonStyle(.bordered).controlSize(.small).fixedSize()
                    }
                }

                earningsCard(fl, c, ready: ready)

                // 按矿池实测到账（链上，以矿池为准）— 与上面的「设备估算」两个版本对照
                if ready && !store.actualIncome.isEmpty {
                    // A failed lookup is nil — left out of the sum, and a sum with nothing in it
                    // is "—", never a confident 0 PRL (which read as a red, loss-making day).
                    let got24 = store.actualIncome.compactMap(\.prl24h)
                    let got7  = store.actualIncome.compactMap(\.prl7d)
                    let sum7  = got7.reduce(0, +)
                    let inc24: Double? = got24.isEmpty ? nil : got24.reduce(0, +)
                    let inc7: Double?  = got7.isEmpty ? nil : sum7 / 7.0
                    let cost  = fl.costDay   // 设备电费 + 托管费 + 租金 (USD/天)
                    VStack(alignment: .leading, spacing: Pearl.Space.sm) {
                        cardTitle(Loc("日净利 · 链上实收"), info: Loc("矿池实际到账（已排除自己地址间的互转）− 电费/租金"))
                        // Equal-height pair: each box stretches to the taller one.
                        HStack(alignment: .top, spacing: Pearl.Space.sm) {
                            actualBox(Loc("近 24h"), inc24, c.price, cost, c.fx)
                            actualBox(Loc("7 天日均"), inc7, c.price, cost, c.fx)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        ForEach(store.actualIncome) { ai in
                            HStack(spacing: 6) {
                                Text(ai.pool).font(.caption).foregroundColor(.secondary)
                                Text(String(ai.addr.prefix(8)) + "…" + String(ai.addr.suffix(4)))
                                    .font(.caption2.monospaced()).foregroundColor(.secondary)
                                Spacer()
                                Text(Loc("24h %@ · 7天 %@ PRL", ai.prl24h.map { f($0, 1) } ?? "—", ai.prl7d.map { f($0, 1) } ?? "—"))
                                    .font(.caption2.monospacedDigit()).foregroundColor(.secondary)
                            }
                        }
                        // 实测每 P·天 = 链上日均到账 ÷ 你的总算力(P=1000T)，与理论「单位日产」对照看真实效率。
                        // 日均与「我的监控」卡片上的每 P·天同一算法（按实际挖矿天数平滑）。仅在已有设备算力时显示。
                        if fl.pearl > 0, inc24 != nil || inc7 != nil {
                            let dailyInc = ChainIncome.dailyAverage(h24: inc24 ?? 0, d7: sum7)
                            let perP = dailyInc / fl.pearl * 1000   // fl.pearl 为 T(=Pearl)，×1000 → 每 P
                            let theoP = c.perUnit * 1000
                            // Two lines — label + value, then theory/efficiency — instead of three
                            // squeezed columns that each wrapped.
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Image(systemName: "cube.fill").font(.caption).foregroundColor(Pearl.teal)
                                    Text(Loc("实测每 P·天")).font(.caption).foregroundColor(.secondary)
                                    Spacer(minLength: 4)
                                    Text(f(perP, 2) + " PRL").font(.caption.monospacedDigit().weight(.semibold))
                                }
                                if theoP > 0 {
                                    Text(Loc("理论 %@ · 效率 %@%%", f(theoP, 2), f(perP / theoP * 100, 0)))
                                        .font(.caption2.monospacedDigit()).foregroundColor(.secondary)
                                        .frame(maxWidth: .infinity, alignment: .trailing)
                                }
                            }
                            .padding(.top, 2)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .pearlCard()
                }

                DiffProjection(store: store, fl: fl, ready: ready)
                if store.powerBudgetEnabled {
                    PowerBar(store: store, watts: fl.watts)
                }

                // 全网走势：算力 + 难度 + 出块时间（Blockbook 区块采样）
                NetworkChartCard()
            }
            .padding(Pearl.Space.screen)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // The fleet's figures come from the synced rigs' 24h hashrates: keep them current.
        .onAppear { store.refreshSyncedHashrates() }
    }

    /// Wrap a StatCard so tapping it toggles the trend chart for that metric
    /// (tap again to collapse). Selected card gets an accent border.
    @ViewBuilder private func trendCard<C: View>(_ metric: MarketTrendCard.Metric,
                                                 @ViewBuilder _ card: () -> C) -> some View {
        Button {
            withAnimation(.snappy) { trendMetric = (trendMetric == metric ? nil : metric) }
        } label: {
            card().overlay(
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(Color.accentColor, lineWidth: trendMetric == metric ? 2 : 0)
            )
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder private func marketHeader(_ c: Config) -> some View {
        HStack(spacing: Pearl.Space.sm) {
            Text(Loc("行情")).font(.title3.bold()).fixedSize()        // never wrap / compress
            // 单一状态指示：圆点表示联网/手动，文字给简短结果（不再叠加「联网」字样与 ✅）。
            Circle().fill(store.live ? .green : .gray).frame(width: 7, height: 7)
            // 仅在非成功状态（加载中 / 手动 / 失败）下给一句简短文字；联网成功时只剩绿点。
            if !store.status.isEmpty {
                Text(store.status).font(.caption).foregroundColor(.secondary)
                    .lineLimit(1).truncationMode(.tail)
            }
            Spacer(minLength: 4)
            if store.loading {
                ProgressView().controlSize(.small)
            } else {
                Button { store.refresh() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless).controlSize(.small).fixedSize()
                    .accessibilityLabel(Loc("刷新"))
            }
            Toggle(Loc("自动"), isOn: Binding(get: { store.autoRefresh }, set: { store.setAuto($0) }))
                .toggleStyle(.switch).tint(Pearl.switchOn).controlSize(.mini).font(.caption).fixedSize()
        }
    }

    /// What the fleet nets a day, and how: what it earns, each cost taken off, then (with
    /// groups) what each site nets. Replaces a grid of six loose stat cards.
    @ViewBuilder private func earningsCard(_ fl: Fleet, _ c: Config, ready: Bool) -> some View {
        let fx = c.fx
        VStack(alignment: .leading, spacing: Pearl.Space.xs) {
            cardTitle(Loc("日净利 · 设备估算"), info: Loc("按你的设备算力和电费估算"))
            if ready {
                Text(store.localSymbol + " " + f(fl.netDay * fx, 1)).font(.system(.largeTitle, design: .rounded).weight(.heavy))
                    .foregroundColor(profitColor(fl.netDay)).monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.5)
                    .contentTransition(.numericText())
                Text(store.sym(Loc("≈ $%@ / 天    ·    月 ≈ ¥%@", f(fl.netDay, 2), f(fl.netDay * fx * 30, 0))))
                    .font(.callout).foregroundColor(.secondary)
                if !store.devices.isEmpty {
                    Divider().padding(.vertical, Pearl.Space.xxs)
                    ledgerRow(Loc("日产"), value: f(fl.prlDay, 1) + " PRL")
                    ledgerRow(Loc("收入"), value: money(fl.revDay * fx),
                              detail: c.poolFee > 0 ? Loc("扣抽水 %@%%", f(c.poolFee * 100, 1)) : nil)
                    if fl.powerDay > 0 || fl.watts > 0 {
                        ledgerRow(Loc("电费"), value: "−" + money(fl.powerDay * fx),
                                  detail: store.groups.isEmpty ? store.groupTerms(nil) : nil)
                    }
                    if fl.hostingDay > 0 { ledgerRow(Loc("托管费"), value: "−" + money(fl.hostingDay * fx)) }
                    if fl.rentDay > 0 {
                        ledgerRow(Loc("租金"), value: "−" + money(fl.rentDay * fx),
                                  detail: Loc("%@ 张租用卡", "\(fl.rentedCards)"))
                    }
                    if !store.groups.isEmpty { groupBreakdown }
                }
            } else {
                Text("—").font(.system(.largeTitle, design: .rounded).weight(.heavy)).foregroundColor(.secondary)
                Text(Loc("等待联网行情…")).font(.callout).foregroundColor(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .pearlAccentCard(gradient: fl.netDay > 0 ? Pearl.positive : Pearl.negative)
    }

    /// Each group's daily net (and the ungrouped devices'), largest first.
    private struct SiteNet { let name: String; let terms: String; let net: Double }
    @ViewBuilder private var groupBreakdown: some View {
        let fx = store.cfg.fx
        let rows: [SiteNet] = {
            var out: [SiteNet] = []
            for g in store.groups {
                let gf = store.fleet(group: g.id)
                if gf.devices > 0 { out.append(SiteNet(name: g.name, terms: store.groupTerms(g), net: gf.netDay)) }
            }
            let loose = store.fleet(group: nil)
            if loose.devices > 0 { out.append(SiteNet(name: Loc("未分组"), terms: store.groupTerms(nil), net: loose.netDay)) }
            return out.sorted { $0.net > $1.net }
        }()
        if !rows.isEmpty {
            Divider().padding(.vertical, Pearl.Space.xxs)
            ForEach(Array(rows.enumerated()), id: \.offset) { _, r in
                HStack(alignment: .firstTextBaseline, spacing: Pearl.Space.xs) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(r.name).font(.subheadline.weight(.medium)).lineLimit(1)
                        Text(r.terms).font(.caption2.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: Pearl.Space.xs)
                    Text(money(r.net * fx)).font(.subheadline.weight(.semibold)).monospacedDigit()
                        .foregroundStyle(profitColor(r.net))
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    /// "电费      −¥200.0" with an optional quiet qualifier under the label.
    private func ledgerRow(_ title: String, value: String, detail: String? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Pearl.Space.xs) {
            Text(title).font(.subheadline).foregroundStyle(.secondary)
            if let detail {
                Text(detail).font(.caption2.monospacedDigit()).foregroundStyle(.tertiary).lineLimit(1)
            }
            Spacer(minLength: Pearl.Space.xs)
            Text(value).font(.subheadline.weight(.medium)).monospacedDigit().lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }

    private func money(_ v: Double) -> String { (v < 0 ? "-" : "") + store.localSymbol + f(abs(v), 1) }

    /// Card heading: a short title on one line; how the figure is worked out sits in its ⓘ.
    @ViewBuilder private func cardTitle(_ title: String, info: String) -> some View {
        HStack(spacing: 4) {
            Text(title).font(.headline).foregroundColor(.secondary).lineLimit(1).minimumScaleFactor(0.8)
            PearlInfoTip(info, title: title)
        }
    }

    /// `incPRL` nil = the chain lookup failed: "—", not a computed loss.
    @ViewBuilder private func actualBox(_ title: String, _ incPRL: Double?, _ price: Double, _ costUSD: Double, _ fx: Double) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundColor(.secondary).lineLimit(1).minimumScaleFactor(0.8)
            if let incPRL {
                let rev = incPRL * price
                let net = rev - costUSD
                Text(store.localSymbol + f(net * fx, 1)).font(.system(.title2, design: .rounded).weight(.bold))
                    .foregroundColor(profitColor(net)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.6)
                // With no power cost / rent the net IS the income, so don't repeat it.
                Text(costUSD > 0 ? store.sym(Loc("%@ PRL · 收入 ¥%@", f(incPRL, 1), f(rev * fx, 1))) : "\(f(incPRL, 1)) PRL")
                    .font(.caption2).foregroundColor(.secondary)
            } else {
                Text(verbatim: "—").font(.system(.title2, design: .rounded).weight(.bold))
                    .foregroundColor(.secondary)
                Text(Loc("链上查询失败")).font(.caption2).foregroundColor(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(12).background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
    }
}

struct DiffProjection: View {
    @ObservedObject var store: PRLStore
    let fl: Fleet
    var ready: Bool = true
    var body: some View {
        let c = store.cfg
        let p = project(netRev0: fl.revDay, power: fl.costDay, monthlyPct: c.diffGrowthMonthly)
        let netPearl = c.nethashEH * 1e6
        let share = (netPearl + fl.pearl) > 0 ? fl.pearl / (netPearl + fl.pearl) : 0
        let dilution = netPearl > 0 ? netPearl / (netPearl + fl.pearl) : 1
        // Where the monthly growth comes from (auto from the 7-day trend, or set by hand)
        // sits in the header's ⓘ; the subtitle keeps the assumption actually in use.
        let growthSource: String? = store.live
            ? (c.hasDiffTrend ? Loc("月增长已按近7天趋势自动估算") : nil)
            : Loc("仅供参考，月增长可在【参数】手动设")
        return VStack(alignment: .leading, spacing: Pearl.Space.sm) {
            PearlSectionHeader(Loc("难度趋势预测"), systemImage: "chart.line.uptrend.xyaxis",
                               subtitle: c.diffGrowthMonthly == 0 ? Loc("难度恒定 · 线性外推")
                                                                  : Loc("难度月增 %@%% → 出币逐日衰减", f(c.diffGrowthMonthly,0)),
                               info: growthSource)
            // Narrower columns than the page's: the pair sits side by side inside this card.
            StatGrid(minimum: 130) {
                StatCard(title: Loc("30 天净利"), value: ready ? store.localSymbol+f(p.net30*c.fx,0) : "—", sub: "", color: ready && p.net30 > 0 ? .green : (ready ? .red : .secondary))
                StatCard(title: Loc("90 天净利"), value: ready ? store.localSymbol+f(p.net90*c.fx,0) : "—", sub: "", color: ready && p.net90 > 0 ? .green : (ready ? .red : .secondary))
            }
            if ready && c.hasDiffTrend {
                let d7 = c.diffChange(vs: c.diff7), d3 = c.diffChange(vs: c.diff3), d24 = c.diffChange(vs: c.diff24)
                dataLine(Loc("实时难度：当前 %@M · 近7天 %@ · 近3天 %@ · 近24h %@", f(c.diffNow/1e6,2), pctSigned(d7), pctSigned(d3), pctSigned(d24)),
                         systemImage: "chart.line.uptrend.xyaxis",
                         tint: d7.isFinite && d7 > 0 ? .orange : Pearl.accent)
            }
            if store.selfDilution {
                dataLine(Loc("已计入自身算力稀释：你占全网 %@%% · 单卡出币 ×%@", f(share*100,3), f(dilution,3)),
                         systemImage: "person.2.fill", tint: Pearl.accent)
            }
        }
        .pearlCard()
    }

    /// A line of figures under the forecast — data, so small and quiet, not a callout.
    private func dataLine(_ text: String, systemImage: String, tint: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Pearl.Space.xs) {
            Image(systemName: systemImage).font(.caption).foregroundStyle(tint)
                .accessibilityHidden(true)
            Text(text).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct PowerBar: View {
    @ObservedObject var store: PRLStore
    let watts: Double
    var body: some View {
        let budget = max(store.powerBudgetW, 1)
        let util = watts / budget
        VStack(alignment: .leading, spacing: Pearl.Space.sm) {
            HStack {
                PearlSectionHeader(Loc("机柜功耗"), systemImage: "bolt.fill",
                                   gradient: util > 1 ? Pearl.negative : Pearl.positive)
                Spacer()
                Text("\(f(watts,0)) W / \(f(budget,0)) W  (\(f(util*100,0))%)")
                    .font(.headline).monospacedDigit().foregroundColor(util > 1 ? .red : .primary)
            }
            ProgressView(value: min(util, 1))
                .tint(util > 1 ? .red : (util > 0.85 ? .orange : .green))
                .scaleEffect(x: 1, y: 2.2, anchor: .center)
                .padding(.vertical, 6)
            HStack {
                Text(Loc("机柜预算")).font(.callout).foregroundColor(.secondary)
                Spacer()
                Stepper(value: $store.powerBudgetW, in: 500...30000, step: 500) {
                    Text(f(store.powerBudgetW, 0) + " W").font(.callout.monospacedDigit())
                }.fixedSize()
            }
            if util > 1 {
                Label(Loc("超过机柜预算 %@W，需降功耗或减卡", f(watts-budget,0)), systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundColor(.red)
            }
        }
        .pearlCard()
    }
}

// MARK: - 行情趋势图

/// One card under the 行情 stat row that charts the headline metrics over time:
/// 币价 (real SafeTrade daily candles); 全网算力 MEASURED from sampled blocks (难度 × 2^48 ÷
/// 实测出块时间 — the same series as the 全网走势 chart); 单位日产 and 难度 from the
/// difficulty now and 24h / 3d / 7d back (applyDifficultyTrend). Pick the metric with the segmented control.
struct MarketTrendCard: View {
    @ObservedObject var store: PRLStore
    @Binding var metric: Metric
    @State private var windowDays = 30
    /// The last 7 days of sampled blocks (shared with the 全网走势 chart's cache).
    @State private var week: [ChainSample] = []

    enum Metric: String, CaseIterable, Identifiable {
        case price = "币价", hashrate = "全网算力", perUnit = "单位日产", difficulty = "难度"
        var id: String { rawValue }
    }
    private struct HRPoint: Identifiable { let id = UUID(); let x: Double; let label: String; let value: Double }

    var body: some View {
        VStack(alignment: .leading, spacing: Pearl.Space.sm) {
            Picker(Loc("指标"), selection: $metric) {
                ForEach(Metric.allCases) { Text(Loc($0.rawValue)).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden()
            switch metric {
            case .price:      priceTrend
            case .hashrate:   hashrateTrend
            case .perUnit:    perUnitTrend
            case .difficulty: difficultyTrend
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .pearlCard()
        .task(id: metric) {
            guard metric == .hashrate, week.isEmpty else { return }
            if let s = await ChainHistory.shared.samples(for: .d7) { week = s }
        }
    }

    // MARK: 币价走势（SafeTrade 日线）

    @ViewBuilder private var priceTrend: some View {
        let data = Array(store.priceHistory.suffix(windowDays))
        if data.count < 2 {
            placeholder(Loc("加载币价走势…"))
        } else {
            let firstP = data.first!.close, lastP = data.last!.close
            let up = lastP >= firstP
            let color = up ? Color.green : Color.red
            let lo = data.map(\.low).min() ?? lastP
            let hi = data.map(\.high).max() ?? lastP
            let pad = max((hi - lo) * 0.08, 0.0001)
            let pct = firstP > 0 ? (lastP / firstP - 1) * 100 : .nan

            Chart(data) { c in
                AreaMark(x: .value("日期", c.time), y: .value("价格", c.close))
                    .foregroundStyle(.linearGradient(colors: [color.opacity(0.28), color.opacity(0.02)],
                                                     startPoint: .top, endPoint: .bottom))
                    .interpolationMethod(.monotone)
                LineMark(x: .value("日期", c.time), y: .value("价格", c.close))
                    .foregroundStyle(color).lineStyle(StrokeStyle(lineWidth: 2))
                    .interpolationMethod(.monotone)
            }
            .chartYScale(domain: (lo - pad)...(hi + pad))
            .chartYAxis { AxisMarks(values: .automatic(desiredCount: 3)) }
            .chartXAxis { AxisMarks(values: .automatic(desiredCount: 4)) }
            .frame(height: 180)
            // Clip to the plot frame: the area-fill gradient (monotone) overshoots
            // far below its frame and, with no clipping on the card, bled all the way
            // down into the next section. Containing it here stops the leak.
            .clipped()

            Picker(Loc("窗口"), selection: $windowDays) {
                Text(Loc("7天")).tag(7); Text(Loc("30天")).tag(30); Text(Loc("90天")).tag(90)
            }
            .pickerStyle(.segmented).labelsHidden()

            HStack(spacing: 10) {
                Text(Loc("%@天 %@", "\(windowDays)", pctSigned(pct, 1)))
                    .font(.callout.bold()).foregroundColor(up ? .green : .red)
                    .fixedSize(horizontal: true, vertical: false)
                Text(Loc("最高 $%@ · 最低 $%@", f(hi, 4), f(lo, 4)))
                    .font(.caption).foregroundColor(.secondary)
                    .lineLimit(1).minimumScaleFactor(0.7)
                Spacer(minLength: 0)
            }
        }
    }

    // MARK: 全网算力（区块实测）/ 单位日产（难度快照推导）

    /// NOT difficulty-scaled: 现值 × diffₓ/diffNow assumes the block time never moves, and it
    /// moves a lot (144s…364s within one month) — that line was the difficulty curve relabelled,
    /// and could climb while the 全网走势 chart right below it fell.
    @ViewBuilder private var hashrateTrend: some View {
        let c = store.cfg
        diffTrend(points: measuredHashPoints(c),
                  color: .orange, digits: 2, unit: "EH/s",
                  empty: store.liveReady ? Loc("暂无算力趋势数据") : Loc("联网后显示算力趋势"))
    }

    /// 7天前 / 3天前 / 24h from the measured block samples (the sample nearest each mark, if one
    /// lies within half a day of it), then 现在 = the headline figure above.
    private func measuredHashPoints(_ c: Config) -> [HRPoint] {
        guard week.count >= 2, c.nethashEH > 0 else { return [] }
        let hs = ChainHistory.hashrates(week)
        let now = Date()
        func at(daysAgo: Double) -> Double? {
            let target = now.addingTimeInterval(-daysAgo * 86_400)
            guard let i = week.indices.min(by: {
                abs(week[$0].time.timeIntervalSince(target)) < abs(week[$1].time.timeIntervalSince(target))
            }), abs(week[i].time.timeIntervalSince(target)) < 43_200, hs[i] > 0 else { return nil }
            return hs[i] / 1e18
        }
        var pts: [HRPoint] = []
        if let v = at(daysAgo: 7) { pts.append(.init(x: -7, label: Loc("7天前"), value: v)) }
        if let v = at(daysAgo: 3) { pts.append(.init(x: -3, label: Loc("3天前"), value: v)) }
        if let v = at(daysAgo: 1) { pts.append(.init(x: -1, label: Loc("24h"), value: v)) }
        pts.append(.init(x: 0, label: Loc("现在"), value: c.nethashEH))
        return pts.count >= 2 ? pts : []
    }

    @ViewBuilder private var perUnitTrend: some View {
        let c = store.cfg
        // 单位日产 ∝ 1/难度：难度上升它下降，故用 inverse 推导历史点。
        // 与上方卡片同口径：每 P(=1000 TH)·天，故 base ×1000（各历史点按比例同步缩放）。
        diffTrend(points: diffPoints(c, base: c.perUnit * 1000, inverse: true),
                  color: .blue, digits: 2, unit: Loc("PRL/P·天"),
                  empty: store.liveReady ? Loc("暂无出币趋势数据") : Loc("联网后显示出币趋势"))
    }

    @ViewBuilder private var difficultyTrend: some View {
        let c = store.cfg
        // base = diffNow/1e6 → val(diffₓ) = diffₓ/1e6，即各快照难度本身（单位 M）。
        diffTrend(points: diffPoints(c, base: c.diffNow / 1e6, inverse: false),
                  color: .purple, digits: 2, unit: Loc("难度 (M)"),
                  empty: store.liveReady ? Loc("暂无难度趋势数据") : Loc("联网后显示难度趋势"))
    }

    /// Shared 4-point line chart (算力 / 单位日产 / 难度).
    @ViewBuilder private func diffTrend(points pts: [HRPoint], color: Color, digits: Int,
                                        unit: String, empty: String) -> some View {
        if pts.count < 2 {
            placeholder(empty)
        } else {
            let vals = pts.map(\.value)
            let lo = vals.min() ?? 0, hi = vals.max() ?? 1
            let pad = max((hi - lo) * 0.25, hi * 0.04)
            let first = pts.first!.value, last = pts.last!.value
            let pct = first > 0 ? (last / first - 1) * 100 : .nan
            Chart(pts) { p in
                LineMark(x: .value("时间", p.x), y: .value("数值", p.value))
                    .foregroundStyle(color).lineStyle(StrokeStyle(lineWidth: 2))
                    .interpolationMethod(.monotone)
                PointMark(x: .value("时间", p.x), y: .value("数值", p.value))
                    .foregroundStyle(color).symbolSize(60)
                    .annotation(position: .top, spacing: 2) {
                        Text(f(p.value, digits)).font(.caption2.monospacedDigit()).foregroundColor(.secondary)
                    }
            }
            .chartYScale(domain: (lo - pad)...(hi + pad))
            // Axis labels hang right of their tick, so the last one ("现在", up to
            // "Sekarang") needs its own width of room past x = 0 or it gets clipped.
            .chartXScale(domain: -7.4...0,
                         range: .plotDimension(endPadding: captionWidth(pts.last!.label) + 2))
            .chartXAxis {
                AxisMarks(values: pts.map(\.x)) { value in
                    if let x = value.as(Double.self), let p = pts.first(where: { $0.x == x }) {
                        AxisValueLabel { Text(p.label).font(.caption2) }
                    }
                    AxisGridLine()
                }
            }
            .chartYAxis(.hidden)
            .frame(height: 180)
            .clipped()

            Text(Loc("%@ · %@→现在 %@", unit, pts.first!.label, pctSigned(pct, 1)))
                .font(.caption).foregroundColor(.secondary)
        }
    }

    /// 4-point trend from the difficulty now and 24h / 3天 / 7天 back (diff24/3/7 are the difficulty
    /// at those times, not window means — see applyDifficultyTrend).
    /// 算力 ∝ 难度、单位日产 ∝ 1/难度，所以历史点 = 现值 × (diffₓ/diffNow)（inverse 时取倒数）；
    /// "现在" 点恰好等于上方卡片的数值。x = 天偏移（过去 → 0）。
    private func diffPoints(_ c: Config, base: Double, inverse: Bool) -> [HRPoint] {
        guard c.hasDiffTrend, c.diffNow > 0, base > 0 else { return [] }
        func val(_ diff: Double) -> Double? {
            guard diff > 0 else { return nil }
            return inverse ? base * c.diffNow / diff : base * diff / c.diffNow
        }
        var pts: [HRPoint] = []
        if let v = val(c.diff7)  { pts.append(.init(x: -7, label: Loc("7天前"), value: v)) }
        if let v = val(c.diff3)  { pts.append(.init(x: -3, label: Loc("3天前"), value: v)) }
        if let v = val(c.diff24) { pts.append(.init(x: -1, label: Loc("24h"), value: v)) }
        pts.append(.init(x: 0, label: Loc("现在"), value: base))
        return pts
    }

    private func placeholder(_ text: String) -> some View {
        Text(text).font(.caption).foregroundColor(.secondary)
            .frame(maxWidth: .infinity, minHeight: 180, maxHeight: 180)
    }

    /// Rendered width of `s` in the caption2 font the axis labels use.
    private func captionWidth(_ s: String) -> CGFloat {
        #if os(iOS)
        let font = UIFont.preferredFont(forTextStyle: .caption2)
        #else
        let font = NSFont.preferredFont(forTextStyle: .caption2)
        #endif
        return ceil((s as NSString).size(withAttributes: [.font: font]).width)
    }
}

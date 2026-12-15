import SwiftUI

// MARK: - 我的设备
//
// Read first, edit on tap: a summary card (daily net profit up front), then the devices —
// one card per group (a site with its own power pricing), with the group's terms and what
// it nets in the card's header, and a last card for the devices in no group. Every control
// lives in an editor sheet (the device's, or the group's from its header), so the list
// isn't a wall of steppers and each red action sits inside its editor.

struct DevicesSection: View {
    @ObservedObject var store: PRLStore
    @State private var askSync = false
    @State private var askNoWatch = false
    @State private var editing: DeviceEditTarget?
    @State private var editingGroup: GroupEditTarget?

    var body: some View {
        let fl = store.fleet()
        ScrollViewReader { proxy in
        ScrollView {
            VStack(alignment: .leading, spacing: Pearl.Space.lg) {
                if store.devices.isEmpty {
                    emptyState
                } else {
                    summary(fl)
                    listHeader
                    if store.groups.isEmpty {
                        deviceCard(store.devices)
                    } else {
                        ForEach(store.groups) { g in groupCard(g) }
                        let loose = store.devices(in: nil)
                        if !loose.isEmpty { ungroupedCard(loose) }
                    }
                    newGroupButton
                }
                // Anchor the very bottom so adding a device can scroll to it.
                Color.clear.frame(height: 1).id("devices-bottom")
            }
            .padding(Pearl.Space.screen)
            .frame(maxWidth: 720)
            .frame(maxWidth: .infinity)
        }
        // When a device is added, jump to the bottom so the new row is visible.
        .onChange(of: store.devices.count) { old, new in
            guard new > old else { return }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(60))
                withAnimation(.snappy) { proxy.scrollTo("devices-bottom", anchor: .bottom) }
            }
        }
        // First time in 我的设备 this launch, with pool watches set up but nothing
        // synced yet → directly ask whether to pull the miners in as devices. With synced
        // devices, bring their 24h hashrates up to date.
        .onAppear {
            if !store.didOfferSync, store.poolWatchCount > 0, !store.hasSyncedDevices {
                store.didOfferSync = true
                askSync = true
            }
            store.refreshSyncedHashrates()
        }
        .alert(Loc("同步矿池矿机为设备？"), isPresented: $askSync) {
            Button(Loc("一键同步")) { store.syncFromPools() }
            Button(Loc("暂不"), role: .cancel) {}
        } message: {
            Text(Loc("检测到 %@ 个矿池监控，可按 24h 算力一键把矿机同步成设备。", "\(store.poolWatchCount)"))
        }
        // Sync tapped with no pool watches set up — point at the add-watch flow.
        .alert(Loc("还没有可同步的矿池监控"), isPresented: $askNoWatch) {
            Button(Loc("知道了"), role: .cancel) {}
        } message: {
            Text(Loc("先到「我的监控」添加你的矿池和挖矿地址；再回到「我的设备」点『从矿池同步』，即可一键把矿机同步成设备。"))
        }
        .sheet(item: $editing) { target in
            DeviceEditor(store: store, id: target.id)
        }
        .sheet(item: $editingGroup) { target in
            GroupEditor(store: store, id: target.id)
        }
        }
    }

    /// Sync asks first (askSync); with no pool watches it says where to add one (askNoWatch).
    private func requestSync() {
        if store.poolWatchCount > 0 { askSync = true } else { askNoWatch = true }
    }

    /// A new device goes straight into its editor: picking its card is the next step anyway.
    private func addDevice() {
        let dev = Device(name: Loc("新设备"), gpu: "RTX 5080", count: 1)
        store.devices.append(dev)
        editing = DeviceEditTarget(id: dev.id)
    }

    /// A new group opens its editor: its pricing and devices are set there.
    private func addGroup() {
        let g = store.addGroup(name: Loc("新分组"))
        editingGroup = GroupEditTarget(id: g.id)
    }

    // MARK: Empty

    /// No devices yet: the two ways to get some. Before any pool watch exists, one line says
    /// where syncing gets its miners from.
    private var emptyState: some View {
        VStack(spacing: Pearl.Space.md) {
            Image(systemName: "cpu")
                .font(.system(size: 44, weight: .semibold))
                .foregroundStyle(Pearl.accent)
                .padding(.bottom, Pearl.Space.xs)
                .accessibilityHidden(true)
            if store.poolWatchCount == 0 {
                Text(Loc("先在「我的监控」添加矿池，再一键同步矿机"))
                    .font(.subheadline).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2).minimumScaleFactor(0.85)
            }
            Button(action: requestSync) {
                HStack(spacing: Pearl.Space.xs) {
                    if store.syncing { ProgressView().controlSize(.small) }
                    else { Image(systemName: "tray.and.arrow.down") }
                    Text(Loc("从矿池同步"))
                }
            }
            .buttonStyle(.pearl)
            .disabled(store.syncing)
            .help(Loc("从矿池同步：按 24h 算力把矿机同步成设备"))
            Button(action: addDevice) {
                Label(Loc("添加设备"), systemImage: "plus")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered).controlSize(.large)
        }
        .frame(maxWidth: 420)
        .frame(maxWidth: .infinity)
        .pearlCard(padding: Pearl.Space.lg, radius: Pearl.Radius.md)
    }

    // MARK: Summary

    /// The figure that matters first — what the fleet nets a day — then the rest in one row.
    private func summary(_ fl: Fleet) -> some View {
        let fx = store.cfg.fx
        return VStack(alignment: .leading, spacing: Pearl.Space.md) {
            VStack(alignment: .leading, spacing: 2) {
                Text(Loc("日净利")).font(.subheadline).foregroundStyle(.secondary)
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(money(fl.netDay * fx, 1))
                        .font(.system(.largeTitle, design: .rounded).weight(.bold))
                        .foregroundStyle(profitColor(fl.netDay))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                    Text(Loc("/天")).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            Divider()
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: Pearl.Space.md, alignment: .leading)],
                      alignment: .leading, spacing: Pearl.Space.sm) {
                stat(Loc("算力"), formatHashrate(fl.pearl * 1e12))
                stat(Loc("显卡"), Loc("%@ 张", "\(fl.cards)"))
                if fl.watts > 0 { stat(Loc("自有功耗"), f(fl.watts, 0) + " W") }
                if fl.powerDay > 0 { stat(Loc("日电费"), money(fl.powerDay * fx, 1)) }
                if fl.hostingDay > 0 { stat(Loc("托管费"), money(fl.hostingDay * fx, 1)) }
                if fl.rentDay > 0 { stat(Loc("日租金"), money(fl.rentDay * fx, 1)) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .pearlCard(padding: Pearl.Space.lg, radius: Pearl.Radius.md)
    }

    private func stat(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.headline).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.75)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: List

    /// How many, then the two ways to add more — sync (the usual one) and by hand.
    private var listHeader: some View {
        HStack(spacing: Pearl.Space.md) {
            Text(Loc("%@ 台", "\(store.devices.count)"))
                .font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            Spacer(minLength: Pearl.Space.xs)
            Button(action: requestSync) {
                HStack(spacing: 4) {
                    if store.syncing { ProgressView().controlSize(.mini) }
                    else { Image(systemName: "tray.and.arrow.down") }
                    Text(Loc("从矿池同步"))
                }
            }
            .disabled(store.syncing)
            .help(Loc("从矿池同步：按 24h 算力把矿机同步成设备"))
            Button(action: addDevice) { Label(Loc("添加"), systemImage: "plus") }
                .accessibilityLabel(Loc("添加设备"))
        }
        .buttonStyle(.borderless)
        .font(.subheadline.weight(.medium))
        .tint(Pearl.accent)
        .lineLimit(1)
    }

    /// Below the cards: groups are where a site's own power price lives.
    private var newGroupButton: some View {
        Button(action: addGroup) {
            Label(Loc("新建分组"), systemImage: "folder.badge.plus")
                .font(.subheadline.weight(.medium))
                .frame(maxWidth: .infinity)
                .padding(.vertical, Pearl.Space.sm)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .tint(Pearl.accent)
        .background(
            RoundedRectangle(cornerRadius: Pearl.Radius.md, style: .continuous)
                .strokeBorder(Pearl.surfaceEdge, style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
        )
    }

    /// One card of device rows.
    private func deviceCard(_ devs: [Device]) -> some View {
        rows(devs).pearlCard(padding: 0, radius: Pearl.Radius.md)
    }

    @ViewBuilder private func rows(_ devs: [Device]) -> some View {
        let effPU = store.effPerUnit(myHashPearl: store.fleet().pearl)
        VStack(spacing: 0) {
            ForEach(devs) { dev in
                if dev.id != devs.first?.id {
                    Divider().padding(.leading, Pearl.Space.md)
                }
                Button { editing = DeviceEditTarget(id: dev.id) } label: {
                    DeviceListRow(store: store, dev: dev, effPU: effPU)
                }
                .buttonStyle(.plain)
                .contextMenu { rowMenu(dev) }
            }
        }
    }

    @ViewBuilder private func rowMenu(_ dev: Device) -> some View {
        Button { editing = DeviceEditTarget(id: dev.id) } label: { Label(Loc("编辑"), systemImage: "pencil") }
        if !store.groups.isEmpty {
            let current = store.group(of: dev)?.id
            Menu {
                ForEach(store.groups) { g in
                    Button { store.move([dev.id], to: g.id) } label: {
                        if current == g.id { Label(g.name, systemImage: "checkmark") } else { Text(g.name) }
                    }
                }
                Button { store.move([dev.id], to: nil) } label: {
                    if current == nil { Label(Loc("未分组"), systemImage: "checkmark") } else { Text(Loc("未分组")) }
                }
            } label: { Label(Loc("移到分组"), systemImage: "folder") }
        }
        Button(role: .destructive) { store.removeDevice(dev.id) } label: {
            Label(Loc("删除"), systemImage: "trash")
        }
    }

    /// A group: its terms and what it nets, then its devices. The header opens its editor.
    private func groupCard(_ g: DeviceGroup) -> some View {
        let fl = store.fleet(group: g.id)
        let devs = store.devices(in: g.id)
        return VStack(spacing: 0) {
            Button { editingGroup = GroupEditTarget(id: g.id) } label: {
                GroupHeader(store: store, title: g.name, terms: store.groupTerms(g), fleet: fl,
                            budget: g.budgetW, watts: store.groupWatts(g.id), chevron: true)
            }
            .buttonStyle(.plain)
            .accessibilityHint(Loc("编辑分组"))
            if !devs.isEmpty {
                Divider()
                rows(devs)
            }
        }
        .pearlCard(padding: 0, radius: Pearl.Radius.md)
    }

    /// The devices in no group, priced at the 参数 page's 电价.
    private func ungroupedCard(_ devs: [Device]) -> some View {
        VStack(spacing: 0) {
            GroupHeader(store: store, title: Loc("未分组"), terms: store.groupTerms(nil),
                        fleet: store.fleet(group: nil), budget: nil, watts: 0, chevron: false)
            Divider()
            rows(devs)
        }
        .pearlCard(padding: 0, radius: Pearl.Radius.md)
    }

    private func money(_ v: Double, _ digits: Int) -> String {
        (v < 0 ? "-" : "") + store.localSymbol + f(abs(v), digits)
    }
}

/// Which device the editor sheet is open on.
private struct DeviceEditTarget: Identifiable { let id: UUID }
/// Which group the editor sheet is open on.
private struct GroupEditTarget: Identifiable { let id: UUID }

extension PRLStore {
    /// A group's terms in a few words — "免电费 · ¥3000/月", "¥0.35/kWh · ¥50/卡·月" — or,
    /// for the ungrouped devices (nil), the default price they pay.
    func groupTerms(_ g: DeviceGroup?) -> String {
        let defaultRate = localSymbol + f(cfg.elec * cfg.fx, cfg.elec * cfg.fx >= 1 ? 2 : 3) + "/kWh"
        guard let g else { return defaultRate }
        var parts: [String] = []
        switch g.power {
        case .standard: parts.append(defaultRate)
        case .free:     parts.append(Loc("免电费"))
        case .perKWh:   let v = groupKWhLocal(g); parts.append(localSymbol + f(v, v >= 1 ? 2 : 3) + "/kWh")
        }
        if g.fee != .none {
            let v = groupFeeLocal(g)
            parts.append(localSymbol + f(v, v >= 100 ? 0 : 2) + g.fee.unit)
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Group header

/// A group card's header: name, terms, what the group nets a day and, with a budget, how
/// much of it its owned rigs draw.
private struct GroupHeader: View {
    @ObservedObject var store: PRLStore
    let title: String
    let terms: String
    let fleet: Fleet
    let budget: Double?
    let watts: Double
    let chevron: Bool

    var body: some View {
        let net = fleet.netDay * store.cfg.fx
        VStack(alignment: .leading, spacing: Pearl.Space.xs) {
            HStack(spacing: Pearl.Space.sm) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline).lineLimit(1)
                    Text(terms).font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: Pearl.Space.sm)
                if fleet.devices > 0 {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text((net < 0 ? "-" : "") + store.localSymbol + f(abs(net), 1))
                            .font(.headline).monospacedDigit()
                            .foregroundStyle(profitColor(net))
                        Text(Loc("/天")).font(.caption2).foregroundStyle(.tertiary)
                    }
                }
                // Hidden when the header opens nothing, so its figure lines up with the rows'.
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                    .opacity(chevron ? 1 : 0)
                    .accessibilityHidden(true)
            }
            if let budget, budget > 0 {
                let util = watts / budget
                HStack(spacing: Pearl.Space.xs) {
                    ProgressView(value: min(util, 1))
                        .tint(util > 1 ? .red : (util > 0.85 ? .orange : .green))
                    Text(f(watts / 1000, 1) + " / " + f(budget / 1000, 1) + " kW")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(util > 1 ? .red : .secondary)
                        .fixedSize()
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.horizontal, Pearl.Space.md)
        .padding(.vertical, Pearl.Space.sm)
        .contentShape(Rectangle())
    }
}

// MARK: - Row

/// One device in the list: name (and 租用), what it runs on, and its daily net.
private struct DeviceListRow: View {
    @ObservedObject var store: PRLStore
    let dev: Device
    let effPU: Double

    var body: some View {
        let net = store.deviceEcon(dev, perUnit: effPU).net * Double(dev.count) * store.cfg.fx
        HStack(spacing: Pearl.Space.sm) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(dev.name).font(.body.weight(.semibold)).lineLimit(1)
                    if dev.rented { PearlBadge(text: Loc("租用"), tint: .orange) }
                }
                detail
            }
            Spacer(minLength: Pearl.Space.sm)
            VStack(alignment: .trailing, spacing: 2) {
                Text((net < 0 ? "-" : "") + store.localSymbol + f(abs(net), 1))
                    .font(.body.weight(.semibold)).monospacedDigit()
                    .foregroundStyle(profitColor(net))
                Text(Loc("/天")).font(.caption2).foregroundStyle(.tertiary)
            }
            Image(systemName: "chevron.right")
                .font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, Pearl.Space.md)
        .padding(.vertical, Pearl.Space.sm)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    /// Synced rigs: their measured hashrate and the chip behind the cost figures (orange
    /// when none is set). Hand-added ones: card × count. Either way, hours if not all day.
    @ViewBuilder private var detail: some View {
        HStack(spacing: 4) {
            if dev.synced {
                Image(systemName: "link").foregroundStyle(.green).font(.caption2)
                Text(formatHashrate((dev.customPearl ?? 0) * 1e12))
                Text(verbatim: "·")
                if dev.gpu.isEmpty {
                    Text(Loc("未设芯片")).foregroundStyle(.orange)
                } else {
                    Text(dev.gpu)
                }
            } else {
                Text(dev.gpu)
                Text(Loc("× %@", "\(dev.count)"))
            }
            if dev.hoursPerDay < 24 {
                Text(verbatim: "· " + f(dev.hoursPerDay, 0) + "h")
            }
        }
        .font(.caption).foregroundStyle(.secondary)
        .monospacedDigit()
        .lineLimit(1)
    }
}

// MARK: - Device editor

/// Everything about one device, as a form: what it is, where it runs, how it runs, what it
/// nets — and the device's delete.
private struct DeviceEditor: View {
    @ObservedObject var store: PRLStore
    let id: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingDelete = false
    /// The device as last seen, so the sheet can still draw while it closes after a delete.
    @State private var last: Device?

    private var dev: Binding<Device> {
        Binding(
            get: { store.devices.first { $0.id == id } ?? last ?? Device(name: "", gpu: "", count: 1) },
            set: { nv in
                if let i = store.devices.firstIndex(where: { $0.id == id }) { store.devices[i] = nv }
            })
    }

    private var groupBinding: Binding<UUID?> {
        Binding(get: { store.group(of: dev.wrappedValue)?.id },
                set: { store.move([id], to: $0) })
    }

    var body: some View {
        let d = dev.wrappedValue
        let effPU = store.effPerUnit(myHashPearl: store.fleet().pearl)
        let econ = store.deviceEcon(d, perUnit: effPU)
        let n = Double(d.count), fx = store.cfg.fx
        let net = econ.net * n * fx
        NavigationStack {
            Form {
                Section {
                    LabeledContent(Loc("名称")) {
                        TextField(Loc("名称"), text: dev.name)
                            .labelsHidden()
                            .multilineTextAlignment(.trailing)
                            #if os(iOS)
                            .autocorrectionDisabled()
                            #endif
                    }
                    if !store.groups.isEmpty {
                        Picker(Loc("分组"), selection: groupBinding) {
                            Text(Loc("未分组")).tag(UUID?.none)
                            ForEach(store.groups) { Text($0.name).tag(UUID?.some($0.id)) }
                        }
                    }
                }

                Section {
                    if d.synced {
                        LabeledContent(Loc("算力"), value: "24h " + formatHashrate((d.customPearl ?? 0) * 1e12))
                        // The ⓘ sits in the row's label, outside the menu picker it explains.
                        LabeledContent {
                            Picker(Loc("芯片"), selection: dev.gpu) {
                                Text(Loc("未设")).tag("")
                                ForEach(GPUS) { Text($0.name).tag($0.name) }
                            }
                            .labelsHidden()
                        } label: {
                            HStack(spacing: 4) {
                                Text(Loc("芯片"))
                                if let g = gpu(d.gpu) {
                                    PearlInfoTip(Loc("≈ %@× %@（矿池实测算力 ÷ 该芯片算力，用于估租金/成本）", f(store.devCards(d), 2), g.name),
                                                 title: Loc("芯片"))
                                } else {
                                    PearlInfoTip(Loc("未设芯片 → 电费按能效估算，租金 / 硬件成本无法计算"),
                                                 title: Loc("芯片"), tint: .orange)
                                }
                            }
                        }
                    } else {
                        Picker(Loc("显卡"), selection: dev.gpu) {
                            ForEach(GPUS) { Text($0.name).tag($0.name) }
                        }
                        Stepper(value: dev.count, in: 1...256) {
                            LabeledContent(Loc("数量"), value: "\(d.count)")
                        }
                    }
                }

                Section {
                    LabeledContent {
                        Picker(Loc("类型"), selection: dev.rented) {
                            Text(Loc("自有")).tag(false)
                            Text(Loc("租用")).tag(true)
                        }
                        .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 180)
                    } label: {
                        HStack(spacing: 4) {
                            Text(Loc("类型"))
                            PearlInfoTip(store.sym(Loc("提示：自动保存。每台可选『自有』(付电费+计硬件成本) 或『租用』(按 ¥/小时 付租，全包价不另计电费/功率)。『可用h』= 每天实际挖矿小时，按比例缩放出币/电费/租金。租金单价可在此逐台调，默认值在【显卡对比】选中卡后设。")),
                                         title: Loc("类型"))
                        }
                    }
                    Stepper(value: dev.hoursPerDay, in: 0...24, step: 1) {
                        LabeledContent(Loc("每天挖矿时长"), value: f(d.hoursPerDay, 0) + "h")
                    }
                    if d.rented { rentRow(d) } else { powerRow(d) }
                }

                Section {
                    LabeledContent(Loc("日净利")) {
                        Text(money(net)).monospacedDigit().foregroundStyle(profitColor(net))
                    }
                    if !d.rented {
                        LabeledContent(Loc("日电费"), value: money(econ.power * n * fx))
                        if econ.hosting > 0 {
                            LabeledContent(Loc("托管费"), value: money(econ.hosting * n * fx))
                        }
                        if d.count > 1 {
                            LabeledContent(Loc("自有功耗"), value: f(store.devWatts(d) * n, 0) + " W")
                        }
                    }
                }

                Section {
                    Button(Loc("删除设备"), role: .destructive) { confirmingDelete = true }
                        .frame(maxWidth: .infinity)
                }
            }
            .formStyle(.grouped)
            .navigationTitle(d.name)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(Loc("完成")) { dismiss() }
                }
                .noGlassBackground()
            }
            .confirmationDialog(Loc("删除设备"), isPresented: $confirmingDelete, titleVisibility: .visible) {
                Button(Loc("删除"), role: .destructive) {
                    last = d
                    store.removeDevice(id)
                    dismiss()
                }
                Button(Loc("取消"), role: .cancel) {}
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 460)
        #endif
        .onAppear { last = store.devices.first { $0.id == id } }
    }

    private func money(_ v: Double) -> String { (v < 0 ? "-" : "") + store.localSymbol + f(abs(v), 1) }

    /// The power draw: the chip's estimate until the user types their own (a card's for a
    /// hand-added device, the whole rig's for a synced one). Orange = their own; 用默认 puts
    /// the estimate back.
    private func powerRow(_ d: Device) -> some View {
        let watts = Binding(get: { dev.wrappedValue.watts ?? store.defaultWatts(dev.wrappedValue) },
                            set: { nv in dev.wrappedValue.watts = nv.isFinite ? min(1e7, max(0, nv)) : nil })
        let unit = d.synced || d.count == 1 ? "W" : Loc("W/卡")
        return HStack(spacing: Pearl.Space.xs) {
            Text(Loc("功耗"))
            if d.watts != nil {
                Button { dev.wrappedValue.watts = nil } label: { Text(Loc("用默认")).font(.caption) }
                    .buttonStyle(.borderless)
            }
            Spacer(minLength: Pearl.Space.xs)
            TextField("0", value: watts, format: .number.precision(.fractionLength(0)))
                .labelsHidden()
                .multilineTextAlignment(.trailing)
                .textFieldStyle(.roundedBorder)
                .monospacedDigit()
                .foregroundStyle(d.watts != nil ? .orange : .primary)
                .frame(width: 80)
                #if os(iOS)
                .keyboardType(.numberPad)
                #endif
                .accessibilityLabel(Loc("功耗") + " " + unit)
            Text(unit).foregroundStyle(.secondary)
        }
    }

    /// Hourly rent, typed or stepped (stored as daily = hourly × 24; earnings scale with
    /// the hours above). Orange = overriding the chip's default; 用默认 puts it back.
    private func rentRow(_ d: Device) -> some View {
        let hourly = Binding(get: { store.devRent(dev.wrappedValue) / 24 },
                             set: { nv in
                                 var v = dev.wrappedValue
                                 v.rentDaily = max(0, nv) * 24; v.rentCurrency = nil; v.rentFX = nil
                                 dev.wrappedValue = v
                             })
        return HStack(spacing: Pearl.Space.xs) {
            Text(Loc("租金"))
            if d.rentDaily != nil {
                Button { dev.wrappedValue.rentDaily = nil } label: { Text(Loc("用默认")).font(.caption) }
                    .buttonStyle(.borderless)
            }
            Spacer(minLength: Pearl.Space.xs)
            Text(store.localSymbol).foregroundStyle(.secondary)
            TextField("0", value: hourly, format: .number.precision(.fractionLength(0...2)))
                .labelsHidden()
                .multilineTextAlignment(.trailing)
                .textFieldStyle(.roundedBorder)
                .monospacedDigit()
                .foregroundStyle(d.rentDaily != nil ? .orange : .primary)
                .frame(width: 64)
                #if os(iOS)
                .keyboardType(.decimalPad)
                #endif
                .accessibilityLabel(Loc("租金") + " " + store.localSymbol + Loc("/小时"))
            Text(Loc("/小时")).foregroundStyle(.secondary)
            Stepper(value: hourly, in: 0...100000, step: 0.5) { EmptyView() }
                .labelsHidden().fixedSize()
        }
    }
}

// MARK: - Group editor

/// A group, as a form: its name, how its rigs pay for power, a hosting fee, a cabinet
/// budget, which devices are in it — and the group's delete (its devices stay).
private struct GroupEditor: View {
    @ObservedObject var store: PRLStore
    let id: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingDelete = false
    @State private var last: DeviceGroup?

    private var group: Binding<DeviceGroup> {
        Binding(
            get: { store.groups.first { $0.id == id } ?? last ?? DeviceGroup(name: "") },
            set: { nv in
                if let i = store.groups.firstIndex(where: { $0.id == id }) { store.groups[i] = nv }
            })
    }

    var body: some View {
        let g = group.wrappedValue
        let fl = store.fleet(group: id)
        let net = fl.netDay * store.cfg.fx
        NavigationStack {
            Form {
                Section {
                    LabeledContent(Loc("名称")) {
                        // Capped: the account's config takes names up to 100 UTF-16 units.
                        TextField(Loc("名称"), text: Binding(get: { group.wrappedValue.name },
                                                             set: { group.wrappedValue.name = String($0.prefix(40)) }))
                            .labelsHidden()
                            .multilineTextAlignment(.trailing)
                            #if os(iOS)
                            .autocorrectionDisabled()
                            #endif
                    }
                    if fl.devices > 0 {
                        LabeledContent(Loc("日净利")) {
                            Text((net < 0 ? "-" : "") + store.localSymbol + f(abs(net), 1))
                                .monospacedDigit().foregroundStyle(profitColor(net))
                        }
                    }
                }

                Section {
                    Picker(Loc("电费"), selection: group.power) {
                        ForEach(GroupPower.allCases) { Text($0.label).tag($0) }
                    }
                    if g.power == .perKWh {
                        amountRow(Loc("电价"), unit: "/kWh", digits: 4,
                                  value: Binding(get: { store.groupKWhLocal(group.wrappedValue) },
                                                 set: { store.setGroupAmounts(id, kwh: $0) }))
                    }
                    Picker(Loc("托管费"), selection: group.fee) {
                        ForEach(GroupFee.allCases) { Text($0.label).tag($0) }
                    }
                    if g.fee != .none {
                        amountRow(Loc("金额"), unit: g.fee.unit, digits: 2,
                                  value: Binding(get: { store.groupFeeLocal(group.wrappedValue) },
                                                 set: { store.setGroupAmounts(id, fee: $0) }))
                    }
                }

                Section {
                    Toggle(Loc("机柜功耗"), isOn: Binding(
                        get: { group.wrappedValue.budgetW != nil },
                        set: { group.wrappedValue.budgetW = $0 ? (group.wrappedValue.budgetW ?? 3000) : nil }))
                    if let budget = g.budgetW {
                        Stepper(value: Binding(get: { budget }, set: { group.wrappedValue.budgetW = max(500, $0) }),
                                in: 500...200_000, step: 500) {
                            LabeledContent(Loc("机柜预算"), value: f(budget, 0) + " W")
                        }
                        let watts = store.groupWatts(id)
                        LabeledContent(Loc("自有功耗")) {
                            Text(f(watts, 0) + " W").monospacedDigit()
                                .foregroundStyle(watts > budget ? .red : .secondary)
                        }
                    }
                }

                Section(Loc("选择设备")) {
                    if store.devices.isEmpty {
                        Text(Loc("还没有设备")).foregroundStyle(.secondary)
                    }
                    ForEach(store.devices) { dv in memberRow(dv) }
                }

                Section {
                    Button(Loc("删除分组"), role: .destructive) { confirmingDelete = true }
                        .frame(maxWidth: .infinity)
                }
            }
            .formStyle(.grouped)
            .navigationTitle(g.name.isEmpty ? Loc("分组") : g.name)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(Loc("完成")) { dismiss() }
                }
                .noGlassBackground()
            }
            .confirmationDialog(Loc("删除分组"), isPresented: $confirmingDelete, titleVisibility: .visible) {
                Button(Loc("删除"), role: .destructive) {
                    last = g
                    store.deleteGroup(id)
                    dismiss()
                }
                Button(Loc("取消"), role: .cancel) {}
            } message: {
                Text(Loc("组里的设备会移到「未分组」，按默认电价计算。"))
            }
        }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 520)
        #endif
        .onAppear { last = store.groups.first { $0.id == id } }
    }

    /// An amount in the local currency: "电价   ¥ [0.35] /kWh".
    private func amountRow(_ label: String, unit: String, digits: Int, value: Binding<Double>) -> some View {
        HStack(spacing: Pearl.Space.xs) {
            Text(label)
            Spacer(minLength: Pearl.Space.xs)
            Text(store.localSymbol).foregroundStyle(.secondary)
            TextField("0", value: value, format: .number.precision(.fractionLength(0...digits)))
                .labelsHidden()
                .multilineTextAlignment(.trailing)
                .textFieldStyle(.roundedBorder)
                .monospacedDigit()
                .frame(width: 84)
                #if os(iOS)
                .keyboardType(.decimalPad)
                #endif
                .accessibilityLabel(label + " " + store.localSymbol + unit)
            Text(unit).foregroundStyle(.secondary).fixedSize()
        }
    }

    /// A device, checked when it's in this group; one in another group names it.
    private func memberRow(_ dv: Device) -> some View {
        let other = store.group(of: dv)
        let inHere = other?.id == id
        return Button {
            store.move([dv.id], to: inHere ? nil : id)
        } label: {
            HStack(spacing: Pearl.Space.sm) {
                Image(systemName: inHere ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(inHere ? Pearl.accent : Color.secondary)
                    .font(.title3)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(dv.name).foregroundStyle(.primary).lineLimit(1)
                        if dv.rented { PearlBadge(text: Loc("租用"), tint: .orange) }
                    }
                    Text(dv.synced ? formatHashrate((dv.customPearl ?? 0) * 1e12) : dv.gpu + " × \(dv.count)")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: Pearl.Space.xs)
                if let other, !inHere {
                    Text(other.name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(inHere ? .isSelected : [])
    }
}

import Foundation
import Testing
@testable import Pearl

/// 挖矿 → 我的设备 groups: sites with their own power price, a hosting fee and a budget.
@MainActor
struct DeviceGroupTests {
    private func store(_ name: String) throws -> (PRLStore, UserDefaults, String) {
        let suite = "DeviceGroupTests." + name + "." + UUID().uuidString
        let d = try #require(UserDefaults(suiteName: suite))
        d.set(true, forKey: "prl.fxManual")   // keep cfg.fx where the test puts it
        d.set(false, forKey: "prl.live")
        let s = PRLStore(defaults: d, onChange: { _ in })
        s.cfg.price = 1; s.cfg.perUnit = 0.01; s.cfg.poolFee = 0; s.cfg.elec = 0.1; s.cfg.fx = 1
        s.selfDilution = false
        return (s, d, suite)
    }

    private func close(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 1e-9 }

    @Test func freePowerAndOwnRateReplaceTheDefaultPrice() throws {
        let (s, d, suite) = try store("power"); defer { d.removePersistentDomain(forName: suite) }
        let home = Device(name: "Home", gpu: "RTX 4090", count: 1)
        let dc = Device(name: "DC", gpu: "RTX 4090", count: 1)
        let solar = Device(name: "Solar", gpu: "RTX 4090", count: 1)
        s.devices = [home, dc, solar]
        s.groups = [DeviceGroup(name: "DC", power: .perKWh, kwhPrice: 0.05, currency: "USD", members: [dc.id]),
                    DeviceGroup(name: "Solar", power: .free, members: [solar.id])]
        let kwhDay = try #require(gpu("RTX 4090")).watts / 1000 * 24
        #expect(close(s.deviceEcon(home, perUnit: 0.01).power, kwhDay * 0.1))
        #expect(close(s.deviceEcon(dc, perUnit: 0.01).power, kwhDay * 0.05))
        #expect(s.deviceEcon(solar, perUnit: 0.01).power == 0)
        // Revenue is the same everywhere; only the cost differs.
        #expect(close(s.deviceEcon(solar, perUnit: 0.01).rev, s.deviceEcon(home, perUnit: 0.01).rev))
    }

    @Test func monthlyFeeIsChargedOnceAndOnlyWithADevice() throws {
        let (s, d, suite) = try store("monthly"); defer { d.removePersistentDomain(forName: suite) }
        let a = Device(name: "A", gpu: "RTX 5090", count: 2), b = Device(name: "B", gpu: "RTX 5090", count: 3)
        let loose = Device(name: "Loose", gpu: "RTX 5080", count: 1)
        s.devices = [a, b, loose]
        let rack = DeviceGroup(name: "Rack", power: .free, fee: .monthly, feeAmount: 300, currency: "USD", members: [a.id, b.id])
        let empty = DeviceGroup(name: "Not yet", fee: .monthly, feeAmount: 999, currency: "USD")
        s.groups = [rack, empty]
        let all = s.fleet(), inRack = s.fleet(group: rack.id), rest = s.fleet(group: nil)
        #expect(close(all.hostingDay, 10))          // 300 / 30, once — not per device, not for the empty group
        #expect(close(inRack.hostingDay, 10) && inRack.powerDay == 0)
        #expect(close(all.netDay, inRack.netDay + rest.netDay + s.fleet(group: empty.id).netDay))
        #expect(s.fleet(group: empty.id).devices == 0 && s.fleet(group: empty.id).hostingDay == 0)
        #expect(close(all.costDay, all.powerDay + all.rentDay + all.hostingDay))
    }

    @Test func perCardFeeScalesWithCardsAndRentIgnoresTheSite() throws {
        let (s, d, suite) = try store("percard"); defer { d.removePersistentDomain(forName: suite) }
        let owned = Device(name: "Owned", gpu: "RTX 4090", count: 4)
        let rented = Device(name: "Cloud", gpu: "RTX 4090", count: 2, rented: true)
        let rig = Device(name: "Synced", gpu: "RTX 4090", count: 1,
                         customPearl: try #require(gpu("RTX 4090")).pearl * 2.5, sourceKey: "Kryptex|prl1x|w1")
        s.devices = [owned, rented, rig]
        s.groups = [DeviceGroup(name: "Host", power: .free, fee: .perCard, feeAmount: 60, currency: "USD",
                                members: [owned.id, rented.id, rig.id])]
        #expect(close(s.deviceEcon(owned, perUnit: 0.01).hosting * 4, 8))     // 60/30 × 4 cards
        #expect(close(s.deviceEcon(rig, perUnit: 0.01).hosting, 5))           // 2.5 card-equivalents
        let cloud = s.deviceEcon(rented, perUnit: 0.01)
        #expect(cloud.hosting == 0 && cloud.power == 0 && cloud.rent > 0)     // rent is all-in
        #expect(close(s.fleet().hostingDay, 13))
    }

    @Test func amountsTypedInTheLocalCurrencyReadBackUnchanged() throws {
        let (s, d, suite) = try store("fx"); defer { d.removePersistentDomain(forName: suite) }
        s.cfg.fx = 7.25
        let g = s.addGroup(name: "Site")
        s.setGroupAmounts(g.id, kwh: 0.35)
        s.setGroupAmounts(g.id, fee: 3000)
        let saved = try #require(s.groups.first)
        #expect(close(s.groupKWhLocal(saved), 0.35) && close(s.groupFeeLocal(saved), 3000))
        #expect(close(s.groupFeeUSD(saved), 3000 / 7.25))
        // A group entered in USD on another device is converted, not read as local money.
        let usd = DeviceGroup(name: "US", power: .perKWh, kwhPrice: 0.08, currency: "USD")
        if s.localCode != "USD" { #expect(close(s.groupKWhLocal(usd), 0.08 * 7.25)) }
    }

    @Test func aDeviceIsInOneGroupAndLeavesWhenDeleted() throws {
        let (s, d, suite) = try store("members"); defer { d.removePersistentDomain(forName: suite) }
        let a = Device(name: "A", gpu: "RTX 4090", count: 1), b = Device(name: "B", gpu: "RTX 4090", count: 1)
        s.devices = [a, b]
        let g1 = s.addGroup(name: "One"), g2 = s.addGroup(name: "Two")
        s.move([a.id, b.id], to: g1.id)
        s.move([a.id], to: g2.id)
        #expect(s.group(of: a)?.id == g2.id && s.group(of: b)?.id == g1.id)
        s.setMembers([a.id, b.id], of: g1.id)
        #expect(s.devices(in: g1.id).map(\.id) == [a.id, b.id] && s.devices(in: g2.id).isEmpty)
        s.move([b.id], to: nil)
        #expect(s.devices(in: nil).map(\.id) == [b.id])
        s.removeDevice(a.id)
        #expect(s.groups.allSatisfy { !$0.members.contains(a.id) })
        s.deleteGroup(g1.id)
        #expect(s.groups.map(\.id) == [g2.id] && s.devices.count == 1)
    }

    @Test func groupsAreSavedSyncedAndToleratedAcrossVersions() throws {
        let (s, d, suite) = try store("persist"); defer { d.removePersistentDomain(forName: suite) }
        let a = Device(name: "A", gpu: "RTX 4090", count: 1)
        s.devices = [a]
        s.groups = [DeviceGroup(name: "DC", power: .perKWh, kwhPrice: 0.4, fee: .perCard, feeAmount: 50,
                                currency: "CNY", fx: 7.2, budgetW: 6000, members: [a.id])]
        s.flushPending()
        let again = PRLStore(defaults: d, onChange: { _ in })
        #expect(again.groups == s.groups && again.group(of: a)?.name == "DC")
        // A later build's pricing mode, or a missing field, doesn't lose the group.
        let future = #"[{"id":"\#(UUID().uuidString)","name":"New","power":"solarTariff","fee":"weekly","members":[]}]"#
        let decoded = try JSONDecoder().decode([DeviceGroup].self, from: Data(future.utf8))
        #expect(decoded.first?.power == .standard && decoded.first?.fee == GroupFee.none && decoded.first?.name == "New")
        // iCloud when signed out; the account's (fleetSettings.groups) when signed in.
        #expect(CloudSync.syncedKeys.contains(PRLStore.groupsKey))
        #expect(AccountPreferences.keys.contains(PRLStore.groupsKey))
        #expect(WebLinkStore.watchedKeys.contains(PRLStore.groupsKey))
        #expect(WebSharedMerge.paths["fleetSettings.groups"] == PRLStore.groupsKey)
    }

    @Test func groupsTravelThroughTheAccountToAnotherDeviceAndBack() throws {
        let aSuite = "DeviceGroupTests.account.a." + UUID().uuidString, bSuite = "DeviceGroupTests.account.b." + UUID().uuidString
        let a = try #require(UserDefaults(suiteName: aSuite)), b = try #require(UserDefaults(suiteName: bSuite))
        defer { a.removePersistentDomain(forName: aSuite); b.removePersistentDomain(forName: bSuite) }
        let rig = Device(name: "Rack", gpu: "RTX 5090", count: 8)
        let site = DeviceGroup(name: "Data centre", power: .perKWh, kwhPrice: 0.35, fee: .perCard, feeAmount: 50,
                               currency: "CNY", fx: 7.2, budgetW: 9000, members: [rig.id])
        a.set(try JSONEncoder().encode([rig]), forKey: "prl.devices")
        a.set(try JSONEncoder().encode([site]), forKey: PRLStore.groupsKey)
        a.set("en", forKey: "app.language"); b.set("en", forKey: "app.language")
        let first = try WebSharedMerge.merge(local: WebSharedMerge.read(a), remote: WebLinkMerge.emptyConfig(lang: "en"), base: nil, now: 100)
        #expect(first.upload)
        let wire = AccountConfig.clean(first.config)
        let sent = try #require((wire["fleetSettings"] as? [String: Any])?["groups"] as? [[String: Any]])
        #expect(sent.first?["power"] as? String == "perKWh" && sent.first?["fee"] as? String == "perCard")
        #expect((sent.first?["members"] as? [String])?.map { $0.lowercased() } == [rig.id.uuidString.lowercased()])
        #expect(WebSharedMerge.validGroups(sent))
        // The other device takes them in, members and all.
        let received = try WebSharedMerge.merge(local: WebSharedMerge.read(b), remote: wire, base: nil, now: 200)
        _ = try WebSharedMerge.apply(received.native, to: b)
        #expect(PRLStore.loadGroups(b) == [site])
        // An edit there (the web, say) comes back here.
        var edited = wire, fleet = try #require(edited["fleetSettings"] as? [String: Any])
        var groups = sent; groups[0]["power"] = "free"; groups[0]["name"] = "DC (free)"
        fleet["groups"] = groups; edited["fleetSettings"] = fleet
        edited["settingsUpdated"] = 300
        let back = try WebSharedMerge.merge(local: WebSharedMerge.read(a), remote: edited, base: first.base, now: 400)
        #expect(!back.upload)
        _ = try WebSharedMerge.apply(back.native, to: a)
        #expect(PRLStore.loadGroups(a).first?.power == .free && PRLStore.loadGroups(a).first?.name == "DC (free)")
    }

    @Test func aGroupListTheWorkerWouldRefuseStaysOnTheDevice() throws {
        let ok: [String: Any] = ["id": UUID().uuidString, "name": "Site", "power": "free", "kwhPrice": 0.0, "fee": "none", "feeAmount": 0.0, "members": [String]()]
        #expect(WebSharedMerge.validGroups([ok]))
        for bad: [String: Any] in [ok.merging(["name": String(repeating: "x", count: 101)]) { $1 },
                                   ok.merging(["members": ["has space"]]) { $1 },
                                   ok.merging(["kwhPrice": -1.0]) { $1 },
                                   ok.merging(["budgetW": 0.0]) { $1 },
                                   ok.merging(["seed": "never"]) { $1 }] {
            #expect(!WebSharedMerge.validGroups([bad]))
        }
        #expect(!WebSharedMerge.validGroups([ok, ok]))   // duplicate id
        #expect(!WebSharedMerge.validGroups(Array(repeating: ok, count: 101)))
    }

    @Test func aNewWorkerJoinsItsSiblingsGroupAfterASync() throws {
        let (s, d, suite) = try store("sync"); defer { d.removePersistentDomain(forName: suite) }
        let old = Device(name: "K·w1", gpu: "RTX 4090", count: 1, customPearl: 300, sourceKey: "Kryptex|prl1abc|w1")
        let gone = Device(name: "K·w0", gpu: "RTX 4090", count: 1, customPearl: 300, sourceKey: "Kryptex|prl1abc|w0")
        let other = Device(name: "H·w9", gpu: "RTX 4090", count: 1, customPearl: 300, sourceKey: "HeroMiners|prl1zzz|w9")
        s.devices = [old, gone, other]
        let g = s.addGroup(name: "DC")
        s.move([old.id, gone.id], to: g.id)
        let previous = s.devices
        let fresh = Device(name: "K·w2", gpu: "RTX 4090", count: 1, customPearl: 280, sourceKey: "Kryptex|prl1abc|w2")
        let elsewhere = Device(name: "H·w8", gpu: "RTX 4090", count: 1, customPearl: 280, sourceKey: "HeroMiners|prl1zzz|w8")
        s.devices = [old, other, fresh, elsewhere]
        s.reconcileGroups(previous: previous)
        #expect(Set(s.groups[0].members) == [old.id, fresh.id])   // w2 joins, w0 (gone) is dropped
        #expect(s.group(of: elsewhere) == nil)
    }
}

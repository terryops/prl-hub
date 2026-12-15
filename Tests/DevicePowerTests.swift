import Foundation
import Testing
@testable import Pearl

/// 我的设备: a device's own power draw, and synced rigs' 24h hashrates kept current.
@MainActor
struct DevicePowerTests {
    private func store(_ name: String) throws -> (PRLStore, UserDefaults, String) {
        let suite = "DevicePowerTests." + name + "." + UUID().uuidString
        let d = try #require(UserDefaults(suiteName: suite))
        d.set(true, forKey: "prl.fxManual")
        d.set(false, forKey: "prl.live")
        let s = PRLStore(defaults: d, onChange: { _ in })
        s.cfg.price = 1; s.cfg.perUnit = 0.01; s.cfg.poolFee = 0; s.cfg.elec = 0.1; s.cfg.fx = 1
        s.selfDilution = false
        return (s, d, suite)
    }

    private func close(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 1e-9 }

    @Test func ownPowerReplacesTheChipEstimate() throws {
        let (s, d, suite) = try store("own"); defer { d.removePersistentDomain(forName: suite) }
        let g4090 = try #require(gpu("RTX 4090"))
        var box = Device(name: "Garage", gpu: "RTX 4090", count: 4)
        var rig = Device(name: "Peryn·rig1", gpu: "RTX 4090", count: 1, customPearl: g4090.pearl * 3,
                         sourceKey: "peryn|prl1abc|rig1")
        s.devices = [box, rig]
        // The chip's estimate: rated draw per card; a synced rig its card-equivalents.
        #expect(close(s.devWatts(box), g4090.watts) && close(s.devWatts(rig), g4090.watts * 3))
        let revBefore = s.deviceEcon(rig, perUnit: 0.01).rev

        box.watts = 380; rig.watts = 1500
        s.devices = [box, rig]
        #expect(s.devWatts(box) == 380 && s.devWatts(rig) == 1500)
        #expect(close(s.defaultWatts(rig), g4090.watts * 3))           // still what 用默认 restores
        #expect(close(s.deviceEcon(box, perUnit: 0.01).power, 380 / 1000.0 * 24 * 0.1))
        #expect(close(s.deviceEcon(rig, perUnit: 0.01).power, 1500 / 1000.0 * 24 * 0.1))
        #expect(close(s.fleet().watts, 380 * 4 + 1500))               // per card × count; the rig as a whole
        // Earnings still come from the pool's 24h hashrate, whatever the power.
        #expect(close(s.deviceEcon(rig, perUnit: 0.01).rev, revBefore))
        // A rented device pays its rent only: its power never counts.
        var cloud = Device(name: "Cloud", gpu: "RTX 4090", count: 1, rented: true); cloud.watts = 999
        #expect(s.deviceEcon(cloud, perUnit: 0.01).power == 0)
    }

    @Test func aRigThePoolCreditsNothingDrawsNothing() throws {
        let (s, d, suite) = try store("idle"); defer { d.removePersistentDomain(forName: suite) }
        var rig = Device(name: "Peryn·dead", gpu: "RTX 5090", count: 1, customPearl: 0, sourceKey: "peryn|prl1abc|dead")
        rig.watts = 600
        s.devices = [rig]
        #expect(s.devWatts(rig) == 0 && s.deviceEcon(rig, perUnit: 0.01).net == 0)
    }

    @Test func powerOverrideSurvivesStorageAndRejectsNonsense() throws {
        var dev = Device(name: "A", gpu: "RTX 5090", count: 2); dev.watts = 520
        let back = try JSONDecoder().decode(Device.self, from: JSONEncoder().encode(dev))
        #expect(back.watts == 520)
        let none = try JSONDecoder().decode(Device.self, from: JSONEncoder().encode(Device(name: "B", gpu: "RTX 5090", count: 1)))
        #expect(none.watts == nil)
        let bad = try JSONDecoder().decode(Device.self, from: Data(#"{"name":"C","gpu":"RTX 5090","count":1,"watts":-5}"#.utf8))
        #expect(bad.watts == nil)
    }

    @Test func refreshUpdatesOnlySyncedRigsItHasFiguresFor() throws {
        let manual = Device(name: "Garage", gpu: "RTX 4090", count: 2)
        var a = Device(name: "P·a", gpu: "RTX 5090", count: 1, customPearl: 500, sourceKey: "peryn|prl1abc|a")
        a.watts = 700; a.rented = false
        let b = Device(name: "P·b", gpu: "RTX 5090", count: 1, customPearl: 400, sourceKey: "peryn|prl1abc|b")
        let gone = Device(name: "P·c", gpu: "RTX 5090", count: 1, customPearl: 300, sourceKey: "peryn|prl1abc|c")
        let devs = [manual, a, b, gone]
        let next = try #require(PRLStore.withHashrates(devs, ["peryn|prl1abc|a": 520, "peryn|prl1abc|b": 0,
                                                                "peryn|prl1abc|x": 999]))
        #expect(next.map(\.id) == devs.map(\.id))
        #expect(next[1].customPearl == 520 && next[1].watts == 700 && next[1].name == "P·a")   // edits kept
        #expect(next[2].customPearl == 0)                    // listed, idle all day
        #expect(next[3].customPearl == 300)                  // not listed: unchanged
        #expect(next[0].customPearl == nil)                  // hand-added: untouched
        #expect(PRLStore.withHashrates(next, ["peryn|prl1abc|a": 520]) == nil)   // nothing new: no write
    }

    @Test func powerOverrideTravelsWithTheAccount() throws {
        let aSuite = "DevicePowerTests.a." + UUID().uuidString, bSuite = "DevicePowerTests.b." + UUID().uuidString
        let a = try #require(UserDefaults(suiteName: aSuite)), b = try #require(UserDefaults(suiteName: bSuite))
        defer { a.removePersistentDomain(forName: aSuite); b.removePersistentDomain(forName: bSuite) }
        let rig = Device(name: "Peryn·rig", gpu: "RTX 5090", count: 1, customPearl: 900, sourceKey: "Peryn|prl1x|rig")
        let box = Device(name: "Box", gpu: "RTX 4090", count: 2)
        a.set(try JSONEncoder().encode([rig, box]), forKey: "prl.devices")
        let first = try WebSharedMerge.merge(local: WebSharedMerge.read(a), remote: WebLinkMerge.emptyConfig(lang: "en"), base: nil, now: 100)
        // A row without an override says so explicitly (null), and its agreed content is what it
        // was before the field existed — an old base doesn't make every row look edited.
        let sent = try #require(AccountConfig.clean(first.config)["devices"] as? [[String: Any]])
        #expect(sent.allSatisfy { $0["watts"] is NSNull })
        #expect(WebSharedMerge.content(sent[0], section: "devices")["watts"] == nil)

        // B adopts the fleet and sets the rig's own power draw.
        let got = try WebSharedMerge.merge(local: WebSharedMerge.read(b), remote: AccountConfig.clean(first.config), base: nil, now: 200)
        _ = try WebSharedMerge.apply(got.native, to: b)
        var edited = PRLStore.loadDevices(b)
        #expect(edited.map(\.id) == [rig.id, box.id] && edited[0].watts == nil)
        edited[0].watts = 2350
        b.set(try JSONEncoder().encode(edited), forKey: "prl.devices")
        let up = try WebSharedMerge.merge(local: WebSharedMerge.read(b), remote: got.config, base: got.base, now: 300)
        #expect(up.upload)
        let wire = AccountConfig.clean(up.config)
        #expect((wire["devices"] as? [[String: Any]])?.first?["watts"] as? Double == 2350)

        // A receives it without uploading anything back.
        let back = try WebSharedMerge.merge(local: WebSharedMerge.read(a), remote: wire, base: first.base, now: 400)
        #expect(!back.upload)
        _ = try WebSharedMerge.apply(back.native, to: a)
        #expect(PRLStore.loadDevices(a).first?.watts == 2350)
        #expect(!(try WebSharedMerge.merge(local: WebSharedMerge.read(a), remote: wire, base: back.base, now: 450)).upload)

        // A puts the chip estimate back: the account gets null, and B follows.
        var mine = PRLStore.loadDevices(a); mine[0].watts = nil
        a.set(try JSONEncoder().encode(mine), forKey: "prl.devices")
        let cleared = try WebSharedMerge.merge(local: WebSharedMerge.read(a), remote: wire, base: back.base, now: 500)
        #expect(cleared.upload)
        let wire2 = AccountConfig.clean(cleared.config)
        #expect((wire2["devices"] as? [[String: Any]])?.first?["watts"] is NSNull)
        let bBack = try WebSharedMerge.merge(local: WebSharedMerge.read(b), remote: wire2, base: up.base, now: 600)
        _ = try WebSharedMerge.apply(bBack.native, to: b)
        #expect(PRLStore.loadDevices(b).first?.watts == nil)
    }

    @Test func rigsAreReadAtTheir24hAverage() throws {
        let stats = try #require(try PearlHubPools.parse(try Fixture.data("pearlhub_stats_peryn.json")))
        let data = WatchData(stats)
        let addr = "prl1p7777777777777777777777777777777777777777777777777777777777"
        let rigs = PRLStore.syncRigs(pool: .peryn, address: addr, data: data)
        let rig1 = try #require(rigs.first { $0.name.hasSuffix("·Rig001") })
        #expect(close(rig1.pearl, 1066801344366076.5 / 1e12))     // hashrate24h, not the 1h figure
        #expect(rig1.key == "Peryn|\(addr)|Rig001")
        // The refresh also sees rigs listed at 0; the sync leaves them out.
        let all = PRLStore.syncRigs(pool: .peryn, address: addr, data: data, idle: true)
        #expect(all.count >= rigs.count && all.count == data.workers.count)
    }
}

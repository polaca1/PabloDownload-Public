import Foundation
import Network

@main struct PolicySmoke {
    @MainActor static func main() {
        var evaluator = DownloadPolicyEvaluator()
        let wifi = DownloadNetworkSnapshot(availability: .available, link: .wifi, expensive: false, constrained: false)
        let ethernet = DownloadNetworkSnapshot(availability: .available, link: .ethernet, expensive: false, constrained: false)
        let cell = DownloadNetworkSnapshot(availability: .available, link: .cellular, expensive: true, constrained: false)
        let meteredWifi = DownloadNetworkSnapshot(availability: .available, link: .wifi, expensive: true, constrained: false)
        let constrainedWifi = DownloadNetworkSnapshot(availability: .available, link: .wifi, expensive: false, constrained: true)
        let unknownCost = DownloadNetworkSnapshot(availability: .available, link: .wifi, expensive: nil, constrained: false)
        let unknownLink = DownloadNetworkSnapshot(availability: .available, link: .unknown, expensive: false, constrained: false)
        var s = DownloadPolicySettings()
        var c = DownloadConditions(network: wifi)
        func check(_ expected: [DownloadPolicyWait], _ label: String) {
            let got = evaluator.reasons(settings: s, conditions: c)
            precondition(got == expected, "\(label): expected \(expected), got \(got)")
        }
        check([], "any wifi")
        c.network = .unknown; check([], "any unknown before first path")
        c.network = .offline; check([.networkUnavailable], "any offline")
        s.network = .wifiOnly; c.network = ethernet; check([.wifiRequired], "ethernet not wifi")
        c.network = cell; check([.wifiRequired], "cell not wifi")
        c.network = .unknown; check([.networkUnknown], "unknown restrictive")
        c.network = unknownLink; check([.networkUnknown], "unknown link")
        c.network = wifi; check([], "wifi allowed")
        s.network = .wifiOrEthernet; c.network = ethernet; check([], "ethernet allowed")
        c.network = cell; check([.wiredOrWifiRequired], "cell not wired or wifi")
        s.network = .unmetered; c.network = meteredWifi; check([.unmeteredRequired], "metered")
        c.network = constrainedWifi; check([.unmeteredRequired], "constrained")
        c.network = unknownCost; check([.networkUnknown], "unknown cost")
        c.network = wifi; check([], "unmetered allowed")
        s.batteryEnabled = true
        c.battery = .unknown; check([.batteryUnknown], "unknown battery")
        c.battery = .init(power: .external, percent: nil); check([], "external even percent unknown")
        c.battery = .init(power: .battery, percent: 21); check([], "above threshold")
        c.battery.percent = 20; check([.lowBattery], "threshold crossing")
        c.battery.percent = 24; check([.lowBattery], "hysteresis")
        c.battery = .unknown; check([.batteryUnknown], "latched but reading lost")
        c.battery = .init(power: .battery, percent: 24); check([.lowBattery], "latch survives unknown")
        c.battery.percent = 25; check([], "hysteresis release")
        c.battery.percent = 10; check([.lowBattery], "lower threshold")
        c.battery.power = .external; check([], "AC immediately releases")
        c.battery = .init(power: .battery, percent: nil); check([.batteryUnknown], "missing percent restrictive")
        s.pauseLowPower = true
        c.network = .offline; c.lowPower = true
        check([.networkUnavailable, .batteryUnknown, .lowPower], "independent causes")
        c.network = wifi; c.battery = .init(power: .battery, percent: 50)
        check([.lowPower], "independent low power")
        c.lowPower = false; check([], "all causes cleared")
        s.batteryThreshold = 500; c.battery.percent = 50; check([.lowBattery], "threshold clamps max")
        c.battery.percent = 55; check([], "max threshold hysteresis")
        s.batteryThreshold = 0; c.battery.percent = 5; check([.lowBattery], "threshold clamps min")
        s.batteryEnabled = false; check([], "disabled policy clears latch")
        s.batteryEnabled = true; c.battery.percent = 7; check([], "re-enabled does not inherit latch")
        let segment = DownloadSegmentProgress(index: 1, receivedBytes: 40, expectedBytes: 100)
        precondition(segment.progress == 0.4 && !segment.complete)
        let realBattery = DownloadBatterySnapshot.current()
        precondition(realBattery.percent.map { (0...100).contains($0) } ?? true)
        print("PASS policy transitions, restrictions, multi-cause, thresholds, unknown readings, segment and Mac live battery (\(realBattery.power), \(realBattery.percent.map(String.init) ?? "unknown")%)")
    }
}

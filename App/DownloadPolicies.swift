import Foundation
import Network
#if os(macOS)
import IOKit.ps
#elseif os(iOS)
import UIKit
#endif

enum DownloadNetworkPolicy: String, CaseIterable, Identifiable, Codable {
    case any, wifiOnly, wifiOrEthernet, unmetered
    var id: String { rawValue }
    var title: String {
        switch self {
        case .any: return "Cualquier red"
        case .wifiOnly: return "Solo Wi-Fi"
        case .wifiOrEthernet: return "Wi-Fi o Ethernet"
        case .unmetered: return "Red no costosa ni limitada"
        }
    }
}

struct DownloadNetworkSnapshot: Equatable {
    enum Availability: Equatable { case unknown, unavailable, available }
    enum Link: Equatable { case unknown, wifi, ethernet, cellular, other }
    var availability: Availability
    var link: Link
    var expensive: Bool?
    var constrained: Bool?
    static let unknown = Self(availability: .unknown, link: .unknown, expensive: nil, constrained: nil)
    static let offline = Self(availability: .unavailable, link: .unknown, expensive: nil, constrained: nil)
    init(availability: Availability, link: Link, expensive: Bool?, constrained: Bool?) {
        self.availability = availability; self.link = link; self.expensive = expensive; self.constrained = constrained
    }
    init(path: NWPath) {
        guard path.status == .satisfied else { self = .offline; return }
        let link: Link
        // Ambiguous paths are not guessed. A VPN or multipath path may be classified
        // as unknown/other and restrictive policy consequently waits.
        let wifi = path.usesInterfaceType(.wifi)
        let ethernet = path.usesInterfaceType(.wiredEthernet)
        let cell = path.usesInterfaceType(.cellular)
        let matches = [wifi, ethernet, cell].filter { $0 }.count
        if matches > 1 { link = .unknown }
        else if wifi { link = .wifi }
        else if ethernet { link = .ethernet }
        else if cell { link = .cellular }
        else if path.usesInterfaceType(.other) || path.usesInterfaceType(.loopback) { link = .other }
        else { link = .unknown }
        self.init(availability: .available, link: link, expensive: path.isExpensive, constrained: path.isConstrained)
    }
}

struct DownloadBatterySnapshot: Equatable {
    enum Power: Equatable { case unknown, external, battery }
    var power: Power
    var percent: Int?
    static let unknown = Self(power: .unknown, percent: nil)

    @MainActor static func current() -> Self {
        #if os(macOS)
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return .unknown }
        // Power-source type, not charge state: an attached charger may keep the
        // battery full without indicating active charging.
        let source = IOPSGetProvidingPowerSourceType(info).takeUnretainedValue() as String
        let power: Power = source == kIOPSACPowerValue ? .external : source == kIOPSBatteryPowerValue ? .battery : .unknown
        var percentages = [Int]()
        for item in list {
            guard let desc = IOPSGetPowerSourceDescription(info, item)?.takeUnretainedValue() as? [String: Any],
                  let kind = desc[kIOPSTypeKey] as? String, kind == kIOPSInternalBatteryType,
                  let capacity = desc[kIOPSCurrentCapacityKey] as? Int,
                  let max = desc[kIOPSMaxCapacityKey] as? Int, max > 0 else { continue }
            percentages.append(Int((Double(capacity) / Double(max) * 100).rounded()).clampedBattery)
        }
        // When multiple batteries exist use the most conservative reading.
        return Self(power: power, percent: percentages.min())
        #elseif os(iOS)
        let device = UIDevice.current
        device.isBatteryMonitoringEnabled = true
        let power: Power
        switch device.batteryState {
        case .charging, .full: power = .external
        case .unplugged: power = .battery
        default: power = .unknown
        }
        let level = device.batteryLevel
        return Self(power: power, percent: level < 0 ? nil : Int((Double(level) * 100).rounded()).clampedBattery)
        #else
        return .unknown
        #endif
    }
}
private extension Int { var clampedBattery: Int { Swift.max(0, Swift.min(100, self)) } }

struct DownloadConditions: Equatable {
    var network: DownloadNetworkSnapshot = .unknown
    var battery: DownloadBatterySnapshot = .unknown
    var lowPower: Bool = false
}

struct DownloadPolicySettings: Equatable {
    var network: DownloadNetworkPolicy = .any
    var batteryEnabled: Bool = false
    var batteryThreshold: Int = 20
    var pauseLowPower: Bool = false
}

enum DownloadPolicyWait: String, Identifiable, Equatable {
    case networkUnavailable = "Sin conexión"
    case networkUnknown = "Tipo de red desconocido"
    case wifiRequired = "Esperando Wi-Fi"
    case wiredOrWifiRequired = "Esperando Wi-Fi o Ethernet"
    case unmeteredRequired = "Esperando red no costosa ni limitada"
    case batteryUnknown = "No se puede determinar la batería"
    case lowBattery = "Esperando carga de la batería"
    case lowPower = "Modo de bajo consumo"
    var id: String { rawValue }
    var title: String { rawValue }
}

/// Pure transition state. Call on the same actor for each successive conditions update.
/// Wait causes are independent; caller must preserve manually paused and scheduled states.
struct DownloadPolicyEvaluator {
    private var batteryLatched = false
    mutating func reasons(settings: DownloadPolicySettings, conditions: DownloadConditions) -> [DownloadPolicyWait] {
        var result: [DownloadPolicyWait] = []
        let net = conditions.network
        if net.availability == .unavailable {
            result.append(.networkUnavailable)
        } else if net.availability == .unknown {
            if settings.network != .any { result.append(.networkUnknown) }
        } else {
            switch settings.network {
            case .any: break
            case .wifiOnly:
                if net.link == .unknown { result.append(.networkUnknown) }
                else if net.link != .wifi { result.append(.wifiRequired) }
            case .wifiOrEthernet:
                if net.link == .unknown { result.append(.networkUnknown) }
                else if net.link != .wifi && net.link != .ethernet { result.append(.wiredOrWifiRequired) }
            case .unmetered:
                if net.expensive == true || net.constrained == true { result.append(.unmeteredRequired) }
                else if net.expensive == nil || net.constrained == nil || net.link == .unknown {
                    result.append(.networkUnknown)
                } else if net.link == .cellular { result.append(.unmeteredRequired) }
            }
        }
        if !settings.batteryEnabled {
            batteryLatched = false
        } else {
            let threshold = min(50, max(5, settings.batteryThreshold))
            let battery = conditions.battery
            switch battery.power {
            case .external: batteryLatched = false
            case .unknown: result.append(.batteryUnknown)
            case .battery:
                if let percent = battery.percent, (0...100).contains(percent) {
                    if percent <= threshold { batteryLatched = true }
                    if percent >= threshold + 5 { batteryLatched = false }
                    if batteryLatched { result.append(.lowBattery) }
                } else { result.append(.batteryUnknown) }
            }
        }
        if settings.pauseLowPower && conditions.lowPower { result.append(.lowPower) }
        return result
    }
}

struct DownloadSegmentProgress: Identifiable, Equatable {
    var index: Int
    var receivedBytes: Int64
    var expectedBytes: Int64
    var id: Int { index }
    var progress: Double { expectedBytes > 0 ? min(1, max(0, Double(receivedBytes) / Double(expectedBytes))) : 0 }
    var complete: Bool { expectedBytes > 0 && receivedBytes >= expectedBytes }
}

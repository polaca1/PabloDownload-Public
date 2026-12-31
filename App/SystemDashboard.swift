import SwiftUI
import Foundation

#if os(macOS)
import Darwin
import IOKit.ps

// All values come from the local machine. This panel needs no entitlements,
// shell commands, credentials, microphone, location or network connections.
private struct SystemDashboardSnapshot {
    var cpu: Double?
    var memoryUsed: UInt64?
    var memoryTotal: UInt64 = ProcessInfo.processInfo.physicalMemory
    var memoryPressure: String?
    var swapUsed: UInt64?
    var swapTotal: UInt64?
    var diskFree: UInt64?
    var diskTotal: UInt64?
    var rx: Double?
    var tx: Double?
    var battery: BatteryReading?
    var model = "—"
    var chip = "—"
    var os = "—"
    var cores: Int = ProcessInfo.processInfo.processorCount
    var thermal = "—"
    var uptime: TimeInterval = 0
    var updated: Date?
}

private struct BatteryReading {
    let fraction: Double?
    let externalPower: Bool?
    let charging: Bool?
}

@MainActor private final class SystemDashboardSampler {
    private var lastCPU: [UInt32]?
    private var lastNetwork: [String: (rx: UInt32, tx: UInt32)]?
    private var lastNetworkTime: TimeInterval?
    private let model = sysText("hw.model") ?? "Mac"
    private let chip = sysText("machdep.cpu.brand_string") ?? "Procesador no identificado"
    private let os: String = {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let build = sysText("kern.osversion").map { " · \($0)" } ?? ""
        return "macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)\(build)"
    }()

    func resetBaselines() {
        lastCPU = nil
        lastNetwork = nil
        lastNetworkTime = nil
    }

    func sample() -> SystemDashboardSnapshot {
        var result = SystemDashboardSnapshot()
        result.model = model
        result.chip = chip
        result.os = os
        result.cores = ProcessInfo.processInfo.processorCount
        result.uptime = ProcessInfo.processInfo.systemUptime
        result.updated = Date()

        let port = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, port) }
        var cpuInfo = host_cpu_load_info_data_t()
        var cpuCount = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        let cpuStatus = withUnsafeMutablePointer(to: &cpuInfo) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(cpuCount)) {
                host_statistics(port, HOST_CPU_LOAD_INFO, $0, &cpuCount)
            }
        }
        if cpuStatus == KERN_SUCCESS {
            let ticks: [UInt32] = [cpuInfo.cpu_ticks.0, cpuInfo.cpu_ticks.1,
                                  cpuInfo.cpu_ticks.2, cpuInfo.cpu_ticks.3]
            if let previous = lastCPU {
                let delta = zip(ticks, previous).map { UInt64($0.0 &- $0.1) }
                let total = delta.reduce(0, +)
                if total > 0 {
                    result.cpu = 1 - Double(delta[Int(CPU_STATE_IDLE)]) / Double(total)
                }
            }
            lastCPU = ticks
        } else {
            lastCPU = nil
        }

        // Match the components used for physical memory accounting: wired
        // memory + compressed pages + nonpurgeable internal (anonymous)
        // pages. This is an estimate, not the Activity Monitor UI value.
        var vm = vm_statistics64_data_t()
        var vmCount = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let vmStatus = withUnsafeMutablePointer(to: &vm) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) {
                host_statistics64(port, HOST_VM_INFO64, $0, &vmCount)
            }
        }
        if vmStatus == KERN_SUCCESS {
            let internalPages = UInt64(vm.internal_page_count)
            let purgeable = UInt64(vm.purgeable_count)
            let appPages = internalPages - min(internalPages, purgeable)
            let totalPages = UInt64(vm.wire_count) + UInt64(vm.compressor_page_count) + appPages
            result.memoryUsed = min(result.memoryTotal, totalPages * UInt64(getpagesize()))
        }
        // Only report system memory pressure when a known kernel value is
        // available. Do not equate occupied RAM with pressure.
        if let level: Int32 = sysNumber("kern.memorystatus_vm_pressure_level") {
            switch level {
            case 1: result.memoryPressure = "Normal"
            case 2: result.memoryPressure = "Elevada"
            case 4: result.memoryPressure = "Crítica"
            default: break
            }
        }
        if let swap: xsw_usage = sysNumber("vm.swapusage") {
            result.swapUsed = swap.xsu_used
            result.swapTotal = swap.xsu_total
        }

        let storage = FileManager.default.homeDirectoryForCurrentUser
        if let values = try? storage.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityKey]) {
            if let free = values.volumeAvailableCapacity, free >= 0 { result.diskFree = UInt64(free) }
            if let total = values.volumeTotalCapacity, total > 0 { result.diskTotal = UInt64(total) }
        }

        let now = ProcessInfo.processInfo.systemUptime
        if let current = readNetworkCounters() {
            if let previous = lastNetwork, let previousTime = lastNetworkTime, now > previousTime {
                var rx: UInt64 = 0
                var tx: UInt64 = 0
                var common = false
                for (name, counts) in current {
                    guard let prior = previous[name] else { continue }
                    common = true
                    rx += Self.delta(current: counts.rx, previous: prior.rx)
                    tx += Self.delta(current: counts.tx, previous: prior.tx)
                }
                if common {
                    result.rx = Double(rx) / (now - previousTime)
                    result.tx = Double(tx) / (now - previousTime)
                } else if current.isEmpty && previous.isEmpty {
                    result.rx = 0
                    result.tx = 0
                }
            }
            lastNetwork = current
            lastNetworkTime = now
        } else {
            lastNetwork = nil
            lastNetworkTime = nil
        }

        result.battery = readBattery()
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: result.thermal = "Normal"
        case .fair: result.thermal = "Moderado"
        case .serious: result.thermal = "Elevado"
        case .critical: result.thermal = "Crítico"
        @unknown default: result.thermal = "No disponible"
        }
        return result
    }

    // Darwin if_data uses 32-bit counters; allow a genuine counter wrap but
    // ignore a backwards/reset counter rather than invent a burst of GB/s.
    private static func delta(current: UInt32, previous: UInt32) -> UInt64 {
        if current >= previous { return UInt64(current - previous) }
        if previous > 0xC0000000 && current < 0x40000000 { return UInt64(current &- previous) }
        return 0
    }

    private func readNetworkCounters() -> [String: (rx: UInt32, tx: UInt32)]? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return nil }
        defer { if let head { freeifaddrs(head) } }
        var output: [String: (rx: UInt32, tx: UInt32)] = [:]
        var cursor = head
        while let entry = cursor {
            let item = entry.pointee
            cursor = item.ifa_next
            guard let address = item.ifa_addr, Int32(address.pointee.sa_family) == AF_LINK,
                  item.ifa_flags & UInt32(IFF_UP) != 0,
                  item.ifa_flags & UInt32(IFF_RUNNING) != 0,
                  item.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
                  let namePointer = item.ifa_name, let dataPointer = item.ifa_data else { continue }
            let name = String(cString: namePointer)
            // Physical macOS interfaces use enN. Avoid counting VPN
            // tunnels, bridges, AirDrop and loopback on top of them.
            guard name.hasPrefix("en"), !name.dropFirst(2).isEmpty,
                  name.dropFirst(2).allSatisfy(\.isNumber) else { continue }
            let counters = dataPointer.assumingMemoryBound(to: if_data.self).pointee
            output[name] = (counters.ifi_ibytes, counters.ifi_obytes)
        }
        return output
    }

    private func readBattery() -> BatteryReading? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else {
            return nil
        }
        for source in sources {
            guard let src = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  src[kIOPSTypeKey] as? String == kIOPSInternalBatteryType else { continue }
            let current = (src[kIOPSCurrentCapacityKey] as? NSNumber)?.doubleValue
            let maximum = (src[kIOPSMaxCapacityKey] as? NSNumber)?.doubleValue
            let fraction: Double?
            if let current, let maximum, maximum > 0 {
                fraction = min(1, max(0, current / maximum))
            } else {
                fraction = nil
            }
            let state = src[kIOPSPowerSourceStateKey] as? String
            let external: Bool? = state == kIOPSACPowerValue ? true : state == kIOPSBatteryPowerValue ? false : nil
            return BatteryReading(fraction: fraction, externalPower: external, charging: src[kIOPSIsChargingKey] as? Bool)
        }
        return nil
    }
}

private func sysText(_ name: String) -> String? {
    var length = 0
    guard sysctlbyname(name, nil, &length, nil, 0) == 0, length > 0, length < 4096 else { return nil }
    var bytes = [CChar](repeating: 0, count: length + 1)
    guard sysctlbyname(name, &bytes, &length, nil, 0) == 0 else { return nil }
    return String(cString: bytes)
}

private func sysNumber<T>(_ name: String) -> T? {
    // Allocate correctly aligned temporary storage; read only on success.
    let pointer = UnsafeMutablePointer<T>.allocate(capacity: 1)
    defer { pointer.deallocate() }
    var length = MemoryLayout<T>.size
    guard sysctlbyname(name, pointer, &length, nil, 0) == 0,
          length == MemoryLayout<T>.size else { return nil }
    return pointer.move()
}

private struct DashboardMetric: View {
    let title: String
    let icon: String
    let value: String
    let detail: String
    let color: Color
    var progress: Double? = nil
    var history: [Double] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(color)
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            Text(value)
                .font(.system(.title2, design: .rounded, weight: .bold))
                .monospacedDigit()
                .accessibilityAddTraits(.updatesFrequently)
                .lineLimit(1)
                .minimumScaleFactor(0.55)
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            if let progress {
                ProgressView(value: min(1, max(0, progress)))
                    .tint(color)
                    .accessibilityHidden(true)
            }
            if history.count > 1 {
                DashboardSparkline(values: history)
                    .stroke(color, style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
                    .frame(height: 27)
                    .accessibilityHidden(true)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(maxWidth: .infinity, minHeight: 128, alignment: .topLeading)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 19))
        .overlay {
            RoundedRectangle(cornerRadius: 19)
                .strokeBorder(.primary.opacity(0.065), lineWidth: 1)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct DashboardSparkline: Shape {
    let values: [Double]
    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard values.count > 1 else { return path }
        let step = rect.width / CGFloat(values.count - 1)
        for (index, value) in values.enumerated() {
            let y = rect.maxY - CGFloat(min(1, max(0, value))) * rect.height
            let point = CGPoint(x: rect.minX + CGFloat(index) * step, y: y)
            if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        return path
    }
}

struct SystemDashboardView: View {
    @State private var reader = SystemDashboardSampler()
    @State private var data = SystemDashboardSnapshot()
    @State private var cpuHistory: [Double] = []
    @State private var memoryHistory: [Double] = []

    private let grid = [GridItem(.adaptive(minimum: 205, maximum: 370), spacing: 12, alignment: .topLeading)]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Mi Mac").font(.largeTitle.bold())
                        Text("Estado del sistema · en tiempo real").foregroundStyle(.secondary)
                    }
                    Spacer()
                    liveBadge
                }
                identityCard
                Text("Rendimiento").font(.title2.bold())
                LazyVGrid(columns: grid, spacing: 12) {
                    DashboardMetric(title: "CPU", icon: "cpu", value: percent(data.cpu),
                                    detail: "\(data.cores) núcleos lógicos · uso global", color: .blue,
                                    progress: data.cpu, history: cpuHistory)
                    DashboardMetric(title: "Memoria RAM", icon: "memorychip", value: size(data.memoryUsed),
                                    detail: "de \(size(data.memoryTotal)) · uso estimado",
                                    color: .purple, progress: memoryFraction, history: memoryHistory)
                    DashboardMetric(title: "Presión de memoria", icon: "waveform.path.ecg",
                                    value: data.memoryPressure ?? "No disponible",
                                    detail: "No equivale al % de RAM ocupada",
                                    color: data.memoryPressure == "Crítica" ? .red : data.memoryPressure == "Elevada" ? .orange : .green)
                    DashboardMetric(title: "Intercambio (swap)", icon: "arrow.left.arrow.right",
                                    value: size(data.swapUsed), detail: "Asignado: \(size(data.swapTotal))",
                                    color: .orange)
                    DashboardMetric(title: "Estado térmico", icon: "thermometer.medium",
                                    value: data.thermal, detail: "Estado del sistema · no grados Celsius",
                                    color: data.thermal == "Crítico" || data.thermal == "Elevado" ? .orange : .teal)
                    DashboardMetric(title: "Tiempo encendido", icon: "clock",
                                    value: formattedUptime(data.uptime),
                                    detail: "Desde el último arranque", color: .indigo)
                }
                Text("Almacenamiento y conexión").font(.title2.bold())
                LazyVGrid(columns: grid, spacing: 12) {
                    DashboardMetric(title: "Espacio libre", icon: "internaldrive.fill",
                                    value: size(data.diskFree),
                                    detail: "Volumen de usuario · total \(size(data.diskTotal))",
                                    color: .teal, progress: diskUsedFraction)
                    DashboardMetric(title: "Recepción", icon: "arrow.down.circle.fill",
                                    value: rate(data.rx), detail: "Wi-Fi y Ethernet · tráfico global",
                                    color: .green)
                    DashboardMetric(title: "Envío", icon: "arrow.up.circle.fill",
                                    value: rate(data.tx), detail: "Wi-Fi y Ethernet · tráfico global",
                                    color: .blue)
                    DashboardMetric(title: "Batería", icon: "battery.75percent",
                                    value: percent(data.battery?.fraction),
                                    detail: batteryDescription, color: .green,
                                    progress: data.battery?.fraction)
                }
                Text("Las métricas se leen localmente cada 3 segundos mientras esta pantalla está abierta. No se envían a ningún servidor.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: 1100)
            .padding(22)
        }
        .navigationTitle("Mi Mac")
        .task {
            reader.resetBaselines()
            while !Task.isCancelled {
                let snapshot = reader.sample()
                data = snapshot
                append(snapshot.cpu, to: &cpuHistory)
                append(memoryFraction, to: &memoryHistory)
                do { try await Task.sleep(nanoseconds: 3_000_000_000) }
                catch { break }
            }
        }
    }

    @ViewBuilder private var liveBadge: some View {
        let badge = HStack(spacing: 6) {
            Circle().fill(data.updated == nil ? Color.secondary : Color.green).frame(width: 8, height: 8)
            Text(data.updated == nil ? "Midiendo" : "En directo")
                .font(.caption.weight(.semibold))
        }.padding(.horizontal, 12).padding(.vertical, 8)
        if #available(macOS 26.0, *) {
            badge.glassEffect(.regular, in: .capsule)
        } else {
            badge.background(.thinMaterial, in: Capsule())
        }
    }

    private var identityCard: some View {
        HStack(spacing: 16) {
            Image(systemName: "laptopcomputer")
                .font(.system(size: 42, weight: .medium))
                .frame(width: 68, height: 66)
                .foregroundStyle(.white)
                .background(.white.opacity(0.13), in: RoundedRectangle(cornerRadius: 18))
            VStack(alignment: .leading, spacing: 5) {
                Text(data.chip).font(.title2.bold())
                Text("\(data.model) · \(data.os)")
                    .font(.subheadline)
                    .opacity(0.87)
                    .lineLimit(2)
                Text("\(size(data.memoryTotal)) RAM · \(data.cores) núcleos lógicos")
                    .font(.caption.weight(.medium))
                    .opacity(0.8)
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(.white)
        .padding(21)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            LinearGradient(colors: [Color(red: 0.06, green: 0.2, blue: 0.43),
                                    Color(red: 0.12, green: 0.48, blue: 0.88)],
                           startPoint: .topLeading, endPoint: .bottomTrailing),
            in: RoundedRectangle(cornerRadius: 25)
        )
        .accessibilityElement(children: .combine)
    }

    private var memoryFraction: Double? {
        guard let used = data.memoryUsed, data.memoryTotal > 0 else { return nil }
        return min(1, max(0, Double(used) / Double(data.memoryTotal)))
    }

    private var diskUsedFraction: Double? {
        guard let free = data.diskFree, let total = data.diskTotal, total > 0 else { return nil }
        return 1 - Double(min(free, total)) / Double(total)
    }

    private var batteryDescription: String {
        guard let battery = data.battery else { return "Batería no disponible" }
        if battery.externalPower == true {
            return battery.charging == true ? "Conectado · cargando" : "Conectado a corriente"
        }
        if battery.externalPower == false { return "Funcionando con batería" }
        return "Fuente de alimentación no disponible"
    }

    private func percent(_ value: Double?) -> String {
        guard let value else { return "—" }
        return "\(Int((min(1, max(0, value)) * 100).rounded())) %"
    }

    private func size(_ bytes: UInt64?) -> String {
        guard let bytes else { return "—" }
        return ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .memory)
    }

    private func rate(_ bytes: Double?) -> String {
        guard let bytes else { return "Midiendo…" }
        return ByteCountFormatter.string(fromByteCount: Int64(max(0, bytes)), countStyle: .file) + "/s"
    }

    private func formattedUptime(_ interval: TimeInterval) -> String {
        let minutes = Int(max(0, interval)) / 60
        let days = minutes / 1440, hours = (minutes % 1440) / 60, min = minutes % 60
        if days > 0 { return "\(days) d \(hours) h" }
        if hours > 0 { return "\(hours) h \(min) min" }
        return "\(min) min"
    }

    private func append(_ value: Double?, to array: inout [Double]) {
        guard let value else { return }
        array.append(value)
        if array.count > 24 { array.removeFirst(array.count - 24) }
    }
}

#else
struct SystemDashboardView: View {
    var body: some View {
        ContentUnavailableView("Panel del Mac", systemImage: "laptopcomputer",
                               description: Text("El panel muestra las métricas locales de macOS. Abre PabloDownload en el Mac para consultarlas."))
            .navigationTitle("Mi Mac")
    }
}
#endif


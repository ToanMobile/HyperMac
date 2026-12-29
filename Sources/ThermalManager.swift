import Foundation
import IOKit
import AppKit

// MARK: - Sensor Model

public struct SensorReading: Identifiable, Equatable {
    public var id: String { name }
    public let name: String
    public let displayName: String
    public let temp: Double
    public let category: String
}

// MARK: - Native Apple Silicon IOHID Temperature Reader

private typealias FnCreateWithType = @convention(c) (CFAllocator?, UInt32, CFDictionary?) -> Unmanaged<CFTypeRef>?
private typealias FnCopyServices = @convention(c) (CFTypeRef) -> Unmanaged<CFArray>?
private typealias FnCopyProperty = @convention(c) (CFTypeRef, CFString) -> Unmanaged<CFTypeRef>?
private typealias FnCopyEvent = @convention(c) (CFTypeRef, Int64, Int32, Int64) -> Unmanaged<CFTypeRef>?
private typealias FnGetFloat = @convention(c) (CFTypeRef, UInt32) -> Double

fileprivate class AppleSiliconHIDReader {
    private var client: CFTypeRef?
    private var cachedServices: [(service: CFTypeRef, name: String)] = []
    private var lastDiscoveryTime: TimeInterval = 0

    private var fnCreate: FnCreateWithType?
    private var fnCopyServices: FnCopyServices?
    private var fnCopyProperty: FnCopyProperty?
    private var fnCopyEvent: FnCopyEvent?
    private var fnGetFloat: FnGetFloat?

    init() {
        guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW) else { return }
        if let s = dlsym(handle, "IOHIDEventSystemClientCreateWithType") { fnCreate = unsafeBitCast(s, to: FnCreateWithType.self) }
        if let s = dlsym(handle, "IOHIDEventSystemClientCopyServices") { fnCopyServices = unsafeBitCast(s, to: FnCopyServices.self) }
        if let s = dlsym(handle, "IOHIDServiceClientCopyProperty") { fnCopyProperty = unsafeBitCast(s, to: FnCopyProperty.self) }
        if let s = dlsym(handle, "IOHIDServiceClientCopyEvent") { fnCopyEvent = unsafeBitCast(s, to: FnCopyEvent.self) }
        if let s = dlsym(handle, "IOHIDEventGetFloatValue") { fnGetFloat = unsafeBitCast(s, to: FnGetFloat.self) }
    }

    fileprivate private(set) var lastReadHasOverTemp = false
    fileprivate private(set) var lastReadSafetyPeak: Double = 0

    func readTemperatures() -> (cpuAvg: Double, cpuPeak: Double, gpuAvg: Double, battery: Double, nand: Double, hotspot: Double, sensors: [SensorReading]) {
        lastReadHasOverTemp = false
        lastReadSafetyPeak = 0
        guard let create = fnCreate, let copyServ = fnCopyServices, let copyProp = fnCopyProperty,
              let copyEvt = fnCopyEvent, let getFloat = fnGetFloat else {
            return (0, 0, 0, 0, 0, 0, [])
        }

        let now = ProcessInfo.processInfo.systemUptime
        if client == nil {
            client = create(kCFAllocatorDefault, 1, nil)?.takeRetainedValue()
        }
        guard let c = client else { return (0, 0, 0, 0, 0, 0, []) }

        // Refresh services every 60s (using takeRetainedValue so CFArray & CFString never leak!)
        if cachedServices.isEmpty || (now - lastDiscoveryTime > 60) {
            cachedServices.removeAll(keepingCapacity: true)
            if let servCF = copyServ(c)?.takeRetainedValue() {
                let count = CFArrayGetCount(servCF)
                for i in 0..<count {
                    guard let rawPtr = CFArrayGetValueAtIndex(servCF, i) else { continue }
                    let s = Unmanaged<CFTypeRef>.fromOpaque(rawPtr).takeUnretainedValue()
                    // Chỉ giữ lại các cảm biến cần dùng (CPU/GPU/pin/SSD/bo mạch cho M1–M5), giảm chi phí quét HID.
                    if let nameRef = copyProp(s, "Product" as CFString)?.takeRetainedValue(),
                       let name = nameRef as? String, Self.isUsedSensor(name) {
                        cachedServices.append((service: s, name: name))
                    }
                }
            }
            lastDiscoveryTime = now
        }

        var cpuTemps: [Double] = []
        var gpuTemps: [Double] = []
        var batteryTemps: [Double] = []
        var nandTemps: [Double] = []
        var hotspotTemps: [Double] = []
        var sensorList: [SensorReading] = []

        let kIOHIDEventTypeTemperature: Int64 = 15
        let kIOHIDEventFieldTemperatureValue: UInt32 = (15 << 16) | 0

        for item in cachedServices {
            let s = item.service
            let name = item.name

            // takeRetainedValue() ensures ARC releases every IOHIDEvent at the end of each loop iteration!
            guard let evt = copyEvt(s, kIOHIDEventTypeTemperature, 0, 0)?.takeRetainedValue() else { continue }
            let temp = getFloat(evt, kIOHIDEventFieldTemperatureValue)
            let isSafetySensor = name.hasPrefix("PMU tdie") || name.hasPrefix("PMU2 tdie")
                || name.hasPrefix("pACC MTR Temp Sensor") || name.hasPrefix("eACC MTR Temp Sensor")
                || name.hasPrefix("PMU tdev") || name.hasPrefix("PMU2 tdev")
                || name.hasPrefix("GPU MTR Temp Sensor")
                || name.contains("tcal") || name.hasPrefix("PMGR SOC Die Temp Sensor")
            if isSafetySensor && temp >= 120.0 && temp < 200.0 {
                // Any safety-contributing HID sensor >= 120°C (< 200°C) fails closed as overheating (#464, #469).
                lastReadHasOverTemp = true
            }
            guard temp > 15.0 && temp < 125.0 else { continue }
            if isSafetySensor {
                lastReadSafetyPeak = max(lastReadSafetyPeak, temp)
            }

            if name.hasPrefix("PMU tdie") || name.hasPrefix("PMU2 tdie") {
                cpuTemps.append(temp)
                let coreIdx = name.replacingOccurrences(of: "PMU tdie", with: "").replacingOccurrences(of: "PMU2 tdie", with: " (P-Core ")
                let label = name.contains("PMU2") ? "CPU P-Core \(coreIdx.replacingOccurrences(of: " (P-Core ", with: ""))" : "CPU Core \(coreIdx)"
                sensorList.append(SensorReading(name: name, displayName: label, temp: temp, category: "CPU"))
            } else if name.hasPrefix("pACC MTR Temp Sensor") || name.hasPrefix("eACC MTR Temp Sensor") {
                cpuTemps.append(temp)
                let kind = name.hasPrefix("pACC") ? "P-Core" : "E-Core"
                let idx = name.split(separator: " ").last.map(String.init) ?? ""
                sensorList.append(SensorReading(name: name, displayName: "CPU \(kind) \(idx)", temp: temp, category: "CPU"))
            } else if name.hasPrefix("PMU tdev") || name.hasPrefix("PMU2 tdev") || name.hasPrefix("GPU MTR Temp Sensor") {
                gpuTemps.append(temp)
                let gpuIdx = name.hasPrefix("GPU")
                    ? (name.split(separator: " ").last.map(String.init) ?? "")
                    : name.replacingOccurrences(of: "PMU tdev", with: "").replacingOccurrences(of: "PMU2 tdev", with: " ")
                sensorList.append(SensorReading(name: name, displayName: tr("GPU Cụm \(gpuIdx)", "GPU Cluster \(gpuIdx)"), temp: temp, category: "GPU"))
            } else if name.contains("battery") {
                batteryTemps.append(temp)
                sensorList.append(SensorReading(name: name, displayName: tr("Pin Cell (Gas Gauge)", "Battery Cell (Gas Gauge)"), temp: temp, category: tr("Pin", "Battery")))
            } else if name.contains("NAND") {
                nandTemps.append(temp)
                sensorList.append(SensorReading(name: name, displayName: "SSD NVMe Flash", temp: temp, category: tr("Ổ cứng", "Storage")))
            } else if name.contains("tcal") || name.hasPrefix("PMGR SOC Die Temp Sensor") {
                hotspotTemps.append(temp)
                sensorList.append(SensorReading(name: name, displayName: tr("Hotspot Bo mạch", "Logic Board Hotspot"), temp: temp, category: tr("Bo mạch", "Logic Board")))
            }
        }

        let cpuAvg = cpuTemps.isEmpty ? 0.0 : (cpuTemps.reduce(0, +) / Double(cpuTemps.count))
        let cpuPeak = cpuTemps.max() ?? 0.0
        let gpuAvg = gpuTemps.isEmpty ? 0.0 : (gpuTemps.reduce(0, +) / Double(gpuTemps.count))
        let bat = batteryTemps.isEmpty ? 0.0 : (batteryTemps.reduce(0, +) / Double(batteryTemps.count))
        let nand = nandTemps.isEmpty ? 0.0 : (nandTemps.reduce(0, +) / Double(nandTemps.count))
        let hot = hotspotTemps.isEmpty ? 0.0 : (hotspotTemps.reduce(0, +) / Double(hotspotTemps.count))

        return (cpuAvg, cpuPeak, gpuAvg, bat, nand, hot, sensorList)
    }

    /// Lọc trước danh sách cảm biến HID được sử dụng bên dưới (hỗ trợ cả M1–M3 PMU lẫn M4–M5 MTR/SOC).
    private static func isUsedSensor(_ name: String) -> Bool {
        name.hasPrefix("PMU tdie") || name.hasPrefix("PMU2 tdie") ||
            name.hasPrefix("pACC MTR Temp Sensor") || name.hasPrefix("eACC MTR Temp Sensor") ||
            name.hasPrefix("PMU tdev") || name.hasPrefix("PMU2 tdev") ||
            name.hasPrefix("GPU MTR Temp Sensor") ||
            name.contains("battery") || name.contains("NAND") ||
            name.contains("tcal") || name.hasPrefix("PMGR SOC Die Temp Sensor")
    }

    deinit {
        cachedServices.removeAll()
        client = nil
    }
}

// MARK: - AppleSMC Core Temperature Reader

struct SMCSensorKey: Equatable, Sendable {
    enum Group: Equatable, Sendable { case cpu, gpu, battery, nand, hotspot }
    let code: UInt32
    let name: String
    let label: String
    let group: Group
    let dataType: UInt32
}

/// Pure, testable monotonic catalog merger: preserves exact catalog order, never erases
/// previously discovered keys on transient failures, and numbers GPU labels consistently by catalog order (#489, #490).
enum FanSensorCatalogMerge {
    static func merge(
        existing: [SMCSensorKey],
        newlyFound: [SMCSensorKey],
        catalogOrder: [String]
    ) -> [SMCSensorKey] {
        var byCode: [UInt32: SMCSensorKey] = [:]
        for k in existing { byCode[k.code] = k }
        for k in newlyFound { byCode[k.code] = k }

        let rank: [String: Int] = Dictionary(
            catalogOrder.enumerated().map { ($0.element, $0.offset) },
            uniquingKeysWith: { first, _ in first }
        )
        let sorted = byCode.values.sorted { a, b in
            let ra = rank[a.name] ?? Int.max
            let rb = rank[b.name] ?? Int.max
            if ra != rb { return ra < rb }
            return a.name < b.name
        }
        var gpuIdx = 0
        return sorted.map { k in
            if k.group == .gpu {
                gpuIdx += 1
                return SMCSensorKey(code: k.code, name: k.name, label: "GPU \(gpuIdx)", group: .gpu, dataType: k.dataType)
            }
            return k
        }
    }

    /// Schedules supplementary SMC key discovery:
    /// - Initial discovery always runs immediately (15s follow-up).
    /// - Catalogued chip with 0 CPU keys retries every 15s without burning the supplementary budget.
    /// - Missing catalog keys run 5 fast retries at 15s; afterwards, uncatalogued chips stop (#522)
    ///   while catalogued chips continue low-frequency 60s discovery for late GPU/CPU/hotspot keys (#528).
    static func supplementaryProbeDecision(
        needsInitialDiscovery: Bool,
        hasCPU: Bool,
        knowsChipCatalog: Bool,
        missingCatalogKeys: Bool,
        supplementaryProbeCount: Int,
        now: TimeInterval,
        nextSupplementaryProbeAt: TimeInterval
    ) -> (shouldProbe: Bool, incrementCount: Bool, nextInterval: TimeInterval) {
        if needsInitialDiscovery {
            return (true, false, 15)
        }
        guard now >= nextSupplementaryProbeAt else {
            return (false, false, 15)
        }
        if !hasCPU && knowsChipCatalog {
            return (true, false, 15)
        }
        if missingCatalogKeys && supplementaryProbeCount < 5 {
            let nextCount = supplementaryProbeCount + 1
            let nextInterval: TimeInterval = (nextCount >= 5 && knowsChipCatalog) ? 60 : 15
            return (true, true, nextInterval)
        }
        if missingCatalogKeys && knowsChipCatalog {
            return (true, false, 60)
        }
        return (false, false, 60)
    }
}

/// Đọc nhiệt độ nhân CPU/GPU thật từ AppleSMC (kiểu `flt `) — cùng nguồn với Macs Fan Control / Stats.
/// Chỉ đọc đúng danh sách khóa cảm biến nhân đã được xác minh cho từng đời chip M1–M5
/// (theo bảng `exelban/stats`), KHÔNG quét mọi khóa `Tp*`: trên M2, các khóa như
/// `Tp02/Tp06/Tp0A/Tp0E/Tp0g/Tp0k/Tp0o/Tp0s` không phải nhân CPU và luôn cao hơn 15–20°C,
/// làm "CPU nóng nhất" bị vọt ảo.
/// Không cần root. Bố cục struct 80 byte theo `SMCKeyData_t` của smc.c.
/// Explicit outcome of an SMC fan-safety temperature read so `FanSafetyTemperatureReader`
/// only falls back to HID when no CPU/GPU SMC sensors exist, and NEVER hides an explicit
/// over-temperature reading or quorum failure behind HID fallback.
enum FanSafetySMCOutcome: Equatable, Sendable {
    case fresh(peak: Double, cpuAverage: Double, cpuPeak: Double, hotspot: Double)
    case overTemperature
    case quorumFailed
    case noSensors(hotspotPeak: Double?)
}

/// Pure, testable quorum evaluator for SMC fan-safety temperature readings.
/// Counts CPU and GPU sensors independently (never mixing hotspot into CPU/GPU quorum) and tolerates
/// at most 2 transient single-key glitches per group while remaining fail-closed if sensors drop out.
enum FanSensorQuorum {
    static func evaluateSafetyPeak(
        cpuTotal: Int,
        cpuSamples: [Double],
        gpuTotal: Int,
        gpuSamples: [Double],
        hotspotSamples: [Double],
        hasOverTempReading: Bool = false
    ) -> Double? {
        if hasOverTempReading { return nil }
        guard cpuTotal > 0, !cpuSamples.isEmpty else { return nil }
        let cpuMissing = max(0, cpuTotal - cpuSamples.count)
        let maxAllowedCPUMissing = min(2, max(0, cpuTotal - 1))
        guard cpuMissing <= maxAllowedCPUMissing, cpuSamples.count * 2 >= cpuTotal else { return nil }

        if gpuTotal > 0 {
            guard !gpuSamples.isEmpty else { return nil }
            let gpuMissing = max(0, gpuTotal - gpuSamples.count)
            let maxAllowedGPUMissing = min(2, max(0, gpuTotal - 1))
            guard gpuMissing <= maxAllowedGPUMissing, gpuSamples.count * 2 >= gpuTotal else { return nil }
        }
        return (cpuSamples + gpuSamples + hotspotSamples).max()
    }

    static func evaluateSMCOutcome(
        cpuTotal: Int,
        cpuSamples: [Double],
        gpuTotal: Int,
        gpuSamples: [Double],
        hotspotSamples: [Double],
        hasOverTempReading: Bool = false
    ) -> FanSafetySMCOutcome {
        if hasOverTempReading { return .overTemperature }
        if cpuTotal == 0 && gpuTotal == 0 {
            return .noSensors(hotspotPeak: hotspotSamples.max())
        }
        guard let peak = evaluateSafetyPeak(
            cpuTotal: cpuTotal,
            cpuSamples: cpuSamples,
            gpuTotal: gpuTotal,
            gpuSamples: gpuSamples,
            hotspotSamples: hotspotSamples,
            hasOverTempReading: false
        ) else {
            return .quorumFailed
        }
        let cpuAvg = cpuSamples.reduce(0, +) / Double(cpuSamples.count)
        let cpuPeak = cpuSamples.max() ?? peak
        let hotspot = (hotspotSamples + gpuSamples + cpuSamples).max() ?? peak
        return .fresh(peak: peak, cpuAverage: cpuAvg, cpuPeak: cpuPeak, hotspot: hotspot)
    }
}

private final class SMCTempReader {
    private var conn: io_connect_t = 0
    private var keys: [SMCSensorKey] = []
    private var needsInitialDiscovery = true
    private var supplementaryProbeCount = 0
    private var nextSupplementaryProbeAt: TimeInterval = 0
    private var lastGood: [UInt32: Double] = [:]
    fileprivate var safetyOutcome: FanSafetySMCOutcome = .noSensors(hotspotPeak: nil)

    init() { openIfNeeded() }
    private func openIfNeeded() {
        guard conn == 0 else { return }
        let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard svc != 0 else { return }
        if IOServiceOpen(svc, mach_task_self_, 0, &conn) != KERN_SUCCESS { conn = 0 }
        IOObjectRelease(svc)
    }

    deinit { if conn != 0 { IOServiceClose(conn) } }

    private static func fourCC(_ s: String) -> UInt32 { s.utf8.reduce(0) { $0 << 8 | UInt32($1) } }

    private static func u32(_ b: [UInt8], _ o: Int) -> UInt32 {
        b[o..<o + 4].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
    }

    /// cmd: 5 = đọc giá trị, 8 = lấy khóa theo chỉ số, 9 = lấy thông tin khóa.
    private func call(cmd: UInt8, key: UInt32 = 0, index: UInt32 = 0, size: UInt32 = 0) -> [UInt8]? {
        openIfNeeded()
        guard conn != 0 else { return nil }
        var inp = [UInt8](repeating: 0, count: 80)
        withUnsafeBytes(of: key) { inp.replaceSubrange(0..<4, with: $0) }
        withUnsafeBytes(of: size) { inp.replaceSubrange(28..<32, with: $0) }
        inp[42] = cmd
        withUnsafeBytes(of: index) { inp.replaceSubrange(44..<48, with: $0) }
        var out = [UInt8](repeating: 0, count: 80)
        var outSize = 80
        let kr = IOConnectCallStructMethod(conn, 2, inp, 80, &out, &outSize)
        if kr != KERN_SUCCESS {
            IOServiceClose(conn); conn = 0
            needsInitialDiscovery = true
            supplementaryProbeCount = 0
            nextSupplementaryProbeAt = 0
            return nil
        }
        return out[40] == 0 ? out : nil
    }

    /// Đời chip Apple Silicon từ `machdep.cpu.brand_string` ("Apple M2", "Apple M3 Max"...). 0 = không rõ.
    private static func chipGeneration() -> Int {
        var size = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
        var buf = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("machdep.cpu.brand_string", &buf, &size, nil, 0)
        let brand = String(cString: buf)
        guard let r = brand.range(of: "Apple M") else { return 0 }
        return Int(brand[r.upperBound...].prefix(while: { $0.isNumber })) ?? 0
    }

    /// Bảng khóa cảm biến nhân đã xác minh theo từng đời chip (nguồn: exelban/stats `values.swift`).
    /// Khóa không tồn tại trên biến thể cụ thể (Air/Pro/Max/Ultra) sẽ tự bị bỏ qua lúc dò.
    private static func catalog(for gen: Int) -> (cpu: [(key: String, label: String)], gpu: [String]) {
        func cores(_ keys: [String], _ kind: String) -> [(key: String, label: String)] {
            keys.enumerated().map { (key: $0.element, label: "CPU \(kind) \($0.offset + 1)") }
        }
        switch gen {
        case 1:
            return (cores(["Tp09", "Tp0T"], "E-Core") +
                    cores(["Tp01", "Tp05", "Tp0D", "Tp0H", "Tp0L", "Tp0P", "Tp0X", "Tp0b"], "P-Core"),
                    ["Tg05", "Tg0D", "Tg0L", "Tg0T"])
        case 2:
            return (cores(["Tp1h", "Tp1t", "Tp1p", "Tp1l"], "E-Core") +
                    cores(["Tp01", "Tp05", "Tp09", "Tp0D", "Tp0X", "Tp0b", "Tp0f", "Tp0j"], "P-Core"),
                    ["Tg0f", "Tg0j"])
        case 3:
            return (cores(["Te05", "Te0L", "Te0P", "Te0S"], "E-Core") +
                    cores(["Tf04", "Tf09", "Tf0A", "Tf0B", "Tf0D", "Tf0E",
                           "Tf44", "Tf49", "Tf4A", "Tf4B", "Tf4D", "Tf4E"], "P-Core"),
                    ["Tf14", "Tf18", "Tf19", "Tf1A", "Tf24", "Tf28", "Tf29", "Tf2A"])
        case 4:
            return (cores(["Te05", "Te0S", "Te09", "Te0H"], "E-Core") +
                    cores(["Tp01", "Tp05", "Tp09", "Tp0D", "Tp0V", "Tp0Y", "Tp0b", "Tp0e"], "P-Core"),
                    ["Tg0G", "Tg0H", "Tg1U", "Tg1k", "Tg0K", "Tg0L", "Tg0d", "Tg0e", "Tg0j", "Tg0k"])
        case 5:
            return (cores(["Tp00", "Tp04", "Tp08", "Tp0C", "Tp0G", "Tp0K"], "Super-Core") +
                    cores(["Tp0O", "Tp0R", "Tp0U", "Tp0X", "Tp0a", "Tp0d",
                           "Tp0g", "Tp0j", "Tp0m", "Tp0p", "Tp0u", "Tp0y"], "P-Core"),
                    ["Tg0U", "Tg0X", "Tg0d", "Tg0g", "Tg0j", "Tg1Y", "Tg1c", "Tg1g"])
        default:
            // Đời chip chưa được xác minh → không đoán bừa, để HID làm dự phòng.
            return ([], [])
        }
    }

    private func discover() -> [SMCSensorKey] {
        let fltType = Self.fourCC("flt ")
        let sp78Type = Self.fourCC("sp78")

        func probe(_ name: String, _ label: String, _ group: SMCSensorKey.Group) -> SMCSensorKey? {
            let code = Self.fourCC(name)
            guard let info = call(cmd: 9, key: code) else { return nil }
            let sz = Self.u32(info, 28)
            let dtype = Self.u32(info, 32)
            let valid = (sz == 4 && dtype == fltType) || (sz == 2 && dtype == sp78Type)
            guard valid else { return nil }
            return SMCSensorKey(code: code, name: name, label: label, group: group, dataType: dtype)
        }

        // Mac Intel: cảm biến nhiệt SMC định dạng sp78 (8.8 signed fixed-point 2 byte)
        if PlatformArch.isIntel {
            var found: [SMCSensorKey] = []
            let intelCoreKeys = ["TC0C", "TC1C", "TC2C", "TC3C", "TC4C", "TC5C", "TC6C", "TC7C", "TC8C", "TC9C"]
            for (idx, key) in intelCoreKeys.enumerated() {
                if let k = probe(key, "CPU Core \(idx + 1)", .cpu) { found.append(k) }
            }
            if let k = probe("TC0P", "CPU Package", .cpu) { found.append(k) }
            if let k = probe("TC0E", "CPU Die", .cpu) ?? probe("TC0D", "CPU Diode", .cpu) { found.append(k) }
            var gpuIdx = 0
            for key in ["TG0P", "Tg0P", "TG0D", "TG1D"] {
                if let k = probe(key, "GPU \(gpuIdx + 1)", .gpu) {
                    found.append(k)
                    gpuIdx += 1
                }
            }
            if let k = probe("TB0T", "Battery", .battery) ?? probe("TB0C", "Battery", .battery) {
                found.append(k)
            }
            // Intel Macs expose NVMe/SSD thermistors under TH0a/TH0b/TH0A/TH0B/TH0P (TH0x is Apple Silicon)
            for ssdKey in ["TH0a", "TH0b", "TH0A", "TH0B", "TH0P", "TH0x"] {
                if let k = probe(ssdKey, "SSD", .nand) {
                    found.append(k)
                    break
                }
            }
            for boardKey in ["Th0P", "Tm0P", "Tp0P", "TA0P"] {
                if let k = probe(boardKey, "Logic Board", .hotspot) {
                    found.append(k)
                    break
                }
            }
            return found
        }

        let cat = Self.catalog(for: Self.chipGeneration())
        var found: [SMCSensorKey] = cat.cpu.compactMap { probe($0.key, $0.label, .cpu) }
        var gpuIndex = 0
        for key in cat.gpu {
            if let k = probe(key, "GPU \(gpuIndex + 1)", .gpu) {
                found.append(k)
                gpuIndex += 1
            }
        }
        if let k = probe("TB0T", "Battery", .battery) { found.append(k) }
        if let k = probe("TH0x", "NAND", .nand) { found.append(k) }
        if let k = probe("TW0P", "Airport", .hotspot) { found.append(k) }
        if let k = probe("TPMP", "PMU", .hotspot) { found.append(k) }
        return found
    }

    private func expectedCatalogOrder() -> [String] {
        if PlatformArch.isIntel {
            return [
                "TC0P", "TC0D", "TC0E", "TC0F", "TC0H", "TC0C", "TC1C", "TC2C", "TC3C", "TC4C", "TC5C", "TC6C", "TC7C",
                "TG0D", "TG0P", "TG0H", "TG1D", "TGDD",
                "TB0T", "TH0x", "Th0P", "Tm0P", "Tp0P", "TA0P",
            ]
        }
        let cat = Self.catalog(for: Self.chipGeneration())
        return cat.cpu.map(\.key) + cat.gpu + ["TB0T", "TH0x", "TW0P", "TPMP"]
    }

    /// Đọc nhiệt độ CPU, GPU và cảm biến phụ trợ từ SMC (hỗ trợ cả Apple Silicon M1–M5 và Mac Intel).
    func read() -> (cpu: [SensorReading], gpu: [SensorReading], battery: Double, nand: Double, hotspot: Double) {
        let now = ProcessInfo.processInfo.systemUptime
        let hasCPU = keys.contains(where: { $0.group == .cpu })
        let knowsChipCatalog = PlatformArch.isIntel || !Self.catalog(for: Self.chipGeneration()).cpu.isEmpty
        let catalogOrder = expectedCatalogOrder()
        let missingCatalogKeys = keys.count < catalogOrder.count
        let decision = FanSensorCatalogMerge.supplementaryProbeDecision(
            needsInitialDiscovery: needsInitialDiscovery,
            hasCPU: hasCPU,
            knowsChipCatalog: knowsChipCatalog,
            missingCatalogKeys: missingCatalogKeys,
            supplementaryProbeCount: supplementaryProbeCount,
            now: now,
            nextSupplementaryProbeAt: nextSupplementaryProbeAt
        )
        if decision.shouldProbe {
            let found = discover()
            needsInitialDiscovery = false
            keys = FanSensorCatalogMerge.merge(existing: keys, newlyFound: found, catalogOrder: catalogOrder)
            if decision.incrementCount {
                supplementaryProbeCount += 1
            }
            nextSupplementaryProbeAt = now + decision.nextInterval
        }
        var cpu: [SensorReading] = [], gpu: [SensorReading] = []
        var bat: Double = 0, nand: Double = 0, hot: Double = 0
        var freshCPUSamples: [Double] = []
        var freshGPUSamples: [Double] = []
        var freshHotSamples: [Double] = []
        var cpuTotal = 0
        var gpuTotal = 0
        var hasOverTempReading = false
        let sp78Type = Self.fourCC("sp78")

        for k in keys {
            var sample: Double?
            let isSP78 = (k.dataType == sp78Type)
            let byteCount: UInt32 = isSP78 ? 2 : 4
            if let v = call(cmd: 5, key: k.code, size: byteCount) {
                let raw: Double
                if isSP78 {
                    raw = Double(Int8(bitPattern: v[48])) + Double(v[49]) / 256.0
                } else {
                    raw = Double(Float(bitPattern: Self.u32(v, 48)))
                }
                if raw >= 10.0 && raw < 120.0 {
                    sample = raw
                } else if raw >= 120.0 && raw < 200.0 && (k.group == .cpu || k.group == .gpu || k.group == .hotspot) {
                    // Any safety-contributing sensor reading >= 120°C must fail-closed rather than be treated as a glitch.
                    hasOverTempReading = true
                }
            }
            switch k.group {
            case .cpu:
                cpuTotal += 1
                if let sample { freshCPUSamples.append(sample) }
            case .gpu:
                gpuTotal += 1
                if let sample { freshGPUSamples.append(sample) }
            case .hotspot:
                if let sample { freshHotSamples.append(sample) }
            default: break
            }
            // Cảm biến M2/M4 thỉnh thoảng trả 0 / giá trị rác → giữ giá trị hợp lệ gần nhất (giống Stats).
            if let sample { lastGood[k.code] = sample }
            guard let t = sample ?? lastGood[k.code] else { continue }

            switch k.group {
            case .cpu:
                cpu.append(SensorReading(name: k.name, displayName: "\(k.label) (\(k.name))", temp: t, category: "CPU"))
            case .gpu:
                gpu.append(SensorReading(name: k.name, displayName: "\(k.label) (\(k.name))", temp: t, category: "GPU"))
            case .battery:
                bat = t
            case .nand:
                nand = t
            case .hotspot:
                hot = max(hot, t)
            }
        }
        safetyOutcome = FanSensorQuorum.evaluateSMCOutcome(
            cpuTotal: cpuTotal,
            cpuSamples: freshCPUSamples,
            gpuTotal: gpuTotal,
            gpuSamples: freshGPUSamples,
            hotspotSamples: freshHotSamples,
            hasOverTempReading: hasOverTempReading
        )
        return (cpu, gpu, bat, nand, hot)
    }
}

/// Dedicated to the serial fan queue; never uses smoothed UI values or cached lastGood samples.
final class FanSafetyTemperatureReader {
    private let smc = SMCTempReader()
    private let hid = AppleSiliconHIDReader()
    func sample() -> FanThermalSample? {
        _ = smc.read()
        let now = ProcessInfo.processInfo.systemUptime
        switch smc.safetyOutcome {
        case let .fresh(peak, cpuAvg, cpuPeak, hotspot):
            return FanThermalSample(
                peak: peak,
                timestamp: now,
                cpuAverage: cpuAvg,
                cpuPeak: cpuPeak,
                hotspot: hotspot
            )
        case .overTemperature:
            // Preserve explicit over-temperature (>= 120°C) as a fresh overheating sample rather than missing sensor (#455).
            return FanThermalSample(peak: 120.0, timestamp: now, cpuAverage: 120.0, cpuPeak: 120.0, hotspot: 120.0)
        case .quorumFailed:
            return nil
        case let .noSensors(hotspotPeak):
            let (cpu, peak, gpu, _, _, hot, _) = hid.readTemperatures()
            if hid.lastReadHasOverTemp {
                // Any matched HID CPU/GPU/Board sensor >= 120°C (< 200°C) fails closed as overheating (#464, #469).
                return FanThermalSample(peak: 120.0, timestamp: now, cpuAverage: 120.0, cpuPeak: 120.0, hotspot: 120.0)
            }
            guard cpu > 0, peak > 0 else { return nil }
            // Include ONLY safety-contributing HID sensors (CPU, GPU, Board/hotspot), excluding Battery/NAND (#451, #548).
            let sensorPeak = hid.lastReadSafetyPeak
            let overall = max(peak, gpu, hot, sensorPeak, hotspotPeak ?? 0)
            return FanThermalSample(
                peak: overall,
                timestamp: now,
                cpuAverage: cpu,
                cpuPeak: peak,
                hotspot: max(hot, gpu, peak, sensorPeak, hotspotPeak ?? 0)
            )
        }
    }
}

// MARK: - Thermal Manager Engine (Temperature Monitoring Only)

/// Reads Apple Silicon HID/PMU temperature sensors and exposes them to the UI.
///
/// NOTE: Fan control was intentionally removed in v1.5.2. HyperMac no longer
/// writes SMC fan keys or installs a privileged helper for fan speed changes.
@MainActor
public class ThermalManager: ObservableObject {
    public static let shared = ThermalManager()

    @Published public var machineModelName: String = "Mac"

    // Real-Time Temperatures (°C)
    @Published public var cpuAvgTemp: Double = 0.0
    @Published public var cpuPeakTemp: Double = 0.0
    @Published public var gpuAvgTemp: Double = 0.0
    @Published public var batteryTemp: Double = 0.0
    @Published public var ssdTemp: Double = 0.0
    @Published public var hotspotTemp: Double = 0.0

    // Detailed Sensor Breakdown
    @Published public var detailedSensors: [SensorReading] = []
    @Published public var isDetailExpanded: Bool = false

    // UI View State (Stored here to prevent CommandLineTools SwiftUIMacros @State crash)
    @Published public var selectedSection: Int = 0 // 0: Pin & Nguồn SMC, 1: Nhiệt độ & Cảm biến
    @Published public var isRefreshing: Bool = false

    // Thermal Throttling & Status
    @Published public var thermalStateDescription: String = "Mát mẻ (Bình thường)"
    @Published public var isThrottling: Bool = false

    // Menu Bar live temperature pill
    @Published public var showMenuBarMetrics: Bool = UserDefaults.standard.bool(forKey: "show_menubar_thermal") {
        didSet {
            UserDefaults.standard.set(showMenuBarMetrics, forKey: "show_menubar_thermal")
            updateMenuBarDisplay()
            syncPollingState()
        }
    }
    public var onMenuBarUpdate: ((String?) -> Void)?

    private let hidReader = AppleSiliconHIDReader()
    private let smcReader = SMCTempReader()
    private var pollTimer: Timer?
    private var pollInterval: TimeInterval = 0
    private var isPopoverVisible: Bool = false
    private var needsFanThermalMonitor: Bool = false

    /// Ngưỡng trạng thái tính theo CPU TRUNG BÌNH (không theo 1 nhân đỉnh tức thời).
    /// Apple Silicon: dùng nhẹ ~40–65°C, tải vừa 65–85°C, tải nặng > 85°C (giảm xung ~100°C+).
    public static let warmThreshold: Double = 65.0
    public static let hotThreshold: Double = 85.0

    /// Hệ số làm mượt EMA (mẫu 2.5s) — lọc gai nhiệt tức thời khi 1 nhân vừa thức dậy vài mili-giây.
    private static let emaAlpha: Double = 0.4

    /// Nhiệt độ đại diện để hiển thị trên badge / Menu Bar: CPU trung bình.
    public var displayTemp: Double { cpuAvgTemp > 0 ? cpuAvgTemp : cpuPeakTemp }

    public enum ThermalLevel { case cool, warm, hot }
    public var thermalLevel: ThermalLevel {
        let t = displayTemp
        if t < Self.warmThreshold { return .cool }
        if t < Self.hotThreshold { return .warm }
        return .hot
    }

    private func smooth(_ previous: Double, _ sample: Double) -> Double {
        guard previous > 0 else { return sample }
        return previous + Self.emaAlpha * (sample - previous)
    }

    private init() {
        loadMachineHardwareInfo()
        refreshMetrics()
        startPolling()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(thermalStateChanged),
            name: ProcessInfo.thermalStateDidChangeNotification,
            object: nil
        )
    }

    private func loadMachineHardwareInfo() {
        // 1. Try reading exact Apple Silicon marketing name from IODeviceTree:/product ("product-name")
        let productEntry = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/product")
        if productEntry != 0 {
            defer { IOObjectRelease(productEntry) }
            if let prop = IORegistryEntryCreateCFProperty(productEntry, "product-name" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Data,
               let name = String(data: prop, encoding: .utf8)?.trimmingCharacters(in: CharacterSet(charactersIn: "\0 \t\n")),
               !name.isEmpty {
                // Strip parenthetical year/size if desired or keep concise family + chip
                if let parenIdx = name.firstIndex(of: "(") {
                    let baseName = String(name[..<parenIdx]).trimmingCharacters(in: .whitespaces)
                    if !baseName.isEmpty {
                        self.machineModelName = baseName
                        return
                    }
                }
                self.machineModelName = name
                return
            }
        }

        // 2. Fallback to sysctl hw.model mapping (M1–M5 Air, Pro, Max, Ultra)
        var size: size_t = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var model = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("hw.model", &model, &size, nil, 0)
        let modelString = String(cString: model)
        let modelLower = modelString.lowercased()

        if modelLower.contains("air") ||
            modelString.hasPrefix("Mac14,2") || modelString.hasPrefix("Mac14,15") ||
            modelString.hasPrefix("Mac15,12") || modelString.hasPrefix("Mac15,13") ||
            modelString.hasPrefix("Mac16,12") || modelString.hasPrefix("Mac16,13") {
            self.machineModelName = "MacBook Air"
        } else if modelString.hasPrefix("MacBook8,") ||
                    modelString.hasPrefix("MacBook9,") ||
                    modelString.hasPrefix("MacBook10,") {
            self.machineModelName = "MacBook (12-inch)"
        } else if modelLower.contains("mini") || modelString == "Mac14,3" || modelString == "Mac14,12" ||
                    modelString.hasPrefix("Mac16,10") || modelString.hasPrefix("Mac16,11") || modelString.hasPrefix("Mac16,15") {
            self.machineModelName = "Mac mini"
        } else if modelLower.contains("studio") || modelString.hasPrefix("Mac13,") ||
                    modelString == "Mac14,13" || modelString == "Mac14,14" ||
                    modelString == "Mac15,14" || modelString == "Mac16,9" {
            self.machineModelName = "Mac Studio"
        } else if modelString == "Mac14,8" {
            self.machineModelName = "Mac Pro"
        } else if modelLower.contains("imac") || modelString == "Mac15,4" || modelString == "Mac15,5" ||
                    modelString == "Mac16,2" || modelString == "Mac16,3" {
            self.machineModelName = "iMac"
        } else if modelLower.contains("pro") ||
                    modelString.hasPrefix("MacBookPro") ||
                    modelString.hasPrefix("Mac14,") ||
                    modelString.hasPrefix("Mac15,") ||
                    modelString.hasPrefix("Mac16,") ||
                    modelString.hasPrefix("Mac17,") {
            self.machineModelName = "MacBook Pro"
        } else {
            self.machineModelName = modelString.isEmpty ? "Mac" : modelString
        }
    }

    // MARK: - Polling & Refresh Metrics

    public func setPopoverVisible(_ visible: Bool) {
        isPopoverVisible = visible
        if visible {
            refreshMetrics()
        }
        syncPollingState()
    }

    public func setFanThermalMonitorNeeded(_ needed: Bool) {
        guard needsFanThermalMonitor != needed else { return }
        needsFanThermalMonitor = needed
        syncPollingState()
    }

    private func startPolling() {
        syncPollingState()
    }

    private func syncPollingState() {
        let desiredInterval: TimeInterval
        if isPopoverVisible {
            desiredInterval = 2.5
        } else if showMenuBarMetrics || needsFanThermalMonitor {
            // Khi đóng popover nhưng bật nhiệt độ trên Menu Bar hoặc đang chỉnh quạt thủ công:
            // giảm xuống 5s kèm tolerance để tiết kiệm wakeup.
            desiredInterval = 5.0
        } else {
            // Không mở popover, không hiện nhiệt độ Menu Bar, quạt đang Tự động -> 0 wakeup!
            desiredInterval = 0
        }

        if desiredInterval <= 0 {
            pollTimer?.invalidate()
            pollTimer = nil
            pollInterval = 0
            return
        }

        guard pollTimer == nil || pollInterval != desiredInterval else { return }
        pollTimer?.invalidate()
        pollInterval = desiredInterval
        let t = Timer(timeInterval: desiredInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshMetrics()
            }
        }
        t.tolerance = desiredInterval >= 5.0 ? 1.0 : 0.4
        RunLoop.main.add(t, forMode: .common)
        pollTimer = t
    }

    public func refreshMetrics() {
        // Khi popover đang ĐÓNG, ưu tiên chỉ đọc SMC (vài key rất nhẹ) và bỏ qua 45 cảm biến HID
        // nếu SMC đã có số liệu CPU (hoàn toàn fallback sang HID nếu SMC không trả kết quả).
        let smc = smcReader.read()
        var cpu = 0.0, peak = 0.0, gpu = 0.0, bat = 0.0, nand = 0.0, hot = 0.0
        var sensors: [SensorReading] = []

        if isPopoverVisible || smc.cpu.isEmpty {
            (cpu, peak, gpu, bat, nand, hot, sensors) = hidReader.readTemperatures()
        }

        // CPU/GPU: ưu tiên SMC (nhiệt nhân thật trên M1–M5 Air/Pro/Max/Ultra); HID PMU là dự phòng.
        if !smc.cpu.isEmpty {
            let t = smc.cpu.map(\.temp)
            cpu = t.reduce(0, +) / Double(t.count)
            peak = t.max() ?? 0
            sensors.removeAll { $0.category == "CPU" }
        }
        if !smc.gpu.isEmpty {
            gpu = smc.gpu.map(\.temp).reduce(0, +) / Double(smc.gpu.count)
            sensors.removeAll { $0.category == "GPU" }
        }
        if bat <= 0 && smc.battery > 0 { bat = smc.battery }
        if nand <= 0 && smc.nand > 0 { nand = smc.nand }
        if hot <= 0 && smc.hotspot > 0 { hot = smc.hotspot }

        sensors = smc.cpu + smc.gpu + sensors
        let newCpu = cpu > 0 ? smooth(self.cpuAvgTemp, cpu) : self.cpuAvgTemp
        let newPeak = peak > 0 ? smooth(self.cpuPeakTemp, peak) : self.cpuPeakTemp
        let newGpu = gpu > 0 ? smooth(self.gpuAvgTemp, gpu) : self.gpuAvgTemp

        if isPopoverVisible {
            if cpu > 0 { self.cpuAvgTemp = newCpu }
            if peak > 0 { self.cpuPeakTemp = newPeak }
            if gpu > 0 { self.gpuAvgTemp = newGpu }
            if bat > 0 && abs(self.batteryTemp - bat) >= 0.05 { self.batteryTemp = bat }
            if nand > 0 && abs(self.ssdTemp - nand) >= 0.05 { self.ssdTemp = nand }
            if hot > 0 && abs(self.hotspotTemp - hot) >= 0.05 { self.hotspotTemp = hot }
            if !sensors.isEmpty { self.detailedSensors = sensors }
        } else {
            // Khi popover ĐÓNG, chỉ cập nhật @Published nếu số làm tròn thay đổi (tránh SwiftUI churn!)
            if cpu > 0 && Int(newCpu.rounded()) != Int(self.cpuAvgTemp.rounded()) { self.cpuAvgTemp = newCpu }
            else if cpu > 0 && self.cpuAvgTemp == 0 { self.cpuAvgTemp = newCpu }
            if peak > 0 && Int(newPeak.rounded()) != Int(self.cpuPeakTemp.rounded()) { self.cpuPeakTemp = newPeak }
            else if peak > 0 && self.cpuPeakTemp == 0 { self.cpuPeakTemp = newPeak }
            if gpu > 0 && Int(newGpu.rounded()) != Int(self.gpuAvgTemp.rounded()) { self.gpuAvgTemp = newGpu }
            if hot > 0 && Int(hot.rounded()) != Int(self.hotspotTemp.rounded()) { self.hotspotTemp = hot }
        }

        // 2. Read System Thermal Pressure
        let state = ProcessInfo.processInfo.thermalState
        let nextDesc: String
        let nextThrottle: Bool
        switch state {
        case .nominal, .fair:
            switch thermalLevel {
            case .cool: nextDesc = tr("Mát mẻ (Bình thường)", "Cool (Normal)")
            case .warm: nextDesc = tr("Ấm (Tải vừa)", "Warm (Moderate)")
            case .hot:  nextDesc = tr("Nóng (Chưa giảm xung)", "Hot (Not throttling)")
            }
            nextThrottle = false
        case .serious:
            nextDesc = tr("Nóng (Đang giảm xung nhẹ)", "Hot (Slight Throttling)")
            nextThrottle = true
        case .critical:
            nextDesc = tr("Rất nóng (Thermal Throttling tối đa!)", "Critical (Heavy Throttling!)")
            nextThrottle = true
        @unknown default:
            nextDesc = tr("Bình thường", "Normal")
            nextThrottle = false
        }
        if self.thermalStateDescription != nextDesc { self.thermalStateDescription = nextDesc }
        if self.isThrottling != nextThrottle { self.isThrottling = nextThrottle }

        // 3. Update Menu Bar Live Telemetry
        updateMenuBarDisplay()
    }

    @objc private func thermalStateChanged() {
        refreshMetrics()
    }

    /// Chuỗi nhiệt độ hiển thị trên Menu Bar (`nil` nếu tắt hoặc chưa có số liệu).
    /// Dùng Figure Space (\u{2007}) để giữ bề rộng chữ số cố định, tránh xê dịch Menu Bar.
    public var menuBarDisplayText: String? {
        guard showMenuBarMetrics else { return nil }
        let temp = Int(displayTemp.rounded())
        guard temp > 0 else { return nil }
        let formatted = temp < 10 ? "\u{2007}\(temp)" : "\(temp)"
        return "\(formatted)°C"
    }

    public func updateMenuBarDisplay() {
        onMenuBarUpdate?(menuBarDisplayText)
    }
}

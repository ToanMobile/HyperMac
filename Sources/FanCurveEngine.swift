import Foundation

/// Nguồn cảm biến nhiệt dùng cho điều khiển quạt theo nhiệt độ (Smart Thermal Curve).
public enum FanThermalSource: String, CaseIterable, Codable, Identifiable, Sendable {
    case hotspot = "hotspot"
    case cpuPeak = "cpu_peak"
    case cpuAverage = "cpu_avg"

    public var id: String { rawValue }

    public var labelVI: String {
        switch self {
        case .hotspot: return "Đỉnh SoC"
        case .cpuPeak: return "CPU Nóng nhất"
        case .cpuAverage: return "CPU TB"
        }
    }

    public var labelEN: String {
        switch self {
        case .hotspot: return "SoC Peak"
        case .cpuPeak: return "CPU Peak"
        case .cpuAverage: return "CPU Avg"
        }
    }

    public var iconName: String {
        switch self {
        case .hotspot: return "thermometer.high"
        case .cpuPeak: return "flame"
        case .cpuAverage: return "cpu"
        }
    }
}

/// Một mốc (nhiệt độ °C → % tốc độ quạt) trên đường cong quạt.
public struct FanCurveNode: Codable, Equatable, Identifiable, Sendable {
    public static let minTempC: Double = 40.0
    public static let maxTempC: Double = 102.0

    public let id: UUID
    public var tempC: Double
    public var speedPercent: Double

    public init(id: UUID = UUID(), tempC: Double, speedPercent: Double) {
        self.id = id
        let cleanTemp = tempC.isFinite ? tempC.rounded() : Self.minTempC
        let cleanSpeed = speedPercent.isFinite ? speedPercent : 100.0
        self.tempC = min(max(cleanTemp, Self.minTempC), Self.maxTempC)
        self.speedPercent = min(max(cleanSpeed, 0), 100)
    }
}

/// Hồ sơ đường cong tốc độ quạt thống nhất:
/// - Khi `systemWhenCool == true` (mặc định): để macOS Hệ thống tự quản lý êm ái khi `≤ startTempC` (85°C),
///   chỉ can thiệp tăng mượt theo đường cong khi vượt ngưỡng, giảm mượt khi hạ nhiệt và tự trả về Hệ thống ở `≤ releaseTempC` (80°C).
/// - Khi `systemWhenCool == false`: điều khiển liên tục theo đường cong ở mọi mức nhiệt độ.
public struct FanCurveProfile: Codable, Equatable, Sendable {
    public static let storageKey = "hypermac.fan.curve.profile.v2"
    public static let autoCurveEnabledKey = "hypermac.fan.autoCurveEnabled.v1"
    private static let legacyThermalBoostKey = "hypermac.fan.thermalBoost.v1"
    public static let hysteresisC: Double = 5.0

    public var source: FanThermalSource
    public var nodes: [FanCurveNode]
    public var systemWhenCool: Bool

    /// Ngưỡng nhiệt bắt đầu kích hoạt khi bật `systemWhenCool` (mặc định 85°C).
    public var startTempC: Double { nodes.first?.tempC ?? 85.0 }

    /// Ngưỡng nhiệt trả về Hệ thống (trễ 5°C chống bật/tắt liên tục, mặc định 80°C).
    public var releaseTempC: Double { max(35.0, startTempC - Self.hysteresisC) }

    public static let defaultProfile = FanCurveProfile(
        source: .hotspot,
        nodes: [
            FanCurveNode(tempC: 85, speedPercent: 50),
            FanCurveNode(tempC: 90, speedPercent: 70),
            FanCurveNode(tempC: 95, speedPercent: 85),
            FanCurveNode(tempC: 100, speedPercent: 100),
        ],
        systemWhenCool: true
    )

    public init(
        source: FanThermalSource = .hotspot,
        nodes: [FanCurveNode],
        systemWhenCool: Bool = true
    ) {
        self.source = source
        self.nodes = Self.normalized(nodes)
        self.systemWhenCool = systemWhenCool
    }

    private enum CodingKeys: String, CodingKey {
        case source, nodes, systemWhenCool
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedSource = try c.decodeIfPresent(FanThermalSource.self, forKey: .source) ?? .hotspot
        let decodedNodes = try c.decodeIfPresent([FanCurveNode].self, forKey: .nodes) ?? Self.defaultProfile.nodes
        let decodedSystemWhenCool = try c.decodeIfPresent(Bool.self, forKey: .systemWhenCool) ?? true
        self.init(source: decodedSource, nodes: decodedNodes, systemWhenCool: decodedSystemWhenCool)
    }

    /// Chuẩn hóa: đảm bảo 2...63 mốc hợp lệ, nhiệt độ tăng nghiêm ngặt ≥ 1°C trong [40, 102]
    /// (forward + backward pass) và tốc độ không giảm khi nhiệt độ tăng (running maximum).
    public static func normalized(_ raw: [FanCurveNode]) -> [FanCurveNode] {
        let maxCount = Int(FanCurveNode.maxTempC - FanCurveNode.minTempC) + 1
        guard raw.count >= 2, raw.count <= maxCount else { return defaultProfile.nodes }

        var sorted = raw.map { FanCurveNode(id: $0.id, tempC: $0.tempC, speedPercent: $0.speedPercent) }
            .sorted { a, b in
                if a.tempC != b.tempC { return a.tempC < b.tempC }
                return a.speedPercent < b.speedPercent
            }

        // Forward pass: enforce strict +1°C spacing upward
        for i in 1..<sorted.count {
            sorted[i].tempC = max(sorted[i].tempC, sorted[i - 1].tempC + 1)
        }
        // Clamp top to maxTempC, then backward pass so clustered upper-bound nodes separate cleanly (e.g. [99, 100, 101, 102])
        sorted[sorted.count - 1].tempC = min(sorted[sorted.count - 1].tempC, FanCurveNode.maxTempC)
        for i in stride(from: sorted.count - 2, through: 0, by: -1) {
            sorted[i].tempC = min(sorted[i].tempC, sorted[i + 1].tempC - 1)
        }
        // Clamp bottom to minTempC and final forward guarantee
        sorted[0].tempC = max(sorted[0].tempC, FanCurveNode.minTempC)
        for i in 1..<sorted.count {
            sorted[i].tempC = max(sorted[i].tempC, sorted[i - 1].tempC + 1)
        }

        // Monotonic non-decreasing speedPercent with rising temperature
        var runningMax = sorted[0].speedPercent
        for i in 0..<sorted.count {
            runningMax = max(runningMax, sorted[i].speedPercent)
            sorted[i].speedPercent = min(max(runningMax, 0), 100)
        }
        return sorted
    }

    /// Nội suy tuyến tính thuần trên danh sách mốc `nodes` ([0...100]).
    public func targetPercent(forTempC tempC: Double) -> Double {
        let sorted = Self.normalized(nodes)
        guard tempC.isFinite else { return 100.0 }
        if tempC <= sorted[0].tempC {
            return sorted[0].speedPercent
        }
        if let last = sorted.last, tempC >= last.tempC {
            return last.speedPercent
        }
        for i in 0..<(sorted.count - 1) {
            let a = sorted[i]
            let b = sorted[i + 1]
            if tempC >= a.tempC && tempC <= b.tempC {
                let span = b.tempC - a.tempC
                guard span > 0.001 else { return max(a.speedPercent, b.speedPercent) }
                let fraction = (tempC - a.tempC) / span
                let value = a.speedPercent + fraction * (b.speedPercent - a.speedPercent)
                return min(max(value, 0), 100)
            }
        }
        return sorted.last?.speedPercent ?? 100.0
    }

    /// Phần trăm mục tiêu khi đường cong đang hoạt động:
    /// - `!tempC.isFinite`: fail-safe 100%.
    /// - `systemWhenCool == false`: trả `targetPercent(forTempC:)` (dưới mốc đầu giữ `nodes[0].speedPercent`).
    /// - `systemWhenCool == true`: trên `startTempC` nội suy theo `nodes`; trong vùng giảm nhiệt `(releaseTempC, startTempC)`
    ///   hạ tuyến tính mượt về `taperFloor = min(nodes[0].speedPercent, 30%)` trước khi trả về Hệ thống tại `≤ releaseTempC`.
    public func activeTargetPercent(forTempC tempC: Double) -> Double {
        guard tempC.isFinite else { return 100.0 }
        guard systemWhenCool else { return targetPercent(forTempC: tempC) }
        let sorted = Self.normalized(nodes)
        let start = sorted[0].tempC
        if tempC >= start {
            return targetPercent(forTempC: tempC)
        }
        let release = max(35.0, start - Self.hysteresisC)
        let firstSpeed = sorted[0].speedPercent
        let taperFloor = min(firstSpeed, 30.0)
        if tempC <= release {
            return taperFloor
        }
        let span = start - release
        guard span > 0.001 else { return taperFloor }
        let fraction = (tempC - release) / span
        let value = taperFloor + fraction * (firstSpeed - taperFloor)
        return min(max(value, 0), 100)
    }

    /// Chỉ gửi lệnh điều chỉnh quạt mới nếu chênh lệch % đủ lớn (tránh quạt nhảy RPM liên tục).
    public static func shouldApplyNewTarget(currentPercent: Double?, desiredPercent: Double, minDelta: Double = 3.0) -> Bool {
        guard let currentPercent, currentPercent.isFinite else { return true }
        return abs(desiredPercent - currentPercent) >= minDelta
    }

    public static let legacyStorageKey = "hypermac.fan.curve.profile.v1"

    public static func load(from defaults: UserDefaults = .standard) -> FanCurveProfile {
        if let data = defaults.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode(FanCurveProfile.self, from: data) {
            return FanCurveProfile(
                source: decoded.source,
                nodes: decoded.nodes,
                systemWhenCool: decoded.systemWhenCool
            )
        }
        // Migrate compatible customized v1 profiles (startTempC >= 85°C) while upgrading old 45°C-start defaults to the new >85°C profile (#745, #756).
        if let legacyData = defaults.data(forKey: legacyStorageKey),
           let legacy = try? JSONDecoder().decode(FanCurveProfile.self, from: legacyData) {
            let migrated = FanCurveProfile(
                source: legacy.source,
                nodes: legacy.nodes,
                systemWhenCool: legacy.systemWhenCool
            )
            if migrated.startTempC >= 85.0 {
                return migrated
            }
        }
        return .defaultProfile
    }

    public func save(to defaults: UserDefaults = .standard) {
        let clean = FanCurveProfile(source: source, nodes: nodes, systemWhenCool: systemWhenCool)
        if let data = try? JSONEncoder().encode(clean) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }

    /// Tải trạng thái bật/tắt tự động chế độ Theo nhiệt; di trú một lần từ khóa legacy `hypermac.fan.thermalBoost.v1`
    /// để không bao giờ tự bật lại nếu người dùng phiên bản cũ đã tắt rõ ràng.
    public static func loadAutoCurveEnabled(from defaults: UserDefaults = .standard, defaultValue: Bool = true) -> Bool {
        if defaults.object(forKey: autoCurveEnabledKey) != nil {
            return defaults.bool(forKey: autoCurveEnabledKey)
        }
        if let legacyData = defaults.data(forKey: legacyThermalBoostKey) {
            struct LegacyBoostOptOut: Decodable { let isEnabled: Bool }
            if let legacy = try? JSONDecoder().decode(LegacyBoostOptOut.self, from: legacyData) {
                return legacy.isEnabled
            }
        }
        return defaultValue
    }

    public static func saveAutoCurveEnabled(_ enabled: Bool, to defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: autoCurveEnabledKey)
    }
}

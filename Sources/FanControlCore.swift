import Foundation

struct FanChannel: Equatable, Sendable {
    let id: Int
    let minimum: Double
    let maximum: Double
    var actual: Double?
    var target: Double?
    var manual: Bool?
    var hasValidRange: Bool {
        minimum.isFinite && maximum.isFinite && minimum >= 0 && maximum > 0 && minimum <= maximum && maximum <= 100_000
    }
}

struct FanThermalSample: Sendable {
    let peak: Double
    let timestamp: TimeInterval
    let cpuAverage: Double?
    let cpuPeak: Double?
    let hotspot: Double?

    init(
        peak: Double,
        timestamp: TimeInterval,
        cpuAverage: Double? = nil,
        cpuPeak: Double? = nil,
        hotspot: Double? = nil
    ) {
        self.peak = peak
        self.timestamp = timestamp
        self.cpuAverage = cpuAverage
        self.cpuPeak = cpuPeak
        self.hotspot = hotspot
    }

    func isFresh(at now: TimeInterval) -> Bool {
        peak.isFinite && peak >= 10 && peak < 125 && now >= timestamp && now - timestamp <= 6
    }

    func temperature(for source: FanThermalSource) -> Double? {
        switch source {
        case .cpuAverage: return cpuAverage ?? cpuPeak ?? peak
        case .cpuPeak: return cpuPeak ?? peak
        case .hotspot: return hotspot ?? peak
        }
    }
}

enum FanTargetSpec: Equatable, Sendable {
    /// Proportional scaling across all fans (used by Medium/High/Manual slider/Curve).
    case proportional(Double)
    /// Per-fan clamped absolute RPM (used by Thermal Auto-Boost; when `floorHighCoolingWhenHot`
    /// is true and peak >= 95°C, each fan is floored at 80% maxRPM and current actual RPM).
    case absoluteRPM(Double, floorHighCoolingWhenHot: Bool = true)

    var isValid: Bool {
        switch self {
        case .proportional(let r): return r.isFinite
        case .absoluteRPM(let rpm, _): return rpm.isFinite && rpm >= 0
        }
    }

    func resolveTargets(for channels: [FanChannel], peakTempC: Double? = nil) -> [Int] {
        switch self {
        case .proportional(let ratio):
            let clamped = min(max(ratio, 0), 1)
            return channels.map {
                Int(min(max(($0.maximum * clamped).rounded(), $0.minimum), $0.maximum))
            }
        case .absoluteRPM(let rpm, let floorHot):
            return channels.map { ch in
                var desired = rpm
                if floorHot, let peakTempC, peakTempC >= FanControlCore.lowSpeedMaxSafeTempC {
                    desired = max(desired, ch.maximum * 0.80)
                    if let actual = ch.actual, actual.isFinite {
                        desired = max(desired, actual)
                    }
                }
                return Int(min(max(desired.rounded(), ch.minimum), ch.maximum))
            }
        }
    }

    func isHighCooling(for channels: [FanChannel]) -> Bool {
        guard !channels.isEmpty else { return false }
        let targets = resolveTargets(for: channels, peakTempC: FanControlCore.lowSpeedMaxSafeTempC)
        return zip(channels, targets).allSatisfy { ch, target in
            ch.maximum > 0 && Double(target) >= ch.maximum * FanControlCore.highCoolingRatioThreshold
        }
    }
}

enum FanThermalSafetyVerdict: Equatable, Sendable {
    case safe
    case missingSensor
    case unsafeTemperature(peak: Double, limit: Double)
}

enum FanWriteFailure: String, Error, Sendable {
    case modeWrite = "mode_write"
    case modeRead = "mode_read"
    case modeIgnored = "mode_ignored"
    case targetWrite = "target_write"
    case targetFormat = "target_format"
    case testMode = "test_mode"
    case range, verification, helper
}

protocol FanHardware: Sendable {
    func channels() -> [FanChannel]
    func helperVersion() -> Int
    func temperature() -> FanThermalSample?
    func setRPM(_ rpm: Int, fan: Int) -> Result<Void, FanWriteFailure>
    func restoreAuto(fan: Int) -> Bool
    func autoIsConfirmed(fans: [Int]) -> Bool
}

enum FanOperationResult: Equatable {
    case applied
    case automatic
    case restoredAfterFailure(fan: Int?, reason: FanWriteFailure)
    case unconfirmed
    case missingSensor
    case missingSensorUnconfirmed
    case unsafeTemperature
    case unsafeTemperatureUnconfirmed
    case superseded
}

/// This object is driven on one serial queue. Only the cancellation counter crosses threads.
final class FanControlCore: @unchecked Sendable {
    /// Accounts for integer RPM rounding (e.g. `round(7199 * 0.80) / 7199 = 0.79997`).
    static let highCoolingRatioThreshold: Double = 0.795
    /// Max peak temperature allowed when pinning fans below high cooling (< 80%).
    static let lowSpeedMaxSafeTempC: Double = 95.0
    /// Max peak temperature allowed even at high cooling (>= 80% and not slower than current RPM).
    static let highSpeedMaxSafeTempC: Double = 105.0
    /// Hysteresis temperature required to auto-clear a latched `safetyTripped` state in System mode.
    static let recoveryTempC: Double = 80.0

    private let lock = NSLock()
    private var generation: UInt64 = 0
    let hardware: any FanHardware
    private let attempts: Int
    private let pause: @Sendable () -> Void

    init(hardware: any FanHardware, attempts: Int = 15,
         pause: @escaping @Sendable () -> Void = { Thread.sleep(forTimeInterval: 0.1) }) {
        self.hardware = hardware; self.attempts = attempts; self.pause = pause
    }
    func begin() -> UInt64 { lock.lock(); defer { lock.unlock() }; generation &+= 1; return generation }
    func isCurrent(_ token: UInt64) -> Bool { lock.lock(); defer { lock.unlock() }; return token == generation }

    /// Direction-aware thermal safety check shared by `apply()`, `poll()`, and `evaluateCurveNow()`.
    static func evaluateThermalSafety(
        sample: FanThermalSample?,
        targets: [Int],
        channels: [FanChannel],
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> FanThermalSafetyVerdict {
        guard let sample, sample.isFresh(at: now) else {
            return .missingSensor
        }
        if sample.peak >= highSpeedMaxSafeTempC {
            return .unsafeTemperature(peak: sample.peak, limit: highSpeedMaxSafeTempC)
        }
        if sample.peak < lowSpeedMaxSafeTempC {
            return .safe
        }
        // In 95..<105°C: allow only high-cooling targets (>= 79.5% maxRPM AND never slowing a hot fan).
        guard targets.count == channels.count, !channels.isEmpty else {
            return .unsafeTemperature(peak: sample.peak, limit: lowSpeedMaxSafeTempC)
        }
        let allHighCooling = zip(channels, targets).allSatisfy { ch, target in
            guard ch.maximum > 0 else { return false }
            let meetsRatio = Double(target) >= ch.maximum * highCoolingRatioThreshold
            let notSlowerThanActual: Bool
            if let actual = ch.actual, actual.isFinite {
                notSlowerThanActual = Double(target) >= min(ch.maximum, actual) - 200
            } else {
                notSlowerThanActual = true
            }
            return meetsRatio && notSlowerThanActual
        }
        return allHighCooling ? .safe : .unsafeTemperature(peak: sample.peak, limit: lowSpeedMaxSafeTempC)
    }

    /// Always attempt every fan, even if one restore fails. A successful command alone is insufficient.
    func restore(fans: [Int]) -> Bool {
        guard !fans.isEmpty else { return true }
        var writesOK = true
        for id in fans { if !hardware.restoreAuto(fan: id) { writesOK = false } }
        for attempt in 0..<attempts {
            if hardware.autoIsConfirmed(fans: fans) { return writesOK }
            if attempt + 1 < attempts { pause() }
        }
        return false
    }

    func apply(ratio: Double, channels: [FanChannel], token: UInt64) -> FanOperationResult {
        apply(target: .proportional(ratio), channels: channels, token: token)
    }

    func apply(target: FanTargetSpec, channels: [FanChannel], token: UInt64) -> FanOperationResult {
        guard isCurrent(token) else { return .superseded }
        let ids = channels.map(\.id)
        func fail(verdict: FanThermalSafetyVerdict? = nil, fan: Int? = nil, reason: FanWriteFailure = .range) -> FanOperationResult {
            let restored = restore(fans: ids)
            if !isCurrent(token) { return .superseded }
            if let verdict {
                switch verdict {
                case .missingSensor:
                    return restored ? .missingSensor : .missingSensorUnconfirmed
                case .unsafeTemperature:
                    return restored ? .unsafeTemperature : .unsafeTemperatureUnconfirmed
                case .safe:
                    break
                }
            }
            return restored ? .restoredAfterFailure(fan: fan, reason: reason) : .unconfirmed
        }
        guard !channels.isEmpty, channels.allSatisfy(\.hasValidRange), target.isValid else { return fail() }
        let initialSample = hardware.temperature()
        let targets = target.resolveTargets(for: channels, peakTempC: initialSample?.peak)
        let initialVerdict = Self.evaluateThermalSafety(sample: initialSample, targets: targets, channels: channels)
        guard initialVerdict == .safe else { return fail(verdict: initialVerdict) }

        for (channel, targetRPM) in zip(channels, targets) {
            guard isCurrent(token) else { _ = restore(fans: ids); return .superseded }
            let stepVerdict = Self.evaluateThermalSafety(sample: hardware.temperature(), targets: targets, channels: channels)
            guard stepVerdict == .safe else { return fail(verdict: stepVerdict) }
            if case let .failure(reason) = hardware.setRPM(targetRPM, fan: channel.id) {
                return fail(fan: channel.id, reason: reason)
            }
        }
        // Verify all channels on the same queue. No old delayed callback can affect a newer command.
        var unverifiedFan: Int?
        for attempt in 0..<attempts {
            guard isCurrent(token) else { _ = restore(fans: ids); return .superseded }
            let verifyVerdict = Self.evaluateThermalSafety(sample: hardware.temperature(), targets: targets, channels: channels)
            guard verifyVerdict == .safe else { return fail(verdict: verifyVerdict) }
            let actual = hardware.channels()
            unverifiedFan = zip(channels, targets).first { channel, targetRPM in
                !actual.contains { $0.id == channel.id && $0.manual == true &&
                    $0.target.map { abs($0 - Double(targetRPM)) <= 5 } == true }
            }?.0.id
            if unverifiedFan == nil { return .applied }
            if attempt + 1 < attempts { pause() }
        }
        return fail(fan: unverifiedFan, reason: .verification)
    }
}

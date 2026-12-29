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

    /// Resolves per-channel integer RPM targets; returns `nil` if any channel has an invalid/NaN range.
    func resolveTargets(for channels: [FanChannel], peakTempC: Double? = nil) -> [Int]? {
        guard !channels.isEmpty, channels.allSatisfy(\.hasValidRange) else { return nil }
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

    /// Evaluates high-cooling eligibility against the ACTUAL temperature (no fabricated peak).
    func isHighCooling(for channels: [FanChannel], peakTempC: Double? = nil) -> Bool {
        guard let targets = resolveTargets(for: channels, peakTempC: peakTempC) else { return false }
        return zip(channels, targets).allSatisfy { ch, target in
            let meetsRatio = ch.maximum > 0 && Double(target) >= ch.maximum * FanControlCore.highCoolingRatioThreshold
            let fasterThanActual: Bool
            if let actual = ch.actual, actual.isFinite {
                fasterThanActual = Double(target) >= ch.maximum * 0.65 && Double(target) >= min(ch.maximum, actual) + 100
            } else {
                fasterThanActual = false
            }
            return meetsRatio || fasterThanActual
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
    case applied(targets: [Int: Int])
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
    /// Max peak temperature allowed when setting lower manual speeds (< 80% and not speeding up).
    static let lowSpeedMaxSafeTempC: Double = 95.0
    /// Max peak temperature allowed even for high-cooling overrides.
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
    /// In 95..<105°C, requires valid live `actual` RPM on every channel and allows targets that either:
    ///   (a) run at high cooling (>= 79.5% maxRPM) without slowing the current fan (> 200 RPM drop), OR
    ///   (b) actively increase cooling above what macOS is currently spinning (`>= actual + 100 RPM`).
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
        guard targets.count == channels.count, !channels.isEmpty else {
            return .unsafeTemperature(peak: sample.peak, limit: lowSpeedMaxSafeTempC)
        }
        let allSafeCooling = zip(channels, targets).allSatisfy { ch, target in
            guard ch.hasValidRange, let actual = ch.actual, actual.isFinite else { return false }
            let clampedActual = min(ch.maximum, actual)
            let highCoolingNotSlowing = Double(target) >= ch.maximum * highCoolingRatioThreshold
                && Double(target) >= clampedActual - 200
            let activelySpeedingUp = Double(target) >= ch.maximum * 0.65
                && Double(target) >= clampedActual + 100
            return highCoolingNotSlowing || activelySpeedingUp
        }
        return allSafeCooling ? .safe : .unsafeTemperature(peak: sample.peak, limit: lowSpeedMaxSafeTempC)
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

        // Read live hardware channels BEFORE resolving and validating targets so stale RPM snapshots
        // never allow slowing down a fan that macOS has already accelerated.
        let liveInitial = hardware.channels()
        let activeChannels = (liveInitial.count == channels.count && liveInitial.allSatisfy(\.hasValidRange))
            ? liveInitial
            : channels

        let initialSample = hardware.temperature()
        guard let targets = target.resolveTargets(for: activeChannels, peakTempC: initialSample?.peak) else {
            return fail()
        }
        let initialVerdict = Self.evaluateThermalSafety(sample: initialSample, targets: targets, channels: activeChannels)
        guard initialVerdict == .safe else { return fail(verdict: initialVerdict) }

        for (channel, targetRPM) in zip(activeChannels, targets) {
            guard isCurrent(token) else { _ = restore(fans: ids); return .superseded }
            let stepVerdict = Self.evaluateThermalSafety(sample: hardware.temperature(), targets: targets, channels: activeChannels)
            guard stepVerdict == .safe else { return fail(verdict: stepVerdict) }
            if case let .failure(reason) = hardware.setRPM(targetRPM, fan: channel.id) {
                return fail(fan: channel.id, reason: reason)
            }
        }
        // Verify all channels on the same queue. No old delayed callback can affect a newer command.
        var unverifiedFan: Int?
        for attempt in 0..<attempts {
            guard isCurrent(token) else { _ = restore(fans: ids); return .superseded }
            let actual = hardware.channels()
            let checkChannels = (actual.count == activeChannels.count && actual.allSatisfy(\.hasValidRange))
                ? actual
                : activeChannels
            let verifyVerdict = Self.evaluateThermalSafety(sample: hardware.temperature(), targets: targets, channels: checkChannels)
            guard verifyVerdict == .safe else { return fail(verdict: verifyVerdict) }
            unverifiedFan = zip(activeChannels, targets).first { channel, targetRPM in
                !actual.contains { $0.id == channel.id && $0.manual == true &&
                    $0.target.map { abs($0 - Double(targetRPM)) <= 5 } == true }
            }?.0.id
            if unverifiedFan == nil {
                var appliedMap: [Int: Int] = [:]
                for (ch, rpm) in zip(activeChannels, targets) { appliedMap[ch.id] = rpm }
                return .applied(targets: appliedMap)
            }
            if attempt + 1 < attempts { pause() }
        }
        return fail(fan: unverifiedFan, reason: .verification)
    }
}

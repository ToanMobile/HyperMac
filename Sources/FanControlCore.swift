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
    /// Per-fan clamped absolute RPM (used by Thermal Auto-Boost).
    /// - `floorHighCoolingWhenHot`: at >= 95°C (or while recovering from a safety trip), floors each fan at 80% maxRPM.
    /// - `preserveMinimumPerChannel`: optional per-channel floor (e.g. live actual or prior faster target on boost start/escalation)
    ///   so Auto-Boost NEVER slows an already-faster fan, while steady-state polls leave it empty to avoid chasing tachometer jitter.
    case absoluteRPM(Double, floorHighCoolingWhenHot: Bool = true, preserveMinimumPerChannel: [Int: Int] = [:])

    var isValid: Bool {
        switch self {
        case .proportional(let r): return r.isFinite
        case .absoluteRPM(let rpm, _, _): return rpm.isFinite && rpm >= 0
        }
    }

    /// Resolves per-channel integer RPM targets; returns `nil` if any channel has an invalid/NaN range.
    func resolveTargets(
        for channels: [FanChannel],
        peakTempC: Double? = nil,
        forceHighCoolingFloor: Bool = false
    ) -> [Int]? {
        guard !channels.isEmpty, channels.allSatisfy(\.hasValidRange) else { return nil }
        switch self {
        case .proportional(let ratio):
            let clamped = min(max(ratio, 0), 1)
            return channels.map {
                Int(min(max(($0.maximum * clamped).rounded(), $0.minimum), $0.maximum))
            }
        case .absoluteRPM(let rpm, let floorHot, let preserveMin):
            let applyHotFloor = floorHot && (forceHighCoolingFloor || (peakTempC ?? 0) >= FanControlCore.lowSpeedMaxSafeTempC)
            return channels.map { ch in
                var desired = rpm
                if applyHotFloor {
                    desired = max(desired, ch.maximum * 0.80)
                }
                if let floor = preserveMin[ch.id] {
                    desired = max(desired, Double(floor))
                }
                return Int(min(max(desired.rounded(), ch.minimum), ch.maximum))
            }
        }
    }

    /// Evaluates high-cooling eligibility against the ACTUAL temperature and targets.
    static func areTargetsHighCooling(
        targets: [Int],
        channels: [FanChannel],
        isNewOverride: Bool = true
    ) -> Bool {
        guard targets.count == channels.count, !channels.isEmpty else { return false }
        return zip(channels, targets).allSatisfy { ch, target in
            guard ch.hasValidRange else { return false }
            let meetsHighRatio = Double(target) >= ch.maximum * FanControlCore.highCoolingRatioThreshold
            if let actual = ch.actual, actual.isFinite {
                let clampedActual = min(ch.maximum, actual)
                let notSlowing = Double(target) >= clampedActual - 200
                if meetsHighRatio && notSlowing { return true }
                if Double(target) >= ch.maximum * 0.65 {
                    return isNewOverride
                        ? Double(target) >= clampedActual + 100
                        : Double(target) >= clampedActual - 200
                }
                return false
            }
            return meetsHighRatio
        }
    }

    func isHighCooling(for channels: [FanChannel], peakTempC: Double? = nil, forceHighCoolingFloor: Bool = false) -> Bool {
        guard let targets = resolveTargets(for: channels, peakTempC: peakTempC, forceHighCoolingFloor: forceHighCoolingFloor) else {
            return false
        }
        return Self.areTargetsHighCooling(targets: targets, channels: channels, isNewOverride: true)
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
    /// Max peak temperature allowed when setting lower manual speeds (< 65% or slowing hot fan).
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
    /// - `isNewOverride == true` (authorizing a fresh override): in 95..<105°C, allows either high cooling
    ///   (>= 79.5% maxRPM and not slowing > 200 RPM below live actual) OR mid-high acceleration
    ///   (>= 65% maxRPM and >= live actual + 100 RPM).
    /// - `isNewOverride == false` (verification & steady-state `poll()`): allows holding an already-authorized
    ///   >= 65% speed once the physical fan catches up (`>= live actual - 200 RPM`) without self-tripping.
    /// - Missing live `actual` RPM in 95..<105°C returns `.missingSensor` (never misreported as overheating).
    static func evaluateThermalSafety(
        sample: FanThermalSample?,
        targets: [Int],
        channels: [FanChannel],
        now: TimeInterval = ProcessInfo.processInfo.systemUptime,
        isNewOverride: Bool = true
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
            return .missingSensor
        }
        guard channels.allSatisfy({ $0.hasValidRange && ($0.actual?.isFinite == true) }) else {
            return .missingSensor
        }
        let allSafeCooling = zip(channels, targets).allSatisfy { ch, target in
            let clampedActual = min(ch.maximum, ch.actual!)
            let highCoolingNotSlowing = Double(target) >= ch.maximum * highCoolingRatioThreshold
                && Double(target) >= clampedActual - 200
            let midHighCooling: Bool
            if Double(target) >= ch.maximum * 0.65 {
                midHighCooling = isNewOverride
                    ? Double(target) >= clampedActual + 100
                    : Double(target) >= clampedActual - 200
            } else {
                midHighCooling = false
            }
            return highCoolingNotSlowing || midHighCooling
        }
        return allSafeCooling ? .safe : .unsafeTemperature(peak: sample.peak, limit: lowSpeedMaxSafeTempC)
    }

    /// Always attempt every fan, even if one restore fails. Confirm via live hardware readback:
    /// on multi-fan Apple Silicon Macs (e.g. M4 Pro), clearing fan 0 while fan 1 is still manual
    /// can make the first per-fan helper call see `Ftst=1`, and `Ftst` takes ~0.5–0.6s to settle
    /// to `0` after all fans return to automatic mode.
    func restore(fans: [Int]) -> Bool {
        guard !fans.isEmpty else { return true }
        for id in fans { _ = hardware.restoreAuto(fan: id) }
        for attempt in 0..<attempts {
            if hardware.autoIsConfirmed(fans: fans) { return true }
            if attempt + 1 < attempts { pause() }
        }
        return false
    }

    func apply(
        ratio: Double,
        channels: [FanChannel],
        token: UInt64,
        requireHighCoolingLatch: Bool = false
    ) -> FanOperationResult {
        apply(target: .proportional(ratio), channels: channels, token: token, requireHighCoolingLatch: requireHighCoolingLatch)
    }

    func apply(
        target: FanTargetSpec,
        channels: [FanChannel],
        token: UInt64,
        requireHighCoolingLatch: Bool = false
    ) -> FanOperationResult {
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

        // Read live hardware channels strictly (fail-closed on empty/invalid live telemetry — never fall back to stale snapshot!).
        let liveInitial = hardware.channels()
        guard liveInitial.count == channels.count, liveInitial.allSatisfy(\.hasValidRange) else {
            return fail(verdict: .missingSensor)
        }

        let initialSample = hardware.temperature()
        guard let targets = target.resolveTargets(
            for: liveInitial,
            peakTempC: initialSample?.peak,
            forceHighCoolingFloor: requireHighCoolingLatch
        ) else {
            return fail(verdict: .missingSensor)
        }
        let initialVerdict = Self.evaluateThermalSafety(
            sample: initialSample,
            targets: targets,
            channels: liveInitial,
            isNewOverride: true
        )
        guard initialVerdict == .safe else { return fail(verdict: initialVerdict) }

        if requireHighCoolingLatch && !FanTargetSpec.areTargetsHighCooling(targets: targets, channels: liveInitial, isNewOverride: true) {
            return fail(verdict: .unsafeTemperature(peak: initialSample?.peak ?? 0, limit: Self.lowSpeedMaxSafeTempC))
        }

        var wroteAnyFan = false
        for (idx, (channel, targetRPM)) in zip(liveInitial, targets).enumerated() {
            guard isCurrent(token) else {
                if wroteAnyFan { _ = restore(fans: ids) }
                return .superseded
            }
            // Refresh live fan telemetry before each remaining fan write so fan 1 cannot be slowed
            // if macOS accelerated it while fan 0 was being written (#373).
            let stepChannels: [FanChannel]
            if idx == 0 {
                stepChannels = liveInitial
            } else {
                let refreshed = hardware.channels()
                guard refreshed.count == channels.count, refreshed.allSatisfy(\.hasValidRange) else {
                    return fail(verdict: .missingSensor)
                }
                stepChannels = refreshed
            }
            let stepSample = hardware.temperature()
            if idx > 0 {
                let writtenVerdict = Self.evaluateThermalSafety(
                    sample: stepSample,
                    targets: Array(targets[0..<idx]),
                    channels: Array(stepChannels[0..<idx]),
                    isNewOverride: false
                )
                guard writtenVerdict == .safe else { return fail(verdict: writtenVerdict) }
            }
            let remainingVerdict = Self.evaluateThermalSafety(
                sample: stepSample,
                targets: Array(targets[idx...]),
                channels: Array(stepChannels[idx...]),
                isNewOverride: true
            )
            guard remainingVerdict == .safe else { return fail(verdict: remainingVerdict) }
            wroteAnyFan = true
            if case let .failure(reason) = hardware.setRPM(targetRPM, fan: channel.id) {
                return fail(fan: channel.id, reason: reason)
            }
        }
        // Verify all channels on the same queue. No old delayed callback can affect a newer command.
        var unverifiedFan: Int?
        for attempt in 0..<attempts {
            guard isCurrent(token) else {
                _ = restore(fans: ids)
                return .superseded
            }
            let actual = hardware.channels()
            guard actual.count == channels.count, actual.allSatisfy(\.hasValidRange) else {
                return fail(verdict: .missingSensor)
            }
            let verifyVerdict = Self.evaluateThermalSafety(
                sample: hardware.temperature(),
                targets: targets,
                channels: actual,
                isNewOverride: false
            )
            guard verifyVerdict == .safe else { return fail(verdict: verifyVerdict) }
            unverifiedFan = zip(liveInitial, targets).first { channel, targetRPM in
                !actual.contains { $0.id == channel.id && $0.manual == true &&
                    $0.target.map { abs($0 - Double(targetRPM)) <= 5 } == true }
            }?.0.id
            if unverifiedFan == nil {
                guard isCurrent(token) else {
                    _ = restore(fans: ids)
                    return .superseded
                }
                var appliedMap: [Int: Int] = [:]
                for (ch, rpm) in zip(liveInitial, targets) { appliedMap[ch.id] = rpm }
                return .applied(targets: appliedMap)
            }
            if attempt + 1 < attempts { pause() }
        }
        return fail(fan: unverifiedFan, reason: .verification)
    }
}

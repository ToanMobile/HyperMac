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
    /// Explicit per-channel target RPMs (used by Thermal Auto-Boost overlay).
    case perChannel([Int: Int])

    var isValid: Bool {
        switch self {
        case .proportional(let r): return r.isFinite
        case .perChannel(let map): return !map.isEmpty && map.values.allSatisfy { $0 >= 0 && $0 <= 100_000 }
        }
    }

    /// Resolves per-channel integer RPM targets; returns `nil` if any channel has an invalid/NaN range.
    func resolveTargets(for channels: [FanChannel]) -> [Int]? {
        guard !channels.isEmpty, channels.allSatisfy(\.hasValidRange) else { return nil }
        switch self {
        case .proportional(let ratio):
            let clamped = min(max(ratio, 0), 1)
            return channels.map {
                Int(min(max(($0.maximum * clamped).rounded(), $0.minimum), $0.maximum))
            }
        case .perChannel(let map):
            var resolved: [Int] = []
            resolved.reserveCapacity(channels.count)
            for ch in channels {
                guard let want = map[ch.id] else { return nil }
                resolved.append(Int(min(max(Double(want), ch.minimum), ch.maximum)))
            }
            return resolved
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
    var isHelperBinaryPresent: Bool { get }
    func channels() -> [FanChannel]
    func helperVersion() -> Int
    func temperature() -> FanThermalSample?
    func setRPM(_ rpm: Int, fan: Int) -> Result<Void, FanWriteFailure>
    func restoreAuto(fan: Int) -> Bool
    func autoIsConfirmed(fans: [Int]) -> Bool
}

extension FanHardware {
    var isHelperBinaryPresent: Bool { false }
}

enum FanOperationResult: Equatable {
    case applied(targets: [Int: Int])
    case automatic
    case restoredAfterFailure(fan: Int?, reason: FanWriteFailure)
    case unconfirmed(unrestoredIDs: [Int])
    case missingSensor
    case missingSensorUnconfirmed(unrestoredIDs: [Int])
    case unsafeTemperature(isEmergency: Bool)
    case unsafeTemperatureUnconfirmed(isEmergency: Bool, unrestoredIDs: [Int])
    case externalTakeoverUnconfirmed(unrestoredIDs: [Int])
    case superseded
}

/// This object is driven on one serial queue. Only the cancellation counter crosses threads.
final class FanControlCore: @unchecked Sendable {
    /// Max peak temperature allowed when setting lower manual speeds (< 65% or slowing hot fan).
    static let lowSpeedMaxSafeTempC: Double = 95.0
    /// Hysteresis temperature below which a raised 80% hot-boost floor may release.
    static let hotFloorReleaseTempC: Double = 92.0
    /// Max peak temperature allowed even for high-cooling overrides.
    static let highSpeedMaxSafeTempC: Double = 105.0
    /// Hysteresis temperature required to auto-clear an idle `safetyTripped` indicator in System mode.
    static let recoveryTempC: Double = 80.0

    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var claimedFanIDs: Set<Int> = []
    private var observedEmergencyOverheat = false
    let hardware: any FanHardware
    private let attempts: Int
    private let pause: @Sendable () -> Void

    init(hardware: any FanHardware, attempts: Int = 15,
         pause: @escaping @Sendable () -> Void = { Thread.sleep(forTimeInterval: 0.1) }) {
        self.hardware = hardware; self.attempts = attempts; self.pause = pause
    }
    func begin() -> UInt64 { beginTransition().token }
    func beginTransition() -> (token: UInt64, previousClaimedIDs: Set<Int>, observedEmergency: Bool) {
        lock.lock(); defer { lock.unlock() }
        generation &+= 1
        let prev = claimedFanIDs
        claimedFanIDs = []
        let emergency = observedEmergencyOverheat
        observedEmergencyOverheat = false
        return (generation, prev, emergency)
    }
    func isCurrent(_ token: UInt64) -> Bool { lock.lock(); defer { lock.unlock() }; return token == generation }
    func claimFanIfCurrent(_ fanID: Int, token: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard token == generation else { return false }
        claimedFanIDs.insert(fanID)
        return true
    }
    func clearClaimedIfCurrent(_ token: UInt64) {
        lock.lock(); defer { lock.unlock() }
        if token == generation { claimedFanIDs = [] }
    }
    /// Individually retires confirmed fans from `claimedFanIDs` on partial rollback failure (#717).
    func retainOnlyClaimedIfCurrent(_ keepIDs: Set<Int>, token: UInt64) {
        lock.lock(); defer { lock.unlock() }
        if token == generation { claimedFanIDs = claimedFanIDs.intersection(keepIDs) }
    }
    func recordEmergencyOverheat() {
        lock.lock(); defer { lock.unlock() }
        observedEmergencyOverheat = true
    }
    func consumeObservedEmergencyOverheat() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let value = observedEmergencyOverheat
        observedEmergencyOverheat = false
        return value
    }

    /// Single thermal-safety rule shared by `apply()`, `poll()`, and `evaluateCurveNow()`.
    /// - Requires fresh `sample` and valid live `channels` (`hasValidRange`, finite `actual`, non-nil `manual`)
    ///   at ALL temperatures so `apply()` and `poll()` agree consistently.
    /// - `peak >= 105°C`: always `.unsafeTemperature(peak, 105)`.
    /// - `peak < 95°C`: always `.safe`.
    /// - `95°C <= peak < 105°C`: per channel `(ch, target)`:
    ///   - `highFloor = Int((ch.maximum * 0.80).rounded()) - 5`
    ///   - `midFloor  = Int((ch.maximum * 0.65).rounded())`
    ///   - Never allows `< midFloor` (prevents slow manual overrides from staying pinned at 95–104.9°C).
    ///   - When `ch.manual == true` (already manual):
    ///     - During a new write (`isWriteCheck == true`), allows holding or speeding up (`target >= max(actual, ch.target) - 5`,
    ///       blocking step-by-step downward ratcheting at 104°C while allowing 70%→71% or unchanged curve edits).
    ///     - During verification / steady-state polling (`isWriteCheck == false`), allows `target >= actual - 200` (absorbs tachometer jitter).
    ///   - When `ch.manual == false` (taking control from macOS while hot):
    ///     - Requires high cooling (`>= highFloor` and `>= actual - 200`) OR mid-high active speedup (`>= midFloor` and `>= actual + 100`).
    static func evaluateThermalSafety(
        sample: FanThermalSample?,
        targets: [Int],
        channels: [FanChannel],
        now: TimeInterval = ProcessInfo.processInfo.systemUptime,
        isWriteCheck: Bool = false
    ) -> FanThermalSafetyVerdict {
        guard let sample, sample.isFresh(at: now) else {
            return .missingSensor
        }
        if sample.peak >= highSpeedMaxSafeTempC {
            return .unsafeTemperature(peak: sample.peak, limit: highSpeedMaxSafeTempC)
        }
        guard targets.count == channels.count, !channels.isEmpty else {
            return .missingSensor
        }
        guard channels.allSatisfy({ $0.hasValidRange && ($0.actual?.isFinite == true) && $0.manual != nil }) else {
            return .missingSensor
        }
        if sample.peak < lowSpeedMaxSafeTempC {
            return .safe
        }
        // Hot manual replacement requires readable live ch.target so an unreadable F*Tg cannot bypass anti-ratchet (#450).
        if isWriteCheck && channels.contains(where: { $0.manual == true && ($0.target?.isFinite != true) }) {
            return .missingSensor
        }
        let allSafeCooling = zip(channels, targets).allSatisfy { ch, target in
            let clampedActual = min(ch.maximum, ch.actual!)
            let highFloor = Int((ch.maximum * 0.80).rounded()) - 5
            let midFloor = Int((ch.maximum * 0.65).rounded())
            guard target >= midFloor else { return false }
            if ch.manual == true {
                if isWriteCheck {
                    guard let hwTarget = ch.target, hwTarget.isFinite else { return false }
                    let targetFloor = min(ch.maximum, hwTarget)
                    // Reject any downward step below verified setpoint (zero cumulative ratchet #476) while keeping -200 RPM tachometer tolerance (#437, #447).
                    return Double(target) >= targetFloor.rounded() && Double(target) >= clampedActual - 200
                }
                return Double(target) >= clampedActual - 200
            } else {
                let highCoolingNotSlowing = target >= highFloor && Double(target) >= clampedActual - 200
                let midHighSpeedup = Double(target) >= clampedActual + 100
                return highCoolingNotSlowing || midHighSpeedup
            }
        }
        return allSafeCooling ? .safe : .unsafeTemperature(peak: sample.peak, limit: lowSpeedMaxSafeTempC)
    }

    /// Always attempt every fan, even if one restore fails. Confirm via live hardware readback:
    /// on multi-fan Apple Silicon Macs (e.g. M4 Pro), clearing fan 0 while fan 1 is still manual
    /// can make the first per-fan helper call see `Ftst=1`, and `Ftst` takes ~0.5–0.6s to settle
    /// to `0` after all fans return to automatic mode.
    func restore(fans: [Int]) -> Bool {
        restoreUnconfirmed(fans: fans).isEmpty
    }

    /// Returns the subset of `fans` whose individual automatic control could not be confirmed (`[]` = all confirmed #701).
    func restoreUnconfirmed(fans: [Int]) -> [Int] {
        guard !fans.isEmpty else { return [] }
        for id in fans { _ = hardware.restoreAuto(fan: id) }
        for attempt in 0..<attempts {
            if hardware.autoIsConfirmed(fans: fans) { return [] }
            if attempt + 1 < attempts { pause() }
        }
        let stillUnconfirmed = fans.filter { !hardware.autoIsConfirmed(fans: [$0]) }
        return stillUnconfirmed.isEmpty ? fans : stillUnconfirmed
    }

    func apply(
        ratio: Double,
        channels: [FanChannel],
        token: UInt64,
        rollbackIDs: [Int]? = nil,
        floorToLiveActual: Bool = false,
        enforceHotBoostFloor: Bool = false,
        onBoostAdjustments: (@Sendable ([Int: Int], Bool) -> Void)? = nil
    ) -> FanOperationResult {
        apply(
            target: .proportional(ratio),
            channels: channels,
            token: token,
            rollbackIDs: rollbackIDs,
            floorToLiveActual: floorToLiveActual,
            enforceHotBoostFloor: enforceHotBoostFloor,
            onBoostAdjustments: onBoostAdjustments
        )
    }

    func apply(
        target: FanTargetSpec,
        channels: [FanChannel],
        token: UInt64,
        rollbackIDs: [Int]? = nil,
        floorToLiveActual: Bool = false,
        enforceHotBoostFloor: Bool = false,
        expectedOwnedTargets: [Int: Int]? = nil,
        onBoostAdjustments: (@Sendable ([Int: Int], Bool) -> Void)? = nil
    ) -> FanOperationResult {
        guard isCurrent(token) else { return .superseded }
        let ids = Array(Set((rollbackIDs ?? []) + channels.map(\.id))).sorted()
        var writtenIDs: [Int] = []
        func align(_ raw: [FanChannel], to reference: [FanChannel]) -> [FanChannel]? {
            guard raw.count == reference.count else { return nil }
            let byID = Dictionary(uniqueKeysWithValues: raw.map { ($0.id, $0) })
            guard byID.count == reference.count else { return nil }
            var ordered: [FanChannel] = []
            ordered.reserveCapacity(reference.count)
            for ref in reference {
                guard let ch = byID[ref.id], ch.hasValidRange else { return nil }
                ordered.append(ch)
            }
            return ordered
        }
        func externallyMutatedIDs(in live: [FanChannel], unwrittenFrom startIdx: Int) -> Set<Int> {
            guard let expected = expectedOwnedTargets else { return [] }
            var mutated: Set<Int> = []
            for ch in live[startIdx...] {
                guard let exp = expected[ch.id] else { continue }
                if ch.manual == false {
                    mutated.insert(ch.id)
                } else if let hwT = ch.target, hwT.isFinite, abs(Int(hwT.rounded()) - exp) > 5 {
                    mutated.insert(ch.id)
                }
            }
            return mutated
        }
        var targetsByID: [Int: Int] = [:]
        var initialTargetsByID: [Int: Double] = [:]
        var succeededWrittenIDs: Set<Int> = []
        /// Revalidates live hardware ownership right before ANY rollback so externally claimed fans (written or unwritten)
        /// are never wiped, while never misclassifying a failed/ignored target write (still at its pre-write target) as external (#708, #709, #712, #713, #718, #722).
        func computeSafeRollbackTargets(extraExclude: Set<Int> = []) -> (rollback: [Int], externalClaimDetected: Bool) {
            let baseRollback = floorToLiveActual ? writtenIDs : ids
            let liveNow = hardware.channels()
            let writtenSet = Set(writtenIDs)
            var externalClaimed = extraExclude
            var externalDetected = false
            for ch in liveNow {
                if succeededWrittenIDs.contains(ch.id), let want = targetsByID[ch.id] {
                    if ch.manual == true, let hwT = ch.target, hwT.isFinite, abs(Int(hwT.rounded()) - want) > 5 {
                        // Only treat as external takeover if target moved away from BOTH our new target AND the pre-write target
                        // (if target stayed at pre-write value, hardware ignored our write -> normal verification failure).
                        let stayedAtPreWrite = initialTargetsByID[ch.id].map { $0.isFinite && abs(hwT - $0) <= 5 } ?? false
                        if !stayedAtPreWrite {
                            externalClaimed.insert(ch.id)
                            externalDetected = true
                        }
                    }
                } else if !writtenSet.contains(ch.id), let exp = expectedOwnedTargets?[ch.id] {
                    if ch.manual == true, let hwT = ch.target, hwT.isFinite, abs(Int(hwT.rounded()) - exp) > 5 {
                        externalClaimed.insert(ch.id)
                        externalDetected = true
                    }
                } else if !writtenSet.contains(ch.id) && floorToLiveActual && ch.manual == true {
                    externalClaimed.insert(ch.id)
                    externalDetected = true
                }
            }
            let noVisibleExternalManual = !liveNow.isEmpty && !liveNow.contains(where: { $0.manual == true })
            if noVisibleExternalManual && !externalDetected {
                return (baseRollback, false)
            }
            return (baseRollback.filter { !externalClaimed.contains($0) }, externalDetected)
        }
        func fail(verdict: FanThermalSafetyVerdict? = nil, fan: Int? = nil, reason: FanWriteFailure = .range, excludeIDs: Set<Int> = []) -> FanOperationResult {
            var isEmergency = false
            if case let .unsafeTemperature(peak, limit) = verdict {
                isEmergency = peak >= Self.highSpeedMaxSafeTempC || limit >= Self.highSpeedMaxSafeTempC
                if isEmergency { recordEmergencyOverheat() }
            }
            let (rollbackTargets, externalDetected) = computeSafeRollbackTargets(extraExclude: excludeIDs)
            let unconfirmed = restoreUnconfirmed(fans: rollbackTargets)
            let restored = unconfirmed.isEmpty
            retainOnlyClaimedIfCurrent(Set(unconfirmed), token: token)
            if !isCurrent(token) { return .superseded }
            // If failure/verification timeout was caused by another controller claiming a fan during our write (#709, #718),
            // yield cleanly as .automatic / .externalTakeoverUnconfirmed unless a >= 105°C emergency also occurred.
            if externalDetected && !isEmergency {
                return restored ? .automatic : .externalTakeoverUnconfirmed(unrestoredIDs: unconfirmed)
            }
            if let verdict {
                switch verdict {
                case .missingSensor:
                    return restored ? .missingSensor : .missingSensorUnconfirmed(unrestoredIDs: unconfirmed)
                case .unsafeTemperature:
                    return restored
                        ? .unsafeTemperature(isEmergency: isEmergency)
                        : .unsafeTemperatureUnconfirmed(isEmergency: isEmergency, unrestoredIDs: unconfirmed)
                case .safe:
                    break
                }
            }
            return restored ? .restoredAfterFailure(fan: fan, reason: reason) : .unconfirmed(unrestoredIDs: unconfirmed)
        }
        guard !channels.isEmpty, channels.allSatisfy(\.hasValidRange), target.isValid else { return fail() }

        // Read live hardware channels strictly (fail-closed on empty/invalid live telemetry).
        let liveInitialRaw = hardware.channels()
        guard let liveInitial = align(liveInitialRaw, to: channels) else {
            return fail(verdict: .missingSensor)
        }
        for ch in liveInitial {
            if let t = ch.target, t.isFinite { initialTargetsByID[ch.id] = t }
        }
        guard var targets = target.resolveTargets(for: liveInitial) else {
            return fail(verdict: .missingSensor)
        }

        var raisedByActual: [Int: Int] = [:]
        var activatedHotFloor = false
        for idx in liveInitial.indices {
            let channel = liveInitial[idx]
            guard isCurrent(token) else {
                if !writtenIDs.isEmpty {
                    let (rb, _) = computeSafeRollbackTargets()
                    let unc = restoreUnconfirmed(fans: rb)
                    retainOnlyClaimedIfCurrent(Set(unc), token: token)
                }
                return .superseded
            }
            // Refresh live temperature and fan telemetry immediately before EVERY write (including Fan 0).
            let stepSample = hardware.temperature()
            let stepChannelsRaw = hardware.channels()
            let now = ProcessInfo.processInfo.systemUptime
            let freshStepSample = (stepSample?.isFresh(at: now) == true) ? stepSample : nil
            // Check fresh >= 105°C emergency limit FIRST before channel or 80% hot-floor checks (#659, #666, #689).
            if let freshStepSample, freshStepSample.peak >= Self.highSpeedMaxSafeTempC {
                return fail(verdict: .unsafeTemperature(peak: freshStepSample.peak, limit: Self.highSpeedMaxSafeTempC))
            }
            guard let stepChannels = align(stepChannelsRaw, to: liveInitial) else {
                return fail(verdict: .missingSensor)
            }
            // Single per-channel external-controller ownership boundary for System -> Curve takeover (#604, #623, #645):
            // before writing channel idx, check ALL remaining unwritten channels and roll back ONLY writtenIDs.
            if floorToLiveActual && stepChannels[idx...].contains(where: { $0.manual == true }) {
                guard !writtenIDs.isEmpty else {
                    clearClaimedIfCurrent(token)
                    return .automatic
                }
                let (rb, _) = computeSafeRollbackTargets()
                let unconfirmed = restoreUnconfirmed(fans: rb)
                retainOnlyClaimedIfCurrent(Set(unconfirmed), token: token)
                if !isCurrent(token) { return .superseded }
                return unconfirmed.isEmpty ? .automatic : .externalTakeoverUnconfirmed(unrestoredIDs: unconfirmed)
            }
            // Single per-channel external-controller ownership boundary for engaged Curve adjustments (#695, #708, #712, #722):
            // revalidate unwritten previously-owned channels; if no visible fan is manual, restore owned IDs so global Ftst is cleared.
            let mutatedUnwritten = externallyMutatedIDs(in: stepChannels, unwrittenFrom: idx)
            if !mutatedUnwritten.isEmpty {
                let noVisibleManual = !stepChannels.contains(where: { $0.manual == true })
                let rollbackSet = noVisibleManual ? ids : ids.filter { !mutatedUnwritten.contains($0) }
                guard !rollbackSet.isEmpty else {
                    clearClaimedIfCurrent(token)
                    return .automatic
                }
                let unconfirmed = restoreUnconfirmed(fans: rollbackSet)
                retainOnlyClaimedIfCurrent(Set(unconfirmed), token: token)
                if !isCurrent(token) { return .superseded }
                return unconfirmed.isEmpty ? .automatic : .externalTakeoverUnconfirmed(unrestoredIDs: unconfirmed)
            }
            // For Curve/Auto-Boost, gate hot floor on a fresh sample (#520), record live actual entry floor independently
            // of temporary 80% hot floor (#487/#497/#521/#529), and preserve faster manual targets on hot jump (#530).
            let applyHotBoostFloor = enforceHotBoostFloor && (freshStepSample?.peak ?? 0) >= Self.lowSpeedMaxSafeTempC
            if applyHotBoostFloor {
                activatedHotFloor = true
                // Revalidate already-written channels against the mandatory 80% hot boost floor (#495).
                for w in 0..<idx {
                    let ch = stepChannels[w]
                    let hotMin = Int(min(max((ch.maximum * 0.80).rounded(), ch.minimum), ch.maximum))
                    if targets[w] < hotMin {
                        return fail(verdict: .unsafeTemperature(peak: freshStepSample!.peak, limit: Self.lowSpeedMaxSafeTempC))
                    }
                }
            }
            if floorToLiveActual || applyHotBoostFloor {
                for rem in idx..<stepChannels.count {
                    let ch = stepChannels[rem]
                    if floorToLiveActual, let ac = ch.actual, ac.isFinite {
                        let floored = Int(min(max(ac.rounded(), ch.minimum), ch.maximum))
                        raisedByActual[ch.id] = max(raisedByActual[ch.id] ?? 0, floored)
                        if floored > targets[rem] {
                            targets[rem] = floored
                        }
                    }
                    if applyHotBoostFloor {
                        let hotMin = Int(min(max((ch.maximum * 0.80).rounded(), ch.minimum), ch.maximum))
                        if hotMin > targets[rem] {
                            targets[rem] = hotMin
                        }
                        if ch.manual == true, let hwTarget = ch.target, hwTarget.isFinite {
                            let liveMin = Int(min(max(hwTarget.rounded(), ch.minimum), ch.maximum))
                            if liveMin > targets[rem] {
                                targets[rem] = liveMin
                            }
                        }
                    }
                }
            }
            if idx > 0 {
                let writtenVerdict = Self.evaluateThermalSafety(
                    sample: stepSample,
                    targets: Array(targets[0..<idx]),
                    channels: Array(stepChannels[0..<idx]),
                    now: now,
                    isWriteCheck: false
                )
                guard writtenVerdict == .safe else { return fail(verdict: writtenVerdict) }
            }
            let remainingVerdict = Self.evaluateThermalSafety(
                sample: stepSample,
                targets: Array(targets[idx...]),
                channels: Array(stepChannels[idx...]),
                now: now,
                isWriteCheck: true
            )
            guard remainingVerdict == .safe else { return fail(verdict: remainingVerdict) }
            // Atomically check cancellation token and register fan ownership before privileged write (#454, #680, #687).
            guard claimFanIfCurrent(channel.id, token: token) else {
                if !writtenIDs.isEmpty {
                    let (rb, _) = computeSafeRollbackTargets()
                    let unc = restoreUnconfirmed(fans: rb)
                    retainOnlyClaimedIfCurrent(Set(unc), token: token)
                }
                return .superseded
            }
            writtenIDs.append(channel.id)
            targetsByID[channel.id] = targets[idx]
            if case let .failure(reason) = hardware.setRPM(targets[idx], fan: channel.id) {
                return fail(fan: channel.id, reason: reason)
            }
            succeededWrittenIDs.insert(channel.id)
        }
        // Verify all channels on the same queue. No old delayed callback can affect a newer command.
        var unverifiedFan: Int?
        for attempt in 0..<attempts {
            guard isCurrent(token) else {
                let (rb, _) = computeSafeRollbackTargets()
                let unc = restoreUnconfirmed(fans: rb)
                retainOnlyClaimedIfCurrent(Set(unc), token: token)
                return .superseded
            }
            let verifySample = hardware.temperature()
            let verifyNow = ProcessInfo.processInfo.systemUptime
            if let verifySample, verifySample.isFresh(at: verifyNow), verifySample.peak >= Self.highSpeedMaxSafeTempC {
                return fail(verdict: .unsafeTemperature(peak: verifySample.peak, limit: Self.highSpeedMaxSafeTempC))
            }
            let actualRaw = hardware.channels()
            guard let actual = align(actualRaw, to: liveInitial) else {
                return fail(verdict: .missingSensor)
            }
            let verifyVerdict = Self.evaluateThermalSafety(
                sample: verifySample,
                targets: targets,
                channels: actual,
                now: verifyNow,
                isWriteCheck: false
            )
            guard verifyVerdict == .safe else { return fail(verdict: verifyVerdict) }
            // If temperature crossed >=95°C during verification, enforce 80% hot boost floor across ALL channels (#495).
            if enforceHotBoostFloor, let peak = verifySample?.peak, peak >= Self.lowSpeedMaxSafeTempC {
                activatedHotFloor = true
                for (ch, rpm) in zip(actual, targets) {
                    let hotMin = Int(min(max((ch.maximum * 0.80).rounded(), ch.minimum), ch.maximum))
                    if rpm < hotMin {
                        return fail(verdict: .unsafeTemperature(peak: peak, limit: Self.lowSpeedMaxSafeTempC))
                    }
                }
            }
            unverifiedFan = zip(actual, targets).first { ch, targetRPM in
                !(ch.manual == true && ch.target.map { abs($0 - Double(targetRPM)) <= 5 } == true)
            }?.0.id
            if unverifiedFan == nil {
                guard isCurrent(token) else {
                    let (rb, _) = computeSafeRollbackTargets()
                    let unc = restoreUnconfirmed(fans: rb)
                    retainOnlyClaimedIfCurrent(Set(unc), token: token)
                    return .superseded
                }
                var appliedMap: [Int: Int] = [:]
                for (ch, rpm) in zip(liveInitial, targets) { appliedMap[ch.id] = rpm }
                onBoostAdjustments?(raisedByActual, activatedHotFloor)
                return .applied(targets: appliedMap)
            }
            if attempt + 1 < attempts { pause() }
        }
        return fail(fan: unverifiedFan, reason: .verification)
    }
}

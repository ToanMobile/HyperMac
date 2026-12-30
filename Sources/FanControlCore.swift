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
    /// Explicit per-channel target RPMs (used by unified Thermal Curve).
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

enum HotFloorTransition: Equatable, Sendable {
    case latched
    case released
}

struct RestoreSafelyResult: Equatable, Sendable {
    let unconfirmed: [Int]
    let confirmed: [Int]
    let retiredExternal: [Int]
    let externalDetected: Bool
    let remainingOwned: Set<Int>
    let attempted: [Int]
}

/// This object is driven on one serial queue. Its lock holds the single authoritative hardware ownership ledger,
/// monotonic emergency sequence, and generation-gated hot-floor hysteresis transitions.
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
    /// Single authoritative hardware ownership ledger:
    /// - Absent key: fan is NOT owned by HyperMac.
    /// - Empty `Set<Int>()`: fan IS owned by HyperMac with unverified/unknown target (always restore, never classify as external).
    /// - Non-empty `Set<Int>`: fan IS owned by HyperMac with verified/in-flight allowed target RPMs (external drift iff manual && target outside set).
    private var ownedTargets: [Int: Set<Int>] = [:]
    private var observedEmergencyOverheat = false
    private var emergencySequence: UInt64 = 0
    private var latestHotFloorTransition: HotFloorTransition? = nil
    private var hotFloorResetGeneration: UInt64 = 0
    let hardware: any FanHardware
    private let attempts: Int
    private let pause: @Sendable () -> Void

    init(hardware: any FanHardware, attempts: Int = 15,
         pause: @escaping @Sendable () -> Void = { Thread.sleep(forTimeInterval: 0.1) }) {
        self.hardware = hardware; self.attempts = attempts; self.pause = pause
    }

    func begin() -> UInt64 { beginTransition().token }

    func beginTransition() -> (token: UInt64, currentOwnedIDs: Set<Int>, observedEmergency: Bool, emergencySeq: UInt64) {
        lock.lock(); defer { lock.unlock() }
        generation &+= 1
        let owned = Set(ownedTargets.keys)
        let emergency = observedEmergencyOverheat
        observedEmergencyOverheat = false
        return (generation, owned, emergency, emergencySequence)
    }

    func isCurrent(_ token: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return token == generation
    }

    func ownedFanIDsSnapshot() -> Set<Int> {
        lock.lock(); defer { lock.unlock() }
        return Set(ownedTargets.keys)
    }

    func ownedTargetsSnapshot() -> [Int: Set<Int>] {
        lock.lock(); defer { lock.unlock() }
        return ownedTargets
    }

    func clearOwnedOnConfirmedAutoIfCurrent(ids: [Int], token: UInt64) {
        lock.lock(); defer { lock.unlock() }
        guard token == generation else { return }
        for id in ids { ownedTargets[id] = nil }
    }

    /// Immediately retires positively identified external manual-target takeovers so a subsequent return to HyperMac's old target
    /// or unreadable target before queued rollback cannot misclassify the external fan as owned (#804).
    func retireExternallyClaimedIfCurrent(ids: Set<Int>, token: UInt64) {
        guard !ids.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        guard token == generation else { return }
        for id in ids { ownedTargets[id] = nil }
    }

    /// Promotes a newly taken fan individually from `[]` to `{target}` as soon as its live readback confirms `target` (#803),
    /// protecting it against external takeovers occurring while later fans are written or verified while keeping stale/ignored writes as `[]`.
    private func promoteVerifiedChannelIfCurrent(_ fanID: Int, target: Int, token: UInt64) {
        lock.lock(); defer { lock.unlock() }
        guard token == generation, let existing = ownedTargets[fanID], existing.isEmpty else { return }
        ownedTargets[fanID] = [target]
    }

    private func recordNewlyWrittenTargetsIfCurrent(_ fanID: Int, preWriteTarget: Int?, newTarget: Int, token: UInt64) {
        guard let pre = preWriteTarget else { return }
        lock.withLock { if token == generation, let e = ownedTargets[fanID], e.isEmpty { ownedTargets[fanID] = [pre, newTarget] } }
    }

    func recordEmergencyOverheat() {
        lock.lock(); defer { lock.unlock() }
        emergencySequence &+= 1
        observedEmergencyOverheat = true
    }

    func hasNewerEmergency(since seq: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return emergencySequence > seq
    }

    func consumeObservedEmergencyOverheat() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let value = observedEmergencyOverheat
        observedEmergencyOverheat = false
        return value
    }

    func recordHotFloorSample(peak: Double, token: UInt64) {
        guard peak.isFinite else { return }
        lock.lock(); defer { lock.unlock() }
        guard token >= hotFloorResetGeneration else { return }
        if peak >= Self.lowSpeedMaxSafeTempC {
            latestHotFloorTransition = .latched
        } else if peak <= Self.hotFloorReleaseTempC {
            latestHotFloorTransition = .released
        }
    }

    func resetHotFloor(to resetToken: UInt64? = nil) {
        lock.lock(); defer { lock.unlock() }
        hotFloorResetGeneration = max(hotFloorResetGeneration, resetToken ?? generation)
        latestHotFloorTransition = nil
    }

    func consumeLatestHotFloorTransition() -> HotFloorTransition? {
        lock.lock(); defer { lock.unlock() }
        let transition = latestHotFloorTransition
        latestHotFloorTransition = nil
        return transition
    }

    /// Atomically checks cancellation token and registers fan ownership before a privileged `setRPM` call.
    /// Newly taken (`manual == false -> true`) or unowned fans stay `[]` ("owned, always restore") until verification succeeds
    /// so stale `F*Tg` readbacks or ignored target writes are never misclassified as external controllers.
    private func claimFanForWrite(
        _ fanID: Int,
        newTarget: Int,
        wasAlreadyManualAndOwned: Bool,
        preWriteTarget: Int?,
        token: UInt64
    ) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard token == generation else { return false }
        if wasAlreadyManualAndOwned, let existing = ownedTargets[fanID] {
            if !existing.isEmpty {
                var updated = existing
                updated.insert(newTarget)
                if let pre = preWriteTarget { updated.insert(pre) }
                ownedTargets[fanID] = updated
            }
        } else {
            ownedTargets[fanID] = []
        }
        return true
    }

    private func commitVerifiedTargets(_ appliedMap: [Int: Int], token: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard token == generation else { return false }
        for (id, rpm) in appliedMap {
            ownedTargets[id] = [rpm]
        }
        return true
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
    ///     - During a new write (`isWriteCheck == true`), allows holding or speeding up (`target >= targetFloor.rounded()` and `target >= actual - 200`).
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

    func restore(fans: [Int]) -> Bool {
        restoreUnconfirmed(fans: fans).isEmpty
    }

    /// Low-level direct restore helper for tests and callers with an explicit fan list.
    func restoreUnconfirmed(fans: [Int]) -> [Int] {
        guard !fans.isEmpty else { return [] }
        for id in fans { _ = hardware.restoreAuto(fan: id) }
        return confirmAuto(fans: fans)
    }

    private func confirmAuto(fans: [Int]) -> [Int] {
        guard !fans.isEmpty else { return [] }
        for attempt in 0..<attempts {
            if hardware.autoIsConfirmed(fans: fans) { return [] }
            if attempt + 1 < attempts { pause() }
        }
        let stillUnconfirmed = fans.filter { !hardware.autoIsConfirmed(fans: [$0]) }
        return stillUnconfirmed.isEmpty ? fans : stillUnconfirmed
    }

    /// Single per-channel revalidating restore used by EVERY rollback, cancel, System, sleep, quit, and startup/wake path:
    /// - Re-reads live channels immediately BEFORE each `restoreAuto(fan: id)` so mid-restore external takeovers are spared and retired.
    /// - Scans ALL live channels for external claims when `!allowUnownedManual` (including unowned `manual == true, target == nil`)
    ///   while restricting `restoreAuto` strictly to `candidates`.
    /// - Removes confirmed IDs from `ownedTargets`; retains unconfirmed startup/wake/forced IDs as `[]` when `allowUnownedManual == true`.
    func restoreOwnedSafely(explicitScope: [Int]? = nil, allowUnownedManual: Bool = false, cancelToken: UInt64? = nil) -> RestoreSafelyResult {
        let initialLedger = ownedTargetsSnapshot()
        let candidates = explicitScope ?? Array(initialLedger.keys).sorted()

        func isPositivelyExternal(_ ch: FanChannel, ledgerEntry: Set<Int>?) -> Bool {
            guard ch.manual == true else { return false }
            if !allowUnownedManual && ledgerEntry == nil {
                return true
            }
            if let allowed = ledgerEntry, !allowed.isEmpty, let hwT = ch.target, hwT.isFinite,
               allowed.allSatisfy({ abs(Int(hwT.rounded()) - $0) > 5 }) {
                return true
            }
            return false
        }

        var externalDetected = false
        var retiredExternal: [Int] = []
        var retiredSet: Set<Int> = []
        var attempted: [Int] = []

        for id in candidates {
            if allowUnownedManual, let tok = cancelToken, !isCurrent(tok) { break }
            let liveNow = hardware.channels()
            if !allowUnownedManual {
                for other in liveNow where other.id != id && !retiredSet.contains(other.id) {
                    if let allowed = lock.withLock({ ownedTargets[other.id] }), !allowed.isEmpty, isPositivelyExternal(other, ledgerEntry: allowed) {
                        lock.withLock { ownedTargets[other.id] = nil }; retiredExternal.append(other.id); retiredSet.insert(other.id); externalDetected = true
                    }
                }
            }
            if retiredSet.contains(id) { continue }
            let ledgerEntry = lock.withLock { ownedTargets[id] }
            if let ch = liveNow.first(where: { $0.id == id }), isPositivelyExternal(ch, ledgerEntry: ledgerEntry) {
                lock.withLock { ownedTargets[id] = nil }
                retiredExternal.append(id); retiredSet.insert(id)
                externalDetected = true
            } else {
                attempted.append(id)
                _ = hardware.restoreAuto(fan: id)
            }
        }

        if !allowUnownedManual {
            let liveScan = hardware.channels()
            let attemptedSet = Set(attempted)
            for ch in liveScan where !attemptedSet.contains(ch.id) && !retiredSet.contains(ch.id) {
                let entry = lock.withLock { ownedTargets[ch.id] }
                if isPositivelyExternal(ch, ledgerEntry: entry) {
                    externalDetected = true
                }
            }
        }

        let unconfirmed = confirmAuto(fans: attempted)
        let unconfirmedSet = Set(unconfirmed)
        let confirmed = attempted.filter { !unconfirmedSet.contains($0) }

        let remainingOwned: Set<Int> = lock.withLock {
            for id in confirmed {
                ownedTargets[id] = nil
            }
            if allowUnownedManual {
                for id in unconfirmed where ownedTargets[id] == nil {
                    ownedTargets[id] = []
                }
            }
            return Set(ownedTargets.keys)
        }

        return RestoreSafelyResult(
            unconfirmed: unconfirmed,
            confirmed: confirmed,
            retiredExternal: retiredExternal,
            externalDetected: externalDetected,
            remainingOwned: remainingOwned,
            attempted: attempted
        )
    }

    func apply(
        ratio: Double,
        channels: [FanChannel],
        token: UInt64,
        floorToLiveActual: Bool = false,
        enforceHotBoostFloor: Bool = false,
        yieldOnExternalDrift: Bool = false,
        expectedEmergencySeq: UInt64? = nil,
        onBoostAdjustments: (@Sendable ([Int: Int], Bool) -> Void)? = nil
    ) -> FanOperationResult {
        apply(
            target: .proportional(ratio),
            channels: channels,
            token: token,
            floorToLiveActual: floorToLiveActual,
            enforceHotBoostFloor: enforceHotBoostFloor,
            yieldOnExternalDrift: yieldOnExternalDrift,
            expectedEmergencySeq: expectedEmergencySeq,
            onBoostAdjustments: onBoostAdjustments
        )
    }

    func apply(
        target: FanTargetSpec,
        channels: [FanChannel],
        token: UInt64,
        floorToLiveActual: Bool = false,
        enforceHotBoostFloor: Bool = false,
        yieldOnExternalDrift: Bool = false,
        recordHotFloor: Bool = false,
        expectedEmergencySeq: UInt64? = nil,
        onBoostAdjustments: (@Sendable ([Int: Int], Bool) -> Void)? = nil
    ) -> FanOperationResult {
        guard isCurrent(token) else { return .superseded }
        let trackHotFloor = enforceHotBoostFloor || recordHotFloor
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

        func fail(
            verdict: FanThermalSafetyVerdict? = nil,
            fan: Int? = nil,
            reason: FanWriteFailure = .range,
            alreadyRecordedEmergency: Bool = false
        ) -> FanOperationResult {
            var isEmergency = false
            if case let .unsafeTemperature(peak, limit) = verdict {
                isEmergency = peak >= Self.highSpeedMaxSafeTempC || limit >= Self.highSpeedMaxSafeTempC
                if isEmergency && !alreadyRecordedEmergency {
                    recordEmergencyOverheat()
                }
            }
            let res = restoreOwnedSafely(explicitScope: nil, allowUnownedManual: false)
            let restored = res.unconfirmed.isEmpty
            if !isCurrent(token) { return .superseded }
            if res.externalDetected && !isEmergency {
                return restored ? .automatic : .externalTakeoverUnconfirmed(unrestoredIDs: res.unconfirmed)
            }
            if let verdict {
                switch verdict {
                case .missingSensor:
                    return restored ? .missingSensor : .missingSensorUnconfirmed(unrestoredIDs: res.unconfirmed)
                case .unsafeTemperature:
                    return restored
                        ? .unsafeTemperature(isEmergency: isEmergency)
                        : .unsafeTemperatureUnconfirmed(isEmergency: isEmergency, unrestoredIDs: res.unconfirmed)
                case .safe:
                    break
                }
            }
            return restored ? .restoredAfterFailure(fan: fan, reason: reason) : .unconfirmed(unrestoredIDs: res.unconfirmed)
        }

        if let expectedEmergencySeq, hasNewerEmergency(since: expectedEmergencySeq) {
            return fail(
                verdict: .unsafeTemperature(peak: Self.highSpeedMaxSafeTempC, limit: Self.highSpeedMaxSafeTempC),
                alreadyRecordedEmergency: true
            )
        }
        guard hardware.helperVersion() >= PrivilegedHelper.requiredFanVersion else { return fail(fan: nil, reason: .helper) }

        guard !channels.isEmpty, channels.allSatisfy(\.hasValidRange), target.isValid else { return fail() }

        let liveInitialRaw = hardware.channels()
        guard let liveInitial = align(liveInitialRaw, to: channels) else {
            return fail(verdict: .missingSensor)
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
                    _ = restoreOwnedSafely(explicitScope: nil, allowUnownedManual: false)
                }
                return .superseded
            }

            let stepSample = hardware.temperature()
            let stepChannelsRaw = hardware.channels()
            let now = ProcessInfo.processInfo.systemUptime
            let freshStepSample = (stepSample?.isFresh(at: now) == true) ? stepSample : nil
            if trackHotFloor, let freshStepSample {
                recordHotFloorSample(peak: freshStepSample.peak, token: token)
            }
            if let freshStepSample, freshStepSample.peak >= Self.highSpeedMaxSafeTempC {
                return fail(verdict: .unsafeTemperature(peak: freshStepSample.peak, limit: Self.highSpeedMaxSafeTempC))
            }
            guard let stepChannels = align(stepChannelsRaw, to: liveInitial) else {
                return fail(verdict: .missingSensor)
            }

            // Individually promote any already-written newly taken fan once its readback reaches its commanded target (#803).
            for w in 0..<idx {
                let wCh = stepChannels[w]
                if wCh.manual == true, let hwT = wCh.target, hwT.isFinite,
                   abs(Int(hwT.rounded()) - targets[w]) <= 5 {
                    promoteVerifiedChannelIfCurrent(wCh.id, target: targets[w], token: token)
                }
            }

            // Per-channel external-controller ownership boundary for System -> Curve takeover:
            // never overwrite an unwritten manual fan; roll back only HyperMac-owned non-external fans.
            if floorToLiveActual && stepChannels[idx...].contains(where: { $0.manual == true }) {
                let res = restoreOwnedSafely(explicitScope: nil, allowUnownedManual: false)
                if !isCurrent(token) { return .superseded }
                return res.unconfirmed.isEmpty ? .automatic : .externalTakeoverUnconfirmed(unrestoredIDs: res.unconfirmed)
            }

            // Per-channel external-controller drift boundary for Curve adjustments (yieldOnExternalDrift == true):
            // inspect BOTH already-written (0..<idx) and unwritten (idx...) channels against the single ledger.
            if yieldOnExternalDrift {
                let ledger = ownedTargetsSnapshot()
                var driftDetected = false
                var externalToRetire: Set<Int> = []
                for checkIdx in stepChannels.indices {
                    let ch = stepChannels[checkIdx]
                    if checkIdx < idx {
                        if ch.manual == false {
                            driftDetected = true
                        }
                        if let allowed = ledger[ch.id], !allowed.isEmpty,
                           let hwT = ch.target, hwT.isFinite,
                           allowed.allSatisfy({ abs(Int(hwT.rounded()) - $0) > 5 }) {
                            driftDetected = true; externalToRetire.insert(ch.id)
                        }
                    } else if !floorToLiveActual {
                        if let allowed = ledger[ch.id] {
                            if ch.manual == false {
                                driftDetected = true
                            }
                            if !allowed.isEmpty, let hwT = ch.target, hwT.isFinite,
                               allowed.allSatisfy({ abs(Int(hwT.rounded()) - $0) > 5 }) {
                                driftDetected = true; externalToRetire.insert(ch.id)
                            }
                        } else if ch.manual == true {
                            driftDetected = true
                        }
                    }
                }
                if driftDetected {
                    retireExternallyClaimedIfCurrent(ids: externalToRetire, token: token)
                    let res = restoreOwnedSafely(explicitScope: nil, allowUnownedManual: false)
                    if !isCurrent(token) { return .superseded }
                    return res.unconfirmed.isEmpty ? .automatic : .externalTakeoverUnconfirmed(unrestoredIDs: res.unconfirmed)
                }
            }

            let applyHotBoostFloor = enforceHotBoostFloor && (freshStepSample?.peak ?? 0) >= Self.lowSpeedMaxSafeTempC
            if applyHotBoostFloor {
                activatedHotFloor = true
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

            let stepCh = stepChannels[idx]
            let preWriteTarget: Int? = (stepCh.target?.isFinite == true) ? Int(stepCh.target!.rounded()) : nil
            let wasAlreadyManualAndOwned = (stepCh.manual == true) && (ownedTargetsSnapshot()[channel.id] != nil)
            guard claimFanForWrite(
                channel.id,
                newTarget: targets[idx],
                wasAlreadyManualAndOwned: wasAlreadyManualAndOwned,
                preWriteTarget: preWriteTarget,
                token: token
            ) else {
                if !writtenIDs.isEmpty {
                    _ = restoreOwnedSafely(explicitScope: nil, allowUnownedManual: false)
                }
                return .superseded
            }
            writtenIDs.append(channel.id)
            if case let .failure(reason) = hardware.setRPM(targets[idx], fan: channel.id) {
                return fail(fan: channel.id, reason: reason)
            }
            if !wasAlreadyManualAndOwned { recordNewlyWrittenTargetsIfCurrent(channel.id, preWriteTarget: preWriteTarget, newTarget: targets[idx], token: token) }
        }

        // Verify all channels on the same serial queue.
        var unverifiedFan: Int?
        for attempt in 0..<attempts {
            guard isCurrent(token) else {
                _ = restoreOwnedSafely(explicitScope: nil, allowUnownedManual: false)
                return .superseded
            }
            let verifySample = hardware.temperature()
            let verifyNow = ProcessInfo.processInfo.systemUptime
            let freshVerifySample = (verifySample?.isFresh(at: verifyNow) == true) ? verifySample : nil
            if trackHotFloor, let freshVerifySample {
                recordHotFloorSample(peak: freshVerifySample.peak, token: token)
            }
            if let freshVerifySample, freshVerifySample.peak >= Self.highSpeedMaxSafeTempC {
                return fail(verdict: .unsafeTemperature(peak: freshVerifySample.peak, limit: Self.highSpeedMaxSafeTempC))
            }
            let actualRaw = hardware.channels()
            guard let actual = align(actualRaw, to: liveInitial) else {
                return fail(verdict: .missingSensor)
            }
            let verifyLedger = ownedTargetsSnapshot()
            var verifyExternal: Set<Int> = []
            for (ch, targetRPM) in zip(actual, targets) where ch.manual == true {
                if let hwT = ch.target, hwT.isFinite {
                    if abs(Int(hwT.rounded()) - targetRPM) <= 5 { promoteVerifiedChannelIfCurrent(ch.id, target: targetRPM, token: token) }
                    else if let allowed = verifyLedger[ch.id], !allowed.isEmpty, allowed.allSatisfy({ abs(Int(hwT.rounded()) - $0) > 5 }) { verifyExternal.insert(ch.id) }
                }
            }
            if !verifyExternal.isEmpty {
                retireExternallyClaimedIfCurrent(ids: verifyExternal, token: token)
                let res = restoreOwnedSafely(explicitScope: nil, allowUnownedManual: false)
                return isCurrent(token) ? (res.unconfirmed.isEmpty ? .automatic : .externalTakeoverUnconfirmed(unrestoredIDs: res.unconfirmed)) : .superseded
            }
            let verifyVerdict = Self.evaluateThermalSafety(
                sample: verifySample,
                targets: targets,
                channels: actual,
                now: verifyNow,
                isWriteCheck: false
            )
            guard verifyVerdict == .safe else { return fail(verdict: verifyVerdict) }
            if enforceHotBoostFloor, let peak = freshVerifySample?.peak, peak >= Self.lowSpeedMaxSafeTempC {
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
                var appliedMap: [Int: Int] = [:]
                for (ch, rpm) in zip(liveInitial, targets) { appliedMap[ch.id] = rpm }
                guard commitVerifiedTargets(appliedMap, token: token) else {
                    _ = restoreOwnedSafely(explicitScope: nil, allowUnownedManual: false)
                    return .superseded
                }
                onBoostAdjustments?(raisedByActual, activatedHotFloor)
                return .applied(targets: appliedMap)
            }
            if attempt + 1 < attempts { pause() }
        }
        return fail(fan: unverifiedFan, reason: .verification)
    }
}

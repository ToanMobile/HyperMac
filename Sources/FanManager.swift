import Foundation
import AppKit
import Combine

@MainActor
public final class FanManager: ObservableObject {
    public static let shared = FanManager()
    public enum Mode: Equatable, Sendable { case system, medium, high, manual, curve, thermalBoost, unknown }
    public enum SafetyTripCause: Equatable, Sendable { case overheating, missingSensor }

    @Published public private(set) var fanCount = 0
    @Published public private(set) var minRPM = 0.0
    @Published public private(set) var maxRPM = 0.0
    @Published public private(set) var currentRPM = 0.0
    @Published public private(set) var isRPMAvailable = false
    @Published public private(set) var mode: Mode = .system
    @Published public private(set) var targetRPM = 0.0
    @Published public private(set) var isHelperReady = false
    @Published public private(set) var isBusy = false
    @Published public private(set) var errorMessage: String?
    @Published public private(set) var safetyTripped = false
    @Published public private(set) var safetyTripCause: SafetyTripCause? = nil
    @Published public var sliderPercent = 50.0
    @Published public var isDragging = false
    @Published public var curveProfile: FanCurveProfile {
        didSet {
            if persistPreferences { curveProfile.save(to: defaults) }
        }
    }
    @Published public var isCurveEditorExpanded = false
    @Published public private(set) var lastCurveTempC: Double? = nil
    @Published public private(set) var thermalBoostConfig: FanThermalBoostConfig
    @Published public private(set) var lastBoostTempC: Double? = nil
    private var lastAppliedCurvePercent: Double? = nil

    public var isAvailable: Bool { fanCount > 0 && !channels.isEmpty && channels.allSatisfy(\.hasValidRange) }
    private var hasPendingPreBoostResume: Bool {
        preBoostResumeMode != nil
            && preBoostResumeMode != .system
            && preBoostResumeRetriesRemaining > 0
    }
    private var needsHelperOrFanRecovery: Bool {
        (thermalBoostConfig.isEnabled || hasPendingPreBoostResume)
            && helperProbeRetriesRemaining > 0
            && (wasHelperReady || core.hardware.isHelperBinaryPresent)
            && (!isHelperReady || fanCount == 0)
    }
    private var needsStartupRestoreRecovery: Bool {
        pendingStartupRestore
            && helperProbeRetriesRemaining > 0
            && (fanCount > 0 || wasHelperReady || core.hardware.isHelperBinaryPresent)
    }
    public var needsSafetyMonitoring: Bool {
        needsHelperOrFanRecovery
            || needsStartupRestoreRecovery
            || !overriddenFanIDs.isEmpty
            || (fanCount > 0 && (
                manualRequested
                || mode != .system
                || safetyTripped
                || hasTransientSafetyWarning
                || (preBoostResumeMode != nil && preBoostResumeMode != .system && preBoostResumeRetriesRemaining > 0 && isHelperReady)
                || (thermalBoostConfig.isEnabled && isHelperReady)
            ))
    }
    var isPolling: Bool { pollTimer != nil }
    var isPollInFlight: Bool { pollInFlight }
    private var isEmergencyRestoreInFlight: Bool { safetyTripped && isBusy && pendingDesiredMode == nil }

    private enum BaseMode: Equatable {
        case system
        case medium
        case high
        case manual(Double)
        case curve
    }

    private let core: FanControlCore
    private let defaults: UserDefaults
    private let persistPreferences: Bool
    private let queue = DispatchQueue(label: "com.hypermac.fan.control", qos: .userInitiated)
    private var channels: [FanChannel] = []
    private var appliedTargets: [Int: Int] = [:]
    private var overriddenFanIDs: Set<Int> = []
    private var confirmedAutoFanIDs: Set<Int> = []
    private var expectedRestoreFanIDs: Set<Int> = []
    private var preBoostResumeMode: BaseMode?
    private var preBoostResumeBackoffUntil: TimeInterval = 0
    private var preBoostResumeRetriesRemaining = 3
    private var boostEntryActualFloor: [Int: Int] = [:]
    private var hotFloorLatched = false
    private var pendingDesiredMode: Mode?
    private var hasTransientSafetyWarning = false
    private var thermalBoostUserSuppressedUntilCool = false
    private var thermalBoostWriteBackoffUntil: TimeInterval = 0
    private var unknownRestoreRetryAt: TimeInterval = 0
    private var wasHelperReady = false
    private var pendingStartupRestore = false
    private var helperProbeRetriesRemaining = 0
    private var helperProbeRetryAt: TimeInterval = 0
    private var token: UInt64 = 0
    private var pollTimer: Timer?
    private var pendingApply: DispatchWorkItem?
    private var isPopoverVisible = false
    private var manualRequested = false
    private var pollInFlight = false
    private var isSleeping = false
    private var shuttingDown = false
    private var ownsObservers = false

    init(
        hardware: any FanHardware = SMCFanHardware(),
        start: Bool = true,
        defaults: UserDefaults = .standard,
        thermalBoostConfig: FanThermalBoostConfig? = nil
    ) {
        core = FanControlCore(hardware: hardware)
        self.defaults = defaults
        let persist = start || (defaults !== UserDefaults.standard)
        self.persistPreferences = persist
        self.curveProfile = persist ? FanCurveProfile.load(from: defaults) : .defaultProfile
        if let thermalBoostConfig {
            self.thermalBoostConfig = thermalBoostConfig
        } else if start {
            self.thermalBoostConfig = FanThermalBoostConfig.load(from: defaults)
        } else {
            // Isolated default for non-started unit tests that verify idle polling shutdown.
            self.thermalBoostConfig = FanThermalBoostConfig(isEnabled: false)
        }
        token = core.begin()
        if start {
            ownsObservers = true
            pendingStartupRestore = true
            helperProbeRetriesRemaining = 5
            let nc = NSWorkspace.shared.notificationCenter
            nc.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
            nc.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
            refreshHardware(restore: true)
        }
    }
    deinit {
        pollTimer?.invalidate()
        pendingApply?.cancel()
        if ownsObservers { NSWorkspace.shared.notificationCenter.removeObserver(self) }
    }
    public func percent(forRPM rpm: Double) -> Int {
        guard maxRPM > 0, rpm.isFinite else { return 0 }
        return Int(min(max((rpm / maxRPM * 100).rounded(), 0), 100))
    }
    public var minPercent: Int { percent(forRPM: minRPM) }
    public func rpm(forPercent pct: Double) -> Double {
        guard pct.isFinite else { return minRPM }
        return min(max(maxRPM * min(max(pct, 0), 100) / 100, minRPM), maxRPM)
    }
    public var mediumRPM: Double { rpm(forPercent: 50) }
    public var highRPM: Double { rpm(forPercent: 80) }

    public func selectSystem() {
        selectSystemInternal(userInitiated: true, preservePreBoostMode: false)
    }

    private func selectSystemInternal(userInitiated: Bool, preservePreBoostMode: Bool) {
        guard !shuttingDown else { return }
        if userInitiated && (mode == .thermalBoost || pendingDesiredMode == .thermalBoost) {
            thermalBoostUserSuppressedUntilCool = true
        }
        if !preservePreBoostMode {
            preBoostResumeMode = nil
        }
        boostEntryActualFloor = [:]
        hotFloorLatched = false
        cancelPending()
        lastAppliedCurvePercent = nil
        appliedTargets = [:]
        let ids = Array(overriddenFanIDs.union(channels.map(\.id))).sorted()
        isBusy = !ids.isEmpty
        errorMessage = nil
        syncPolling()
        let captured = token, core = self.core
        queue.async { [weak self] in
            guard core.isCurrent(captured) else { return }
            let restored = core.restore(fans: ids)
            DispatchQueue.main.async {
                guard let self, core.isCurrent(captured) else { return }
                self.finishRestore(restored, confirmedIDs: ids)
            }
        }
    }

    public func selectMedium() {
        guard !isEmergencyRestoreInFlight else { return }
        guard mode != .unknown else { errorMessage = unconfirmedMessage; return }
        preBoostResumeMode = nil
        boostEntryActualFloor = [:]
        hotFloorLatched = false
        lastAppliedCurvePercent = nil
        request(target: .proportional(0.5), displayRPM: mediumRPM, mode: .medium)
    }
    public func selectHigh() {
        guard !isEmergencyRestoreInFlight else { return }
        guard mode != .unknown else { errorMessage = unconfirmedMessage; return }
        preBoostResumeMode = nil
        boostEntryActualFloor = [:]
        hotFloorLatched = false
        lastAppliedCurvePercent = nil
        request(target: .proportional(0.8), displayRPM: highRPM, mode: .high)
    }
    public func setManual(rpm: Double) {
        guard !isEmergencyRestoreInFlight else { return }
        guard mode != .unknown else { errorMessage = unconfirmedMessage; return }
        preBoostResumeMode = nil
        boostEntryActualFloor = [:]
        hotFloorLatched = false
        lastAppliedCurvePercent = nil
        let ratio = maxRPM > 0 ? rpm / maxRPM : 0
        request(target: .proportional(ratio), displayRPM: rpm, mode: .manual, delay: 0.35)
    }

    // MARK: - Thermal Auto-Boost Configuration

    public func setThermalBoostEnabled(_ enabled: Bool) {
        guard thermalBoostConfig.isEnabled != enabled else { return }
        thermalBoostConfig.isEnabled = enabled
        saveThermalBoostIfNeeded()
        thermalBoostUserSuppressedUntilCool = false
        thermalBoostWriteBackoffUntil = 0
        if !enabled {
            if !pendingStartupRestore && !hasPendingPreBoostResume { helperProbeRetriesRemaining = 0 }
            // Never cancel an in-flight emergency restore or wipe its saved pre-boost mode (#492 + plan review).
            if isEmergencyRestoreInFlight {
                syncPolling()
                return
            }
            // Never cancel a newly selected user mode or an active non-emergency restore (#390, #453, #461).
            let boostActiveOrPending = (mode == .thermalBoost && !isBusy && pendingDesiredMode == nil) || pendingDesiredMode == .thermalBoost
            if boostActiveOrPending {
                if !restorePreBoostState(channels: channels, sample: nil) {
                    selectSystemInternal(userInitiated: false, preservePreBoostMode: hasPendingPreBoostResume)
                }
            } else {
                if pendingDesiredMode == nil && mode != .system && mode != .unknown && !isBusy {
                    preBoostResumeMode = nil
                }
                boostEntryActualFloor = [:]
                hotFloorLatched = false
                syncPolling()
            }
        } else {
            if !isHelperReady || fanCount == 0 {
                helperProbeRetriesRemaining = 5
                helperProbeRetryAt = 0
            }
            syncPolling()
            if isHelperReady && fanCount > 0 {
                poll()
            } else if needsHelperOrFanRecovery {
                poll()
            }
        }
    }

    public func setThermalBoostTriggerTemp(_ tempC: Double) {
        let updated = FanThermalBoostConfig(
            isEnabled: thermalBoostConfig.isEnabled,
            triggerTempC: tempC,
            targetRPM: thermalBoostConfig.targetRPM
        )
        guard updated != thermalBoostConfig else { return }
        thermalBoostConfig = updated
        saveThermalBoostIfNeeded()
        thermalBoostUserSuppressedUntilCool = false
        thermalBoostWriteBackoffUntil = 0
        syncPolling()
        if isHelperReady && fanCount > 0 {
            poll()
        }
    }

    public func setThermalBoostTargetRPM(_ rpm: Double) {
        let updated = FanThermalBoostConfig(
            isEnabled: thermalBoostConfig.isEnabled,
            triggerTempC: thermalBoostConfig.triggerTempC,
            targetRPM: rpm
        )
        guard updated != thermalBoostConfig else { return }
        thermalBoostConfig = updated
        saveThermalBoostIfNeeded()
        thermalBoostUserSuppressedUntilCool = false
        thermalBoostWriteBackoffUntil = 0
        // Preserve boostEntryActualFloor and preBoostResumeMode floors across RPM edits (#401, #445).
        if isHelperReady && fanCount > 0 {
            poll()
        }
    }

    public func resetThermalBoostToDefault() {
        thermalBoostConfig = .defaultConfig
        saveThermalBoostIfNeeded()
        thermalBoostUserSuppressedUntilCool = false
        thermalBoostWriteBackoffUntil = 0
        syncPolling()
        if isHelperReady && fanCount > 0 {
            poll()
        }
    }

    private func saveThermalBoostIfNeeded() {
        if persistPreferences {
            thermalBoostConfig.save(to: defaults)
        }
    }

    private func capturePreBoostModeIfNeeded() {
        guard preBoostResumeMode == nil else { return }
        preBoostResumeRetriesRemaining = 3
        preBoostResumeBackoffUntil = 0
        switch mode {
        case .system, .unknown, .thermalBoost:
            preBoostResumeMode = .system
        case .medium:
            preBoostResumeMode = .medium
        case .high:
            preBoostResumeMode = .high
        case .manual:
            preBoostResumeMode = .manual(targetRPM > 0 ? targetRPM : mediumRPM)
        case .curve:
            preBoostResumeMode = .curve
        }
    }

    private func baseTargets(
        for base: BaseMode,
        channels list: [FanChannel],
        sample: FanThermalSample?,
        applyCurveHysteresis: Bool = false
    ) -> (targets: [Int], curvePercent: Double?)? {
        guard !list.isEmpty, list.allSatisfy(\.hasValidRange) else { return nil }
        switch base {
        case .system:
            return nil
        case .medium:
            guard let t = FanTargetSpec.proportional(0.5).resolveTargets(for: list) else { return nil }
            return (t, nil)
        case .high:
            guard let t = FanTargetSpec.proportional(0.8).resolveTargets(for: list) else { return nil }
            return (t, nil)
        case .manual(let rpm):
            let ratio = maxRPM > 0 ? rpm / maxRPM : 0
            guard let t = FanTargetSpec.proportional(ratio).resolveTargets(for: list) else { return nil }
            return (t, nil)
        case .curve:
            guard let sample, let srcTemp = sample.temperature(for: curveProfile.source) else { return nil }
            let rawPct = curveProfile.targetPercent(forTempC: srcTemp)
            let effectivePct: Double
            if applyCurveHysteresis,
               let prevPct = lastAppliedCurvePercent,
               !FanCurveProfile.shouldApplyNewTarget(currentPercent: prevPct, desiredPercent: rawPct) {
                effectivePct = prevPct
            } else {
                effectivePct = rawPct
            }
            guard let t = FanTargetSpec.proportional(effectivePct / 100.0).resolveTargets(for: list) else { return nil }
            return (t, effectivePct)
        }
    }

    /// Single resolver for Auto-Boost targets: combines configured boost RPM, hot floor (with 95°C/92°C hysteresis),
    /// live underlying user mode demand (with Curve 3% hysteresis preserved #449), and System-entry actual floor.
    private func resolveBoostTargets(
        channels list: [FanChannel],
        sample: FanThermalSample,
        extraEntryFloor: [Int: Int] = [:],
        applyCurveHysteresis: Bool = true,
        updateHotFloorLatch: Bool = true
    ) -> (map: [Int: Int], curvePercent: Double?)? {
        guard !list.isEmpty, list.allSatisfy(\.hasValidRange) else { return nil }
        let effectiveHotFloor: Bool
        if updateHotFloorLatch {
            if sample.peak >= FanControlCore.lowSpeedMaxSafeTempC {
                hotFloorLatched = true
            } else if sample.peak <= FanControlCore.hotFloorReleaseTempC {
                hotFloorLatched = false
            }
            effectiveHotFloor = hotFloorLatched
        } else {
            effectiveHotFloor = hotFloorLatched || sample.peak >= FanControlCore.lowSpeedMaxSafeTempC
        }
        let underlying: (targets: [Int], curvePercent: Double?)?
        if let base = preBoostResumeMode, base != .system {
            underlying = baseTargets(for: base, channels: list, sample: sample, applyCurveHysteresis: applyCurveHysteresis)
        } else {
            underlying = nil
        }
        let preserveLiveHotTarget = (sample.peak >= FanControlCore.lowSpeedMaxSafeTempC) && !hasAppliedTargetDrift(channels: list)
        var map: [Int: Int] = [:]
        for (idx, ch) in list.enumerated() {
            var desired = thermalBoostConfig.targetRPM
            if effectiveHotFloor {
                desired = max(desired, ch.maximum * 0.80)
            }
            if let underlying, idx < underlying.targets.count {
                desired = max(desired, Double(underlying.targets[idx]))
            }
            if let floor = boostEntryActualFloor[ch.id] {
                desired = max(desired, Double(floor))
            }
            if let extra = extraEntryFloor[ch.id] {
                desired = max(desired, Double(extra))
            }
            // Never reduce an already-manual hot channel below its live verified target while resolving boost (#466, #472).
            if preserveLiveHotTarget, ch.manual == true, let hwTarget = ch.target, hwTarget.isFinite {
                desired = max(desired, min(hwTarget, ch.maximum))
            }
            map[ch.id] = Int(min(max(desired.rounded(), ch.minimum), ch.maximum))
        }
        return (map, underlying?.curvePercent)
    }

    @discardableResult
    private func restorePreBoostState(channels list: [FanChannel], sample: FanThermalSample?) -> Bool {
        let prior = preBoostResumeMode ?? .system
        if prior != .system {
            guard isHelperReady, isAvailable, !isSleeping, !shuttingDown, !isEmergencyRestoreInFlight else {
                return false
            }
        }
        boostEntryActualFloor = [:]
        hotFloorLatched = false
        switch prior {
        case .system:
            selectSystemInternal(userInitiated: false, preservePreBoostMode: false)
            return true
        case .medium:
            lastAppliedCurvePercent = nil
            return request(target: .proportional(0.5), displayRPM: mediumRPM, mode: .medium, isRestoringPreBoost: true)
        case .high:
            lastAppliedCurvePercent = nil
            return request(target: .proportional(0.8), displayRPM: highRPM, mode: .high, isRestoringPreBoost: true)
        case .manual(let rpm):
            lastAppliedCurvePercent = nil
            let ratio = maxRPM > 0 ? rpm / maxRPM : 0
            return request(target: .proportional(ratio), displayRPM: rpm, mode: .manual, isRestoringPreBoost: true)
        case .curve:
            let hadOverride = !overriddenFanIDs.isEmpty || (isBusy && pendingDesiredMode != nil && pendingDesiredMode != .system) || mode != .system
            cancelPending()
            // Mark Curve pending throughout async restoration so toggling Auto-Boost off won't cancel it (#461, #470, #478).
            pendingDesiredMode = .curve
            isCurveEditorExpanded = true
            errorMessage = nil
            syncPolling()
            evaluateCurveNow(forceApply: true, restoreOnFailure: hadOverride, isRestoringPreBoost: true)
            return true
        }
    }

    private func liveTargetsDiffer(channels list: [FanChannel], desiredMap: [Int: Int]) -> Bool {
        for ch in list {
            guard let want = desiredMap[ch.id], let hwTarget = ch.target, hwTarget.isFinite else { return true }
            if abs(Int(hwTarget.rounded()) - want) > 5 { return true }
            guard let applied = appliedTargets[ch.id] else { return true }
            if abs(applied - want) > 5 { return true }
        }
        return false
    }

    private func hasAppliedTargetDrift(channels list: [FanChannel]) -> Bool {
        for ch in list {
            guard let hwTarget = ch.target, hwTarget.isFinite else { return true }
            guard let applied = appliedTargets[ch.id] else { return true }
            if abs(Int(hwTarget.rounded()) - applied) > 5 {
                return true
            }
        }
        return false
    }

    private func recordPreBoostResumeFailure() {
        preBoostResumeRetriesRemaining -= 1
        preBoostResumeBackoffUntil = ProcessInfo.processInfo.systemUptime + 10
        if preBoostResumeRetriesRemaining <= 0 {
            preBoostResumeMode = nil
        }
    }

    /// Kích hoạt chế độ Đường cong nhiệt độ → tốc độ quạt (tự động điều tiết theo mẫu nhiệt thô mỗi 2.5s).
    public func selectCurve() {
        guard !shuttingDown, !isSleeping, isAvailable else { return }
        guard isHelperReady else {
            errorMessage = tr("Cần cập nhật helper để điều khiển quạt an toàn.", "Update the helper to control fans safely.")
            return
        }
        guard mode != .unknown else { errorMessage = unconfirmedMessage; return }
        // Never cancel an in-flight emergency safety restoration (#366).
        guard !(safetyTripped && isBusy && pendingDesiredMode == nil) else {
            return
        }
        let hadOverride = !overriddenFanIDs.isEmpty
            || (isBusy && pendingDesiredMode != nil && pendingDesiredMode != .system)
            || mode != .system
        preBoostResumeMode = nil
        boostEntryActualFloor = [:]
        hotFloorLatched = false
        cancelPending()
        // Track Curve as pending throughout async evaluation so toggling Auto-Boost off won't cancel it (#453).
        pendingDesiredMode = .curve
        isCurveEditorExpanded = true
        errorMessage = nil
        syncPolling()
        evaluateCurveNow(forceApply: true, restoreOnFailure: hadOverride)
    }

    public func updateCurveNode(id: UUID, tempC: Double? = nil, speedPercent: Double? = nil) {
        var nodes = curveProfile.nodes
        guard let idx = nodes.firstIndex(where: { $0.id == id }) else { return }
        if let tempC { nodes[idx].tempC = min(max(tempC, 30), 95) }
        if let speedPercent { nodes[idx].speedPercent = min(max(speedPercent, 0), 100) }
        curveProfile = FanCurveProfile(source: curveProfile.source, nodes: nodes)
        if mode == .curve {
            evaluateCurveNow(forceApply: true, restoreOnFailure: true)
        }
    }

    public func setCurveSource(_ source: FanThermalSource) {
        curveProfile.source = source
        if mode == .curve {
            evaluateCurveNow(forceApply: true, restoreOnFailure: true)
        }
    }

    public func resetCurveToDefault() {
        curveProfile = .defaultProfile
        if mode == .curve {
            evaluateCurveNow(forceApply: true, restoreOnFailure: true)
        }
    }

    private func evaluateCurveNow(forceApply: Bool = false, restoreOnFailure: Bool = false, isRestoringPreBoost: Bool = false) {
        guard !isBusy, !isSleeping, !shuttingDown, isAvailable else { return }
        let core = self.core, source = self.curveProfile.source, profile = self.curveProfile
        let captured = token
        let hadOverride = restoreOnFailure || !overriddenFanIDs.isEmpty || mode != .system
        queue.async { [weak self] in
            let liveChannels = core.hardware.channels()
            let sample = core.hardware.temperature()
            DispatchQueue.main.async {
                guard let self, core.isCurrent(captured), !self.shuttingDown else { return }
                let now = ProcessInfo.processInfo.systemUptime
                // Fail closed on invalid/empty live channel telemetry.
                guard liveChannels.count == self.channels.count,
                      Set(liveChannels.map(\.id)) == Set(self.channels.map(\.id)),
                      liveChannels.allSatisfy(\.hasValidRange),
                      let sample, sample.isFresh(at: now),
                      let sourceTemp = sample.temperature(for: source) else {
                    if isRestoringPreBoost { self.recordPreBoostResumeFailure() }
                    if hadOverride {
                        self.safetyTripped = true
                        self.safetyTripCause = .missingSensor
                        self.selectSystemInternal(userInitiated: false, preservePreBoostMode: isRestoringPreBoost && self.preBoostResumeMode != nil)
                    } else {
                        self.pendingDesiredMode = nil
                        self.hasTransientSafetyWarning = true
                        self.syncPolling()
                    }
                    self.errorMessage = tr("Không đọc được cảm biến nhiệt độ hoặc quạt: đang trả quạt về Hệ thống.",
                                           "Temperature or fan sensors unavailable: restoring automatic control.")
                    return
                }
                let desiredPct = profile.targetPercent(forTempC: sourceTemp)
                let spec = FanTargetSpec.proportional(desiredPct / 100.0)
                guard let targets = spec.resolveTargets(for: liveChannels) else {
                    if isRestoringPreBoost { self.recordPreBoostResumeFailure() }
                    if hadOverride {
                        self.safetyTripped = true
                        self.safetyTripCause = .missingSensor
                        self.selectSystemInternal(userInitiated: false, preservePreBoostMode: isRestoringPreBoost && self.preBoostResumeMode != nil)
                    } else {
                        self.pendingDesiredMode = nil
                        self.hasTransientSafetyWarning = true
                        self.syncPolling()
                    }
                    return
                }
                let targetsAlreadyMatch = self.mode == .curve
                    && zip(liveChannels, targets).allSatisfy { ch, want in
                        ch.manual == true && ch.target.map { abs($0 - Double(want)) <= 5 } == true
                    }
                let verdict = FanControlCore.evaluateThermalSafety(
                    sample: sample,
                    targets: targets,
                    channels: liveChannels,
                    now: now,
                    isWriteCheck: !targetsAlreadyMatch
                )
                switch verdict {
                case .safe:
                    self.lastCurveTempC = sourceTemp
                    if targetsAlreadyMatch {
                        self.pendingDesiredMode = nil
                        self.lastAppliedCurvePercent = desiredPct
                        if isRestoringPreBoost { self.preBoostResumeMode = nil }
                        return
                    }
                    let shouldApply = forceApply || FanCurveProfile.shouldApplyNewTarget(
                        currentPercent: self.lastAppliedCurvePercent,
                        desiredPercent: desiredPct
                    )
                    guard shouldApply else { self.pendingDesiredMode = nil; return }
                    if !self.request(
                        target: spec,
                        displayRPM: self.rpm(forPercent: desiredPct),
                        mode: .curve,
                        pendingCurvePercent: desiredPct,
                        isRestoringPreBoost: isRestoringPreBoost
                    ) {
                        self.pendingDesiredMode = nil
                        if hadOverride {
                            self.selectSystemInternal(userInitiated: false, preservePreBoostMode: false)
                        }
                        self.syncPolling()
                    }
                case .missingSensor:
                    if isRestoringPreBoost { self.recordPreBoostResumeFailure() }
                    if hadOverride {
                        self.safetyTripped = true
                        self.safetyTripCause = .missingSensor
                        self.selectSystemInternal(userInitiated: false, preservePreBoostMode: isRestoringPreBoost && self.preBoostResumeMode != nil)
                    } else {
                        self.pendingDesiredMode = nil
                        self.hasTransientSafetyWarning = true
                        self.syncPolling()
                    }
                    self.errorMessage = tr("Không đọc được cảm biến nhiệt độ hoặc quạt: đang trả quạt về Hệ thống.",
                                           "Temperature or fan sensors unavailable: restoring automatic control.")
                case let .unsafeTemperature(peak, limit):
                    if isRestoringPreBoost { self.recordPreBoostResumeFailure() }
                    if hadOverride {
                        self.safetyTripped = true
                        self.safetyTripCause = .overheating
                        self.selectSystemInternal(userInitiated: false, preservePreBoostMode: isRestoringPreBoost && self.preBoostResumeMode != nil)
                    } else {
                        self.pendingDesiredMode = nil
                        self.hasTransientSafetyWarning = true
                        self.syncPolling()
                    }
                    self.errorMessage = tr("Nhiệt độ đỉnh \(Int(peak.rounded()))°C vượt ngưỡng an toàn (\(Int(limit))°C): đang trả quạt về Hệ thống.",
                                           "Peak temperature \(Int(peak.rounded()))°C exceeded safety limit (\(Int(limit))°C): restoring automatic control.")
                }
            }
        }
    }

    private func cancelPending() {
        pendingApply?.cancel(); pendingApply = nil
        pendingDesiredMode = nil
        isBusy = false
        manualRequested = false
        token = core.begin()
    }

    @discardableResult
    private func request(
        target: FanTargetSpec,
        displayRPM: Double,
        mode desired: Mode,
        delay: TimeInterval = 0,
        pendingCurvePercent: Double? = nil,
        floorToLiveActual: Bool = false,
        isRestoringPreBoost: Bool = false
    ) -> Bool {
        guard !shuttingDown, !isSleeping, !isEmergencyRestoreInFlight, isAvailable, target.isValid, displayRPM.isFinite else { return false }
        guard isHelperReady else {
            errorMessage = tr("Cần cập nhật helper để điều khiển quạt an toàn.", "Update the helper to control fans safely.")
            return false
        }
        guard mode != .unknown else { errorMessage = unconfirmedMessage; return false }
        // Refuse replacement writes that omit previously owned fans until those fans are restored (#441).
        if !overriddenFanIDs.isEmpty && !overriddenFanIDs.isSubset(of: Set(channels.map(\.id))) {
            selectSystemInternal(userInitiated: false, preservePreBoostMode: false)
            return false
        }
        let hadActiveOverride = !overriddenFanIDs.isEmpty || mode != .system
        cancelPending()
        let captured = token, snapshot = channels, core = self.core
        let snapshotIDs = snapshot.map(\.id)
        overriddenFanIDs.formUnion(snapshotIDs)
        let rollbackIDs = Array(overriddenFanIDs).sorted()
        manualRequested = true
        pendingDesiredMode = desired
        isBusy = true
        errorMessage = nil
        hasTransientSafetyWarning = false
        syncPolling()
        let enforceHotFloor = (desired == .thermalBoost)
        final class BoostAdjustmentBox: @unchecked Sendable {
            private let lock = NSLock()
            var raisedByActual: [Int: Int] = [:]
            var activatedHotFloor = false
            func set(_ actual: [Int: Int], _ hot: Bool) {
                lock.withLock {
                    raisedByActual = actual
                    activatedHotFloor = hot
                }
            }
            func get() -> ([Int: Int], Bool) {
                lock.withLock { (raisedByActual, activatedHotFloor) }
            }
        }
        let adjBox = BoostAdjustmentBox()
        let work = DispatchWorkItem { [weak self] in
            guard core.isCurrent(captured) else { return }
            self?.queue.async { [weak self] in
                let result = core.apply(
                    target: target,
                    channels: snapshot,
                    token: captured,
                    rollbackIDs: rollbackIDs,
                    floorToLiveActual: floorToLiveActual,
                    enforceHotBoostFloor: enforceHotFloor,
                    onBoostAdjustments: { raised, hot in adjBox.set(raised, hot) }
                )
                DispatchQueue.main.async {
                    guard let self, core.isCurrent(captured) else { return }
                    self.pendingApply = nil
                    self.pendingDesiredMode = nil
                    self.manualRequested = false
                    self.isBusy = false
                    appLog("FanControl: operation=\(captured) mode=\(desired) result=\(result)")
                    switch result {
                    case let .applied(targets):
                        self.mode = desired
                        self.appliedTargets = targets
                        self.overriddenFanIDs.formUnion(targets.keys)
                        self.safetyTripped = false
                        self.safetyTripCause = nil
                        self.hasTransientSafetyWarning = false
                        if isRestoringPreBoost {
                            self.preBoostResumeMode = nil
                        }
                        // Persist ONLY live-actual floor raises separately from temporary 80% hot-floor latch (#487, #497 + plan review).
                        if desired == .thermalBoost {
                            let (raisedByActual, activatedHot) = adjBox.get()
                            for (id, actualRPM) in raisedByActual {
                                self.boostEntryActualFloor[id] = max(self.boostEntryActualFloor[id] ?? 0, actualRPM)
                            }
                            if activatedHot {
                                self.hotFloorLatched = true
                            }
                        }
                        if desired == .curve, let pct = pendingCurvePercent {
                            self.lastAppliedCurvePercent = pct
                        } else if desired == .thermalBoost, let pct = pendingCurvePercent {
                            self.lastAppliedCurvePercent = pct
                        } else if desired != .curve && desired != .thermalBoost {
                            self.lastAppliedCurvePercent = nil
                        }
                        // Publish effective target from the verified hardware map (#383).
                        let verifiedRPM: Double
                        if let firstID = self.channels.first?.id, let verified = targets[firstID] {
                            verifiedRPM = Double(verified)
                        } else if let anyVerified = targets.values.first {
                            verifiedRPM = Double(anyVerified)
                        } else {
                            verifiedRPM = displayRPM.rounded()
                        }
                        self.targetRPM = min(max(verifiedRPM, self.minRPM), self.maxRPM)
                    case let .restoredAfterFailure(fan, reason):
                        self.mode = .system; self.appliedTargets = [:]; self.overriddenFanIDs = []; self.targetRPM = 0
                        if desired != .thermalBoost && !isRestoringPreBoost { self.preBoostResumeMode = nil }
                        if isRestoringPreBoost { self.recordPreBoostResumeFailure() }
                        self.boostEntryActualFloor = [:]; self.hotFloorLatched = false
                        if desired == .thermalBoost {
                            self.thermalBoostWriteBackoffUntil = ProcessInfo.processInfo.systemUptime + 10
                        }
                        self.errorMessage = self.failureMessage(fan: fan, reason: reason)
                    case .missingSensor:
                        self.mode = .system; self.appliedTargets = [:]; self.overriddenFanIDs = []; self.targetRPM = 0
                        if desired != .thermalBoost && !isRestoringPreBoost { self.preBoostResumeMode = nil }
                        if isRestoringPreBoost { self.recordPreBoostResumeFailure() }
                        self.boostEntryActualFloor = [:]; self.hotFloorLatched = false
                        if desired == .thermalBoost {
                            self.thermalBoostWriteBackoffUntil = ProcessInfo.processInfo.systemUptime + 10
                        }
                        if hadActiveOverride {
                            self.safetyTripped = true
                            self.safetyTripCause = .missingSensor
                        } else {
                            self.hasTransientSafetyWarning = true
                        }
                        self.errorMessage = tr("Không đọc được cảm biến nhiệt độ hoặc quạt. Đã trả quạt về Hệ thống.",
                                               "Temperature or fan sensors unavailable. Automatic control restored.")
                    case .unsafeTemperature:
                        self.mode = .system; self.appliedTargets = [:]; self.overriddenFanIDs = []; self.targetRPM = 0
                        if desired != .thermalBoost && !isRestoringPreBoost { self.preBoostResumeMode = nil }
                        if isRestoringPreBoost { self.recordPreBoostResumeFailure() }
                        self.boostEntryActualFloor = [:]; self.hotFloorLatched = false
                        if desired == .thermalBoost {
                            self.thermalBoostWriteBackoffUntil = ProcessInfo.processInfo.systemUptime + 10
                        }
                        if hadActiveOverride {
                            self.safetyTripped = true
                            self.safetyTripCause = .overheating
                        } else {
                            self.hasTransientSafetyWarning = true
                        }
                        self.errorMessage = tr("Nhiệt độ quá cao cho mức quạt đã chọn. Đã trả quạt về Hệ thống.",
                                               "Temperature is too high for the selected fan speed. Automatic control restored.")
                    case .unconfirmed, .missingSensorUnconfirmed, .unsafeTemperatureUnconfirmed:
                        self.mode = .unknown; self.appliedTargets = [:]; self.targetRPM = 0
                        if desired != .thermalBoost && !isRestoringPreBoost { self.preBoostResumeMode = nil }
                        if isRestoringPreBoost { self.recordPreBoostResumeFailure() }
                        self.boostEntryActualFloor = [:]; self.hotFloorLatched = false
                        if result == .missingSensorUnconfirmed {
                            self.safetyTripped = true
                            self.safetyTripCause = .missingSensor
                        } else if result == .unsafeTemperatureUnconfirmed {
                            self.safetyTripped = true
                            self.safetyTripCause = .overheating
                        }
                        self.unknownRestoreRetryAt = ProcessInfo.processInfo.systemUptime + 10
                        if desired == .thermalBoost {
                            self.thermalBoostWriteBackoffUntil = ProcessInfo.processInfo.systemUptime + 10
                        }
                        self.errorMessage = self.unconfirmedMessage
                    case .superseded, .automatic: break
                    }
                    self.syncPolling()
                }
            }
        }
        pendingApply = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        return true
    }

    private func failureMessage(fan: Int?, reason: FanWriteFailure) -> String {
        let detail: String
        switch reason {
        case .modeWrite: detail = tr("Không ghi được chế độ thủ công", "Could not write manual mode")
        case .modeRead: detail = tr("Không đọc được chế độ quạt", "Could not read fan mode")
        case .modeIgnored: detail = tr("Quạt không chuyển sang chế độ thủ công", "Fan did not enter manual mode")
        case .testMode: detail = tr("Không bật được chế độ điều khiển SMC", "Could not enable SMC fan control")
        case .targetWrite: detail = tr("Không ghi được tốc độ", "Could not write fan speed")
        case .targetFormat: detail = tr("Không đọc được định dạng tốc độ", "Unsupported or unreadable speed format")
        case .range: detail = tr("Giới hạn tốc độ không hợp lệ", "Invalid speed limits")
        case .verification: detail = tr("Không xác nhận được chế độ hoặc tốc độ đã đặt", "Could not verify fan mode or target")
        case .helper: detail = tr("Helper không hoàn tất lệnh", "Helper command failed")
        }
        let channel = fan.map { " (F\($0))" } ?? ""
        return detail + channel + tr(". Đã trả quạt về Hệ thống.", ". Automatic control restored.")
    }

    private var unconfirmedMessage: String {
        tr("Chưa xác nhận được quạt về Hệ thống. Bấm Hệ thống để thử lại; kiểm tra helper.",
           "Could not confirm automatic fan control. Click System to retry and check the helper.")
    }
    private func finishRestore(_ confirmed: Bool, confirmedIDs: [Int] = []) {
        isBusy = false; manualRequested = false; pendingDesiredMode = nil; targetRPM = 0; appliedTargets = [:]
        mode = confirmed ? .system : .unknown
        if confirmed {
            overriddenFanIDs.subtract(confirmedIDs)
            if confirmedIDs.isEmpty { overriddenFanIDs = [] }
            confirmedAutoFanIDs.formUnion(confirmedIDs)
            if overriddenFanIDs.isEmpty && expectedRestoreFanIDs.isSubset(of: confirmedAutoFanIDs) {
                pendingStartupRestore = false
                expectedRestoreFanIDs = []
                if isHelperReady { helperProbeRetriesRemaining = 0 }
            }
            if !safetyTripped { errorMessage = nil; hasTransientSafetyWarning = false }
        } else {
            overriddenFanIDs.formUnion(confirmedIDs)
            unknownRestoreRetryAt = ProcessInfo.processInfo.systemUptime + 10
            errorMessage = unconfirmedMessage
        }
        syncPolling()
    }
    public func installHelperIfNeeded() {
        guard !isHelperReady else { return }
        BatteryManager.shared.installHelper(enableBatteryProtection: false) { [weak self] _ in
            Task { @MainActor in self?.refreshHardware(restore: true) }
        }
    }
    public func checkHelper() { refreshHardware(restore: false) }

    private func refreshHardware(restore: Bool) {
        let captured = token, core = self.core
        let ownedIDs = overriddenFanIDs
        queue.async { [weak self] in
            let list = core.hardware.channels()
            let version: Int? = list.isEmpty ? nil : core.hardware.helperVersion()
            let restoreIDs = Array(ownedIDs.union(list.map(\.id))).sorted()
            let helperOK = (version ?? 0) >= PrivilegedHelper.requiredFanVersion
            let skippedUnownedNoHelperRestore = restore && !restoreIDs.isEmpty && !helperOK && ownedIDs.isEmpty
            let confirmed: Bool?
            if restore && !restoreIDs.isEmpty {
                if skippedUnownedNoHelperRestore {
                    // Never fight an external controller's manual fan or enter an endless .unknown loop when no helper is ready and HyperMac owns no fan (#379, #519, #531).
                    confirmed = nil
                } else {
                    confirmed = core.restore(fans: restoreIDs)
                }
            } else {
                confirmed = nil
            }
            DispatchQueue.main.async {
                guard let self, core.isCurrent(captured) else { return }
                self.publish(list)
                if let version {
                    let ready = version >= PrivilegedHelper.requiredFanVersion
                    if ready {
                        self.wasHelperReady = true
                        if self.expectedRestoreFanIDs.isSubset(of: Set(list.map(\.id))) {
                            self.helperProbeRetriesRemaining = 0
                        } else {
                            self.helperProbeRetryAt = ProcessInfo.processInfo.systemUptime + 10
                        }
                    } else if self.isHelperReady || self.wasHelperReady || core.hardware.isHelperBinaryPresent {
                        // Transient helperVersion()==0 failure: keep bounded background retry (#392, #395, #407).
                        if self.helperProbeRetriesRemaining == 0 && (self.isHelperReady || self.wasHelperReady) {
                            self.helperProbeRetriesRemaining = 5
                        }
                        self.helperProbeRetryAt = ProcessInfo.processInfo.systemUptime + 10
                    }
                    self.isHelperReady = ready
                } else if list.isEmpty && self.fanCount == 0 && (self.wasHelperReady || core.hardware.isHelperBinaryPresent) {
                    if restore { self.pendingStartupRestore = true }
                    if self.helperProbeRetriesRemaining == 0 {
                        self.helperProbeRetriesRemaining = 5
                    }
                    self.helperProbeRetryAt = ProcessInfo.processInfo.systemUptime + 10
                }
                if skippedUnownedNoHelperRestore {
                    self.confirmedAutoFanIDs.formUnion(list.filter { $0.manual == false }.map(\.id))
                    let allConfirmedAuto = !list.isEmpty && list.allSatisfy { $0.manual == false }
                        && self.expectedRestoreFanIDs.isSubset(of: self.confirmedAutoFanIDs)
                    if (self.wasHelperReady || core.hardware.isHelperBinaryPresent) && !allConfirmedAuto {
                        self.pendingStartupRestore = true
                    } else {
                        self.pendingStartupRestore = false
                        self.expectedRestoreFanIDs = []
                        if !self.wasHelperReady && !core.hardware.isHelperBinaryPresent {
                            self.helperProbeRetriesRemaining = 0
                        }
                    }
                } else if restore && list.isEmpty && !self.wasHelperReady && !core.hardware.isHelperBinaryPresent {
                    self.pendingStartupRestore = false
                    self.expectedRestoreFanIDs = []
                    self.helperProbeRetriesRemaining = 0
                }
                if let confirmed { self.finishRestore(confirmed, confirmedIDs: restoreIDs) }
                self.syncPolling()
            }
        }
    }
    private func publish(_ list: [FanChannel]) {
        if list.isEmpty && fanCount > 0 { isRPMAvailable = false; return }
        channels = list
        fanCount = list.count
        minRPM = list.first?.minimum.isFinite == true ? list[0].minimum : 0
        maxRPM = list.first?.maximum.isFinite == true ? list[0].maximum : 0
        let values = list.compactMap(\.actual)
        isRPMAvailable = !list.isEmpty && values.count == list.count
        if isRPMAvailable { currentRPM = values.reduce(0, +) / Double(values.count) }
    }
    public func setPopoverVisible(_ visible: Bool) {
        isPopoverVisible = visible
        if visible {
            if fanCount == 0 || !isHelperReady {
                if wasHelperReady || core.hardware.isHelperBinaryPresent {
                    helperProbeRetriesRemaining = 5
                }
                refreshHardware(restore: fanCount == 0)
            } else {
                poll()
            }
        }
        syncPolling()
    }
    private func syncPolling() {
        let needed = !shuttingDown && !isSleeping && (
            needsHelperOrFanRecovery
            || needsStartupRestoreRecovery
            || !overriddenFanIDs.isEmpty
            || (fanCount > 0 && (isPopoverVisible || isBusy || needsSafetyMonitoring))
        )
        guard needed else { pollTimer?.invalidate(); pollTimer = nil; return }
        guard pollTimer == nil else { return }
        let timer = Timer(timeInterval: 2.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    func poll() {
        guard !pollInFlight, !isBusy, !isSleeping, !shuttingDown else { return }
        guard fanCount > 0 || !overriddenFanIDs.isEmpty || needsHelperOrFanRecovery || needsStartupRestoreRecovery else { return }
        pollInFlight = true
        let captured = token, core = self.core
        let needsSafety = needsSafetyMonitoring
        let nowBefore = ProcessInfo.processInfo.systemUptime
        let shouldProbeHelper = (needsHelperOrFanRecovery || needsStartupRestoreRecovery) && nowBefore >= helperProbeRetryAt
        queue.async { [weak self] in
            let list = core.hardware.channels()
            let probedVersion: Int? = (shouldProbeHelper && !list.isEmpty) ? core.hardware.helperVersion() : nil
            let sample = (needsSafety && !list.isEmpty) ? core.hardware.temperature() : nil
            DispatchQueue.main.async {
                guard let self else { return }
                self.pollInFlight = false
                guard core.isCurrent(captured) else { return }
                let now = ProcessInfo.processInfo.systemUptime
                let hadZeroFans = (self.fanCount == 0)
                self.publish(list)

                if shouldProbeHelper {
                    if let probedVersion {
                        if probedVersion >= PrivilegedHelper.requiredFanVersion {
                            self.isHelperReady = true
                            self.wasHelperReady = true
                            if self.expectedRestoreFanIDs.isSubset(of: self.confirmedAutoFanIDs) {
                                self.helperProbeRetriesRemaining = 0
                            } else {
                                self.helperProbeRetriesRemaining = max(0, self.helperProbeRetriesRemaining - 1)
                                self.helperProbeRetryAt = now + 10
                            }
                        } else {
                            self.helperProbeRetriesRemaining = max(0, self.helperProbeRetriesRemaining - 1)
                            self.helperProbeRetryAt = now + 10
                        }
                    } else {
                        self.helperProbeRetriesRemaining = max(0, self.helperProbeRetriesRemaining - 1)
                        self.helperProbeRetryAt = now + 10
                    }
                }

                // Always complete deferred startup/wake restore AND catch newly discovered manual fans even when needsSafety is false (#442, #488, #493, #534, #537, #540, #541).
                if self.mode == .system && !self.isBusy && !list.isEmpty {
                    let hasUnconfirmedFan = list.contains { !self.confirmedAutoFanIDs.contains($0.id) }
                    if self.pendingStartupRestore && ((self.isHelperReady && (hasUnconfirmedFan || self.expectedRestoreFanIDs.isEmpty)) || hadZeroFans) {
                        self.refreshHardware(restore: true)
                        self.syncPolling()
                        return
                    }
                    if self.isHelperReady && list.contains(where: { $0.manual == true && !self.confirmedAutoFanIDs.contains($0.id) }) {
                        self.selectSystemInternal(userInitiated: false, preservePreBoostMode: false)
                        self.syncPolling()
                        return
                    }
                }

                if needsSafety {
                    let validTelemetry = !list.isEmpty && list.allSatisfy { $0.hasValidRange && ($0.actual?.isFinite == true) && $0.manual != nil }
                    let freshSample: FanThermalSample? = (sample?.isFresh(at: now) == true) ? sample : nil

                    // Clear user boost suppression on ANY fresh sample <= releaseTempC in ALL modes (#364, #376).
                    if let freshSample, self.thermalBoostUserSuppressedUntilCool,
                       freshSample.peak <= self.thermalBoostConfig.releaseTempC {
                        self.thermalBoostUserSuppressedUntilCool = false
                    }

                    if self.mode == .unknown {
                        if now >= self.unknownRestoreRetryAt {
                            self.unknownRestoreRetryAt = now + 10
                            self.selectSystemInternal(userInitiated: false, preservePreBoostMode: self.preBoostResumeMode != nil)
                        }
                        self.syncPolling()
                        return
                    }

                    if self.mode == .system {
                        if !self.overriddenFanIDs.isEmpty {
                            // Never stay in .system while any owned fan is unconfirmed automatic.
                            self.selectSystemInternal(userInitiated: false, preservePreBoostMode: false)
                            self.syncPolling()
                            return
                        }
                        if let freshSample {
                            self.lastBoostTempC = freshSample.peak
                            if freshSample.peak <= FanControlCore.hotFloorReleaseTempC {
                                self.hotFloorLatched = false
                            }
                            if validTelemetry && freshSample.peak < FanControlCore.lowSpeedMaxSafeTempC && self.hasTransientSafetyWarning {
                                self.hasTransientSafetyWarning = false
                                if !self.safetyTripped { self.errorMessage = nil }
                            }
                            if validTelemetry && freshSample.peak < FanControlCore.recoveryTempC && self.safetyTripped {
                                self.safetyTripped = false
                                self.safetyTripCause = nil
                                self.hasTransientSafetyWarning = false
                                self.errorMessage = nil
                            }
                            if let prior = self.preBoostResumeMode, prior != .system,
                               self.isHelperReady,
                               self.preBoostResumeRetriesRemaining > 0,
                               now >= self.preBoostResumeBackoffUntil,
                               validTelemetry,
                               (!self.thermalBoostConfig.isEnabled || freshSample.peak <= self.thermalBoostConfig.releaseTempC) {
                                if let restoreInfo = self.baseTargets(for: prior, channels: list, sample: freshSample),
                                   FanControlCore.evaluateThermalSafety(
                                       sample: freshSample,
                                       targets: restoreInfo.targets,
                                       channels: list,
                                       now: now,
                                       isWriteCheck: true
                                   ) == .safe {
                                    if self.restorePreBoostState(channels: list, sample: freshSample) {
                                        self.syncPolling()
                                        return
                                    }
                                }
                            }
                            if self.thermalBoostConfig.isEnabled
                                && self.isHelperReady
                                && validTelemetry
                                && !self.thermalBoostUserSuppressedUntilCool
                                && now >= self.thermalBoostWriteBackoffUntil
                                && freshSample.peak > self.thermalBoostConfig.triggerTempC
                                && freshSample.peak < FanControlCore.highSpeedMaxSafeTempC {
                                if let resolved = self.resolveBoostTargets(channels: list, sample: freshSample, updateHotFloorLatch: false) {
                                    let resumingInterruptedBoost = (self.preBoostResumeMode != nil && self.preBoostResumeMode != .system)
                                    let needsSpeedup = resumingInterruptedBoost || list.contains { ch in
                                        guard let want = resolved.map[ch.id] else { return false }
                                        return Double(want) > min(ch.actual ?? 0, ch.maximum) + 50
                                    }
                                    if needsSpeedup {
                                        var entryFloor: [Int: Int] = [:]
                                        for ch in list {
                                            if let ac = ch.actual, ac.isFinite {
                                                entryFloor[ch.id] = Int(min(ac, ch.maximum).rounded())
                                            }
                                        }
                                        if self.preBoostResumeMode == nil {
                                            self.preBoostResumeMode = .system
                                        }
                                        self.boostEntryActualFloor = entryFloor
                                        if let finalResolved = self.resolveBoostTargets(channels: list, sample: freshSample, extraEntryFloor: entryFloor) {
                                            let display = Double(finalResolved.map[list[0].id] ?? Int(self.thermalBoostConfig.targetRPM))
                                            self.request(
                                                target: .perChannel(finalResolved.map),
                                                displayRPM: display,
                                                mode: .thermalBoost,
                                                pendingCurvePercent: finalResolved.curvePercent,
                                                floorToLiveActual: true
                                            )
                                        }
                                    }
                                }
                            }
                        }
                    } else {
                        // Active override mode (.medium, .high, .manual, .curve, .thermalBoost)
                        let allOwnedPresent = self.overriddenFanIDs.isSubset(of: Set(list.map(\.id)))
                        let validOverrideTelemetry = validTelemetry && allOwnedPresent && list.allSatisfy { $0.target?.isFinite == true }
                        guard validOverrideTelemetry, let freshSample else {
                            self.safetyTripped = true
                            self.safetyTripCause = .missingSensor
                            self.selectSystemInternal(userInitiated: false, preservePreBoostMode: self.mode == .thermalBoost)
                            self.errorMessage = tr("Mất dữ liệu cảm biến nhiệt độ hoặc quạt: đang trả quạt về Hệ thống.",
                                                   "Missing temperature or fan sensor data: restoring automatic control.")
                            self.syncPolling()
                            return
                        }

                        self.lastBoostTempC = freshSample.peak

                        // Handle emergency over-temperature (>= 105°C) BEFORE mode/boost reconciliation so preBoostResumeMode is preserved (#446).
                        if freshSample.peak >= FanControlCore.highSpeedMaxSafeTempC {
                            self.safetyTripped = true
                            self.safetyTripCause = .overheating
                            self.selectSystemInternal(userInitiated: false, preservePreBoostMode: self.mode == .thermalBoost)
                            self.errorMessage = tr("Nhiệt độ đỉnh \(Int(freshSample.peak.rounded()))°C vượt ngưỡng an toàn (\(Int(FanControlCore.highSpeedMaxSafeTempC))°C): đang trả quạt về Hệ thống.",
                                                   "Peak temperature \(Int(freshSample.peak.rounded()))°C exceeded safety limit (\(Int(FanControlCore.highSpeedMaxSafeTempC))°C): restoring automatic control.")
                            self.syncPolling()
                            return
                        }

                        // Check hardware manual state: always restore & confirm automatic control (including Ftst==0) before clearing ownership (#362, #368, #398, #443).
                        let allManual = list.allSatisfy { $0.manual == true }
                        if !allManual {
                            self.selectSystemInternal(userInitiated: false, preservePreBoostMode: false)
                            self.syncPolling()
                            return
                        }

                        let liveTargets = list.map { Int($0.target!.rounded()) }

                        // Curve mode: evaluate NEW curve target, check boost escalation against actual applied/next target, override 3% deadband if unsafe.
                        if self.mode == .curve, let srcTemp = freshSample.temperature(for: self.curveProfile.source) {
                            self.lastCurveTempC = srcTemp
                            let desiredPct = self.curveProfile.targetPercent(forTempC: srcTemp)
                            let nextSpec = FanTargetSpec.proportional(desiredPct / 100.0)
                            if let nextTargets = nextSpec.resolveTargets(for: list) {
                                let liveSafety = FanControlCore.evaluateThermalSafety(
                                    sample: freshSample,
                                    targets: liveTargets,
                                    channels: list,
                                    now: now,
                                    isWriteCheck: false
                                )
                                let liveMeetsHigh = zip(list, liveTargets).allSatisfy { ch, t in
                                    t >= Int((ch.maximum * 0.80).rounded()) - 5
                                }
                                let nextMeetsHigh = zip(list, nextTargets).allSatisfy { ch, t in
                                    t >= Int((ch.maximum * 0.80).rounded()) - 5
                                }
                                let needsHotFloorStepUp = freshSample.peak >= FanControlCore.lowSpeedMaxSafeTempC
                                    && !liveMeetsHigh && nextMeetsHigh
                                let shouldApply = FanCurveProfile.shouldApplyNewTarget(
                                    currentPercent: self.lastAppliedCurvePercent,
                                    desiredPercent: desiredPct
                                ) || liveSafety != .safe || needsHotFloorStepUp || self.hasAppliedTargetDrift(channels: list)
                                let nextSafeToWrite = shouldApply && FanControlCore.evaluateThermalSafety(
                                    sample: freshSample,
                                    targets: nextTargets,
                                    channels: list,
                                    now: now,
                                    isWriteCheck: true
                                ) == .safe
                                // Compare boost against the target that will ACTUALLY be in effect (prevents #438 and #448!).
                                let effectiveCurveTargets = nextSafeToWrite ? nextTargets : liveTargets
                                if self.shouldEscalateToThermalBoost(list: list, sample: freshSample, currentTargets: effectiveCurveTargets, now: now) {
                                    self.escalateToThermalBoost(list: list, sample: freshSample)
                                    self.syncPolling()
                                    return
                                }
                                if nextSafeToWrite {
                                    if self.request(
                                        target: nextSpec,
                                        displayRPM: self.rpm(forPercent: desiredPct),
                                        mode: .curve,
                                        pendingCurvePercent: desiredPct
                                    ) {
                                        self.syncPolling()
                                        return
                                    }
                                    // If request was refused (e.g. helper became unavailable #473), fall through to live safety check!
                                } else if liveSafety == .safe && !self.hasAppliedTargetDrift(channels: list) {
                                    self.syncPolling()
                                    return
                                }
                            }
                        }

                        // Thermal Boost mode: evaluate live curve/base floor + hot floor hysteresis; release only when write check passes (#393, #435, #438, #439, #449, #452, #485, #491, #494).
                        if self.mode == .thermalBoost {
                            if !self.thermalBoostConfig.isEnabled {
                                if self.restorePreBoostState(channels: list, sample: freshSample) {
                                    self.syncPolling()
                                    return
                                }
                                if !self.isHelperReady {
                                    self.selectSystemInternal(userInitiated: false, preservePreBoostMode: self.hasPendingPreBoostResume)
                                    self.syncPolling()
                                    return
                                }
                                // Otherwise fall through to live safety validation below!
                            }
                            if freshSample.peak <= self.thermalBoostConfig.releaseTempC {
                                let canReleaseSafely: Bool
                                if let prior = self.preBoostResumeMode, prior != .system {
                                    if let restoreInfo = self.baseTargets(for: prior, channels: list, sample: freshSample) {
                                        canReleaseSafely = FanControlCore.evaluateThermalSafety(
                                            sample: freshSample,
                                            targets: restoreInfo.targets,
                                            channels: list,
                                            now: now,
                                            isWriteCheck: true
                                        ) == .safe
                                    } else {
                                        canReleaseSafely = freshSample.peak < FanControlCore.lowSpeedMaxSafeTempC
                                    }
                                } else {
                                    canReleaseSafely = true
                                }
                                if canReleaseSafely {
                                    if self.hasPendingPreBoostResume && now < self.preBoostResumeBackoffUntil {
                                        self.selectSystemInternal(userInitiated: false, preservePreBoostMode: true)
                                        self.syncPolling()
                                        return
                                    }
                                    if self.restorePreBoostState(channels: list, sample: freshSample) {
                                        self.syncPolling()
                                        return
                                    }
                                    if !self.isHelperReady {
                                        self.selectSystemInternal(userInitiated: false, preservePreBoostMode: self.hasPendingPreBoostResume)
                                        self.syncPolling()
                                        return
                                    }
                                }
                            }
                            if let resolved = self.resolveBoostTargets(channels: list, sample: freshSample, applyCurveHysteresis: true) {
                                let desiredList = list.compactMap { resolved.map[$0.id] }
                                if desiredList.count == list.count,
                                   self.liveTargetsDiffer(channels: list, desiredMap: resolved.map) {
                                    if FanControlCore.evaluateThermalSafety(
                                        sample: freshSample,
                                        targets: desiredList,
                                        channels: list,
                                        now: now,
                                        isWriteCheck: true
                                    ) == .safe {
                                        let display = Double(resolved.map[list[0].id] ?? Int(self.thermalBoostConfig.targetRPM))
                                        if self.request(
                                            target: .perChannel(resolved.map),
                                            displayRPM: display,
                                            mode: .thermalBoost,
                                            pendingCurvePercent: resolved.curvePercent
                                        ) {
                                            self.syncPolling()
                                            return
                                        }
                                        // If request was refused (e.g. helper became unavailable #473), fall through to hot-floor & live safety checks!
                                    } else if self.hasAppliedTargetDrift(channels: list) {
                                        // Only restore System on REAL external hardware drift (#404); if hardware still matches our
                                        // faster verified target (e.g. Curve eased or user pressed '-' at >=95°C), hold faster speed (#435, #438)!
                                        self.selectSystemInternal(userInitiated: false, preservePreBoostMode: false)
                                        self.syncPolling()
                                        return
                                    }
                                }
                            }
                            // Enforce boost-specific 80% hot-speed floor on retained live targets when peak >= 95°C (#523).
                            if freshSample.peak >= FanControlCore.lowSpeedMaxSafeTempC {
                                let meetsHotBoostFloor = zip(list, liveTargets).allSatisfy { ch, rpm in
                                    let hotMin = Int(min(max((ch.maximum * 0.80).rounded(), ch.minimum), ch.maximum))
                                    return rpm >= hotMin - 5
                                }
                                if !meetsHotBoostFloor {
                                    self.safetyTripped = true
                                    self.safetyTripCause = .overheating
                                    self.selectSystemInternal(userInitiated: false, preservePreBoostMode: true)
                                    self.errorMessage = tr("Nhiệt độ đỉnh \(Int(freshSample.peak.rounded()))°C vượt ngưỡng an toàn (\(Int(FanControlCore.lowSpeedMaxSafeTempC))°C): đang trả quạt về Hệ thống.",
                                                           "Peak temperature \(Int(freshSample.peak.rounded()))°C exceeded safety limit (\(Int(FanControlCore.lowSpeedMaxSafeTempC))°C): restoring automatic control.")
                                    self.syncPolling()
                                    return
                                }
                            }
                        }

                        // Escalate from Medium/Manual/High when Auto-Boost wants faster cooling on at least one channel (#377).
                        if self.mode != .thermalBoost,
                           self.shouldEscalateToThermalBoost(list: list, sample: freshSample, currentTargets: liveTargets, now: now) {
                            self.escalateToThermalBoost(list: list, sample: freshSample)
                            self.syncPolling()
                            return
                        }

                        // Validate thermal safety against LIVE hardware targets (holding semantics: isWriteCheck: false).
                        let verdict = FanControlCore.evaluateThermalSafety(
                            sample: freshSample,
                            targets: liveTargets,
                            channels: list,
                            now: now,
                            isWriteCheck: false
                        )
                        if case let .unsafeTemperature(peak, limit) = verdict {
                            self.safetyTripped = true
                            self.safetyTripCause = .overheating
                            self.selectSystemInternal(userInitiated: false, preservePreBoostMode: self.mode == .thermalBoost)
                            self.errorMessage = tr("Nhiệt độ đỉnh \(Int(peak.rounded()))°C vượt ngưỡng an toàn (\(Int(limit))°C): đang trả quạt về Hệ thống.",
                                                   "Peak temperature \(Int(peak.rounded()))°C exceeded safety limit (\(Int(limit))°C): restoring automatic control.")
                        } else if verdict == .missingSensor {
                            self.safetyTripped = true
                            self.safetyTripCause = .missingSensor
                            self.selectSystemInternal(userInitiated: false, preservePreBoostMode: self.mode == .thermalBoost)
                            self.errorMessage = tr("Mất dữ liệu cảm biến nhiệt độ hoặc quạt: đang trả quạt về Hệ thống.",
                                                   "Missing temperature or fan sensor data: restoring automatic control.")
                        } else if self.hasAppliedTargetDrift(channels: list) {
                            // External controller mutated manual F*Tg behind our back -> hand control cleanly back to System.
                            self.selectSystemInternal(userInitiated: false, preservePreBoostMode: false)
                        } else if freshSample.peak < FanControlCore.recoveryTempC && self.safetyTripped {
                            self.safetyTripped = false
                            self.safetyTripCause = nil
                        }
                    }
                }
                self.syncPolling()
            }
        }
    }

    private func shouldEscalateToThermalBoost(
        list: [FanChannel],
        sample: FanThermalSample,
        currentTargets: [Int],
        now: TimeInterval
    ) -> Bool {
        guard thermalBoostConfig.isEnabled,
              isHelperReady,
              !thermalBoostUserSuppressedUntilCool,
              now >= thermalBoostWriteBackoffUntil,
              sample.peak > thermalBoostConfig.triggerTempC,
              sample.peak < FanControlCore.highSpeedMaxSafeTempC else {
            return false
        }
        let applyHotFloor = sample.peak >= FanControlCore.lowSpeedMaxSafeTempC
        return zip(list, currentTargets).contains { ch, currentRPM in
            let desired = applyHotFloor ? max(thermalBoostConfig.targetRPM, ch.maximum * 0.80) : thermalBoostConfig.targetRPM
            let clamped = Int(min(max(desired.rounded(), ch.minimum), ch.maximum))
            return clamped > currentRPM + 50
        }
    }

    private func escalateToThermalBoost(list: [FanChannel], sample: FanThermalSample) {
        capturePreBoostModeIfNeeded()
        // Preserve each channel's live manual target during escalation so Curve/Manual escalation never slows a faster channel (#466, #472).
        var liveManualFloor: [Int: Int] = [:]
        for ch in list where ch.manual == true {
            if let hwTarget = ch.target, hwTarget.isFinite {
                liveManualFloor[ch.id] = Int(min(hwTarget, ch.maximum).rounded())
            }
        }
        boostEntryActualFloor = [:]
        if let resolved = resolveBoostTargets(channels: list, sample: sample, extraEntryFloor: liveManualFloor, applyCurveHysteresis: true) {
            let display = Double(resolved.map[list[0].id] ?? Int(thermalBoostConfig.targetRPM))
            _ = request(
                target: .perChannel(resolved.map),
                displayRPM: display,
                mode: .thermalBoost,
                pendingCurvePercent: resolved.curvePercent
            )
        }
    }

    /// Drain older writes on the SAME queue before the final auto command. No callback waits on main.
    public func restoreSystemSync() {
        shuttingDown = true
        stopAndRestoreSync()
    }
    private func stopAndRestoreSync() {
        cancelPending()
        preBoostResumeMode = nil
        boostEntryActualFloor = [:]
        hotFloorLatched = false
        appliedTargets = [:]
        pollTimer?.invalidate(); pollTimer = nil
        let core = self.core
        let ownedIDs = overriddenFanIDs
        let hadHelper = isHelperReady || wasHelperReady
        let knownIDs = Array(ownedIDs.union(channels.map(\.id))).sorted()
        let result: (confirmed: Bool, skipped: Bool) = queue.sync {
            let ids = Array(Set(knownIDs + core.hardware.channels().map(\.id))).sorted()
            if ownedIDs.isEmpty && !hadHelper && !core.hardware.isHelperBinaryPresent {
                return (true, true)
            }
            if ownedIDs.isEmpty && core.hardware.helperVersion() < PrivilegedHelper.requiredFanVersion {
                return (true, true)
            }
            return (core.restore(fans: ids), false)
        }
        isBusy = false; targetRPM = 0
        if result.skipped { mode = .system; return }
        mode = result.confirmed ? .system : .unknown
        if result.confirmed {
            overriddenFanIDs = []
        } else {
            errorMessage = unconfirmedMessage; appLog("⚠️ FanControl: chưa xác nhận trả quạt về tự động.")
        }
    }
    @objc private func willSleep() {
        expectedRestoreFanIDs.formUnion(channels.map(\.id))
        expectedRestoreFanIDs.formUnion(overriddenFanIDs)
        isSleeping = true
        stopAndRestoreSync()
    }
    @objc func didWake() {
        isSleeping = false
        expectedRestoreFanIDs.formUnion(channels.map(\.id))
        confirmedAutoFanIDs = []
        pendingStartupRestore = true
        if wasHelperReady || core.hardware.isHelperBinaryPresent {
            helperProbeRetriesRemaining = 5
            helperProbeRetryAt = 0
        }
        refreshHardware(restore: true)
    }

    nonisolated static func parseFloat(_ text: String) -> Double {
        guard let end = text.range(of: "]") else { return 0 }
        return Double(text[end.upperBound...].trimmingCharacters(in: .whitespaces).split(separator: " ").first ?? "") ?? 0
    }
}

import Foundation
import AppKit
import Combine

@MainActor
public final class FanManager: ObservableObject {
    public static let shared = FanManager()
    public enum Mode: Equatable, Sendable { case system, medium, high, manual, curve, unknown }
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
    @Published public private(set) var isCurveEngaged = false
    @Published public private(set) var autoCurveEnabled: Bool
    @Published public private(set) var lastCurveTempC: Double? = nil
    private var lastAppliedCurvePercent: Double? = nil

    public var isAvailable: Bool { fanCount > 0 && !channels.isEmpty && channels.allSatisfy(\.hasValidRange) }

    /// Trạng thái đang để Hệ thống (macOS) kiểm soát quạt: cả `.system` lẫn `.curve` đang ở chế độ chờ lúc mát.
    private var isWaitingForSystem: Bool {
        mode == .system || (mode == .curve && !isCurveEngaged && overriddenFanIDs.isEmpty)
    }

    private var needsHelperOrFanRecovery: Bool {
        (autoCurveEnabled || mode == .curve)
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
                || emergencyOverheatLatch
                || hasTransientSafetyWarning
                || waitingSensorUnavailable
                || (autoCurveEnabled && isHelperReady)
            ))
    }

    var isPolling: Bool { pollTimer != nil }
    var isPollInFlight: Bool { pollInFlight }
    private var isEmergencyRestoreInFlight: Bool { safetyTripped && isBusy && pendingDesiredMode == nil }

    private let core: FanControlCore
    private let defaults: UserDefaults
    private let persistPreferences: Bool
    private let defaultAutoCurveOnStart: Bool
    private let queue = DispatchQueue(label: "com.hypermac.fan.control", qos: .userInitiated)
    private var channels: [FanChannel] = []
    private var appliedTargets: [Int: Int] = [:]
    private var overriddenFanIDs: Set<Int> = []
    private var confirmedAutoFanIDs: Set<Int> = []
    private var expectedRestoreFanIDs: Set<Int> = []
    private var curveEntryActualFloor: [Int: Int] = [:]
    private var curvePeakTempSinceEntryC: Double? = nil
    private var curveProfileGeneration: UInt64 = 0
    private var hotFloorLatched = false
    private var emergencyOverheatLatch = false
    private var pendingManualLatchClear = false
    private var pendingDesiredMode: Mode?
    private var pendingWriteStartedHardware = false
    private var hasTransientSafetyWarning = false
    private var transientSafetyWarningMessage: String? = nil
    private var waitingSensorUnavailable = false
    private var missingSensorTripFromCurve = false
    private var skipNextWakeRestore = false
    private var curveHotFloorRetryCount = 0
    private var curveWriteBackoffUntil: TimeInterval = 0
    private var forceCurveReapply = false
    private var allowEarlyCoolRelease = false
    private var needsCurveReconcile = false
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
        autoCurveEnabled: Bool? = nil
    ) {
        core = FanControlCore(hardware: hardware)
        self.defaults = defaults
        let persist = start || (defaults !== UserDefaults.standard)
        self.persistPreferences = persist
        self.curveProfile = persist ? FanCurveProfile.load(from: defaults) : .defaultProfile
        if let autoCurveEnabled {
            self.autoCurveEnabled = autoCurveEnabled
            self.defaultAutoCurveOnStart = autoCurveEnabled
        } else if start {
            self.defaultAutoCurveOnStart = true
            self.autoCurveEnabled = FanCurveProfile.loadAutoCurveEnabled(from: defaults, defaultValue: true)
        } else {
            // Isolated default for non-started unit tests that verify idle polling shutdown.
            self.defaultAutoCurveOnStart = false
            self.autoCurveEnabled = false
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
        guard !shuttingDown else { return }
        // When helper is outdated (< v7) and HyperMac owns no fans, persist System without invoking the old helper,
        // while preserving any pendingStartupRestore and surfacing a helper warning if a fan is still manual (#697, #707).
        if !isHelperReady && overriddenFanIDs.isEmpty {
            cancelPending()
            if overriddenFanIDs.isEmpty {
                autoCurveEnabled = false
                if persistPreferences {
                    FanCurveProfile.saveAutoCurveEnabled(false, to: defaults)
                }
                needsCurveReconcile = false
                pendingManualLatchClear = false
                waitingSensorUnavailable = false
                hasTransientSafetyWarning = false
                transientSafetyWarningMessage = nil
                isCurveEngaged = false
                curveEntryActualFloor = [:]
                curvePeakTempSinceEntryC = nil
                hotFloorLatched = false
                lastAppliedCurvePercent = nil
                forceCurveReapply = false
                allowEarlyCoolRelease = false
                appliedTargets = [:]
                targetRPM = 0
                mode = .system
                if channels.contains(where: { $0.manual == true }) {
                    errorMessage = tr("Cần cập nhật helper để điều khiển quạt an toàn.", "Update the helper to control fans safely.")
                } else if !safetyTripped {
                    errorMessage = nil
                }
                syncPolling()
                return
            }
        }
        selectSystemInternal(userInitiated: true, keepCurveMode: false)
    }

    private func selectSystemInternal(userInitiated: Bool, keepCurveMode: Bool, explicitIDs: [Int]? = nil) {
        guard !shuttingDown else { return }
        cancelPending()
        waitingSensorUnavailable = false
        if userInitiated {
            autoCurveEnabled = false
            if persistPreferences {
                FanCurveProfile.saveAutoCurveEnabled(false, to: defaults)
            }
            needsCurveReconcile = false
            pendingManualLatchClear = false
            hasTransientSafetyWarning = false
            transientSafetyWarningMessage = nil
        } else if !keepCurveMode {
            pendingManualLatchClear = false
        }
        isCurveEngaged = false
        curveEntryActualFloor = [:]
        curvePeakTempSinceEntryC = nil
        hotFloorLatched = false
        lastAppliedCurvePercent = nil
        forceCurveReapply = false
        allowEarlyCoolRelease = false
        appliedTargets = [:]
        // Never expand partial ownership to unowned visible channels when clicking System or retrying restores (#696, #714, #720).
        let ids: [Int]
        if let explicitIDs {
            ids = explicitIDs
        } else if !overriddenFanIDs.isEmpty {
            ids = Array(overriddenFanIDs).sorted()
        } else if pendingStartupRestore || !expectedRestoreFanIDs.isEmpty {
            ids = Array(expectedRestoreFanIDs.isEmpty ? Set(channels.map(\.id)) : expectedRestoreFanIDs).sorted()
        } else {
            ids = []
        }
        errorMessage = nil
        if ids.isEmpty {
            finishRestore(unconfirmedIDs: [], attemptedIDs: [], keepCurveMode: keepCurveMode)
            return
        }
        isBusy = true
        syncPolling()
        let captured = token, core = self.core
        queue.async { [weak self] in
            guard core.isCurrent(captured) else { return }
            let unconfirmed = core.restoreUnconfirmed(fans: ids)
            DispatchQueue.main.async {
                guard let self, core.isCurrent(captured) else { return }
                self.finishRestore(unconfirmedIDs: unconfirmed, attemptedIDs: ids, keepCurveMode: keepCurveMode)
            }
        }
    }

    public func selectMedium() {
        guard !isEmergencyRestoreInFlight else { return }
        guard mode != .unknown else { errorMessage = unconfirmedMessage; return }
        _ = request(target: .proportional(0.5), displayRPM: mediumRPM, mode: .medium)
    }

    public func selectHigh() {
        guard !isEmergencyRestoreInFlight else { return }
        guard mode != .unknown else { errorMessage = unconfirmedMessage; return }
        _ = request(target: .proportional(0.8), displayRPM: highRPM, mode: .high)
    }

    public func setManual(rpm: Double) {
        guard !isEmergencyRestoreInFlight else { return }
        guard mode != .unknown else { errorMessage = unconfirmedMessage; return }
        let ratio = maxRPM > 0 ? rpm / maxRPM : 0
        _ = request(target: .proportional(ratio), displayRPM: rpm, mode: .manual, delay: 0.35)
    }

    /// Kích hoạt chế độ Theo nhiệt (Smart Thermal Curve) — đi qua duy nhất đường đánh giá thống nhất trong `poll()`.
    public func selectCurve() {
        guard !shuttingDown, !isSleeping, !isEmergencyRestoreInFlight, isAvailable else { return }
        guard isHelperReady else {
            errorMessage = tr("Cần cập nhật helper để điều khiển quạt an toàn.", "Update the helper to control fans safely.")
            return
        }
        guard mode != .unknown else { errorMessage = unconfirmedMessage; return }
        // Only arm manual emergency-latch clear if the latch already existed before this tap (never clear an emergency observed during cancellation #636, #644, #689).
        let hadEmergencyLatchBeforeTap = emergencyOverheatLatch
        let observedEmergencyOnCancel = cancelPending()
        if hadEmergencyLatchBeforeTap && !observedEmergencyOnCancel {
            pendingManualLatchClear = true
        }
        autoCurveEnabled = true
        if persistPreferences {
            FanCurveProfile.saveAutoCurveEnabled(true, to: defaults)
        }
        curveWriteBackoffUntil = 0
        mode = .curve
        errorMessage = nil
        forceCurveReapply = true
        allowEarlyCoolRelease = false
        needsCurveReconcile = true
        syncPolling()
        poll()
    }

    private func shouldClearEntryFloor(from oldProfile: FanCurveProfile, to newProfile: FanCurveProfile) -> Bool {
        guard let currentTemp = lastCurveTempC else { return true }
        let oldTarget = oldProfile.activeTargetPercent(forTempC: currentTemp)
        let newTarget = newProfile.activeTargetPercent(forTempC: currentTemp)
        if newTarget < oldTarget - 0.01 { return true }
        if newProfile.systemWhenCool && newProfile.startTempC > oldProfile.startTempC && currentTemp <= newProfile.startTempC {
            return true
        }
        return false
    }

    public func updateCurveNode(id: UUID, tempC: Double? = nil, speedPercent: Double? = nil) {
        let oldProfile = curveProfile
        var nodes = oldProfile.nodes
        guard let idx = nodes.firstIndex(where: { $0.id == id }) else { return }
        if let tempC {
            let minBound = idx > 0 ? nodes[idx - 1].tempC + 1.0 : FanCurveNode.minTempC
            let maxBound = idx + 1 < nodes.count ? nodes[idx + 1].tempC - 1.0 : FanCurveNode.maxTempC
            let clean = tempC.isFinite ? tempC.rounded() : nodes[idx].tempC
            nodes[idx].tempC = min(max(clean, minBound), max(minBound, maxBound))
        }
        if let speedPercent {
            let minSpeed = idx > 0 ? nodes[idx - 1].speedPercent : 0.0
            let maxSpeed = idx + 1 < nodes.count ? nodes[idx + 1].speedPercent : 100.0
            let clean = speedPercent.isFinite ? speedPercent : nodes[idx].speedPercent
            nodes[idx].speedPercent = min(max(clean, minSpeed), max(minSpeed, maxSpeed))
        }
        let newProfile = FanCurveProfile(
            source: oldProfile.source,
            nodes: nodes,
            systemWhenCool: oldProfile.systemWhenCool
        )
        if shouldClearEntryFloor(from: oldProfile, to: newProfile) {
            curveProfileGeneration &+= 1
            curveEntryActualFloor = [:]
            curvePeakTempSinceEntryC = nil
        }
        curveProfile = newProfile
        let raisedStartTemp = newProfile.startTempC > oldProfile.startTempC
        triggerCurveReconcileIfActive(allowEarlyRelease: raisedStartTemp)
    }

    public func setCurveSource(_ source: FanThermalSource) {
        guard curveProfile.source != source else { return }
        curveProfile.source = source
        triggerCurveReconcileIfActive(allowEarlyRelease: false)
    }

    public func setCurveSystemWhenCool(_ enabled: Bool) {
        guard curveProfile.systemWhenCool != enabled else { return }
        curveProfile.systemWhenCool = enabled
        if !enabled || lastCurveTempC == nil || lastCurveTempC! <= curveProfile.startTempC {
            // Switching to continuous control (or enabling cool-release when currently <= startTempC) invalidates System-entry floor (#601, #626, #682).
            curveProfileGeneration &+= 1
            curveEntryActualFloor = [:]
            curvePeakTempSinceEntryC = nil
        }
        triggerCurveReconcileIfActive(allowEarlyRelease: enabled)
    }

    public func resetCurveToDefault() {
        let oldProfile = curveProfile
        let newProfile = FanCurveProfile.defaultProfile
        if shouldClearEntryFloor(from: oldProfile, to: newProfile) {
            curveProfileGeneration &+= 1
            curveEntryActualFloor = [:]
            curvePeakTempSinceEntryC = nil
        }
        curveProfile = newProfile
        let allowsEarly = (!oldProfile.systemWhenCool && newProfile.systemWhenCool) || (newProfile.startTempC > oldProfile.startTempC)
        triggerCurveReconcileIfActive(allowEarlyRelease: allowsEarly)
    }

    private func triggerCurveReconcileIfActive(allowEarlyRelease: Bool) {
        guard mode == .curve else { return }
        curveWriteBackoffUntil = 0
        forceCurveReapply = true
        if allowEarlyRelease { allowEarlyCoolRelease = true }
        needsCurveReconcile = true
        syncPolling()
        poll()
    }

    /// Bộ tính mục tiêu thống nhất cho chế độ Theo nhiệt:
    /// kết hợp đường cong đơn điệu, sàn nóng 80% (trễ 95°C/92°C), sàn tốc độ vào từ macOS khi đang tăng nhiệt,
    /// và bảo toàn tốc độ nhanh hơn đã xác minh khi đỉnh ≥ 95°C.
    private func resolveCurveTargets(
        channels list: [FanChannel],
        sample: FanThermalSample,
        srcTemp: Double,
        extraEntryFloor: [Int: Int] = [:],
        updateHotFloorLatch: Bool = true
    ) -> (map: [Int: Int], effectivePercent: Double)? {
        guard !list.isEmpty, list.allSatisfy(\.hasValidRange) else { return nil }
        let useHotFloor: Bool
        if updateHotFloorLatch {
            if sample.peak >= FanControlCore.lowSpeedMaxSafeTempC {
                hotFloorLatched = true
            } else if sample.peak <= FanControlCore.hotFloorReleaseTempC {
                hotFloorLatched = false
            }
            useHotFloor = hotFloorLatched
        } else {
            useHotFloor = hotFloorLatched || sample.peak >= FanControlCore.lowSpeedMaxSafeTempC
        }
        let basePercent = curveProfile.activeTargetPercent(forTempC: srcTemp)
        let effectivePercent = useHotFloor ? max(basePercent, 80.0) : basePercent
        // Preserve verified hot target strictly at >= 95°C; between 92.1..94.9°C (useHotFloor), allow proportional
        // cooling step-down capped to <= 180 RPM below live actual per step so physical fan inertia never trips target < actual - 200 (#615).
        let preserveLiveHotTarget = (sample.peak >= FanControlCore.lowSpeedMaxSafeTempC) && !hasAppliedTargetDrift(channels: list)
        let smoothHotBandStepDown = useHotFloor && sample.peak < FanControlCore.lowSpeedMaxSafeTempC
        var map: [Int: Int] = [:]
        for ch in list {
            var desired = ch.maximum * effectivePercent / 100.0
            if let floor = curveEntryActualFloor[ch.id] {
                desired = max(desired, Double(floor))
            }
            if let extra = extraEntryFloor[ch.id] {
                desired = max(desired, Double(extra))
            }
            if preserveLiveHotTarget, ch.manual == true, let hwTarget = ch.target, hwTarget.isFinite {
                desired = max(desired, min(hwTarget, ch.maximum))
            } else if smoothHotBandStepDown, ch.manual == true, let ac = ch.actual, ac.isFinite {
                // Step down by up to 190 RPM below live actual (safely inside -200 RPM safety bound while avoiding 175-179 RPM stall #699, #723).
                let cappedDrop = min(ac, ch.maximum) - 190.0
                if desired < cappedDrop {
                    desired = max(desired, cappedDrop)
                }
            }
            map[ch.id] = Int(min(max(desired.rounded(), ch.minimum), ch.maximum))
        }
        return (map, effectivePercent)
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

    @discardableResult
    private func cancelPending() -> Bool {
        pendingApply?.cancel(); pendingApply = nil
        pendingDesiredMode = nil
        // Single place holding cancellation engagement transition (#634, #640, #646, #706, #715):
        // clear isCurveEngaged AND stale appliedTargets whenever an already-dispatched hardware write is cancelled,
        // while preserving engagement on pre-dispatch debounces (#628).
        if pendingWriteStartedHardware {
            isCurveEngaged = false
            appliedTargets = [:]
        }
        pendingWriteStartedHardware = false
        isBusy = false
        manualRequested = false
        let transition = core.beginTransition()
        token = transition.token
        if !transition.previousClaimedIDs.isEmpty {
            overriddenFanIDs.formUnion(transition.previousClaimedIDs)
        }
        if transition.observedEmergency {
            emergencyOverheatLatch = true
            safetyTripped = true
            safetyTripCause = .overheating
            pendingManualLatchClear = false
        }
        return transition.observedEmergency
    }

    @discardableResult
    private func request(
        target: FanTargetSpec,
        displayRPM: Double,
        mode desired: Mode,
        delay: TimeInterval = 0,
        pendingCurvePercent: Double? = nil,
        floorToLiveActual: Bool = false
    ) -> Bool {
        guard !shuttingDown, !isSleeping, !isEmergencyRestoreInFlight, isAvailable, target.isValid, displayRPM.isFinite else { return false }
        guard isHelperReady else {
            errorMessage = tr("Cần cập nhật helper để điều khiển quạt an toàn.", "Update the helper to control fans safely.")
            return false
        }
        guard mode != .unknown else { errorMessage = unconfirmedMessage; return false }
        // Refuse replacement writes that omit previously owned fans until those fans are restored.
        if !overriddenFanIDs.isEmpty && !overriddenFanIDs.isSubset(of: Set(channels.map(\.id))) {
            selectSystemInternal(userInitiated: false, keepCurveMode: desired == .curve, explicitIDs: Array(overriddenFanIDs).sorted())
            return false
        }
        let hadActiveOverride = !overriddenFanIDs.isEmpty || (mode != .system && !(mode == .curve && !isCurveEngaged))
        let capturedProfileGen = curveProfileGeneration
        let expectedOwned: [Int: Int]? = (desired == .curve && !floorToLiveActual && !appliedTargets.isEmpty) ? appliedTargets : nil
        if desired != .curve {
            pendingManualLatchClear = false
        }
        cancelPending()
        let captured = token, snapshot = channels, core = self.core
        let snapshotIDs = snapshot.map(\.id)
        manualRequested = true
        pendingDesiredMode = desired
        pendingWriteStartedHardware = false
        isBusy = true
        errorMessage = nil
        hasTransientSafetyWarning = false
        transientSafetyWarningMessage = nil
        waitingSensorUnavailable = false
        syncPolling()
        let enforceHotFloor = (desired == .curve)
        final class CurveAdjustmentBox: @unchecked Sendable {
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
        let adjBox = CurveAdjustmentBox()
        let work = DispatchWorkItem { [weak self] in
            guard let self, core.isCurrent(captured) else { return }
            self.pendingWriteStartedHardware = true
            if !floorToLiveActual {
                self.overriddenFanIDs.formUnion(snapshotIDs)
            }
            let rollbackIDs = floorToLiveActual ? [] : Array(self.overriddenFanIDs).sorted()
            self.queue.async { [weak self] in
                let result = core.apply(
                    target: target,
                    channels: snapshot,
                    token: captured,
                    rollbackIDs: rollbackIDs,
                    floorToLiveActual: floorToLiveActual,
                    enforceHotBoostFloor: enforceHotFloor,
                    expectedOwnedTargets: expectedOwned,
                    onBoostAdjustments: { raised, hot in adjBox.set(raised, hot) }
                )
                DispatchQueue.main.async {
                    guard let self, core.isCurrent(captured) else { return }
                    let observedEmergencyDuringWrite = core.consumeObservedEmergencyOverheat()
                    self.pendingApply = nil
                    self.pendingDesiredMode = nil
                    self.pendingWriteStartedHardware = false
                    self.manualRequested = false
                    self.isBusy = false
                    appLog("FanControl: operation=\(captured) mode=\(desired) result=\(result)")
                    switch result {
                    case let .applied(targets):
                        core.clearClaimedIfCurrent(captured)
                        self.curveHotFloorRetryCount = 0
                        self.mode = desired
                        self.appliedTargets = targets
                        self.overriddenFanIDs.formUnion(targets.keys)
                        self.safetyTripped = false
                        self.safetyTripCause = nil
                        self.missingSensorTripFromCurve = false
                        self.emergencyOverheatLatch = false
                        self.pendingManualLatchClear = false
                        self.hasTransientSafetyWarning = false
                        self.transientSafetyWarningMessage = nil
                        self.waitingSensorUnavailable = false
                        if desired == .curve {
                            self.isCurveEngaged = true
                            let (raisedByActual, activatedHot) = adjBox.get()
                            // Ignore entry-floor callbacks invalidated by a subsequent floor-clearing edit (#626, #656, #668).
                            if floorToLiveActual && self.curveProfileGeneration == capturedProfileGen && self.curvePeakTempSinceEntryC != nil {
                                for (id, actualRPM) in raisedByActual {
                                    self.curveEntryActualFloor[id] = max(self.curveEntryActualFloor[id] ?? 0, actualRPM)
                                }
                            }
                            if activatedHot {
                                self.hotFloorLatched = true
                            }
                            if let pct = pendingCurvePercent {
                                // Store uniform effective curve percent before per-channel entry floors to prevent deadband spam (#586).
                                self.lastAppliedCurvePercent = activatedHot ? max(pct, 80.0) : pct
                            }
                        } else {
                            self.isCurveEngaged = false
                            // Clear in-memory autoCurveEnabled without modifying UserDefaults so fixed modes yield cleanly
                            // on safety trip/external mutation while preserving persisted Theo nhiệt across wake/relaunch (#578, #587, #598).
                            self.autoCurveEnabled = false
                            self.curveEntryActualFloor = [:]
                            self.curvePeakTempSinceEntryC = nil
                            self.hotFloorLatched = false
                            self.lastAppliedCurvePercent = nil
                        }
                        let verifiedRPM: Double
                        if let firstID = self.channels.first?.id, let verified = targets[firstID] {
                            verifiedRPM = Double(verified)
                        } else if let anyVerified = targets.values.first {
                            verifiedRPM = Double(anyVerified)
                        } else {
                            verifiedRPM = displayRPM.rounded()
                        }
                        self.targetRPM = min(max(verifiedRPM, self.minRPM), self.maxRPM)
                    case .automatic:
                        // External controller took manual control of an unwritten fan during System->Curve takeover -> yield cleanly (#604, #623, #645).
                        self.mode = .system; self.isCurveEngaged = false
                        self.autoCurveEnabled = false
                        self.pendingManualLatchClear = false
                        self.waitingSensorUnavailable = false
                        self.appliedTargets = [:]; self.overriddenFanIDs = []; self.targetRPM = 0
                        self.curveEntryActualFloor = [:]; self.curvePeakTempSinceEntryC = nil
                        self.hotFloorLatched = false; self.lastAppliedCurvePercent = nil
                    case let .restoredAfterFailure(fan, reason):
                        self.mode = .system; self.isCurveEngaged = false
                        self.appliedTargets = [:]; self.overriddenFanIDs = []; self.targetRPM = 0
                        self.curveEntryActualFloor = [:]; self.curvePeakTempSinceEntryC = nil
                        self.hotFloorLatched = false; self.lastAppliedCurvePercent = nil
                        if desired == .curve || self.autoCurveEnabled {
                            self.curveWriteBackoffUntil = ProcessInfo.processInfo.systemUptime + 10
                        }
                        self.errorMessage = self.failureMessage(fan: fan, reason: reason)
                    case .missingSensor:
                        self.mode = .system; self.isCurveEngaged = false
                        self.pendingManualLatchClear = false
                        self.appliedTargets = [:]; self.overriddenFanIDs = []; self.targetRPM = 0
                        self.curveEntryActualFloor = [:]; self.curvePeakTempSinceEntryC = nil
                        self.hotFloorLatched = false; self.lastAppliedCurvePercent = nil
                        if desired == .curve || self.autoCurveEnabled {
                            self.curveWriteBackoffUntil = ProcessInfo.processInfo.systemUptime + 10
                        }
                        if hadActiveOverride {
                            self.safetyTripped = true
                            self.safetyTripCause = .missingSensor
                            self.missingSensorTripFromCurve = (desired == .curve || self.mode == .curve || self.autoCurveEnabled)
                        } else {
                            // Keep missing-sensor warning out of temperature-refusal hasTransientSafetyWarning (#655).
                            self.waitingSensorUnavailable = true
                        }
                        self.errorMessage = tr("Không đọc được cảm biến nhiệt độ hoặc quạt. Đã trả quạt về Hệ thống.",
                                               "Temperature or fan sensors unavailable. Automatic control restored.")
                    case let .unsafeTemperature(isEmergency):
                        let emergency = isEmergency || observedEmergencyDuringWrite
                        self.isCurveEngaged = false
                        self.appliedTargets = [:]; self.overriddenFanIDs = []; self.targetRPM = 0
                        self.curveEntryActualFloor = [:]; self.curvePeakTempSinceEntryC = nil
                        self.lastAppliedCurvePercent = nil
                        // When peak crosses 95..104.9°C mid-write during a Curve write (< 80% target), immediately re-poll
                        // with hotFloorLatched preserved so 95°C/92°C hysteresis holds even if the retry samples 93°C (#691, #721).
                        if !emergency && desired == .curve && self.curveHotFloorRetryCount < 2 {
                            self.curveHotFloorRetryCount += 1
                            self.hotFloorLatched = true
                            self.mode = .curve
                            self.curveWriteBackoffUntil = 0
                            self.forceCurveReapply = true
                            self.needsCurveReconcile = true
                            self.errorMessage = nil
                        } else {
                            self.hotFloorLatched = false
                            self.mode = .system
                            if desired == .curve || self.autoCurveEnabled {
                                self.curveWriteBackoffUntil = ProcessInfo.processInfo.systemUptime + 10
                            }
                            let msg = tr("Nhiệt độ quá cao cho mức quạt đã chọn. Đã trả quạt về Hệ thống.",
                                         "Temperature is too high for the selected fan speed. Automatic control restored.")
                            if emergency {
                                // >= 105°C emergency detected during write always latches until < 80°C (#635, #641, #643).
                                self.emergencyOverheatLatch = true
                                self.safetyTripped = true
                                self.safetyTripCause = .overheating
                                self.missingSensorTripFromCurve = false
                                self.pendingManualLatchClear = false
                                self.hasTransientSafetyWarning = false
                                self.transientSafetyWarningMessage = nil
                            } else if hadActiveOverride && !(desired != .curve && self.autoCurveEnabled) {
                                self.safetyTripped = true
                                self.safetyTripCause = .overheating
                                self.missingSensorTripFromCurve = false
                            } else {
                                // Refused non-curve replacement (e.g. Medium at 95–104°C) while autoCurveEnabled stays transient so Curve recovers after backoff.
                                self.hasTransientSafetyWarning = true
                                self.transientSafetyWarningMessage = msg
                            }
                            self.errorMessage = msg
                        }
                    case let .unconfirmed(unrestoredIDs):
                        self.mode = .unknown; self.isCurveEngaged = false
                        self.overriddenFanIDs = Set(unrestoredIDs)
                        self.appliedTargets = [:]; self.targetRPM = 0
                        self.curveEntryActualFloor = [:]; self.curvePeakTempSinceEntryC = nil
                        self.hotFloorLatched = false; self.lastAppliedCurvePercent = nil
                        self.unknownRestoreRetryAt = ProcessInfo.processInfo.systemUptime + 10
                        if desired == .curve || self.autoCurveEnabled {
                            self.curveWriteBackoffUntil = ProcessInfo.processInfo.systemUptime + 10
                        }
                        self.errorMessage = self.unconfirmedMessage
                    case let .missingSensorUnconfirmed(unrestoredIDs):
                        self.mode = .unknown; self.isCurveEngaged = false
                        self.overriddenFanIDs = Set(unrestoredIDs)
                        self.appliedTargets = [:]; self.targetRPM = 0
                        self.curveEntryActualFloor = [:]; self.curvePeakTempSinceEntryC = nil
                        self.hotFloorLatched = false; self.lastAppliedCurvePercent = nil
                        self.safetyTripped = true
                        self.safetyTripCause = .missingSensor
                        self.pendingManualLatchClear = false
                        self.unknownRestoreRetryAt = ProcessInfo.processInfo.systemUptime + 10
                        if desired == .curve || self.autoCurveEnabled {
                            self.curveWriteBackoffUntil = ProcessInfo.processInfo.systemUptime + 10
                        }
                        self.errorMessage = self.unconfirmedMessage
                    case let .unsafeTemperatureUnconfirmed(isEmergency, unrestoredIDs):
                        let emergency = isEmergency || observedEmergencyDuringWrite
                        self.mode = .unknown; self.isCurveEngaged = false
                        self.overriddenFanIDs = Set(unrestoredIDs)
                        self.appliedTargets = [:]; self.targetRPM = 0
                        self.curveEntryActualFloor = [:]; self.curvePeakTempSinceEntryC = nil
                        self.hotFloorLatched = false; self.lastAppliedCurvePercent = nil
                        self.safetyTripped = true
                        self.safetyTripCause = .overheating
                        if emergency {
                            self.emergencyOverheatLatch = true
                            self.pendingManualLatchClear = false
                        }
                        self.unknownRestoreRetryAt = ProcessInfo.processInfo.systemUptime + 10
                        if desired == .curve || self.autoCurveEnabled {
                            self.curveWriteBackoffUntil = ProcessInfo.processInfo.systemUptime + 10
                        }
                        self.errorMessage = self.unconfirmedMessage
                    case let .externalTakeoverUnconfirmed(unrestoredIDs):
                        self.mode = .unknown; self.isCurveEngaged = false
                        self.autoCurveEnabled = false
                        self.pendingManualLatchClear = false
                        self.waitingSensorUnavailable = false
                        self.overriddenFanIDs = Set(unrestoredIDs)
                        self.appliedTargets = [:]; self.targetRPM = 0
                        self.curveEntryActualFloor = [:]; self.curvePeakTempSinceEntryC = nil
                        self.hotFloorLatched = false; self.lastAppliedCurvePercent = nil
                        self.unknownRestoreRetryAt = ProcessInfo.processInfo.systemUptime + 10
                        self.errorMessage = self.unconfirmedMessage
                    case .superseded: break
                    }
                    self.syncPolling()
                    if self.needsCurveReconcile && !self.isBusy && !self.pollInFlight {
                        self.poll()
                    }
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

    private func finishRestore(unconfirmedIDs: [Int], attemptedIDs: [Int], keepCurveMode: Bool = false) {
        let confirmed = unconfirmedIDs.isEmpty
        let confirmedSubset = Set(attemptedIDs).subtracting(unconfirmedIDs)
        isBusy = false; manualRequested = false; pendingDesiredMode = nil; targetRPM = 0; appliedTargets = [:]
        isCurveEngaged = false
        curveEntryActualFloor = [:]
        curvePeakTempSinceEntryC = nil
        hotFloorLatched = false
        lastAppliedCurvePercent = nil
        allowEarlyCoolRelease = false
        waitingSensorUnavailable = false
        if !keepCurveMode {
            pendingManualLatchClear = false
        }
        mode = confirmed ? (keepCurveMode ? .curve : .system) : .unknown
        if confirmed {
            overriddenFanIDs.subtract(attemptedIDs)
            if attemptedIDs.isEmpty { overriddenFanIDs = [] }
            confirmedAutoFanIDs.formUnion(attemptedIDs)
            if overriddenFanIDs.isEmpty && expectedRestoreFanIDs.isSubset(of: confirmedAutoFanIDs) {
                pendingStartupRestore = false
                expectedRestoreFanIDs = []
                if isHelperReady { helperProbeRetriesRemaining = 0 }
            }
            if !safetyTripped {
                errorMessage = nil
                hasTransientSafetyWarning = false
                transientSafetyWarningMessage = nil
            }
        } else {
            // Retain ONLY individually unconfirmed channels, releasing already-confirmed fans cleanly (#701).
            overriddenFanIDs.subtract(confirmedSubset)
            overriddenFanIDs.formUnion(unconfirmedIDs)
            confirmedAutoFanIDs.formUnion(confirmedSubset)
            unknownRestoreRetryAt = ProcessInfo.processInfo.systemUptime + 10
            errorMessage = unconfirmedMessage
        }
        syncPolling()
        if needsCurveReconcile && !isBusy && !pollInFlight {
            poll()
        }
    }

    public func installHelperIfNeeded() {
        guard !isHelperReady else { return }
        BatteryManager.shared.installHelper(enableBatteryProtection: false) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let shouldRestore = !self.overriddenFanIDs.isEmpty || self.pendingStartupRestore || !self.expectedRestoreFanIDs.isEmpty
                self.refreshHardware(restore: shouldRestore)
            }
        }
    }

    public func checkHelper() { refreshHardware(restore: false) }

    private func refreshHardware(restore: Bool) {
        let captured = token, core = self.core
        let ownedIDs = overriddenFanIDs
        let scopedExpectedIDs = expectedRestoreFanIDs
        let keepCurve = (mode == .curve)
        queue.async { [weak self] in
            let list = core.hardware.channels()
            let version: Int? = list.isEmpty ? nil : core.hardware.helperVersion()
            // Preserve scoped partial ownership across wake/helper-install/deferred restores instead of expanding to all visible fans (#693, #696),
            // while only attempting expected IDs that are currently present in `list` so partial wakes don't trip `.unknown` on absent fans.
            let visibleIDs = Set(list.map(\.id))
            let restoreIDs: [Int]
            if ownedIDs.isEmpty && scopedExpectedIDs.isEmpty {
                restoreIDs = list.map(\.id).sorted()
            } else {
                restoreIDs = Array(ownedIDs.union(scopedExpectedIDs.intersection(visibleIDs))).sorted()
            }
            let helperOK = (version ?? 0) >= PrivilegedHelper.requiredFanVersion
            let skippedUnownedNoHelperRestore = restore && !restoreIDs.isEmpty && !helperOK && ownedIDs.isEmpty
            let unconfirmed: [Int]?
            if restore && !restoreIDs.isEmpty {
                if skippedUnownedNoHelperRestore {
                    // Never fight an external controller's manual fan or loop .unknown when no helper is ready and HyperMac owns no fan.
                    unconfirmed = nil
                } else {
                    unconfirmed = core.restoreUnconfirmed(fans: restoreIDs)
                }
            } else {
                unconfirmed = nil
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
                if let unconfirmed {
                    self.finishRestore(unconfirmedIDs: unconfirmed, attemptedIDs: restoreIDs, keepCurveMode: keepCurve)
                }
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
        needsCurveReconcile = false
        let captured = token, core = self.core
        let needsSafety = needsSafetyMonitoring
        let nowBefore = ProcessInfo.processInfo.systemUptime
        let shouldProbeHelper = (needsHelperOrFanRecovery || needsStartupRestoreRecovery) && nowBefore >= helperProbeRetryAt
        let checkTransitionalAuto = (mode == .curve && !isCurveEngaged && !overriddenFanIDs.isEmpty)
        let ownedIDsForCheck = Array(overriddenFanIDs).sorted()
        queue.async { [weak self] in
            let list = core.hardware.channels()
            let probedVersion: Int? = (shouldProbeHelper && !list.isEmpty) ? core.hardware.helperVersion() : nil
            let sample = (needsSafety && !list.isEmpty) ? core.hardware.temperature() : nil
            let sampleNow = ProcessInfo.processInfo.systemUptime
            // Record fresh >= 105°C emergency observations on the hardware queue immediately so generation changes cannot drop them (#698).
            if let sample, sample.isFresh(at: sampleNow), sample.peak >= FanControlCore.highSpeedMaxSafeTempC {
                core.recordEmergencyOverheat()
            }
            let transitionalAutoConfirmed: Bool = checkTransitionalAuto && !ownedIDsForCheck.isEmpty
                ? core.hardware.autoIsConfirmed(fans: ownedIDsForCheck)
                : false
            DispatchQueue.main.async {
                guard let self else { return }
                self.pollInFlight = false
                defer {
                    self.syncPolling()
                    if self.needsCurveReconcile && !self.isBusy && !self.pollInFlight {
                        self.poll()
                    }
                }
                if core.consumeObservedEmergencyOverheat() {
                    self.emergencyOverheatLatch = true
                    self.pendingManualLatchClear = false
                    if self.isCurveEngaged || !self.overriddenFanIDs.isEmpty || self.mode != .system || self.autoCurveEnabled {
                        self.safetyTripped = true
                        self.safetyTripCause = .overheating
                        self.missingSensorTripFromCurve = false
                        if self.errorMessage == nil {
                            self.errorMessage = tr("Nhiệt độ đỉnh vượt ngưỡng an toàn (\(Int(FanControlCore.highSpeedMaxSafeTempC))°C): đang trả quạt về Hệ thống.",
                                                   "Peak temperature exceeded safety limit (\(Int(FanControlCore.highSpeedMaxSafeTempC))°C): restoring automatic control.")
                        }
                    }
                }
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

                // Complete deferred startup/wake restore ONLY for fans expected to be restored (never steal unowned external fans #658, #672).
                if self.isWaitingForSystem && !self.isBusy && !list.isEmpty {
                    let hasUnconfirmedFan = list.contains { !self.confirmedAutoFanIDs.contains($0.id) }
                    if self.pendingStartupRestore && ((self.isHelperReady && (hasUnconfirmedFan || self.expectedRestoreFanIDs.isEmpty)) || hadZeroFans) {
                        self.refreshHardware(restore: true)
                        return
                    }
                    let pendingManualIDs = list
                        .filter { $0.manual == true && self.expectedRestoreFanIDs.contains($0.id) && !self.confirmedAutoFanIDs.contains($0.id) }
                        .map(\.id)
                    if self.isHelperReady && !pendingManualIDs.isEmpty {
                        self.selectSystemInternal(userInitiated: false, keepCurveMode: self.mode == .curve, explicitIDs: pendingManualIDs)
                        return
                    }
                }

                guard needsSafety else { return }

                let validTelemetry = !list.isEmpty && list.allSatisfy { $0.hasValidRange && ($0.actual?.isFinite == true) && $0.manual != nil }
                let freshSample: FanThermalSample? = (sample?.isFresh(at: now) == true) ? sample : nil

                // State 1: Unconfirmed hardware restore -> bounded 10s retry scoped to owned unrestored fans only (#653, #658).
                if self.mode == .unknown {
                    if now >= self.unknownRestoreRetryAt {
                        self.unknownRestoreRetryAt = now + 10
                        let retryIDs = self.overriddenFanIDs.isEmpty ? nil : Array(self.overriddenFanIDs).sorted()
                        self.selectSystemInternal(userInitiated: false, keepCurveMode: false, explicitIDs: retryIDs)
                    }
                    return
                }

                // State 2: Transitional Curve handoff (e.g. switched from High/Medium/Manual or cancelled in-flight write to Curve).
                if self.mode == .curve && !self.isCurveEngaged && !self.overriddenFanIDs.isEmpty {
                    let ownedPresent = list.filter { self.overriddenFanIDs.contains($0.id) }
                    let allOwnedPresent = self.overriddenFanIDs.isSubset(of: Set(list.map(\.id)))
                    // Exclude any owned fan externally mutated (manual == true with drifted target vs appliedTargets) from State 2 restores (#713).
                    let state2ExternalMutated: Set<Int> = Set(ownedPresent.filter { ch in
                        guard ch.manual == true, let applied = self.appliedTargets[ch.id],
                              let hwT = ch.target, hwT.isFinite else { return false }
                        return abs(Int(hwT.rounded()) - applied) > 5
                    }.map(\.id))
                    let safeOwnedIDs = Array(self.overriddenFanIDs.subtracting(state2ExternalMutated)).sorted()
                    // Only clear reserved ownership into State 3 when full automatic-control check confirms all owned fans (#627, #658).
                    if validTelemetry && transitionalAutoConfirmed && allOwnedPresent && ownedPresent.allSatisfy({ $0.manual == false }) {
                        self.overriddenFanIDs = []
                        self.appliedTargets = [:]
                    } else {
                        // Check fresh >= 105°C emergency FIRST before telemetry or rollback checks (#666).
                        if let freshSample, freshSample.peak >= FanControlCore.highSpeedMaxSafeTempC {
                            self.pendingManualLatchClear = false
                            self.lastCurveTempC = freshSample.temperature(for: self.curveProfile.source)
                            self.safetyTripped = true
                            self.safetyTripCause = .overheating
                            self.missingSensorTripFromCurve = false
                            self.emergencyOverheatLatch = true
                            if !state2ExternalMutated.isEmpty {
                                self.overriddenFanIDs = Set(safeOwnedIDs)
                            }
                            self.selectSystemInternal(userInitiated: false, keepCurveMode: true, explicitIDs: safeOwnedIDs)
                            self.errorMessage = tr("Nhiệt độ đỉnh \(Int(freshSample.peak.rounded()))°C vượt ngưỡng an toàn (\(Int(FanControlCore.highSpeedMaxSafeTempC))°C): đang trả quạt về Hệ thống.",
                                                   "Peak temperature \(Int(freshSample.peak.rounded()))°C exceeded safety limit (\(Int(FanControlCore.highSpeedMaxSafeTempC))°C): restoring automatic control.")
                            return
                        }
                        // Yield if an external controller already mutated an owned fan while in transitional State 2 (#713).
                        if !state2ExternalMutated.isEmpty {
                            self.autoCurveEnabled = false
                            self.pendingManualLatchClear = false
                            self.overriddenFanIDs = Set(safeOwnedIDs)
                            self.selectSystemInternal(userInitiated: false, keepCurveMode: false, explicitIDs: safeOwnedIDs)
                            return
                        }
                        guard validTelemetry, allOwnedPresent, let freshSample,
                              let srcTemp = freshSample.temperature(for: self.curveProfile.source) else {
                            self.pendingManualLatchClear = false
                            self.lastCurveTempC = nil
                            self.safetyTripped = true
                            self.safetyTripCause = .missingSensor
                            self.missingSensorTripFromCurve = true
                            self.selectSystemInternal(userInitiated: false, keepCurveMode: true, explicitIDs: safeOwnedIDs)
                            self.errorMessage = tr("Mất dữ liệu cảm biến nhiệt độ hoặc quạt: đang trả quạt về Hệ thống.",
                                                   "Missing temperature or fan sensor data: restoring automatic control.")
                            return
                        }
                        self.lastCurveTempC = srcTemp
                        // Consume explicit Theo nhiệt tap against fresh < 105°C sample BEFORE any internal rollback retry (#660, #678).
                        if self.pendingManualLatchClear {
                            self.pendingManualLatchClear = false
                            self.emergencyOverheatLatch = false
                            self.safetyTripped = false
                            self.safetyTripCause = nil
                            self.missingSensorTripFromCurve = false
                            self.hasTransientSafetyWarning = false
                            self.transientSafetyWarningMessage = nil
                            self.errorMessage = nil
                        }
                        if freshSample.peak < FanControlCore.recoveryTempC {
                            self.emergencyOverheatLatch = false
                        }
                        // Never enter manual handoff (floorToLiveActual: false) when any owned fan is automatic (unconfirmed Ftst or partial rollback #638, #647).
                        if ownedPresent.contains(where: { $0.manual == false }) {
                            self.selectSystemInternal(userInitiated: false, keepCurveMode: true, explicitIDs: safeOwnedIDs)
                            return
                        }
                        // Never overwrite unowned fans (external manual or fast automatic) via partial-owned handoff (#677, #686).
                        let unownedFans = list.filter { !self.overriddenFanIDs.contains($0.id) }
                        if !unownedFans.isEmpty {
                            if unownedFans.contains(where: { $0.manual == true }) {
                                self.autoCurveEnabled = false
                                self.pendingManualLatchClear = false
                                self.selectSystemInternal(userInitiated: false, keepCurveMode: false, explicitIDs: safeOwnedIDs)
                            } else {
                                self.selectSystemInternal(userInitiated: false, keepCurveMode: true, explicitIDs: safeOwnedIDs)
                            }
                            return
                        }
                        // Never bypass an active >=105°C emergency overheat latch before 80°C recovery (#630, #644).
                        if self.emergencyOverheatLatch {
                            self.selectSystemInternal(userInitiated: false, keepCurveMode: true, explicitIDs: safeOwnedIDs)
                            return
                        }
                        if freshSample.peak >= FanControlCore.lowSpeedMaxSafeTempC {
                            self.hotFloorLatched = true
                        } else if freshSample.peak <= FanControlCore.hotFloorReleaseTempC {
                            self.hotFloorLatched = false
                        }
                        let hotOverride = (freshSample.peak >= FanControlCore.lowSpeedMaxSafeTempC) || self.hotFloorLatched
                        let shouldEngage = !self.curveProfile.systemWhenCool || hotOverride || srcTemp > self.curveProfile.startTempC
                        self.forceCurveReapply = false
                        self.allowEarlyCoolRelease = false
                        if !shouldEngage {
                            self.selectSystemInternal(userInitiated: false, keepCurveMode: true, explicitIDs: safeOwnedIDs)
                            return
                        }
                        self.curveEntryActualFloor = [:]
                        self.curvePeakTempSinceEntryC = nil
                        if let resolved = self.resolveCurveTargets(channels: list, sample: freshSample, srcTemp: srcTemp, updateHotFloorLatch: true) {
                            let display = Double(resolved.map[list[0].id] ?? Int(self.rpm(forPercent: resolved.effectivePercent)))
                            if self.request(
                                target: .perChannel(resolved.map),
                                displayRPM: display,
                                mode: .curve,
                                pendingCurvePercent: resolved.effectivePercent,
                                floorToLiveActual: false
                            ) {
                                return
                            }
                        }
                        self.selectSystemInternal(userInitiated: false, keepCurveMode: true, explicitIDs: safeOwnedIDs)
                        return
                    }
                }

                // State 3: Waiting in System (`.system` OR idle `.curve` with `!isCurveEngaged && overriddenFanIDs.isEmpty`).
                if self.isWaitingForSystem {
                    if !self.overriddenFanIDs.isEmpty {
                        self.selectSystemInternal(userInitiated: false, keepCurveMode: self.mode == .curve, explicitIDs: Array(self.overriddenFanIDs).sorted())
                        return
                    }
                    // Yield cleanly before ANY automatic takeover if an external controller holds ANY manual fan not pending wake/startup restore (#604, #672, #677, #686).
                    if (self.mode == .curve || self.autoCurveEnabled) && !self.pendingStartupRestore
                        && list.contains(where: { $0.manual == true && !self.expectedRestoreFanIDs.contains($0.id) }) {
                        // Clear recovered .missingSensor warning before yielding when valid telemetry is present (#702).
                        let recoveredSensorTrip = validTelemetry && freshSample != nil
                            && self.safetyTripped && self.safetyTripCause == .missingSensor && !self.emergencyOverheatLatch
                        if recoveredSensorTrip {
                            self.safetyTripped = false
                            self.safetyTripCause = nil
                        }
                        self.autoCurveEnabled = false
                        self.mode = .system
                        self.forceCurveReapply = false
                        self.allowEarlyCoolRelease = false
                        self.pendingManualLatchClear = false
                        if self.waitingSensorUnavailable || recoveredSensorTrip {
                            self.waitingSensorUnavailable = false
                            if self.hasTransientSafetyWarning {
                                self.errorMessage = self.transientSafetyWarningMessage
                            } else if !self.safetyTripped {
                                self.errorMessage = nil
                            }
                        }
                        return
                    }
                    guard validTelemetry, let freshSample else {
                        self.pendingManualLatchClear = false
                        if self.mode == .curve || self.autoCurveEnabled {
                            // Clear stale displayed temperature and track waiting missing-sensor warning separately (#608, #618, #622, #631).
                            self.lastCurveTempC = nil
                            self.waitingSensorUnavailable = true
                            if !self.safetyTripped {
                                self.errorMessage = tr("Không đọc được cảm biến nhiệt độ hoặc quạt.",
                                                       "Temperature or fan sensors unavailable.")
                            }
                            self.forceCurveReapply = false
                            self.allowEarlyCoolRelease = false
                        }
                        return
                    }
                    if let srcTemp = freshSample.temperature(for: self.curveProfile.source) {
                        self.lastCurveTempC = srcTemp
                    }
                    var clearedWarningState = false
                    if (self.mode == .curve || self.autoCurveEnabled || self.missingSensorTripFromCurve)
                        && self.safetyTripped
                        && self.safetyTripCause == .missingSensor
                        && !self.emergencyOverheatLatch {
                        self.safetyTripped = false
                        self.safetyTripCause = nil
                        self.missingSensorTripFromCurve = false
                        clearedWarningState = true
                    }
                    if self.waitingSensorUnavailable {
                        self.waitingSensorUnavailable = false
                        clearedWarningState = true
                    }
                    if freshSample.peak <= FanControlCore.hotFloorReleaseTempC {
                        self.hotFloorLatched = false
                        self.curveHotFloorRetryCount = 0
                    }
                    if freshSample.peak < FanControlCore.lowSpeedMaxSafeTempC && self.hasTransientSafetyWarning {
                        self.hasTransientSafetyWarning = false
                        self.transientSafetyWarningMessage = nil
                        clearedWarningState = true
                    }
                    if clearedWarningState {
                        if self.hasTransientSafetyWarning {
                            self.errorMessage = self.transientSafetyWarningMessage
                        } else if !self.safetyTripped {
                            self.errorMessage = nil
                        }
                    }
                    if freshSample.peak < FanControlCore.recoveryTempC && (self.safetyTripped || self.emergencyOverheatLatch) {
                        self.safetyTripped = false
                        self.safetyTripCause = nil
                        self.missingSensorTripFromCurve = false
                        self.emergencyOverheatLatch = false
                        self.hasTransientSafetyWarning = false
                        self.transientSafetyWarningMessage = nil
                        self.errorMessage = nil
                    }

                    // Single recovery entry into waiting Curve from System (startup, wake, helper install, .unknown recovery, write backoff).
                    if self.mode == .system
                        && self.autoCurveEnabled
                        && self.isHelperReady
                        && !self.pendingStartupRestore
                        && self.expectedRestoreFanIDs.isSubset(of: self.confirmedAutoFanIDs)
                        && now >= self.curveWriteBackoffUntil {
                        self.mode = .curve
                    }

                    // Evaluate waiting Curve engagement (gate automatic re-entry only on >=105°C emergencyOverheatLatch).
                    if self.mode == .curve && self.isHelperReady && now >= self.curveWriteBackoffUntil,
                       let srcTemp = freshSample.temperature(for: self.curveProfile.source) {
                        let userForced = self.forceCurveReapply
                        self.forceCurveReapply = false
                        self.allowEarlyCoolRelease = false
                        if freshSample.peak >= FanControlCore.highSpeedMaxSafeTempC {
                            self.emergencyOverheatLatch = true
                            self.pendingManualLatchClear = false
                            // Surface the emergency lockout in the UI for waiting Curve too so users know why Curve stays idle until < 80°C (#710, #725).
                            let msg = tr("Nhiệt độ đỉnh \(Int(freshSample.peak.rounded()))°C vượt ngưỡng an toàn (\(Int(FanControlCore.highSpeedMaxSafeTempC))°C): đang trả quạt về Hệ thống.",
                                         "Peak temperature \(Int(freshSample.peak.rounded()))°C exceeded safety limit (\(Int(FanControlCore.highSpeedMaxSafeTempC))°C): restoring automatic control.")
                            self.safetyTripped = true
                            self.safetyTripCause = .overheating
                            self.missingSensorTripFromCurve = false
                            self.errorMessage = msg
                            if userForced {
                                self.hasTransientSafetyWarning = true
                                self.transientSafetyWarningMessage = msg
                            }
                            return
                        }
                        if self.pendingManualLatchClear {
                            self.pendingManualLatchClear = false
                            self.emergencyOverheatLatch = false
                            self.safetyTripped = false
                            self.safetyTripCause = nil
                            self.missingSensorTripFromCurve = false
                            self.hasTransientSafetyWarning = false
                            self.transientSafetyWarningMessage = nil
                            self.errorMessage = nil
                        }
                        guard !self.emergencyOverheatLatch else { return }
                        let hotOverride = (freshSample.peak >= FanControlCore.lowSpeedMaxSafeTempC) || self.hotFloorLatched
                        let shouldEngage = !self.curveProfile.systemWhenCool || hotOverride || srcTemp > self.curveProfile.startTempC
                        if shouldEngage,
                           let probeResolved = self.resolveCurveTargets(
                               channels: list,
                               sample: freshSample,
                               srcTemp: srcTemp,
                               updateHotFloorLatch: false
                           ) {
                            let needsSpeedup = !self.curveProfile.systemWhenCool || list.contains { ch in
                                guard let want = probeResolved.map[ch.id] else { return false }
                                return Double(want) > min(ch.actual ?? 0, ch.maximum) + 50
                            }
                            if needsSpeedup {
                                // State 3 always takes over automatic fans from macOS (any manual fan yielded above): always floorToLiveActual = true (#599, #677).
                                var entryFloor: [Int: Int] = [:]
                                for ch in list {
                                    if let ac = ch.actual, ac.isFinite {
                                        entryFloor[ch.id] = Int(min(ac, ch.maximum).rounded())
                                    }
                                }
                                self.curveEntryActualFloor = entryFloor
                                self.curvePeakTempSinceEntryC = srcTemp
                                if let finalResolved = self.resolveCurveTargets(
                                    channels: list,
                                    sample: freshSample,
                                    srcTemp: srcTemp,
                                    extraEntryFloor: entryFloor,
                                    updateHotFloorLatch: true
                                ) {
                                    let display = Double(finalResolved.map[list[0].id] ?? Int(self.rpm(forPercent: finalResolved.effectivePercent)))
                                    _ = self.request(
                                        target: .perChannel(finalResolved.map),
                                        displayRPM: display,
                                        mode: .curve,
                                        pendingCurvePercent: finalResolved.effectivePercent,
                                        floorToLiveActual: true
                                    )
                                }
                            }
                        }
                    }
                    return
                }

                // State 4: Active override mode (`.medium`, `.high`, `.manual`, or engaged `.curve`).
                let ownedIDsList = Array(self.overriddenFanIDs).sorted()
                let ownedChannels = list.filter { self.appliedTargets[$0.id] != nil }
                let externallyChangedIDs = Set(ownedChannels.filter { ch in
                    if ch.manual == false { return true }
                    guard let applied = self.appliedTargets[ch.id], let hwTarget = ch.target, hwTarget.isFinite else { return false }
                    return abs(Int(hwTarget.rounded()) - applied) > 5
                }.map(\.id))
                let stillOwnedIDs = self.overriddenFanIDs.subtracting(externallyChangedIDs)
                let noVisibleExternalManual = !list.isEmpty && !list.contains(where: { $0.manual == true })

                // 1. Emergency over-temperature (>= 105°C OR active emergencyOverheatLatch from a cancelled poll #711, #716)
                //    ALWAYS runs first, restoring ONLY channels still owned (never overwriting an externally claimed fan #661, #695).
                if (freshSample?.peak ?? 0) >= FanControlCore.highSpeedMaxSafeTempC || self.emergencyOverheatLatch {
                    self.pendingManualLatchClear = false
                    if let freshSample {
                        self.lastCurveTempC = freshSample.temperature(for: self.curveProfile.source)
                    }
                    self.safetyTripped = true
                    self.safetyTripCause = .overheating
                    self.missingSensorTripFromCurve = false
                    self.emergencyOverheatLatch = true
                    let peakLabel = (freshSample?.peak ?? 0) >= FanControlCore.highSpeedMaxSafeTempC
                        ? "\(Int(freshSample!.peak.rounded()))°C "
                        : ""
                    let emergencyMsg = tr("Nhiệt độ đỉnh \(peakLabel)vượt ngưỡng an toàn (\(Int(FanControlCore.highSpeedMaxSafeTempC))°C): đang trả quạt về Hệ thống.",
                                          "Peak temperature \(peakLabel)exceeded safety limit (\(Int(FanControlCore.highSpeedMaxSafeTempC))°C): restoring automatic control.")
                    if noVisibleExternalManual {
                        self.selectSystemInternal(userInitiated: false, keepCurveMode: self.mode == .curve, explicitIDs: ownedIDsList)
                    } else if stillOwnedIDs.isEmpty {
                        self.isCurveEngaged = false
                        self.overriddenFanIDs = []
                        self.appliedTargets = [:]
                        self.targetRPM = 0
                        self.curveEntryActualFloor = [:]
                        self.curvePeakTempSinceEntryC = nil
                        self.hotFloorLatched = false
                        self.lastAppliedCurvePercent = nil
                        self.forceCurveReapply = false
                        self.allowEarlyCoolRelease = false
                        if self.mode != .curve { self.mode = .system }
                    } else {
                        self.overriddenFanIDs = stillOwnedIDs
                        self.selectSystemInternal(userInitiated: false, keepCurveMode: self.mode == .curve, explicitIDs: Array(stillOwnedIDs).sorted())
                    }
                    self.errorMessage = emergencyMsg
                    return
                }

                // 2. Check observable external mutation/reversion on owned channels BEFORE all-channel target validity (#629, #648).
                //    Preserve ownership of every non-changed owned fan (even if temporarily unreadable/absent #671, #679, #688),
                //    and never restore externally claimed fans (#667); if no visible fan is externally manual, restore owned IDs to clear Ftst (#673, #694).
                if !externallyChangedIDs.isEmpty {
                    self.autoCurveEnabled = false
                    self.safetyTripped = false
                    self.safetyTripCause = nil
                    self.waitingSensorUnavailable = false
                    self.pendingManualLatchClear = false
                    self.hasTransientSafetyWarning = false
                    self.transientSafetyWarningMessage = nil
                    if noVisibleExternalManual {
                        self.selectSystemInternal(userInitiated: false, keepCurveMode: false, explicitIDs: ownedIDsList)
                    } else if stillOwnedIDs.isEmpty {
                        self.mode = .system
                        self.isCurveEngaged = false
                        self.overriddenFanIDs = []
                        self.appliedTargets = [:]
                        self.targetRPM = 0
                        self.curveEntryActualFloor = [:]
                        self.curvePeakTempSinceEntryC = nil
                        self.hotFloorLatched = false
                        self.lastAppliedCurvePercent = nil
                        self.forceCurveReapply = false
                        self.allowEarlyCoolRelease = false
                        self.errorMessage = nil
                    } else {
                        self.overriddenFanIDs = stillOwnedIDs
                        self.selectSystemInternal(userInitiated: false, keepCurveMode: false, explicitIDs: Array(stillOwnedIDs).sorted())
                    }
                    return
                }

                // 3. Require complete telemetry for all visible channels before continuing active override control.
                let allOwnedPresent = self.overriddenFanIDs.isSubset(of: Set(list.map(\.id)))
                let validOverrideTelemetry = validTelemetry && allOwnedPresent && list.allSatisfy { $0.target?.isFinite == true }
                guard validOverrideTelemetry, let freshSample else {
                    self.lastCurveTempC = nil
                    self.safetyTripped = true
                    self.safetyTripCause = .missingSensor
                    self.missingSensorTripFromCurve = (self.mode == .curve || self.autoCurveEnabled)
                    self.selectSystemInternal(userInitiated: false, keepCurveMode: self.mode == .curve, explicitIDs: ownedIDsList)
                    self.errorMessage = tr("Mất dữ liệu cảm biến nhiệt độ hoặc quạt: đang trả quạt về Hệ thống.",
                                           "Missing temperature or fan sensor data: restoring automatic control.")
                    return
                }

                if let srcTemp = freshSample.temperature(for: self.curveProfile.source) {
                    self.lastCurveTempC = srcTemp
                }

                // 4. Reconcile newly discovered unowned fans without touching them (#605, #672).
                let hasNewUnownedFan = list.contains { self.appliedTargets[$0.id] == nil }
                if hasNewUnownedFan {
                    let unownedManual = list.contains { self.appliedTargets[$0.id] == nil && $0.manual == true }
                    if unownedManual {
                        self.autoCurveEnabled = false
                        self.pendingManualLatchClear = false
                        self.selectSystemInternal(userInitiated: false, keepCurveMode: false, explicitIDs: ownedIDsList)
                    } else {
                        self.selectSystemInternal(userInitiated: false, keepCurveMode: self.mode == .curve, explicitIDs: ownedIDsList)
                    }
                    return
                }

                let liveTargets = list.map { Int($0.target!.rounded()) }

                // Engaged Curve mode: smooth proportional ramp up/down + hot-floor step-up + cool release.
                if self.mode == .curve, let srcTemp = freshSample.temperature(for: self.curveProfile.source) {
                    // Update hotFloorLatched BEFORE checking release-to-System to prevent 94-95°C oscillation (#585);
                    // force reapply when hotFloorLatched clears at <= 92°C so targets within 3% still step down (#621).
                    if freshSample.peak >= FanControlCore.lowSpeedMaxSafeTempC {
                        self.hotFloorLatched = true
                    } else if freshSample.peak <= FanControlCore.hotFloorReleaseTempC {
                        if self.hotFloorLatched {
                            self.hotFloorLatched = false
                            self.forceCurveReapply = true
                        }
                    }

                    // Release to System only at <= releaseTempC, OR immediately when user explicitly raised startTempC / enabled systemWhenCool (#600, #607).
                    let canReleaseToSystem = self.curveProfile.systemWhenCool
                        && !self.hotFloorLatched
                        && freshSample.peak < FanControlCore.lowSpeedMaxSafeTempC
                        && (srcTemp <= self.curveProfile.releaseTempC || (self.allowEarlyCoolRelease && srcTemp <= self.curveProfile.startTempC))
                    self.allowEarlyCoolRelease = false
                    if canReleaseToSystem {
                        self.forceCurveReapply = false
                        self.selectSystemInternal(userInitiated: false, keepCurveMode: true, explicitIDs: ownedIDsList)
                        return
                    }

                    // Track peak temperature since entry and drop entry floor + force reapply once cooling so fans slow smoothly (#596, #601).
                    if let peakT = self.curvePeakTempSinceEntryC {
                        if srcTemp > peakT {
                            self.curvePeakTempSinceEntryC = srcTemp
                        } else if srcTemp < peakT - 1.0 && !self.curveEntryActualFloor.isEmpty {
                            self.curveEntryActualFloor = [:]
                            self.curvePeakTempSinceEntryC = nil
                            self.forceCurveReapply = true
                        }
                    }

                    let liveSafety = FanControlCore.evaluateThermalSafety(
                        sample: freshSample,
                        targets: liveTargets,
                        channels: list,
                        now: now,
                        isWriteCheck: false
                    )
                    let liveMeetsHotFloor = zip(list, liveTargets).allSatisfy { ch, t in
                        let hotMin = Int(min(max((ch.maximum * 0.80).rounded(), ch.minimum), ch.maximum))
                        return t >= hotMin - 5
                    }
                    let needsHotFloorStepUp = (freshSample.peak >= FanControlCore.lowSpeedMaxSafeTempC || self.hotFloorLatched)
                        && !liveMeetsHotFloor

                    if let resolved = self.resolveCurveTargets(
                        channels: list,
                        sample: freshSample,
                        srcTemp: srcTemp,
                        updateHotFloorLatch: true
                    ) {
                        let desiredList = list.compactMap { resolved.map[$0.id] }
                        let smoothStepDownNeeded = self.hotFloorLatched
                            && freshSample.peak < FanControlCore.lowSpeedMaxSafeTempC
                            && zip(list, desiredList).contains { ch, want in
                                guard let t = ch.target, t.isFinite else { return false }
                                return Int(t.rounded()) - want > 5
                            }
                        let shouldApply = self.forceCurveReapply
                            || FanCurveProfile.shouldApplyNewTarget(
                                currentPercent: self.lastAppliedCurvePercent,
                                desiredPercent: resolved.effectivePercent
                            )
                            || smoothStepDownNeeded
                            || liveSafety != .safe
                            || needsHotFloorStepUp

                        // Attempt safe replacement FIRST (including 91°C->97°C hot-floor step-up #593) before any fallback restore.
                        if shouldApply,
                           desiredList.count == list.count,
                           self.liveTargetsDiffer(channels: list, desiredMap: resolved.map),
                           FanControlCore.evaluateThermalSafety(
                               sample: freshSample,
                               targets: desiredList,
                               channels: list,
                               now: now,
                               isWriteCheck: true
                           ) == .safe {
                            let display = Double(resolved.map[list[0].id] ?? Int(self.rpm(forPercent: resolved.effectivePercent)))
                            if self.request(
                                target: .perChannel(resolved.map),
                                displayRPM: display,
                                mode: .curve,
                                pendingCurvePercent: resolved.effectivePercent
                            ) {
                                self.forceCurveReapply = false
                                return
                            }
                        }
                    }
                    self.forceCurveReapply = false

                    // If we could not apply a hot-floor step-up (e.g. helper unavailable) while peak >= 95°C, restore System safely.
                    if freshSample.peak >= FanControlCore.lowSpeedMaxSafeTempC && !liveMeetsHotFloor {
                        self.safetyTripped = true
                        self.safetyTripCause = .overheating
                        self.selectSystemInternal(userInitiated: false, keepCurveMode: true, explicitIDs: ownedIDsList)
                        self.errorMessage = tr("Nhiệt độ đỉnh \(Int(freshSample.peak.rounded()))°C vượt ngưỡng an toàn (\(Int(FanControlCore.lowSpeedMaxSafeTempC))°C): đang trả quạt về Hệ thống.",
                                               "Peak temperature \(Int(freshSample.peak.rounded()))°C exceeded safety limit (\(Int(FanControlCore.lowSpeedMaxSafeTempC))°C): restoring automatic control.")
                        return
                    }
                }

                // Shared live thermal safety verification for all active overrides.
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
                    if peak >= FanControlCore.highSpeedMaxSafeTempC || limit >= FanControlCore.highSpeedMaxSafeTempC {
                        self.emergencyOverheatLatch = true
                        self.pendingManualLatchClear = false
                    }
                    self.selectSystemInternal(userInitiated: false, keepCurveMode: self.mode == .curve, explicitIDs: ownedIDsList)
                    self.errorMessage = tr("Nhiệt độ đỉnh \(Int(peak.rounded()))°C vượt ngưỡng an toàn (\(Int(limit))°C): đang trả quạt về Hệ thống.",
                                           "Peak temperature \(Int(peak.rounded()))°C exceeded safety limit (\(Int(limit))°C): restoring automatic control.")
                } else if verdict == .missingSensor {
                    self.safetyTripped = true
                    self.safetyTripCause = .missingSensor
                    self.missingSensorTripFromCurve = (self.mode == .curve || self.autoCurveEnabled)
                    self.selectSystemInternal(userInitiated: false, keepCurveMode: self.mode == .curve, explicitIDs: ownedIDsList)
                    self.errorMessage = tr("Mất dữ liệu cảm biến nhiệt độ hoặc quạt: đang trả quạt về Hệ thống.",
                                           "Missing temperature or fan sensor data: restoring automatic control.")
                } else if freshSample.peak < FanControlCore.recoveryTempC && self.safetyTripped {
                    self.safetyTripped = false
                    self.safetyTripCause = nil
                    self.missingSensorTripFromCurve = false
                }
            }
        }
    }

    /// Drain older writes on the SAME queue before the final auto command. No callback waits on main.
    public func restoreSystemSync() {
        shuttingDown = true
        stopAndRestoreSync()
    }

    func clearWriteBackoffForTesting() {
        curveWriteBackoffUntil = 0
    }

    private func stopAndRestoreSync() {
        let savedExpectedTargets = appliedTargets
        cancelPending()
        isCurveEngaged = false
        curveEntryActualFloor = [:]
        curvePeakTempSinceEntryC = nil
        hotFloorLatched = false
        lastAppliedCurvePercent = nil
        allowEarlyCoolRelease = false
        waitingSensorUnavailable = false
        pendingManualLatchClear = false
        hasTransientSafetyWarning = false
        transientSafetyWarningMessage = nil
        appliedTargets = [:]
        pollTimer?.invalidate(); pollTimer = nil
        let core = self.core
        let ownedIDs = Array(overriddenFanIDs).sorted()
        let result: (unconfirmed: [Int], skipped: Bool) = queue.sync {
            // Only restore fans HyperMac actually owned/claimed, revalidating against live hardware so an external takeover
            // occurring between polls immediately before sleep/quit is never overwritten (#658, #667, #719).
            guard !ownedIDs.isEmpty else { return ([], true) }
            var restoreList = ownedIDs
            if !savedExpectedTargets.isEmpty {
                let liveChannels = core.hardware.channels()
                let liveByID = Dictionary(uniqueKeysWithValues: liveChannels.map { ($0.id, $0) })
                restoreList = ownedIDs.filter { id in
                    guard let exp = savedExpectedTargets[id], let ch = liveByID[id] else { return true }
                    if ch.manual == true, let hwT = ch.target, hwT.isFinite, abs(Int(hwT.rounded()) - exp) > 5 {
                        return false
                    }
                    return true
                }
            }
            guard !restoreList.isEmpty else { return ([], true) }
            return (core.restoreUnconfirmed(fans: restoreList), false)
        }
        isBusy = false; targetRPM = 0
        if result.skipped {
            overriddenFanIDs = []
            mode = .system
            return
        }
        mode = result.unconfirmed.isEmpty ? .system : .unknown
        overriddenFanIDs = Set(result.unconfirmed)
        if !result.unconfirmed.isEmpty {
            errorMessage = unconfirmedMessage; appLog("⚠️ FanControl: chưa xác nhận trả quạt về tự động.")
        }
    }

    @objc func willSleep() {
        cancelPending()
        let preSleepOwned = overriddenFanIDs
        let hadScopedPending = !preSleepOwned.isEmpty || pendingStartupRestore || !expectedRestoreFanIDs.isEmpty
        if !preSleepOwned.isEmpty {
            expectedRestoreFanIDs.formUnion(preSleepOwned)
        }
        isSleeping = true
        stopAndRestoreSync()
        // If all owned fans were confirmed automatic before sleep (and no pending startup restore remains), skip wake restore;
        // if a partial subset failed restore before sleep, preserve ONLY that unconfirmed subset for wake (#693, #696).
        if !overriddenFanIDs.isEmpty {
            expectedRestoreFanIDs = overriddenFanIDs
            skipNextWakeRestore = false
        } else if !hadScopedPending || (!pendingStartupRestore && expectedRestoreFanIDs.isSubset(of: preSleepOwned)) {
            expectedRestoreFanIDs = []
            skipNextWakeRestore = true
        } else {
            skipNextWakeRestore = false
        }
    }

    @objc func didWake() {
        isSleeping = false
        if persistPreferences {
            // Reload persisted Theo nhiệt preference using the startup default (true on fresh install) so temporary High/Medium resumes after wake (#578, #624).
            autoCurveEnabled = FanCurveProfile.loadAutoCurveEnabled(from: defaults, defaultValue: defaultAutoCurveOnStart)
        }
        let shouldRestore = !skipNextWakeRestore
        skipNextWakeRestore = false
        if shouldRestore {
            // Only expand to all visible channels when no scoped partial ownership exists (#693, #696).
            if expectedRestoreFanIDs.isEmpty && overriddenFanIDs.isEmpty {
                expectedRestoreFanIDs.formUnion(channels.map(\.id))
            } else {
                expectedRestoreFanIDs.formUnion(overriddenFanIDs)
            }
            confirmedAutoFanIDs = []
            pendingStartupRestore = true
            if wasHelperReady || core.hardware.isHelperBinaryPresent {
                helperProbeRetriesRemaining = 5
                helperProbeRetryAt = 0
            }
            refreshHardware(restore: true)
        } else {
            // HyperMac owned zero unconfirmed fans before sleep: refresh without overwriting external fans (#674).
            refreshHardware(restore: false)
        }
    }

    nonisolated static func parseFloat(_ text: String) -> Double {
        guard let end = text.range(of: "]") else { return 0 }
        return Double(text[end.upperBound...].trimmingCharacters(in: .whitespaces).split(separator: " ").first ?? "") ?? 0
    }
}

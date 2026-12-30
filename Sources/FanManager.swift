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
    @Published public private(set) var yieldNotice: String?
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
    private let pollInterval: TimeInterval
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
    private var startupRestoreInFlight = false
    private var confirmForceExternalRestore = false
    private var hasForceExternalWarning = false
    private var forceExternalProbeGen: UInt64 = 0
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
        autoCurveEnabled: Bool? = nil,
        pollInterval: TimeInterval = 2.5
    ) {
        core = FanControlCore(hardware: hardware)
        self.defaults = defaults
        self.pollInterval = max(0.02, pollInterval)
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

    // MARK: - Single Hot-Floor Hysteresis Control

    private func setHotFloorLatched(_ newValue: Bool) {
        if hotFloorLatched && !newValue {
            hotFloorLatched = false
            if mode == .curve && isCurveEngaged {
                forceCurveReapply = true
            }
        } else if !hotFloorLatched && newValue {
            hotFloorLatched = true
        }
    }

    private func disarmForceExternalRestoreIfNeeded() {
        forceExternalProbeGen &+= 1
        confirmForceExternalRestore = false
        if hasForceExternalWarning {
            hasForceExternalWarning = false
            errorMessage = nil
        }
    }

    private var externalYieldNoticeMessage: String {
        tr("Ứng dụng khác đang điều khiển quạt. Đã tạm tắt Theo nhiệt — bấm Theo nhiệt để bật lại.",
           "Another controller took over the fans. Thermal curve paused — click Thermal to re-enable.")
    }

    private func applyCoreHotFloorTransitionIfEligible() {
        guard let transition = core.consumeLatestHotFloorTransition() else { return }
        guard (mode == .curve || autoCurveEnabled) && !isSleeping && !shuttingDown else { return }
        switch transition {
        case .latched: setHotFloorLatched(true)
        case .released: setHotFloorLatched(false)
        }
    }

    private func updateHotFloorLatch(forPeak peak: Double) {
        guard mode == .curve || autoCurveEnabled else { return }
        if peak >= FanControlCore.lowSpeedMaxSafeTempC {
            setHotFloorLatched(true)
        } else if peak <= FanControlCore.hotFloorReleaseTempC {
            setHotFloorLatched(false)
        }
    }

    // MARK: - Mode Actions

    public func selectSystem() {
        guard !shuttingDown else { return }
        yieldNotice = nil
        curveHotFloorRetryCount = 0
        if !isHelperReady {
            cancelPending()
            disarmForceExternalRestoreIfNeeded()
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
                core.resetHotFloor(to: token)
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
            selectSystemInternal(userInitiated: true, keepCurveMode: false, alreadyCancelled: true)
            return
        }
        selectSystemInternal(userInitiated: true, keepCurveMode: false)
    }

    private func selectSystemInternal(
        userInitiated: Bool,
        keepCurveMode: Bool,
        explicitIDs: [Int]? = nil,
        allowUnownedManual: Bool = false,
        alreadyCancelled: Bool = false
    ) {
        guard !shuttingDown else { return }
        if !alreadyCancelled {
            cancelPending()
        }
        waitingSensorUnavailable = false

        // 2-click System escape hatch probed against fresh hardware channels (#732, #766, #786, #793, #799, #808).
        if userInitiated
            && explicitIDs == nil
            && !allowUnownedManual
            && isHelperReady
            && overriddenFanIDs.isEmpty
            && !pendingStartupRestore
            && expectedRestoreFanIDs.isEmpty
            && mode != .unknown {
            let wasArmed = confirmForceExternalRestore
            confirmForceExternalRestore = false
            hasForceExternalWarning = false
            forceExternalProbeGen &+= 1
            let probeGen = forceExternalProbeGen
            autoCurveEnabled = false
            if persistPreferences {
                FanCurveProfile.saveAutoCurveEnabled(false, to: defaults)
            }
            needsCurveReconcile = false
            pendingManualLatchClear = false
            hasTransientSafetyWarning = false
            transientSafetyWarningMessage = nil
            isCurveEngaged = false
            curveEntryActualFloor = [:]
            curvePeakTempSinceEntryC = nil
            hotFloorLatched = false
            core.resetHotFloor(to: token)
            lastAppliedCurvePercent = nil
            forceCurveReapply = false
            allowEarlyCoolRelease = false
            appliedTargets = [:]
            errorMessage = nil
            isBusy = true
            syncPolling()
            let captured = token, core = self.core
            queue.async { [weak self] in
                guard core.isCurrent(captured) else { return }
                let live = core.hardware.channels()
                let liveIDs = live.map(\.id)
                let needsExternalForce = live.contains(where: { $0.manual == true })
                    || (!liveIDs.isEmpty && !core.hardware.autoIsConfirmed(fans: liveIDs))
                if needsExternalForce && wasArmed {
                    let result = core.restoreOwnedSafely(explicitScope: liveIDs, allowUnownedManual: true, cancelToken: captured)
                    DispatchQueue.main.async {
                        guard let self, core.isCurrent(captured) else { return }
                        self.publish(live)
                        self.finishRestore(result: result, keepCurveMode: false)
                    }
                } else {
                    let remaining = core.ownedFanIDsSnapshot()
                    DispatchQueue.main.async {
                        guard let self, core.isCurrent(captured) else { return }
                        self.publish(live)
                        if needsExternalForce && self.forceExternalProbeGen == probeGen {
                            self.isBusy = false
                            self.manualRequested = false
                            self.pendingDesiredMode = nil
                            self.targetRPM = 0
                            self.mode = .system
                            self.confirmForceExternalRestore = true
                            self.hasForceExternalWarning = true
                            self.errorMessage = tr("Ứng dụng khác đang giữ quạt ở chế độ thủ công. Bấm Hệ thống lần nữa để cưỡng bức trả về Hệ thống.",
                                                   "Another controller is holding a fan in manual mode. Click System again to force automatic control.")
                            self.syncPolling()
                        } else {
                            let emptyResult = RestoreSafelyResult(
                                unconfirmed: [],
                                confirmed: [],
                                retiredExternal: [],
                                externalDetected: false,
                                remainingOwned: remaining,
                                attempted: []
                            )
                            self.finishRestore(result: emptyResult, keepCurveMode: false)
                        }
                    }
                }
            }
            return
        }
        if userInitiated {
            disarmForceExternalRestoreIfNeeded()
        }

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
        if !keepCurveMode && (userInitiated || !autoCurveEnabled || emergencyOverheatLatch) {
            hotFloorLatched = false
            core.resetHotFloor(to: token)
        }
        lastAppliedCurvePercent = nil
        forceCurveReapply = false
        allowEarlyCoolRelease = false
        appliedTargets = [:]

        let scopeForCore: [Int]?
        let effectiveAllowUnowned: Bool
        if let explicitIDs {
            scopeForCore = explicitIDs
            effectiveAllowUnowned = allowUnownedManual
        } else if !overriddenFanIDs.isEmpty {
            scopeForCore = nil
            effectiveAllowUnowned = false
        } else if pendingStartupRestore || !expectedRestoreFanIDs.isEmpty {
            let visibleIDs = Set(channels.map(\.id))
            let baseIDs = expectedRestoreFanIDs.isEmpty ? visibleIDs : expectedRestoreFanIDs.intersection(visibleIDs)
            scopeForCore = Array(baseIDs.subtracting(confirmedAutoFanIDs)).sorted()
            effectiveAllowUnowned = true
        } else {
            scopeForCore = []
            effectiveAllowUnowned = false
        }

        errorMessage = nil
        if let scopeForCore, scopeForCore.isEmpty {
            let emptyResult = RestoreSafelyResult(
                unconfirmed: [],
                confirmed: [],
                retiredExternal: [],
                externalDetected: false,
                remainingOwned: core.ownedFanIDsSnapshot(),
                attempted: []
            )
            finishRestore(result: emptyResult, keepCurveMode: keepCurveMode)
            return
        }

        isBusy = true
        syncPolling()
        let captured = token, core = self.core
        queue.async { [weak self] in
            guard core.isCurrent(captured) else { return }
            let result = core.restoreOwnedSafely(explicitScope: scopeForCore, allowUnownedManual: effectiveAllowUnowned, cancelToken: captured)
            DispatchQueue.main.async {
                guard let self, core.isCurrent(captured) else { return }
                self.finishRestore(result: result, keepCurveMode: keepCurveMode)
            }
        }
    }

    public func selectMedium() {
        disarmForceExternalRestoreIfNeeded()
        yieldNotice = nil
        guard !isEmergencyRestoreInFlight else { return }
        guard mode != .unknown else { errorMessage = unconfirmedMessage; return }
        _ = request(target: .proportional(0.5), displayRPM: mediumRPM, mode: .medium)
    }

    public func selectHigh() {
        disarmForceExternalRestoreIfNeeded()
        yieldNotice = nil
        guard !isEmergencyRestoreInFlight else { return }
        guard mode != .unknown else { errorMessage = unconfirmedMessage; return }
        _ = request(target: .proportional(0.8), displayRPM: highRPM, mode: .high)
    }

    public func setManual(rpm: Double) {
        disarmForceExternalRestoreIfNeeded()
        yieldNotice = nil
        guard !isEmergencyRestoreInFlight else { return }
        guard mode != .unknown else { errorMessage = unconfirmedMessage; return }
        let ratio = maxRPM > 0 ? rpm / maxRPM : 0
        _ = request(target: .proportional(ratio), displayRPM: rpm, mode: .manual, delay: 0.35)
    }

    /// Kích hoạt chế độ Theo nhiệt (Smart Thermal Curve) — đi qua duy nhất đường đánh giá thống nhất trong `poll()`.
    public func selectCurve() {
        disarmForceExternalRestoreIfNeeded()
        yieldNotice = nil
        curveHotFloorRetryCount = 0
        guard !shuttingDown, !isSleeping, !isEmergencyRestoreInFlight, isAvailable else { return }
        guard isHelperReady else {
            errorMessage = tr("Cần cập nhật helper để điều khiển quạt an toàn.", "Update the helper to control fans safely.")
            return
        }
        guard mode != .unknown else { errorMessage = unconfirmedMessage; return }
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

    /// Bộ tính mục tiêu thống nhất cho chế độ Theo nhiệt (chỉ đọc `hotFloorLatched`, không mutate latch ở đây).
    private func resolveCurveTargets(
        channels list: [FanChannel],
        sample: FanThermalSample,
        srcTemp: Double,
        extraEntryFloor: [Int: Int] = [:]
    ) -> (map: [Int: Int], effectivePercent: Double)? {
        guard !list.isEmpty, list.allSatisfy(\.hasValidRange) else { return nil }
        let useHotFloor = hotFloorLatched || sample.peak >= FanControlCore.lowSpeedMaxSafeTempC
        let basePercent = curveProfile.activeTargetPercent(forTempC: srcTemp)
        let effectivePercent = useHotFloor ? max(basePercent, 80.0) : basePercent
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
            if sample.peak >= FanControlCore.lowSpeedMaxSafeTempC && ch.manual == true {
                if preserveLiveHotTarget, let hwTarget = ch.target, hwTarget.isFinite {
                    desired = max(desired, min(hwTarget, ch.maximum))
                }
                // Keep >= actual - 180 on a 94->95°C bounce so spindown inertia never trips the -200 RPM safety check (#784).
                if let ac = ch.actual, ac.isFinite {
                    desired = max(desired, min(ac, ch.maximum) - 180.0)
                }
            } else if smoothHotBandStepDown, ch.manual == true, let ac = ch.actual, ac.isFinite {
                // shortcut: steady tach overshoot >= 194 RPM holds in 92-95°C band to strictly preserve the -200 RPM thermal safety rule on 94->95°C bounce; upgrade only if hardware tach error exceeds 193 RPM.
                let cappedDrop = min(ac, ch.maximum) - 199.0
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
        cancelPendingWithEmergencySeq().observedEmergency
    }

    private func cancelPendingWithEmergencySeq() -> (observedEmergency: Bool, emergencySeq: UInt64) {
        pendingApply?.cancel(); pendingApply = nil
        pendingDesiredMode = nil
        startupRestoreInFlight = false
        if pendingWriteStartedHardware {
            isCurveEngaged = false
            appliedTargets = [:]
        }
        pendingWriteStartedHardware = false
        isBusy = false
        manualRequested = false
        let transition = core.beginTransition()
        token = transition.token
        overriddenFanIDs = transition.currentOwnedIDs
        if transition.observedEmergency {
            emergencyOverheatLatch = true
            safetyTripped = true
            safetyTripCause = .overheating
            pendingManualLatchClear = false
        }
        return (transition.observedEmergency, transition.emergencySeq)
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
        if !overriddenFanIDs.isEmpty && !overriddenFanIDs.isSubset(of: Set(channels.map(\.id))) {
            selectSystemInternal(userInitiated: false, keepCurveMode: desired == .curve)
            return false
        }
        let hadActiveOverride = !overriddenFanIDs.isEmpty || (mode != .system && !(mode == .curve && !isCurveEngaged))
        let capturedProfileGen = curveProfileGeneration
        if desired != .curve {
            pendingManualLatchClear = false
        }
        let (observedEmergencyOnCancel, capturedEmergencySeq) = cancelPendingWithEmergencySeq()
        // Block replacement writes when an emergency was observed during cancellation OR still awaits restoration of owned fans (#735, #802).
        if observedEmergencyOnCancel || (emergencyOverheatLatch && !overriddenFanIDs.isEmpty) {
            let msg = tr("Nhiệt độ đỉnh vượt ngưỡng an toàn (\(Int(FanControlCore.highSpeedMaxSafeTempC))°C): đang trả quạt về Hệ thống.",
                         "Peak temperature exceeded safety limit (\(Int(FanControlCore.highSpeedMaxSafeTempC))°C): restoring automatic control.")
            if !overriddenFanIDs.isEmpty {
                selectSystemInternal(userInitiated: false, keepCurveMode: desired == .curve, alreadyCancelled: true)
            }
            errorMessage = msg
            syncPolling()
            return false
        }

        let captured = token, snapshot = channels, core = self.core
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
        let yieldOnExternalDrift = (desired == .curve)
        let recordHotFloor = (desired == .curve || autoCurveEnabled)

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
            guard self.isHelperReady else {
                self.cancelPending()
                self.errorMessage = tr("Cần cập nhật helper để điều khiển quạt an toàn.", "Update the helper to control fans safely.")
                self.syncPolling()
                return
            }
            self.pendingWriteStartedHardware = true
            self.queue.async { [weak self] in
                let result = core.apply(
                    target: target,
                    channels: snapshot,
                    token: captured,
                    floorToLiveActual: floorToLiveActual,
                    enforceHotBoostFloor: enforceHotFloor,
                    yieldOnExternalDrift: yieldOnExternalDrift,
                    recordHotFloor: recordHotFloor,
                    expectedEmergencySeq: capturedEmergencySeq,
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
                    self.overriddenFanIDs = core.ownedFanIDsSnapshot()
                    appLog("FanControl: operation=\(captured) mode=\(desired) result=\(result)")
                    switch result {
                    case let .applied(targets):
                        self.curveHotFloorRetryCount = 0
                        self.mode = desired
                        self.appliedTargets = targets
                        self.overriddenFanIDs = core.ownedFanIDsSnapshot()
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
                            if floorToLiveActual && self.curveProfileGeneration == capturedProfileGen && self.curvePeakTempSinceEntryC != nil {
                                for (id, actualRPM) in raisedByActual {
                                    self.curveEntryActualFloor[id] = max(self.curveEntryActualFloor[id] ?? 0, actualRPM)
                                }
                            }
                            // Apply activatedHot FIRST, then consume any fresher verification transition (.released at <= 92°C)
                            // so 97->91->93°C transitions true->false and forces reapply (#782).
                            if activatedHot {
                                self.hotFloorLatched = true
                            }
                            self.applyCoreHotFloorTransitionIfEligible()
                            if let pct = pendingCurvePercent {
                                self.lastAppliedCurvePercent = activatedHot ? max(pct, 80.0) : pct
                            }
                        } else {
                            self.isCurveEngaged = false
                            self.autoCurveEnabled = false
                            self.curveEntryActualFloor = [:]
                            self.curvePeakTempSinceEntryC = nil
                            self.hotFloorLatched = false
                            core.resetHotFloor(to: captured)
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
                        self.mode = .system; self.isCurveEngaged = false
                        self.autoCurveEnabled = false
                        self.yieldNotice = self.externalYieldNoticeMessage
                        self.pendingManualLatchClear = false
                        self.waitingSensorUnavailable = false
                        self.appliedTargets = [:]; self.overriddenFanIDs = core.ownedFanIDsSnapshot(); self.targetRPM = 0
                        self.curveEntryActualFloor = [:]; self.curvePeakTempSinceEntryC = nil
                        self.hotFloorLatched = false; core.resetHotFloor(to: captured); self.lastAppliedCurvePercent = nil
                    case let .restoredAfterFailure(fan, reason):
                        self.mode = .system; self.isCurveEngaged = false
                        self.appliedTargets = [:]; self.overriddenFanIDs = core.ownedFanIDsSnapshot(); self.targetRPM = 0
                        self.curveEntryActualFloor = [:]; self.curvePeakTempSinceEntryC = nil
                        self.lastAppliedCurvePercent = nil
                        if desired != .curve && !self.autoCurveEnabled {
                            self.hotFloorLatched = false
                            core.resetHotFloor(to: captured)
                        } else {
                            self.applyCoreHotFloorTransitionIfEligible()
                        }
                        if desired == .curve || self.autoCurveEnabled {
                            self.curveWriteBackoffUntil = ProcessInfo.processInfo.systemUptime + 10
                        }
                        self.errorMessage = self.failureMessage(fan: fan, reason: reason)
                    case .missingSensor:
                        self.mode = .system; self.isCurveEngaged = false
                        self.pendingManualLatchClear = false
                        self.appliedTargets = [:]; self.overriddenFanIDs = core.ownedFanIDsSnapshot(); self.targetRPM = 0
                        self.curveEntryActualFloor = [:]; self.curvePeakTempSinceEntryC = nil
                        self.lastAppliedCurvePercent = nil
                        if desired != .curve && !self.autoCurveEnabled {
                            self.hotFloorLatched = false
                            core.resetHotFloor(to: captured)
                        } else {
                            self.applyCoreHotFloorTransitionIfEligible()
                        }
                        if desired == .curve || self.autoCurveEnabled {
                            self.curveWriteBackoffUntil = ProcessInfo.processInfo.systemUptime + 10
                        }
                        if hadActiveOverride {
                            self.safetyTripped = true
                            self.safetyTripCause = .missingSensor
                            self.missingSensorTripFromCurve = (desired == .curve || self.mode == .curve || self.autoCurveEnabled)
                        } else {
                            self.waitingSensorUnavailable = true
                        }
                        self.errorMessage = tr("Không đọc được cảm biến nhiệt độ hoặc quạt. Đã trả quạt về Hệ thống.",
                                               "Temperature or fan sensors unavailable. Automatic control restored.")
                    case let .unsafeTemperature(isEmergency):
                        let emergency = isEmergency || observedEmergencyDuringWrite
                        self.isCurveEngaged = false
                        self.appliedTargets = [:]; self.overriddenFanIDs = core.ownedFanIDsSnapshot(); self.targetRPM = 0
                        self.curveEntryActualFloor = [:]; self.curvePeakTempSinceEntryC = nil
                        self.lastAppliedCurvePercent = nil
                        if !emergency && desired == .curve && self.curveHotFloorRetryCount < 2 {
                            self.curveHotFloorRetryCount += 1
                            self.applyCoreHotFloorTransitionIfEligible()
                            self.mode = .curve
                            self.curveWriteBackoffUntil = 0
                            self.forceCurveReapply = true
                            self.needsCurveReconcile = true
                            self.errorMessage = nil
                        } else {
                            if emergency || (desired != .curve && !self.autoCurveEnabled) {
                                self.hotFloorLatched = false
                                core.resetHotFloor(to: captured)
                            } else {
                                self.applyCoreHotFloorTransitionIfEligible()
                            }
                            self.mode = .system
                            if desired == .curve || self.autoCurveEnabled {
                                self.curveWriteBackoffUntil = ProcessInfo.processInfo.systemUptime + 10
                            }
                            let msg = tr("Nhiệt độ quá cao cho mức quạt đã chọn. Đã trả quạt về Hệ thống.",
                                         "Temperature is too high for the selected fan speed. Automatic control restored.")
                            if emergency {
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
                        self.lastAppliedCurvePercent = nil
                        if desired != .curve && !self.autoCurveEnabled {
                            self.hotFloorLatched = false
                            core.resetHotFloor(to: captured)
                        } else {
                            self.applyCoreHotFloorTransitionIfEligible()
                        }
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
                        self.lastAppliedCurvePercent = nil
                        if desired != .curve && !self.autoCurveEnabled {
                            self.hotFloorLatched = false
                            core.resetHotFloor(to: captured)
                        } else {
                            self.applyCoreHotFloorTransitionIfEligible()
                        }
                        self.safetyTripped = true
                        self.safetyTripCause = .missingSensor
                        self.missingSensorTripFromCurve = (desired == .curve || self.mode == .curve || self.autoCurveEnabled)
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
                        self.lastAppliedCurvePercent = nil
                        if emergency || (desired != .curve && !self.autoCurveEnabled) {
                            self.hotFloorLatched = false
                            core.resetHotFloor(to: captured)
                        } else {
                            self.applyCoreHotFloorTransitionIfEligible()
                        }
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
                        self.yieldNotice = self.externalYieldNoticeMessage
                        self.pendingManualLatchClear = false
                        self.waitingSensorUnavailable = false
                        self.overriddenFanIDs = Set(unrestoredIDs)
                        self.appliedTargets = [:]; self.targetRPM = 0
                        self.curveEntryActualFloor = [:]; self.curvePeakTempSinceEntryC = nil
                        self.hotFloorLatched = false; core.resetHotFloor(to: captured); self.lastAppliedCurvePercent = nil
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

    private func finishRestore(result: RestoreSafelyResult, keepCurveMode: Bool = false) {
        let confirmed = result.unconfirmed.isEmpty
        var effectiveKeepCurve = keepCurveMode
        if result.externalDetected && keepCurveMode && !emergencyOverheatLatch {
            effectiveKeepCurve = false
            autoCurveEnabled = false
            yieldNotice = externalYieldNoticeMessage
            hotFloorLatched = false
            core.resetHotFloor(to: token)
            pendingManualLatchClear = false
        }
        isBusy = false; manualRequested = false; pendingDesiredMode = nil; targetRPM = 0; appliedTargets = [:]
        isCurveEngaged = false
        curveEntryActualFloor = [:]
        curvePeakTempSinceEntryC = nil
        if !effectiveKeepCurve {
            if !autoCurveEnabled || emergencyOverheatLatch { hotFloorLatched = false }
            pendingManualLatchClear = false
        }
        lastAppliedCurvePercent = nil
        allowEarlyCoolRelease = false
        waitingSensorUnavailable = false
        overriddenFanIDs = result.remainingOwned
        confirmedAutoFanIDs.formUnion(result.confirmed)
        expectedRestoreFanIDs.subtract(result.retiredExternal)
        expectedRestoreFanIDs.subtract(result.confirmed)
        // Mark confirmed fans automatic in cached channels immediately (#793).
        if !result.confirmed.isEmpty {
            let confirmedSet = Set(result.confirmed)
            for idx in channels.indices where confirmedSet.contains(channels[idx].id) {
                channels[idx].manual = false
            }
        }
        mode = confirmed ? (effectiveKeepCurve ? .curve : .system) : .unknown
        if confirmed {
            if overriddenFanIDs.isEmpty && expectedRestoreFanIDs.isSubset(of: confirmedAutoFanIDs) {
                pendingStartupRestore = false
                expectedRestoreFanIDs = []
                if isHelperReady { helperProbeRetriesRemaining = 0 }
            }
            if !safetyTripped {
                errorMessage = nil
                hasForceExternalWarning = false
                hasTransientSafetyWarning = false
                transientSafetyWarningMessage = nil
            }
        } else {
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
                let shouldRestore = (self.isWaitingForSystem || self.mode == .unknown)
                    && (self.pendingStartupRestore || !self.expectedRestoreFanIDs.isEmpty || self.mode == .unknown)
                self.refreshHardware(restore: shouldRestore)
            }
        }
    }

    public func checkHelper(completion: (() -> Void)? = nil) {
        refreshHardware(restore: false, completion: completion)
    }

    private func refreshHardware(restore: Bool, completion: (() -> Void)? = nil) {
        if restore {
            if startupRestoreInFlight || isBusy {
                completion?()
                return
            }
            startupRestoreInFlight = true
        }
        let captured = token, core = self.core
        let scopedExpectedIDs = expectedRestoreFanIDs
        let alreadyConfirmedAuto = confirmedAutoFanIDs
        let isStartupOrWake = pendingStartupRestore || !scopedExpectedIDs.isEmpty
        let keepCurve = (mode == .curve)
        queue.async { [weak self] in
            let list = core.hardware.channels()
            let version: Int? = list.isEmpty ? nil : core.hardware.helperVersion()
            let visibleIDs = Set(list.map(\.id))
            let coreOwned = core.ownedFanIDsSnapshot()
            let restoreIDs: [Int]
            if coreOwned.isEmpty && scopedExpectedIDs.isEmpty {
                restoreIDs = Array(visibleIDs.subtracting(alreadyConfirmedAuto)).sorted()
            } else {
                restoreIDs = Array(coreOwned.union(scopedExpectedIDs.subtracting(alreadyConfirmedAuto).intersection(visibleIDs))).sorted()
            }
            let helperOK = (version ?? 0) >= PrivilegedHelper.requiredFanVersion
            let skippedUnownedNoHelperRestore = restore && !restoreIDs.isEmpty && !helperOK && coreOwned.isEmpty
            let skippedConfirmedIDs: Set<Int> = skippedUnownedNoHelperRestore ? Set(list.filter { $0.manual == false && core.hardware.autoIsConfirmed(fans: [$0.id]) }.map(\.id)) : []
            let restoreResult: RestoreSafelyResult?
            if restore && !restoreIDs.isEmpty {
                if skippedUnownedNoHelperRestore {
                    restoreResult = nil
                } else {
                    guard core.isCurrent(captured) else {
                        DispatchQueue.main.async { completion?() }
                        return
                    }
                    restoreResult = core.restoreOwnedSafely(explicitScope: restoreIDs, allowUnownedManual: isStartupOrWake, cancelToken: captured)
                }
            } else {
                restoreResult = nil
            }
            DispatchQueue.main.async {
                guard let self else { completion?(); return }
                defer { completion?() }
                if let version {
                    let ready = version >= PrivilegedHelper.requiredFanVersion; self.isHelperReady = ready
                    if !ready && self.pendingDesiredMode != nil && !self.pendingWriteStartedHardware {
                        self.cancelPending(); self.errorMessage = tr("Cần cập nhật helper để điều khiển quạt an toàn.", "Update the helper to control fans safely.")
                    }
                }
                guard core.isCurrent(captured) else { return }
                if restore {
                    self.startupRestoreInFlight = false
                }
                self.publish(list)
                var shouldChainPendingRestore = false
                if let version {
                    let ready = version >= PrivilegedHelper.requiredFanVersion
                    if ready {
                        self.wasHelperReady = true
                        if !self.pendingStartupRestore && self.expectedRestoreFanIDs.isSubset(of: Set(list.map(\.id))) {
                            self.helperProbeRetriesRemaining = 0
                        } else if !self.expectedRestoreFanIDs.isSubset(of: Set(list.map(\.id))) {
                            self.helperProbeRetryAt = ProcessInfo.processInfo.systemUptime + 10
                        }
                        if !restore
                            && !self.isBusy
                            && !self.startupRestoreInFlight
                            && (self.isWaitingForSystem || self.mode == .unknown)
                            && (self.pendingStartupRestore || !self.expectedRestoreFanIDs.isEmpty || self.mode == .unknown) {
                            shouldChainPendingRestore = true
                        }
                    } else if self.isHelperReady || self.wasHelperReady || core.hardware.isHelperBinaryPresent {
                        if self.helperProbeRetriesRemaining == 0 && (self.isHelperReady || self.wasHelperReady) {
                            self.helperProbeRetriesRemaining = 5
                        }
                        self.helperProbeRetryAt = ProcessInfo.processInfo.systemUptime + 10
                    }
                    self.isHelperReady = ready
                    // Invalidate any queued debounced speed write immediately if helper readiness was lost (#806).
                    if !ready && self.pendingDesiredMode != nil && !self.pendingWriteStartedHardware {
                        self.cancelPending()
                        self.errorMessage = tr("Cần cập nhật helper để điều khiển quạt an toàn.", "Update the helper to control fans safely.")
                    }
                } else if list.isEmpty && self.fanCount == 0 && (self.wasHelperReady || core.hardware.isHelperBinaryPresent) {
                    if restore { self.pendingStartupRestore = true }
                    if self.helperProbeRetriesRemaining == 0 {
                        self.helperProbeRetriesRemaining = 5
                    }
                    self.helperProbeRetryAt = ProcessInfo.processInfo.systemUptime + 10
                }
                if skippedUnownedNoHelperRestore {
                    self.confirmedAutoFanIDs.formUnion(skippedConfirmedIDs)
                    let unconfirmedNow = list.filter { !skippedConfirmedIDs.contains($0.id) }.map(\.id)
                    let allConfirmedAuto = !list.isEmpty && unconfirmedNow.isEmpty
                        && self.expectedRestoreFanIDs.isSubset(of: self.confirmedAutoFanIDs)
                    if (self.wasHelperReady || core.hardware.isHelperBinaryPresent) && !allConfirmedAuto {
                        self.expectedRestoreFanIDs.formUnion(unconfirmedNow)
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
                if let restoreResult {
                    self.finishRestore(result: restoreResult, keepCurveMode: keepCurve)
                }
                self.syncPolling()
                if shouldChainPendingRestore {
                    self.refreshHardware(restore: true)
                }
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
        } else {
            disarmForceExternalRestoreIfNeeded()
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
        let timer = Timer(timeInterval: pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
        timer.tolerance = min(0.5, pollInterval * 0.2)
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    func poll() {
        guard !pollInFlight, !isBusy, !startupRestoreInFlight, !isSleeping, !shuttingDown else { return }
        guard fanCount > 0 || !overriddenFanIDs.isEmpty || needsHelperOrFanRecovery || needsStartupRestoreRecovery else { return }
        pollInFlight = true
        let wasReconcilePoll = needsCurveReconcile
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
            if let sample, sample.isFresh(at: sampleNow) {
                if sample.peak >= FanControlCore.highSpeedMaxSafeTempC {
                    core.recordEmergencyOverheat()
                }
                core.recordHotFloorSample(peak: sample.peak, token: captured)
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
                if !list.isEmpty && !list.contains(where: { $0.manual == true }) {
                    self.disarmForceExternalRestoreIfNeeded()
                }

                if shouldProbeHelper {
                    if let probedVersion {
                        if probedVersion >= PrivilegedHelper.requiredFanVersion {
                            self.isHelperReady = true
                            self.wasHelperReady = true
                            if !self.pendingStartupRestore && self.expectedRestoreFanIDs.isSubset(of: self.confirmedAutoFanIDs) {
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

                if self.isWaitingForSystem && !self.isBusy && !list.isEmpty {
                    let hasPendingVisible = list.contains { !self.confirmedAutoFanIDs.contains($0.id) && (self.expectedRestoreFanIDs.isEmpty || self.expectedRestoreFanIDs.contains($0.id)) }
                    if self.pendingStartupRestore && ((self.isHelperReady && hasPendingVisible) || hadZeroFans) {
                        self.refreshHardware(restore: true)
                        return
                    }
                    let pendingManualIDs = list
                        .filter { $0.manual == true && self.expectedRestoreFanIDs.contains($0.id) && !self.confirmedAutoFanIDs.contains($0.id) }
                        .map(\.id)
                    if self.isHelperReady && !pendingManualIDs.isEmpty {
                        self.selectSystemInternal(userInitiated: false, keepCurveMode: self.mode == .curve, explicitIDs: pendingManualIDs, allowUnownedManual: true)
                        return
                    }
                }

                guard needsSafety else { return }

                let validTelemetry = !list.isEmpty && list.allSatisfy { $0.hasValidRange && ($0.actual?.isFinite == true) && $0.manual != nil }
                let freshSample: FanThermalSample? = (sample?.isFresh(at: now) == true) ? sample : nil

                // State 1: Unconfirmed hardware restore -> bounded 10s retry scoped to owned unrestored fans only.
                if self.mode == .unknown {
                    if now >= self.unknownRestoreRetryAt {
                        self.unknownRestoreRetryAt = now + 10
                        self.selectSystemInternal(userInitiated: false, keepCurveMode: false)
                    }
                    return
                }

                // Single place updating hotFloorLatched once per fresh temperature sample (before State 2, State 3, and State 4).
                self.applyCoreHotFloorTransitionIfEligible()
                if let freshSample {
                    self.updateHotFloorLatch(forPeak: freshSample.peak)
                    if !wasReconcilePoll && freshSample.peak <= FanControlCore.hotFloorReleaseTempC {
                        self.curveHotFloorRetryCount = 0
                    }
                }

                // State 2: Transitional Curve handoff (e.g. switched from High/Medium/Manual or cancelled in-flight write to Curve).
                if self.mode == .curve && !self.isCurveEngaged && !self.overriddenFanIDs.isEmpty {
                    let ownedPresent = list.filter { self.overriddenFanIDs.contains($0.id) }
                    let allOwnedPresent = self.overriddenFanIDs.isSubset(of: Set(list.map(\.id)))
                    let coreLedger = core.ownedTargetsSnapshot()
                    let state2ExternalMutated: Set<Int> = Set(ownedPresent.filter { ch in
                        guard ch.manual == true, let hwT = ch.target, hwT.isFinite else { return false }
                        if let applied = self.appliedTargets[ch.id] {
                            return abs(Int(hwT.rounded()) - applied) > 5
                        }
                        if let allowed = coreLedger[ch.id], !allowed.isEmpty {
                            return allowed.allSatisfy { abs(Int(hwT.rounded()) - $0) > 5 }
                        }
                        return false
                    }.map(\.id))

                    if validTelemetry && transitionalAutoConfirmed && allOwnedPresent && ownedPresent.allSatisfy({ $0.manual == false }) {
                        core.clearOwnedOnConfirmedAutoIfCurrent(ids: ownedIDsForCheck, token: captured)
                        self.overriddenFanIDs = core.ownedFanIDsSnapshot()
                        self.appliedTargets = [:]
                    } else {
                        // Retire positively detected external takeovers immediately before queued restore (#804, #812).
                        if !state2ExternalMutated.isEmpty {
                            core.retireExternallyClaimedIfCurrent(ids: state2ExternalMutated, token: captured)
                            self.expectedRestoreFanIDs.subtract(state2ExternalMutated)
                        }
                        if let freshSample, freshSample.peak >= FanControlCore.highSpeedMaxSafeTempC {
                            self.pendingManualLatchClear = false
                            self.lastCurveTempC = freshSample.temperature(for: self.curveProfile.source)
                            self.safetyTripped = true
                            self.safetyTripCause = .overheating
                            self.missingSensorTripFromCurve = false
                            self.emergencyOverheatLatch = true
                            self.selectSystemInternal(userInitiated: false, keepCurveMode: true)
                            self.errorMessage = tr("Nhiệt độ đỉnh \(Int(freshSample.peak.rounded()))°C vượt ngưỡng an toàn (\(Int(FanControlCore.highSpeedMaxSafeTempC))°C): đang trả quạt về Hệ thống.",
                                                   "Peak temperature \(Int(freshSample.peak.rounded()))°C exceeded safety limit (\(Int(FanControlCore.highSpeedMaxSafeTempC))°C): restoring automatic control.")
                            return
                        }
                        if !state2ExternalMutated.isEmpty {
                            self.autoCurveEnabled = false
                            self.yieldNotice = self.externalYieldNoticeMessage
                            self.pendingManualLatchClear = false
                            self.selectSystemInternal(userInitiated: false, keepCurveMode: false)
                            return
                        }
                        guard validTelemetry, allOwnedPresent, let freshSample,
                              let srcTemp = freshSample.temperature(for: self.curveProfile.source) else {
                            self.pendingManualLatchClear = false
                            self.lastCurveTempC = nil
                            self.safetyTripped = true
                            self.safetyTripCause = .missingSensor
                            self.missingSensorTripFromCurve = true
                            self.selectSystemInternal(userInitiated: false, keepCurveMode: true)
                            self.errorMessage = tr("Mất dữ liệu cảm biến nhiệt độ hoặc quạt: đang trả quạt về Hệ thống.",
                                                   "Missing temperature or fan sensor data: restoring automatic control.")
                            return
                        }
                        self.lastCurveTempC = srcTemp
                        if freshSample.peak < FanControlCore.recoveryTempC {
                            self.emergencyOverheatLatch = false
                        }
                        if ownedPresent.contains(where: { $0.manual == false }) {
                            self.selectSystemInternal(userInitiated: false, keepCurveMode: true)
                            return
                        }
                        let unownedFans = list.filter { !self.overriddenFanIDs.contains($0.id) }
                        if !unownedFans.isEmpty {
                            if unownedFans.contains(where: { $0.manual == true }) {
                                self.autoCurveEnabled = false
                                self.yieldNotice = self.externalYieldNoticeMessage
                                self.pendingManualLatchClear = false
                                self.selectSystemInternal(userInitiated: false, keepCurveMode: false)
                            } else {
                                self.selectSystemInternal(userInitiated: false, keepCurveMode: true)
                            }
                            return
                        }
                        if self.emergencyOverheatLatch {
                            self.selectSystemInternal(userInitiated: false, keepCurveMode: true)
                            return
                        }
                        let hotOverride = (freshSample.peak >= FanControlCore.lowSpeedMaxSafeTempC) || self.hotFloorLatched
                        let shouldEngage = !self.curveProfile.systemWhenCool || hotOverride || srcTemp > self.curveProfile.startTempC
                        self.forceCurveReapply = false
                        self.allowEarlyCoolRelease = false
                        if !shouldEngage {
                            self.selectSystemInternal(userInitiated: false, keepCurveMode: true)
                            return
                        }
                        self.curveEntryActualFloor = [:]
                        self.curvePeakTempSinceEntryC = nil
                        if let resolved = self.resolveCurveTargets(channels: list, sample: freshSample, srcTemp: srcTemp) {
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
                        self.selectSystemInternal(userInitiated: false, keepCurveMode: true)
                        return
                    }
                }

                // State 3: Waiting in System (`.system` OR idle `.curve` with `!isCurveEngaged && overriddenFanIDs.isEmpty`).
                if self.isWaitingForSystem {
                    if !self.overriddenFanIDs.isEmpty {
                        self.selectSystemInternal(userInitiated: false, keepCurveMode: self.mode == .curve)
                        return
                    }
                    if (self.mode == .curve || self.autoCurveEnabled) && !self.pendingStartupRestore
                        && list.contains(where: { $0.manual == true && !self.expectedRestoreFanIDs.contains($0.id) }) {
                        let recoveredSensorTrip = validTelemetry && freshSample != nil
                            && self.safetyTripped && self.safetyTripCause == .missingSensor && !self.emergencyOverheatLatch
                        if recoveredSensorTrip {
                            self.safetyTripped = false
                            self.safetyTripCause = nil
                        }
                        self.autoCurveEnabled = false
                        self.yieldNotice = self.externalYieldNoticeMessage
                        self.mode = .system
                        self.hotFloorLatched = false
                        core.resetHotFloor(to: captured)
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
                    if freshSample.peak < FanControlCore.lowSpeedMaxSafeTempC && self.hasTransientSafetyWarning {
                        self.hasTransientSafetyWarning = false
                        self.transientSafetyWarningMessage = nil
                        clearedWarningState = true
                    }
                    if clearedWarningState {
                        if self.hasTransientSafetyWarning {
                            self.errorMessage = self.transientSafetyWarningMessage
                        } else if !self.safetyTripped && !self.hasForceExternalWarning {
                            self.errorMessage = nil
                        }
                    }
                    if freshSample.peak < FanControlCore.recoveryTempC && (self.safetyTripped || self.emergencyOverheatLatch) {
                        self.disarmForceExternalRestoreIfNeeded()
                        self.safetyTripped = false
                        self.safetyTripCause = nil
                        self.missingSensorTripFromCurve = false
                        self.emergencyOverheatLatch = false
                        self.hasTransientSafetyWarning = false
                        self.transientSafetyWarningMessage = nil
                        self.errorMessage = nil
                        if self.mode == .system && !self.autoCurveEnabled {
                            self.autoCurveEnabled = self.persistPreferences ? FanCurveProfile.loadAutoCurveEnabled(from: self.defaults, defaultValue: self.defaultAutoCurveOnStart) : self.defaultAutoCurveOnStart
                        }
                    }

                    if self.mode == .system
                        && self.autoCurveEnabled
                        && self.isHelperReady
                        && !self.pendingStartupRestore
                        && self.expectedRestoreFanIDs.isSubset(of: self.confirmedAutoFanIDs)
                        && now >= self.curveWriteBackoffUntil {
                        self.mode = .curve
                    }

                    if self.mode == .curve && self.isHelperReady && now >= self.curveWriteBackoffUntil,
                       let srcTemp = freshSample.temperature(for: self.curveProfile.source) {
                        let userForced = self.forceCurveReapply
                        self.forceCurveReapply = false
                        self.allowEarlyCoolRelease = false
                        if freshSample.peak >= FanControlCore.highSpeedMaxSafeTempC {
                            self.emergencyOverheatLatch = true
                            self.pendingManualLatchClear = false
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
                               srcTemp: srcTemp
                           ) {
                            let needsSpeedup = !self.curveProfile.systemWhenCool || list.contains { ch in
                                guard let want = probeResolved.map[ch.id] else { return false }
                                return Double(want) > min(ch.actual ?? 0, ch.maximum) + 50
                            }
                            if needsSpeedup {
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
                                    extraEntryFloor: entryFloor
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
                let ownedChannels = list.filter { self.appliedTargets[$0.id] != nil }
                let positivelyExternalManualIDs = Set(ownedChannels.filter { ch in
                    guard ch.manual == true, let applied = self.appliedTargets[ch.id],
                          let hwTarget = ch.target, hwTarget.isFinite else { return false }
                    return abs(Int(hwTarget.rounded()) - applied) > 5
                }.map(\.id))
                let externallyChangedIDs = Set(ownedChannels.filter { ch in
                    if ch.manual == false { return true }
                    return positivelyExternalManualIDs.contains(ch.id)
                }.map(\.id))
                if !positivelyExternalManualIDs.isEmpty {
                    core.retireExternallyClaimedIfCurrent(ids: positivelyExternalManualIDs, token: captured)
                    self.expectedRestoreFanIDs.subtract(positivelyExternalManualIDs)
                }

                // 1. Emergency over-temperature (>= 105°C OR active emergencyOverheatLatch):
                //    route through FULL owned scope so restoreOwnedSafely spares & retires externally claimed fans cleanly.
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
                    self.selectSystemInternal(userInitiated: false, keepCurveMode: self.mode == .curve)
                    self.errorMessage = emergencyMsg
                    return
                }

                // 2. External mutation/reversion on owned channels: route through FULL owned scope so restoreOwnedSafely
                //    retires externally claimed fans, restores remaining owned fans, and clears Ftst when no external manual fan exists.
                if !externallyChangedIDs.isEmpty {
                    self.autoCurveEnabled = false
                    self.yieldNotice = self.externalYieldNoticeMessage
                    self.safetyTripped = false
                    self.safetyTripCause = nil
                    self.waitingSensorUnavailable = false
                    self.pendingManualLatchClear = false
                    self.hasTransientSafetyWarning = false
                    self.transientSafetyWarningMessage = nil
                    self.selectSystemInternal(userInitiated: false, keepCurveMode: false)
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
                    self.selectSystemInternal(userInitiated: false, keepCurveMode: self.mode == .curve)
                    self.errorMessage = tr("Mất dữ liệu cảm biến nhiệt độ hoặc quạt: đang trả quạt về Hệ thống.",
                                           "Missing temperature or fan sensor data: restoring automatic control.")
                    return
                }

                if let srcTemp = freshSample.temperature(for: self.curveProfile.source) {
                    self.lastCurveTempC = srcTemp
                }

                // 4. Reconcile newly discovered unowned fans without touching them.
                let hasNewUnownedFan = list.contains { self.appliedTargets[$0.id] == nil }
                if hasNewUnownedFan {
                    let unownedManual = list.contains { self.appliedTargets[$0.id] == nil && $0.manual == true }
                    if unownedManual {
                        self.autoCurveEnabled = false
                        self.yieldNotice = self.externalYieldNoticeMessage
                        self.pendingManualLatchClear = false
                        self.selectSystemInternal(userInitiated: false, keepCurveMode: false)
                    } else {
                        self.selectSystemInternal(userInitiated: false, keepCurveMode: self.mode == .curve)
                    }
                    return
                }

                let liveTargets = list.map { Int($0.target!.rounded()) }

                // Engaged Curve mode: smooth proportional ramp up/down + hot-floor step-up + cool release.
                if self.mode == .curve, let srcTemp = freshSample.temperature(for: self.curveProfile.source) {
                    let canReleaseToSystem = self.curveProfile.systemWhenCool
                        && !self.hotFloorLatched
                        && freshSample.peak < FanControlCore.lowSpeedMaxSafeTempC
                        && (srcTemp <= self.curveProfile.releaseTempC || (self.allowEarlyCoolRelease && srcTemp <= self.curveProfile.startTempC))
                    self.allowEarlyCoolRelease = false
                    if canReleaseToSystem {
                        self.forceCurveReapply = false
                        self.selectSystemInternal(userInitiated: false, keepCurveMode: true)
                        return
                    }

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
                        srcTemp: srcTemp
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

                    if freshSample.peak >= FanControlCore.lowSpeedMaxSafeTempC && !liveMeetsHotFloor {
                        self.safetyTripped = true
                        self.safetyTripCause = .overheating
                        self.selectSystemInternal(userInitiated: false, keepCurveMode: true)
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
                    self.selectSystemInternal(userInitiated: false, keepCurveMode: self.mode == .curve)
                    self.errorMessage = tr("Nhiệt độ đỉnh \(Int(peak.rounded()))°C vượt ngưỡng an toàn (\(Int(limit))°C): đang trả quạt về Hệ thống.",
                                           "Peak temperature \(Int(peak.rounded()))°C exceeded safety limit (\(Int(limit))°C): restoring automatic control.")
                } else if verdict == .missingSensor {
                    self.safetyTripped = true
                    self.safetyTripCause = .missingSensor
                    self.missingSensorTripFromCurve = (self.mode == .curve || self.autoCurveEnabled)
                    self.selectSystemInternal(userInitiated: false, keepCurveMode: self.mode == .curve)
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
        _ = stopAndRestoreSync()
    }

    func clearWriteBackoffForTesting() {
        curveWriteBackoffUntil = 0
    }

    @discardableResult
    private func stopAndRestoreSync() -> RestoreSafelyResult {
        disarmForceExternalRestoreIfNeeded()
        curveHotFloorRetryCount = 0
        cancelPending()
        core.resetHotFloor(to: token)
        isCurveEngaged = false
        curveEntryActualFloor = [:]
        curvePeakTempSinceEntryC = nil
        hotFloorLatched = false
        lastAppliedCurvePercent = nil
        if (waitingSensorUnavailable || hasTransientSafetyWarning) && !safetyTripped { errorMessage = nil }
        allowEarlyCoolRelease = false
        waitingSensorUnavailable = false
        pendingManualLatchClear = false
        hasTransientSafetyWarning = false
        transientSafetyWarningMessage = nil
        appliedTargets = [:]
        pollTimer?.invalidate(); pollTimer = nil
        let core = self.core
        let result: RestoreSafelyResult = queue.sync {
            core.restoreOwnedSafely(explicitScope: nil, allowUnownedManual: false)
        }
        isBusy = false; targetRPM = 0
        overriddenFanIDs = result.remainingOwned
        confirmedAutoFanIDs.formUnion(result.confirmed)
        if result.unconfirmed.isEmpty {
            mode = .system
        } else {
            mode = .unknown
            errorMessage = unconfirmedMessage
            appLog("⚠️ FanControl: chưa xác nhận trả quạt về tự động.")
        }
        return result
    }

    @objc func willSleep() {
        isSleeping = true
        let preSleepExpected = expectedRestoreFanIDs
        let sleepRestore = stopAndRestoreSync()
        expectedRestoreFanIDs.subtract(sleepRestore.retiredExternal)
        expectedRestoreFanIDs.subtract(sleepRestore.confirmed)
        if !overriddenFanIDs.isEmpty {
            expectedRestoreFanIDs.formUnion(overriddenFanIDs)
            skipNextWakeRestore = false
        } else if pendingStartupRestore {
            if !preSleepExpected.isEmpty && expectedRestoreFanIDs.isEmpty {
                pendingStartupRestore = false
                skipNextWakeRestore = true
            } else if preSleepExpected.isEmpty && !sleepRestore.retiredExternal.isEmpty {
                let nonExternalVisible = Set(channels.map(\.id))
                    .subtracting(sleepRestore.retiredExternal)
                    .subtracting(confirmedAutoFanIDs)
                if nonExternalVisible.isEmpty {
                    pendingStartupRestore = false
                    skipNextWakeRestore = true
                } else {
                    expectedRestoreFanIDs = nonExternalVisible
                    skipNextWakeRestore = false
                }
            } else {
                skipNextWakeRestore = false
            }
        } else if !expectedRestoreFanIDs.isEmpty {
            skipNextWakeRestore = false
        } else {
            expectedRestoreFanIDs = []
            skipNextWakeRestore = true
        }
    }

    @objc func didWake() {
        isSleeping = false
        disarmForceExternalRestoreIfNeeded()
        yieldNotice = nil
        core.resetHotFloor(to: token)
        if persistPreferences {
            autoCurveEnabled = FanCurveProfile.loadAutoCurveEnabled(from: defaults, defaultValue: defaultAutoCurveOnStart)
        }
        let shouldRestore = !skipNextWakeRestore
        skipNextWakeRestore = false
        if shouldRestore {
            if expectedRestoreFanIDs.isEmpty && overriddenFanIDs.isEmpty {
                let wakeIDs = Set(channels.map(\.id))
                expectedRestoreFanIDs.formUnion(pendingStartupRestore ? wakeIDs.subtracting(confirmedAutoFanIDs) : wakeIDs)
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
            refreshHardware(restore: false)
        }
    }

    nonisolated static func parseFloat(_ text: String) -> Double {
        guard let end = text.range(of: "]") else { return 0 }
        return Double(text[end.upperBound...].trimmingCharacters(in: .whitespaces).split(separator: " ").first ?? "") ?? 0
    }
}

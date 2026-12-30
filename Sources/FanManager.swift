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
                || hasTransientSafetyWarning
                || (autoCurveEnabled && isHelperReady)
            ))
    }

    var isPolling: Bool { pollTimer != nil }
    var isPollInFlight: Bool { pollInFlight }
    private var isEmergencyRestoreInFlight: Bool { safetyTripped && isBusy && pendingDesiredMode == nil }

    private let core: FanControlCore
    private let defaults: UserDefaults
    private let persistPreferences: Bool
    private let queue = DispatchQueue(label: "com.hypermac.fan.control", qos: .userInitiated)
    private var channels: [FanChannel] = []
    private var appliedTargets: [Int: Int] = [:]
    private var overriddenFanIDs: Set<Int> = []
    private var confirmedAutoFanIDs: Set<Int> = []
    private var expectedRestoreFanIDs: Set<Int> = []
    private var curveEntryActualFloor: [Int: Int] = [:]
    private var curveEntryTempC: Double? = nil
    private var hotFloorLatched = false
    private var pendingDesiredMode: Mode?
    private var hasTransientSafetyWarning = false
    private var curveWriteBackoffUntil: TimeInterval = 0
    private var forceCurveReapply = false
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
        } else if start {
            self.autoCurveEnabled = FanCurveProfile.loadAutoCurveEnabled(from: defaults, defaultValue: true)
        } else {
            // Isolated default for non-started unit tests that verify idle polling shutdown.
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
        selectSystemInternal(userInitiated: true, keepCurveMode: false)
    }

    private func selectSystemInternal(userInitiated: Bool, keepCurveMode: Bool) {
        guard !shuttingDown else { return }
        if userInitiated {
            autoCurveEnabled = false
            if persistPreferences {
                FanCurveProfile.saveAutoCurveEnabled(false, to: defaults)
            }
            needsCurveReconcile = false
        }
        curveEntryActualFloor = [:]
        curveEntryTempC = nil
        hotFloorLatched = false
        lastAppliedCurvePercent = nil
        forceCurveReapply = false
        cancelPending()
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
                self.finishRestore(restored, confirmedIDs: ids, keepCurveMode: keepCurveMode)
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
        cancelPending()
        autoCurveEnabled = true
        if persistPreferences {
            FanCurveProfile.saveAutoCurveEnabled(true, to: defaults)
        }
        curveWriteBackoffUntil = 0
        mode = .curve
        errorMessage = nil
        forceCurveReapply = true
        needsCurveReconcile = true
        syncPolling()
        poll()
    }

    public func updateCurveNode(id: UUID, tempC: Double? = nil, speedPercent: Double? = nil) {
        var nodes = curveProfile.nodes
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
        curveProfile = FanCurveProfile(
            source: curveProfile.source,
            nodes: nodes,
            systemWhenCool: curveProfile.systemWhenCool
        )
        triggerCurveReconcileIfActive()
    }

    public func setCurveSource(_ source: FanThermalSource) {
        guard curveProfile.source != source else { return }
        curveProfile.source = source
        triggerCurveReconcileIfActive()
    }

    public func setCurveSystemWhenCool(_ enabled: Bool) {
        guard curveProfile.systemWhenCool != enabled else { return }
        curveProfile.systemWhenCool = enabled
        triggerCurveReconcileIfActive()
    }

    public func resetCurveToDefault() {
        curveProfile = .defaultProfile
        triggerCurveReconcileIfActive()
    }

    private func triggerCurveReconcileIfActive() {
        guard mode == .curve else { return }
        curveWriteBackoffUntil = 0
        forceCurveReapply = true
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
        let preserveLiveHotTarget = (sample.peak >= FanControlCore.lowSpeedMaxSafeTempC) && !hasAppliedTargetDrift(channels: list)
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
            selectSystemInternal(userInitiated: false, keepCurveMode: desired == .curve)
            return false
        }
        let hadActiveOverride = !overriddenFanIDs.isEmpty || (mode != .system && !(mode == .curve && !isCurveEngaged))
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
                        if desired == .curve {
                            self.isCurveEngaged = true
                            let (raisedByActual, activatedHot) = adjBox.get()
                            if floorToLiveActual {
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
                            self.curveEntryActualFloor = [:]
                            self.curveEntryTempC = nil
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
                    case let .restoredAfterFailure(fan, reason):
                        self.mode = .system; self.isCurveEngaged = false
                        self.appliedTargets = [:]; self.overriddenFanIDs = []; self.targetRPM = 0
                        self.curveEntryActualFloor = [:]; self.curveEntryTempC = nil
                        self.hotFloorLatched = false; self.lastAppliedCurvePercent = nil
                        if desired == .curve || self.autoCurveEnabled {
                            self.curveWriteBackoffUntil = ProcessInfo.processInfo.systemUptime + 10
                        }
                        self.errorMessage = self.failureMessage(fan: fan, reason: reason)
                    case .missingSensor:
                        self.mode = .system; self.isCurveEngaged = false
                        self.appliedTargets = [:]; self.overriddenFanIDs = []; self.targetRPM = 0
                        self.curveEntryActualFloor = [:]; self.curveEntryTempC = nil
                        self.hotFloorLatched = false; self.lastAppliedCurvePercent = nil
                        if desired == .curve || self.autoCurveEnabled {
                            self.curveWriteBackoffUntil = ProcessInfo.processInfo.systemUptime + 10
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
                        self.mode = .system; self.isCurveEngaged = false
                        self.appliedTargets = [:]; self.overriddenFanIDs = []; self.targetRPM = 0
                        self.curveEntryActualFloor = [:]; self.curveEntryTempC = nil
                        self.hotFloorLatched = false; self.lastAppliedCurvePercent = nil
                        if desired == .curve || self.autoCurveEnabled {
                            self.curveWriteBackoffUntil = ProcessInfo.processInfo.systemUptime + 10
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
                        self.mode = .unknown; self.isCurveEngaged = false
                        self.appliedTargets = [:]; self.targetRPM = 0
                        self.curveEntryActualFloor = [:]; self.curveEntryTempC = nil
                        self.hotFloorLatched = false; self.lastAppliedCurvePercent = nil
                        if result == .missingSensorUnconfirmed {
                            self.safetyTripped = true
                            self.safetyTripCause = .missingSensor
                        } else if result == .unsafeTemperatureUnconfirmed {
                            self.safetyTripped = true
                            self.safetyTripCause = .overheating
                        }
                        self.unknownRestoreRetryAt = ProcessInfo.processInfo.systemUptime + 10
                        if desired == .curve || self.autoCurveEnabled {
                            self.curveWriteBackoffUntil = ProcessInfo.processInfo.systemUptime + 10
                        }
                        self.errorMessage = self.unconfirmedMessage
                    case .superseded, .automatic: break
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

    private func finishRestore(_ confirmed: Bool, confirmedIDs: [Int] = [], keepCurveMode: Bool = false) {
        isBusy = false; manualRequested = false; pendingDesiredMode = nil; targetRPM = 0; appliedTargets = [:]
        isCurveEngaged = false
        curveEntryActualFloor = [:]
        curveEntryTempC = nil
        hotFloorLatched = false
        lastAppliedCurvePercent = nil
        mode = confirmed ? (keepCurveMode ? .curve : .system) : .unknown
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
        if needsCurveReconcile && !isBusy && !pollInFlight {
            poll()
        }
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
        let keepCurve = (mode == .curve)
        queue.async { [weak self] in
            let list = core.hardware.channels()
            let version: Int? = list.isEmpty ? nil : core.hardware.helperVersion()
            let restoreIDs = Array(ownedIDs.union(list.map(\.id))).sorted()
            let helperOK = (version ?? 0) >= PrivilegedHelper.requiredFanVersion
            let skippedUnownedNoHelperRestore = restore && !restoreIDs.isEmpty && !helperOK && ownedIDs.isEmpty
            let confirmed: Bool?
            if restore && !restoreIDs.isEmpty {
                if skippedUnownedNoHelperRestore {
                    // Never fight an external controller's manual fan or loop .unknown when no helper is ready and HyperMac owns no fan.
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
                if let confirmed {
                    self.finishRestore(confirmed, confirmedIDs: restoreIDs, keepCurveMode: keepCurve)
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
        queue.async { [weak self] in
            let list = core.hardware.channels()
            let probedVersion: Int? = (shouldProbeHelper && !list.isEmpty) ? core.hardware.helperVersion() : nil
            let sample = (needsSafety && !list.isEmpty) ? core.hardware.temperature() : nil
            DispatchQueue.main.async {
                guard let self else { return }
                self.pollInFlight = false
                defer {
                    self.syncPolling()
                    if self.needsCurveReconcile && !self.isBusy && !self.pollInFlight {
                        self.poll()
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

                // Complete deferred startup/wake restore AND catch newly discovered manual fans across ALL idle/waiting modes.
                if self.isWaitingForSystem && !self.isBusy && !list.isEmpty {
                    let hasUnconfirmedFan = list.contains { !self.confirmedAutoFanIDs.contains($0.id) }
                    if self.pendingStartupRestore && ((self.isHelperReady && (hasUnconfirmedFan || self.expectedRestoreFanIDs.isEmpty)) || hadZeroFans) {
                        self.refreshHardware(restore: true)
                        return
                    }
                    if self.isHelperReady && list.contains(where: { $0.manual == true && !self.confirmedAutoFanIDs.contains($0.id) }) {
                        self.selectSystemInternal(userInitiated: false, keepCurveMode: self.mode == .curve)
                        return
                    }
                }

                guard needsSafety else { return }

                let validTelemetry = !list.isEmpty && list.allSatisfy { $0.hasValidRange && ($0.actual?.isFinite == true) && $0.manual != nil }
                let freshSample: FanThermalSample? = (sample?.isFresh(at: now) == true) ? sample : nil

                // State 1: Unconfirmed hardware restore -> bounded 10s retry.
                if self.mode == .unknown {
                    if now >= self.unknownRestoreRetryAt {
                        self.unknownRestoreRetryAt = now + 10
                        self.selectSystemInternal(userInitiated: false, keepCurveMode: false)
                    }
                    return
                }

                // State 2: Transitional Curve handoff (e.g. switched from High/Medium/Manual or cancelled in-flight write to Curve).
                if self.mode == .curve && !self.isCurveEngaged && !self.overriddenFanIDs.isEmpty {
                    guard validTelemetry, let freshSample,
                          let srcTemp = freshSample.temperature(for: self.curveProfile.source) else {
                        self.safetyTripped = true
                        self.safetyTripCause = .missingSensor
                        self.selectSystemInternal(userInitiated: false, keepCurveMode: true)
                        self.errorMessage = tr("Mất dữ liệu cảm biến nhiệt độ hoặc quạt: đang trả quạt về Hệ thống.",
                                               "Missing temperature or fan sensor data: restoring automatic control.")
                        return
                    }
                    self.lastCurveTempC = srcTemp
                    if freshSample.peak >= FanControlCore.highSpeedMaxSafeTempC {
                        self.safetyTripped = true
                        self.safetyTripCause = .overheating
                        self.selectSystemInternal(userInitiated: false, keepCurveMode: true)
                        self.errorMessage = tr("Nhiệt độ đỉnh \(Int(freshSample.peak.rounded()))°C vượt ngưỡng an toàn (\(Int(FanControlCore.highSpeedMaxSafeTempC))°C): đang trả quạt về Hệ thống.",
                                               "Peak temperature \(Int(freshSample.peak.rounded()))°C exceeded safety limit (\(Int(FanControlCore.highSpeedMaxSafeTempC))°C): restoring automatic control.")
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
                    if !shouldEngage {
                        self.selectSystemInternal(userInitiated: false, keepCurveMode: true)
                        return
                    }
                    self.curveEntryActualFloor = [:]
                    self.curveEntryTempC = nil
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
                    self.selectSystemInternal(userInitiated: false, keepCurveMode: true)
                    return
                }

                // State 3: Waiting in System (`.system` OR idle `.curve` with `!isCurveEngaged && overriddenFanIDs.isEmpty`).
                if self.isWaitingForSystem {
                    if !self.overriddenFanIDs.isEmpty {
                        self.selectSystemInternal(userInitiated: false, keepCurveMode: self.mode == .curve)
                        return
                    }
                    if let freshSample {
                        if let srcTemp = freshSample.temperature(for: self.curveProfile.source) {
                            self.lastCurveTempC = srcTemp
                        }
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

                        // Single recovery entry into waiting Curve from System (startup, wake, helper install, .unknown recovery, write backoff).
                        if self.mode == .system
                            && self.autoCurveEnabled
                            && self.isHelperReady
                            && !self.pendingStartupRestore
                            && self.expectedRestoreFanIDs.isSubset(of: self.confirmedAutoFanIDs)
                            && now >= self.curveWriteBackoffUntil {
                            self.mode = .curve
                        }

                        // Evaluate waiting Curve engagement.
                        if self.mode == .curve && self.isHelperReady && validTelemetry && now >= self.curveWriteBackoffUntil,
                           let srcTemp = freshSample.temperature(for: self.curveProfile.source) {
                            let userForced = self.forceCurveReapply
                            self.forceCurveReapply = false
                            if freshSample.peak >= FanControlCore.highSpeedMaxSafeTempC {
                                if userForced {
                                    self.hasTransientSafetyWarning = true
                                    self.errorMessage = tr("Nhiệt độ đỉnh \(Int(freshSample.peak.rounded()))°C vượt ngưỡng an toàn (\(Int(FanControlCore.highSpeedMaxSafeTempC))°C): đang trả quạt về Hệ thống.",
                                                           "Peak temperature \(Int(freshSample.peak.rounded()))°C exceeded safety limit (\(Int(FanControlCore.highSpeedMaxSafeTempC))°C): restoring automatic control.")
                                }
                                return
                            }
                            let hotOverride = (freshSample.peak >= FanControlCore.lowSpeedMaxSafeTempC)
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
                                    let takeOverFromSystem = self.curveProfile.systemWhenCool && list.allSatisfy { $0.manual == false }
                                    var entryFloor: [Int: Int] = [:]
                                    if takeOverFromSystem {
                                        for ch in list {
                                            if let ac = ch.actual, ac.isFinite {
                                                entryFloor[ch.id] = Int(min(ac, ch.maximum).rounded())
                                            }
                                        }
                                        self.curveEntryActualFloor = entryFloor
                                        self.curveEntryTempC = srcTemp
                                    } else {
                                        self.curveEntryActualFloor = [:]
                                        self.curveEntryTempC = nil
                                    }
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
                                            floorToLiveActual: takeOverFromSystem
                                        )
                                    }
                                }
                            }
                        }
                    }
                    return
                }

                // State 4: Active override mode (`.medium`, `.high`, `.manual`, or engaged `.curve`).
                let allOwnedPresent = self.overriddenFanIDs.isSubset(of: Set(list.map(\.id)))
                let validOverrideTelemetry = validTelemetry && allOwnedPresent && list.allSatisfy { $0.target?.isFinite == true }
                guard validOverrideTelemetry, let freshSample else {
                    self.safetyTripped = true
                    self.safetyTripCause = .missingSensor
                    self.selectSystemInternal(userInitiated: false, keepCurveMode: self.mode == .curve)
                    self.errorMessage = tr("Mất dữ liệu cảm biến nhiệt độ hoặc quạt: đang trả quạt về Hệ thống.",
                                           "Missing temperature or fan sensor data: restoring automatic control.")
                    return
                }

                if let srcTemp = freshSample.temperature(for: self.curveProfile.source) {
                    self.lastCurveTempC = srcTemp
                }

                // Emergency over-temperature (>= 105°C) always yields immediately to macOS System.
                if freshSample.peak >= FanControlCore.highSpeedMaxSafeTempC {
                    self.safetyTripped = true
                    self.safetyTripCause = .overheating
                    self.selectSystemInternal(userInitiated: false, keepCurveMode: self.mode == .curve)
                    self.errorMessage = tr("Nhiệt độ đỉnh \(Int(freshSample.peak.rounded()))°C vượt ngưỡng an toàn (\(Int(FanControlCore.highSpeedMaxSafeTempC))°C): đang trả quạt về Hệ thống.",
                                           "Peak temperature \(Int(freshSample.peak.rounded()))°C exceeded safety limit (\(Int(FanControlCore.highSpeedMaxSafeTempC))°C): restoring automatic control.")
                    return
                }

                // External hardware reverted manual mode or mutated an owned target -> yield cleanly to System without 2.5s tug-of-war (#560).
                let allManual = list.allSatisfy { $0.manual == true }
                let externalTargetMutation = list.contains { ch in
                    guard let applied = self.appliedTargets[ch.id], let hwTarget = ch.target, hwTarget.isFinite else { return false }
                    return abs(Int(hwTarget.rounded()) - applied) > 5
                }
                if !allManual || externalTargetMutation {
                    if self.mode == .curve {
                        self.autoCurveEnabled = false
                        self.safetyTripped = false
                    }
                    self.selectSystemInternal(userInitiated: false, keepCurveMode: false)
                    return
                }
                // Newly discovered unowned fan during active override -> restore all fans cleanly so ownership stays consistent.
                if self.hasAppliedTargetDrift(channels: list) {
                    self.selectSystemInternal(userInitiated: false, keepCurveMode: self.mode == .curve)
                    return
                }

                let liveTargets = list.map { Int($0.target!.rounded()) }

                // Engaged Curve mode: smooth proportional ramp up/down + hot-floor step-up + cool release.
                if self.mode == .curve, let srcTemp = freshSample.temperature(for: self.curveProfile.source) {
                    // Update hotFloorLatched BEFORE checking release-to-System to prevent 94-95°C oscillation (#585).
                    if freshSample.peak >= FanControlCore.lowSpeedMaxSafeTempC {
                        self.hotFloorLatched = true
                    } else if freshSample.peak <= FanControlCore.hotFloorReleaseTempC {
                        self.hotFloorLatched = false
                    }

                    // Drop entry actual floor once temperature cools so fans smoothly follow the curve down (#576).
                    if let entryT = self.curveEntryTempC, srcTemp < entryT - 1.0 {
                        self.curveEntryActualFloor = [:]
                        self.curveEntryTempC = nil
                    }

                    let canReleaseToSystem = self.curveProfile.systemWhenCool
                        && !self.hotFloorLatched
                        && freshSample.peak < FanControlCore.lowSpeedMaxSafeTempC
                        && (srcTemp <= self.curveProfile.releaseTempC || (self.forceCurveReapply && srcTemp <= self.curveProfile.startTempC))
                    if canReleaseToSystem {
                        self.forceCurveReapply = false
                        self.selectSystemInternal(userInitiated: false, keepCurveMode: true)
                        return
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
                        let shouldApply = self.forceCurveReapply
                            || FanCurveProfile.shouldApplyNewTarget(
                                currentPercent: self.lastAppliedCurvePercent,
                                desiredPercent: resolved.effectivePercent
                            )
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
                        self.selectSystemInternal(userInitiated: false, keepCurveMode: true)
                        self.errorMessage = tr("Nhiệt độ đỉnh \(Int(freshSample.peak.rounded()))°C vượt ngưỡng an toàn (\(Int(FanControlCore.lowSpeedMaxSafeTempC))°C): đang trả quạt về Hệ thống.",
                                               "Peak temperature \(Int(freshSample.peak.rounded()))°C exceeded safety limit (\(Int(FanControlCore.lowSpeedMaxSafeTempC))°C): restoring automatic control.")
                        return
                    }
                }

                // Shared live thermal safety and external target-drift verification for all active overrides.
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
                    self.selectSystemInternal(userInitiated: false, keepCurveMode: self.mode == .curve)
                    self.errorMessage = tr("Nhiệt độ đỉnh \(Int(peak.rounded()))°C vượt ngưỡng an toàn (\(Int(limit))°C): đang trả quạt về Hệ thống.",
                                           "Peak temperature \(Int(peak.rounded()))°C exceeded safety limit (\(Int(limit))°C): restoring automatic control.")
                } else if verdict == .missingSensor {
                    self.safetyTripped = true
                    self.safetyTripCause = .missingSensor
                    self.selectSystemInternal(userInitiated: false, keepCurveMode: self.mode == .curve)
                    self.errorMessage = tr("Mất dữ liệu cảm biến nhiệt độ hoặc quạt: đang trả quạt về Hệ thống.",
                                           "Missing temperature or fan sensor data: restoring automatic control.")
                } else if self.hasAppliedTargetDrift(channels: list) {
                    // External controller mutated manual F*Tg behind our back -> yield cleanly to System.
                    if self.mode == .curve {
                        self.autoCurveEnabled = false
                        self.safetyTripped = false
                    }
                    self.selectSystemInternal(userInitiated: false, keepCurveMode: false)
                } else if freshSample.peak < FanControlCore.recoveryTempC && self.safetyTripped {
                    self.safetyTripped = false
                    self.safetyTripCause = nil
                }
            }
        }
    }

    /// Drain older writes on the SAME queue before the final auto command. No callback waits on main.
    public func restoreSystemSync() {
        shuttingDown = true
        stopAndRestoreSync()
    }

    private func stopAndRestoreSync() {
        cancelPending()
        isCurveEngaged = false
        curveEntryActualFloor = [:]
        curveEntryTempC = nil
        hotFloorLatched = false
        lastAppliedCurvePercent = nil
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

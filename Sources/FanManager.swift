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
    public var needsSafetyMonitoring: Bool {
        fanCount > 0 && (
            manualRequested
            || mode != .system
            || safetyTripped
            || (thermalBoostConfig.isEnabled && isHelperReady)
        )
    }
    var isPolling: Bool { pollTimer != nil }

    private enum PreBoostState: Equatable {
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
    private var activeTargetSpec: FanTargetSpec?
    private var appliedTargets: [Int: Int] = [:]
    private var preBoostState: PreBoostState?
    private var boostBaseFloorPerChannel: [Int: Int] = [:]
    private var pendingDesiredMode: Mode?
    private var thermalBoostUserSuppressedUntilCool = false
    private var thermalBoostWriteBackoffUntil: TimeInterval = 0
    private var unknownRestoreRetryAt: TimeInterval = 0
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
        selectSystemInternal(userInitiated: true)
    }

    private func selectSystemInternal(userInitiated: Bool) {
        guard !shuttingDown else { return }
        if userInitiated && (mode == .thermalBoost || pendingDesiredMode == .thermalBoost) {
            thermalBoostUserSuppressedUntilCool = true
        }
        preBoostState = nil
        boostBaseFloorPerChannel = [:]
        cancelPending()
        lastAppliedCurvePercent = nil
        activeTargetSpec = nil
        appliedTargets = [:]
        isBusy = fanCount > 0
        errorMessage = nil
        syncPolling()
        let captured = token, ids = channels.map(\.id), core = self.core
        queue.async { [weak self] in
            guard core.isCurrent(captured) else { return }
            let restored = core.restore(fans: ids)
            DispatchQueue.main.async {
                guard let self, core.isCurrent(captured) else { return }
                self.finishRestore(restored)
            }
        }
    }

    public func selectMedium() {
        preBoostState = nil
        boostBaseFloorPerChannel = [:]
        lastAppliedCurvePercent = nil
        request(target: .proportional(0.5), displayRPM: mediumRPM, mode: .medium)
    }
    public func selectHigh() {
        preBoostState = nil
        boostBaseFloorPerChannel = [:]
        lastAppliedCurvePercent = nil
        request(target: .proportional(0.8), displayRPM: highRPM, mode: .high)
    }
    public func setManual(rpm: Double) {
        preBoostState = nil
        boostBaseFloorPerChannel = [:]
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
            if mode == .thermalBoost || pendingDesiredMode == .thermalBoost {
                restorePreBoostState()
            } else {
                preBoostState = nil
                boostBaseFloorPerChannel = [:]
                syncPolling()
            }
        } else {
            syncPolling()
            if isHelperReady && fanCount > 0 {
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
        boostBaseFloorPerChannel = [:]
        if isHelperReady && fanCount > 0 {
            poll()
        }
    }

    public func resetThermalBoostToDefault() {
        thermalBoostConfig = .defaultConfig
        saveThermalBoostIfNeeded()
        thermalBoostUserSuppressedUntilCool = false
        thermalBoostWriteBackoffUntil = 0
        boostBaseFloorPerChannel = [:]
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

    private func capturePreBoostStateIfNeeded() {
        guard preBoostState == nil else { return }
        switch mode {
        case .system, .unknown, .thermalBoost:
            preBoostState = .system
        case .medium:
            preBoostState = .medium
        case .high:
            preBoostState = .high
        case .manual:
            preBoostState = .manual(targetRPM > 0 ? targetRPM : mediumRPM)
        case .curve:
            preBoostState = .curve
        }
    }

    private func restorePreBoostState() {
        let prior = preBoostState ?? .system
        preBoostState = nil
        boostBaseFloorPerChannel = [:]
        switch prior {
        case .system:
            selectSystemInternal(userInitiated: false)
        case .medium:
            lastAppliedCurvePercent = nil
            request(target: .proportional(0.5), displayRPM: mediumRPM, mode: .medium)
        case .high:
            lastAppliedCurvePercent = nil
            request(target: .proportional(0.8), displayRPM: highRPM, mode: .high)
        case .manual(let rpm):
            lastAppliedCurvePercent = nil
            let ratio = maxRPM > 0 ? rpm / maxRPM : 0
            request(target: .proportional(ratio), displayRPM: rpm, mode: .manual)
        case .curve:
            let hadOverride = (isBusy && pendingDesiredMode != nil && pendingDesiredMode != .system) || mode != .system
            cancelPending()
            isCurveEditorExpanded = true
            errorMessage = nil
            syncPolling()
            evaluateCurveNow(forceApply: true, restoreOnFailure: hadOverride)
        }
    }

    private func boostStartFloor(for list: [FanChannel], currentTargets: [Int]? = nil) -> [Int: Int] {
        var floor: [Int: Int] = [:]
        for (idx, ch) in list.enumerated() {
            var minForChannel = 0
            if let actual = ch.actual, actual.isFinite {
                minForChannel = max(minForChannel, Int(min(actual, ch.maximum).rounded()))
            }
            if let currentTargets, idx < currentTargets.count {
                minForChannel = max(minForChannel, currentTargets[idx])
            }
            if minForChannel > 0 {
                floor[ch.id] = minForChannel
            }
        }
        return floor
    }

    private func liveTargetsDiffer(channels list: [FanChannel], desired: [Int]) -> Bool {
        guard list.count == desired.count else { return true }
        for (ch, want) in zip(list, desired) {
            guard let hwTarget = ch.target, hwTarget.isFinite else { return true }
            if abs(Int(hwTarget.rounded()) - want) > 5 { return true }
            if let applied = appliedTargets[ch.id], abs(applied - want) > 5 { return true }
        }
        return false
    }

    private func hasAppliedTargetDrift(channels list: [FanChannel]) -> Bool {
        for ch in list {
            guard let hwTarget = ch.target, hwTarget.isFinite else { return true }
            if let applied = appliedTargets[ch.id], abs(Int(hwTarget.rounded()) - applied) > 5 {
                return true
            }
        }
        return false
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
        guard !(safetyTripped && isBusy) else {
            errorMessage = safetyBlockedMessage()
            return
        }
        let hadInFlightOverride = (isBusy && pendingDesiredMode != nil && pendingDesiredMode != .system) || mode != .system
        preBoostState = nil
        boostBaseFloorPerChannel = [:]
        cancelPending()
        isCurveEditorExpanded = true
        errorMessage = nil
        syncPolling()
        evaluateCurveNow(forceApply: true, restoreOnFailure: hadInFlightOverride)
    }

    public func updateCurveNode(id: UUID, tempC: Double? = nil, speedPercent: Double? = nil) {
        var nodes = curveProfile.nodes
        guard let idx = nodes.firstIndex(where: { $0.id == id }) else { return }
        if let tempC { nodes[idx].tempC = min(max(tempC, 30), 95) }
        if let speedPercent { nodes[idx].speedPercent = min(max(speedPercent, 0), 100) }
        curveProfile = FanCurveProfile(source: curveProfile.source, nodes: nodes)
        if mode == .curve {
            evaluateCurveNow(forceApply: true)
        }
    }

    public func setCurveSource(_ source: FanThermalSource) {
        curveProfile.source = source
        if mode == .curve {
            evaluateCurveNow(forceApply: true)
        }
    }

    public func resetCurveToDefault() {
        curveProfile = .defaultProfile
        if mode == .curve {
            evaluateCurveNow(forceApply: true)
        }
    }

    private func evaluateCurveNow(forceApply: Bool = false, restoreOnFailure: Bool = false) {
        guard !isBusy, !isSleeping, !shuttingDown, isAvailable else { return }
        let core = self.core, source = self.curveProfile.source, profile = self.curveProfile
        let captured = token
        queue.async { [weak self] in
            let liveChannels = core.hardware.channels()
            let sample = core.hardware.temperature()
            DispatchQueue.main.async {
                guard let self, core.isCurrent(captured), !self.shuttingDown else { return }
                let now = ProcessInfo.processInfo.systemUptime
                // Fail closed on invalid/empty live channel telemetry — never fall back to stale snapshot (#365, #372).
                guard liveChannels.count == self.channels.count,
                      liveChannels.allSatisfy(\.hasValidRange),
                      let sample, sample.isFresh(at: now),
                      let sourceTemp = sample.temperature(for: source) else {
                    self.safetyTripped = true
                    self.safetyTripCause = .missingSensor
                    if restoreOnFailure || self.mode != .system { self.selectSystemInternal(userInitiated: false) }
                    self.errorMessage = tr("Không đọc được cảm biến nhiệt độ: đang trả quạt về Hệ thống.",
                                           "Temperature sensors unavailable: restoring automatic control.")
                    return
                }
                let desiredPct = profile.targetPercent(forTempC: sourceTemp)
                let spec = FanTargetSpec.proportional(desiredPct / 100.0)
                guard let targets = spec.resolveTargets(for: liveChannels, peakTempC: sample.peak) else {
                    self.safetyTripped = true
                    self.safetyTripCause = .missingSensor
                    if restoreOnFailure || self.mode != .system { self.selectSystemInternal(userInitiated: false) }
                    return
                }
                let verdict = FanControlCore.evaluateThermalSafety(
                    sample: sample,
                    targets: targets,
                    channels: liveChannels,
                    now: now,
                    isNewOverride: true
                )
                switch verdict {
                case .safe:
                    self.lastCurveTempC = sourceTemp
                    let shouldApply = forceApply || FanCurveProfile.shouldApplyNewTarget(
                        currentPercent: self.lastAppliedCurvePercent,
                        desiredPercent: desiredPct
                    )
                    guard shouldApply else { return }
                    if self.safetyTripped && !spec.isHighCooling(for: liveChannels, peakTempC: sample.peak, forceHighCoolingFloor: true) {
                        if restoreOnFailure || self.mode != .system { self.selectSystemInternal(userInitiated: false) }
                        self.errorMessage = self.safetyBlockedMessage()
                        return
                    }
                    self.request(
                        target: spec,
                        displayRPM: self.rpm(forPercent: desiredPct),
                        mode: .curve,
                        pendingCurvePercent: desiredPct,
                        knownPeakTempC: sample.peak
                    )
                case .missingSensor:
                    self.safetyTripped = true
                    self.safetyTripCause = .missingSensor
                    if restoreOnFailure || self.mode != .system { self.selectSystemInternal(userInitiated: false) }
                    self.errorMessage = tr("Không đọc được cảm biến nhiệt độ: đang trả quạt về Hệ thống.",
                                           "Temperature sensors unavailable: restoring automatic control.")
                case let .unsafeTemperature(peak, limit):
                    self.safetyTripped = true
                    self.safetyTripCause = .overheating
                    if restoreOnFailure || self.mode != .system { self.selectSystemInternal(userInitiated: false) }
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

    private func safetyBlockedMessage() -> String {
        switch safetyTripCause {
        case .missingSensor:
            return tr("Vừa mất dữ liệu cảm biến nhiệt độ. Đợi cảm biến ổn định hoặc giữ Hệ thống.",
                      "Temperature sensors recently dropped. Wait for valid readings or keep System control.")
        case .overheating, .none:
            return tr("Nhiệt độ đang cao. Chọn mức làm mát cao (≥80% hoặc nhanh hơn hiện tại) hoặc giữ Hệ thống.",
                      "Temperature is high. Choose high cooling (≥80% or faster than current) or keep System control.")
        }
    }

    private func request(
        target: FanTargetSpec,
        displayRPM: Double,
        mode desired: Mode,
        delay: TimeInterval = 0,
        pendingCurvePercent: Double? = nil,
        knownPeakTempC: Double? = nil
    ) {
        guard !shuttingDown, !isSleeping, isAvailable, target.isValid, displayRPM.isFinite else { return }
        guard isHelperReady else {
            errorMessage = tr("Cần cập nhật helper để điều khiển quạt an toàn.", "Update the helper to control fans safely.")
            return
        }
        guard mode != .unknown else { errorMessage = unconfirmedMessage; return }
        let requireHighCoolingLatch = safetyTripped
        if requireHighCoolingLatch && !target.isHighCooling(for: channels, peakTempC: knownPeakTempC, forceHighCoolingFloor: true) {
            errorMessage = safetyBlockedMessage()
            return
        }
        cancelPending()
        let captured = token, snapshot = channels, core = self.core
        manualRequested = true
        pendingDesiredMode = desired
        isBusy = true
        errorMessage = nil
        syncPolling()
        let work = DispatchWorkItem { [weak self] in
            guard core.isCurrent(captured) else { return }
            self?.queue.async { [weak self] in
                let result = core.apply(
                    target: target,
                    channels: snapshot,
                    token: captured,
                    requireHighCoolingLatch: requireHighCoolingLatch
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
                        self.activeTargetSpec = target
                        self.appliedTargets = targets
                        self.safetyTripped = false
                        self.safetyTripCause = nil
                        if desired == .curve, let pct = pendingCurvePercent {
                            self.lastAppliedCurvePercent = pct
                        } else if desired != .curve {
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
                        self.mode = .system; self.activeTargetSpec = nil; self.appliedTargets = [:]; self.targetRPM = 0
                        self.preBoostState = nil; self.boostBaseFloorPerChannel = [:]
                        if desired == .thermalBoost {
                            self.thermalBoostWriteBackoffUntil = ProcessInfo.processInfo.systemUptime + 10
                        }
                        self.errorMessage = self.failureMessage(fan: fan, reason: reason)
                    case .missingSensor:
                        self.mode = .system; self.activeTargetSpec = nil; self.appliedTargets = [:]; self.targetRPM = 0
                        self.preBoostState = nil; self.boostBaseFloorPerChannel = [:]
                        self.safetyTripped = true
                        self.safetyTripCause = .missingSensor
                        self.errorMessage = tr("Không đọc được cảm biến nhiệt độ. Đã trả quạt về Hệ thống.",
                                               "Temperature sensors unavailable. Automatic control restored.")
                    case .unsafeTemperature:
                        self.mode = .system; self.activeTargetSpec = nil; self.appliedTargets = [:]; self.targetRPM = 0
                        self.preBoostState = nil; self.boostBaseFloorPerChannel = [:]
                        self.safetyTripped = true
                        self.safetyTripCause = .overheating
                        self.errorMessage = tr("Nhiệt độ quá cao cho mức quạt đã chọn. Đã trả quạt về Hệ thống.",
                                               "Temperature is too high for the selected fan speed. Automatic control restored.")
                    case .unconfirmed, .missingSensorUnconfirmed, .unsafeTemperatureUnconfirmed:
                        self.mode = .unknown; self.activeTargetSpec = nil; self.appliedTargets = [:]; self.targetRPM = 0
                        self.preBoostState = nil; self.boostBaseFloorPerChannel = [:]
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
    private func finishRestore(_ confirmed: Bool) {
        isBusy = false; manualRequested = false; pendingDesiredMode = nil; targetRPM = 0; activeTargetSpec = nil; appliedTargets = [:]
        mode = confirmed ? .system : .unknown
        if !confirmed {
            unknownRestoreRetryAt = ProcessInfo.processInfo.systemUptime + 10
            errorMessage = unconfirmedMessage
        } else if !safetyTripped {
            errorMessage = nil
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
        queue.async { [weak self] in
            let list = core.hardware.channels()
            let version: Int? = list.isEmpty ? nil : core.hardware.helperVersion()
            let confirmed: Bool?
            if restore && !list.isEmpty {
                let helperOK = (version ?? 0) >= PrivilegedHelper.requiredFanVersion
                if !helperOK && core.hardware.autoIsConfirmed(fans: list.map(\.id)) {
                    // Fresh install without helper yet while fans are already confirmed automatic (#379).
                    confirmed = true
                } else {
                    confirmed = core.restore(fans: list.map(\.id))
                }
            } else {
                confirmed = nil
            }
            DispatchQueue.main.async {
                guard let self, core.isCurrent(captured) else { return }
                self.publish(list)
                // Preserve existing helper readiness across transient empty channel polls (#378).
                if let version {
                    self.isHelperReady = version >= PrivilegedHelper.requiredFanVersion
                }
                if let confirmed { self.finishRestore(confirmed) }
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
            if fanCount == 0 || !isHelperReady { refreshHardware(restore: fanCount == 0) }
            else { poll() }
        }
        syncPolling()
    }
    private func syncPolling() {
        let needed = !shuttingDown && !isSleeping && fanCount > 0 && (isPopoverVisible || isBusy || needsSafetyMonitoring)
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
        guard !pollInFlight, !isBusy, !isSleeping, !shuttingDown, fanCount > 0 else { return }
        pollInFlight = true
        let captured = token, core = self.core
        let needsSafety = needsSafetyMonitoring
        queue.async { [weak self] in
            let list = core.hardware.channels()
            let sample = needsSafety ? core.hardware.temperature() : nil
            DispatchQueue.main.async {
                guard let self else { return }
                self.pollInFlight = false
                guard core.isCurrent(captured) else { return }
                self.publish(list)
                if needsSafety {
                    let now = ProcessInfo.processInfo.systemUptime
                    let validTelemetry = !list.isEmpty && list.allSatisfy { $0.hasValidRange && ($0.actual?.isFinite == true) && $0.manual != nil }
                    let freshSample: FanThermalSample? = (sample?.isFresh(at: now) == true) ? sample : nil

                    // Clear user boost suppression on ANY fresh sample <= releaseTempC in ALL modes (#364, #376).
                    if let freshSample, self.thermalBoostUserSuppressedUntilCool,
                       freshSample.peak <= self.thermalBoostConfig.releaseTempC {
                        self.thermalBoostUserSuppressedUntilCool = false
                    }

                    if self.mode == .unknown {
                        // Retry unconfirmed emergency restoration with bounded backoff so fans never stay stuck.
                        if now >= self.unknownRestoreRetryAt {
                            self.unknownRestoreRetryAt = now + 10
                            self.selectSystemInternal(userInitiated: false)
                        }
                        self.syncPolling()
                        return
                    }

                    if self.mode == .system {
                        // System already owns fan speed — never latch safetyTripped from idle monitoring.
                        if let freshSample {
                            self.lastBoostTempC = freshSample.peak
                            if validTelemetry && freshSample.peak < FanControlCore.recoveryTempC && self.safetyTripped {
                                self.safetyTripped = false
                                self.safetyTripCause = nil
                                self.errorMessage = nil
                            }
                            if self.thermalBoostConfig.isEnabled
                                && self.isHelperReady
                                && validTelemetry
                                && !self.thermalBoostUserSuppressedUntilCool
                                && now >= self.thermalBoostWriteBackoffUntil
                                && freshSample.peak > self.thermalBoostConfig.triggerTempC
                                && freshSample.peak < FanControlCore.highSpeedMaxSafeTempC {
                                let rawSpec = FanTargetSpec.absoluteRPM(self.thermalBoostConfig.targetRPM, floorHighCoolingWhenHot: true)
                                if let rawTargets = rawSpec.resolveTargets(
                                    for: list,
                                    peakTempC: freshSample.peak,
                                    forceHighCoolingFloor: self.safetyTripped
                                ),
                                   zip(list, rawTargets).contains(where: { ch, want in
                                       Double(want) > min(ch.actual ?? 0, ch.maximum) + 50
                                   }) {
                                    // Preserve live per-channel actual RPM on entry so Auto-Boost NEVER slows an already-faster fan (#377).
                                    let entryFloor = self.boostStartFloor(for: list)
                                    self.preBoostState = .system
                                    self.boostBaseFloorPerChannel = entryFloor
                                    let spec = FanTargetSpec.absoluteRPM(
                                        self.thermalBoostConfig.targetRPM,
                                        floorHighCoolingWhenHot: true,
                                        preserveMinimumPerChannel: entryFloor
                                    )
                                    self.request(
                                        target: spec,
                                        displayRPM: self.thermalBoostConfig.targetRPM,
                                        mode: .thermalBoost,
                                        knownPeakTempC: freshSample.peak
                                    )
                                }
                            }
                        }
                    } else {
                        // Active override mode (.medium, .high, .manual, .curve, .thermalBoost)
                        // Validate live ranges, actual RPM, manual flags, AND live hardware target RPM (#337, #362, #369).
                        let validOverrideTelemetry = validTelemetry && list.allSatisfy { $0.target?.isFinite == true }
                        guard validOverrideTelemetry, let freshSample else {
                            self.safetyTripped = true
                            self.safetyTripCause = .missingSensor
                            self.selectSystemInternal(userInitiated: false)
                            self.errorMessage = tr("Mất dữ liệu cảm biến nhiệt độ hoặc quạt: đang trả quạt về Hệ thống.",
                                                   "Missing temperature or fan sensor data: restoring automatic control.")
                            self.syncPolling()
                            return
                        }

                        self.lastBoostTempC = freshSample.peak

                        // Check hardware manual state: on partial reversion, restore ALL fans instead of abandoning the rest (#362, #368).
                        let allManual = list.allSatisfy { $0.manual == true }
                        if !allManual {
                            if list.contains(where: { $0.manual == true }) {
                                self.selectSystemInternal(userInitiated: false)
                            } else {
                                self.mode = .system
                                self.preBoostState = nil
                                self.boostBaseFloorPerChannel = [:]
                                self.activeTargetSpec = nil
                                self.appliedTargets = [:]
                                self.targetRPM = 0
                                self.lastAppliedCurvePercent = nil
                            }
                            self.syncPolling()
                            return
                        }

                        let liveTargets = list.map { Int($0.target!.rounded()) }

                        // Curve mode: evaluate NEW curve target for the fresh temperature BEFORE rejecting old speed.
                        if self.mode == .curve, let srcTemp = freshSample.temperature(for: self.curveProfile.source) {
                            self.lastCurveTempC = srcTemp
                            let desiredPct = self.curveProfile.targetPercent(forTempC: srcTemp)
                            let nextSpec = FanTargetSpec.proportional(desiredPct / 100.0)
                            if let nextTargets = nextSpec.resolveTargets(for: list, peakTempC: freshSample.peak) {
                                // Check if Auto-Boost wants even faster cooling than the curve above triggerTempC.
                                if self.shouldEscalateToThermalBoost(list: list, peak: freshSample.peak, currentTargets: nextTargets, now: now) {
                                    self.capturePreBoostStateIfNeeded()
                                    let entryFloor = self.boostStartFloor(for: list, currentTargets: nextTargets)
                                    self.boostBaseFloorPerChannel = entryFloor
                                    let boostSpec = FanTargetSpec.absoluteRPM(
                                        self.thermalBoostConfig.targetRPM,
                                        floorHighCoolingWhenHot: true,
                                        preserveMinimumPerChannel: entryFloor
                                    )
                                    self.request(target: boostSpec, displayRPM: self.thermalBoostConfig.targetRPM, mode: .thermalBoost, knownPeakTempC: freshSample.peak)
                                    self.syncPolling()
                                    return
                                }

                                let liveSafety = FanControlCore.evaluateThermalSafety(
                                    sample: freshSample,
                                    targets: liveTargets,
                                    channels: list,
                                    now: now,
                                    isNewOverride: false
                                )
                                let liveMeetsHighRatio = zip(list, liveTargets).allSatisfy { ch, t in
                                    Double(t) >= ch.maximum * FanControlCore.highCoolingRatioThreshold
                                }
                                let nextMeetsHighRatio = zip(list, nextTargets).allSatisfy { ch, t in
                                    Double(t) >= ch.maximum * FanControlCore.highCoolingRatioThreshold
                                }
                                let needsHotFloorStepUp = freshSample.peak >= FanControlCore.lowSpeedMaxSafeTempC
                                    && !liveMeetsHighRatio
                                    && nextMeetsHighRatio
                                let shouldApply = FanCurveProfile.shouldApplyNewTarget(
                                    currentPercent: self.lastAppliedCurvePercent,
                                    desiredPercent: desiredPct
                                ) || liveSafety != .safe || needsHotFloorStepUp || self.hasAppliedTargetDrift(channels: list)

                                if shouldApply {
                                    if FanControlCore.evaluateThermalSafety(
                                        sample: freshSample,
                                        targets: nextTargets,
                                        channels: list,
                                        now: now,
                                        isNewOverride: true
                                    ) == .safe {
                                        self.request(
                                            target: nextSpec,
                                            displayRPM: self.rpm(forPercent: desiredPct),
                                            mode: .curve,
                                            pendingCurvePercent: desiredPct,
                                            knownPeakTempC: freshSample.peak
                                        )
                                        self.syncPolling()
                                        return
                                    }
                                    // If prospective target isn't safe to write, fall through to validate liveTargets below.
                                } else if liveSafety == .safe {
                                    self.syncPolling()
                                    return
                                }
                            }
                        }

                        // Thermal Boost mode: ramp down when cool (restoring prior mode), or keep steady targets without chasing jitter (#356, #358, #361, #380).
                        if self.mode == .thermalBoost {
                            if !self.thermalBoostConfig.isEnabled || freshSample.peak <= self.thermalBoostConfig.releaseTempC {
                                self.restorePreBoostState()
                                self.syncPolling()
                                return
                            }
                            let boostSpec = FanTargetSpec.absoluteRPM(
                                self.thermalBoostConfig.targetRPM,
                                floorHighCoolingWhenHot: true,
                                preserveMinimumPerChannel: self.boostBaseFloorPerChannel
                            )
                            if let desiredTargets = boostSpec.resolveTargets(for: list, peakTempC: freshSample.peak),
                               FanControlCore.evaluateThermalSafety(sample: freshSample, targets: desiredTargets, channels: list, now: now, isNewOverride: false) == .safe {
                                if self.liveTargetsDiffer(channels: list, desired: desiredTargets) {
                                    self.request(
                                        target: boostSpec,
                                        displayRPM: self.thermalBoostConfig.targetRPM,
                                        mode: .thermalBoost,
                                        knownPeakTempC: freshSample.peak
                                    )
                                    self.syncPolling()
                                    return
                                }
                            }
                        }

                        // If Auto-Boost is enabled in Medium/Manual/High and peak > triggerTempC, escalate while preserving faster channels (#377).
                        if self.mode != .thermalBoost,
                           self.shouldEscalateToThermalBoost(list: list, peak: freshSample.peak, currentTargets: liveTargets, now: now) {
                            self.capturePreBoostStateIfNeeded()
                            let entryFloor = self.boostStartFloor(for: list, currentTargets: liveTargets)
                            self.boostBaseFloorPerChannel = entryFloor
                            let boostSpec = FanTargetSpec.absoluteRPM(
                                self.thermalBoostConfig.targetRPM,
                                floorHighCoolingWhenHot: true,
                                preserveMinimumPerChannel: entryFloor
                            )
                            self.request(
                                target: boostSpec,
                                displayRPM: self.thermalBoostConfig.targetRPM,
                                mode: .thermalBoost,
                                knownPeakTempC: freshSample.peak
                            )
                            self.syncPolling()
                            return
                        }

                        // Validate thermal safety against LIVE hardware targets (with holding semantics: isNewOverride: false, #355, #360, #362, #369, #371).
                        let verdict = FanControlCore.evaluateThermalSafety(
                            sample: freshSample,
                            targets: liveTargets,
                            channels: list,
                            now: now,
                            isNewOverride: false
                        )
                        if case let .unsafeTemperature(peak, limit) = verdict {
                            self.safetyTripped = true
                            self.safetyTripCause = .overheating
                            self.selectSystemInternal(userInitiated: false)
                            self.errorMessage = tr("Nhiệt độ đỉnh \(Int(peak.rounded()))°C vượt ngưỡng an toàn (\(Int(limit))°C): đang trả quạt về Hệ thống.",
                                                   "Peak temperature \(Int(peak.rounded()))°C exceeded safety limit (\(Int(limit))°C): restoring automatic control.")
                        } else if verdict == .missingSensor {
                            self.safetyTripped = true
                            self.safetyTripCause = .missingSensor
                            self.selectSystemInternal(userInitiated: false)
                            self.errorMessage = tr("Mất dữ liệu cảm biến nhiệt độ hoặc quạt: đang trả quạt về Hệ thống.",
                                                   "Missing temperature or fan sensor data: restoring automatic control.")
                        } else if self.mode != .thermalBoost && self.hasAppliedTargetDrift(channels: list) {
                            // External controller mutated manual F*Tg behind our back -> hand control cleanly back to System (#362, #369).
                            self.selectSystemInternal(userInitiated: false)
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
        peak: Double,
        currentTargets: [Int],
        now: TimeInterval
    ) -> Bool {
        guard thermalBoostConfig.isEnabled,
              isHelperReady,
              !thermalBoostUserSuppressedUntilCool,
              now >= thermalBoostWriteBackoffUntil,
              peak > thermalBoostConfig.triggerTempC,
              peak < FanControlCore.highSpeedMaxSafeTempC else {
            return false
        }
        let boostSpec = FanTargetSpec.absoluteRPM(thermalBoostConfig.targetRPM, floorHighCoolingWhenHot: true)
        guard let boostTargets = boostSpec.resolveTargets(for: list, peakTempC: peak),
              boostTargets.count == currentTargets.count else {
            return false
        }
        return zip(boostTargets, currentTargets).contains { boostRPM, currentRPM in
            boostRPM > currentRPM + 50
        }
    }

    /// Drain older writes on the SAME queue before the final auto command. No callback waits on main.
    public func restoreSystemSync() {
        shuttingDown = true
        stopAndRestoreSync()
    }
    private func stopAndRestoreSync() {
        cancelPending()
        activeTargetSpec = nil
        appliedTargets = [:]
        pollTimer?.invalidate(); pollTimer = nil
        let core = self.core
        let knownIDs = channels.map(\.id)
        let confirmed = queue.sync {
            let ids = Array(Set(knownIDs + core.hardware.channels().map(\.id))).sorted()
            return core.restore(fans: ids)
        }
        isBusy = false; targetRPM = 0; mode = confirmed ? .system : .unknown
        if !confirmed { errorMessage = unconfirmedMessage; appLog("⚠️ FanControl: chưa xác nhận trả quạt về tự động.") }
    }
    @objc private func willSleep() { isSleeping = true; stopAndRestoreSync() }
    @objc private func didWake() { isSleeping = false; refreshHardware(restore: true) }

    nonisolated static func parseFloat(_ text: String) -> Double {
        guard let end = text.range(of: "]") else { return 0 }
        return Double(text[end.upperBound...].trimmingCharacters(in: .whitespaces).split(separator: " ").first ?? "") ?? 0
    }
}

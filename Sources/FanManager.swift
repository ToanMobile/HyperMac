import Foundation
import AppKit
import Combine

@MainActor
public final class FanManager: ObservableObject {
    public static let shared = FanManager()
    public enum Mode: Equatable, Sendable { case system, medium, high, manual, curve, thermalBoost, unknown }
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
    @Published public var sliderPercent = 50.0
    @Published public var isDragging = false
    @Published public var curveProfile: FanCurveProfile = FanCurveProfile.load() {
        didSet { curveProfile.save() }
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
            || (thermalBoostConfig.isEnabled && isHelperReady && isAvailable)
        )
    }
    var isPolling: Bool { pollTimer != nil }
    private let core: FanControlCore
    private let defaults: UserDefaults
    private let persistThermalBoost: Bool
    private let queue = DispatchQueue(label: "com.hypermac.fan.control", qos: .userInitiated)
    private var channels: [FanChannel] = []
    private var activeTargetSpec: FanTargetSpec?
    private var pendingDesiredMode: Mode?
    private var thermalBoostSuppressedUntilCool = false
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
        self.persistThermalBoost = start || (defaults !== UserDefaults.standard)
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
            thermalBoostSuppressedUntilCool = true
        }
        cancelPending()
        manualRequested = false
        lastAppliedCurvePercent = nil
        activeTargetSpec = nil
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
        lastAppliedCurvePercent = nil
        request(target: .proportional(0.5), displayRPM: mediumRPM, mode: .medium)
    }
    public func selectHigh() {
        lastAppliedCurvePercent = nil
        request(target: .proportional(0.8), displayRPM: highRPM, mode: .high)
    }
    public func setManual(rpm: Double) {
        lastAppliedCurvePercent = nil
        let ratio = maxRPM > 0 ? rpm / maxRPM : 0
        request(target: .proportional(ratio), displayRPM: rpm, mode: .manual, delay: 0.35)
    }

    // MARK: - Thermal Auto-Boost Configuration

    public func setThermalBoostEnabled(_ enabled: Bool) {
        guard thermalBoostConfig.isEnabled != enabled else { return }
        thermalBoostConfig.isEnabled = enabled
        saveThermalBoostIfNeeded()
        thermalBoostSuppressedUntilCool = false
        if !enabled {
            if mode == .thermalBoost || pendingDesiredMode == .thermalBoost {
                selectSystemInternal(userInitiated: false)
            } else {
                syncPolling()
            }
        } else {
            syncPolling()
            if isHelperReady && isAvailable && mode == .system {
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
        thermalBoostSuppressedUntilCool = false
        syncPolling()
        if isHelperReady && isAvailable && (mode == .system || mode == .thermalBoost) {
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
        thermalBoostSuppressedUntilCool = false
        if isHelperReady && isAvailable && (mode == .system || mode == .thermalBoost) {
            poll()
        }
    }

    public func resetThermalBoostToDefault() {
        thermalBoostConfig = .defaultConfig
        saveThermalBoostIfNeeded()
        thermalBoostSuppressedUntilCool = false
        syncPolling()
        if isHelperReady && isAvailable && (mode == .system || mode == .thermalBoost) {
            poll()
        }
    }

    private func saveThermalBoostIfNeeded() {
        if persistThermalBoost {
            thermalBoostConfig.save(to: defaults)
        }
    }

    private func effectiveBoostDisplayRPM(for list: [FanChannel], peak: Double) -> Double {
        let spec = FanTargetSpec.absoluteRPM(thermalBoostConfig.targetRPM, floorHighCoolingWhenHot: true)
        let targets = spec.resolveTargets(for: list, peakTempC: peak)
        guard !targets.isEmpty else { return min(max(thermalBoostConfig.targetRPM, minRPM), maxRPM) }
        return Double(targets.reduce(0, +)) / Double(targets.count)
    }

    /// Kích hoạt chế độ Đường cong nhiệt độ → tốc độ quạt (tự động điều tiết theo mẫu nhiệt thô mỗi 2.5s).
    public func selectCurve() {
        guard !shuttingDown, !isSleeping, isAvailable else { return }
        guard isHelperReady else {
            errorMessage = tr("Cần cập nhật helper để điều khiển quạt an toàn.", "Update the helper to control fans safely.")
            return
        }
        guard mode != .unknown else { errorMessage = unconfirmedMessage; return }
        cancelPending()
        mode = .curve
        isCurveEditorExpanded = true
        lastAppliedCurvePercent = nil
        errorMessage = nil
        syncPolling()
        evaluateCurveNow()
    }

    public func updateCurveNode(id: UUID, tempC: Double? = nil, speedPercent: Double? = nil) {
        var nodes = curveProfile.nodes
        guard let idx = nodes.firstIndex(where: { $0.id == id }) else { return }
        if let tempC { nodes[idx].tempC = min(max(tempC, 30), 95) }
        if let speedPercent { nodes[idx].speedPercent = min(max(speedPercent, 0), 100) }
        curveProfile = FanCurveProfile(source: curveProfile.source, nodes: nodes)
        if mode == .curve {
            lastAppliedCurvePercent = nil
            evaluateCurveNow()
        }
    }

    public func setCurveSource(_ source: FanThermalSource) {
        curveProfile.source = source
        if mode == .curve {
            lastAppliedCurvePercent = nil
            evaluateCurveNow()
        }
    }

    public func resetCurveToDefault() {
        curveProfile = .defaultProfile
        if mode == .curve {
            lastAppliedCurvePercent = nil
            evaluateCurveNow()
        }
    }

    private func evaluateCurveNow() {
        guard mode == .curve, !isBusy, !isSleeping, !shuttingDown, isAvailable else { return }
        let core = self.core, source = self.curveProfile.source, profile = self.curveProfile
        let snapshotChannels = self.channels
        let captured = token
        queue.async { [weak self] in
            let sample = core.hardware.temperature()
            DispatchQueue.main.async {
                guard let self, core.isCurrent(captured), self.mode == .curve, !self.shuttingDown else { return }
                let now = ProcessInfo.processInfo.systemUptime
                guard let sample, sample.isFresh(at: now),
                      let sourceTemp = sample.temperature(for: source) else {
                    self.safetyTripped = true
                    self.selectSystemInternal(userInitiated: false)
                    self.errorMessage = tr("Không đọc được cảm biến nhiệt độ: đang trả quạt về Hệ thống.",
                                           "Temperature sensors unavailable: restoring automatic control.")
                    return
                }
                let desiredPct = profile.targetPercent(forTempC: sourceTemp)
                let spec = FanTargetSpec.proportional(desiredPct / 100.0)
                let targets = spec.resolveTargets(for: snapshotChannels, peakTempC: sample.peak)
                let verdict = FanControlCore.evaluateThermalSafety(
                    sample: sample,
                    targets: targets,
                    channels: snapshotChannels,
                    now: now
                )
                switch verdict {
                case .safe:
                    self.lastCurveTempC = sourceTemp
                    guard FanCurveProfile.shouldApplyNewTarget(currentPercent: self.lastAppliedCurvePercent, desiredPercent: desiredPct) else {
                        return
                    }
                    self.lastAppliedCurvePercent = desiredPct
                    self.request(target: spec, displayRPM: self.rpm(forPercent: desiredPct), mode: .curve)
                case .missingSensor:
                    self.safetyTripped = true
                    self.selectSystemInternal(userInitiated: false)
                    self.errorMessage = tr("Không đọc được cảm biến nhiệt độ: đang trả quạt về Hệ thống.",
                                           "Temperature sensors unavailable: restoring automatic control.")
                case let .unsafeTemperature(peak, limit):
                    self.safetyTripped = true
                    self.selectSystemInternal(userInitiated: false)
                    self.errorMessage = tr("Nhiệt độ đỉnh \(Int(peak.rounded()))°C vượt ngưỡng an toàn (\(Int(limit))°C): đang trả quạt về Hệ thống.",
                                           "Peak temperature \(Int(peak.rounded()))°C exceeded safety limit (\(Int(limit))°C): restoring automatic control.")
                }
            }
        }
    }

    private func cancelPending() {
        pendingApply?.cancel(); pendingApply = nil
        pendingDesiredMode = nil
        token = core.begin()
    }

    private func request(target: FanTargetSpec, displayRPM: Double, mode desired: Mode, delay: TimeInterval = 0) {
        guard !shuttingDown, !isSleeping, isAvailable, target.isValid, displayRPM.isFinite else { return }
        guard isHelperReady else {
            errorMessage = tr("Cần cập nhật helper để điều khiển quạt an toàn.", "Update the helper to control fans safely.")
            return
        }
        guard mode != .unknown else { errorMessage = unconfirmedMessage; return }
        if safetyTripped && !target.isHighCooling(for: channels) {
            errorMessage = tr("Nhiệt độ đang cao hoặc vừa mất cảm biến. Chọn mức cao (≥80%) để làm mát hoặc giữ Hệ thống.",
                              "Temperature is high or sensors recently dropped. Choose high cooling (≥80%) or keep System control.")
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
                let result = core.apply(target: target, channels: snapshot, token: captured)
                DispatchQueue.main.async {
                    guard let self, core.isCurrent(captured) else { return }
                    self.pendingApply = nil
                    self.pendingDesiredMode = nil
                    self.manualRequested = false
                    self.isBusy = false
                    appLog("FanControl: operation=\(captured) mode=\(desired) result=\(result)")
                    switch result {
                    case .applied:
                        self.mode = desired
                        self.activeTargetSpec = target
                        self.safetyTripped = false
                        self.targetRPM = min(max(displayRPM.rounded(), self.minRPM), self.maxRPM)
                    case let .restoredAfterFailure(fan, reason):
                        self.mode = .system; self.activeTargetSpec = nil; self.targetRPM = 0
                        if desired == .thermalBoost { self.thermalBoostSuppressedUntilCool = true }
                        self.errorMessage = self.failureMessage(fan: fan, reason: reason)
                    case .missingSensor:
                        self.mode = .system; self.activeTargetSpec = nil; self.targetRPM = 0
                        self.safetyTripped = true
                        if desired == .thermalBoost { self.thermalBoostSuppressedUntilCool = true }
                        self.errorMessage = tr("Không đọc được cảm biến nhiệt độ. Đã trả quạt về Hệ thống.",
                                               "Temperature sensors unavailable. Automatic control restored.")
                    case .unsafeTemperature:
                        self.mode = .system; self.activeTargetSpec = nil; self.targetRPM = 0
                        self.safetyTripped = true
                        if desired == .thermalBoost { self.thermalBoostSuppressedUntilCool = true }
                        self.errorMessage = tr("Nhiệt độ quá cao cho mức quạt đã chọn. Đã trả quạt về Hệ thống.",
                                               "Temperature is too high for the selected fan speed. Automatic control restored.")
                    case .unconfirmed, .missingSensorUnconfirmed, .unsafeTemperatureUnconfirmed:
                        self.mode = .unknown; self.activeTargetSpec = nil; self.targetRPM = 0; self.safetyTripped = true
                        if desired == .thermalBoost { self.thermalBoostSuppressedUntilCool = true }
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
        isBusy = false; manualRequested = false; pendingDesiredMode = nil; targetRPM = 0; activeTargetSpec = nil
        mode = confirmed ? .system : .unknown
        if !confirmed { errorMessage = unconfirmedMessage }
        else if !safetyTripped { errorMessage = nil }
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
            let version = list.isEmpty ? 0 : core.hardware.helperVersion()
            let confirmed = restore && !list.isEmpty ? core.restore(fans: list.map(\.id)) : nil
            DispatchQueue.main.async {
                guard let self, core.isCurrent(captured) else { return }
                self.publish(list)
                self.isHelperReady = version >= PrivilegedHelper.requiredFanVersion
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
            if fanCount == 0 { refreshHardware(restore: true) }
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
                    let validTelemetry = !list.isEmpty && list.allSatisfy { $0.hasValidRange && $0.actual != nil && $0.manual != nil }
                    let freshSample: FanThermalSample? = (sample?.isFresh(at: now) == true) ? sample : nil

                    if self.mode == .system {
                        // System already owns fan speed — never latch safetyTripped from idle monitoring.
                        if let freshSample {
                            self.lastBoostTempC = freshSample.peak
                            if validTelemetry && freshSample.peak < FanControlCore.recoveryTempC && self.safetyTripped {
                                self.safetyTripped = false
                                self.errorMessage = nil
                            }
                            if self.thermalBoostSuppressedUntilCool && freshSample.peak <= self.thermalBoostConfig.releaseTempC {
                                self.thermalBoostSuppressedUntilCool = false
                            }
                            if self.thermalBoostConfig.isEnabled
                                && self.isHelperReady
                                && self.isAvailable
                                && validTelemetry
                                && !self.thermalBoostSuppressedUntilCool
                                && freshSample.peak > self.thermalBoostConfig.triggerTempC
                                && freshSample.peak < FanControlCore.highSpeedMaxSafeTempC {
                                let spec = FanTargetSpec.absoluteRPM(self.thermalBoostConfig.targetRPM, floorHighCoolingWhenHot: true)
                                let disp = self.effectiveBoostDisplayRPM(for: list, peak: freshSample.peak)
                                self.request(target: spec, displayRPM: disp, mode: .thermalBoost)
                            }
                        }
                    } else if self.mode != .unknown {
                        let currentSpec = self.activeTargetSpec ?? .proportional(self.maxRPM > 0 ? self.targetRPM / self.maxRPM : 0)
                        let currentTargets = currentSpec.resolveTargets(for: list, peakTempC: freshSample?.peak)
                        let verdict = FanControlCore.evaluateThermalSafety(
                            sample: freshSample,
                            targets: currentTargets,
                            channels: list,
                            now: now
                        )
                        if !validTelemetry || verdict == .missingSensor {
                            self.safetyTripped = true
                            if self.mode == .thermalBoost { self.thermalBoostSuppressedUntilCool = true }
                            self.selectSystemInternal(userInitiated: false)
                            self.errorMessage = tr("Mất dữ liệu cảm biến nhiệt độ hoặc quạt: đang trả quạt về Hệ thống.",
                                                   "Missing temperature or fan sensor data: restoring automatic control.")
                        } else if case let .unsafeTemperature(peak, limit) = verdict {
                            self.safetyTripped = true
                            if self.mode == .thermalBoost { self.thermalBoostSuppressedUntilCool = true }
                            self.selectSystemInternal(userInitiated: false)
                            self.errorMessage = tr("Nhiệt độ đỉnh \(Int(peak.rounded()))°C vượt ngưỡng an toàn (\(Int(limit))°C): đang trả quạt về Hệ thống.",
                                                   "Peak temperature \(Int(peak.rounded()))°C exceeded safety limit (\(Int(limit))°C): restoring automatic control.")
                        } else if let freshSample {
                            self.lastBoostTempC = freshSample.peak
                            if freshSample.peak < FanControlCore.recoveryTempC && self.safetyTripped {
                                self.safetyTripped = false
                            }
                            if self.mode == .thermalBoost {
                                if !self.thermalBoostConfig.isEnabled || freshSample.peak <= self.thermalBoostConfig.releaseTempC {
                                    self.selectSystemInternal(userInitiated: false)
                                } else {
                                    let disp = self.effectiveBoostDisplayRPM(for: list, peak: freshSample.peak)
                                    if abs(disp - self.targetRPM) >= 150 {
                                        let spec = FanTargetSpec.absoluteRPM(self.thermalBoostConfig.targetRPM, floorHighCoolingWhenHot: true)
                                        self.request(target: spec, displayRPM: disp, mode: .thermalBoost)
                                    }
                                }
                            } else if self.mode == .curve,
                                      let srcTemp = freshSample.temperature(for: self.curveProfile.source) {
                                self.lastCurveTempC = srcTemp
                                let desiredPct = self.curveProfile.targetPercent(forTempC: srcTemp)
                                if FanCurveProfile.shouldApplyNewTarget(currentPercent: self.lastAppliedCurvePercent, desiredPercent: desiredPct) {
                                    self.lastAppliedCurvePercent = desiredPct
                                    self.request(target: .proportional(desiredPct / 100.0), displayRPM: self.rpm(forPercent: desiredPct), mode: .curve)
                                }
                            }
                        }
                    }
                }
                self.syncPolling()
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
        manualRequested = false
        activeTargetSpec = nil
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

// SPDX-License-Identifier: GPL-3.0-only
// HyperMac — PresenceLock Manager (Integrates PresenceMonitor into HyperMac)

import AVFoundation
import Combine
import Foundation

@MainActor
public final class PresenceLockManager: ObservableObject {
    public static let shared = PresenceLockManager()

    public static let featureEnabledKey = "hypermac_presence_lock_enabled"

    @Published public private(set) var isFeatureEnabled: Bool
    @Published public private(set) var hasCameraHardware: Bool
    @Published public private(set) var snapshot: MonitorSnapshot
    @Published public var intervalInputText: String
    @Published public var scheduleStartText: String
    @Published public var scheduleEndText: String
    @Published public var scheduleValidationError: String?
    @Published public private(set) var isInhibitedByHyperMac: Bool = false
    @Published public private(set) var inhibitReason: String?
    @Published public var isExpanded: Bool = false

    private let monitor: PresenceMonitor
    private let defaults: UserDefaults
    private let cameraHardwareProvider: @Sendable () -> Bool
    private let onFeatureToggleRefreshPermissions: @MainActor () -> Void
    private var cancellables: Set<AnyCancellable> = []
    private var pendingMonitorTask: Task<Void, Never>?
    private var transitionGeneration: UInt64 = 0
    private var isStarted = false
    private var userManuallyPaused = false
    private var isCaffeinateActive = false
    private var isVirtualDisplayActive = false

    public convenience init() {
        let isDryRun = ProcessInfo.processInfo.environment["HYPERMAC_PRESENCE_DRY_RUN"] == "1"
            || ProcessInfo.processInfo.arguments.contains("--presence-dry-run")
        let isPreview = ProcessInfo.processInfo.environment["HYPERMAC_PREVIEW"] == "1"
        let isTesting = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || ProcessInfo.processInfo.arguments.contains(where: { $0.contains("xctest") || $0.contains("swiftpm-testing-helper") })

        if !isPreview && !isTesting {
            // Stop any running standalone PresenceLock (e.g. after ZIP/DMG drag-install) so two
            // monitors never compete for the camera or lock the screen independently.
            PresenceLockMigration.retireRunningStandalonePresenceLock()
            let migration = PresenceLockMigration.migrateIfNeeded(
                isLegacyLoginItemActive: {
                    LaunchAtLoginManager.isLegacyLoginItemActive(name: PresenceLockMigration.legacyLoginItemName)
                }
            )
            if migration.shouldEnableLaunchAtLogin {
                // Always invoke setEnabled(true) rather than trusting stale cached `isEnabled`,
                // and mark login migration complete ONLY once registration is confirmed active.
                LaunchAtLoginManager.shared.setEnabled(true) { succeeded in
                    guard succeeded else { return }
                    PresenceLockMigration.markLoginMigrationCompleted()
                    DispatchQueue.global(qos: .utility).async {
                        LaunchAtLoginManager.removeLegacyLoginItem(name: PresenceLockMigration.legacyLoginItemName)
                    }
                }
            }
        }

        let intervalStore = UserDefaultsCheckIntervalStore()
        let scheduleStore = UserDefaultsActiveScheduleStore()
        let locker: ScreenLocking = (isDryRun || isPreview) ? DryRunScreenLocker() : MacOSScreenLocker()
        let monitor = PresenceMonitor(
            checker: VisionCameraPresenceChecker(),
            screenLocker: locker,
            sessionObserver: MacOSSystemSessionObserver(),
            timerScheduler: MacOSTimerScheduler(),
            clock: SystemClock(),
            activityManager: MacOSAppActivityManager(),
            inputIdleProvider: MacOSUserInputIdleProvider(),
            intervalStore: intervalStore,
            scheduleStore: scheduleStore
        )

        self.init(
            monitor: monitor,
            defaults: .standard,
            observeHyperMacManagers: !isPreview,
            cameraHardwareProvider: { AVCaptureDevice.default(for: .video) != nil },
            onFeatureToggleRefreshPermissions: {
                PermissionsManager.shared.refreshStatus()
            }
        )
    }

    public init(
        monitor: PresenceMonitor,
        defaults: UserDefaults = .standard,
        observeHyperMacManagers: Bool = false,
        cameraHardwareProvider: @escaping @Sendable () -> Bool = { AVCaptureDevice.default(for: .video) != nil },
        onFeatureToggleRefreshPermissions: @escaping @MainActor () -> Void = {}
    ) {
        self.monitor = monitor
        self.defaults = defaults
        self.cameraHardwareProvider = cameraHardwareProvider
        self.onFeatureToggleRefreshPermissions = onFeatureToggleRefreshPermissions
        self.hasCameraHardware = cameraHardwareProvider()

        if defaults.object(forKey: Self.featureEnabledKey) != nil {
            self.isFeatureEnabled = defaults.bool(forKey: Self.featureEnabledKey)
        } else {
            self.isFeatureEnabled = true
        }

        let initial = monitor.snapshot
        self.snapshot = initial
        self.intervalInputText = "\(Int(initial.checkIntervalSeconds))"
        self.scheduleStartText = initial.activeSchedule.start.formatted
        self.scheduleEndText = initial.activeSchedule.end.formatted

        monitor.onSnapshotChange = { [weak self] updated in
            guard let self else { return }
            let intervalChanged = updated.checkIntervalSeconds != self.snapshot.checkIntervalSeconds
            let scheduleChanged = updated.activeSchedule != self.snapshot.activeSchedule
            self.snapshot = updated
            if intervalChanged {
                self.intervalInputText = "\(Int(updated.checkIntervalSeconds))"
            }
            if scheduleChanged {
                self.scheduleStartText = updated.activeSchedule.start.formatted
                self.scheduleEndText = updated.activeSchedule.end.formatted
                self.scheduleValidationError = nil
            }
        }

        if observeHyperMacManagers {
            bindHyperMacInhibitors()
        }
    }

    private func bindHyperMacInhibitors() {
        isCaffeinateActive = CaffeinateManager.shared.isActive
        isVirtualDisplayActive = VirtualDisplayManager.shared.isVirtualDisplayActive
        recomputeInhibitState()

        CaffeinateManager.shared.$isActive
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] active in
                self?.updateInhibitors(caffeinate: active, virtualDisplay: self?.isVirtualDisplayActive ?? false)
            }
            .store(in: &cancellables)

        VirtualDisplayManager.shared.$isVirtualDisplayActive
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] active in
                self?.updateInhibitors(caffeinate: self?.isCaffeinateActive ?? false, virtualDisplay: active)
            }
            .store(in: &cancellables)
    }

    /// Exposed for unit testing Caffeinate / Virtual Display inhibit behavior.
    public func updateInhibitors(caffeinate: Bool, virtualDisplay: Bool) {
        isCaffeinateActive = caffeinate
        isVirtualDisplayActive = virtualDisplay
        recomputeInhibitState()
    }

    private func recomputeInhibitState() {
        let shouldInhibit = isCaffeinateActive || isVirtualDisplayActive
        let reason: String?
        if isCaffeinateActive && isVirtualDisplayActive {
            reason = tr("Tạm nhường cho Chống sleep & Màn hình ảo", "Deferred while Keep Awake & Virtual Display are active")
        } else if isCaffeinateActive {
            reason = tr("Tạm nhường cho Chống sleep màn", "Deferred while Keep Screen Awake is active")
        } else if isVirtualDisplayActive {
            reason = tr("Tạm nhường cho Màn hình ảo", "Deferred while Virtual Display is active")
        } else {
            reason = nil
        }

        isInhibitedByHyperMac = shouldInhibit
        inhibitReason = reason

        guard isStarted else { return }
        reconcileMonitorState()
    }

    /// Single source of truth driving `PresenceMonitor` from `(isStarted, isFeatureEnabled,
    /// hasCameraHardware, isInhibitedByHyperMac, userManuallyPaused)`.
    /// Cancels any queued async start/resume task so rapid toggles or inhibition transitions
    /// can never reactivate camera monitoring after disable/stop/inhibit/pause.
    private func reconcileMonitorState() {
        pendingMonitorTask?.cancel()
        pendingMonitorTask = nil
        transitionGeneration &+= 1
        let gen = transitionGeneration

        hasCameraHardware = cameraHardwareProvider()

        guard isStarted, isFeatureEnabled, hasCameraHardware else {
            monitor.stop()
            return
        }

        if isInhibitedByHyperMac || userManuallyPaused {
            monitor.pause()
            return
        }

        pendingMonitorTask = Task { @MainActor [weak self] in
            guard let self else { return }
            guard !Task.isCancelled, self.transitionGeneration == gen else { return }
            guard self.isStarted,
                  self.isFeatureEnabled,
                  self.hasCameraHardware,
                  !self.isInhibitedByHyperMac,
                  !self.userManuallyPaused else {
                return
            }

            if self.monitor.snapshot.state == .pausedByUser {
                await self.monitor.resume()
            } else {
                await self.monitor.start()
            }

            guard !Task.isCancelled, self.transitionGeneration == gen else { return }
            if !self.isStarted || !self.isFeatureEnabled || !self.hasCameraHardware {
                self.monitor.stop()
            } else if self.isInhibitedByHyperMac || self.userManuallyPaused {
                self.monitor.pause()
            }
        }
    }

    public func startIfEnabled() {
        guard !isStarted else { return }
        isStarted = true
        reconcileMonitorState()
    }

    public func setFeatureEnabled(_ enabled: Bool) {
        guard isFeatureEnabled != enabled else { return }
        commitAllPendingInputs()
        isFeatureEnabled = enabled
        defaults.set(enabled, forKey: Self.featureEnabledKey)
        onFeatureToggleRefreshPermissions()
        userManuallyPaused = false
        if enabled {
            isStarted = true
        }
        reconcileMonitorState()
    }

    public func setPopoverVisible(_ visible: Bool) {
        if visible {
            let hadCamera = hasCameraHardware
            hasCameraHardware = cameraHardwareProvider()
            monitor.reconcileSessionLockState()
            if hasCameraHardware != hadCamera && isStarted {
                reconcileMonitorState()
            } else if hasCameraHardware && isFeatureEnabled && !isInhibitedByHyperMac && !userManuallyPaused {
                monitor.refreshPermissionIfNeeded()
            }
        } else {
            commitAllPendingInputs()
        }
    }

    public func stopSync() {
        commitAllPendingInputs()
        pendingMonitorTask?.cancel()
        pendingMonitorTask = nil
        transitionGeneration &+= 1
        isStarted = false
        monitor.stop()
    }

    // MARK: - Controls

    public func togglePauseResume() {
        guard isFeatureEnabled, hasCameraHardware, !isInhibitedByHyperMac else { return }
        switch snapshot.state {
        case .monitoring, .checking, .pausedOutsideSchedule:
            userManuallyPaused = true
            reconcileMonitorState()
        case .pausedByUser, .idle, .permissionRequired:
            userManuallyPaused = false
            reconcileMonitorState()
        case .pausedScreenLocked:
            break
        }
    }

    public func checkNow() {
        commitAllPendingInputs()
        guard isFeatureEnabled, hasCameraHardware, !isInhibitedByHyperMac else { return }
        monitor.checkNow()
    }

    public func applyIntervalSeconds(_ seconds: TimeInterval) {
        let clamped = PresenceMonitor.clampCheckInterval(seconds, fallback: snapshot.checkIntervalSeconds)
        intervalInputText = "\(Int(clamped))"
        monitor.updateCheckInterval(clamped)
    }

    public func commitIntervalInput() {
        let trimmed = intervalInputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = Double(trimmed), parsed.isFinite else {
            intervalInputText = "\(Int(snapshot.checkIntervalSeconds))"
            return
        }
        applyIntervalSeconds(parsed)
    }

    public func setScheduleEnabled(_ enabled: Bool) {
        let current = snapshot.activeSchedule
        if let pending = parsePendingScheduleHours() {
            scheduleValidationError = nil
            monitor.updateActiveSchedule(
                ActiveSchedule(
                    isEnabled: enabled,
                    start: pending.start,
                    end: pending.end,
                    activeWeekdays: current.activeWeekdays
                )
            )
            return
        }
        monitor.updateActiveSchedule(
            ActiveSchedule(
                isEnabled: enabled,
                start: current.start,
                end: current.end,
                activeWeekdays: current.activeWeekdays
            )
        )
        if !enabled {
            scheduleValidationError = nil
        }
    }

    public func toggleWeekday(_ weekday: Weekday) {
        let current = snapshot.activeSchedule
        var updated = current.activeWeekdays
        if updated.contains(weekday) {
            updated.remove(weekday)
        } else {
            updated.insert(weekday)
        }
        applyWeekdaysPreservingPendingHours(updated)
    }

    public func selectWeekdayPreset(_ weekdays: Set<Weekday>) {
        applyWeekdaysPreservingPendingHours(weekdays)
    }

    public func applyDefaultOfficeHours() {
        scheduleValidationError = nil
        monitor.updateActiveSchedule(.defaultOfficeHours)
    }

    @discardableResult
    public func commitScheduleInputs() -> Bool {
        let trimmedStart = scheduleStartText.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedEnd = scheduleEndText.trimmingCharacters(in: .whitespacesAndNewlines)

        guard let start = TimeOfDay.parse(trimmedStart) else {
            scheduleValidationError = tr("Giờ bắt đầu không hợp lệ (ví dụ 09:00).", "Invalid start time (e.g. 09:00).")
            return false
        }
        guard let end = TimeOfDay.parse(trimmedEnd) else {
            scheduleValidationError = tr("Giờ kết thúc không hợp lệ (ví dụ 17:30).", "Invalid end time (e.g. 17:30).")
            return false
        }
        guard start != end else {
            scheduleValidationError = tr("Giờ bắt đầu và kết thúc không được trùng nhau.", "Start and end time must differ.")
            return false
        }

        scheduleValidationError = nil
        monitor.updateActiveSchedule(
            ActiveSchedule(
                isEnabled: true,
                start: start,
                end: end,
                activeWeekdays: snapshot.activeSchedule.activeWeekdays
            )
        )
        return true
    }

    public func commitAllPendingInputs() {
        commitIntervalInput()
        if snapshot.activeSchedule.isEnabled {
            let trimmedStart = scheduleStartText.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedEnd = scheduleEndText.trimmingCharacters(in: .whitespacesAndNewlines)
            let current = snapshot.activeSchedule
            if trimmedStart != current.start.formatted || trimmedEnd != current.end.formatted {
                if !commitScheduleInputs() {
                    scheduleStartText = current.start.formatted
                    scheduleEndText = current.end.formatted
                    scheduleValidationError = nil
                }
            }
        }
    }

    private func parsePendingScheduleHours() -> (start: TimeOfDay, end: TimeOfDay)? {
        let trimmedStart = scheduleStartText.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedEnd = scheduleEndText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let start = TimeOfDay.parse(trimmedStart),
              let end = TimeOfDay.parse(trimmedEnd),
              start != end else {
            return nil
        }
        return (start, end)
    }

    private func applyWeekdaysPreservingPendingHours(_ weekdays: Set<Weekday>) {
        let current = snapshot.activeSchedule
        if let pending = parsePendingScheduleHours() {
            scheduleValidationError = nil
            monitor.updateActiveSchedule(
                ActiveSchedule(
                    isEnabled: true,
                    start: pending.start,
                    end: pending.end,
                    activeWeekdays: weekdays
                )
            )
            return
        }
        monitor.updateActiveSchedule(
            ActiveSchedule(
                isEnabled: true,
                start: current.start,
                end: current.end,
                activeWeekdays: weekdays
            )
        )
    }
}

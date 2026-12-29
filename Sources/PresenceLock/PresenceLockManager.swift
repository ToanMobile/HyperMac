// SPDX-License-Identifier: GPL-3.0-only
// HyperMac — PresenceLock Manager (Integrates PresenceMonitor into HyperMac)

import AppKit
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
    private let shouldPerformLegacyMigration: Bool
    private let intervalStoreForReload: CheckIntervalStoring?
    private let scheduleStoreForReload: ActiveScheduleStoring?
    private var cancellables: Set<AnyCancellable> = []
    private var deviceObservers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var pendingMonitorTask: Task<Void, Never>?
    private var migrationTask: Task<Void, Never>?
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
            },
            shouldPerformLegacyMigration: !isPreview && !isTesting,
            intervalStoreForReload: intervalStore,
            scheduleStoreForReload: scheduleStore
        )
    }

    public init(
        monitor: PresenceMonitor,
        defaults: UserDefaults = .standard,
        observeHyperMacManagers: Bool = false,
        cameraHardwareProvider: @escaping @Sendable () -> Bool = { AVCaptureDevice.default(for: .video) != nil },
        onFeatureToggleRefreshPermissions: @escaping @MainActor () -> Void = {},
        shouldPerformLegacyMigration: Bool = false,
        intervalStoreForReload: CheckIntervalStoring? = nil,
        scheduleStoreForReload: ActiveScheduleStoring? = nil
    ) {
        self.monitor = monitor
        self.defaults = defaults
        self.cameraHardwareProvider = cameraHardwareProvider
        self.onFeatureToggleRefreshPermissions = onFeatureToggleRefreshPermissions
        self.shouldPerformLegacyMigration = shouldPerformLegacyMigration
        self.intervalStoreForReload = intervalStoreForReload
        self.scheduleStoreForReload = scheduleStoreForReload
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
        installCameraHardwareObservers()
        if shouldPerformLegacyMigration {
            installStandalonePresenceLockWatcher()
            startLegacyMigrationThenMonitor()
        } else {
            reconcileMonitorState()
        }
    }

    private func installCameraHardwareObservers() {
        guard deviceObservers.isEmpty else { return }
        let nc = NotificationCenter.default
        for name in [
            AVCaptureDevice.wasConnectedNotification,
            AVCaptureDevice.wasDisconnectedNotification,
        ] {
            deviceObservers.append(
                nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.handleCameraHardwareChanged()
                    }
                }
            )
        }
    }

    private func installStandalonePresenceLockWatcher() {
        guard workspaceObservers.isEmpty else { return }
        let ws = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(
            ws.addObserver(
                forName: NSWorkspace.didLaunchApplicationNotification,
                object: nil,
                queue: .main
            ) { note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.bundleIdentifier == PresenceLockMigration.legacyBundleIdentifier else {
                    return
                }
                _ = app.terminate()
            }
        )
    }

    private func handleCameraHardwareChanged() {
        let nowHasCamera = cameraHardwareProvider()
        let changed = (nowHasCamera != hasCameraHardware)
        hasCameraHardware = nowHasCamera
        if changed {
            onFeatureToggleRefreshPermissions()
        }
        if isStarted {
            reconcileMonitorState()
        }
    }

    /// Runs standalone PresenceLock termination + settings/login migration asynchronously (never
    /// blocking the main thread with AppleScript at launch!), reloads migrated settings into
    /// `PresenceMonitor`, and only retires the verified standalone login item and bundle after
    /// HyperMac's own Launch at Login is confirmed active.
    private func startLegacyMigrationThenMonitor() {
        let needsWork = !defaults.bool(forKey: PresenceLockMigration.migratedFlagKey)
            || !defaults.bool(forKey: PresenceLockMigration.loginMigratedFlagKey)
            || !NSRunningApplication.runningApplications(withBundleIdentifier: PresenceLockMigration.legacyBundleIdentifier).isEmpty
        guard needsWork else {
            reconcileMonitorState()
            return
        }

        migrationTask?.cancel()
        migrationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // 1. Wait for any running standalone PresenceLock to exit & flush its preferences.
            _ = await PresenceLockMigration.waitForStandaloneTermination(maxWaitSeconds: 3.0)
            guard !Task.isCancelled, self.isStarted else { return }

            // 2. Run preference + login-item inspection off the main thread so System Events
            //    AppleScript never stalls app launch.
            let migration: PresenceLockMigrationResult = await withCheckedContinuation { cont in
                DispatchQueue.global(qos: .utility).async {
                    let result = PresenceLockMigration.migrateIfNeeded(
                        isLegacyLoginItemActive: { bundlePath in
                            LaunchAtLoginManager.isLegacyLoginItemActive(bundlePath: bundlePath)
                        }
                    )
                    cont.resume(returning: result)
                }
            }
            guard !Task.isCancelled, self.isStarted else { return }

            // 3. Reload newly migrated interval/schedule into the live monitor before starting it.
            if migration.didMigrateSettings {
                if let migratedInterval = self.intervalStoreForReload?.loadCheckIntervalSeconds() {
                    self.monitor.updateCheckInterval(migratedInterval)
                }
                if let migratedSchedule = self.scheduleStoreForReload?.loadActiveSchedule() {
                    self.monitor.updateActiveSchedule(migratedSchedule)
                }
            }

            // 4. Start monitoring immediately with the migrated settings.
            self.reconcileMonitorState()

            // 5. Migrate Launch at Login and retire verified legacy login item & bundle ONLY
            //    after each step is confirmed successful.
            let legacyPath = migration.legacyBundlePath
            if migration.shouldEnableLaunchAtLogin {
                LaunchAtLoginManager.shared.setEnabled(true) { succeeded in
                    guard succeeded else { return }
                    DispatchQueue.global(qos: .utility).async {
                        let loginRemoved = LaunchAtLoginManager.removeLegacyLoginItem(bundlePath: legacyPath)
                        let bundleRetired = PresenceLockMigration.retireVerifiedLegacyBundle(at: legacyPath)
                        if loginRemoved && bundleRetired {
                            DispatchQueue.main.async {
                                PresenceLockMigration.markLoginMigrationCompleted()
                            }
                        }
                    }
                }
            } else if migration.shouldRetireLegacyArtifacts {
                DispatchQueue.global(qos: .utility).async {
                    let bundleRetired = PresenceLockMigration.retireVerifiedLegacyBundle(at: legacyPath)
                    if bundleRetired {
                        DispatchQueue.main.async {
                            PresenceLockMigration.markLoginMigrationCompleted()
                        }
                    }
                }
            }
        }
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
            installCameraHardwareObservers()
        }
        reconcileMonitorState()
    }

    public func setPopoverVisible(_ visible: Bool) {
        if visible {
            let hadCamera = hasCameraHardware
            hasCameraHardware = cameraHardwareProvider()
            monitor.reconcileSessionLockState()
            if hasCameraHardware != hadCamera {
                onFeatureToggleRefreshPermissions()
                if isStarted {
                    reconcileMonitorState()
                }
            } else if hasCameraHardware && isFeatureEnabled && !isInhibitedByHyperMac && !userManuallyPaused {
                monitor.refreshPermissionIfNeeded()
            }
        } else {
            commitAllPendingInputs()
        }
    }

    public func stopSync() {
        commitAllPendingInputs()
        migrationTask?.cancel()
        migrationTask = nil
        pendingMonitorTask?.cancel()
        pendingMonitorTask = nil
        transitionGeneration &+= 1
        let nc = NotificationCenter.default
        for obs in deviceObservers { nc.removeObserver(obs) }
        deviceObservers.removeAll()
        let ws = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers { ws.removeObserver(obs) }
        workspaceObservers.removeAll()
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

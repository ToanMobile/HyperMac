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
    @Published public private(set) var isMigratingLegacy: Bool = false
    private final class RetirementGuard: @unchecked Sendable {
        private let lock = NSLock()
        private var isStarted: Bool = false
        private var isBlocked: Bool = false
        private var generation: UInt64 = 0

        func update(isStarted: Bool, isBlocked: Bool, generation: UInt64) {
            lock.lock()
            self.isStarted = isStarted
            self.isBlocked = isBlocked
            self.generation = generation
            lock.unlock()
        }

        func markBlocked() {
            lock.lock()
            self.isBlocked = true
            self.generation &+= 1
            lock.unlock()
        }

        func canRetire(expectedGeneration: UInt64) -> Bool {
            lock.lock()
            let ok = isStarted && !isBlocked && generation == expectedGeneration
            lock.unlock()
            return ok
        }
    }

    @Published public private(set) var isBlockedByRunningStandalone: Bool = false {
        didSet { syncRetirementGuard() }
    }
    @Published public private(set) var needsLaunchAtLoginConfirmation: Bool = false
    @Published public var isExpanded: Bool = false

    private let retirementGuard = RetirementGuard()

    private let monitor: PresenceMonitor
    private let defaults: UserDefaults
    private let cameraHardwareProvider: @Sendable () -> Bool
    private let onFeatureToggleRefreshPermissions: @MainActor () -> Void
    private let shouldCheckRunningStandalone: Bool
    private let shouldPerformLegacyMigration: Bool
    private let standaloneTerminationProvider: @MainActor () async -> Bool
    private let hasRunningStandaloneProvider: @MainActor () -> Bool
    private let intervalStoreForReload: CheckIntervalStoring?
    private let scheduleStoreForReload: ActiveScheduleStoring?
    private var pendingConfirmationLegacyBundlePaths: [String] = []
    private var observedStandaloneBundlePaths: Set<String> = []
    private var cancellables: Set<AnyCancellable> = []
    private var deviceObservers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var pendingMonitorTask: Task<Void, Never>?
    private var migrationTask: Task<Void, Never>?
    private var migrationGeneration: UInt64 = 0 {
        didSet { syncRetirementGuard() }
    }
    private var transitionGeneration: UInt64 = 0
    private var isStarted = false {
        didSet { syncRetirementGuard() }
    }

    private func syncRetirementGuard() {
        retirementGuard.update(
            isStarted: isStarted,
            isBlocked: isBlockedByRunningStandalone,
            generation: migrationGeneration
        )
    }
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

        let isVerifiedAppBundle = Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier == "com.opensource.hypermac"
        self.init(
            monitor: monitor,
            defaults: .standard,
            observeHyperMacManagers: !isPreview,
            cameraHardwareProvider: { AVCaptureDevice.default(for: .video) != nil },
            onFeatureToggleRefreshPermissions: {
                PermissionsManager.shared.refreshStatus()
            },
            shouldCheckRunningStandalone: !isPreview && !isTesting,
            shouldPerformLegacyMigration: !isPreview && !isTesting && !isDryRun && isVerifiedAppBundle,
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
        shouldCheckRunningStandalone: Bool = false,
        shouldPerformLegacyMigration: Bool = false,
        standaloneTerminationProvider: (@MainActor () async -> Bool)? = nil,
        hasRunningStandaloneProvider: (@MainActor () -> Bool)? = nil,
        intervalStoreForReload: CheckIntervalStoring? = nil,
        scheduleStoreForReload: ActiveScheduleStoring? = nil
    ) {
        self.monitor = monitor
        self.defaults = defaults
        self.cameraHardwareProvider = cameraHardwareProvider
        self.onFeatureToggleRefreshPermissions = onFeatureToggleRefreshPermissions
        self.shouldCheckRunningStandalone = shouldCheckRunningStandalone || shouldPerformLegacyMigration
        self.shouldPerformLegacyMigration = shouldPerformLegacyMigration
        self.standaloneTerminationProvider = standaloneTerminationProvider ?? {
            await PresenceLockMigration.waitForStandaloneTermination(maxWaitSeconds: 3.0)
        }
        self.hasRunningStandaloneProvider = hasRunningStandaloneProvider ?? {
            !NSRunningApplication.runningApplications(
                withBundleIdentifier: PresenceLockMigration.legacyBundleIdentifier
            ).allSatisfy(\.isTerminated)
        }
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

        guard isStarted, isFeatureEnabled, hasCameraHardware, !isBlockedByRunningStandalone, !isMigratingLegacy else {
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
                  !self.isBlockedByRunningStandalone,
                  !self.isMigratingLegacy,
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
            if !self.isStarted || !self.isFeatureEnabled || !self.hasCameraHardware || self.isBlockedByRunningStandalone || self.isMigratingLegacy {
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
        } else if shouldCheckRunningStandalone {
            installStandalonePresenceLockWatcher()
            isBlockedByRunningStandalone = hasRunningStandaloneProvider()
            reconcileMonitorState()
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
            ) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.bundleIdentifier == PresenceLockMigration.legacyBundleIdentifier else {
                    return
                }
                self?.retirementGuard.markBlocked()
                let path = app.bundleURL?.path
                Task { @MainActor [weak self] in
                    if let self, self.shouldPerformLegacyMigration, let path, !path.isEmpty {
                        self.recordObservedStandalonePath(path)
                    }
                    self?.handleLateStandaloneLaunch()
                }
            }
        )
        workspaceObservers.append(
            ws.addObserver(
                forName: NSWorkspace.didTerminateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.bundleIdentifier == PresenceLockMigration.legacyBundleIdentifier else {
                    return
                }
                let path = app.bundleURL?.path
                Task { @MainActor [weak self] in
                    if let self, self.shouldPerformLegacyMigration, let path, !path.isEmpty {
                        self.recordObservedStandalonePath(path)
                    }
                    self?.handleStandaloneTerminatedNotification()
                }
            }
        )
    }

    private func recordObservedStandalonePath(_ path: String) {
        guard !path.isEmpty else { return }
        observedStandaloneBundlePaths.insert(path)
        var saved = Set(defaults.stringArray(forKey: PresenceLockMigration.pendingStandalonePathsKey) ?? [])
        if saved.insert(path).inserted {
            defaults.set(Array(saved), forKey: PresenceLockMigration.pendingStandalonePathsKey)
        }
    }

    private func clearRetiredStandalonePath(_ path: String) {
        observedStandaloneBundlePaths.remove(path)
        var saved = Set(defaults.stringArray(forKey: PresenceLockMigration.pendingStandalonePathsKey) ?? [])
        if saved.remove(path) != nil {
            defaults.set(Array(saved), forKey: PresenceLockMigration.pendingStandalonePathsKey)
        }
    }

    /// Routes late launches of standalone `com.local.PresenceLock` through the exact same
    /// fail-closed blocking & termination path as initial startup so two monitors NEVER coexist.
    internal func handleLateStandaloneLaunch() {
        migrationGeneration &+= 1
        needsLaunchAtLoginConfirmation = false
        isBlockedByRunningStandalone = true
        reconcileMonitorState()
        if shouldPerformLegacyMigration {
            startLegacyMigrationThenMonitor(forceCheck: true)
        }
    }

    private func handleStandaloneTerminatedNotification() {
        guard isBlockedByRunningStandalone, !hasRunningStandaloneProvider() else { return }
        if shouldPerformLegacyMigration {
            startLegacyMigrationThenMonitor(forceCheck: true)
        } else {
            isBlockedByRunningStandalone = false
            reconcileMonitorState()
        }
    }

    private func handleCameraHardwareChanged() {
        let nowHasCamera = cameraHardwareProvider()
        let changed = (nowHasCamera != hasCameraHardware)
        hasCameraHardware = nowHasCamera
        if changed {
            onFeatureToggleRefreshPermissions()
            if isStarted {
                reconcileMonitorState()
            }
        }
    }

    /// Runs standalone PresenceLock termination + settings/login migration asynchronously:
    /// - Sets `isBlockedByRunningStandalone = true` synchronously BEFORE awaiting termination so no
    ///   camera/inhibitor/popover event can start a competing monitor while standalone is still exiting.
    /// - If `standaloneTerminationProvider()` returns `false`, keeps `isBlockedByRunningStandalone = true`
    ///   and aborts without migrating flags, starting monitoring, or trashing any bundle.
    /// - Only retires a confirmed System Events login item BEFORE trashing the verified bundle.
    private func startLegacyMigrationThenMonitor(forceCheck: Bool = false) {
        let runningApps = NSRunningApplication
            .runningApplications(withBundleIdentifier: PresenceLockMigration.legacyBundleIdentifier)
        for path in runningApps.compactMap({ $0.bundleURL?.path }) {
            recordObservedStandalonePath(path)
        }
        let persistedPaths = defaults.stringArray(forKey: PresenceLockMigration.pendingStandalonePathsKey) ?? []
        for path in persistedPaths { observedStandaloneBundlePaths.insert(path) }

        let runningStandalone = hasRunningStandaloneProvider()
        let hasTrace = runningStandalone
            || !observedStandaloneBundlePaths.isEmpty
            || PresenceLockMigration.hasAnyLegacyTrace()
        let needsWork = forceCheck
            || runningStandalone
            || !observedStandaloneBundlePaths.isEmpty
            || (hasTrace && (!defaults.bool(forKey: PresenceLockMigration.migratedFlagKey)
                || !defaults.bool(forKey: PresenceLockMigration.loginMigratedFlagKey)))

        guard needsWork else {
            if !defaults.bool(forKey: PresenceLockMigration.migratedFlagKey) {
                defaults.set(true, forKey: PresenceLockMigration.migratedFlagKey)
            }
            if !defaults.bool(forKey: PresenceLockMigration.loginMigratedFlagKey) {
                defaults.set(true, forKey: PresenceLockMigration.loginMigratedFlagKey)
            }
            isMigratingLegacy = false
            isBlockedByRunningStandalone = false
            reconcileMonitorState()
            return
        }

        // Synchronously block PresenceMonitor ONLY until standalone termination + settings copy finish.
        migrationGeneration &+= 1
        let migGen = migrationGeneration
        needsLaunchAtLoginConfirmation = false
        isMigratingLegacy = true
        isBlockedByRunningStandalone = runningStandalone
        reconcileMonitorState()

        let extraPaths = Array(observedStandaloneBundlePaths)

        migrationTask?.cancel()
        migrationTask = Task { @MainActor [weak self] in
            guard let self else { return }

            // 1. Wait for confirmed exit of any running standalone PresenceLock.
            let terminated = await self.standaloneTerminationProvider()
            guard !Task.isCancelled, self.isStarted, self.migrationGeneration == migGen else { return }
            guard terminated && !self.hasRunningStandaloneProvider() else {
                self.isMigratingLegacy = false
                self.isBlockedByRunningStandalone = true
                self.reconcileMonitorState()
                return
            }
            self.isBlockedByRunningStandalone = false

            // 2. Migrate interval & schedule settings immediately and UNBLOCK camera monitoring
            //    BEFORE awaiting System Events / Automation prompts so camera protection is never held up.
            if PresenceLockMigration.migrateSettingsIfNeeded(to: self.defaults) {
                if let migratedInterval = self.intervalStoreForReload?.loadCheckIntervalSeconds() {
                    self.monitor.updateCheckInterval(migratedInterval)
                }
                if let migratedSchedule = self.scheduleStoreForReload?.loadActiveSchedule() {
                    self.monitor.updateActiveSchedule(migratedSchedule)
                }
            }
            self.isMigratingLegacy = false
            self.reconcileMonitorState()

            // 3. Query System Events off the main thread for EVERY verified candidate path.
            let preQueryLoginGen = LaunchAtLoginManager.shared.currentGeneration
            let candidates = PresenceLockMigration.verifiedLegacyBundlePaths(extraPaths: extraPaths)
            let precheckedStatuses: [String: Bool?]
            if !candidates.isEmpty {
                precheckedStatuses = await withCheckedContinuation { cont in
                    DispatchQueue.global(qos: .utility).async {
                        var map: [String: Bool?] = [:]
                        for path in candidates {
                            map[path] = LaunchAtLoginManager.isLegacyLoginItemActive(bundlePath: path)
                        }
                        cont.resume(returning: map)
                    }
                }
            } else {
                precheckedStatuses = [:]
            }
            guard !Task.isCancelled, self.isStarted, self.migrationGeneration == migGen else { return }

            // 4. Refresh authoritative HyperMac login status AFTER System Events completes so any
            //    toggle the user made while Automation was pending is respected.
            let hyperMacLoginEnabled = await LaunchAtLoginManager.shared.refreshSystemStatus()
            guard !Task.isCancelled, self.isStarted, self.migrationGeneration == migGen else { return }

            let migration = PresenceLockMigration.migrateIfNeeded(
                to: self.defaults,
                isHyperMacLaunchAtLoginEnabled: hyperMacLoginEnabled,
                extraBundlePaths: extraPaths,
                isLegacyLoginItemActive: { precheckedStatuses[$0] ?? nil }
            )

            // 5. Ordered, fail-closed Launch at Login migration & verified bundle retirement across resolved copies.
            let allPaths = migration.allLegacyBundlePaths
            let loginPaths = migration.confirmedLoginItemPaths
            if migration.needsLaunchAtLoginConfirmation {
                self.pendingConfirmationLegacyBundlePaths = allPaths
                self.needsLaunchAtLoginConfirmation = true
            } else if migration.shouldEnableLaunchAtLogin {
                guard LaunchAtLoginManager.shared.currentGeneration == preQueryLoginGen else { return }
                LaunchAtLoginManager.shared.setEnabled(true) { [weak self] succeeded in
                    guard let self, succeeded else { return }
                    let postGen = LaunchAtLoginManager.shared.currentGeneration
                    Task { @MainActor [weak self] in
                        guard let self, LaunchAtLoginManager.shared.currentGeneration == postGen else { return }
                        await self.retireLegacyPathsSafely(
                            loginItemPaths: loginPaths,
                            bundlePaths: allPaths,
                            expectedGeneration: migGen,
                            expectedLoginGeneration: postGen,
                            markCompleteIfNoIndeterminate: !migration.loginStatusIndeterminate
                        )
                    }
                }
            } else if migration.shouldRetireLegacyArtifacts {
                await self.retireLegacyPathsSafely(
                    loginItemPaths: [],
                    bundlePaths: allPaths,
                    expectedGeneration: migGen,
                    expectedLoginGeneration: preQueryLoginGen,
                    markCompleteIfNoIndeterminate: !migration.loginStatusIndeterminate
                )
            } else if candidates.isEmpty && !migration.loginStatusIndeterminate {
                for stalePath in extraPaths {
                    self.clearRetiredStandalonePath(stalePath)
                }
            }
        }
    }

    /// Revalidates `isStarted`, `migrationGeneration`, and standalone liveness on MainActor AND
    /// immediately inside the utility-queue closure before each destructive step (login-item removal
    /// and verified bundle Trash) so a late relaunch during queue scheduling cannot be trashed.
    @discardableResult
    private func retireLegacyPathsSafely(
        loginItemPaths: [String],
        bundlePaths: [String],
        expectedGeneration: UInt64,
        expectedLoginGeneration: UInt64? = nil,
        markCompleteIfNoIndeterminate: Bool
    ) async -> Bool {
        let guardState = retirementGuard
        let loginMgr = LaunchAtLoginManager.shared
        for path in loginItemPaths {
            guard isStarted,
                  migrationGeneration == expectedGeneration,
                  expectedLoginGeneration == nil || loginMgr.currentGeneration == expectedLoginGeneration,
                  !isBlockedByRunningStandalone,
                  !hasRunningStandaloneProvider() else { return false }
            let removed: Bool = await withCheckedContinuation { cont in
                DispatchQueue.global(qos: .utility).async {
                    guard guardState.canRetire(expectedGeneration: expectedGeneration),
                          expectedLoginGeneration == nil || loginMgr.threadSafeGeneration == expectedLoginGeneration,
                          NSRunningApplication.runningApplications(
                            withBundleIdentifier: PresenceLockMigration.legacyBundleIdentifier
                          ).isEmpty else {
                        cont.resume(returning: false)
                        return
                    }
                    cont.resume(returning: LaunchAtLoginManager.removeLegacyLoginItem(bundlePath: path))
                }
            }
            guard removed else { return false }
        }
        var allRetired = true
        for path in bundlePaths {
            guard isStarted,
                  migrationGeneration == expectedGeneration,
                  expectedLoginGeneration == nil || loginMgr.currentGeneration == expectedLoginGeneration,
                  !isBlockedByRunningStandalone,
                  !hasRunningStandaloneProvider() else { return false }
            let retired: Bool = await withCheckedContinuation { cont in
                DispatchQueue.global(qos: .utility).async {
                    guard guardState.canRetire(expectedGeneration: expectedGeneration),
                          expectedLoginGeneration == nil || loginMgr.threadSafeGeneration == expectedLoginGeneration,
                          NSRunningApplication.runningApplications(
                            withBundleIdentifier: PresenceLockMigration.legacyBundleIdentifier
                          ).isEmpty else {
                        cont.resume(returning: false)
                        return
                    }
                    cont.resume(returning: PresenceLockMigration.retireVerifiedLegacyBundle(at: path))
                }
            }
            if retired {
                clearRetiredStandalonePath(path)
            } else {
                allRetired = false
            }
        }
        guard allRetired,
              markCompleteIfNoIndeterminate,
              isStarted,
              migrationGeneration == expectedGeneration,
              expectedLoginGeneration == nil || loginMgr.currentGeneration == expectedLoginGeneration,
              !isBlockedByRunningStandalone,
              !hasRunningStandaloneProvider() else { return allRetired }
        PresenceLockMigration.markLoginMigrationCompleted(in: defaults)
        return true
    }

    /// User confirmed enabling HyperMac Launch at Login to replace an SMAppService-only standalone app.
    public func confirmEnableLaunchAtLoginAndRetireLegacy() {
        guard !isBlockedByRunningStandalone, !isMigratingLegacy, !hasRunningStandaloneProvider() else { return }
        migrationGeneration &+= 1
        let migGen = migrationGeneration
        let paths = pendingConfirmationLegacyBundlePaths
        needsLaunchAtLoginConfirmation = false
        LaunchAtLoginManager.shared.setEnabled(true) { [weak self] succeeded in
            guard let self, self.migrationGeneration == migGen else { return }
            if !succeeded { if !self.isBlockedByRunningStandalone { self.needsLaunchAtLoginConfirmation = true }; return }
            let postGen = LaunchAtLoginManager.shared.currentGeneration
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard LaunchAtLoginManager.shared.currentGeneration == postGen else {
                    if self.migrationGeneration == migGen && !self.isBlockedByRunningStandalone { self.needsLaunchAtLoginConfirmation = true }
                    return
                }
                let ok = await self.retireLegacyPathsSafely(loginItemPaths: [], bundlePaths: paths, expectedGeneration: migGen, expectedLoginGeneration: postGen, markCompleteIfNoIndeterminate: true)
                if !ok && self.migrationGeneration == migGen && !self.isBlockedByRunningStandalone { self.needsLaunchAtLoginConfirmation = true }
            }
        }
    }

    /// User chose not to enable HyperMac Launch at Login; retire verified old bundles and finish migration.
    public func dismissLaunchAtLoginConfirmationAndRetireLegacy() {
        guard !isBlockedByRunningStandalone, !isMigratingLegacy, !hasRunningStandaloneProvider() else { return }
        migrationGeneration &+= 1
        let migGen = migrationGeneration
        let paths = pendingConfirmationLegacyBundlePaths
        needsLaunchAtLoginConfirmation = false
        Task { @MainActor [weak self] in
            guard let self else { return }
            let ok = await self.retireLegacyPathsSafely(loginItemPaths: [], bundlePaths: paths, expectedGeneration: migGen, markCompleteIfNoIndeterminate: true)
            if !ok && self.migrationGeneration == migGen && !self.isBlockedByRunningStandalone { self.needsLaunchAtLoginConfirmation = true }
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
            if !isBlockedByRunningStandalone {
                monitor.reconcileSessionLockState()
            }
            if hasCameraHardware != hadCamera {
                onFeatureToggleRefreshPermissions()
                if isStarted {
                    reconcileMonitorState()
                }
            } else if hasCameraHardware && isFeatureEnabled && !isBlockedByRunningStandalone && !isInhibitedByHyperMac && !userManuallyPaused {
                monitor.refreshPermissionIfNeeded()
            }
        } else {
            commitAllPendingInputs()
        }
    }

    public func stopSync() {
        commitAllPendingInputs()
        migrationGeneration &+= 1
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
        guard isFeatureEnabled, hasCameraHardware, !isBlockedByRunningStandalone, !isInhibitedByHyperMac else { return }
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
        guard isFeatureEnabled, hasCameraHardware, !isBlockedByRunningStandalone, !isInhibitedByHyperMac else { return }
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
        scheduleStartText = ActiveSchedule.defaultOfficeHours.start.formatted
        scheduleEndText = ActiveSchedule.defaultOfficeHours.end.formatted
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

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
    private let onFeatureToggleRefreshPermissions: @MainActor () -> Void
    private var cancellables: Set<AnyCancellable> = []
    private var isStarted = false
    private var userManuallyPaused = false
    private var isCaffeinateActive = false
    private var isVirtualDisplayActive = false

    public convenience init() {
        let isDryRun = ProcessInfo.processInfo.environment["HYPERMAC_PRESENCE_DRY_RUN"] == "1"
            || ProcessInfo.processInfo.arguments.contains("--presence-dry-run")
        let isPreview = ProcessInfo.processInfo.environment["HYPERMAC_PREVIEW"] == "1"

        if !isPreview {
            let migration = PresenceLockMigration.migrateIfNeeded()
            if migration.shouldEnableLaunchAtLogin && !LaunchAtLoginManager.shared.isEnabled {
                LaunchAtLoginManager.shared.setEnabled(true)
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
            onFeatureToggleRefreshPermissions: {
                PermissionsManager.shared.refreshStatus()
            }
        )
    }

    public init(
        monitor: PresenceMonitor,
        defaults: UserDefaults = .standard,
        observeHyperMacManagers: Bool = false,
        onFeatureToggleRefreshPermissions: @escaping @MainActor () -> Void = {}
    ) {
        self.monitor = monitor
        self.defaults = defaults
        self.onFeatureToggleRefreshPermissions = onFeatureToggleRefreshPermissions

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

        let wasInhibited = isInhibitedByHyperMac
        isInhibitedByHyperMac = shouldInhibit
        inhibitReason = reason

        guard isStarted, isFeatureEnabled else { return }
        if shouldInhibit && !wasInhibited {
            monitor.pause()
        } else if !shouldInhibit && wasInhibited && !userManuallyPaused {
            Task { @MainActor [weak self] in
                await self?.monitor.resume()
            }
        }
    }

    public func startIfEnabled() {
        guard !isStarted else { return }
        isStarted = true
        guard isFeatureEnabled else { return }
        if isInhibitedByHyperMac {
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.monitor.start()
                if self.isInhibitedByHyperMac {
                    self.monitor.pause()
                }
            }
        } else {
            Task { @MainActor [weak self] in
                await self?.monitor.start()
            }
        }
    }

    public func setFeatureEnabled(_ enabled: Bool) {
        guard isFeatureEnabled != enabled else { return }
        commitAllPendingInputs()
        isFeatureEnabled = enabled
        defaults.set(enabled, forKey: Self.featureEnabledKey)
        onFeatureToggleRefreshPermissions()

        if enabled {
            isStarted = true
            userManuallyPaused = false
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.monitor.start()
                if self.isInhibitedByHyperMac {
                    self.monitor.pause()
                }
            }
        } else {
            userManuallyPaused = false
            monitor.stop()
        }
    }

    public func setPopoverVisible(_ visible: Bool) {
        if visible {
            if isFeatureEnabled && !isInhibitedByHyperMac {
                monitor.refreshPermissionIfNeeded()
            }
        } else {
            commitAllPendingInputs()
        }
    }

    public func stopSync() {
        commitAllPendingInputs()
        monitor.stop()
        isStarted = false
    }

    // MARK: - Controls

    public func togglePauseResume() {
        guard isFeatureEnabled, !isInhibitedByHyperMac else { return }
        switch snapshot.state {
        case .monitoring, .checking, .pausedOutsideSchedule:
            userManuallyPaused = true
            monitor.pause()
        case .pausedByUser, .idle, .permissionRequired:
            userManuallyPaused = false
            Task { @MainActor [weak self] in
                await self?.monitor.resume()
            }
        case .pausedScreenLocked:
            break
        }
    }

    public func checkNow() {
        commitAllPendingInputs()
        guard isFeatureEnabled, !isInhibitedByHyperMac else { return }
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

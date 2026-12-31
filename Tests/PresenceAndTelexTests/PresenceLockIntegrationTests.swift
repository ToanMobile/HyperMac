import AVFoundation
import Combine
import CoreGraphics
import Foundation
import IOKit.pwr_mgt
import Testing
@testable import HyperMac

@Suite("PresenceLockIntegrationTests", .serialized)
struct PresenceLockIntegrationTests {
    @Test func presenceLockMigrationImportsCustomScheduleAndLoginFlagOnce() {
        let legacySuite = "com.opensource.hypermac.tests.legacy.\(UUID().uuidString)"
        let targetSuite = "com.opensource.hypermac.tests.target.\(UUID().uuidString)"
        let legacy = UserDefaults(suiteName: legacySuite)!
        let target = UserDefaults(suiteName: targetSuite)!
        defer {
            legacy.removePersistentDomain(forName: legacySuite)
            target.removePersistentDomain(forName: targetSuite)
        }

        // Simulate user's real standalone PresenceLock settings (3s, 09:00-17:50, T2-T6, Launch at Login ON)
        legacy.set(3.0, forKey: "PresenceLock.checkIntervalSeconds")
        legacy.set(true, forKey: "PresenceLock.activeSchedule.enabled")
        legacy.set(540, forKey: "PresenceLock.activeSchedule.startMinutes")
        legacy.set(1070, forKey: "PresenceLock.activeSchedule.endMinutes")
        legacy.set(Weekday.bitmask(for: Weekday.mondayToFriday), forKey: "PresenceLock.activeSchedule.weekdaysMask")
        legacy.set("/Applications/PresenceLock.app", forKey: "PresenceLock.launchAtLogin.autoRegisteredBundlePath")
        legacy.set(false, forKey: "PresenceLock.launchAtLogin.userDisabled")

        let first = PresenceLockMigration.migrateIfNeeded(
            from: legacy,
            to: target,
            isLegacyLoginItemActive: { _ in true },
            verifyBundle: { _ in true }
        )
        #expect(first.didMigrateSettings == true)
        #expect(first.shouldEnableLaunchAtLogin == true)
        #expect(first.shouldRetireLegacyArtifacts == true)
        #expect(target.double(forKey: "PresenceLock.checkIntervalSeconds") == 3.0)
        #expect(target.integer(forKey: "PresenceLock.activeSchedule.endMinutes") == 1070)

        // Login migration flag MUST NOT be marked complete until HyperMac registration + retirement succeed (#66, #93)
        #expect(target.bool(forKey: PresenceLockMigration.loginMigratedFlagKey) == false)
        let retryBeforeConfirm = PresenceLockMigration.migrateIfNeeded(
            from: legacy,
            to: target,
            isLegacyLoginItemActive: { _ in true },
            verifyBundle: { _ in true }
        )
        #expect(retryBeforeConfirm.didMigrateSettings == false)
        #expect(retryBeforeConfirm.shouldEnableLaunchAtLogin == true)

        // Once HyperMac registration + retirement succeed, markLoginMigrationCompleted prevents repeated work
        PresenceLockMigration.markLoginMigrationCompleted(in: target)
        target.set(15.0, forKey: "PresenceLock.checkIntervalSeconds")
        let second = PresenceLockMigration.migrateIfNeeded(
            from: legacy,
            to: target,
            isLegacyLoginItemActive: { _ in true },
            verifyBundle: { _ in true }
        )
        #expect(second.didMigrateSettings == false)
        #expect(second.shouldEnableLaunchAtLogin == false)
        #expect(target.double(forKey: "PresenceLock.checkIntervalSeconds") == 15.0)
    }

    @Test func presenceLockMigrationMigratesMissingGroupsHandlesSMAppServiceAndIndeterminateAutomation() {
        // 1. Existing interval MUST NOT block migrating missing schedule (#95)
        let legacySuite = "com.opensource.hypermac.tests.legacy2.\(UUID().uuidString)"
        let targetSuite = "com.opensource.hypermac.tests.target2.\(UUID().uuidString)"
        let legacy = UserDefaults(suiteName: legacySuite)!
        let target = UserDefaults(suiteName: targetSuite)!
        defer {
            legacy.removePersistentDomain(forName: legacySuite)
            target.removePersistentDomain(forName: targetSuite)
        }

        legacy.set(3.0, forKey: "PresenceLock.checkIntervalSeconds")
        legacy.set(true, forKey: "PresenceLock.activeSchedule.enabled")
        legacy.set(540, forKey: "PresenceLock.activeSchedule.startMinutes")
        legacy.set(1070, forKey: "PresenceLock.activeSchedule.endMinutes")
        legacy.set("/Applications/PresenceLock.app", forKey: "PresenceLock.launchAtLogin.autoRegisteredBundlePath")
        legacy.set(false, forKey: "PresenceLock.launchAtLogin.userDisabled")

        target.set(20.0, forKey: "PresenceLock.checkIntervalSeconds")

        // When System Events returns false while exact verified saved bundle has SMAppService hint and
        // HyperMac Launch at Login is off: ask confirmation instead of guessing or silently trashing (#47, #110, #123)!
        let res = PresenceLockMigration.migrateIfNeeded(
            from: legacy,
            to: target,
            isHyperMacLaunchAtLoginEnabled: false,
            isLegacyLoginItemActive: { _ in false },
            verifyBundle: { $0 == "/Applications/PresenceLock.app" }
        )
        #expect(res.didMigrateSettings == true)
        #expect(target.double(forKey: "PresenceLock.checkIntervalSeconds") == 20.0) // preserved
        #expect(target.integer(forKey: "PresenceLock.activeSchedule.endMinutes") == 1070) // migrated!
        #expect(res.shouldEnableLaunchAtLogin == false) // never silently guesses from stale pref
        #expect(res.needsLaunchAtLoginConfirmation == true) // prompts user instead of losing SMAppService startup
        #expect(res.shouldRetireLegacyArtifacts == false) // does not silently trash before user confirms
        #expect(target.bool(forKey: PresenceLockMigration.loginMigratedFlagKey) == false)

        // When HyperMac Launch at Login is ALREADY enabled, verified bundle can retire cleanly without prompt
        let resAlreadyOn = PresenceLockMigration.migrateIfNeeded(
            from: legacy,
            to: target,
            isHyperMacLaunchAtLoginEnabled: true,
            isLegacyLoginItemActive: { _ in false },
            verifyBundle: { $0 == "/Applications/PresenceLock.app" }
        )
        #expect(resAlreadyOn.needsLaunchAtLoginConfirmation == false)
        #expect(resAlreadyOn.shouldRetireLegacyArtifacts == true)

        // Two verified copies (saved ~/Applications + /Applications): per-path lookup finds active second copy
        // AND collects BOTH verified bundle paths for retirement (#173, #178, #181)
        let legacySuite2Copy = "com.opensource.hypermac.tests.legacy2copy.\(UUID().uuidString)"
        let targetSuite2Copy = "com.opensource.hypermac.tests.target2copy.\(UUID().uuidString)"
        let legacy2C = UserDefaults(suiteName: legacySuite2Copy)!
        let target2C = UserDefaults(suiteName: targetSuite2Copy)!
        defer {
            legacy2C.removePersistentDomain(forName: legacySuite2Copy)
            target2C.removePersistentDomain(forName: targetSuite2Copy)
        }
        legacy2C.set("/Users/test/Applications/PresenceLock.app", forKey: "PresenceLock.launchAtLogin.autoRegisteredBundlePath")
        let res2C = PresenceLockMigration.migrateIfNeeded(
            from: legacy2C,
            to: target2C,
            isHyperMacLaunchAtLoginEnabled: true,
            isLegacyLoginItemActive: { $0 == "/Applications/PresenceLock.app" },
            verifyBundle: { $0 == "/Users/test/Applications/PresenceLock.app" || $0 == "/Applications/PresenceLock.app" }
        )
        #expect(res2C.shouldEnableLaunchAtLogin == true)
        #expect(res2C.confirmedLoginItemPaths == ["/Applications/PresenceLock.app"])
        #expect(res2C.allLegacyBundlePaths.count == 2)

        // Mixed true + nil across two copies MUST NOT include the indeterminate copy in allLegacyBundlePaths (#196, #201)
        let targetSuiteMix = "com.opensource.hypermac.tests.targetMix.\(UUID().uuidString)"
        let targetMix = UserDefaults(suiteName: targetSuiteMix)!
        defer { targetMix.removePersistentDomain(forName: targetSuiteMix) }
        let resMix = PresenceLockMigration.migrateIfNeeded(
            from: legacy2C,
            to: targetMix,
            isHyperMacLaunchAtLoginEnabled: true,
            isLegacyLoginItemActive: { $0 == "/Applications/PresenceLock.app" ? true : nil },
            verifyBundle: { $0 == "/Users/test/Applications/PresenceLock.app" || $0 == "/Applications/PresenceLock.app" }
        )
        #expect(resMix.shouldEnableLaunchAtLogin == true)
        #expect(resMix.loginStatusIndeterminate == true)
        #expect(resMix.allLegacyBundlePaths == ["/Applications/PresenceLock.app"])

        // Persisted custom-path bundle survives even after earlier loginMigratedFlagKey == true (#195, #200)
        let targetSuitePersist = "com.opensource.hypermac.tests.targetPersist.\(UUID().uuidString)"
        let targetPersist = UserDefaults(suiteName: targetSuitePersist)!
        defer { targetPersist.removePersistentDomain(forName: targetSuitePersist) }
        PresenceLockMigration.markLoginMigrationCompleted(in: targetPersist)
        targetPersist.set(["/Users/test/Desktop/PresenceLock.app"], forKey: PresenceLockMigration.pendingStandalonePathsKey)
        let resPersist = PresenceLockMigration.migrateIfNeeded(
            from: nil,
            to: targetPersist,
            isHyperMacLaunchAtLoginEnabled: false,
            isLegacyLoginItemActive: { $0 == "/Users/test/Desktop/PresenceLock.app" ? true : false },
            verifyBundle: { $0 == "/Users/test/Desktop/PresenceLock.app" }
        )
        #expect(resPersist.shouldEnableLaunchAtLogin == true)
        #expect(resPersist.confirmedLoginItemPaths == ["/Users/test/Desktop/PresenceLock.app"])
        #expect(resPersist.allLegacyBundlePaths == ["/Users/test/Desktop/PresenceLock.app"])

        // Stale saved path pointing to an unverified bundle MUST NEVER query or unregister System Events (#122)
        let legacySuiteUnverified = "com.opensource.hypermac.tests.legacyU.\(UUID().uuidString)"
        let targetSuiteUnverified = "com.opensource.hypermac.tests.targetU.\(UUID().uuidString)"
        let legacyU = UserDefaults(suiteName: legacySuiteUnverified)!
        let targetU = UserDefaults(suiteName: targetSuiteUnverified)!
        defer {
            legacyU.removePersistentDomain(forName: legacySuiteUnverified)
            targetU.removePersistentDomain(forName: targetSuiteUnverified)
        }
        legacyU.set("/Applications/OtherApp.app", forKey: "PresenceLock.launchAtLogin.autoRegisteredBundlePath")
        var queriedPaths: [String] = []
        let unverifiedRes = PresenceLockMigration.migrateIfNeeded(
            from: legacyU,
            to: targetU,
            isLegacyLoginItemActive: { path in queriedPaths.append(path); return true },
            verifyBundle: { _ in false }
        )
        #expect(queriedPaths.isEmpty)
        #expect(unverifiedRes.shouldEnableLaunchAtLogin == false)
        #expect(unverifiedRes.shouldRetireLegacyArtifacts == false)

        // 2. When System Events is unavailable (nil) and verified bundle exists without autoRegisteredBundlePath,
        //    migration stays pending (NOT marked complete) so manual login items aren't lost (#94)
        let legacySuite3 = "com.opensource.hypermac.tests.legacy3.\(UUID().uuidString)"
        let targetSuite3 = "com.opensource.hypermac.tests.target3.\(UUID().uuidString)"
        let legacy3 = UserDefaults(suiteName: legacySuite3)!
        let target3 = UserDefaults(suiteName: targetSuite3)!
        defer {
            legacy3.removePersistentDomain(forName: legacySuite3)
            target3.removePersistentDomain(forName: targetSuite3)
        }
        let indeterminate = PresenceLockMigration.migrateIfNeeded(
            from: legacy3,
            to: target3,
            isLegacyLoginItemActive: { _ in nil },
            verifyBundle: { _ in true }
        )
        #expect(indeterminate.loginStatusIndeterminate == true)
        #expect(target3.bool(forKey: PresenceLockMigration.loginMigratedFlagKey) == false)

        // 3. retireVerifiedLegacyBundle refuses to trash an unverified bundle (#89 P0)
        var trashed = false
        let refused = PresenceLockMigration.retireVerifiedLegacyBundle(
            at: "/Applications",
            verifyBundle: { _ in false },
            trashAction: { _ in trashed = true }
        )
        #expect(refused == false)
        #expect(trashed == false)
    }

    @Test @MainActor func presenceLockManagerBlocksMonitoringWhileStandaloneIsRunningOrRefusesQuit() async {
        // #109, #112, #120: When standalone PresenceLock is running (or fails to terminate),
        // camera hotplug, inhibitors, feature toggles, and popover opens MUST NOT start a competing monitor.
        let suite = "com.opensource.hypermac.tests.plblock.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let monday10 = utc.date(from: DateComponents(calendar: utc, timeZone: utc.timeZone, year: 2026, month: 12, day: 28, hour: 10, minute: 0))!

        let monitor = PresenceMonitor(
            checker: MockAuthorizedChecker(),
            screenLocker: DryRunScreenLocker(),
            sessionObserver: MockUnlockedSessionObserver(),
            timerScheduler: MockTimerScheduler(),
            clock: MockFixedClock(date: monday10),
            activityManager: MockActivityManager(),
            inputIdleProvider: MockIdleProvider(),
            calendar: utc
        )
        let manager = PresenceLockManager(
            monitor: monitor,
            defaults: defaults,
            observeHyperMacManagers: false,
            cameraHardwareProvider: { true },
            shouldPerformLegacyMigration: true,
            standaloneTerminationProvider: { false }, // simulates standalone refusing terminate()
            hasRunningStandaloneProvider: { true }
        )
        manager.startIfEnabled()
        #expect(manager.isBlockedByRunningStandalone == true)

        // Even after camera notification, inhibitor toggle, and popover open, monitor stays idle
        NotificationCenter.default.post(name: AVCaptureDevice.wasConnectedNotification, object: nil)
        manager.updateInhibitors(virtualDisplay: false)
        manager.setPopoverVisible(true)
        for _ in 0..<8 { await Task.yield() }
        #expect(manager.isBlockedByRunningStandalone == true)
        #expect(manager.snapshot.state == .idle)
        #expect(defaults.bool(forKey: PresenceLockMigration.migratedFlagKey) == false)
        manager.stopSync()
    }

    @Test func activeScheduleDefaultWeekdaysAndDST() {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!

        func makeDate(year: Int = 2026, month: Int = 12, day: Int, hour: Int, minute: Int) -> Date {
            utc.date(from: DateComponents(calendar: utc, timeZone: utc.timeZone, year: year, month: month, day: day, hour: hour, minute: minute))!
        }

        let office = ActiveSchedule.defaultOfficeHours
        #expect(office.activeWeekdays == Weekday.mondayToFriday)
        // Monday 2026-12-28 10:00 -> inside
        #expect(office.contains(makeDate(day: 28, hour: 10, minute: 0), calendar: utc))
        // Saturday 2026-12-26 10:00 -> outside
        #expect(!office.contains(makeDate(day: 26, hour: 10, minute: 0), calendar: utc))
        // Next transition from Saturday 10:00 is Monday 09:00
        #expect(office.nextTransitionDate(after: makeDate(day: 26, hour: 10, minute: 0), calendar: utc) == makeDate(day: 28, hour: 9, minute: 0))
    }

    @Test @MainActor func presenceLockManagerCommitsPendingOnPopoverCloseAndDefersToCaffeinate() async {
        let suite = "com.opensource.hypermac.tests.plmgr.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let monday10 = utc.date(from: DateComponents(calendar: utc, timeZone: utc.timeZone, year: 2026, month: 12, day: 28, hour: 10, minute: 0))!

        let intervalStore = UserDefaultsCheckIntervalStore(suiteName: suite)
        let scheduleStore = UserDefaultsActiveScheduleStore(suiteName: suite)
        let monitor = PresenceMonitor(
            checker: MockAuthorizedChecker(),
            screenLocker: DryRunScreenLocker(),
            sessionObserver: MockUnlockedSessionObserver(),
            timerScheduler: MockTimerScheduler(),
            clock: MockFixedClock(date: monday10),
            activityManager: MockActivityManager(),
            inputIdleProvider: MockIdleProvider(),
            intervalStore: intervalStore,
            scheduleStore: scheduleStore,
            calendar: utc
        )

        var permRefreshCount = 0
        let manager = PresenceLockManager(
            monitor: monitor,
            defaults: defaults,
            observeHyperMacManagers: false,
            cameraHardwareProvider: { true },
            onFeatureToggleRefreshPermissions: { permRefreshCount += 1 }
        )

        manager.startIfEnabled()
        for _ in 0..<5 { await Task.yield() }
        #expect(manager.snapshot.state == .monitoring)

        // Pending edits committed when popover closes (even without app termination #15)
        manager.intervalInputText = "12"
        manager.scheduleStartText = "08:30"
        manager.scheduleEndText = "18:15"
        manager.setPopoverVisible(false)
        #expect(intervalStore.loadCheckIntervalSeconds() == 12)
        #expect(scheduleStore.loadActiveSchedule()?.start == TimeOfDay(hour: 8, minute: 30))
        #expect(scheduleStore.loadActiveSchedule()?.end == TimeOfDay(hour: 18, minute: 15))

        // applyDefaultOfficeHours resets unsubmitted pending text even when stored schedule is already default (#209)
        manager.applyDefaultOfficeHours()
        manager.scheduleStartText = "07:45"
        manager.applyDefaultOfficeHours()
        #expect(manager.scheduleStartText == ActiveSchedule.defaultOfficeHours.start.formatted)
        #expect(manager.scheduleEndText == ActiveSchedule.defaultOfficeHours.end.formatted)

        // Virtual Display inhibits locking and resumes automatically when turned off;
        // Caffeinate ("Chống sleep") MUST NOT inhibit PresenceLock!
        let savedLang = LanguageManager.shared.currentLanguage
        defer {
            CaffeinateManager.shared.disable()
            LanguageManager.shared.switchLanguage(to: savedLang)
        }
        LanguageManager.shared.switchLanguage(to: .vi)
        manager.updateInhibitors(virtualDisplay: true)
        #expect(manager.isInhibitedByHyperMac == true)
        #expect(manager.inhibitReason == "Tạm nhường cho Màn hình ảo")
        #expect(manager.snapshot.state == .pausedByUser)

        // Switching UI language while inhibited immediately updates computed inhibitReason
        LanguageManager.shared.switchLanguage(to: .en)
        #expect(manager.inhibitReason == "Deferred while Virtual Display is active")

        manager.updateInhibitors(virtualDisplay: false)
        for _ in 0..<5 { await Task.yield() }
        #expect(manager.isInhibitedByHyperMac == false)
        #expect(manager.inhibitReason == nil)
        #expect(manager.snapshot.state == .monitoring)

        // Toggling feature off notifies PermissionsManager refresh (#37)
        manager.setFeatureEnabled(false)
        #expect(permRefreshCount == 1)
        #expect(manager.snapshot.state == .idle)
    }

    @Test @MainActor func presenceLockDoesNotConflictWithCaffeinateAndHandlesVirtualDisplayRace() async {
        let suite = "com.opensource.hypermac.tests.plcaff.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            CaffeinateManager.shared.disable()
            defaults.removePersistentDomain(forName: suite)
        }

        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let monday10 = utc.date(from: DateComponents(calendar: utc, timeZone: utc.timeZone, year: 2026, month: 12, day: 28, hour: 10, minute: 0))!

        // 1. Pre-enable Caffeinate BEFORE initializing PresenceLockManager with observeHyperMacManagers: true
        CaffeinateManager.shared.enable()
        #expect(CaffeinateManager.shared.isActive == true)

        let slowCheck = MockSlowAbsentChecker()
        let dryLocker = DryRunScreenLocker()
        let scheduler = MockCapturingTimerScheduler()
        let monitor = PresenceMonitor(
            checkIntervalSeconds: 5,
            activeSchedule: .defaultOfficeHours,
            checker: slowCheck,
            screenLocker: dryLocker,
            sessionObserver: MockUnlockedSessionObserver(),
            timerScheduler: scheduler,
            clock: MockFixedClock(date: monday10),
            activityManager: MockActivityManager(),
            inputIdleProvider: MockIdleProvider(),
            calendar: utc
        )
        let virtualDisplaySubject = PassthroughSubject<Bool, Never>()
        let manager = PresenceLockManager(
            monitor: monitor,
            defaults: defaults,
            observeHyperMacManagers: true,
            cameraHardwareProvider: { true },
            virtualDisplayPublisher: virtualDisplaySubject.eraseToAnyPublisher(),
            virtualDisplayInitialState: { false }
        )
        defer { manager.stopSync() }

        manager.startIfEnabled()
        for _ in 0..<6 { await Task.yield() }
        #expect(manager.isInhibitedByHyperMac == false)
        #expect(manager.inhibitReason == nil)
        #expect(manager.snapshot.state == .monitoring)

        // 2. Live Caffeinate OFF -> ON toggles MUST NOT pause PresenceLock
        CaffeinateManager.shared.disable()
        try? await Task.sleep(nanoseconds: 20_000_000)
        CaffeinateManager.shared.enable()
        try? await Task.sleep(nanoseconds: 20_000_000)
        #expect(CaffeinateManager.shared.isActive == true)
        #expect(manager.isInhibitedByHyperMac == false)
        #expect(manager.snapshot.state == .monitoring)

        // 3. Virtual Display turning ON via Combine publisher while a camera absence check is in flight
        //    MUST cancel lock SYNCHRONOUSLY before any Task.yield() / RunLoop turn (#385)
        defer { slowCheck.resolveAbsent() }
        scheduler.fireLatest()
        for _ in 0..<40 {
            if slowCheck.isInFlight { break }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(slowCheck.isInFlight == true)
        virtualDisplaySubject.send(true)
        // Synchronous assertions BEFORE yielding: proves no .receive(on: RunLoop.main) delay!
        #expect(manager.isInhibitedByHyperMac == true)
        #expect(manager.snapshot.state == .pausedByUser)
        slowCheck.resolveAbsent()
        for _ in 0..<6 { await Task.yield() }
        #expect(dryLocker.lockTriggerCount == 0)

        // 4. Virtual Display turning OFF via Combine publisher while Caffeinate stays ON resumes monitoring
        virtualDisplaySubject.send(false)
        #expect(manager.isInhibitedByHyperMac == false)
        #expect(manager.inhibitReason == nil)
        for _ in 0..<6 { await Task.yield() }
        #expect(CaffeinateManager.shared.isActive == true)
        #expect(manager.snapshot.state == .monitoring)
    }

    @Test @MainActor func presenceLockManagerCancelsQueuedTasksAndHandlesCameraLessAndInhibitedPermissionGrant() async {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let monday10 = utc.date(from: DateComponents(calendar: utc, timeZone: utc.timeZone, year: 2026, month: 12, day: 28, hour: 10, minute: 0))!

        // 1. Queued start/resume tasks MUST NOT reactivate monitoring after disable or re-inhibit (#55, #63 P0)
        let suite1 = "com.opensource.hypermac.tests.plrace.\(UUID().uuidString)"
        let defaults1 = UserDefaults(suiteName: suite1)!
        defer { defaults1.removePersistentDomain(forName: suite1) }

        let monitor1 = PresenceMonitor(
            checker: MockAuthorizedChecker(),
            screenLocker: DryRunScreenLocker(),
            sessionObserver: MockUnlockedSessionObserver(),
            timerScheduler: MockTimerScheduler(),
            clock: MockFixedClock(date: monday10),
            activityManager: MockActivityManager(),
            inputIdleProvider: MockIdleProvider(),
            calendar: utc
        )
        let mgr1 = PresenceLockManager(
            monitor: monitor1,
            defaults: defaults1,
            observeHyperMacManagers: false,
            cameraHardwareProvider: { true }
        )
        mgr1.startIfEnabled()
        mgr1.setFeatureEnabled(false) // before queued Task runs
        for _ in 0..<6 { await Task.yield() }
        #expect(mgr1.isFeatureEnabled == false)
        #expect(mgr1.snapshot.state == .idle)

        mgr1.setFeatureEnabled(true)
        for _ in 0..<6 { await Task.yield() }
        #expect(mgr1.snapshot.state == .monitoring)

        // Rapid Virtual Display on -> off -> on before queued resume runs
        mgr1.updateInhibitors(virtualDisplay: true)
        mgr1.updateInhibitors(virtualDisplay: false)
        mgr1.updateInhibitors(virtualDisplay: true)
        for _ in 0..<6 { await Task.yield() }
        #expect(mgr1.isInhibitedByHyperMac == true)
        #expect(mgr1.snapshot.state == .pausedByUser)

        // 2. Camera-less Mac MUST NOT start monitor or request camera permission (#56, #72),
        //    AND connecting/disconnecting a camera later MUST reconcile automatically without opening popover (#79, #96)
        let suite2 = "com.opensource.hypermac.tests.plnocam.\(UUID().uuidString)"
        let defaults2 = UserDefaults(suiteName: suite2)!
        defer { defaults2.removePersistentDomain(forName: suite2) }

        final class CameraBox: @unchecked Sendable {
            private let lock = NSLock()
            var connected = false
            func set(_ v: Bool) { lock.lock(); connected = v; lock.unlock() }
            func get() -> Bool { lock.lock(); defer { lock.unlock() }; return connected }
        }
        let cameraBox = CameraBox()
        var permSyncCount = 0

        let activity2 = MockActivityManager()
        let monitor2 = PresenceMonitor(
            checker: MockAuthorizedChecker(),
            screenLocker: DryRunScreenLocker(),
            sessionObserver: MockUnlockedSessionObserver(),
            timerScheduler: MockTimerScheduler(),
            clock: MockFixedClock(date: monday10),
            activityManager: activity2,
            inputIdleProvider: MockIdleProvider(),
            calendar: utc
        )
        let mgr2 = PresenceLockManager(
            monitor: monitor2,
            defaults: defaults2,
            observeHyperMacManagers: false,
            cameraHardwareProvider: { cameraBox.get() },
            onFeatureToggleRefreshPermissions: { permSyncCount += 1 }
        )
        mgr2.startIfEnabled()
        for _ in 0..<6 { await Task.yield() }
        #expect(mgr2.hasCameraHardware == false)
        #expect(mgr2.snapshot.state == .idle)
        #expect(activity2.beginCount == 0)

        // Attach external camera -> AVCaptureDevice.wasConnectedNotification auto-starts monitoring!
        cameraBox.set(true)
        NotificationCenter.default.post(name: AVCaptureDevice.wasConnectedNotification, object: nil)
        for _ in 0..<8 { await Task.yield() }
        #expect(mgr2.hasCameraHardware == true)
        #expect(mgr2.snapshot.state == .monitoring)
        #expect(permSyncCount == 1)

        // Detach camera -> AVCaptureDevice.wasDisconnectedNotification auto-stops monitoring!
        cameraBox.set(false)
        NotificationCenter.default.post(name: AVCaptureDevice.wasDisconnectedNotification, object: nil)
        for _ in 0..<8 { await Task.yield() }
        #expect(mgr2.hasCameraHardware == false)
        #expect(mgr2.snapshot.state == .idle)
        #expect(permSyncCount == 2)
        mgr2.stopSync()

        // 2b. Scheduled absent check drives DryRunScreenLocker and increments lock counts (#105)
        let dryRunLocker = DryRunScreenLocker()
        let capturingScheduler = MockCapturingTimerScheduler()
        let absentMonitor = PresenceMonitor(
            checkIntervalSeconds: 5,
            activeSchedule: .defaultOfficeHours,
            checker: MockMutableOutcomeChecker(outcome: .absent),
            screenLocker: dryRunLocker,
            sessionObserver: MockUnlockedSessionObserver(),
            timerScheduler: capturingScheduler,
            clock: MockFixedClock(date: monday10),
            activityManager: MockActivityManager(),
            inputIdleProvider: MockIdleProvider(),
            calendar: utc
        )
        await absentMonitor.start()
        #expect(absentMonitor.snapshot.state == .monitoring)
        capturingScheduler.fireLatest()
        for _ in 0..<8 { await Task.yield() }
        #expect(dryRunLocker.lockTriggerCount == 1)
        #expect(absentMonitor.snapshot.autoLockCount == 1)
        #expect(absentMonitor.snapshot.isDryRun == true)
        #expect(absentMonitor.snapshot.state == .monitoring)

        // 3. Permission request interrupted by inhibition cycle MUST resume monitoring once granted (#70)
        let suite3 = "com.opensource.hypermac.tests.plperm.\(UUID().uuidString)"
        let defaults3 = UserDefaults(suiteName: suite3)!
        defer { defaults3.removePersistentDomain(forName: suite3) }

        let slowChecker = MockDelayedPermissionChecker()
        let session3 = MockUnlockedSessionObserver()
        let monitor3 = PresenceMonitor(
            checker: slowChecker,
            screenLocker: DryRunScreenLocker(),
            sessionObserver: session3,
            timerScheduler: MockTimerScheduler(),
            clock: MockFixedClock(date: monday10),
            activityManager: MockActivityManager(),
            inputIdleProvider: MockIdleProvider(),
            calendar: utc
        )
        let mgr3 = PresenceLockManager(
            monitor: monitor3,
            defaults: defaults3,
            observeHyperMacManagers: false,
            cameraHardwareProvider: { true }
        )
        mgr3.startIfEnabled()
        for _ in 0..<5 { await Task.yield() }
        #expect(slowChecker.requestCount == 1)

        // Virtual Display turns on then off while permission prompt is still pending
        mgr3.updateInhibitors(virtualDisplay: true)
        mgr3.updateInhibitors(virtualDisplay: false)
        for _ in 0..<5 { await Task.yield() }

        // User grants permission -> monitor MUST transition into .monitoring (not stuck in .pausedByUser)
        slowChecker.resolvePermission(granted: true)
        for _ in 0..<8 { await Task.yield() }
        #expect(mgr3.isInhibitedByHyperMac == false)
        #expect(mgr3.snapshot.state == .monitoring)

        // 4. Delayed unlock reconciled when popover opens (#73)
        session3.isScreenLocked = true
        session3.onSessionDidLock?()
        #expect(mgr3.snapshot.state == .pausedScreenLocked)
        session3.isScreenLocked = false
        mgr3.setPopoverVisible(true)
        #expect(mgr3.snapshot.state == .monitoring)
    }

    @Test @MainActor func fallbackLockEventsCarrySyntheticMarkerAndBypassScreenshotAndRecorder() {
        // #64 (P0): MacOSScreenLocker fallback Cmd+Ctrl+Q must carry kHyperMacSyntheticEventMarker
        // and pass through KeyInterceptor untouched during Screenshot mode and Shortcut Recording.
        let events = MacOSScreenLocker.createFallbackLockEvents(source: nil, keyCode: 12)
        #expect(events != nil)
        guard let events else { return }
        #expect(events.keyDown.getIntegerValueField(.eventSourceUserData) == kHyperMacSyntheticEventMarker)
        #expect(events.keyUp.getIntegerValueField(.eventSourceUserData) == kHyperMacSyntheticEventMarker)

        let savedScreenshot = gIsScreenshotActive
        let savedEditing = gIsScreenshotEditingText
        let savedRecording = gIsRecordingShortcut
        defer {
            gIsScreenshotActive = savedScreenshot
            gIsScreenshotEditingText = savedEditing
            gIsRecordingShortcut = savedRecording
        }
        let fakeProxy = OpaquePointer(bitPattern: 1)!

        gIsScreenshotActive = true
        gIsScreenshotEditingText = false
        #expect(eventTapCallback(proxy: fakeProxy, type: .keyDown, event: events.keyDown, refcon: nil) != nil)
        #expect(eventTapCallback(proxy: fakeProxy, type: .keyUp, event: events.keyUp, refcon: nil) != nil)

        gIsScreenshotActive = false
        gIsRecordingShortcut = true
        #expect(eventTapCallback(proxy: fakeProxy, type: .keyDown, event: events.keyDown, refcon: nil) != nil)
    }

    @Test @MainActor func presenceMonitorSurfacesCameraAndLockFailuresInSnapshot() async {
        // #71: Camera error or lock failure must populate snapshot.lastFailureMessage (cleared on recovery)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let monday10 = utc.date(from: DateComponents(calendar: utc, timeZone: utc.timeZone, year: 2026, month: 12, day: 28, hour: 10, minute: 0))!

        let checker = MockMutableOutcomeChecker(outcome: .error("Camera disconnected"))
        let monitor = PresenceMonitor(
            checker: checker,
            screenLocker: MockFailingScreenLocker(),
            sessionObserver: MockUnlockedSessionObserver(),
            timerScheduler: MockTimerScheduler(),
            clock: MockFixedClock(date: monday10),
            activityManager: MockActivityManager(),
            inputIdleProvider: MockIdleProvider(),
            calendar: utc
        )
        await monitor.start()
        monitor.checkNow()
        for _ in 0..<6 { await Task.yield() }
        #expect(monitor.snapshot.lastFailureMessage?.contains("Camera disconnected") == true)

        // Lock failure also surfaces
        checker.outcome = .absent
        monitor.checkNow()
        for _ in 0..<6 { await Task.yield() }
        #expect(monitor.snapshot.lastFailureMessage?.contains("Accessibility denied") == true)

        // Successful presence check clears the failure
        checker.outcome = .present(humanCount: 1)
        monitor.checkNow()
        for _ in 0..<6 { await Task.yield() }
        #expect(monitor.snapshot.lastFailureMessage == nil)
        #expect(monitor.snapshot.lastMessage == "Có người ngồi tại bàn (1 người).")
    }

    @Test func presenceDetectionEvaluatorChecksHumanOnly() {
        let evaluator = PresenceDetectionEvaluator()

        #expect(evaluator.evaluate(FrameDetections(humans: [])) == .absent)

        let validCenter = HumanDetectionCandidate(confidence: 0.85, boundingBoxArea: 0.25, centerX: 0.5)
        let validDistant = HumanDetectionCandidate(confidence: 0.90, boundingBoxArea: 0.06, centerX: 0.5)
        let validDistantSmall = HumanDetectionCandidate(confidence: 0.95, boundingBoxArea: 0.07, centerX: 0.5)
        let validEdgeAndMidConfidence = HumanDetectionCandidate(confidence: 0.50, boundingBoxArea: 0.03, centerX: 0.05)
        let validRightEdge = HumanDetectionCandidate(confidence: 0.90, boundingBoxArea: 0.25, centerX: 0.95)
        #expect(evaluator.evaluate(FrameDetections(humans: [validCenter])) == .present(humanCount: 1))
        #expect(evaluator.evaluate(FrameDetections(humans: [validDistant])) == .present(humanCount: 1))
        #expect(evaluator.evaluate(FrameDetections(humans: [validDistantSmall])) == .present(humanCount: 1))
        #expect(evaluator.evaluate(FrameDetections(humans: [validEdgeAndMidConfidence])) == .present(humanCount: 1))
        #expect(evaluator.evaluate(FrameDetections(humans: [validRightEdge])) == .present(humanCount: 1))

        // Low confidence, tiny background noise, out-of-frame center, or non-finite values are rejected
        let rejected = [
            HumanDetectionCandidate(confidence: 0.40, boundingBoxArea: 0.25, centerX: 0.5),
            HumanDetectionCandidate(confidence: 0.90, boundingBoxArea: 0.005, centerX: 0.5),
            HumanDetectionCandidate(confidence: 0.90, boundingBoxArea: 0.25, centerX: -0.05),
            HumanDetectionCandidate(confidence: 0.90, boundingBoxArea: 0.25, centerX: 1.05),
            HumanDetectionCandidate(confidence: .nan, boundingBoxArea: 0.25, centerX: 0.5),
            HumanDetectionCandidate(confidence: 0.90, boundingBoxArea: .infinity, centerX: 0.5),
            HumanDetectionCandidate(confidence: 0.90, boundingBoxArea: 0.25, centerX: .nan),
        ]
        #expect(evaluator.evaluate(FrameDetections(humans: rejected)) == .absent)
        #expect(evaluator.evaluate(FrameDetections(humans: rejected + [validDistant])) == .present(humanCount: 1))

        // Close-up seating where upper-body detector misses shoulders but face/head is visible
        let closeUpFace = HumanDetectionCandidate(confidence: 0.75, boundingBoxArea: 0.012, centerX: 0.5)
        #expect(evaluator.evaluate(FrameDetections(humans: [], faces: [closeUpFace])) == .present(humanCount: 1))
        // Both detectors seeing the same person counts as 1, not 2
        #expect(evaluator.evaluate(FrameDetections(humans: [validCenter], faces: [closeUpFace])) == .present(humanCount: 1))
        // Tiny/low-confidence face noise is still rejected
        let rejectedFaces = [
            HumanDetectionCandidate(confidence: 0.40, boundingBoxArea: 0.05, centerX: 0.5),
            HumanDetectionCandidate(confidence: 0.90, boundingBoxArea: 0.002, centerX: 0.5),
            HumanDetectionCandidate(confidence: 0.90, boundingBoxArea: 0.05, centerX: 1.2),
        ]
        #expect(evaluator.evaluate(FrameDetections(humans: rejected, faces: rejectedFaces)) == .absent)
    }

    @Test func visionFrameAnalyzerRunsHumanDetectionOnBlankImage() throws {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = try #require(CGContext(
            data: nil,
            width: 128,
            height: 128,
            bitsPerComponent: 8,
            bytesPerRow: 128 * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(red: 0.2, green: 0.2, blue: 0.2, alpha: 1.0)
        context.fill(CGRect(x: 0, y: 0, width: 128, height: 128))
        let blankImage = try #require(context.makeImage())

        let analyzer = VisionFrameAnalyzer()
        let outcome = try analyzer.analyze(cgImage: blankImage)
        #expect(outcome == .absent)
    }

    @Test @MainActor func launchAtLoginManagerSerializesCheckAndSetEnabled() async {
        // #60: init()'s checkSystemStatus() must never overwrite a subsequent setEnabled(true)
        let suite = "com.opensource.hypermac.tests.login.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        final class SystemState: @unchecked Sendable {
            private let lock = NSLock()
            var registered = false
            func set(_ v: Bool) { lock.lock(); registered = v; lock.unlock() }
            func get() -> Bool { lock.lock(); defer { lock.unlock() }; return registered }
        }
        let state = SystemState()

        let mgr = LaunchAtLoginManager(
            defaults: defaults,
            registerFn: { _ in state.set(true) },
            unregisterFn: { _ in state.set(false) },
            checkStatusFn: { _ in state.get() },
            autoCheckOnInit: true
        )

        var completionResult: Bool? = nil
        mgr.setEnabled(true) { actual in
            completionResult = actual
        }

        for _ in 0..<40 {
            if completionResult != nil { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(completionResult == true)
        #expect(mgr.isEnabled == true)
        #expect(defaults.bool(forKey: "launch_at_login_enabled") == true)

        // Superseded setEnabled(true) immediately followed by setEnabled(false) MUST report false to the first completion (#202)
        var supersededResult: Bool? = nil
        var finalResult: Bool? = nil
        mgr.setEnabled(true) { actual in supersededResult = actual }
        mgr.setEnabled(false) { actual in finalResult = actual }
        for _ in 0..<40 {
            if supersededResult != nil && finalResult != nil { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(supersededResult == false)
        #expect(finalResult == false)
        #expect(mgr.isEnabled == false)
    }

    @Test @MainActor func permissionsManagerNeedsCameraPublishesAndHandlesCameraLessMacs() {
        let pm = PermissionsManager.shared
        let savedHw = pm.cameraHardwareProvider
        let savedAuth = pm.cameraAuthorizedProvider
        let savedEnabled = pm.presenceLockEnabledProvider
        defer {
            pm.cameraHardwareProvider = savedHw
            pm.cameraAuthorizedProvider = savedAuth
            pm.presenceLockEnabledProvider = savedEnabled
            pm.refreshStatus()
        }

        var hasHardware = true
        var isEnabled = true
        pm.cameraHardwareProvider = { hasHardware }
        pm.cameraAuthorizedProvider = { false }
        pm.presenceLockEnabledProvider = { isEnabled }

        var publishCount = 0
        let cancellable = pm.objectWillChange.sink { publishCount += 1 }
        defer { cancellable.cancel() }

        pm.refreshStatus()
        #expect(pm.needsCamera == true)
        let missingWithCamera = pm.missingCount

        // Toggle PresenceLock OFF while hasCamera stays false -> MUST publish and drop missingCount (#37)
        let beforeToggle = publishCount
        isEnabled = false
        pm.refreshStatus()
        #expect(pm.needsCamera == false)
        #expect(publishCount > beforeToggle)
        #expect(pm.missingCount == missingWithCamera - 1)

        // Camera-less Mac with PresenceLock enabled -> needsCamera stays false (#13)
        isEnabled = true
        hasHardware = false
        pm.refreshStatus()
        #expect(pm.needsCamera == false)
    }

    @Test @MainActor func caffeinateDefaultsToEnabledPersistsManualToggleAndPreservesPreferenceOnQuit() {
        let suite = "com.opensource.hypermac.tests.caffeinate.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        var createdCount = 0
        var releasedIDs: [IOPMAssertionID] = []
        var nextID: IOPMAssertionID = 100

        let makeManager = {
            CaffeinateManager(
                defaults: defaults,
                observeAppTermination: false,
                createAssertion: {
                    createdCount += 1
                    nextID += 1
                    return nextID
                },
                releaseAssertion: { id in
                    releasedIDs.append(id)
                    return true
                },
                onTimerExpired: {}
            )
        }

        // Fresh UserDefaults: enabled by default on launch
        let mgr1 = makeManager()
        #expect(mgr1.isPreferredEnabled == true)
        mgr1.startIfEnabled()
        #expect(mgr1.isActive == true)
        #expect(mgr1.selectedDuration == .indefinite)
        #expect(mgr1.remainingFormatted == "∞")
        #expect(createdCount == 1)

        // App termination releases assertion but preserves default-on preference for next launch
        mgr1.stopSync()
        #expect(mgr1.isActive == false)
        #expect(releasedIDs == [101])
        #expect(mgr1.isPreferredEnabled == true)

        // Relaunch activates again automatically
        let mgr2 = makeManager()
        mgr2.startIfEnabled()
        #expect(mgr2.isActive == true)
        #expect(createdCount == 2)

        // User manually toggles OFF -> persisted so next launch stays OFF
        mgr2.toggle()
        #expect(mgr2.isActive == false)
        #expect(mgr2.isPreferredEnabled == false)
        #expect(releasedIDs == [101, 102])

        let mgr3 = makeManager()
        mgr3.startIfEnabled()
        #expect(mgr3.isActive == false)
        #expect(createdCount == 2)

        // While OFF, selecting timed 15m and turning ON must NOT persist indefinite-on
        mgr3.setDuration(.min15)
        mgr3.toggle()
        #expect(mgr3.isActive == true)
        #expect(mgr3.isPreferredEnabled == false)
        // Simulate timer expiry -> disables and keeps preference OFF across relaunch
        mgr3.remainingSeconds = 1
        mgr3.tick()
        #expect(mgr3.isActive == false)
        #expect(mgr3.isPreferredEnabled == false)

        let mgr4 = makeManager()
        mgr4.startIfEnabled()
        #expect(mgr4.isActive == false)

        // Switching back to indefinite and toggling ON persists again
        mgr4.setDuration(.indefinite)
        mgr4.toggle()
        #expect(mgr4.isActive == true)
        #expect(mgr4.isPreferredEnabled == true)

        // Switching active indefinite session to timed 15m and letting it expire turns OFF across relaunch
        mgr4.setDuration(.min15)
        mgr4.remainingSeconds = 1
        mgr4.tick()
        #expect(mgr4.isActive == false)
        #expect(mgr4.isPreferredEnabled == false)

        let mgr5 = makeManager()
        mgr5.startIfEnabled()
        #expect(mgr5.isActive == false)

        // Turn back ON indefinitely to verify failed assertion path below has preferred = true
        mgr5.setDuration(.indefinite)
        mgr5.toggle()
        #expect(mgr5.isPreferredEnabled == true)
        mgr5.stopSync()

        // Failed assertion creation must not mark isActive = true
        let failingMgr = CaffeinateManager(
            defaults: defaults,
            observeAppTermination: false,
            createAssertion: { nil },
            releaseAssertion: { _ in true }
        )
        failingMgr.startIfEnabled()
        #expect(failingMgr.isActive == false)
    }

    @Test func appVersionMatchesBuildScriptAndAuthorFilesRemoved() throws {
        #expect(AppVersion.current == "2.0.7")
        #expect(AppVersion.resolve(bundleIdentifier: "com.apple.dt.xctest.tool", infoDictionary: ["CFBundleShortVersionString": "27.3"]) == "2.0.7")
        #expect(AppVersion.resolve(bundleIdentifier: "com.opensource.hypermac", infoDictionary: ["CFBundleShortVersionString": ""]) == "2.0.7")
        #expect(AppVersion.resolve(bundleIdentifier: "com.opensource.hypermac", infoDictionary: ["CFBundleShortVersionString": "2.0.7"]) == "2.0.7")

        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let buildScript = try String(contentsOf: repoRoot.appendingPathComponent("build.sh"), encoding: .utf8)
        #expect(buildScript.contains("<string>\(AppVersion.current)</string>"))

        let fm = FileManager.default
        for removed in [
            "Sources/SupportModalView.swift",
            "Sources/UpdateManager.swift",
            "Sources/LicenseManager.swift",
            "Resources/donate_qr.jpg",
            "Resources/zalo_group_qr.jpg",
            "Resources/cover.jpg",
            "version.json",
        ] {
            #expect(!fm.fileExists(atPath: repoRoot.appendingPathComponent(removed).path))
        }
    }
}

// MARK: - Local Test Doubles

private final class MockSlowAbsentChecker: PresenceChecking, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<PresenceCheckOutcome, Never>?
    var isInFlight: Bool {
        lock.lock(); defer { lock.unlock() }
        return continuation != nil
    }
    func currentPermissionStatus() -> CameraPermissionStatus { .authorized }
    func requestPermission() async -> Bool { true }
    func checkPresence() async -> PresenceCheckOutcome {
        await withCheckedContinuation { cont in
            lock.lock()
            continuation = cont
            lock.unlock()
        }
    }
    func resolveAbsent() {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(returning: .absent)
    }
}

private struct MockAuthorizedChecker: PresenceChecking {
    func currentPermissionStatus() -> CameraPermissionStatus { .authorized }
    func requestPermission() async -> Bool { true }
    func checkPresence() async -> PresenceCheckOutcome { .present(humanCount: 1) }
}

@MainActor
private final class MockUnlockedSessionObserver: SystemSessionObserving {
    var isScreenLocked: Bool = false
    var onSessionDidLock: (@MainActor () -> Void)?
    var onSessionDidUnlock: (@MainActor () -> Void)?
    var onSystemWakeOrClockChange: (@MainActor () -> Void)?
    func startObserving() {}
    func stopObserving() {}
}

private struct MockFixedClock: ClockProviding {
    let date: Date
    func now() -> Date { date }
}

@MainActor
private final class MockTimerToken: CancellableToken {
    func cancel() {}
}

@MainActor
private final class MockTimerScheduler: TimerScheduling {
    func schedule(after seconds: TimeInterval, action: @escaping @MainActor () -> Void) -> CancellableToken {
        MockTimerToken()
    }
}

@MainActor
private final class MockCapturingTimerScheduler: TimerScheduling {
    private var latestAction: (@MainActor () -> Void)?
    func schedule(after seconds: TimeInterval, action: @escaping @MainActor () -> Void) -> CancellableToken {
        latestAction = action
        return MockTimerToken()
    }
    func fireLatest() {
        let action = latestAction
        latestAction = nil
        action?()
    }
}

@MainActor
private final class MockActivityManager: AppActivityManaging {
    var beginCount = 0
    func beginMonitoringActivity() { beginCount += 1 }
    func endMonitoringActivity() {}
}

private final class MockDelayedPermissionChecker: PresenceChecking, @unchecked Sendable {
    private let lock = NSLock()
    private var status: CameraPermissionStatus = .notDetermined
    private var continuation: CheckedContinuation<Bool, Never>?
    private var _requestCount = 0

    var requestCount: Int {
        lock.lock(); defer { lock.unlock() }; return _requestCount
    }

    func currentPermissionStatus() -> CameraPermissionStatus {
        lock.lock(); defer { lock.unlock() }; return status
    }

    func requestPermission() async -> Bool {
        await withCheckedContinuation { cont in
            lock.lock()
            _requestCount += 1
            continuation = cont
            lock.unlock()
        }
    }

    func resolvePermission(granted: Bool) {
        lock.lock()
        status = granted ? .authorized : .denied
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(returning: granted)
    }

    func checkPresence() async -> PresenceCheckOutcome {
        .present(humanCount: 1)
    }
}

private final class MockMutableOutcomeChecker: PresenceChecking, @unchecked Sendable {
    private let lock = NSLock()
    private var _outcome: PresenceCheckOutcome
    init(outcome: PresenceCheckOutcome) { _outcome = outcome }
    var outcome: PresenceCheckOutcome {
        get { lock.lock(); defer { lock.unlock() }; return _outcome }
        set { lock.lock(); _outcome = newValue; lock.unlock() }
    }
    func currentPermissionStatus() -> CameraPermissionStatus { .authorized }
    func requestPermission() async -> Bool { true }
    func checkPresence() async -> PresenceCheckOutcome { outcome }
}

private struct MockFailingScreenLocker: ScreenLocking {
    let isDryRun: Bool = false
    func lockScreen() -> ScreenLockResult { .failed("Accessibility denied") }
}

private struct MockIdleProvider: UserInputIdleProviding {
    func secondsSinceLastUserInput() -> TimeInterval { 10 }
}

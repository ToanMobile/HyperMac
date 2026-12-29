import Combine
import Foundation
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

        let first = PresenceLockMigration.migrateIfNeeded(from: legacy, to: target)
        #expect(first.didMigrateSettings == true)
        #expect(first.shouldEnableLaunchAtLogin == true)
        #expect(target.double(forKey: "PresenceLock.checkIntervalSeconds") == 3.0)
        #expect(target.integer(forKey: "PresenceLock.activeSchedule.endMinutes") == 1070)

        // Second run is a no-op and never overwrites newer HyperMac settings
        target.set(15.0, forKey: "PresenceLock.checkIntervalSeconds")
        let second = PresenceLockMigration.migrateIfNeeded(from: legacy, to: target)
        #expect(second.didMigrateSettings == false)
        #expect(second.shouldEnableLaunchAtLogin == false)
        #expect(target.double(forKey: "PresenceLock.checkIntervalSeconds") == 15.0)
    }

    @Test func presenceLockMigrationRespectsExistingHyperMacKeysAndDisabledLogin() {
        let legacySuite = "com.opensource.hypermac.tests.legacy2.\(UUID().uuidString)"
        let targetSuite = "com.opensource.hypermac.tests.target2.\(UUID().uuidString)"
        let legacy = UserDefaults(suiteName: legacySuite)!
        let target = UserDefaults(suiteName: targetSuite)!
        defer {
            legacy.removePersistentDomain(forName: legacySuite)
            target.removePersistentDomain(forName: targetSuite)
        }

        legacy.set(3.0, forKey: "PresenceLock.checkIntervalSeconds")
        legacy.set("/Applications/PresenceLock.app", forKey: "PresenceLock.launchAtLogin.autoRegisteredBundlePath")
        legacy.set(true, forKey: "PresenceLock.launchAtLogin.userDisabled")

        target.set(20.0, forKey: "PresenceLock.checkIntervalSeconds")

        let res = PresenceLockMigration.migrateIfNeeded(from: legacy, to: target)
        #expect(res.didMigrateSettings == false)
        #expect(res.shouldEnableLaunchAtLogin == false)
        #expect(target.double(forKey: "PresenceLock.checkIntervalSeconds") == 20.0)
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

        // Caffeinate inhibits locking and resumes automatically when turned off (#19)
        manager.updateInhibitors(caffeinate: true, virtualDisplay: false)
        #expect(manager.isInhibitedByHyperMac == true)
        #expect(manager.snapshot.state == .pausedByUser)

        manager.updateInhibitors(caffeinate: false, virtualDisplay: false)
        for _ in 0..<5 { await Task.yield() }
        #expect(manager.isInhibitedByHyperMac == false)
        #expect(manager.snapshot.state == .monitoring)

        // Toggling feature off notifies PermissionsManager refresh (#37)
        manager.setFeatureEnabled(false)
        #expect(permRefreshCount == 1)
        #expect(manager.snapshot.state == .idle)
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

    @Test func updateManagerRejectsUpstreamURLsAndVersionJsonPointsToFork() throws {
        // Fork URLs accepted
        #expect(UpdateManager.validatedForkURL("https://github.com/ToanMobile/HyperMac/releases/download/v2.0.7/HyperMac.zip") != nil)
        #expect(UpdateManager.validatedForkURL("https://github.com/ToanMobile/HyperMac/releases/tag/v2.0.7") != nil)

        // Upstream URLs strictly rejected (#1, #12, #24, #40)
        #expect(UpdateManager.validatedForkURL("https://github.com/mrgoose000000-gif/HyperMac/releases/download/v2.0.8/HyperMac.zip") == nil)
        #expect(UpdateManager.validatedForkURL("https://github.com/mrgoose000000-gif/HyperMac/releases/tag/v2.0.8") == nil)

        // A manifest containing an upstream download_url or html_url MUST be rejected completely (#40)
        let upstreamManifest = VersionManifest(
            version: "2.0.8",
            name: "Upstream",
            notes: nil,
            downloadUrl: "https://github.com/mrgoose000000-gif/HyperMac/releases/download/v2.0.8/HyperMac.zip",
            htmlUrl: "https://github.com/mrgoose000000-gif/HyperMac/releases/tag/v2.0.8"
        )
        #expect(UpdateManager.validatedManifestURLs(from: upstreamManifest) == nil)

        // Real version.json in repo root must decode cleanly and pass fork URL validation
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let manifestData = try Data(contentsOf: repoRoot.appendingPathComponent("version.json"))
        let decoded = try JSONDecoder().decode(VersionManifest.self, from: manifestData)
        #expect(decoded.version == UpdateManager.currentVersion)
        #expect(UpdateManager.validatedManifestURLs(from: decoded) != nil)
    }
}

// MARK: - Local Test Doubles

private struct MockAuthorizedChecker: PresenceChecking {
    func currentPermissionStatus() -> CameraPermissionStatus { .authorized }
    func requestPermission() async -> Bool { true }
    func checkPresence() async -> PresenceCheckOutcome { .present(faceCount: 1, humanCount: 1) }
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
private final class MockActivityManager: AppActivityManaging {
    func beginMonitoringActivity() {}
    func endMonitoringActivity() {}
}

private struct MockIdleProvider: UserInputIdleProviding {
    func secondsSinceLastUserInput() -> TimeInterval { 10 }
}

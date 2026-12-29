// SPDX-License-Identifier: GPL-3.0-only
// HyperMac — One-time Migration & Verified Retirement of Standalone PresenceLock.app (`com.local.PresenceLock`)

import AppKit
import Foundation

public struct PresenceLockMigrationResult: Equatable, Sendable {
    public let didMigrateSettings: Bool
    public let shouldEnableLaunchAtLogin: Bool
    public let shouldRetireLegacyArtifacts: Bool
    public let legacyBundlePath: String
    public let loginStatusIndeterminate: Bool

    public init(
        didMigrateSettings: Bool,
        shouldEnableLaunchAtLogin: Bool,
        shouldRetireLegacyArtifacts: Bool = false,
        legacyBundlePath: String = PresenceLockMigration.legacyDefaultBundlePath,
        loginStatusIndeterminate: Bool = false
    ) {
        self.didMigrateSettings = didMigrateSettings
        self.shouldEnableLaunchAtLogin = shouldEnableLaunchAtLogin
        self.shouldRetireLegacyArtifacts = shouldRetireLegacyArtifacts
        self.legacyBundlePath = legacyBundlePath
        self.loginStatusIndeterminate = loginStatusIndeterminate
    }
}

public enum PresenceLockMigration {
    public static let legacyBundleIdentifier = "com.local.PresenceLock"
    public static let legacyDefaultBundlePath = "/Applications/PresenceLock.app"
    public static let migratedFlagKey = "hypermac_presence_migrated_v1"
    public static let loginMigratedFlagKey = "hypermac_presence_login_migrated_v1"

    private static let intervalKey = "PresenceLock.checkIntervalSeconds"
    private static let scheduleKeys: [String] = [
        "PresenceLock.activeSchedule.enabled",
        "PresenceLock.activeSchedule.startMinutes",
        "PresenceLock.activeSchedule.endMinutes",
        "PresenceLock.activeSchedule.weekdaysMask",
    ]
    private static let allPresenceKeys: [String] = [intervalKey] + scheduleKeys

    private static let legacyAutoRegisteredPathKey = "PresenceLock.launchAtLogin.autoRegisteredBundlePath"
    private static let legacyUserDisabledLoginKey = "PresenceLock.launchAtLogin.userDisabled"

    /// Verifies that the bundle at `path` exists AND actually has bundle identifier `com.local.PresenceLock`
    /// before HyperMac ever retires or unregisters it.
    public static func isVerifiedStandalonePresenceLockBundle(at path: String) -> Bool {
        guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else { return false }
        return Bundle(path: path)?.bundleIdentifier == legacyBundleIdentifier
    }

    /// Fast, zero-AppleScript check used to avoid touching System Events on fresh installations
    /// that have never had standalone PresenceLock installed.
    public static func hasAnyLegacyTrace(
        legacyDefaults: UserDefaults? = UserDefaults(suiteName: legacyBundleIdentifier),
        verifyBundle: (String) -> Bool = isVerifiedStandalonePresenceLockBundle
    ) -> Bool {
        if verifyBundle(legacyDefaultBundlePath) { return true }
        guard let legacyDefaults else { return false }
        if let savedPath = legacyDefaults.string(forKey: legacyAutoRegisteredPathKey), !savedPath.isEmpty {
            return true
        }
        return allPresenceKeys.contains { legacyDefaults.object(forKey: $0) != nil }
    }

    /// Copies standalone PresenceLock settings (`com.local.PresenceLock`) into HyperMac's defaults
    /// domain once, migrating interval and schedule groups independently so one existing preference
    /// does not block migrating the other.
    ///
    /// Login-item migration & retirement is tracked separately (`loginMigratedFlagKey`):
    /// - Honors BOTH live System Events login items (matching exact verified path) AND standalone
    ///   `SMAppService` records (`autoRegisteredBundlePath` + verified bundle, not user-disabled).
    /// - Leaves migration pending (NOT marked complete) whenever System Events cannot be queried
    ///   while a verified standalone bundle still exists (e.g. Automation denied), or until HyperMac
    ///   confirms replacement registration AND legacy login-item/bundle retirement succeeded.
    @discardableResult
    public static func migrateIfNeeded(
        from legacyDefaults: UserDefaults? = UserDefaults(suiteName: legacyBundleIdentifier),
        to targetDefaults: UserDefaults = .standard,
        isLegacyLoginItemActive: ((String) -> Bool?)? = nil,
        verifyBundle: (String) -> Bool = isVerifiedStandalonePresenceLockBundle
    ) -> PresenceLockMigrationResult {
        var migratedAny = false
        if !targetDefaults.bool(forKey: migratedFlagKey) {
            if let legacyDefaults {
                // Group 1: check interval (migrated independently if target has none)
                if targetDefaults.object(forKey: intervalKey) == nil,
                   let val = legacyDefaults.object(forKey: intervalKey) {
                    targetDefaults.set(val, forKey: intervalKey)
                    migratedAny = true
                }
                // Group 2: active schedule (migrated independently if target has no schedule keys)
                let targetHasSchedule = scheduleKeys.contains { targetDefaults.object(forKey: $0) != nil }
                if !targetHasSchedule {
                    for key in scheduleKeys {
                        if let val = legacyDefaults.object(forKey: key) {
                            targetDefaults.set(val, forKey: key)
                            migratedAny = true
                        }
                    }
                }
            }
            targetDefaults.set(true, forKey: migratedFlagKey)
        }

        let legacyRegisteredPath = legacyDefaults?.string(forKey: legacyAutoRegisteredPathKey) ?? ""
        let candidateBundlePath = legacyRegisteredPath.isEmpty ? legacyDefaultBundlePath : legacyRegisteredPath
        let verifiedBundlePath: String
        if verifyBundle(candidateBundlePath) {
            verifiedBundlePath = candidateBundlePath
        } else if verifyBundle(legacyDefaultBundlePath) {
            verifiedBundlePath = legacyDefaultBundlePath
        } else {
            verifiedBundlePath = ""
        }
        let hasVerifiedBundle = !verifiedBundlePath.isEmpty
        let effectivePath = hasVerifiedBundle ? verifiedBundlePath : candidateBundlePath

        if targetDefaults.bool(forKey: loginMigratedFlagKey) {
            return PresenceLockMigrationResult(
                didMigrateSettings: migratedAny,
                shouldEnableLaunchAtLogin: false,
                shouldRetireLegacyArtifacts: false,
                legacyBundlePath: effectivePath,
                loginStatusIndeterminate: false
            )
        }

        let legacyUserDisabled = legacyDefaults?.bool(forKey: legacyUserDisabledLoginKey) ?? false
        let hasSMAppServiceRecord = !legacyRegisteredPath.isEmpty && !legacyUserDisabled && hasVerifiedBundle

        // Only query System Events if there is any legacy trace to avoid prompting fresh users.
        let hasTrace = hasVerifiedBundle || !legacyRegisteredPath.isEmpty
        let liveStatus: Bool? = hasTrace ? isLegacyLoginItemActive?(effectivePath) : false

        let shouldEnableLogin: Bool
        let shouldRetire: Bool
        let indeterminate: Bool

        if liveStatus == true || hasSMAppServiceRecord {
            // Standalone PresenceLock starts at login (either via System Events or SMAppService).
            // Do NOT mark loginMigratedFlagKey yet; caller marks it after HyperMac registration
            // AND legacy login-item/bundle retirement are verified.
            shouldEnableLogin = true
            shouldRetire = true
            indeterminate = false
        } else if liveStatus == false {
            // System Events confirmed no matching login item and no active SMAppService record.
            shouldEnableLogin = false
            shouldRetire = hasVerifiedBundle
            indeterminate = false
            if !hasVerifiedBundle {
                targetDefaults.set(true, forKey: loginMigratedFlagKey)
            }
        } else {
            // liveStatus == nil (e.g. Automation denied) and no active SMAppService record.
            // If a verified bundle exists, the user may have manually registered it in Login Items:
            // leave loginMigratedFlagKey UNSET so we retry once status can be determined!
            shouldEnableLogin = false
            shouldRetire = false
            indeterminate = hasVerifiedBundle
            if !hasVerifiedBundle && legacyRegisteredPath.isEmpty {
                targetDefaults.set(true, forKey: loginMigratedFlagKey)
            }
        }

        return PresenceLockMigrationResult(
            didMigrateSettings: migratedAny,
            shouldEnableLaunchAtLogin: shouldEnableLogin,
            shouldRetireLegacyArtifacts: shouldRetire,
            legacyBundlePath: effectivePath,
            loginStatusIndeterminate: indeterminate
        )
    }

    /// Marks Launch at Login migration & retirement complete ONLY after confirmed success.
    public static func markLoginMigrationCompleted(in targetDefaults: UserDefaults = .standard) {
        targetDefaults.set(true, forKey: loginMigratedFlagKey)
    }

    /// Moves a verified `com.local.PresenceLock` bundle safely to Trash (never deletes an
    /// unrelated app that happens to share the filename).
    @discardableResult
    public static func retireVerifiedLegacyBundle(
        at path: String = legacyDefaultBundlePath,
        verifyBundle: (String) -> Bool = isVerifiedStandalonePresenceLockBundle,
        trashAction: ((URL) throws -> Void)? = nil
    ) -> Bool {
        guard !path.isEmpty else { return true }
        guard FileManager.default.fileExists(atPath: path) else { return true }
        guard verifyBundle(path) else { return false }
        let url = URL(fileURLWithPath: path)
        do {
            if let trashAction {
                try trashAction(url)
            } else {
                var resultingURL: NSURL?
                try FileManager.default.trashItem(at: url, resultingItemURL: &resultingURL)
            }
            return true
        } catch {
            appLog("⚠️ PresenceLockMigration: Could not move \(path) to Trash: \(error.localizedDescription)")
            return false
        }
    }

    /// Requests graceful termination of any running standalone `com.local.PresenceLock` process
    /// and waits asynchronously until it has exited (up to `maxWaitSeconds`) so preferences are
    /// flushed and no dual camera monitor runs.
    @MainActor
    @discardableResult
    public static func waitForStandaloneTermination(
        maxWaitSeconds: TimeInterval = 3.0,
        pollIntervalNanoseconds: UInt64 = 100_000_000,
        runningAppsProvider: (() -> [NSRunningApplication])? = nil
    ) async -> Bool {
        let fetchApps: () -> [NSRunningApplication] = runningAppsProvider ?? {
            NSRunningApplication.runningApplications(withBundleIdentifier: legacyBundleIdentifier)
        }
        let initial = fetchApps().filter { !$0.isTerminated }
        guard !initial.isEmpty else { return true }

        var allAccepted = true
        for app in initial {
            if !app.terminate() {
                allAccepted = false
            }
        }
        if !allAccepted {
            return false
        }

        let deadline = Date().addingTimeInterval(maxWaitSeconds)
        while Date() < deadline {
            if fetchApps().allSatisfy({ $0.isTerminated }) {
                return true
            }
            try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
        return fetchApps().allSatisfy({ $0.isTerminated })
    }
}

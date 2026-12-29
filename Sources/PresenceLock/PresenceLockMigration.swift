// SPDX-License-Identifier: GPL-3.0-only
// HyperMac — One-time Migration from Standalone PresenceLock.app (`com.local.PresenceLock`)

import AppKit
import Foundation

public struct PresenceLockMigrationResult: Equatable, Sendable {
    public let didMigrateSettings: Bool
    public let shouldEnableLaunchAtLogin: Bool

    public init(didMigrateSettings: Bool, shouldEnableLaunchAtLogin: Bool) {
        self.didMigrateSettings = didMigrateSettings
        self.shouldEnableLaunchAtLogin = shouldEnableLaunchAtLogin
    }
}

public enum PresenceLockMigration {
    public static let legacyBundleIdentifier = "com.local.PresenceLock"
    public static let legacyLoginItemName = "PresenceLock"
    public static let legacyDefaultBundlePath = "/Applications/PresenceLock.app"
    public static let migratedFlagKey = "hypermac_presence_migrated_v1"
    public static let loginMigratedFlagKey = "hypermac_presence_login_migrated_v1"

    private static let presenceKeys: [String] = [
        "PresenceLock.checkIntervalSeconds",
        "PresenceLock.activeSchedule.enabled",
        "PresenceLock.activeSchedule.startMinutes",
        "PresenceLock.activeSchedule.endMinutes",
        "PresenceLock.activeSchedule.weekdaysMask",
    ]

    private static let legacyAutoRegisteredPathKey = "PresenceLock.launchAtLogin.autoRegisteredBundlePath"
    private static let legacyUserDisabledLoginKey = "PresenceLock.launchAtLogin.userDisabled"

    /// Copies standalone PresenceLock settings (`com.local.PresenceLock`) into HyperMac's defaults
    /// domain once, without overwriting any existing HyperMac PresenceLock settings.
    /// Login-item migration is tracked separately (`loginMigratedFlagKey`) and is NOT marked complete
    /// until HyperMac's Launch at Login registration has actually succeeded (`markLoginMigrationCompleted`).
    @discardableResult
    public static func migrateIfNeeded(
        from legacyDefaults: UserDefaults? = UserDefaults(suiteName: legacyBundleIdentifier),
        to targetDefaults: UserDefaults = .standard,
        isLegacyLoginItemActive: (() -> Bool?)? = nil,
        legacyBundleExists: ((String) -> Bool)? = nil
    ) -> PresenceLockMigrationResult {
        var migratedAny = false
        if !targetDefaults.bool(forKey: migratedFlagKey) {
            let targetAlreadyHasPresenceKeys = presenceKeys.contains { targetDefaults.object(forKey: $0) != nil }
            if let legacyDefaults, !targetAlreadyHasPresenceKeys {
                for key in presenceKeys {
                    if let value = legacyDefaults.object(forKey: key) {
                        targetDefaults.set(value, forKey: key)
                        migratedAny = true
                    }
                }
            }
            targetDefaults.set(true, forKey: migratedFlagKey)
        }

        let shouldEnableLogin: Bool
        if targetDefaults.bool(forKey: loginMigratedFlagKey) {
            shouldEnableLogin = false
        } else {
            let liveStatus = isLegacyLoginItemActive?()
            if let liveStatus {
                // Authoritative System Events check: catches manual registrations AND respects
                // users who later removed PresenceLock from System Settings -> Login Items.
                shouldEnableLogin = liveStatus
                if !liveStatus {
                    targetDefaults.set(true, forKey: loginMigratedFlagKey)
                }
            } else {
                // Fallback when System Events cannot be queried (e.g. Automation denied):
                // require both non-disabled preference AND existing standalone bundle.
                let legacyRegisteredPath = legacyDefaults?.string(forKey: legacyAutoRegisteredPathKey) ?? ""
                let legacyUserDisabled = legacyDefaults?.bool(forKey: legacyUserDisabledLoginKey) ?? false
                let pathExists = (legacyBundleExists ?? { FileManager.default.fileExists(atPath: $0) })(
                    legacyRegisteredPath.isEmpty ? legacyDefaultBundlePath : legacyRegisteredPath
                )
                shouldEnableLogin = !legacyRegisteredPath.isEmpty && !legacyUserDisabled && pathExists
                if !shouldEnableLogin {
                    targetDefaults.set(true, forKey: loginMigratedFlagKey)
                }
            }
        }

        return PresenceLockMigrationResult(
            didMigrateSettings: migratedAny,
            shouldEnableLaunchAtLogin: shouldEnableLogin
        )
    }

    /// Marks Launch at Login migration complete ONLY after HyperMac's own registration succeeded.
    public static func markLoginMigrationCompleted(in targetDefaults: UserDefaults = .standard) {
        targetDefaults.set(true, forKey: loginMigratedFlagKey)
    }

    /// Gracefully asks any running standalone `PresenceLock.app` (`com.local.PresenceLock`) to quit
    /// so ZIP/DMG drag-installs never run two competing camera monitors side by side.
    @MainActor
    @discardableResult
    public static func retireRunningStandalonePresenceLock(
        runningAppsProvider: (() -> [NSRunningApplication])? = nil
    ) -> Int {
        let apps = runningAppsProvider?()
            ?? NSRunningApplication.runningApplications(withBundleIdentifier: legacyBundleIdentifier)
        var terminated = 0
        for app in apps where !app.isTerminated {
            _ = app.terminate()
            terminated += 1
        }
        return terminated
    }
}

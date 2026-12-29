// SPDX-License-Identifier: GPL-3.0-only
// HyperMac — One-time Migration from Standalone PresenceLock.app (`com.local.PresenceLock`)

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
    public static let migratedFlagKey = "hypermac_presence_migrated_v1"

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
    /// Also reports whether the standalone app had Launch at Login active so HyperMac can preserve
    /// reboot auto-start before the standalone app/login item is removed.
    @discardableResult
    public static func migrateIfNeeded(
        from legacyDefaults: UserDefaults? = UserDefaults(suiteName: legacyBundleIdentifier),
        to targetDefaults: UserDefaults = .standard
    ) -> PresenceLockMigrationResult {
        if targetDefaults.bool(forKey: migratedFlagKey) {
            return PresenceLockMigrationResult(didMigrateSettings: false, shouldEnableLaunchAtLogin: false)
        }

        let targetAlreadyHasPresenceKeys = presenceKeys.contains { targetDefaults.object(forKey: $0) != nil }
        guard let legacyDefaults else {
            targetDefaults.set(true, forKey: migratedFlagKey)
            return PresenceLockMigrationResult(didMigrateSettings: false, shouldEnableLaunchAtLogin: false)
        }

        var migratedAny = false
        if !targetAlreadyHasPresenceKeys {
            for key in presenceKeys {
                if let value = legacyDefaults.object(forKey: key) {
                    targetDefaults.set(value, forKey: key)
                    migratedAny = true
                }
            }
        }

        let legacyRegisteredPath = legacyDefaults.string(forKey: legacyAutoRegisteredPathKey) ?? ""
        let legacyUserDisabled = legacyDefaults.bool(forKey: legacyUserDisabledLoginKey)
        let shouldEnableLogin = !legacyRegisteredPath.isEmpty && !legacyUserDisabled

        targetDefaults.set(true, forKey: migratedFlagKey)
        return PresenceLockMigrationResult(
            didMigrateSettings: migratedAny,
            shouldEnableLaunchAtLogin: shouldEnableLogin
        )
    }
}

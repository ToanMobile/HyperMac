// SPDX-License-Identifier: GPL-3.0-only
// HyperMac — One-time Migration & Verified Retirement of Standalone PresenceLock.app (`com.local.PresenceLock`)

import AppKit
import Foundation

public struct PresenceLockMigrationResult: Equatable, Sendable {
    public let didMigrateSettings: Bool
    /// True ONLY when System Events authoritatively confirmed a login item at a verified
    /// `com.local.PresenceLock` bundle path.
    public let shouldEnableLaunchAtLogin: Bool
    /// True when System Events confirmed a login item exists at `legacyBundlePath` and must be
    /// removed BEFORE trashing the bundle.
    public let hasConfirmedSystemEventsLoginItem: Bool
    /// True when a verified standalone `com.local.PresenceLock` bundle can be retired safely now.
    public let shouldRetireLegacyArtifacts: Bool
    /// True when standalone had a non-disabled `SMAppService` record on its exact verified bundle
    /// while System Events reported `false` and HyperMac's Launch at Login is off — ask the user
    /// via a one-time card banner instead of silently guessing or silently discarding auto-start.
    public let needsLaunchAtLoginConfirmation: Bool
    /// Verified path of the standalone `com.local.PresenceLock` bundle (empty if none verified).
    public let legacyBundlePath: String
    /// True when System Events could not be queried (`nil`) while a verified standalone bundle exists.
    public let loginStatusIndeterminate: Bool

    public init(
        didMigrateSettings: Bool,
        shouldEnableLaunchAtLogin: Bool,
        hasConfirmedSystemEventsLoginItem: Bool = false,
        shouldRetireLegacyArtifacts: Bool = false,
        needsLaunchAtLoginConfirmation: Bool = false,
        legacyBundlePath: String = "",
        loginStatusIndeterminate: Bool = false
    ) {
        self.didMigrateSettings = didMigrateSettings
        self.shouldEnableLaunchAtLogin = shouldEnableLaunchAtLogin
        self.hasConfirmedSystemEventsLoginItem = hasConfirmedSystemEventsLoginItem
        self.shouldRetireLegacyArtifacts = shouldRetireLegacyArtifacts
        self.needsLaunchAtLoginConfirmation = needsLaunchAtLoginConfirmation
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
    /// before HyperMac ever queries its login item, unregisters it, or moves it to Trash.
    public static func isVerifiedStandalonePresenceLockBundle(at path: String) -> Bool {
        guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else { return false }
        return Bundle(path: path)?.bundleIdentifier == legacyBundleIdentifier
    }

    /// Fast, zero-AppleScript check used by `PresenceLockManager` to skip legacy System Events
    /// queries when no trace of standalone `PresenceLock` exists on disk or in preferences.
    public static func hasAnyLegacyTrace(
        legacyDefaults: UserDefaults? = UserDefaults(suiteName: legacyBundleIdentifier),
        verifyBundle: (String) -> Bool = isVerifiedStandalonePresenceLockBundle
    ) -> Bool {
        if verifyBundle(legacyDefaultBundlePath) { return true }
        guard let legacyDefaults else { return false }
        if let savedPath = legacyDefaults.string(forKey: legacyAutoRegisteredPathKey), !savedPath.isEmpty,
           verifyBundle(savedPath) {
            return true
        }
        return allPresenceKeys.contains { legacyDefaults.object(forKey: $0) != nil }
    }

    /// Copies standalone PresenceLock settings (`com.local.PresenceLock`) into HyperMac's defaults
    /// domain once, migrating interval and schedule groups independently so one existing preference
    /// does not block migrating the other.
    ///
    /// Login-item & bundle retirement rules (verified-identity, fail-closed):
    /// - Never queries or unregisters a login item for an unverified path.
    /// - Never enables Launch at Login solely from a stale `autoRegisteredBundlePath` preference.
    /// - If `liveStatus == true` (verified bundle path): enables HyperMac Launch at Login, then
    ///   requires confirmed removal of the legacy login item BEFORE trashing the verified bundle.
    /// - If `liveStatus == false` and the exact verified saved bundle has a non-disabled SMAppService
    ///   hint while HyperMac's Launch at Login is off: sets `needsLaunchAtLoginConfirmation = true`
    ///   so the UI asks the user before trashing (avoiding both false auto-enable and silent startup loss).
    /// - If `liveStatus == nil` (Automation denied) while a verified bundle exists: leaves migration
    ///   pending without trashing; if no verified bundle exists, marks login migration done.
    @discardableResult
    public static func migrateIfNeeded(
        from legacyDefaults: UserDefaults? = UserDefaults(suiteName: legacyBundleIdentifier),
        to targetDefaults: UserDefaults = .standard,
        isHyperMacLaunchAtLoginEnabled: Bool = false,
        isLegacyLoginItemActive: ((String) -> Bool?)? = nil,
        verifyBundle: (String) -> Bool = isVerifiedStandalonePresenceLockBundle
    ) -> PresenceLockMigrationResult {
        var migratedAny = false
        if !targetDefaults.bool(forKey: migratedFlagKey) {
            if let legacyDefaults {
                if targetDefaults.object(forKey: intervalKey) == nil,
                   let val = legacyDefaults.object(forKey: intervalKey) {
                    targetDefaults.set(val, forKey: intervalKey)
                    migratedAny = true
                }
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
        let savedPathVerified = !legacyRegisteredPath.isEmpty && verifyBundle(legacyRegisteredPath)
        let defaultPathVerified = verifyBundle(legacyDefaultBundlePath)
        let verifiedCandidates = ([savedPathVerified ? legacyRegisteredPath : nil, defaultPathVerified ? legacyDefaultBundlePath : nil].compactMap { $0 })
            .reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        let verifiedBundlePath = verifiedCandidates.first ?? ""
        let hasVerifiedBundle = !verifiedBundlePath.isEmpty

        if targetDefaults.bool(forKey: loginMigratedFlagKey) {
            return PresenceLockMigrationResult(
                didMigrateSettings: migratedAny,
                shouldEnableLaunchAtLogin: false,
                hasConfirmedSystemEventsLoginItem: false,
                shouldRetireLegacyArtifacts: false,
                needsLaunchAtLoginConfirmation: false,
                legacyBundlePath: verifiedBundlePath,
                loginStatusIndeterminate: false
            )
        }

        // Never query or unregister a System Events login item unless a verified com.local.PresenceLock
        // bundle actually exists at that path.
        guard hasVerifiedBundle else {
            targetDefaults.set(true, forKey: loginMigratedFlagKey)
            return PresenceLockMigrationResult(
                didMigrateSettings: migratedAny,
                shouldEnableLaunchAtLogin: false,
                hasConfirmedSystemEventsLoginItem: false,
                shouldRetireLegacyArtifacts: false,
                needsLaunchAtLoginConfirmation: false,
                legacyBundlePath: "",
                loginStatusIndeterminate: false
            )
        }

        let legacyUserDisabled = legacyDefaults?.bool(forKey: legacyUserDisabledLoginKey) ?? false
        var liveStatus: Bool? = false
        var matchedPath = verifiedBundlePath
        for candidate in verifiedCandidates {
            let status = isLegacyLoginItemActive?(candidate)
            if status == true { liveStatus = true; matchedPath = candidate; break }
            if status == nil { liveStatus = nil }
        }

        if liveStatus == true {
            return PresenceLockMigrationResult(
                didMigrateSettings: migratedAny,
                shouldEnableLaunchAtLogin: true,
                hasConfirmedSystemEventsLoginItem: true,
                shouldRetireLegacyArtifacts: true,
                needsLaunchAtLoginConfirmation: false,
                legacyBundlePath: matchedPath,
                loginStatusIndeterminate: false
            )
        }

        if liveStatus == false {
            // Exact verified saved path had SMAppService auto-registration and user never disabled it,
            // while HyperMac Launch at Login is off: ask the user instead of guessing or silently losing startup.
            let hasExactSMAppServiceHint = savedPathVerified && !legacyUserDisabled
            if hasExactSMAppServiceHint && !isHyperMacLaunchAtLoginEnabled {
                return PresenceLockMigrationResult(
                    didMigrateSettings: migratedAny,
                    shouldEnableLaunchAtLogin: false,
                    hasConfirmedSystemEventsLoginItem: false,
                    shouldRetireLegacyArtifacts: false,
                    needsLaunchAtLoginConfirmation: true,
                    legacyBundlePath: verifiedBundlePath,
                    loginStatusIndeterminate: false
                )
            }
            return PresenceLockMigrationResult(
                didMigrateSettings: migratedAny,
                shouldEnableLaunchAtLogin: false,
                hasConfirmedSystemEventsLoginItem: false,
                shouldRetireLegacyArtifacts: true,
                needsLaunchAtLoginConfirmation: false,
                legacyBundlePath: verifiedBundlePath,
                loginStatusIndeterminate: false
            )
        }

        // liveStatus == nil (System Events Automation denied) while verified bundle exists:
        // leave loginMigratedFlagKey UNSET so we never silently trash or discard manual login items.
        return PresenceLockMigrationResult(
            didMigrateSettings: migratedAny,
            shouldEnableLaunchAtLogin: false,
            hasConfirmedSystemEventsLoginItem: false,
            shouldRetireLegacyArtifacts: false,
            needsLaunchAtLoginConfirmation: false,
            legacyBundlePath: verifiedBundlePath,
            loginStatusIndeterminate: true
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
        while !Task.isCancelled && Date() < deadline {
            if fetchApps().allSatisfy({ $0.isTerminated }) { return true }
            guard (try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)) != nil else { return false }
        }
        return !Task.isCancelled && fetchApps().allSatisfy({ $0.isTerminated })
    }
}

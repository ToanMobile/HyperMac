// SPDX-License-Identifier: GPL-3.0-only
import Foundation

public enum AppVersion {
    public static let bundleIdentifier = "com.opensource.hypermac"
    public static let fallback = "2.0.7"

    /// Resolves the HyperMac app version strictly from a matching `com.opensource.hypermac`
    /// bundle dictionary so foreign test hosts (e.g. `com.apple.dt.xctest.tool`) or empty
    /// strings never override the version.
    public static func resolve(
        bundleIdentifier: String?,
        infoDictionary: [String: Any]?
    ) -> String {
        guard bundleIdentifier == Self.bundleIdentifier,
              let raw = infoDictionary?["CFBundleShortVersionString"] as? String else {
            return fallback
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallback : trimmed
    }

    public static var current: String {
        resolve(
            bundleIdentifier: Bundle.main.bundleIdentifier,
            infoDictionary: Bundle.main.infoDictionary
        )
    }
}

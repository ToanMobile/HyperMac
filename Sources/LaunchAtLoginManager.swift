import Foundation
import AppKit
import ServiceManagement

@MainActor
public class LaunchAtLoginManager: ObservableObject {
    public static let shared = LaunchAtLoginManager()

    @Published public var isEnabled: Bool = false

    private let queue = DispatchQueue(label: "com.opensource.hypermac.launch-at-login")
    private let defaults: UserDefaults
    private let registerFn: @Sendable (String) -> Void
    private let unregisterFn: @Sendable (String) -> Void
    private let checkStatusFn: @Sendable (String) -> Bool
    private let appPathProvider: @Sendable () -> String
    private let generationLock = NSLock()
    private nonisolated(unsafe) var _syncedGeneration: UInt64 = 0
    private var operationGeneration: UInt64 = 0 {
        didSet { generationLock.lock(); _syncedGeneration = operationGeneration; generationLock.unlock() }
    }
    internal var currentGeneration: UInt64 { operationGeneration }
    nonisolated internal var threadSafeGeneration: UInt64 {
        generationLock.lock(); defer { generationLock.unlock() }; return _syncedGeneration
    }

    private convenience init() {
        self.init(
            defaults: .standard,
            registerFn: { Self.registerLaunchAtLogin(appPath: $0) },
            unregisterFn: { Self.unregisterLaunchAtLogin(appPath: $0) },
            checkStatusFn: { Self.isSystemLaunchAtLoginActive(appPath: $0) },
            appPathProvider: { Self.currentAppPath },
            autoCheckOnInit: true
        )
    }

    internal init(
        defaults: UserDefaults,
        registerFn: @escaping @Sendable (String) -> Void,
        unregisterFn: @escaping @Sendable (String) -> Void,
        checkStatusFn: @escaping @Sendable (String) -> Bool,
        appPathProvider: @escaping @Sendable () -> String = { "/Applications/HyperMac.app" },
        autoCheckOnInit: Bool = true
    ) {
        self.defaults = defaults
        self.registerFn = registerFn
        self.unregisterFn = unregisterFn
        self.checkStatusFn = checkStatusFn
        self.appPathProvider = appPathProvider
        if defaults.object(forKey: "launch_at_login_enabled") != nil {
            self.isEnabled = defaults.bool(forKey: "launch_at_login_enabled")
        }
        if autoCheckOnInit {
            checkSystemStatus()
        }
    }

    public func setEnabled(_ enabled: Bool, completion: (@MainActor (Bool) -> Void)? = nil) {
        operationGeneration &+= 1
        let gen = operationGeneration
        self.isEnabled = enabled
        defaults.set(enabled, forKey: "launch_at_login_enabled")

        let appPath = appPathProvider()
        let registerFn = self.registerFn
        let unregisterFn = self.unregisterFn
        let checkStatusFn = self.checkStatusFn

        queue.async { [weak self] in
            if enabled {
                registerFn(appPath)
            } else {
                unregisterFn(appPath)
            }

            let actualStatus = checkStatusFn(appPath)
            DispatchQueue.main.async {
                guard let self else {
                    completion?(false)
                    return
                }
                let isLatest = (self.operationGeneration == gen)
                if isLatest {
                    self.isEnabled = actualStatus
                    self.defaults.set(actualStatus, forKey: "launch_at_login_enabled")
                }
                // Only report success when this operation was NOT superseded by a newer toggle.
                completion?(isLatest && actualStatus)
            }
        }
    }

    public func checkSystemStatus() {
        let gen = operationGeneration
        let appPath = appPathProvider()
        let checkStatusFn = self.checkStatusFn

        queue.async { [weak self] in
            let active = checkStatusFn(appPath)
            DispatchQueue.main.async {
                guard let self, self.operationGeneration == gen else { return }
                self.isEnabled = active
                self.defaults.set(active, forKey: "launch_at_login_enabled")
            }
        }
    }

    public func refreshSystemStatus() async -> Bool {
        while true {
            let (gen, appPath, fn) = (operationGeneration, appPathProvider(), checkStatusFn)
            let active: Bool = await withCheckedContinuation { cont in queue.async { cont.resume(returning: fn(appPath)) } }
            if operationGeneration == gen {
                self.isEnabled = active
                self.defaults.set(active, forKey: "launch_at_login_enabled")
                return active
            }
        }
    }

    /// Queries whether a legacy standalone login item at an exact verified bundle path is registered
    /// in System Events. Returns `nil` when System Events cannot be queried (e.g. Automation denied).
    nonisolated public static func isLegacyLoginItemActive(bundlePath: String) -> Bool? {
        let escaped = bundlePath.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = """
        tell application "System Events"
            return exists (first login item whose path is "\(escaped)")
        end tell
        """
        guard let result = runAppleScript(script)?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return nil
        }
        if result == "true" { return true }
        if result == "false" { return false }
        return nil
    }

    /// Removes a legacy standalone login item matching the exact verified bundle path.
    /// Returns `true` only when System Events confirmed no matching item remains.
    @discardableResult
    nonisolated public static func removeLegacyLoginItem(bundlePath: String) -> Bool {
        let escaped = bundlePath.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = """
        tell application "System Events"
            if exists (first login item whose path is "\(escaped)") then
                delete (every login item whose path is "\(escaped)")
            end if
            return not (exists (first login item whose path is "\(escaped)"))
        end tell
        """
        return runAppleScript(script)?.trimmingCharacters(in: .whitespacesAndNewlines) == "true"
    }

    nonisolated private static var currentAppPath: String {
        let path = Bundle.main.bundleURL.path
        if path.hasSuffix(".app") {
            return path
        }
        return "/Applications/HyperMac.app"
    }

    // MARK: - System Registration (SMAppService + System Events Fallback)

    nonisolated private static func escapeForAppleScript(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    /// Returns paths of System Events login items named `"HyperMac"` (for cleaning up old copies
    /// from build/Downloads whose verified bundle ID is `com.opensource.hypermac`).
    nonisolated private static func hyperMacLoginItemPaths() -> [String] {
        let script = """
        tell application "System Events"
            set outPaths to {}
            repeat with itm in (every login item whose name is "HyperMac")
                set end of outPaths to (path of itm)
            end repeat
            set AppleScript's text item delimiters to linefeed
            return outPaths as text
        end tell
        """
        guard let raw = runAppleScript(script), !raw.isEmpty else { return [] }
        return raw.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    nonisolated private static func removeSystemEventsLoginItem(atExactPath path: String) {
        let escaped = escapeForAppleScript(path)
        let script = """
        tell application "System Events"
            if exists (first login item whose path is "\(escaped)") then
                delete (every login item whose path is "\(escaped)")
            end if
        end tell
        """
        runAppleScript(script)
    }

    nonisolated private static func registerLaunchAtLogin(appPath: String) {
        if #available(macOS 13.0, *) {
            do {
                if SMAppService.mainApp.status != .enabled {
                    try SMAppService.mainApp.register()
                }
            } catch {
                appLog("⚠️ SMAppService register note: \(error.localizedDescription)")
            }
        }

        // Remove duplicate verified com.opensource.hypermac login items at stale paths (e.g. build/ or Downloads/)
        // so two HyperMac copies are never both registered, then ensure exact `appPath` is registered.
        for existingPath in hyperMacLoginItemPaths() where existingPath != appPath {
            if Bundle(path: existingPath)?.bundleIdentifier == "com.opensource.hypermac" {
                removeSystemEventsLoginItem(atExactPath: existingPath)
            }
        }

        let escaped = escapeForAppleScript(appPath)
        let script = """
        tell application "System Events"
            if not (exists (first login item whose path is "\(escaped)")) then
                make login item at end with properties {path:"\(escaped)", hidden:false, name:"HyperMac"}
            end if
        end tell
        """
        runAppleScript(script)
    }

    nonisolated private static func unregisterLaunchAtLogin(appPath: String) {
        if #available(macOS 13.0, *) {
            do {
                if SMAppService.mainApp.status == .enabled {
                    try SMAppService.mainApp.unregister()
                }
            } catch {
                appLog("⚠️ SMAppService unregister note: \(error.localizedDescription)")
            }
        }

        // Remove the exact current `appPath` plus any older verified `com.opensource.hypermac` login item
        // from another path (without ever deleting an unrelated app named HyperMac).
        removeSystemEventsLoginItem(atExactPath: appPath)
        for existingPath in hyperMacLoginItemPaths() where existingPath != appPath {
            if Bundle(path: existingPath)?.bundleIdentifier == "com.opensource.hypermac" {
                removeSystemEventsLoginItem(atExactPath: existingPath)
            }
        }
    }

    nonisolated private static func isSystemLaunchAtLoginActive(appPath: String) -> Bool {
        if #available(macOS 13.0, *) {
            if SMAppService.mainApp.status == .enabled {
                return true
            }
        }

        let escaped = escapeForAppleScript(appPath)
        let script = """
        tell application "System Events"
            return exists (first login item whose path is "\(escaped)")
        end tell
        """
        let result = runAppleScript(script)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return result == "true"
    }

    @discardableResult
    nonisolated private static func runAppleScript(_ source: String) -> String? {
        var error: NSDictionary?
        if let scriptObject = NSAppleScript(source: source) {
            let output = scriptObject.executeAndReturnError(&error)
            if let err = error {
                appLog("⚠️ AppleScript note: \(err)")
                return nil
            }
            return output.stringValue
        }
        return nil
    }
}


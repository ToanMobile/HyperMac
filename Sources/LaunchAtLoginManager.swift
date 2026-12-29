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
    private let unregisterFn: @Sendable () -> Void
    private let checkStatusFn: @Sendable (String) -> Bool
    private let appPathProvider: @Sendable () -> String
    private var operationGeneration: UInt64 = 0

    private convenience init() {
        self.init(
            defaults: .standard,
            registerFn: { Self.registerLaunchAtLogin(appPath: $0) },
            unregisterFn: { Self.unregisterLaunchAtLogin() },
            checkStatusFn: { Self.isSystemLaunchAtLoginActive(appPath: $0) },
            appPathProvider: { Self.currentAppPath },
            autoCheckOnInit: true
        )
    }

    internal init(
        defaults: UserDefaults,
        registerFn: @escaping @Sendable (String) -> Void,
        unregisterFn: @escaping @Sendable () -> Void,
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
                unregisterFn()
            }

            let actualStatus = checkStatusFn(appPath)
            DispatchQueue.main.async {
                guard let self else {
                    completion?(actualStatus)
                    return
                }
                if self.operationGeneration == gen {
                    self.isEnabled = actualStatus
                    self.defaults.set(actualStatus, forKey: "launch_at_login_enabled")
                }
                completion?(actualStatus)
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

        // Always ensure presence in System Events login items for complete launch reliability
        let script = """
        tell application "System Events"
            if not (exists (first login item whose name is "HyperMac")) then
                make login item at end with properties {path:"\(appPath)", hidden:false, name:"HyperMac"}
            end if
        end tell
        """
        runAppleScript(script)
    }

    nonisolated private static func unregisterLaunchAtLogin() {
        if #available(macOS 13.0, *) {
            do {
                if SMAppService.mainApp.status == .enabled {
                    try SMAppService.mainApp.unregister()
                }
            } catch {
                appLog("⚠️ SMAppService unregister note: \(error.localizedDescription)")
            }
        }

        let script = """
        tell application "System Events"
            delete (every login item whose name is "HyperMac")
        end tell
        """
        runAppleScript(script)
    }

    nonisolated private static func isSystemLaunchAtLoginActive(appPath: String) -> Bool {
        if #available(macOS 13.0, *) {
            if SMAppService.mainApp.status == .enabled {
                return true
            }
        }

        let script = """
        tell application "System Events"
            return exists (first login item whose name is "HyperMac")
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


import Foundation
import IOKit
import IOKit.pwr_mgt
import AppKit
import Combine

public enum CaffeinateDuration: Int, CaseIterable, Identifiable {
    case indefinite = 0
    case min15 = 900
    case min30 = 1800
    case hour1 = 3600
    case hour2 = 7200

    public var id: Int { self.rawValue }

    public var title: String {
        switch self {
        case .indefinite: return tr("Vô hạn", "Infinite")
        case .min15: return "15m"
        case .min30: return "30m"
        case .hour1: return "1h"
        case .hour2: return "2h"
        }
    }
}

// MARK: - Caffeinate Manager (Native Apple IOKit Keep-Awake)

@MainActor
public class CaffeinateManager: ObservableObject {
    public static let shared = CaffeinateManager()
    public static let enabledKey = "caffeinate_enabled"

    @Published public var isActive: Bool = false
    @Published public var selectedDuration: CaffeinateDuration = .indefinite
    @Published public var remainingSeconds: Int = 0
    @Published public var remainingFormatted: String = ""

    private let defaults: UserDefaults
    private let createAssertion: () -> IOPMAssertionID?
    private let releaseAssertion: (IOPMAssertionID) -> Bool
    private let onTimerExpired: () -> Void
    private var assertionID: IOPMAssertionID = 0
    private var countdownTimer: Timer?
    private var terminateObserver: NSObjectProtocol?

    public init(
        defaults: UserDefaults = .standard,
        observeAppTermination: Bool = true,
        createAssertion: (() -> IOPMAssertionID?)? = nil,
        releaseAssertion: ((IOPMAssertionID) -> Bool)? = nil,
        onTimerExpired: (() -> Void)? = nil
    ) {
        self.defaults = defaults
        self.onTimerExpired = onTimerExpired ?? {
            let script = "display notification \"Hết thời gian hẹn giờ giữ màn hình. Màn hình đã trở lại chế độ ngủ bình thường của macOS.\" with title \"☕️ Chống sleep màn kết thúc\""
            DispatchQueue.global(qos: .utility).async {
                _ = shell("osascript -e '\(script)'")
            }
        }
        self.createAssertion = createAssertion ?? {
            var id: IOPMAssertionID = 0
            let type = kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString
            let reason = "HyperMac Keep-Awake (Anti-Sleep)" as CFString
            let result = IOPMAssertionCreateWithName(
                type,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                reason,
                &id
            )
            if result == kIOReturnSuccess {
                appLog("☕️ CaffeinateManager: Native IOKit display assertion active (ID: \(id))")
                return id
            }
            appLog("⚠️ CaffeinateManager: Failed to create assertion (Error: \(result))")
            return nil
        }
        self.releaseAssertion = releaseAssertion ?? { id in
            let res = IOPMAssertionRelease(id)
            let ok = (res == kIOReturnSuccess)
            appLog("☕️ CaffeinateManager: Display assertion released (Result: \(ok))")
            return ok
        }

        if observeAppTermination {
            // Register cleanup on app quit so assertion is never leaked without overwriting user preference
            terminateObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.willTerminateNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.stopSync()
                }
            }
        }
    }

    deinit {
        if let observer = terminateObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    public var isPreferredEnabled: Bool {
        if defaults.object(forKey: Self.enabledKey) != nil {
            return defaults.bool(forKey: Self.enabledKey)
        }
        return true
    }

    public func startIfEnabled() {
        guard isPreferredEnabled else { return }
        if !isActive {
            enable(duration: selectedDuration, persistPreference: false)
        }
    }

    public func stopSync() {
        disable(persistPreference: false)
    }

    public func toggle() {
        if isActive {
            disable(persistPreference: true)
        } else {
            enable(duration: selectedDuration, persistPreference: true)
        }
    }

    public func enable(duration: CaffeinateDuration = .indefinite, persistPreference: Bool = true) {
        self.selectedDuration = duration

        if assertionID == 0 {
            guard let newID = createAssertion(), newID != 0 else {
                countdownTimer?.invalidate()
                countdownTimer = nil
                self.isActive = false
                self.remainingSeconds = 0
                self.remainingFormatted = ""
                return
            }
            assertionID = newID
        }

        self.isActive = true
        self.remainingSeconds = duration.rawValue
        updateRemainingFormatted()

        if persistPreference && duration == .indefinite {
            defaults.set(true, forKey: Self.enabledKey)
        }

        countdownTimer?.invalidate()
        countdownTimer = nil
        if duration != .indefinite {
            countdownTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.tick()
                }
            }
        }
    }

    public func disable(persistPreference: Bool = true) {
        countdownTimer?.invalidate()
        countdownTimer = nil

        if assertionID != 0 {
            _ = releaseAssertion(assertionID)
            assertionID = 0
        }

        self.isActive = false
        self.remainingSeconds = 0
        self.remainingFormatted = ""

        if persistPreference {
            defaults.set(false, forKey: Self.enabledKey)
        }
    }

    public func setLicenseLocked(_ locked: Bool) {
        if locked && isActive {
            disable(persistPreference: false)
        }
    }

    public func setDuration(_ duration: CaffeinateDuration) {
        self.selectedDuration = duration
        if isActive {
            enable(duration: duration, persistPreference: true)
        }
    }

    internal func tick() {
        guard isActive, selectedDuration != .indefinite else { return }

        if remainingSeconds > 1 {
            remainingSeconds -= 1
            updateRemainingFormatted()
        } else {
            disable(persistPreference: true)
            onTimerExpired()
        }
    }

    private func updateRemainingFormatted() {
        if selectedDuration == .indefinite {
            remainingFormatted = "∞"
            return
        }
        let hours = remainingSeconds / 3600
        let minutes = (remainingSeconds % 3600) / 60
        let seconds = remainingSeconds % 60
        if hours > 0 {
            remainingFormatted = String(format: "%d:%02d:%02d", hours, minutes, seconds)
        } else {
            remainingFormatted = String(format: "%02d:%02d", minutes, seconds)
        }
    }
}

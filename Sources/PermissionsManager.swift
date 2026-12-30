import Foundation
import AppKit
import AVFoundation
import CoreGraphics
import ApplicationServices
import Combine

// MARK: - Permission Item Model

public struct PermissionDetailItem: Identifiable, Sendable {
    public let id: String
    public let title: String
    public let icon: String
    public let tag: String
    public let isRequired: Bool
    public let isGranted: Bool
    public let reason: String
    public let settingsURLString: String
}

// MARK: - Permissions Manager (Centralized TCC & System Permissions Hub)

@MainActor
public class PermissionsManager: ObservableObject {
    public static let shared = PermissionsManager()

    @Published public var hasAccessibility: Bool = false
    @Published public var hasScreenCapture: Bool = false
    @Published public var hasSMCHelper: Bool = false
    @Published public var hasCamera: Bool = false
    @Published public private(set) var needsCamera: Bool = false

    @Published public var isExpanded: Bool = false
    @Published public var isProbing: Bool = false

    private var pollTimer: Timer?
    private var isFirstCheck = true
    private var isPopoverVisible = false
    private var activeObserver: NSObjectProtocol?

    /// Testable providers for camera hardware & authorization checks.
    public var cameraHardwareProvider: () -> Bool = {
        AVCaptureDevice.default(for: .video) != nil
    }
    public var cameraAuthorizedProvider: () -> Bool = {
        AVCaptureDevice.authorizationStatus(for: .video) == .authorized
    }
    public var presenceLockEnabledProvider: @MainActor () -> Bool = {
        PresenceLockManager.shared.isFeatureEnabled
    }

    /// Chỉ yêu cầu SMC Helper khi phần cứng thực sự hỗ trợ khóa sạc pin hoặc có quạt điều khiển được.
    public var needsSMCHelper: Bool {
        (BatteryManager.shared.hasBattery && BatteryManager.shared.chargeLimitSupported) || FanManager.shared.fanCount > 0
    }

    public var allGranted: Bool {
        hasAccessibility && hasScreenCapture && (!needsSMCHelper || hasSMCHelper) && (!needsCamera || hasCamera)
    }

    public var requiredGranted: Bool {
        hasAccessibility
    }

    public var missingCount: Int {
        var count = 0
        if !hasAccessibility { count += 1 }
        if !hasScreenCapture { count += 1 }
        if needsSMCHelper && !hasSMCHelper { count += 1 }
        if needsCamera && !hasCamera { count += 1 }
        return count
    }

    private init() {
        refreshStatus()
        // Auto-expand if accessibility is missing so new users see it immediately
        if !hasAccessibility {
            self.isExpanded = true
        }

        // Chỉ kiểm tra khi người dùng vừa quay lại app từ System Settings hoặc mở popover (0 wakeup khi chạy nền).
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshStatus()
            }
        }
    }

    deinit {
        pollTimer?.invalidate()
        if let observer = activeObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    public func setPopoverVisible(_ visible: Bool) {
        isPopoverVisible = visible
        if visible {
            refreshStatus()
            if pollTimer == nil {
                let t = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.refreshStatus()
                    }
                }
                t.tolerance = 0.4
                RunLoop.main.add(t, forMode: .common)
                pollTimer = t
            }
        } else {
            pollTimer?.invalidate()
            pollTimer = nil
        }
    }

    // MARK: - Live Permission Checks

    public func refreshStatus() {
        // 1. Accessibility (Trợ năng)
        let axTrusted = AXIsProcessTrusted()
        if self.hasAccessibility != axTrusted {
            self.hasAccessibility = axTrusted
        }

        // 2. Screen Capture (Ghi màn hình)
        let screenTrusted = CGPreflightScreenCaptureAccess()
        if self.hasScreenCapture != screenTrusted {
            self.hasScreenCapture = screenTrusted
        }

        // 3. SMC Helper (Khóa sạc 80% & Điều khiển quạt — dùng chuẩn v7 khi máy có quạt #726, #748)
        let hasFans = FanManager.shared.fanCount > 0
        let smcInstalled = hasFans
            ? (BatteryManager.shared.helperVersion >= PrivilegedHelper.requiredFanVersion && FanManager.shared.isHelperReady)
            : BatteryManager.shared.isHelperInstalled
        if self.hasSMCHelper != smcInstalled {
            self.hasSMCHelper = smcInstalled
        }

        // 4. Camera (Tự khóa màn hình theo Camera — chỉ yêu cầu khi tính năng bật và máy có camera)
        let cameraNeeded = presenceLockEnabledProvider() && cameraHardwareProvider()
        if self.needsCamera != cameraNeeded {
            self.needsCamera = cameraNeeded
        }
        let cameraGranted = cameraAuthorizedProvider()
        if self.hasCamera != cameraGranted {
            self.hasCamera = cameraGranted
        }

        // Auto-collapse when user has granted all required permissions for the first time
        if isFirstCheck {
            isFirstCheck = false
            if requiredGranted {
                self.isExpanded = false
            }
        }
    }

    // MARK: - Deep Probe (Kiểm tra thật sự toàn bộ quyền)

    public func runDeepProbe() {
        guard !isProbing else { return }
        self.isProbing = true
        BatteryManager.shared.checkHelperStatus { [weak self] _ in
            FanManager.shared.checkHelper { [weak self] in
                self?.refreshStatus()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    self?.isProbing = false
                }
            }
        }
    }

    // MARK: - Actions

    public func openAccessibilitySettings() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    public func openScreenCaptureSettings() {
        CGRequestScreenCaptureAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    public func installSMCHelper() {
        BatteryManager.shared.installHelper(enableBatteryProtection: false) { [weak self] _ in
            FanManager.shared.checkHelper { [weak self] in
                self?.refreshStatus()
            }
        }
    }

    public func openCameraSettings() {
        let authStatus = AVCaptureDevice.authorizationStatus(for: .video)
        if authStatus == .notDetermined {
            AVCaptureDevice.requestAccess(for: .video) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refreshStatus()
                    PresenceLockManager.shared.setPopoverVisible(true)
                }
            }
            return
        }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
            NSWorkspace.shared.open(url)
        }
    }


}


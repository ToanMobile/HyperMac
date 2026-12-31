// SPDX-License-Identifier: GPL-3.0-only
// HyperMac — Copyright (C) 2026 Nguyễn Khắc Đại
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation, version 3 of the License.
// See the LICENSE file in the repository root for the full text.

import SwiftUI
import AppKit
import Darwin

private func displayReconfigCallback(
    display: CGDirectDisplayID,
    flags: CGDisplayChangeSummaryFlags,
    userInfo: UnsafeMutableRawPointer?
) {
    DispatchQueue.main.async {
        MainActor.assumeIsolated {
            DisplayManager.shared.refreshDisplays()
        }
    }
}

// MARK: - App Delegate

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var statusItem: NSStatusItem!
    var mainMenuBarButton: NSStatusBarButton? { statusItem?.button }
    private var popover: NSPopover!
    private var previewWindow: NSWindow?
    private var sigtermSource: DispatchSourceSignal?

    private func installGracefulSIGTERMHandler() {
        guard sigtermSource == nil else { return }
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler {
            appLog("🛑 Received SIGTERM — terminating gracefully via NSApp.terminate...")
            NSApp.terminate(nil)
        }
        source.resume()
        sigtermSource = source
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Menu bar only app (no Dock icon)
        NSApp.setActivationPolicy(.accessory)
        installGracefulSIGTERMHandler()

        #if DEBUG
        // UI preview window (chỉ tồn tại trong bản DEBUG, tuyệt đối không biên dịch vào bản Release)
        if ProcessInfo.processInfo.environment["HYPERMAC_PREVIEW"] == "1" {
            showPreviewWindow()
            return
        }
        #endif

        // Initialize Popover
        let pop = NSPopover()
        pop.contentSize = NSSize(width: 380, height: 570)
        pop.behavior = .transient
        pop.delegate = self
        pop.contentViewController = NSHostingController(
            rootView: MainView(displayManager: DisplayManager.shared)
                .background(Color(nsColor: .windowBackgroundColor))
        )
        self.popover = pop

        // Initialize Status Item
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "command.circle.fill", accessibilityDescription: "HyperMac")
            button.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            button.action = #selector(togglePopover)
            button.target = self
        }

        // Menu Bar Live Telemetry (Nhiệt độ + % CPU / RAM / GPU + Bộ gõ V/E)
        ThermalManager.shared.onMenuBarUpdate = { [weak self] _ in
            self?.refreshMenuBarStatusItem()
        }
        SystemMonitorManager.shared.onStatsUpdate = { [weak self] in
            self?.refreshMenuBarStatusItem()
        }
        VietnameseTelexManager.shared.onMenuBarUpdate = { [weak self] in
            self?.refreshMenuBarStatusItem()
        }
        KeyInterceptor.shared.onTapStateChange = {
            VietnameseTelexManager.shared.refreshStatus()
        }
        refreshMenuBarStatusItem()

        // Tự khôi phục quyền Accessibility nếu vừa update làm mất quyền
        AccessibilityRecovery.handleLaunch()

        // Start Global Key Interceptor (F1/F2, AltTab, Snapping, Clipboard, Vietnamese Telex)
        KeyInterceptor.shared.start()

        // Start Vietnamese Telex IME, PresenceLock Camera Auto-Lock & Caffeinate (default ON)
        VietnameseTelexManager.shared.start()
        PresenceLockManager.shared.startIfEnabled()
        CaffeinateManager.shared.startIfEnabled()

        // Eagerly initialize Managers
        _ = ClipboardManager.shared
        _ = FinderCutPasteManager.shared
        _ = SystemCleanerManager.shared
        _ = PermissionsManager.shared
        _ = FanManager.shared
        _ = SystemMonitorManager.shared
        _ = ScreenshotManager.shared
        _ = MenuBarHiderManager.shared
        // Register for display reconfiguration
        CGDisplayRegisterReconfigurationCallback(displayReconfigCallback, nil)

        // Hook kiểm thử: giả lập popover mở/đóng mà không cần bấm menu bar.
        let env = ProcessInfo.processInfo.environment
        if env["HYPERMAC_DISKSPEED_AUTOSTART"] == "1" {
            DiskSpeedManager.shared.setPopoverVisible(true)
            if let seconds = Double(env["HYPERMAC_DISKSPEED_AUTOCLOSE"] ?? ""), seconds > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
                    DiskSpeedManager.shared.setPopoverVisible(false)
                }
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        CaffeinateManager.shared.stopSync()
        PresenceLockManager.shared.stopSync()
        VietnameseTelexManager.shared.stop()
        AppAudioMixerManager.shared.teardownAllTapsSync()
        ClipboardManager.shared.flushPendingWritesSync()
        MenuBarHiderManager.shared.closeDrawer()
        VirtualDisplayManager.shared.destroyVirtualDisplay()
        FanManager.shared.restoreSystemSync()
        // Phục hồi đồng bộ công tắc sạc SMC khi thoát app (nhả CHTE/CH0B nhưng giữ trần CHLT nếu đang bật bảo vệ)
        BatteryManager.shared.restoreOnTerminateSync()
        // Chỉ trả bảng gamma màn ngoài về ColorSync nếu HyperMac thực sự đã điều chỉnh gamma trước đó
        DisplayManager.shared.restoreHardwareGammaIfNeeded()
    }

    /// Cửa sổ xem trước UI khi đặt `HYPERMAC_PREVIEW=1` (dùng để chụp/kiểm tra layout).
    /// `HYPERMAC_PREVIEW_TAB=0|1|2` chọn tab, mặc định 1 (Pin & Phần cứng).
    /// `HYPERMAC_PREVIEW_OUT=/path.png` render thẳng ra PNG (không cần quyền chụp màn hình).
    private func showPreviewWindow() {
        let tab = Int(ProcessInfo.processInfo.environment["HYPERMAC_PREVIEW_TAB"] ?? "") ?? 1
        DisplayManager.shared.selectedMainTab = tab

        if let langStr = ProcessInfo.processInfo.environment["HYPERMAC_PREVIEW_LANG"] {
            LanguageManager.shared.currentLanguage = (langStr.lowercased() == "en") ? .en : .vi
        }

        if let subTabStr = ProcessInfo.processInfo.environment["HYPERMAC_PREVIEW_SUBTAB"], let subTab = Int(subTabStr) {
            SystemCleanerManager.shared.selectedSection = subTab
            if subTab == 0 {
                SystemCleanerManager.shared.scanJunk()
            } else if subTab == 1 {
                SystemCleanerManager.shared.scanInstalledApps()
                if ProcessInfo.processInfo.environment["HYPERMAC_PREVIEW_INSPECT_APP"] == "1" {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.6))
                    if let app = SystemCleanerManager.shared.installedApps.first(where: { $0.bundleID == "com.google.Chrome" }) ?? SystemCleanerManager.shared.installedApps.first {
                        SystemCleanerManager.shared.inspectAppLeftovers(for: app)
                    }
                }
            } else if subTab == 2 {
                SystemCleanerManager.shared.scanLargeFiles()
            }
        } else {
            SystemCleanerManager.shared.scanJunk()
        }

        if ProcessInfo.processInfo.environment["HYPERMAC_PREVIEW_EXPAND_PERMS"] == "1" {
            PermissionsManager.shared.isExpanded = true
        }

        if ProcessInfo.processInfo.environment["HYPERMAC_PREVIEW_THERMAL"] == "1" {
            _ = FanManager.shared
            _ = SystemMonitorManager.shared
            ThermalManager.shared.selectedSection = 1
        }

        let waitSec = Double(ProcessInfo.processInfo.environment["HYPERMAC_PREVIEW_WAIT"] ?? "") ?? 0.25

        let previewCard = ProcessInfo.processInfo.environment["HYPERMAC_PREVIEW_CARD"]
        if previewCard == "telex" {
            VietnameseTelexManager.shared.isExpanded = true
        } else if previewCard == "presence" {
            PresenceLockManager.shared.isExpanded = true
        }

        let previewHeight: CGFloat = (previewCard == "telex" || previewCard == "presence") ? 640 : 570
        let rootView: AnyView
        if previewCard == "telex" {
            rootView = AnyView(
                VietnameseTelexCardView()
                    .padding(12)
                    .frame(width: 380, alignment: .top)
                    .background(Color(nsColor: .windowBackgroundColor))
            )
        } else if previewCard == "presence" {
            rootView = AnyView(
                PresenceLockCardView()
                    .padding(12)
                    .frame(width: 380, alignment: .top)
                    .background(Color(nsColor: .windowBackgroundColor))
            )
        } else {
            rootView = AnyView(
                MainView(displayManager: DisplayManager.shared)
                    .frame(width: 380, height: 570)
            )
        }

        if let out = ProcessInfo.processInfo.environment["HYPERMAC_PREVIEW_OUT"], !out.isEmpty {
            let hosting = NSHostingView(rootView: rootView)
            let targetHeight: CGFloat = (previewCard == "telex" || previewCard == "presence")
                ? max(320, hosting.fittingSize.height)
                : 600
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 380, height: targetHeight),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            hosting.frame = NSRect(x: 0, y: 0, width: 380, height: targetHeight)
            window.contentView = hosting
            window.layoutIfNeeded()

            RunLoop.main.run(until: Date().addingTimeInterval(waitSec))

            guard let bitmap = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
                fputs("❌ Failed to allocate preview bitmap.\n", stderr)
                exit(1)
            }
            hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
            guard let png = bitmap.representation(using: .png, properties: [:]) else {
                fputs("❌ Failed to encode preview PNG.\n", stderr)
                exit(1)
            }
            do {
                try png.write(to: URL(fileURLWithPath: out))
            } catch {
                fputs("❌ Failed to write preview PNG to \(out): \(error.localizedDescription)\n", stderr)
                exit(1)
            }
            NSApp.terminate(nil)
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: previewHeight),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "HyperMac UI Preview"
        window.contentView = NSHostingView(rootView: rootView)
        window.center()
        window.makeKeyAndOrderFront(nil)
        previewWindow = window
        NSApp.activate(ignoringOtherApps: true)
    }

    private var lastMenuBarLayoutSignature: String = ""

    private func refreshMenuBarStatusItem() {
        guard let button = statusItem?.button else { return }
        var parts: [String] = []
        var templateParts: [String] = []

        if let telexBadge = VietnameseTelexManager.shared.menuBarBadge {
            parts.append(telexBadge)
            templateParts.append("V")
        }
        if let tempText = ThermalManager.shared.menuBarDisplayText {
            parts.append(tempText)
            templateParts.append("99°C")
        }
        if let statsText = SystemMonitorManager.shared.formattedMenuBarSummary() {
            parts.append(statsText)
            if SystemMonitorManager.shared.showCPURAMMenuBar {
                templateParts.append("CPU 99% · RAM 99%")
            }
            if SystemMonitorManager.shared.showGPUMenuBar && SystemMonitorManager.shared.hasGPU {
                templateParts.append("GPU 99%")
            }
        }
        if parts.isEmpty {
            button.title = ""
            button.imagePosition = .imageOnly
            if lastMenuBarLayoutSignature != "icon-only" {
                statusItem.length = NSStatusItem.variableLength
                lastMenuBarLayoutSignature = "icon-only"
            }
        } else {
            let title = " " + parts.joined(separator: " · ")
            let signature = templateParts.joined(separator: "|")
            if lastMenuBarLayoutSignature != signature {
                let font = button.font ?? NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
                let template = " " + templateParts.joined(separator: " · ")
                let textWidth = (template as NSString).size(withAttributes: [.font: font]).width
                // Fixed width accommodates icon + padding + 1-digit headroom (e.g., 100%) so icons never jitter.
                statusItem.length = ceil(textWidth) + 34
                button.alignment = .left
                lastMenuBarLayoutSignature = signature
            }
            button.title = title
            button.imagePosition = .imageLeading
        }
    }

    @objc func togglePopover() {
        guard let button = statusItem.button else { return }

        if popover.isShown {
            popover.performClose(nil)
        } else {
            // Update displays before showing
            DisplayManager.shared.refreshDisplays()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    // Điều phối toàn bộ manager nhạy năng lượng theo vòng đời mở/đóng popover.
    func popoverDidShow(_ notification: Notification) {
        DiskSpeedManager.shared.setPopoverVisible(true)
        BatteryManager.shared.setPopoverVisible(true)
        PermissionsManager.shared.setPopoverVisible(true)
        ThermalManager.shared.setPopoverVisible(true)
        FanManager.shared.setPopoverVisible(true)
        AppAudioMixerManager.shared.setPopoverVisible(true)
        VietnameseTelexManager.shared.setPopoverVisible(true)
        PresenceLockManager.shared.setPopoverVisible(true)
        DisplayManager.shared.checkAccessibility()
    }

    func popoverDidClose(_ notification: Notification) {
        DiskSpeedManager.shared.setPopoverVisible(false)
        BatteryManager.shared.setPopoverVisible(false)
        PermissionsManager.shared.setPopoverVisible(false)
        ThermalManager.shared.setPopoverVisible(false)
        FanManager.shared.setPopoverVisible(false)
        AppAudioMixerManager.shared.setPopoverVisible(false)
        VietnameseTelexManager.shared.setPopoverVisible(false)
        PresenceLockManager.shared.setPopoverVisible(false)
    }
}

// MARK: - App Main

@main
@MainActor
enum HyperMacMain {
    static let delegate = AppDelegate()

    static func main() {
        let app = NSApplication.shared
        app.delegate = delegate
        app.run()
    }
}

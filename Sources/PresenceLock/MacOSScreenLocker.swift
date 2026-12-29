import ApplicationServices
import Carbon.HIToolbox
import Darwin
import Foundation

public struct MacOSScreenLocker: ScreenLocking {
    private static let loginFrameworkPath = "/System/Library/PrivateFrameworks/login.framework/Versions/Current/login"
    private static let lockSymbolName = "SACLockScreenImmediate"
    private typealias LockScreenFn = @convention(c) () -> Int32

    public let isDryRun: Bool = false

    public init() {}

    public func canResolvePrivateLockSymbol() -> Bool {
        guard let handle = dlopen(Self.loginFrameworkPath, RTLD_LAZY) else {
            return false
        }
        defer { dlclose(handle) }
        return dlsym(handle, Self.lockSymbolName) != nil
    }

    public func lockScreen() -> ScreenLockResult {
        if lockViaPrivateLoginFramework() {
            return .locked
        }
        return lockViaCommandControlQShortcut()
    }

    private func lockViaPrivateLoginFramework() -> Bool {
        guard let handle = dlopen(Self.loginFrameworkPath, RTLD_LAZY) else {
            return false
        }
        defer { dlclose(handle) }

        guard let symbol = dlsym(handle, Self.lockSymbolName) else {
            return false
        }

        let lockFn = unsafeBitCast(symbol, to: LockScreenFn.self)
        return lockFn() == 0
    }

    private func lockViaCommandControlQShortcut() -> ScreenLockResult {
        guard AXIsProcessTrusted() else {
            return .failed("Không gọi được khóa hệ thống và app chưa có quyền Trợ năng (Accessibility) để gửi Cmd+Ctrl+Q.")
        }

        let keyCode = Self.virtualKeyCodeForLowercaseQ()
        guard let source = CGEventSource(stateID: .hidSystemState),
              let events = Self.createFallbackLockEvents(source: source, keyCode: keyCode) else {
            return .failed("Không tạo được sự kiện phím Command+Control+Q.")
        }

        events.keyDown.post(tap: .cghidEventTap)
        events.keyUp.post(tap: .cghidEventTap)
        return .locked
    }

    internal static func createFallbackLockEvents(
        source: CGEventSource?,
        keyCode: CGKeyCode
    ) -> (keyDown: CGEvent, keyUp: CGEvent)? {
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            return nil
        }

        let flags: CGEventFlags = [.maskCommand, .maskControl]
        keyDown.flags = flags
        keyUp.flags = flags
        // Tag with HyperMac's synthetic marker so KeyInterceptor (Screenshot overlay,
        // ShortcutRecorder, etc.) never swallows or records PresenceLock's own lock shortcut.
        keyDown.setIntegerValueField(.eventSourceUserData, value: kHyperMacSyntheticEventMarker)
        keyUp.setIntegerValueField(.eventSourceUserData, value: kHyperMacSyntheticEventMarker)
        return (keyDown, keyUp)
    }

    public static func virtualKeyCodeForLowercaseQ() -> CGKeyCode {
        guard Thread.isMainThread else {
            return CGKeyCode(kVK_ANSI_Q)
        }

        let sources: [TISInputSource?] = [
            TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
            TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
        ]

        for source in sources {
            guard let source,
                  let rawLayoutData = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
                continue
            }
            let layoutData = Unmanaged<CFData>.fromOpaque(rawLayoutData).takeUnretainedValue() as Data
            if let keyCode = virtualKeyCodeForCommandQ(in: layoutData) {
                return keyCode
            }
        }

        return CGKeyCode(kVK_ANSI_Q)
    }

    internal static func virtualKeyCodeForCommandQ(in layoutData: Data) -> CGKeyCode? {
        layoutData.withUnsafeBytes { rawBuffer -> CGKeyCode? in
            guard let layoutPtr = rawBuffer.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else {
                return nil
            }

            let keyboardType = UInt32(LMGetKbdType())
            let commandModifierState = UInt32(cmdKey >> 8)
            for code in UInt16(0)..<UInt16(128) {
                var deadKeyState: UInt32 = 0
                var chars = [UniChar](repeating: 0, count: 4)
                var actualLength: Int = 0
                let status = UCKeyTranslate(
                    layoutPtr,
                    code,
                    UInt16(kUCKeyActionDown),
                    commandModifierState,
                    keyboardType,
                    OptionBits(kUCKeyTranslateNoDeadKeysBit),
                    &deadKeyState,
                    chars.count,
                    &actualLength,
                    &chars
                )
                if status == noErr, actualLength == 1, (chars[0] == 0x0071 || chars[0] == 0x0051) {
                    return CGKeyCode(code)
                }
            }
            return nil
        }
    }
}

public final class DryRunScreenLocker: ScreenLocking, @unchecked Sendable {
    public let isDryRun: Bool = true
    private let lock = NSLock()
    private var triggerCount: Int = 0
    private let onLock: (@Sendable () -> Void)?

    public init(onLock: (@Sendable () -> Void)? = nil) {
        self.onLock = onLock
    }

    public var lockTriggerCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return triggerCount
    }

    public func lockScreen() -> ScreenLockResult {
        lock.lock()
        triggerCount += 1
        lock.unlock()
        onLock?()
        return .locked
    }
}

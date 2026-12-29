// SPDX-License-Identifier: GPL-3.0-only
// HyperMac — Vietnamese Telex Manager & CGEventTap Bridge
// (Injection & Spotlight AX replacement adapted from ninhhaidang/dkey, MIT License).

import AppKit
import ApplicationServices
import Carbon
import Combine
import CoreGraphics
import Foundation

// MARK: - Config Storage

public protocol VietnameseTelexConfigStoring: Sendable {
    func loadConfig() -> VietnameseTelexConfig
    func saveConfig(_ config: VietnameseTelexConfig)
}

public final class UserDefaultsVietnameseTelexConfigStore: VietnameseTelexConfigStoring, @unchecked Sendable {
    private let suiteName: String?
    private let prefix: String

    public init(suiteName: String? = nil, prefix: String = "hypermac_telex_") {
        self.suiteName = suiteName
        self.prefix = prefix
    }

    private func defaults() -> UserDefaults? {
        guard let suiteName else { return .standard }
        guard !suiteName.isEmpty else { return nil }
        return UserDefaults(suiteName: suiteName)
    }

    private func boolValue(_ d: UserDefaults, _ suffix: String, default fallback: Bool) -> Bool {
        let key = prefix + suffix
        guard d.object(forKey: key) != nil else { return fallback }
        return d.bool(forKey: key)
    }

    public func loadConfig() -> VietnameseTelexConfig {
        guard let d = defaults() else { return .default }
        let rawMethod = d.string(forKey: prefix + "inputMethod") ?? ""
        let method = VietnameseInputMethod(rawValue: rawMethod) ?? .telex
        return VietnameseTelexConfig(
            isFeatureEnabled: boolValue(d, "featureEnabled", default: true),
            isVietnameseEnabled: boolValue(d, "vietnameseEnabled", default: true),
            inputMethod: method,
            modernTone: boolValue(d, "modernTone", default: true),
            freeMarking: boolValue(d, "freeMarking", default: true),
            smartEnglishRestore: boolValue(d, "smartEnglishRestore", default: true),
            quickTelex: boolValue(d, "quickTelex", default: false),
            bracketVowels: boolValue(d, "bracketVowels", default: false),
            fixAutocomplete: boolValue(d, "fixAutocomplete", default: true),
            toggleHotkeyEnabled: boolValue(d, "toggleHotkeyEnabled", default: true)
        )
    }

    public func saveConfig(_ config: VietnameseTelexConfig) {
        guard let d = defaults() else { return }
        d.set(config.isFeatureEnabled, forKey: prefix + "featureEnabled")
        d.set(config.isVietnameseEnabled, forKey: prefix + "vietnameseEnabled")
        d.set(config.inputMethod.rawValue, forKey: prefix + "inputMethod")
        d.set(config.modernTone, forKey: prefix + "modernTone")
        d.set(config.freeMarking, forKey: prefix + "freeMarking")
        d.set(config.smartEnglishRestore, forKey: prefix + "smartEnglishRestore")
        d.set(config.quickTelex, forKey: prefix + "quickTelex")
        d.set(config.bracketVowels, forKey: prefix + "bracketVowels")
        d.set(config.fixAutocomplete, forKey: prefix + "fixAutocomplete")
        d.set(config.toggleHotkeyEnabled, forKey: prefix + "toggleHotkeyEnabled")
    }
}

// MARK: - Status

public enum VietnameseTelexStatus: Equatable, Sendable {
    case disabled
    case needsAccessibility
    case conflictingInputSource(name: String)
    case conflictingExternalApp(name: String)
    case secureInputBlocked(appName: String)
    case activeVietnamese
    case activeEnglish
}

// MARK: - Focus Identity & Target Snapshot

public enum FocusedElementIdentity: Equatable, @unchecked Sendable {
    case ax(AXUIElement)
    case appWindowResponder(ObjectIdentifier)
    case testToken(UInt)

    public static func == (lhs: FocusedElementIdentity, rhs: FocusedElementIdentity) -> Bool {
        switch (lhs, rhs) {
        case (.ax(let a), .ax(let b)):
            return CFEqual(a, b)
        case (.appWindowResponder(let a), .appWindowResponder(let b)):
            return a == b
        case (.testToken(let a), .testToken(let b)):
            return a == b
        default:
            return false
        }
    }
}

public struct FocusedTargetSnapshot: @unchecked Sendable {
    public let identity: FocusedElementIdentity?
    public let bundleID: String
    public let spotlightPID: pid_t?
    public let isHyperMacKeyWindow: Bool
    public let webAreaURL: URL?
    public let webAreaTraversalComplete: Bool

    public init(
        identity: FocusedElementIdentity?,
        bundleID: String,
        spotlightPID: pid_t? = nil,
        isHyperMacKeyWindow: Bool = false,
        webAreaURL: URL? = nil,
        webAreaTraversalComplete: Bool = true
    ) {
        self.identity = identity
        self.bundleID = bundleID
        self.spotlightPID = spotlightPID
        self.isHyperMacKeyWindow = isHyperMacKeyWindow
        self.webAreaURL = webAreaURL
        self.webAreaTraversalComplete = webAreaTraversalComplete
    }
}

// MARK: - CGEventTap Bridge (Runs synchronously inside KeyInterceptor's session tap)

public final class VietnameseTelexTapBridge: @unchecked Sendable {
    public static let shared = VietnameseTelexTapBridge()

    /// Unique userData marker tagged on every CGEvent emitted by our Telex injector.
    public static let syntheticEventMarker: Int64 = 0x504C564E // "PLVN"

    private static let targetCacheTTL: TimeInterval = 0.75
    private static let maxWebAreaParentHops: Int = 64

    private let lock = NSLock()
    private var session = VietnameseTelexSession()
    private var modifierDetector = ModifierTapDetector()
    private var frontmostBundleID: String = ""
    private var hasInputSourceConflict: Bool = false
    private var hasExternalAppConflict: Bool = false
    private var isSecureInputBlocked: Bool = false
    private var activeFocusIdentity: FocusedElementIdentity? = nil
    private var cachedTarget: (snapshot: FocusedTargetSnapshot, timestamp: TimeInterval)? = nil
    private var lastReportedActivity: Bool = false
    private var _lastActivityTimestamp: TimeInterval = 0
    private var onToggleVietnamese: (@Sendable () -> Void)?
    private var onSecureInputCleared: (@Sendable () -> Void)?
    private var onActivityStateChanged: (@Sendable () -> Void)?
    internal var focusedTargetResolverOverride: (() -> FocusedTargetSnapshot)? = nil
    internal var textBeforeCaretProviderOverride: ((FocusedElementIdentity?) -> String?)? = nil

    /// Single reused privateState source for the entire lifetime (avoids macOS memory leak).
    private struct UncheckedAXBox: @unchecked Sendable { let el: AXUIElement }
    private var asyncWebWalkInFlightIdentity: FocusedElementIdentity? = nil
    private let eventSource: CGEventSource? = CGEventSource(stateID: .privateState)
    private let axSystemWide: AXUIElement = {
        let el = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(el, 0.05)
        return el
    }()

    public init() {}

    /// True while a word is being composed, a reopen/undo snapshot is pending, or a ⌃⇧ tap is armed.
    public var hasActiveCompositionOrArmedTap: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !session.isEmpty || session.hasPendingReopenOrUndo || modifierDetector.armed
    }

    /// Reference timestamp of the most recent key or modifier activity in the bridge.
    public var lastActivityTimestamp: TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return _lastActivityTimestamp
    }

    /// Derives a collision-free identity for HyperMac's own key window, distinguishing sibling
    /// `NSTextField`s that share AppKit's single per-window `NSTextView` field editor.
    @MainActor
    internal static func responderIdentity(for window: NSWindow) -> FocusedElementIdentity {
        let responder = window.firstResponder
        let owner: AnyObject = ((responder as? NSTextView)?.delegate as AnyObject?)
            ?? responder
            ?? window
        return .appWindowResponder(ObjectIdentifier(owner))
    }

    /// Pure, testable helper for extracting the enclosing `AXWebArea` URL (ignoring descendant
    /// `AXLink` / control `AXURL` attributes and reporting whether traversal completed without error).
    internal static func extractWebAreaURL<Node>(
        startingAt start: Node,
        maxHops: Int = 64,
        deadline: CFAbsoluteTime? = nil,
        roleOf: (Node) -> (role: String?, ok: Bool),
        urlOf: (Node) -> (url: URL?, ok: Bool),
        parentOf: (Node) -> (parent: Node?, ok: Bool)
    ) -> (url: URL?, traversalComplete: Bool) {
        var current = start
        for _ in 0...maxHops {
            if let deadline, CFAbsoluteTimeGetCurrent() >= deadline {
                return (nil, false)
            }
            let roleResult = roleOf(current)
            if !roleResult.ok {
                return (nil, false)
            }
            if roleResult.role == "AXWebArea" {
                if let deadline, CFAbsoluteTimeGetCurrent() >= deadline { return (nil, false) }
                let urlResult = urlOf(current)
                return (urlResult.url, urlResult.ok)
            }
            if roleResult.role == "AXApplication" {
                return (nil, true)
            }
            if let deadline, CFAbsoluteTimeGetCurrent() >= deadline { return (nil, false) }
            let parentResult = parentOf(current)
            if !parentResult.ok {
                return (nil, false)
            }
            guard let parent = parentResult.parent else {
                return (nil, true)
            }
            current = parent
        }
        return (nil, false)
    }

    public func configure(
        config: VietnameseTelexConfig,
        hasInputSourceConflict: Bool,
        hasExternalAppConflict: Bool,
        isSecureInputBlocked: Bool = false,
        frontmostBundleID: String? = nil,
        onToggleVietnamese: (@Sendable () -> Void)? = nil,
        onSecureInputCleared: (@Sendable () -> Void)? = nil,
        onActivityStateChanged: (@Sendable () -> Void)? = nil
    ) {
        var activityHandler: (@Sendable () -> Void)? = nil
        lock.lock()
        let stateChanged = (self.hasInputSourceConflict != hasInputSourceConflict)
            || (self.hasExternalAppConflict != hasExternalAppConflict)
            || (self.isSecureInputBlocked != isSecureInputBlocked)
        session.updateConfig(config)
        self.hasInputSourceConflict = hasInputSourceConflict
        self.hasExternalAppConflict = hasExternalAppConflict
        self.isSecureInputBlocked = isSecureInputBlocked
        if stateChanged {
            session.resetContext()
            modifierDetector.cancel()
            activeFocusIdentity = nil
            if let cached = cachedTarget { cachedTarget = (cached.snapshot, 0) }
        }
        if let frontmostBundleID {
            if self.frontmostBundleID != frontmostBundleID {
                self.frontmostBundleID = frontmostBundleID
                session.resetContext()
                activeFocusIdentity = nil
                cachedTarget = nil
            }
        }
        if let onToggleVietnamese {
            self.onToggleVietnamese = onToggleVietnamese
        }
        if let onSecureInputCleared {
            self.onSecureInputCleared = onSecureInputCleared
        }
        if let onActivityStateChanged {
            self.onActivityStateChanged = onActivityStateChanged
        }
        activityHandler = checkActivityTransitionLocked()
        lock.unlock()
        activityHandler?()
    }

    public func updateFrontmostBundleID(_ bundleID: String) {
        var activityHandler: (@Sendable () -> Void)? = nil
        lock.lock()
        frontmostBundleID = bundleID
        session.resetContext()
        activeFocusIdentity = nil
        cachedTarget = nil
        activityHandler = checkActivityTransitionLocked()
        lock.unlock()
        activityHandler?()
    }

    public func prewarmInBackground() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var copy = VietnameseTelexSession()
            copy.prewarm()
            _ = self
        }
    }

    /// Called immediately after the synthetic-event bypass on any physical keyDown or flagsChanged.
    /// Receiving a real event through the session tap proves macOS Secure Input is no longer active.
    public func notePhysicalEventReceived() {
        var clearedHandler: (@Sendable () -> Void)? = nil
        var activityHandler: (@Sendable () -> Void)? = nil
        lock.lock()
        if isSecureInputBlocked {
            isSecureInputBlocked = false
            session.resetContext()
            modifierDetector.cancel()
            activeFocusIdentity = nil
            if let cached = cachedTarget { cachedTarget = (cached.snapshot, 0) }
            clearedHandler = onSecureInputCleared
            activityHandler = checkActivityTransitionLocked()
        }
        lock.unlock()
        clearedHandler?()
        activityHandler?()
    }

    /// Cancels any armed ⌃⇧ modifier tap without wiping the current word buffer.
    /// Must be called on EVERY non-synthetic keyDown before shortcut/remapper/overlay branches.
    public func cancelModifierTap() {
        var activityHandler: (@Sendable () -> Void)? = nil
        lock.lock()
        modifierDetector.cancel()
        activityHandler = checkActivityTransitionLocked()
        lock.unlock()
        activityHandler?()
    }

    /// Resets the current word composition and cross-word context, expiring (not erasing) the target
    /// cache so the next key re-queries AX while keeping any known Remote Desktop URL sticky on timeout.
    public func clearContext() {
        var activityHandler: (@Sendable () -> Void)? = nil
        lock.lock()
        session.resetContext()
        activeFocusIdentity = nil
        if let cached = cachedTarget {
            cachedTarget = (cached.snapshot, 0)
        }
        activityHandler = checkActivityTransitionLocked()
        lock.unlock()
        activityHandler?()
    }

    /// Called on any mouse button down (left/right/other): moves caret, expires cache & cancels ⌃⇧.
    public func handleMouseDown() {
        var activityHandler: (@Sendable () -> Void)? = nil
        lock.lock()
        modifierDetector.cancel()
        session.resetContext()
        activeFocusIdentity = nil
        if let cached = cachedTarget {
            cachedTarget = (cached.snapshot, 0)
        }
        activityHandler = checkActivityTransitionLocked()
        lock.unlock()
        activityHandler?()
    }

    /// Called on app switch, sleep, lock, tap disable: clears word buffer and re-syncs held modifiers.
    public func forget() {
        let combined = CGEventSource.flagsState(.combinedSessionState)
        let held = combined.rawValue & VietnameseTelexRules.relevantModifierMask
        let capsOn = combined.contains(.maskAlphaShift)
        var activityHandler: (@Sendable () -> Void)? = nil
        lock.lock()
        session.resetContext()
        activeFocusIdentity = nil
        if let cached = cachedTarget { cachedTarget = (cached.snapshot, 0) }
        modifierDetector = ModifierTapDetector(prev: held, armed: false, prevCapsLock: capsOn)
        activityHandler = checkActivityTransitionLocked()
        lock.unlock()
        activityHandler?()
    }

    /// Inspects modifier-only flagsChanged events for the ⌃⇧ toggle hotkey.
    public func handleFlagsChanged(flags: CGEventFlags) {
        let mods = flags.rawValue & VietnameseTelexRules.relevantModifierMask
        let capsOn = flags.contains(.maskAlphaShift)
        var shouldToggle = false
        var toggleHandler: (@Sendable () -> Void)?
        var clearedHandler: (@Sendable () -> Void)?
        var activityHandler: (@Sendable () -> Void)?

        lock.lock()
        if isSecureInputBlocked {
            isSecureInputBlocked = false
            session.resetContext()
            modifierDetector.cancel()
            activeFocusIdentity = nil
            if let cached = cachedTarget { cachedTarget = (cached.snapshot, 0) }
            clearedHandler = onSecureInputCleared
        }
        let activeFeature = session.config.isFeatureEnabled && session.config.toggleHotkeyEnabled
        let target = activeFeature ? VietnameseTelexRules.defaultToggleModifierMask : 0
        if modifierDetector.handleFlags(mods, target: target, capsLockOn: capsOn) {
            if !hasInputSourceConflict && !hasExternalAppConflict {
                shouldToggle = true
                toggleHandler = onToggleVietnamese
                var nextConfig = session.config; nextConfig.isVietnameseEnabled.toggle(); session.updateConfig(nextConfig)
                activeFocusIdentity = nil
                if let cached = cachedTarget { cachedTarget = (cached.snapshot, 0) }
            }
        }
        if modifierDetector.armed {
            let now = Date().timeIntervalSinceReferenceDate
            if now - _lastActivityTimestamp > 4.5 { lastReportedActivity = false }
            _lastActivityTimestamp = now
        }
        activityHandler = checkActivityTransitionLocked()
        lock.unlock()

        clearedHandler?()
        if shouldToggle {
            toggleHandler?()
        }
        activityHandler?()
    }

    /// Pure routing decision helper (unit-testable without CGEventTapProxy).
    public func processKeyEvent(
        keyCode: Int64,
        characters: String,
        flags: CGEventFlags,
        isAutoRepeat: Bool,
        bundleID: String? = nil,
        focusedURL: URL? = nil,
        focusedElementToken: UInt? = nil,
        focusIdentity: FocusedElementIdentity? = nil
    ) -> VietnameseSessionAction {
        let resolvedIdentity: FocusedElementIdentity? = focusIdentity ?? focusedElementToken.map { .testToken($0) }
        var secureClearedHandler: (@Sendable () -> Void)? = nil
        var activityHandler: (@Sendable () -> Void)? = nil

        lock.lock()
        if isSecureInputBlocked {
            isSecureInputBlocked = false
            session.resetContext()
            modifierDetector.cancel()
            activeFocusIdentity = nil
            if let cached = cachedTarget { cachedTarget = (cached.snapshot, 0) }
            secureClearedHandler = onSecureInputCleared
        }

        let activeBundleID = bundleID ?? frontmostBundleID
        if VietnameseTelexRules.isRemoteDesktopClient(activeBundleID, focusedURL: focusedURL) {
            session.resetContext()
            activeFocusIdentity = nil
            activityHandler = checkActivityTransitionLocked()
            lock.unlock()
            secureClearedHandler?()
            activityHandler?()
            return .passThrough
        }
        guard session.config.isFeatureEnabled,
              session.config.isVietnameseEnabled,
              !hasInputSourceConflict,
              !hasExternalAppConflict else {
            activityHandler = checkActivityTransitionLocked()
            lock.unlock()
            secureClearedHandler?()
            activityHandler?()
            return .passThrough
        }

        if VietnameseTelexSession.isAlwaysPassThroughKey(keyCode: keyCode, flags: flags, isAutoRepeat: isAutoRepeat) {
            session.resetContext()
            activeFocusIdentity = nil
            if !flags.intersection([.maskCommand, .maskControl, .maskAlternate]).isEmpty,
               let cached = cachedTarget {
                cachedTarget = (cached.snapshot, 0)
            }
            activityHandler = checkActivityTransitionLocked()
            lock.unlock()
            secureClearedHandler?()
            activityHandler?()
            return .passThrough
        }

        // Strict focus-continuity invariant:
        // - During active composition (`!session.isEmpty`): reset when both identities are non-nil and differ.
        // - For post-boundary Backspace reopen/restore-undo: require BOTH identities to be non-nil and equal,
        //   AND when the field's text before the caret is AX-readable, verify the expected boundary suffix
        //   actually landed in the field (guards maxlength-rejected boundaries without reading every keystroke).
        var elementChangedForBoundary = false
        var expectedSuffixToVerify: String? = nil
        if !session.isEmpty {
            if let prev = activeFocusIdentity, let curr = resolvedIdentity, prev != curr {
                session.resetContext()
                activeFocusIdentity = nil
            }
        } else if keyCode == 51 && session.hasPendingReopenOrUndo {
            if activeFocusIdentity == nil || resolvedIdentity == nil || activeFocusIdentity != resolvedIdentity {
                elementChangedForBoundary = true
            } else {
                expectedSuffixToVerify = session.pendingBackspaceExpectedSuffix
            }
        } else if let prev = activeFocusIdentity, let curr = resolvedIdentity, prev != curr {
            session.resetContext()
            activeFocusIdentity = nil
        }

        if !elementChangedForBoundary, let expectedSuffix = expectedSuffixToVerify {
            // Perform the rare AX value check outside the lock only on this Backspace undo/reopen path.
            let provider = textBeforeCaretProviderOverride
            lock.unlock()
            let beforeCaret: String? = provider != nil
                ? provider?(resolvedIdentity)
                : readTextBeforeCaret(identity: resolvedIdentity)
            lock.lock()
            if let beforeCaret, !beforeCaret.replacingOccurrences(of: "\u{00A0}", with: " ").hasSuffix(expectedSuffix) {
                elementChangedForBoundary = true
            }
        }

        let action = session.handleKeyDown(
            keyCode: keyCode,
            characters: characters,
            flags: flags,
            isAutoRepeat: isAutoRepeat,
            focusedElementChanged: elementChangedForBoundary
        )

        if let curr = resolvedIdentity {
            activeFocusIdentity = curr
        }

        if !session.isEmpty || session.hasPendingReopenOrUndo || modifierDetector.armed {
            let now = Date().timeIntervalSinceReferenceDate
            if now - _lastActivityTimestamp > 4.5 { lastReportedActivity = false }
            _lastActivityTimestamp = now
        }
        activityHandler = checkActivityTransitionLocked()
        lock.unlock()
        secureClearedHandler?()
        activityHandler?()
        return action
    }

    private func hasNonEmptySelection(identity: FocusedElementIdentity?) -> Bool {
        guard case .ax(let focused) = identity else { return false }
        AXUIElementSetMessagingTimeout(focused, 0.03)
        var rangeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(focused, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
              let rangeObj = rangeRef, CFGetTypeID(rangeObj) == AXValueGetTypeID() else { return false }
        var range = CFRange(location: 0, length: 0)
        return AXValueGetValue(rangeObj as! AXValue, .cfRange, &range) && range.length > 0
    }

    private func readTextBeforeCaret(identity: FocusedElementIdentity?) -> String? {
        if case .appWindowResponder = identity {
            guard Thread.isMainThread else { return nil }
            return MainActor.assumeIsolated {
                guard let keyWindow = NSApp.keyWindow,
                      Self.responderIdentity(for: keyWindow) == identity,
                      let textView = keyWindow.firstResponder as? NSTextView else {
                    return nil
                }
                let range = textView.selectedRange()
                guard range.location != NSNotFound else { return nil }
                if range.length != 0 { return "" }
                let nsText = textView.string as NSString
                guard range.location <= nsText.length else { return nil }
                return nsText.substring(to: range.location)
            }
        }
        guard case .ax(let focused) = identity else { return nil }
        AXUIElementSetMessagingTimeout(focused, 0.03)
        // Read selected range FIRST so a non-empty selection cancels Backspace undo/reopen even
        // when the element does not expose `kAXValueAttribute`.
        var rangeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(focused, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
              let rangeObj = rangeRef,
              CFGetTypeID(rangeObj) == AXValueGetTypeID() else {
            return nil
        }
        var range = CFRange(location: 0, length: 0)
        guard AXValueGetValue(rangeObj as! AXValue, .cfRange, &range), range.location >= 0 else {
            return nil
        }
        if range.length != 0 {
            return ""
        }
        var valRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(focused, kAXValueAttribute as CFString, &valRef) == .success,
              let val = valRef as? NSString,
              range.location <= val.length else {
            return nil
        }
        return val.substring(to: range.location)
    }

    /// Entry point invoked from `KeyInterceptor`'s `eventTapCallback`.
    /// Returns `nil` when the event was rewritten/consumed, or `passUnretained(event)` to pass through.
    public func handleKeyDown(
        proxy: CGEventTapProxy,
        event: CGEvent,
        allowEscapePassThroughOnly: Bool = false
    ) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)

        if allowEscapePassThroughOnly && keyCode == 53 {
            clearContext()
            return pass
        }

        let isAutoRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        let flags = event.flags

        // 1. Eligibility gate FIRST — ZERO AX IPC when Vietnamese typing is disabled, in English mode,
        //    yielding to a conflicting IME, or handling shortcuts / autorepeat / navigation keys.
        var clearedHandler: (@Sendable () -> Void)? = nil
        var activityHandler: (@Sendable () -> Void)? = nil
        lock.lock()
        if isSecureInputBlocked {
            isSecureInputBlocked = false
            session.resetContext()
            modifierDetector.cancel()
            activeFocusIdentity = nil
            if let cached = cachedTarget { cachedTarget = (cached.snapshot, 0) }
            clearedHandler = onSecureInputCleared
        }
        let eligible = session.config.isFeatureEnabled
            && session.config.isVietnameseEnabled
            && !hasInputSourceConflict
            && !hasExternalAppConflict
        let alwaysPass = VietnameseTelexSession.isAlwaysPassThroughKey(
            keyCode: keyCode,
            flags: flags,
            isAutoRepeat: isAutoRepeat
        )
        if !eligible {
            activityHandler = checkActivityTransitionLocked()
            lock.unlock()
            clearedHandler?()
            activityHandler?()
            return pass
        }
        if alwaysPass {
            session.resetContext()
            activeFocusIdentity = nil
            if !flags.intersection([.maskCommand, .maskControl, .maskAlternate]).isEmpty,
               let cached = cachedTarget {
                cachedTarget = (cached.snapshot, 0)
            }
            activityHandler = checkActivityTransitionLocked()
            lock.unlock()
            clearedHandler?()
            activityHandler?()
            return pass
        }
        lock.unlock()
        clearedHandler?()

        var buffer = [UniChar](repeating: 0, count: 4)
        var length = 0
        event.keyboardGetUnicodeString(maxStringLength: 4, actualStringLength: &length, unicodeString: &buffer)
        let chars = length > 0 ? String(utf16CodeUnits: buffer, count: length) : ""

        // 2. Resolve focused target (with single-slot CFEqual + TTL cache and sticky Remote Desktop
        //    URL across transient AX timeouts).
        let target = focusedTargetResolverOverride?() ?? resolveFocusedTarget()

        let action = processKeyEvent(
            keyCode: keyCode,
            characters: chars,
            flags: flags,
            isAutoRepeat: isAutoRepeat,
            bundleID: target.bundleID,
            focusedURL: target.webAreaURL,
            focusIdentity: target.identity
        )

        switch action {
        case .passThrough:
            return pass
        case .consume:
            return nil
        case .replace(let backspaces, let insert, let repostOriginalKey):
            if keyCode == 51, backspaces == 1, insert.isEmpty, !repostOriginalKey {
                lock.lock(); let fixAuto = session.config.fixAutocomplete; lock.unlock()
                let strat = fixAuto ? VietnameseTelexRules.autocompleteFix(for: target.bundleID, isHyperMacKeyWindow: target.isHyperMacKeyWindow) : .none
                if strat != .none && hasNonEmptySelection(identity: target.identity) { clearContext() }
                return pass
            }
            emitReplacement(
                proxy: proxy,
                backspaces: backspaces,
                insert: insert,
                originalEvent: repostOriginalKey ? event : nil,
                target: target
            )
            return nil
        }
    }

    private func checkActivityTransitionLocked() -> (@Sendable () -> Void)? {
        let nowActive = !session.isEmpty || session.hasPendingReopenOrUndo || modifierDetector.armed
        guard nowActive != lastReportedActivity else { return nil }
        lastReportedActivity = nowActive
        return onActivityStateChanged
    }

    // MARK: - Target Resolution & CGEvent Emission

    private func resolveFocusedTarget() -> FocusedTargetSnapshot {
        if Thread.isMainThread, let keyWindow = MainActor.assumeIsolated({ NSApp.keyWindow }) {
            let identity = MainActor.assumeIsolated { Self.responderIdentity(for: keyWindow) }
            return FocusedTargetSnapshot(
                identity: identity,
                bundleID: "com.opensource.hypermac",
                spotlightPID: nil,
                isHyperMacKeyWindow: true,
                webAreaURL: nil,
                webAreaTraversalComplete: true
            )
        }

        let now = Date().timeIntervalSinceReferenceDate
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(axSystemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
           let focusedObj = focusedRef,
           CFGetTypeID(focusedObj) == AXUIElementGetTypeID() {
            let focusedEl = focusedObj as! AXUIElement
            let identity = FocusedElementIdentity.ax(focusedEl)

            // Reuse single-slot cache ONLY when CFEqual matches, TTL has not expired, and previous
            // AXWebArea traversal completed without timeout/error.
            lock.lock()
            let cached = cachedTarget
            lock.unlock()
            if let cached,
               cached.snapshot.webAreaTraversalComplete,
               cached.snapshot.identity == identity,
               (now - cached.timestamp) <= Self.targetCacheTTL {
                return cached.snapshot
            }

            AXUIElementSetMessagingTimeout(focusedEl, 0.05)
            var focusedPID: pid_t = 0
            if AXUIElementGetPid(focusedEl, &focusedPID) == .success, focusedPID > 0,
               let app = NSRunningApplication(processIdentifier: focusedPID),
               let bid = app.bundleIdentifier, !bid.isEmpty {
                let lowered = bid.lowercased()
                let spotPID: pid_t? = (lowered == "com.apple.spotlight") ? focusedPID : nil
                let isHyperMac = (lowered == "com.opensource.hypermac")
                let webResult: (url: URL?, traversalComplete: Bool)
                lock.lock()
                let walkPending = (asyncWebWalkInFlightIdentity == identity)
                lock.unlock()
                if isHyperMac || spotPID != nil || VietnameseTelexRules.isRemoteDesktopClient(bid) {
                    webResult = (nil, true)
                } else if walkPending {
                    webResult = (nil, false)
                } else {
                    webResult = extractFocusedWebAreaURL(from: focusedEl, budgetSeconds: 0.035)
                }

                let effectiveURL: URL?
                let cacheComplete: Bool
                if webResult.traversalComplete {
                    effectiveURL = webResult.url
                    cacheComplete = true
                } else if let cached,
                          cached.snapshot.identity == identity || (cached.snapshot.bundleID == bid && VietnameseTelexRules.isRemoteDesktopURL(cached.snapshot.webAreaURL)) {
                    // Transient AX timeout: reuse last known URL for the same element or active
                    // Remote Desktop browser session without dropping normal composition.
                    effectiveURL = cached.snapshot.webAreaURL
                    cacheComplete = false
                } else {
                    effectiveURL = nil
                    cacheComplete = false
                }

                let snapshot = FocusedTargetSnapshot(
                    identity: identity,
                    bundleID: bid,
                    spotlightPID: spotPID,
                    isHyperMacKeyWindow: isHyperMac,
                    webAreaURL: effectiveURL,
                    webAreaTraversalComplete: cacheComplete
                )
                if cacheComplete {
                    lock.lock()
                    cachedTarget = (snapshot, now)
                    lock.unlock()
                } else if !walkPending {
                    lock.lock(); asyncWebWalkInFlightIdentity = identity; lock.unlock()
                    let box = UncheckedAXBox(el: focusedEl)
                    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                        guard let self else { return }
                        let bgRes = self.extractFocusedWebAreaURL(from: box.el, budgetSeconds: 0.5)
                        self.lock.lock()
                        if self.asyncWebWalkInFlightIdentity == identity { self.asyncWebWalkInFlightIdentity = nil }
                        if bgRes.traversalComplete && self.frontmostBundleID == bid {
                            let bgSnap = FocusedTargetSnapshot(identity: identity, bundleID: bid, spotlightPID: spotPID, isHyperMacKeyWindow: isHyperMac, webAreaURL: bgRes.url, webAreaTraversalComplete: true)
                            self.cachedTarget = (bgSnap, CFAbsoluteTimeGetCurrent())
                        }
                        self.lock.unlock()
                    }
                }
                return snapshot
            }
        }

        lock.lock()
        let fallback = frontmostBundleID
        let lastCached = cachedTarget?.snapshot
        lock.unlock()
        // shortcut: Chrome Remote Desktop browser tabs are detected via the enclosing AXWebArea AXURL
        // (up to 64 parent hops) and kept sticky across transient AX failures; dedicated RDP/VM apps
        // and Chrome Remote Desktop PWAs are bypassed unconditionally by bundle ID.
        let stickyRemoteURL: URL? = (lastCached?.bundleID == fallback && VietnameseTelexRules.isRemoteDesktopURL(lastCached?.webAreaURL))
            ? lastCached?.webAreaURL
            : nil
        return FocusedTargetSnapshot(
            identity: nil,
            bundleID: fallback,
            spotlightPID: nil,
            isHyperMacKeyWindow: fallback.lowercased() == "com.opensource.hypermac",
            webAreaURL: stickyRemoteURL,
            webAreaTraversalComplete: false
        )
    }

    /// Walks up at most 32 AX parent hops from the focused element to find an enclosing `AXWebArea`
    /// and reads its `AXURL` ONLY when `kAXRoleAttribute == "AXWebArea"` (never descendant links).
    private func extractFocusedWebAreaURL(from element: AXUIElement, budgetSeconds: TimeInterval = 0.035) -> (url: URL?, traversalComplete: Bool) {
        let deadline = CFAbsoluteTimeGetCurrent() + budgetSeconds
        let remainingTimeout: () -> Float = { Float(max(0.002, min(0.03, deadline - CFAbsoluteTimeGetCurrent()))) }
        return Self.extractWebAreaURL(
            startingAt: element,
            maxHops: Self.maxWebAreaParentHops,
            deadline: deadline,
            roleOf: { node in
                AXUIElementSetMessagingTimeout(node, remainingTimeout())
                var roleRef: CFTypeRef?
                let err = AXUIElementCopyAttributeValue(node, kAXRoleAttribute as CFString, &roleRef)
                if err == .success {
                    return (roleRef as? String, true)
                }
                if err == .attributeUnsupported || err == .noValue {
                    return (nil, true)
                }
                return (nil, false)
            },
            urlOf: { node in
                AXUIElementSetMessagingTimeout(node, remainingTimeout())
                var urlRef: CFTypeRef?
                let err = AXUIElementCopyAttributeValue(node, "AXURL" as CFString, &urlRef)
                if err == .success {
                    if let url = urlRef as? URL { return (url, true) }
                    if let str = urlRef as? String, let parsed = URL(string: str) { return (parsed, true) }
                }
                return (nil, false)
            },
            parentOf: { node in
                AXUIElementSetMessagingTimeout(node, remainingTimeout())
                var parentRef: CFTypeRef?
                let err = AXUIElementCopyAttributeValue(node, kAXParentAttribute as CFString, &parentRef)
                if err == .success, let parentObj = parentRef, CFGetTypeID(parentObj) == AXUIElementGetTypeID() {
                    return ((parentObj as! AXUIElement), true)
                }
                return (nil, false)
            }
        )
    }

    private func emitReplacement(
        proxy: CGEventTapProxy,
        backspaces: Int,
        insert: String,
        originalEvent: CGEvent?,
        target: FocusedTargetSnapshot
    ) {
        lock.lock()
        let fixAuto = session.config.fixAutocomplete
        lock.unlock()
        let strategy: AutocompleteFixStrategy = fixAuto
            ? VietnameseTelexRules.autocompleteFix(
                for: target.bundleID,
                isHyperMacKeyWindow: target.isHyperMacKeyWindow
            )
            : .none

        if strategy == .spotlightAX, backspaces > 0, let spotPID = target.spotlightPID {
            if trySpotlightAXReplace(pid: spotPID, backspaces: backspaces, insert: insert) {
                repostIfNeeded(proxy: proxy, originalEvent: originalEvent)
                return
            }
            // Fallback for Spotlight if AX write fails: Shift+Left selection replacement
            sendShiftLeft(proxy: proxy, count: backspaces)
            if insert.isEmpty {
                sendBackspace(proxy: proxy, count: 1)
            } else {
                sendUnicode(proxy: proxy, text: insert)
            }
            repostIfNeeded(proxy: proxy, originalEvent: originalEvent)
            return
        }

        var backspaceCount = backspaces
        if backspaceCount > 0 {
            switch strategy {
            case .nbsp:
                sendUnicode(proxy: proxy, text: "\u{202F}")
                backspaceCount += 1
            case .shiftLeft:
                sendShiftLeft(proxy: proxy, count: 1)
            case .zwnj:
                sendUnicode(proxy: proxy, text: "\u{200C}")
                backspaceCount += 1
            case .quote:
                var q: [UniChar] = [0x27]
                for down in [true, false] {
                    let e = CGEvent(keyboardEventSource: eventSource, virtualKey: 39, keyDown: down)
                    e?.keyboardSetUnicodeString(stringLength: 1, unicodeString: &q)
                    postMarked(proxy: proxy, event: e)
                }
                backspaceCount += 1
            case .none, .spotlightAX:
                break
            }
        }

        if backspaceCount > 0 {
            sendBackspace(proxy: proxy, count: backspaceCount)
        }
        if !insert.isEmpty {
            sendUnicode(proxy: proxy, text: insert)
        }
        repostIfNeeded(proxy: proxy, originalEvent: originalEvent)
    }

    private func trySpotlightAXReplace(pid: pid_t, backspaces: Int, insert: String) -> Bool {
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axSystemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focusedObj = focusedRef,
              CFGetTypeID(focusedObj) == AXUIElementGetTypeID() else {
            return false
        }
        let focused = focusedObj as! AXUIElement
        var focusedPID: pid_t = 0
        guard AXUIElementGetPid(focused, &focusedPID) == .success, focusedPID == pid else {
            return false
        }
        AXUIElementSetMessagingTimeout(focused, 0.05)

        var valRef: CFTypeRef?
        var rangeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(focused, kAXValueAttribute as CFString, &valRef) == .success,
              let val = valRef as? NSString,
              AXUIElementCopyAttributeValue(focused, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
              let rangeObj = rangeRef,
              CFGetTypeID(rangeObj) == AXValueGetTypeID() else {
            return false
        }
        var range = CFRange(location: 0, length: 0)
        guard AXValueGetValue(rangeObj as! AXValue, .cfRange, &range),
              range.location >= backspaces,
              range.location <= val.length else {
            return false
        }

        let start = range.location - backspaces
        let replaceLen = min(backspaces + max(0, range.length), val.length - start)
        let updated = val.replacingCharacters(in: NSRange(location: start, length: replaceLen), with: insert)
        guard AXUIElementSetAttributeValue(focused, kAXValueAttribute as CFString, updated as CFString) == .success else {
            return false
        }
        var newRange = CFRange(location: start + insert.utf16.count, length: 0)
        if let newRangeVal = AXValueCreate(.cfRange, &newRange) {
            AXUIElementSetAttributeValue(focused, kAXSelectedTextRangeAttribute as CFString, newRangeVal)
        }
        return true
    }

    private func postMarked(proxy: CGEventTapProxy, event: CGEvent?) {
        event?.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
        event?.tapPostEvent(proxy)
    }

    private func sendBackspace(proxy: CGEventTapProxy, count: Int) {
        for _ in 0..<count {
            for down in [true, false] {
                let e = CGEvent(keyboardEventSource: eventSource, virtualKey: 51, keyDown: down)
                postMarked(proxy: proxy, event: e)
            }
        }
    }

    private func sendShiftLeft(proxy: CGEventTapProxy, count: Int) {
        for _ in 0..<count {
            for down in [true, false] {
                let e = CGEvent(keyboardEventSource: eventSource, virtualKey: 123, keyDown: down)
                e?.flags = .maskShift
                postMarked(proxy: proxy, event: e)
            }
        }
    }

    private func sendUnicode(proxy: CGEventTapProxy, text: String) {
        for chunk in VietnameseTelexRules.chunkUTF16(text, maxUnits: 20) {
            for down in [true, false] {
                let e = CGEvent(keyboardEventSource: eventSource, virtualKey: 0, keyDown: down)
                e?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                postMarked(proxy: proxy, event: e)
            }
        }
    }

    private func repostIfNeeded(proxy: CGEventTapProxy, originalEvent: CGEvent?) {
        guard let copy = originalEvent?.copy() else { return }
        postMarked(proxy: proxy, event: copy)
    }
}

// MARK: - MainActor Manager

@MainActor
public final class VietnameseTelexManager: ObservableObject {
    public static let shared = VietnameseTelexManager()

    @Published public private(set) var config: VietnameseTelexConfig
    @Published public private(set) var status: VietnameseTelexStatus = .disabled
    @Published public var isExpanded: Bool = false

    public var onMenuBarUpdate: (() -> Void)?

    private let store: VietnameseTelexConfigStoring
    private let bridge: VietnameseTelexTapBridge
    private let isAccessibilityGrantedProvider: @MainActor () -> Bool
    private let isTapActiveProvider: @MainActor () -> Bool
    private let inputSourceProvider: @MainActor () -> (type: String?, id: String?, localizedName: String?)
    private let runningAppsProvider: @MainActor () -> [(bundleID: String?, name: String?)]
    private let secureInputPIDProvider: @MainActor () -> pid_t?

    private var observers: [NSObjectProtocol] = []
    private var distributedObservers: [NSObjectProtocol] = []
    private var secureInputTimer: Timer?
    private var isPopoverOpen = false
    private var isStarted = false

    public var menuBarBadge: String? {
        switch status {
        case .activeVietnamese: return "V"
        case .activeEnglish: return "E"
        case .disabled, .needsAccessibility, .conflictingInputSource, .conflictingExternalApp, .secureInputBlocked:
            return nil
        }
    }

    public init(
        store: VietnameseTelexConfigStoring = UserDefaultsVietnameseTelexConfigStore(),
        bridge: VietnameseTelexTapBridge = .shared,
        isAccessibilityGrantedProvider: (@MainActor () -> Bool)? = nil,
        isTapActiveProvider: (@MainActor () -> Bool)? = nil,
        inputSourceProvider: (@MainActor () -> (type: String?, id: String?, localizedName: String?))? = nil,
        runningAppsProvider: (@MainActor () -> [(bundleID: String?, name: String?)])? = nil,
        secureInputPIDProvider: (@MainActor () -> pid_t?)? = nil
    ) {
        self.store = store
        self.bridge = bridge
        self.isAccessibilityGrantedProvider = isAccessibilityGrantedProvider ?? { AXIsProcessTrusted() }
        self.isTapActiveProvider = isTapActiveProvider ?? { KeyInterceptor.shared.currentTap != nil }
        self.inputSourceProvider = inputSourceProvider ?? { Self.readCurrentInputSource() }
        self.runningAppsProvider = runningAppsProvider ?? {
            NSWorkspace.shared.runningApplications.map { ($0.bundleIdentifier, $0.localizedName) }
        }
        self.secureInputPIDProvider = secureInputPIDProvider ?? { Self.readSecureInputPID() }
        self.config = store.loadConfig()
        refreshStatus(notifyMenuBar: false)
    }

    public func start() {
        guard !isStarted else { return }
        isStarted = true
        bridge.prewarmInBackground()

        let ws = NSWorkspace.shared.notificationCenter
        observers.append(ws.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let bid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier ?? ""
            Task { @MainActor [weak self] in
                self?.handleAppActivated(bundleID: bid)
            }
        })
        for name in [
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
        ] {
            observers.append(ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refreshStatus()
                }
            })
        }
        for name in [
            NSWorkspace.screensDidSleepNotification,
            NSWorkspace.sessionDidResignActiveNotification,
            NSWorkspace.didWakeNotification,
            NSWorkspace.sessionDidBecomeActiveNotification,
        ] {
            observers.append(ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.forget()
                    self?.refreshStatus()
                }
            })
        }

        let dnc = DistributedNotificationCenter.default()
        distributedObservers.append(dnc.addObserver(
            forName: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.forget()
                self?.refreshStatus()
            }
        })

        if let frontBid = NSWorkspace.shared.frontmostApplication?.bundleIdentifier {
            bridge.updateFrontmostBundleID(frontBid)
        }
        refreshStatus()
    }

    public func stop() {
        secureInputTimer?.invalidate()
        secureInputTimer = nil
        let ws = NSWorkspace.shared.notificationCenter
        for obs in observers { ws.removeObserver(obs) }
        observers.removeAll()
        let dnc = DistributedNotificationCenter.default()
        for obs in distributedObservers { dnc.removeObserver(obs) }
        distributedObservers.removeAll()
        bridge.forget()
        isStarted = false
    }

    public func setPopoverVisible(_ visible: Bool) {
        isPopoverOpen = visible
        bridge.clearContext()
        if visible {
            refreshStatus()
        }
        updateSecureInputPollingTimer()
    }

    private func updateSecureInputPollingTimer() {
        // Lightweight 0.5s Secure-Input-only poll runs while the popover is open, Secure Input is
        // active, or a composition / armed ⌃⇧ tap is active — without ever erasing a paused word.
        let now = Date().timeIntervalSinceReferenceDate
        let isBlocked = { if case .secureInputBlocked = self.status { return true }; return false }()
        let recentlyActive = config.isFeatureEnabled && bridge.hasActiveCompositionOrArmedTap && (now - bridge.lastActivityTimestamp <= 5.0)
        if !isPopoverOpen && !isBlocked && recentlyActive && (secureInputPIDProvider() != nil) { refreshStatus(); return }
        let shouldPoll = isPopoverOpen || isBlocked || recentlyActive

        if shouldPoll {
            guard secureInputTimer == nil else { return }
            let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if self.isPopoverOpen { self.refreshStatus(); return }
                    let blocked = { if case .secureInputBlocked = self.status { return true }; return false }()
                    if (self.secureInputPIDProvider() != nil) != blocked { self.refreshStatus(); return }
                    if !blocked && (Date().timeIntervalSinceReferenceDate - self.bridge.lastActivityTimestamp > 5.0) {
                        self.secureInputTimer?.invalidate(); self.secureInputTimer = nil
                    }
                }
            }
            timer.tolerance = 0.1
            RunLoop.main.add(timer, forMode: .common)
            secureInputTimer = timer
        } else {
            secureInputTimer?.invalidate()
            secureInputTimer = nil
        }
    }

    public func handleAppActivated(bundleID: String) {
        bridge.updateFrontmostBundleID(bundleID)
        refreshStatus()
    }

    public func forget() {
        bridge.forget()
    }

    public func clearContext() {
        bridge.clearContext()
    }

    // MARK: - User Actions

    public func setFeatureEnabled(_ enabled: Bool) {
        guard config.isFeatureEnabled != enabled else { return }
        config.isFeatureEnabled = enabled
        persistAndSync()
    }

    public func toggleVietnameseMode() {
        guard config.isFeatureEnabled else { return }
        config.isVietnameseEnabled.toggle()
        persistAndSync()
    }

    public func setVietnameseEnabled(_ enabled: Bool) {
        guard config.isVietnameseEnabled != enabled else { return }
        config.isVietnameseEnabled = enabled
        persistAndSync()
    }

    public func setInputMethod(_ method: VietnameseInputMethod) {
        guard config.inputMethod != method else { return }
        config.inputMethod = method
        persistAndSync()
    }

    public func setModernTone(_ value: Bool) {
        guard config.modernTone != value else { return }
        config.modernTone = value
        persistAndSync()
    }

    public func setFreeMarking(_ value: Bool) {
        guard config.freeMarking != value else { return }
        config.freeMarking = value
        persistAndSync()
    }

    public func setSmartEnglishRestore(_ value: Bool) {
        guard config.smartEnglishRestore != value else { return }
        config.smartEnglishRestore = value
        persistAndSync()
    }

    public func setQuickTelex(_ value: Bool) {
        guard config.quickTelex != value else { return }
        config.quickTelex = value
        persistAndSync()
    }

    public func setBracketVowels(_ value: Bool) {
        guard config.bracketVowels != value else { return }
        config.bracketVowels = value
        persistAndSync()
    }

    public func setFixAutocomplete(_ value: Bool) {
        guard config.fixAutocomplete != value else { return }
        config.fixAutocomplete = value
        persistAndSync()
    }

    public func setToggleHotkeyEnabled(_ value: Bool) {
        guard config.toggleHotkeyEnabled != value else { return }
        config.toggleHotkeyEnabled = value
        persistAndSync()
    }

    public func refreshStatus(notifyMenuBar: Bool = true) {
        let inputSource = inputSourceProvider()
        let isConflictingTIS = VietnameseTelexRules.isConflictingInputSource(
            type: inputSource.type,
            id: inputSource.id
        )
        let conflictingApp = VietnameseTelexRules.detectConflictingIMEApp(runningApps: runningAppsProvider())
        let hasAX = isAccessibilityGrantedProvider()
        let hasTap = isTapActiveProvider()

        let sip = secureInputPIDProvider()
        let isSecureBlocked = (sip != nil)

        let newStatus: VietnameseTelexStatus
        if !config.isFeatureEnabled {
            newStatus = .disabled
        } else if !hasAX || !hasTap {
            newStatus = .needsAccessibility
        } else if isConflictingTIS {
            let name = inputSource.localizedName ?? inputSource.id ?? "macOS IME"
            newStatus = .conflictingInputSource(name: name)
        } else if let appName = conflictingApp {
            newStatus = .conflictingExternalApp(name: appName)
        } else if let sip {
            let appName = NSRunningApplication(processIdentifier: sip)?.localizedName ?? "PID \(sip)"
            newStatus = .secureInputBlocked(appName: appName)
        } else {
            newStatus = config.isVietnameseEnabled ? .activeVietnamese : .activeEnglish
        }

        bridge.configure(
            config: config,
            hasInputSourceConflict: isConflictingTIS,
            hasExternalAppConflict: conflictingApp != nil,
            isSecureInputBlocked: isSecureBlocked,
            onToggleVietnamese: { [weak self] in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.toggleVietnameseMode()
                    }
                }
            },
            onSecureInputCleared: { [weak self] in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.refreshStatus()
                    }
                }
            },
            onActivityStateChanged: { [weak self] in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.updateSecureInputPollingTimer()
                    }
                }
            }
        )

        let changed = (status != newStatus)
        if changed {
            status = newStatus
        }
        updateSecureInputPollingTimer()
        if notifyMenuBar && changed {
            onMenuBarUpdate?()
        }
    }

    private func persistAndSync() {
        store.saveConfig(config)
        refreshStatus(notifyMenuBar: true)
        onMenuBarUpdate?()
    }

    // MARK: - macOS System Queries

    private static func readCurrentInputSource() -> (type: String?, id: String?, localizedName: String?) {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else {
            return (nil, nil, nil)
        }
        func stringProp(_ key: CFString) -> String? {
            guard let ptr = TISGetInputSourceProperty(source, key) else { return nil }
            return Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
        }
        return (
            stringProp(kTISPropertyInputSourceType),
            stringProp(kTISPropertyInputSourceID),
            stringProp(kTISPropertyLocalizedName)
        )
    }

    private static func readSecureInputPID() -> pid_t? {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any],
              let raw = dict["kCGSSessionSecureInputPID"] as? Int,
              raw > 0 else {
            return nil
        }
        return pid_t(raw)
    }
}

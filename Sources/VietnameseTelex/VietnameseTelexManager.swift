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

// MARK: - CGEventTap Bridge (Runs synchronously inside KeyInterceptor's session tap)

public final class VietnameseTelexTapBridge: @unchecked Sendable {
    public static let shared = VietnameseTelexTapBridge()

    /// Unique userData marker tagged on every CGEvent emitted by our Telex injector.
    public static let syntheticEventMarker: Int64 = 0x504C564E // "PLVN"

    private let lock = NSLock()
    private var session = VietnameseTelexSession()
    private var modifierDetector = ModifierTapDetector()
    private var frontmostBundleID: String = ""
    private var hasInputSourceConflict: Bool = false
    private var hasExternalAppConflict: Bool = false
    private var onToggleVietnamese: (@Sendable () -> Void)?

    /// Single reused privateState source for the entire lifetime (avoids macOS memory leak).
    private let eventSource: CGEventSource? = CGEventSource(stateID: .privateState)
    private let axSystemWide: AXUIElement = {
        let el = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(el, 0.05)
        return el
    }()

    public init() {}

    public func configure(
        config: VietnameseTelexConfig,
        hasInputSourceConflict: Bool,
        hasExternalAppConflict: Bool,
        frontmostBundleID: String? = nil,
        onToggleVietnamese: (@Sendable () -> Void)? = nil
    ) {
        lock.lock()
        let conflictChanged = (self.hasInputSourceConflict != hasInputSourceConflict)
            || (self.hasExternalAppConflict != hasExternalAppConflict)
        session.updateConfig(config)
        self.hasInputSourceConflict = hasInputSourceConflict
        self.hasExternalAppConflict = hasExternalAppConflict
        if conflictChanged {
            session.resetContext()
            modifierDetector.cancel()
        }
        if let frontmostBundleID {
            if self.frontmostBundleID != frontmostBundleID {
                self.frontmostBundleID = frontmostBundleID
                session.resetContext()
            }
        }
        if let onToggleVietnamese {
            self.onToggleVietnamese = onToggleVietnamese
        }
        lock.unlock()
    }

    public func updateFrontmostBundleID(_ bundleID: String) {
        lock.lock()
        frontmostBundleID = bundleID
        session.resetContext()
        lock.unlock()
    }

    public func prewarmInBackground() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var copy = VietnameseTelexSession()
            copy.prewarm()
            _ = self
        }
    }

    /// Cancels any armed ⌃⇧ modifier tap without wiping the current word buffer.
    /// Must be called on EVERY non-synthetic keyDown before shortcut/remapper/overlay branches.
    public func cancelModifierTap() {
        lock.lock()
        modifierDetector.cancel()
        lock.unlock()
    }

    /// Resets the current word composition and cross-word context (on swallowed shortcuts, HUD open/close, etc.).
    public func clearContext() {
        lock.lock()
        session.resetContext()
        lock.unlock()
    }

    /// Called on any mouse button down (left/right/other): moves caret & cancels any half-pressed ⌃⇧.
    public func handleMouseDown() {
        lock.lock()
        modifierDetector.cancel()
        session.resetContext()
        lock.unlock()
    }

    /// Called on app switch, sleep, lock, tap disable: clears word buffer and re-syncs currently held modifiers.
    public func forget() {
        let held = CGEventSource.flagsState(.combinedSessionState).rawValue & VietnameseTelexRules.relevantModifierMask
        lock.lock()
        session.resetContext()
        modifierDetector = ModifierTapDetector(prev: held, armed: false)
        lock.unlock()
    }

    /// Inspects modifier-only flagsChanged events for the ⌃⇧ toggle hotkey.
    public func handleFlagsChanged(flags: CGEventFlags) {
        let mods = flags.rawValue & VietnameseTelexRules.relevantModifierMask
        var shouldToggle = false
        var toggleHandler: (@Sendable () -> Void)?

        lock.lock()
        let activeFeature = session.config.isFeatureEnabled && session.config.toggleHotkeyEnabled
        let target = activeFeature ? VietnameseTelexRules.defaultToggleModifierMask : 0
        if modifierDetector.handleFlags(mods, target: target) {
            if !hasInputSourceConflict && !hasExternalAppConflict {
                shouldToggle = true
                toggleHandler = onToggleVietnamese
                session.resetContext()
            }
        }
        lock.unlock()

        if shouldToggle {
            toggleHandler?()
        }
    }

    /// Pure routing decision helper (unit-testable without CGEventTapProxy).
    public func processKeyEvent(
        keyCode: Int64,
        characters: String,
        flags: CGEventFlags,
        isAutoRepeat: Bool,
        bundleID: String? = nil
    ) -> VietnameseSessionAction {
        lock.lock()
        defer { lock.unlock() }
        let activeBundleID = bundleID ?? frontmostBundleID
        if VietnameseTelexRules.isRemoteDesktopClient(activeBundleID) {
            session.resetContext()
            return .passThrough
        }
        guard session.config.isFeatureEnabled,
              session.config.isVietnameseEnabled,
              !hasInputSourceConflict,
              !hasExternalAppConflict else {
            return .passThrough
        }
        return session.handleKeyDown(
            keyCode: keyCode,
            characters: characters,
            flags: flags,
            isAutoRepeat: isAutoRepeat
        )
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

        var buffer = [UniChar](repeating: 0, count: 4)
        var length = 0
        event.keyboardGetUnicodeString(maxStringLength: 4, actualStringLength: &length, unicodeString: &buffer)
        let chars = length > 0 ? String(utf16CodeUnits: buffer, count: length) : ""
        let isAutoRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0

        let action = processKeyEvent(
            keyCode: keyCode,
            characters: chars,
            flags: event.flags,
            isAutoRepeat: isAutoRepeat
        )

        switch action {
        case .passThrough:
            return pass
        case .consume:
            return nil
        case .replace(let backspaces, let insert, let repostOriginalKey):
            emitReplacement(
                proxy: proxy,
                backspaces: backspaces,
                insert: insert,
                originalEvent: repostOriginalKey ? event : nil
            )
            return nil
        }
    }

    // MARK: - Target Resolution & CGEvent Emission

    private func resolveFocusedBundleAndSpotlightPID() -> (bundleID: String, spotlightPID: pid_t?, isHyperMacKeyWindow: Bool) {
        let isHyperMacKey: Bool
        if Thread.isMainThread {
            isHyperMacKey = MainActor.assumeIsolated { NSApp.keyWindow != nil }
        } else {
            isHyperMacKey = false
        }
        if isHyperMacKey {
            return ("com.opensource.hypermac", nil, true)
        }

        // Check system-wide focused AX element first so non-activating panels like Spotlight are detected
        // even when Safari/Chrome/Excel remains NSWorkspace.frontmostApplication.
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(axSystemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
           let focusedObj = focusedRef,
           CFGetTypeID(focusedObj) == AXUIElementGetTypeID() {
            let focusedEl = focusedObj as! AXUIElement
            var focusedPID: pid_t = 0
            if AXUIElementGetPid(focusedEl, &focusedPID) == .success, focusedPID > 0 {
                if let app = NSRunningApplication(processIdentifier: focusedPID),
                   let bid = app.bundleIdentifier?.lowercased(), !bid.isEmpty {
                    let spotPID: pid_t? = (bid == "com.apple.spotlight") ? focusedPID : nil
                    return (bid, spotPID, bid == "com.opensource.hypermac")
                }
            }
        }

        lock.lock()
        let fallback = frontmostBundleID
        lock.unlock()
        return (fallback, nil, fallback == "com.opensource.hypermac")
    }

    private func emitReplacement(
        proxy: CGEventTapProxy,
        backspaces: Int,
        insert: String,
        originalEvent: CGEvent?
    ) {
        lock.lock()
        let fixAuto = session.config.fixAutocomplete
        lock.unlock()

        let target = resolveFocusedBundleAndSpotlightPID()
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
        if visible {
            refreshStatus()
            if secureInputTimer == nil {
                let timer = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.refreshStatus()
                    }
                }
                timer.tolerance = 0.4
                RunLoop.main.add(timer, forMode: .common)
                secureInputTimer = timer
            }
        } else {
            secureInputTimer?.invalidate()
            secureInputTimer = nil
            bridge.clearContext()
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
        } else if let sip = secureInputPIDProvider() {
            let appName = NSRunningApplication(processIdentifier: sip)?.localizedName ?? "PID \(sip)"
            newStatus = .secureInputBlocked(appName: appName)
        } else {
            newStatus = config.isVietnameseEnabled ? .activeVietnamese : .activeEnglish
        }

        bridge.configure(
            config: config,
            hasInputSourceConflict: isConflictingTIS,
            hasExternalAppConflict: conflictingApp != nil,
            onToggleVietnamese: { [weak self] in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.toggleVietnameseMode()
                    }
                }
            }
        )

        let changed = (status != newStatus)
        if changed {
            status = newStatus
        }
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

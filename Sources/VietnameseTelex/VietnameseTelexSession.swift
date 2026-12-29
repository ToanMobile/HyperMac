// SPDX-License-Identifier: GPL-3.0-only
// HyperMac — Vietnamese Telex Session (wraps MIT TelexCore from ptrinh/VietTelex;
// ModifierTapDetector & AutocompleteFixStrategy adapted from ninhhaidang/dkey, MIT License).

import Carbon
import CoreGraphics
import Foundation
@preconcurrency import TelexCore

public enum VietnameseInputMethod: String, CaseIterable, Codable, Identifiable, Sendable {
    case telex = "telex"
    case simpleTelex = "simpleTelex"
    case vni = "vni"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .telex: return "Telex"
        case .simpleTelex: return "Simple Telex"
        case .vni: return "VNI"
        }
    }
}

public struct VietnameseTelexConfig: Equatable, Sendable {
    public var isFeatureEnabled: Bool
    public var isVietnameseEnabled: Bool
    public var inputMethod: VietnameseInputMethod
    public var modernTone: Bool
    public var freeMarking: Bool
    public var smartEnglishRestore: Bool
    public var quickTelex: Bool
    public var bracketVowels: Bool
    public var fixAutocomplete: Bool
    public var toggleHotkeyEnabled: Bool

    public init(
        isFeatureEnabled: Bool = true,
        isVietnameseEnabled: Bool = true,
        inputMethod: VietnameseInputMethod = .telex,
        modernTone: Bool = true,
        freeMarking: Bool = true,
        smartEnglishRestore: Bool = true,
        quickTelex: Bool = false,
        bracketVowels: Bool = false,
        fixAutocomplete: Bool = true,
        toggleHotkeyEnabled: Bool = true
    ) {
        self.isFeatureEnabled = isFeatureEnabled
        self.isVietnameseEnabled = isVietnameseEnabled
        self.inputMethod = inputMethod
        self.modernTone = modernTone
        self.freeMarking = freeMarking
        self.smartEnglishRestore = smartEnglishRestore
        self.quickTelex = quickTelex
        self.bracketVowels = bracketVowels
        self.fixAutocomplete = fixAutocomplete
        self.toggleHotkeyEnabled = toggleHotkeyEnabled
    }

    public static let `default` = VietnameseTelexConfig()
}

/// Modifier-only hotkey detector (adapted from dKey MIT `ModTap`):
/// Fires when a key of the exact combo (default ⌃⇧) is released right after the combo was pressed.
/// Any intervening normal key, mouse click, Caps Lock transition, or extra modifier cancels the pending tap.
public struct ModifierTapDetector: Equatable, Sendable {
    public var prev: UInt64 = 0
    public var armed: Bool = false
    public var prevCapsLock: Bool? = nil

    public init(prev: UInt64 = 0, armed: Bool = false, prevCapsLock: Bool? = nil) {
        self.prev = prev
        self.armed = armed
        self.prevCapsLock = prevCapsLock
    }

    public mutating func handleFlags(_ mods: UInt64, target: UInt64, capsLockOn: Bool? = nil) -> Bool {
        if let caps = capsLockOn {
            if let oldCaps = prevCapsLock, oldCaps != caps {
                // Caps Lock toggled mid-hold: cancel armed tap while allowing steady Caps Lock ON.
                prevCapsLock = caps
                prev = mods
                armed = false
                return false
            }
            prevCapsLock = caps
        }
        if mods == prev { return false }
        defer { prev = mods }
        if mods & ~prev != 0 {
            armed = target != 0 && mods == target
            return false
        }
        let fire = armed && prev == target
        armed = false
        return fire
    }

    public mutating func cancel() {
        armed = false
    }
}

public enum AutocompleteFixStrategy: Equatable, Sendable {
    case none
    case nbsp
    case shiftLeft
    case zwnj
    case quote
    case spotlightAX
}

public enum VietnameseTelexRules {
    public static let relevantModifierMask: UInt64 = CGEventFlags([.maskControl, .maskAlternate, .maskShift, .maskCommand, .maskSecondaryFn]).rawValue
    public static let defaultToggleModifierMask: UInt64 = CGEventFlags([.maskControl, .maskShift]).rawValue

    private static let nbspPrefixes = [
        "com.google.chrome", "com.microsoft.edge", "com.brave.browser", "company.thebrowser.",
        "com.vivaldi.", "com.operasoftware.operagx", "ru.yandex.desktop.yandex-browser",
        "org.chromium.chromium", "com.coccoc.",
    ]
    private static let zwnjPrefixes = [
        "com.apple.safari", "org.mozilla.firefox", "app.zen-browser.", "com.kagi.kagimacos",
        "com.operasoftware.opera", "com.jetbrains.rider",
    ]

    public static func autocompleteFix(
        for bundleID: String,
        isHyperMacKeyWindow: Bool = false,
        chromeShiftLeft: Bool = false
    ) -> AutocompleteFixStrategy {
        if isHyperMacKeyWindow { return .none }
        let id = bundleID.lowercased()
        if id.isEmpty { return .none }
        if id == "com.apple.spotlight" { return .spotlightAX }
        if id == "com.microsoft.excel" { return .quote }
        if nbspPrefixes.contains(where: { id.hasPrefix($0) }) { return chromeShiftLeft ? .shiftLeft : .nbsp }
        if zwnjPrefixes.contains(where: { id.hasPrefix($0) }) { return .zwnj }
        return .none
    }

    /// Splits a string into UTF-16 chunks of at most `maxUnits` code units (macOS CGEvent limit is 20)
    /// without ever splitting a UTF-16 surrogate pair across chunk boundaries.
    public static func chunkUTF16(_ text: String, maxUnits: Int = 20) -> [[UniChar]] {
        let units = Array(text.utf16)
        guard !units.isEmpty, maxUnits > 0 else { return [] }
        var chunks: [[UniChar]] = []
        var index = 0
        while index < units.count {
            var end = min(index + maxUnits, units.count)
            // Never end a chunk on a leading high surrogate (0xD800...0xDBFF) if a trailing low surrogate follows.
            if end < units.count, end > index {
                let lastUnit = units[end - 1]
                if lastUnit >= 0xD800 && lastUnit <= 0xDBFF {
                    if end - index > 1 {
                        end -= 1
                    } else {
                        // Edge case: maxUnits == 1 with a surrogate pair; emit pair together to avoid lone surrogate.
                        end = min(index + 2, units.count)
                    }
                }
            }
            chunks.append(Array(units[index..<end]))
            index = end
        }
        return chunks
    }

    private static let loweredRemoteDesktopBundleIDs: Set<String> = Set(
        ClientPolicy.forcePassthroughBundleIDs.map { $0.lowercased() }
    )

    /// Returns true when `url` belongs to a browser-hosted Remote Desktop session
    /// (e.g. Chrome Remote Desktop) as classified by `TelexCore.ClientPolicy`.
    public static func isRemoteDesktopURL(_ url: URL?) -> Bool {
        guard let url else { return false }
        return ClientPolicy.isRemoteDesktopURL(url)
    }

    /// Returns true for Remote Desktop / VM / screen-sharing apps (vendored `TelexCore.ClientPolicy`)
    /// OR browser tabs hosting Chrome Remote Desktop (`ClientPolicy.isRemoteDesktopURL`)
    /// that forward raw scancodes rather than Unicode text payloads.
    public static func isRemoteDesktopClient(_ bundleID: String?, focusedURL: URL? = nil) -> Bool {
        if let focusedURL, ClientPolicy.isRemoteDesktopURL(focusedURL) {
            return true
        }
        guard let bundleID, !bundleID.isEmpty else { return false }
        if ClientPolicy.isRemoteDesktop(bundleID) { return true }
        let lowered = bundleID.lowercased()
        if loweredRemoteDesktopBundleIDs.contains(lowered) { return true }
        return ClientPolicy.isChromeRemoteDesktopApp(lowered)
    }

    /// Returns true when macOS's selected keyboard input source is a native Vietnamese or non-ASCII IME
    /// (e.g. `com.apple.inputmethod.VietnameseSimpleTelex`, CJK IMK) that would double-process keys.
    public static func isConflictingInputSource(type: String?, id: String?) -> Bool {
        let normalizedID = (id ?? "").lowercased()
        if normalizedID.contains("vietnamese")
            || normalizedID.contains("viettelex")
            || normalizedID.contains("telex")
            || normalizedID.contains("vni") {
            return true
        }
        guard let rawType = type, !rawType.isEmpty else {
            return false
        }
        // Standard ASCII keyboard layouts report `kTISTypeKeyboardLayout` ("TISTypeKeyboardLayout").
        // IMK input methods and input modes report `kTISTypeKeyboardInputMethodModeEnabled` /
        // `kTISTypeKeyboardInputMode` ("TISTypeKeyboardInputMode", etc.).
        let keyboardLayoutType = kTISTypeKeyboardLayout as String
        if rawType.caseInsensitiveCompare(keyboardLayoutType) == .orderedSame {
            return false
        }
        return true
    }

    /// Detects third-party Vietnamese IME apps running alongside HyperMac so we automatically yield
    /// instead of transforming every keystroke twice.
    public static func detectConflictingIMEApp(
        runningApps: [(bundleID: String?, name: String?)]
    ) -> String? {
        let bundleKeywords: Set<String> = [
            "openkey", "evkey", "gotiengviet", "gonhanh", "viettelex",
            "xkey", "dkey", "phtv", "unikey", "goxkey", "vietkey",
        ]
        let exactNames: Set<String> = [
            "openkey", "evkey", "gotiengviet", "gonhanh", "gõ nhanh",
            "viettelex", "việttelex", "xkey", "dkey", "phtv", "unikey", "goxkey",
        ]
        let tokenSeparators = CharacterSet(charactersIn: ".-_")
        for app in runningApps {
            let bid = (app.bundleID ?? "").lowercased()
            if bid == "com.opensource.hypermac" { continue }
            let name = (app.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let loweredName = name.lowercased()
            let tokens = Set(bid.components(separatedBy: tokenSeparators).filter { !$0.isEmpty })
            if !tokens.isDisjoint(with: bundleKeywords) || exactNames.contains(loweredName) {
                return name.isEmpty ? (app.bundleID ?? "Vietnamese IME") : name
            }
        }
        return nil
    }
}

public enum VietnameseSessionAction: Equatable, Sendable {
    case passThrough
    case consume
    case replace(backspaces: Int, insert: String, repostOriginalKey: Bool)
}

/// Pure, CGEvent-independent typing session wrapping `TelexCore.TelexEngine`.
/// Handles multi-word typing, smart English restoration, Space/punctuation boundary reopen,
/// and strict context clearing on every skipped/navigation/autorepeat/focus-changing key.
public struct VietnameseTelexSession: Sendable {
    private var engine = TelexEngine()
    public private(set) var config: VietnameseTelexConfig
    private var trailingInsertedBoundaryCount: Int = 0
    private var lastReopenableBoundaryWasInserted: Bool = false
    private var lastCommittedWord: String = ""
    private var lastInsertedBoundary: String = ""
    private var pendingRestoreUndo: (restored: String, vietnamese: String, boundary: String)? = nil

    // macOS virtual keycodes
    private static let keyCodeReturn: Int64 = 36
    private static let keyCodeTab: Int64 = 48
    private static let keyCodeSpace: Int64 = 49
    private static let keyCodeBackspace: Int64 = 51
    private static let keyCodeEscape: Int64 = 53
    private static let keyCodeEnter: Int64 = 76
    private static let keyCodeForwardDelete: Int64 = 117
    private static let navigationKeyCodes: Set<Int64> = [
        115, // Home
        116, // Page Up
        117, // Forward Delete
        119, // End
        121, // Page Down
        123, // Left Arrow
        124, // Right Arrow
        125, // Down Arrow
        126, // Up Arrow
    ]

    public init(config: VietnameseTelexConfig = .default) {
        self.config = config
        applyConfigToEngine()
    }

    public mutating func updateConfig(_ newConfig: VietnameseTelexConfig) {
        let modeChanged = newConfig.inputMethod != config.inputMethod
            || newConfig.isFeatureEnabled != config.isFeatureEnabled
            || newConfig.isVietnameseEnabled != config.isVietnameseEnabled
        config = newConfig
        applyConfigToEngine()
        if modeChanged {
            resetContext()
        }
    }

    public mutating func prewarm() {
        engine.prewarm()
    }

    public mutating func resetContext() {
        engine.reset()
        engine.resetContext()
        trailingInsertedBoundaryCount = 0
        lastReopenableBoundaryWasInserted = false
        lastCommittedWord = ""
        lastInsertedBoundary = ""
        pendingRestoreUndo = nil
    }

    public mutating func forgetReopenSnapshot() {
        engine.forgetLastCommit()
        trailingInsertedBoundaryCount = 0
        lastReopenableBoundaryWasInserted = false
        lastCommittedWord = ""
        lastInsertedBoundary = ""
        pendingRestoreUndo = nil
    }

    public var isEmpty: Bool {
        engine.isEmpty
    }

    public var hasPendingReopenOrUndo: Bool {
        (lastReopenableBoundaryWasInserted && trailingInsertedBoundaryCount > 0) || pendingRestoreUndo != nil
    }

    /// Expected text suffix immediately before the caret on an immediate Backspace restore-undo or
    /// 1-step boundary reopen; used by the tap bridge to verify the field did not reject the boundary
    /// or the preceding committed word.
    public var pendingBackspaceExpectedSuffix: String? {
        if let undo = pendingRestoreUndo, trailingInsertedBoundaryCount == 1 {
            return undo.restored + undo.boundary
        }
        if lastReopenableBoundaryWasInserted && trailingInsertedBoundaryCount == 1 && !lastInsertedBoundary.isEmpty {
            return lastCommittedWord + lastInsertedBoundary
        }
        return nil
    }

    private mutating func applyConfigToEngine() {
        engine.modernTone = config.modernTone
        engine.freeMarking = config.freeMarking
        engine.quickTelex = config.quickTelex
        engine.bracketVowels = config.bracketVowels && config.inputMethod != .vni
        engine.teencode = false

        switch config.inputMethod {
        case .telex:
            engine.simpleTelex = false
            engine.vniMode = false
        case .simpleTelex:
            engine.simpleTelex = true
            engine.vniMode = false
        case .vni:
            engine.simpleTelex = false
            engine.vniMode = true
        }

        engine.liveSpellCheck = config.smartEnglishRestore
        engine.eagerEnglishRestore = config.smartEnglishRestore
        engine.englishWordRestore = config.smartEnglishRestore
        engine.contextualEnglish = config.smartEnglishRestore
        engine.collisionPrefersVietnamese = true
    }

    /// Fast pre-check used by `VietnameseTelexTapBridge` to avoid AX queries on keys that
    /// immediately pass through (Cmd/Ctrl/Opt shortcuts, autorepeat, Escape, navigation keys).
    public static func isAlwaysPassThroughKey(
        keyCode: Int64,
        flags: CGEventFlags,
        isAutoRepeat: Bool
    ) -> Bool {
        if !flags.intersection([.maskCommand, .maskControl, .maskAlternate]).isEmpty { return true }
        if isAutoRepeat { return true }
        if keyCode == Self.keyCodeEscape { return true }
        if Self.navigationKeyCodes.contains(keyCode) { return true }
        return false
    }

    public mutating func handleKeyDown(
        keyCode: Int64,
        characters: String,
        flags: CGEventFlags,
        isAutoRepeat: Bool,
        focusedElementChanged: Bool = false
    ) -> VietnameseSessionAction {
        guard config.isFeatureEnabled && config.isVietnameseEnabled else {
            return .passThrough
        }

        // Any Cmd/Ctrl/Opt shortcut (⌘V, ⌘Z, ⌘A, ⌥⌫, ⌘⌫, ⌘←, ⌘⌃Q) mutates or moves cursor outside
        // our composition buffer: ALWAYS clear context before passing through.
        if !flags.intersection([.maskCommand, .maskControl, .maskAlternate]).isEmpty {
            resetContext()
            return .passThrough
        }

        // Holding a key down (autorepeat Backspace or letter) bypasses composition: clear context
        // so subsequent typing never emits stale backspaces.
        if isAutoRepeat {
            resetContext()
            return .passThrough
        }

        // Escape NEVER swallows or reverts text (preserves Vim/Ghostty, dialogs, Screenshot Text cancel).
        if keyCode == Self.keyCodeEscape {
            resetContext()
            return .passThrough
        }

        // Arrow keys, Home/End/PageUp/PageDown/ForwardDelete move caret or delete forward: reset context.
        if Self.navigationKeyCodes.contains(keyCode) {
            resetContext()
            return .passThrough
        }

        // Backspace (keyCode 51)
        if keyCode == Self.keyCodeBackspace {
            if focusedElementChanged {
                // Focus moved to another field (or AX suffix check showed boundary was rejected):
                // wipe full session including cross-word English context so nothing leaks into field 2!
                resetContext()
                return .passThrough
            }
            if let undo = pendingRestoreUndo, trailingInsertedBoundaryCount == 1 {
                pendingRestoreUndo = nil
                trailingInsertedBoundaryCount = 0
                lastReopenableBoundaryWasInserted = false
                engine.restoreUndoApplied()
                let totalBackspaces = undo.restored.count + undo.boundary.count
                return .replace(
                    backspaces: totalBackspaces,
                    insert: undo.vietnamese + undo.boundary,
                    repostOriginalKey: false
                )
            }
            pendingRestoreUndo = nil
            if !engine.isEmpty {
                let action = engine.backspace()
                return mapEngineAction(action, repostOriginalKey: false)
            }
            // Only reopen a committed word across a SINGLE text-inserting boundary (Space / printable
            // punctuation) — never across Tab or Return/Enter or focus-changing boundaries.
            if lastReopenableBoundaryWasInserted && trailingInsertedBoundaryCount > 0 {
                trailingInsertedBoundaryCount -= 1
                if trailingInsertedBoundaryCount == 0 && engine.canReopenLastCommit {
                    _ = engine.reopenLastCommit()
                    lastReopenableBoundaryWasInserted = false
                }
                return .passThrough
            }
            resetContext()
            return .passThrough
        }

        // Focus-changing / submit boundaries (Tab, Return, Keypad Enter): commit current word and
        // immediately forget reopen snapshot so Backspace in the next field never reopens the prior field.
        if keyCode == Self.keyCodeTab || keyCode == Self.keyCodeReturn || keyCode == Self.keyCodeEnter {
            let boundaryChar: Character? = (keyCode == Self.keyCodeTab) ? "\t" : "\n"
            let action = engine.commitBoundary(autoRestore: config.smartEnglishRestore, boundary: boundaryChar)
            engine.forgetLastCommit()
            engine.resetContext()
            trailingInsertedBoundaryCount = 0
            lastReopenableBoundaryWasInserted = false
            pendingRestoreUndo = nil
            return mapBoundaryAction(action)
        }

        // Space (keyCode 49) — inserts text in the same field, eligible for 1-step reopen / restore-undo.
        if keyCode == Self.keyCodeSpace {
            let hadWord = !engine.isEmpty
            let composedBeforeCommit = hadWord ? engine.composed : ""
            let action = engine.commitBoundary(autoRestore: config.smartEnglishRestore, boundary: " ")
            engine.noteBoundaryCharacter(" ")
            if hadWord {
                trailingInsertedBoundaryCount = 1
                lastReopenableBoundaryWasInserted = engine.canReopenLastCommit
                if case .replace(_, let insert, _) = mapBoundaryAction(action) {
                    lastCommittedWord = insert
                } else {
                    lastCommittedWord = composedBeforeCommit
                }
                lastInsertedBoundary = " "
                if let undo = engine.takeRestoreUndo() {
                    pendingRestoreUndo = (restored: undo.restored, vietnamese: undo.vietnamese, boundary: " ")
                } else {
                    pendingRestoreUndo = nil
                }
            } else {
                // Second consecutive boundary clears 1-step reopen/undo so AX suffix verification is never bypassed.
                trailingInsertedBoundaryCount = 0
                lastReopenableBoundaryWasInserted = false
                lastCommittedWord = ""
                lastInsertedBoundary = ""
                pendingRestoreUndo = nil
            }
            return mapBoundaryAction(action)
        }

        // Printable single character
        guard characters.count == 1, let ch = characters.first else {
            resetContext()
            return .passThrough
        }

        let isASCII = ch.utf8.count == 1
        guard isASCII, let ascii = ch.utf8.first else {
            resetContext()
            return .passThrough
        }

        let isLetter = (ascii >= 65 && ascii <= 90) || (ascii >= 97 && ascii <= 122)
        let isVniDigit = config.inputMethod == .vni && (ascii >= 48 && ascii <= 57) && !engine.isEmpty
        let isBracketVowel = config.bracketVowels && config.inputMethod != .vni && (ascii == 91 || ascii == 93 || ascii == 123 || ascii == 125)

        if isLetter || isVniDigit || isBracketVowel {
            trailingInsertedBoundaryCount = 0
            lastReopenableBoundaryWasInserted = false
            pendingRestoreUndo = nil
            let action = engine.feed(ch)
            return mapEngineAction(action, repostOriginalKey: false)
        }

        // Printable ASCII punctuation / digit (outside VNI mid-word): commits word boundary.
        if ascii > 32 && ascii < 127 {
            let hadWord = !engine.isEmpty
            let composedBeforeCommit = hadWord ? engine.composed : ""
            let action = engine.commitBoundary(autoRestore: config.smartEnglishRestore, boundary: ch)
            engine.noteBoundaryCharacter(ch)
            if hadWord {
                trailingInsertedBoundaryCount = 1
                lastReopenableBoundaryWasInserted = engine.canReopenLastCommit
                if case .replace(_, let insert, _) = mapBoundaryAction(action) {
                    lastCommittedWord = insert
                } else {
                    lastCommittedWord = composedBeforeCommit
                }
                lastInsertedBoundary = String(ch)
                if let undo = engine.takeRestoreUndo() {
                    pendingRestoreUndo = (restored: undo.restored, vietnamese: undo.vietnamese, boundary: String(ch))
                } else {
                    pendingRestoreUndo = nil
                }
            } else {
                trailingInsertedBoundaryCount = 0
                lastReopenableBoundaryWasInserted = false
                lastCommittedWord = ""
                lastInsertedBoundary = ""
                pendingRestoreUndo = nil
            }
            return mapBoundaryAction(action)
        }

        resetContext()
        return .passThrough
    }

    private func mapEngineAction(_ action: TelexAction, repostOriginalKey: Bool) -> VietnameseSessionAction {
        switch action {
        case .passthrough:
            return .passThrough
        case .none:
            return .consume
        case .replace(let backspaces, let insert):
            return .replace(backspaces: backspaces, insert: insert, repostOriginalKey: repostOriginalKey)
        }
    }

    private func mapBoundaryAction(_ action: TelexAction) -> VietnameseSessionAction {
        switch action {
        case .passthrough, .none:
            return .passThrough
        case .replace(let backspaces, let insert):
            return .replace(backspaces: backspaces, insert: insert, repostOriginalKey: true)
        }
    }
}

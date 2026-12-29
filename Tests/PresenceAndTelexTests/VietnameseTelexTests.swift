import AppKit
import Carbon
import CoreGraphics
import Foundation
import TelexCore
import Testing
@testable import HyperMac

@Suite("VietnameseTelexTests", .serialized)
struct VietnameseTelexTests {
    // Helper simulating a sequence of ASCII keyDowns against an editor string buffer.
    private func simulateTyping(
        _ keys: String,
        config: VietnameseTelexConfig = .default,
        session existingSession: VietnameseTelexSession? = nil
    ) -> (text: String, session: VietnameseTelexSession) {
        var session = existingSession ?? VietnameseTelexSession(config: config)
        var screen = ""
        for ch in keys {
            let keyCode: Int64
            let chars: String
            switch ch {
            case " ":
                keyCode = 49
                chars = " "
            case "\n":
                keyCode = 36
                chars = "\r"
            case "\t":
                keyCode = 48
                chars = "\t"
            case "\u{0008}":
                keyCode = 51
                chars = ""
            case "\u{001B}":
                keyCode = 53
                chars = ""
            default:
                keyCode = 0
                chars = String(ch)
            }

            let action = session.handleKeyDown(
                keyCode: keyCode,
                characters: chars,
                flags: [],
                isAutoRepeat: false
            )
            apply(action: action, keyCode: keyCode, chars: chars, to: &screen)
        }
        return (screen, session)
    }

    private func apply(action: VietnameseSessionAction, keyCode: Int64, chars: String, to screen: inout String) {
        switch action {
        case .passThrough:
            if keyCode == 51 {
                if !screen.isEmpty { screen.removeLast() }
            } else if keyCode == 49 {
                screen.append(" ")
            } else if keyCode == 36 {
                screen.append("\n")
            } else if keyCode == 48 {
                screen.append("\t")
            } else if keyCode != 53 {
                screen.append(chars)
            }
        case .consume:
            break
        case .replace(let backspaces, let insert, let repostOriginalKey):
            for _ in 0..<min(backspaces, screen.count) {
                screen.removeLast()
            }
            screen.append(insert)
            if repostOriginalKey {
                if keyCode == 49 { screen.append(" ") }
                else if keyCode == 36 { screen.append("\n") }
                else if keyCode == 48 { screen.append("\t") }
                else if keyCode != 53 { screen.append(chars) }
            }
        }
    }

    @Test func telexCoreVietnameseWordsAndSentences() {
        let pairs: [(String, String)] = [
            ("Xin chaof Vieetj Nam ", "Xin chào Việt Nam "),
            ("dduwowcj nguwowif thuwowngf ", "được người thường "),
            ("Haf Nooij Ddaf Nawngx Huees Saif Gonf ", "Hà Nội Đà Nẵng Huế Sài Gòn "),
            ("tieengs tieesng nhana dayad ", "tiếng tiếng nhân đây "),
            ("Nguyeenx Traanf Lee Phamj Hoangf Huynhf ", "Nguyễn Trần Lê Phạm Hoàng Huỳnh "),
            ("Ddawsk Lawsk ", "Đắk Lắk "),
            ("chuyeenr thuyeenf quyeenf ", "chuyển thuyền quyền "),
        ]
        for (keys, expected) in pairs {
            let result = simulateTyping(keys).text
            #expect(result == expected, "Expected '\(expected)' for '\(keys)', got '\(result)'")
        }
    }

    @Test func modernVsOldTonePlacement() {
        var modernCfg = VietnameseTelexConfig.default
        modernCfg.modernTone = true
        #expect(simulateTyping("hoaf khoer thuyr nguyj ", config: modernCfg).text == "hoà khoẻ thuỷ nguỵ ")

        var oldCfg = VietnameseTelexConfig.default
        oldCfg.modernTone = false
        #expect(simulateTyping("hoaf khoer thuyr nguyj ", config: oldCfg).text == "hòa khỏe thủy ngụy ")
    }

    @Test func simpleTelexVniQuickTelexAndBrackets() {
        var simpleCfg = VietnameseTelexConfig.default
        simpleCfg.inputMethod = .simpleTelex
        #expect(simulateTyping("w ", config: simpleCfg).text == "w ")
        #expect(simulateTyping("cuw ", config: simpleCfg).text == "cư ")

        var vniCfg = VietnameseTelexConfig.default
        vniCfg.inputMethod = .vni
        #expect(simulateTyping("Vie6t5 Nam ", config: vniCfg).text == "Việt Nam ")
        #expect(simulateTyping("d9u7o7c5 ", config: vniCfg).text == "được ")

        var quickCfg = VietnameseTelexConfig.default
        quickCfg.quickTelex = true
        #expect(simulateTyping("ccao2 ", config: quickCfg).text == "chao2 ")
        #expect(simulateTyping("ccaof ", config: quickCfg).text == "chào ")

        var bracketCfg = VietnameseTelexConfig.default
        bracketCfg.bracketVowels = true
        #expect(simulateTyping("th[ ", config: bracketCfg).text == "thơ ")
        #expect(simulateTyping("t]f ", config: bracketCfg).text == "từ ")
    }

    @Test func smartEnglishAndCodeRestoration() {
        let englishWords = ["google ", "github ", "JavaScript ", "window ", "clear ", "first ", "kids ", "message ", "office "]
        for word in englishWords {
            let result = simulateTyping(word).text
            #expect(result == word, "Expected English word '\(word)' preserved, got '\(result)'")
        }
    }

    @Test func escapeAlwaysPassesThroughAndClearsContext() {
        // #30, #38, #49: Typing `tieengs` then Esc (e.g. Vim insert mode or Screenshot Text cancel)
        // MUST pass Esc through cleanly without reverting `tiếng` back to `tieengs`.
        let step1 = simulateTyping("tieengs")
        #expect(step1.text == "tiếng")
        var session = step1.session
        let escAction = session.handleKeyDown(keyCode: 53, characters: "", flags: [], isAutoRepeat: false)
        #expect(escAction == .passThrough)
        #expect(session.isEmpty)
        // Subsequent typing starts fresh without emitting stale backspaces
        let nextAction = session.handleKeyDown(keyCode: 1, characters: "s", flags: [], isAutoRepeat: false)
        #expect(nextAction == .passThrough)
    }

    @Test func skippedModifiersAutorepeatAndNavigationAlwaysClearContext() {
        // 1. ⌥⌫ mid-word clears context so next 's' passes through instead of replacing deleted text
        var s1 = simulateTyping("hoa").session
        #expect(!s1.isEmpty)
        let r1a = s1.handleKeyDown(keyCode: 51, characters: "", flags: .maskAlternate, isAutoRepeat: false)
        #expect(r1a == .passThrough)
        #expect(s1.isEmpty)
        let r1b = s1.handleKeyDown(keyCode: 1, characters: "s", flags: [], isAutoRepeat: false)
        #expect(r1b == .passThrough)

        // 2. ⌘V mid-word clears context
        var s2 = simulateTyping("hoa").session
        let r2a = s2.handleKeyDown(keyCode: 9, characters: "v", flags: .maskCommand, isAutoRepeat: false)
        #expect(r2a == .passThrough)
        #expect(s2.isEmpty)
        let r2b = s2.handleKeyDown(keyCode: 1, characters: "s", flags: [], isAutoRepeat: false)
        #expect(r2b == .passThrough)

        // 3. Autorepeat Backspace mid-word clears context
        var s3 = simulateTyping("hoa").session
        let r3a = s3.handleKeyDown(keyCode: 51, characters: "", flags: [], isAutoRepeat: true)
        #expect(r3a == .passThrough)
        #expect(s3.isEmpty)
        let r3b = s3.handleKeyDown(keyCode: 1, characters: "s", flags: [], isAutoRepeat: false)
        #expect(r3b == .passThrough)

        // 4. Autorepeat printable letter clears context
        var s4 = simulateTyping("hoa").session
        let r4a = s4.handleKeyDown(keyCode: 0, characters: "a", flags: [], isAutoRepeat: true)
        #expect(r4a == .passThrough)
        #expect(s4.isEmpty)

        // 5. Arrow key / Forward Delete clears context
        var s5 = simulateTyping("hoa").session
        let r5a = s5.handleKeyDown(keyCode: 123, characters: "", flags: [], isAutoRepeat: false)
        #expect(r5a == .passThrough)
        #expect(s5.isEmpty)
    }

    @Test func reopenAllowedAcrossSpaceButNeverAcrossTabOrEnter() {
        // Space inserts text in the same field -> Backspace across Space reopens `hoa`, then `s` -> `hoá`
        let acrossSpace = simulateTyping("hoa \u{0008}s").text
        #expect(acrossSpace == "hoá")

        // Tab switches fields (#46) -> Backspace + `s` in the next field MUST NOT rewrite prior field's `hoa`
        var tabSession = simulateTyping("hoa\t").session
        let tabBs = tabSession.handleKeyDown(keyCode: 51, characters: "", flags: [], isAutoRepeat: false)
        let tabS = tabSession.handleKeyDown(keyCode: 1, characters: "s", flags: [], isAutoRepeat: false)
        #expect(tabBs == .passThrough)
        #expect(tabS == .passThrough)

        // Return/Enter submits or commits (#46) -> Backspace + `s` MUST NOT reopen prior word
        var enterSession = simulateTyping("hoa\n").session
        let enterBs = enterSession.handleKeyDown(keyCode: 51, characters: "", flags: [], isAutoRepeat: false)
        let enterS = enterSession.handleKeyDown(keyCode: 1, characters: "s", flags: [], isAutoRepeat: false)
        #expect(enterBs == .passThrough)
        #expect(enterS == .passThrough)
    }

    @Test func modifierTapDetectorHandlesCtrlShiftWithoutFalseTriggers() {
        let target = VietnameseTelexRules.defaultToggleModifierMask
        let ctrl = CGEventFlags.maskControl.rawValue
        let shift = CGEventFlags.maskShift.rawValue
        let opt = CGEventFlags.maskAlternate.rawValue

        var detector = ModifierTapDetector()
        func step(_ mods: UInt64) -> Bool { detector.handleFlags(mods, target: target) }
        // Quick Ctrl+Shift tap -> fires on release
        #expect(!step(ctrl))
        #expect(!step(ctrl | shift))
        #expect(step(ctrl))
        // Holding Ctrl and tapping Shift again -> fires again
        #expect(!step(ctrl | shift))
        #expect(step(ctrl))
        #expect(!step(0))

        // Ctrl+Shift + normal key (cancel()) -> MUST NOT fire on release
        #expect(!step(ctrl))
        #expect(!step(ctrl | shift))
        detector.cancel()
        #expect(!step(ctrl))
        #expect(!step(0))

        // Extra Option modifier (Ctrl+Shift+Opt) -> MUST NOT fire on release
        #expect(!step(ctrl | shift))
        #expect(!step(ctrl | shift | opt))
        #expect(!step(ctrl | shift))
        #expect(!step(0))

        // Intervening Fn key (Ctrl+Shift+Fn -> release Fn -> release Shift) MUST NOT fire (#102)
        let fn = CGEventFlags.maskSecondaryFn.rawValue
        #expect((VietnameseTelexRules.relevantModifierMask & fn) != 0)
        #expect(!step(ctrl | shift))
        #expect(!step(ctrl | shift | fn))
        #expect(!step(ctrl | shift))
        #expect(!step(ctrl))
        #expect(!step(0))

        // Intervening Caps Lock toggle cancels armed tap (#130), while steady Caps Lock ON still toggles!
        var capsDet = ModifierTapDetector()
        func capsStep(_ mods: UInt64, caps: Bool) -> Bool { capsDet.handleFlags(mods, target: target, capsLockOn: caps) }
        #expect(!capsStep(ctrl | shift, caps: false))
        #expect(!capsStep(ctrl | shift, caps: true)) // toggled Caps Lock -> cancels
        #expect(!capsStep(ctrl, caps: true))
        #expect(!capsStep(0, caps: true))

        // Fresh detector with steady Caps Lock ON from the very first event MUST still toggle
        var steadyCaps = ModifierTapDetector()
        func steadyStep(_ mods: UInt64, caps: Bool) -> Bool { steadyCaps.handleFlags(mods, target: target, capsLockOn: caps) }
        #expect(!steadyStep(ctrl | shift, caps: true))
        #expect(steadyStep(ctrl, caps: true))
    }

    @Test func backspaceUndoesEnglishRestorationAndRespectsFocusChange() {
        // #101: Typing `the test ` restores `test`, and immediate Backspace recovers `tét `
        let restored = simulateTyping("the test ")
        #expect(restored.text == "the test ")
        var session = restored.session
        let undoAction = session.handleKeyDown(keyCode: 51, characters: "", flags: [], isAutoRepeat: false)
        #expect(undoAction == .replace(backspaces: 5, insert: "tét ", repostOriginalKey: false))

        // #100, #106, #116, #125, #126: Focus continuity across boundaries, mid-word, and nil tokens
        let bridge = VietnameseTelexTapBridge()
        bridge.configure(
            config: .default,
            hasInputSourceConflict: false,
            hasExternalAppConflict: false,
            frontmostBundleID: "com.apple.TextEdit"
        )
        // 1. Post-boundary focus change (101 -> 202) discards reopen
        _ = bridge.processKeyEvent(keyCode: 4, characters: "h", flags: [], isAutoRepeat: false, focusedElementToken: 101)
        _ = bridge.processKeyEvent(keyCode: 31, characters: "o", flags: [], isAutoRepeat: false, focusedElementToken: 101)
        _ = bridge.processKeyEvent(keyCode: 0, characters: "a", flags: [], isAutoRepeat: false, focusedElementToken: 101)
        _ = bridge.processKeyEvent(keyCode: 47, characters: ".", flags: [], isAutoRepeat: false, focusedElementToken: 101)
        #expect(bridge.processKeyEvent(keyCode: 51, characters: "", flags: [], isAutoRepeat: false, focusedElementToken: 202) == .passThrough)
        #expect(bridge.processKeyEvent(keyCode: 1, characters: "s", flags: [], isAutoRepeat: false, focusedElementToken: 202) == .passThrough)

        // 2. Post-boundary AX failure (101 -> nil) also discards reopen (#116, #125)
        bridge.clearContext()
        _ = bridge.processKeyEvent(keyCode: 4, characters: "h", flags: [], isAutoRepeat: false, focusedElementToken: 101)
        _ = bridge.processKeyEvent(keyCode: 31, characters: "o", flags: [], isAutoRepeat: false, focusedElementToken: 101)
        _ = bridge.processKeyEvent(keyCode: 0, characters: "a", flags: [], isAutoRepeat: false, focusedElementToken: 101)
        _ = bridge.processKeyEvent(keyCode: 47, characters: ".", flags: [], isAutoRepeat: false, focusedElementToken: 101)
        #expect(bridge.processKeyEvent(keyCode: 51, characters: "", flags: [], isAutoRepeat: false, focusedElementToken: nil) == .passThrough)
        #expect(bridge.processKeyEvent(keyCode: 1, characters: "s", flags: [], isAutoRepeat: false, focusedElementToken: nil) == .passThrough)

        // 3. Mid-word focus change (101 -> 202) resets composition so 's' in field 2 does NOT overwrite (#106, #126)
        bridge.clearContext()
        _ = bridge.processKeyEvent(keyCode: 4, characters: "h", flags: [], isAutoRepeat: false, focusedElementToken: 101)
        _ = bridge.processKeyEvent(keyCode: 31, characters: "o", flags: [], isAutoRepeat: false, focusedElementToken: 101)
        _ = bridge.processKeyEvent(keyCode: 0, characters: "a", flags: [], isAutoRepeat: false, focusedElementToken: 101)
        #expect(bridge.processKeyEvent(keyCode: 1, characters: "s", flags: [], isAutoRepeat: false, focusedElementToken: 202) == .passThrough)

        // 4. Apps without AX focus (nil on every key, e.g. Electron/Ghostty) keep composing `tieengs` -> `tiếng`!
        bridge.clearContext()
        var out = ""
        for ch in "tieengs" {
            let act = bridge.processKeyEvent(keyCode: 0, characters: String(ch), flags: [], isAutoRepeat: false, focusedElementToken: nil)
            apply(action: act, keyCode: 0, chars: String(ch), to: &out)
        }
        #expect(out == "tiếng")

        // 5. Focus change with Backspace as first key resets English context too (#175, #180, #185)
        bridge.clearContext()
        for ch in "the " {
            let kc: Int64 = (ch == " ") ? 49 : 0
            _ = bridge.processKeyEvent(keyCode: kc, characters: String(ch), flags: [], isAutoRepeat: false, focusedElementToken: 101)
        }
        _ = bridge.processKeyEvent(keyCode: 51, characters: "", flags: [], isAutoRepeat: false, focusedElementToken: 202)
        var field2Out = ""
        for ch in "as " {
            let kc: Int64 = (ch == " ") ? 49 : 0
            let act = bridge.processKeyEvent(keyCode: kc, characters: String(ch), flags: [], isAutoRepeat: false, focusedElementToken: 202)
            apply(action: act, keyCode: kc, chars: String(ch), to: &field2Out)
        }
        #expect(field2Out == "á ")

        // 6. Rejected boundary in AX-readable maxlength field discards restore-undo (#187)
        bridge.clearContext()
        bridge.textBeforeCaretProviderOverride = { _ in "the test" } // trailing space was rejected by maxlength
        for ch in "the test " {
            let kc: Int64 = (ch == " ") ? 49 : 0
            _ = bridge.processKeyEvent(keyCode: kc, characters: String(ch), flags: [], isAutoRepeat: false, focusedElementToken: 303)
        }
        #expect(bridge.processKeyEvent(keyCode: 51, characters: "", flags: [], isAutoRepeat: false, focusedElementToken: 303) == .passThrough)

        // 7. Full field ending in "changed " rejects reopening absent word "hoa " (#198, #205)
        bridge.clearContext()
        bridge.textBeforeCaretProviderOverride = { _ in "changed " }
        for ch in "hoa " {
            let kc: Int64 = (ch == " ") ? 49 : 0
            _ = bridge.processKeyEvent(keyCode: kc, characters: String(ch), flags: [], isAutoRepeat: false, focusedElementToken: 304)
        }
        #expect(bridge.processKeyEvent(keyCode: 51, characters: "", flags: [], isAutoRepeat: false, focusedElementToken: 304) == .passThrough)
        #expect(bridge.processKeyEvent(keyCode: 1, characters: "s", flags: [], isAutoRepeat: false, focusedElementToken: 304) == .passThrough)
        bridge.textBeforeCaretProviderOverride = nil
    }

    @Test func autocompleteFixAndUtf16Chunking() {
        // Per-app strategies (including Cốc Cốc #108)
        #expect(VietnameseTelexRules.autocompleteFix(for: "com.google.Chrome") == .nbsp)
        #expect(VietnameseTelexRules.autocompleteFix(for: "com.coccoc.Coccoc") == .nbsp)
        #expect(VietnameseTelexRules.autocompleteFix(for: "com.apple.Safari") == .zwnj)
        #expect(VietnameseTelexRules.autocompleteFix(for: "com.microsoft.Excel") == .quote)
        #expect(VietnameseTelexRules.autocompleteFix(for: "com.apple.Spotlight") == .spotlightAX)
        #expect(VietnameseTelexRules.autocompleteFix(for: "com.mitchellh.ghostty") == .none)
        // HyperMac's own popover / MenuBarDrawerPanel MUST get `.none` even if Chrome is frontmost (#36)
        #expect(VietnameseTelexRules.autocompleteFix(for: "com.google.Chrome", isHyperMacKeyWindow: true) == .none)

        // UTF-16 chunking: 20, 21, 45 units and surrogate pair straddling index 19-20 (#42)
        let exact20 = String(repeating: "a", count: 20)
        #expect(VietnameseTelexRules.chunkUTF16(exact20, maxUnits: 20).map(\.count) == [20])

        let len21 = String(repeating: "a", count: 21)
        #expect(VietnameseTelexRules.chunkUTF16(len21, maxUnits: 20).map(\.count) == [20, 1])

        let len45 = String(repeating: "b", count: 45)
        #expect(VietnameseTelexRules.chunkUTF16(len45, maxUnits: 20).map(\.count) == [20, 20, 5])

        // 19 ASCII units + 1 emoji (2 UTF-16 units) + 2 ASCII units = 23 UTF-16 units
        // Chunk 1 MUST stop at 19 so the surrogate pair stays intact in Chunk 2!
        let straddling = String(repeating: "x", count: 19) + "😀" + "yz"
        let chunks = VietnameseTelexRules.chunkUTF16(straddling, maxUnits: 20)
        #expect(chunks.count == 2)
        #expect(chunks[0].count == 19)
        #expect(chunks[1].count == 4)
        let rebuilt = chunks.map { String(utf16CodeUnits: $0, count: $0.count) }.joined()
        #expect(rebuilt == straddling)
    }

    @Test @MainActor func conflictDetectionForSystemAndExternalIMEs() {
        // Real Carbon TIS constants (#50, #62): kTISTypeKeyboardLayout == "TISTypeKeyboardLayout" (no space!)
        let layoutType = kTISTypeKeyboardLayout as String
        let inputModeType = kTISTypeKeyboardInputMode as String
        #expect(layoutType == "TISTypeKeyboardLayout")
        #expect(!VietnameseTelexRules.isConflictingInputSource(type: layoutType, id: "com.apple.keylayout.ABC"))
        #expect(!VietnameseTelexRules.isConflictingInputSource(type: layoutType, id: "com.apple.keylayout.US"))
        #expect(VietnameseTelexRules.isConflictingInputSource(type: inputModeType, id: "com.apple.inputmethod.VietnameseSimpleTelex"))
        #expect(VietnameseTelexRules.isConflictingInputSource(type: layoutType, id: "com.apple.keylayout.Vietnamese"))
        #expect(VietnameseTelexRules.isConflictingInputSource(type: inputModeType, id: "com.apple.inputmethod.Kotoeri.RomajiTyping.Japanese"))

        // Also validate against live macOS input sources returned by TISCreateInputSourceList
        if let rawList = TISCreateInputSourceList(nil, false)?.takeRetainedValue() as? [TISInputSource] {
            for source in rawList {
                guard let idPtr = TISGetInputSourceProperty(source, kTISPropertyInputSourceID),
                      let typePtr = TISGetInputSourceProperty(source, kTISPropertyInputSourceType) else { continue }
                let id = Unmanaged<CFString>.fromOpaque(idPtr).takeUnretainedValue() as String
                let type = Unmanaged<CFString>.fromOpaque(typePtr).takeUnretainedValue() as String
                if id == "com.apple.keylayout.ABC" || id == "com.apple.keylayout.US" {
                    #expect(!VietnameseTelexRules.isConflictingInputSource(type: type, id: id))
                }
            }
        }

        // Whole-token bundle ID matching (#57): unrelated apps containing "dkey" or "xkey" inside words must NOT match
        #expect(VietnameseTelexRules.detectConflictingIMEApp(runningApps: [
            ("com.opensource.hypermac", "HyperMac"),
            ("com.apple.Safari", "Safari"),
            ("com.apple.CloudKeychainProxy", "CloudKeychainProxy"),
            ("com.example.CommandKey", "CommandKey"),
            ("com.example.SoundKey", "SoundKey"),
            ("com.example.BoxKey", "BoxKey"),
        ]) == nil)
        #expect(VietnameseTelexRules.detectConflictingIMEApp(runningApps: [
            ("com.tuyenvm.OpenKey", "OpenKey"),
        ]) == "OpenKey")
        #expect(VietnameseTelexRules.detectConflictingIMEApp(runningApps: [
            ("com.viettelex.macos", "VietTelex"),
        ]) == "VietTelex")
        #expect(VietnameseTelexRules.detectConflictingIMEApp(runningApps: [
            ("org.unikey.mac", "UniKey"),
        ]) == "UniKey")
        #expect(VietnameseTelexRules.detectConflictingIMEApp(runningApps: [
            ("com.xkey.app", "XKey"),
        ]) == "XKey")
        #expect(VietnameseTelexRules.detectConflictingIMEApp(runningApps: [
            ("com.dkey.mac", "dKey"),
        ]) == "dKey")
    }

    @Test func bridgeBypassesRemoteDesktopClientsAndClearsContextOnConflictToggle() {
        let bridge = VietnameseTelexTapBridge()
        bridge.configure(
            config: .default,
            hasInputSourceConflict: false,
            hasExternalAppConflict: false,
            frontmostBundleID: "com.apple.TextEdit"
        )

        // 1. Remote Desktop / VM clients from ClientPolicy must pass through untouched (#58, #69)
        let remoteClients = [
            "com.microsoft.rdc.macos",
            "com.parallels.desktop.console",
            "com.parallels.macvm",
            "com.utmapp.UTM",
            "com.utmapp.utm", // case-insensitive check
            "com.vmware.fusion",
            "com.apple.ScreenSharing",
            "com.teamviewer.TeamViewer",
            "com.google.Chrome.app.cmkncekebbebpfilplodngbpllndjkfo",
        ]
        for bid in remoteClients {
            bridge.updateFrontmostBundleID(bid)
            for ch in ["t", "h", "u", "w"] {
                let action = bridge.processKeyEvent(keyCode: 0, characters: ch, flags: [], isAutoRepeat: false)
                #expect(action == .passThrough, "Expected passthrough in \(bid) for '\(ch)'")
            }
        }

        // Ordinary Chrome tab is NOT remote desktop, but Chrome Remote Desktop URL tab IS (#82, #97)
        #expect(!VietnameseTelexRules.isRemoteDesktopClient("com.google.Chrome"))
        let crdURL = URL(string: "https://remotedesktop.google.com/access/session/abc")!
        let crdCorpURL = URL(string: "https://remotedesktop.corp.google.com/session")!
        let crdExtURL = URL(string: "chrome-extension://inomeogfingihgjfjlpeplalcfajhgai/index.html")!
        let normalURL = URL(string: "https://docs.google.com/document/d/123")!
        #expect(VietnameseTelexRules.isRemoteDesktopClient("com.google.Chrome", focusedURL: crdURL))
        #expect(VietnameseTelexRules.isRemoteDesktopClient("com.microsoft.edgemac", focusedURL: crdCorpURL))
        #expect(VietnameseTelexRules.isRemoteDesktopClient("com.google.Chrome", focusedURL: crdExtURL))
        #expect(!VietnameseTelexRules.isRemoteDesktopClient("com.google.Chrome", focusedURL: normalURL))

        bridge.updateFrontmostBundleID("com.google.Chrome")
        for ch in ["t", "h", "u", "w"] {
            let action = bridge.processKeyEvent(keyCode: 0, characters: ch, flags: [], isAutoRepeat: false, focusedURL: crdURL)
            #expect(action == .passThrough, "Expected passthrough in Chrome Remote Desktop tab for '\(ch)'")
        }

        // Non-activating panel (Spotlight / HyperMac Drawer) keeps Vietnamese typing even when RDP is frontmost (#87, #98)
        bridge.updateFrontmostBundleID("com.microsoft.rdc.macos")
        _ = bridge.processKeyEvent(keyCode: 17, characters: "t", flags: [], isAutoRepeat: false, bundleID: "com.apple.Spotlight")
        _ = bridge.processKeyEvent(keyCode: 4, characters: "h", flags: [], isAutoRepeat: false, bundleID: "com.apple.Spotlight")
        _ = bridge.processKeyEvent(keyCode: 32, characters: "u", flags: [], isAutoRepeat: false, bundleID: "com.apple.Spotlight")
        let spotlightAction = bridge.processKeyEvent(keyCode: 13, characters: "w", flags: [], isAutoRepeat: false, bundleID: "com.apple.Spotlight")
        #expect(spotlightAction == .replace(backspaces: 1, insert: "ư", repostOriginalKey: false))

        // Secure Input transitions clear stale composition & recover V/E status (#83, #99)
        bridge.updateFrontmostBundleID("com.apple.TextEdit")
        _ = bridge.processKeyEvent(keyCode: 4, characters: "h", flags: [], isAutoRepeat: false)
        _ = bridge.processKeyEvent(keyCode: 31, characters: "o", flags: [], isAutoRepeat: false)
        _ = bridge.processKeyEvent(keyCode: 0, characters: "a", flags: [], isAutoRepeat: false)
        bridge.configure(config: .default, hasInputSourceConflict: false, hasExternalAppConflict: false, isSecureInputBlocked: true)
        bridge.configure(config: .default, hasInputSourceConflict: false, hasExternalAppConflict: false, isSecureInputBlocked: false)
        #expect(bridge.processKeyEvent(keyCode: 1, characters: "s", flags: [], isAutoRepeat: false) == .passThrough)

        // 2. Entering & leaving an external IME conflict MUST clear stale composition (#68)
        bridge.updateFrontmostBundleID("com.apple.TextEdit")
        _ = bridge.processKeyEvent(keyCode: 4, characters: "h", flags: [], isAutoRepeat: false)
        _ = bridge.processKeyEvent(keyCode: 31, characters: "o", flags: [], isAutoRepeat: false)
        _ = bridge.processKeyEvent(keyCode: 0, characters: "a", flags: [], isAutoRepeat: false)

        // External IME launches -> conflict becomes true
        bridge.configure(config: .default, hasInputSourceConflict: false, hasExternalAppConflict: true)
        #expect(bridge.processKeyEvent(keyCode: 7, characters: "X", flags: [], isAutoRepeat: false) == .passThrough)

        // External IME quits -> conflict becomes false; typing 's' MUST pass through, NOT overwrite 'X' with 'á'
        bridge.configure(config: .default, hasInputSourceConflict: false, hasExternalAppConflict: false)
        #expect(bridge.processKeyEvent(keyCode: 1, characters: "s", flags: [], isAutoRepeat: false) == .passThrough)

        // Same rule for input-source conflict toggle
        bridge.clearContext()
        _ = bridge.processKeyEvent(keyCode: 4, characters: "h", flags: [], isAutoRepeat: false)
        _ = bridge.processKeyEvent(keyCode: 31, characters: "o", flags: [], isAutoRepeat: false)
        _ = bridge.processKeyEvent(keyCode: 0, characters: "a", flags: [], isAutoRepeat: false)
        bridge.configure(config: .default, hasInputSourceConflict: true, hasExternalAppConflict: false)
        bridge.configure(config: .default, hasInputSourceConflict: false, hasExternalAppConflict: false)
        #expect(bridge.processKeyEvent(keyCode: 1, characters: "s", flags: [], isAutoRepeat: false) == .passThrough)

        // flagsChanged immediately clears isSecureInputBlocked and allows ⌃⇧ toggle (#117)
        final class FlagBox: @unchecked Sendable {
            private let lock = NSLock()
            var cleared = 0
            var toggled = 0
            func incCleared() { lock.lock(); cleared += 1; lock.unlock() }
            func incToggled() { lock.lock(); toggled += 1; lock.unlock() }
            func snapshot() -> (Int, Int) { lock.lock(); defer { lock.unlock() }; return (cleared, toggled) }
        }
        let fbox = FlagBox()
        bridge.configure(
            config: .default,
            hasInputSourceConflict: false,
            hasExternalAppConflict: false,
            isSecureInputBlocked: true,
            onToggleVietnamese: { fbox.incToggled() },
            onSecureInputCleared: { fbox.incCleared() }
        )
        bridge.handleFlagsChanged(flags: [.maskControl, .maskShift])
        bridge.handleFlagsChanged(flags: [.maskControl])
        let snap = fbox.snapshot()
        #expect(snap.0 >= 1)
        #expect(snap.1 == 1)
    }

    @Test func extractWebAreaURLFiltersDescendantLinksAndHandlesDeepTreesAndTimeouts() {
        // #115, #129: Descendant AXLink with unrelated AXURL MUST NOT hide enclosing AXWebArea's CRD URL,
        // and trees deeper than 12 hops MUST still reach AXWebArea; AX errors report traversalComplete == false.
        final class FakeNode {
            let role: String?
            let url: URL?
            let parent: FakeNode?
            let failRole: Bool
            init(role: String?, url: URL? = nil, parent: FakeNode? = nil, failRole: Bool = false) {
                self.role = role; self.url = url; self.parent = parent; self.failRole = failRole
            }
        }
        let crdURL = URL(string: "https://remotedesktop.google.com/access/session/1")!
        let decoyLinkURL = URL(string: "https://example.com/help")!
        let appNode = FakeNode(role: "AXApplication")
        let webArea = FakeNode(role: "AXWebArea", url: crdURL, parent: appNode)
        var cursor = webArea
        for _ in 0..<48 {
            cursor = FakeNode(role: "AXGroup", parent: cursor)
        }
        let linkNode = FakeNode(role: "AXLink", url: decoyLinkURL, parent: cursor)

        let res = VietnameseTelexTapBridge.extractWebAreaURL(
            startingAt: linkNode,
            roleOf: { ($0.role, !$0.failRole) },
            urlOf: { ($0.url, true) },
            parentOf: { ($0.parent, true) }
        )
        #expect(res.url == crdURL)
        #expect(res.traversalComplete == true)

        let timedOut = FakeNode(role: nil, failRole: true)
        let failedRes = VietnameseTelexTapBridge.extractWebAreaURL(
            startingAt: timedOut,
            roleOf: { ($0.role, !$0.failRole) },
            urlOf: { ($0.url, true) },
            parentOf: { ($0.parent, true) }
        )
        #expect(failedRes.url == nil)
        #expect(failedRes.traversalComplete == false)

        // Normal browser / Excel / Rider composition MUST survive transient nil focus mid-word (#191, #194)
        let bridge = VietnameseTelexTapBridge()
        bridge.configure(config: .default, hasInputSourceConflict: false, hasExternalAppConflict: false, frontmostBundleID: "com.microsoft.Excel")
        _ = bridge.processKeyEvent(keyCode: 17, characters: "t", flags: [], isAutoRepeat: false, bundleID: "com.microsoft.Excel", focusedElementToken: 10)
        _ = bridge.processKeyEvent(keyCode: 34, characters: "i", flags: [], isAutoRepeat: false, bundleID: "com.microsoft.Excel", focusedElementToken: 10)
        _ = bridge.processKeyEvent(keyCode: 14, characters: "e", flags: [], isAutoRepeat: false, bundleID: "com.microsoft.Excel", focusedElementToken: 10)
        // Transient nil focusedElementToken mid-word
        let secondE = bridge.processKeyEvent(keyCode: 14, characters: "e", flags: [], isAutoRepeat: false, bundleID: "com.microsoft.Excel", focusedElementToken: nil)
        #expect(secondE == .replace(backspaces: 1, insert: "ê", repostOriginalKey: false))
        _ = bridge.processKeyEvent(keyCode: 45, characters: "n", flags: [], isAutoRepeat: false, bundleID: "com.microsoft.Excel", focusedElementToken: 10)
        _ = bridge.processKeyEvent(keyCode: 5, characters: "g", flags: [], isAutoRepeat: false, bundleID: "com.microsoft.Excel", focusedElementToken: 10)
        let toneS = bridge.processKeyEvent(keyCode: 1, characters: "s", flags: [], isAutoRepeat: false, bundleID: "com.microsoft.Excel", focusedElementToken: 10)
        #expect(toneS == .replace(backspaces: 3, insert: "ếng", repostOriginalKey: false))
    }

    @Test @MainActor func disabledAndShortcutKeysSkipTargetResolutionAndSiblingFieldsHaveDistinctIdentities() {
        // #107, #114, #128: Disabled/English/Cmd-shortcut keys MUST NOT invoke focusedTargetResolverOverride
        let bridge = VietnameseTelexTapBridge()
        var resolveCount = 0
        bridge.focusedTargetResolverOverride = {
            resolveCount += 1
            return FocusedTargetSnapshot(identity: .testToken(1), bundleID: "com.google.Chrome")
        }
        let fakeProxy = OpaquePointer(bitPattern: 1)!
        let aDown = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)!
        var aChar: [UniChar] = [97]
        aDown.keyboardSetUnicodeString(stringLength: 1, unicodeString: &aChar)

        var disabledCfg = VietnameseTelexConfig.default
        disabledCfg.isFeatureEnabled = false
        bridge.configure(config: disabledCfg, hasInputSourceConflict: false, hasExternalAppConflict: false, frontmostBundleID: "com.google.Chrome")
        _ = bridge.handleKeyDown(proxy: fakeProxy, event: aDown)
        #expect(resolveCount == 0)

        var engCfg = VietnameseTelexConfig.default
        engCfg.isVietnameseEnabled = false
        bridge.configure(config: engCfg, hasInputSourceConflict: false, hasExternalAppConflict: false, frontmostBundleID: "com.google.Chrome")
        _ = bridge.handleKeyDown(proxy: fakeProxy, event: aDown)
        #expect(resolveCount == 0)

        bridge.configure(config: .default, hasInputSourceConflict: false, hasExternalAppConflict: false, frontmostBundleID: "com.google.Chrome")
        let cmdC = CGEvent(keyboardEventSource: nil, virtualKey: 8, keyDown: true)!
        cmdC.flags = .maskCommand
        _ = bridge.handleKeyDown(proxy: fakeProxy, event: cmdC)
        #expect(resolveCount == 0)

        // Sibling NSTextFields sharing one NSWindow field editor MUST produce distinct identities (#116)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        let f1 = NSTextField(frame: NSRect(x: 10, y: 10, width: 80, height: 22))
        let f2 = NSTextField(frame: NSRect(x: 10, y: 40, width: 80, height: 22))
        window.contentView?.addSubview(f1)
        window.contentView?.addSubview(f2)
        window.makeFirstResponder(f1)
        let id1 = VietnameseTelexTapBridge.responderIdentity(for: window)
        window.makeFirstResponder(f2)
        let id2 = VietnameseTelexTapBridge.responderIdentity(for: window)
        #expect(id1 != id2)
    }

    @Test @MainActor func closedPopoverDetectsSecureInputDuringActiveComposition() async {
        // #127: Typing 'hoa' with popover closed arms Secure Input polling so entering Secure Input
        // without a click or app switch clears composition before subsequent 's'.
        let suite = "com.opensource.hypermac.tests.securepoll.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        var securePID: pid_t? = nil
        let bridge = VietnameseTelexTapBridge()
        let mgr = VietnameseTelexManager(
            store: UserDefaultsVietnameseTelexConfigStore(suiteName: suite),
            bridge: bridge,
            isAccessibilityGrantedProvider: { true },
            isTapActiveProvider: { true },
            inputSourceProvider: { (kTISTypeKeyboardLayout as String, "com.apple.keylayout.ABC", "ABC") },
            runningAppsProvider: { [] },
            secureInputPIDProvider: { securePID }
        )
        defer { mgr.stop() }
        mgr.refreshStatus()
        #expect(mgr.status == .activeVietnamese)

        _ = bridge.processKeyEvent(keyCode: 4, characters: "h", flags: [], isAutoRepeat: false)
        _ = bridge.processKeyEvent(keyCode: 31, characters: "o", flags: [], isAutoRepeat: false)
        _ = bridge.processKeyEvent(keyCode: 0, characters: "a", flags: [], isAutoRepeat: false)
        #expect(bridge.hasActiveCompositionOrArmedTap == true)

        // refreshStatus() without Secure Input MUST keep active composition alive (#190, #204)
        mgr.refreshStatus()
        #expect(bridge.hasActiveCompositionOrArmedTap == true)

        // Enter Secure Input while popover remains closed
        securePID = 99999
        for _ in 0..<15 {
            if case .secureInputBlocked = mgr.status { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        #expect(mgr.status == .secureInputBlocked(appName: "PID 99999"))

        // Leave Secure Input -> composition MUST have been cleared so 's' passes through!
        securePID = nil
        mgr.refreshStatus()
        #expect(mgr.status == .activeVietnamese)
        #expect(bridge.processKeyEvent(keyCode: 1, characters: "s", flags: [], isAutoRepeat: false) == .passThrough)
    }

    @Test func userDefaultsTelexConfigStoreRoundTrip() {
        let suite = "com.opensource.hypermac.tests.telex.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = UserDefaultsVietnameseTelexConfigStore(suiteName: suite)
        #expect(store.loadConfig() == .default)

        let custom = VietnameseTelexConfig(
            isFeatureEnabled: false,
            isVietnameseEnabled: false,
            inputMethod: .vni,
            modernTone: false,
            freeMarking: false,
            smartEnglishRestore: false,
            quickTelex: true,
            bracketVowels: true,
            fixAutocomplete: false,
            toggleHotkeyEnabled: false
        )
        store.saveConfig(custom)
        #expect(store.loadConfig() == custom)
    }

    @Test @MainActor func telexManagerReflectsConflictAndAccessibilityTransitions() {
        let suite = "com.opensource.hypermac.tests.telexmgr.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        var axGranted = false
        var tapActive = false
        var tisID: String? = "com.apple.inputmethod.VietnameseSimpleTelex"
        var tisType: String? = kTISTypeKeyboardInputMode as String
        var apps: [(String?, String?)] = []
        var menuBarCalls = 0

        let bridge = VietnameseTelexTapBridge()
        let mgr = VietnameseTelexManager(
            store: UserDefaultsVietnameseTelexConfigStore(suiteName: suite),
            bridge: bridge,
            isAccessibilityGrantedProvider: { axGranted },
            isTapActiveProvider: { tapActive },
            inputSourceProvider: { (tisType, tisID, tisID) },
            runningAppsProvider: { apps },
            secureInputPIDProvider: { nil }
        )
        mgr.onMenuBarUpdate = { menuBarCalls += 1 }

        // Missing Accessibility -> needsAccessibility, no menu bar badge
        mgr.refreshStatus()
        #expect(mgr.status == .needsAccessibility)
        #expect(mgr.menuBarBadge == nil)

        // Grant AX + tap while macOS VietnameseSimpleTelex is active -> conflictingInputSource + pass-through!
        axGranted = true
        tapActive = true
        mgr.refreshStatus()
        #expect(mgr.status == .conflictingInputSource(name: "com.apple.inputmethod.VietnameseSimpleTelex"))
        #expect(mgr.menuBarBadge == nil)
        #expect(bridge.processKeyEvent(keyCode: 0, characters: "a", flags: [], isAutoRepeat: false) == .passThrough)

        // Switch macOS input source to ABC using real Carbon constant -> activeVietnamese + badge "V"
        tisType = kTISTypeKeyboardLayout as String
        tisID = "com.apple.keylayout.ABC"
        mgr.refreshStatus()
        #expect(mgr.status == .activeVietnamese)
        #expect(mgr.menuBarBadge == "V")
        #expect(menuBarCalls >= 2)
        // Verify typing actually transforms `a`, `a` -> `â`
        #expect(bridge.processKeyEvent(keyCode: 0, characters: "a", flags: [], isAutoRepeat: false) == .passThrough)
        #expect(bridge.processKeyEvent(keyCode: 0, characters: "a", flags: [], isAutoRepeat: false) == .replace(backspaces: 1, insert: "â", repostOriginalKey: false))

        // External IME launches -> conflictingExternalApp + pass-through
        apps = [("com.xkey.app", "XKey")]
        mgr.refreshStatus()
        #expect(mgr.status == .conflictingExternalApp(name: "XKey"))
        #expect(mgr.menuBarBadge == nil)

        // Quit external IME -> resumes activeVietnamese, toggle -> activeEnglish ("E")
        apps = []
        mgr.refreshStatus()
        #expect(mgr.status == .activeVietnamese)
        mgr.toggleVietnameseMode()
        #expect(mgr.status == .activeEnglish)
        #expect(mgr.menuBarBadge == "E")

        // Revoke Accessibility while popover closed -> needsAccessibility + menuBarBadge nil
        axGranted = false
        tapActive = false
        mgr.refreshStatus()
        #expect(mgr.status == .needsAccessibility)
        #expect(mgr.menuBarBadge == nil)
    }

    @Test @MainActor func keyInterceptorRoutingCancelsModTapAndPreservesScreenshotEscape() {
        final class CounterBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func inc() { lock.lock(); value += 1; lock.unlock() }
            func get() -> Int { lock.lock(); defer { lock.unlock() }; return value }
        }
        let toggleCounter = CounterBox()
        let savedConfig = gShortcutConfiguration
        let savedScreenshot = gIsScreenshotActive
        let savedEditing = gIsScreenshotEditingText
        let savedWindowSnap = gIsWindowSnapEnabled
        let savedShortcutOverride = gShortcutPerformOverride
        var performedActions: [ShortcutAction] = []
        gShortcutPerformOverride = { action in performedActions.append(action) }
        defer {
            gShortcutConfiguration = savedConfig
            gIsScreenshotActive = savedScreenshot
            gIsScreenshotEditingText = savedEditing
            gIsWindowSnapEnabled = savedWindowSnap
            gShortcutPerformOverride = savedShortcutOverride
            VietnameseTelexTapBridge.shared.configure(
                config: .default,
                hasInputSourceConflict: false,
                hasExternalAppConflict: false
            )
            VietnameseTelexTapBridge.shared.forget()
        }

        VietnameseTelexTapBridge.shared.configure(
            config: .default,
            hasInputSourceConflict: false,
            hasExternalAppConflict: false,
            onToggleVietnamese: { toggleCounter.inc() }
        )
        VietnameseTelexTapBridge.shared.forget()

        let fakeProxy = OpaquePointer(bitPattern: 1)!

        // 1. Ctrl+Shift+K bound to Maximize must NOT toggle V/E on modifier release (#7, #10, #22)
        gIsWindowSnapEnabled = true
        gShortcutConfiguration.bindings[.maximize] = [ShortcutBinding(40, [.maskControl, .maskShift])]
        let ctrlShift = CGEvent(keyboardEventSource: nil, virtualKey: 56, keyDown: false)!
        ctrlShift.flags = [.maskControl, .maskShift]
        _ = eventTapCallback(proxy: fakeProxy, type: .flagsChanged, event: ctrlShift, refcon: nil)

        let kEvent = CGEvent(keyboardEventSource: nil, virtualKey: 40, keyDown: true)!
        kEvent.flags = [.maskControl, .maskShift]
        let kResult = eventTapCallback(proxy: fakeProxy, type: .keyDown, event: kEvent, refcon: nil)
        #expect(kResult == nil) // consumed by HyperMac shortcut

        let releaseShift = CGEvent(keyboardEventSource: nil, virtualKey: 56, keyDown: false)!
        releaseShift.flags = [.maskControl]
        _ = eventTapCallback(proxy: fakeProxy, type: .flagsChanged, event: releaseShift, refcon: nil)
        #expect(toggleCounter.get() == 0)

        // 2. Clean Ctrl+Shift tap without intervening key DOES toggle V/E
        let releaseAll = CGEvent(keyboardEventSource: nil, virtualKey: 59, keyDown: false)!
        releaseAll.flags = []
        _ = eventTapCallback(proxy: fakeProxy, type: .flagsChanged, event: releaseAll, refcon: nil)
        _ = eventTapCallback(proxy: fakeProxy, type: .flagsChanged, event: ctrlShift, refcon: nil)
        _ = eventTapCallback(proxy: fakeProxy, type: .flagsChanged, event: releaseShift, refcon: nil)
        #expect(toggleCounter.get() == 1)

        // 3. Screenshot Text Tool: Esc MUST pass through to cancel AnnotationTextView (#38, #49)
        gIsScreenshotActive = true
        gIsScreenshotEditingText = true
        let escEvent = CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: true)!
        let escResult = eventTapCallback(proxy: fakeProxy, type: .keyDown, event: escEvent, refcon: nil)
        #expect(escResult != nil)

        // 4. Synthetic-tagged events bypass without suppressing real user events (#45)
        let synthEvent = CGEvent(keyboardEventSource: nil, virtualKey: 8, keyDown: true)!
        synthEvent.flags = .maskCommand
        synthEvent.setIntegerValueField(.eventSourceUserData, value: kHyperMacSyntheticEventMarker)
        let synthResult = eventTapCallback(proxy: fakeProxy, type: .keyDown, event: synthEvent, refcon: nil)
        #expect(synthResult != nil)
    }
}

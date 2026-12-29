import Carbon
import CryptoKit
import Foundation
import Testing
@testable import HyperMac

@Suite("ForkIntegrationRegressionTests")
struct ForkIntegrationRegressionTests {
    @Test func forkVersionHardwareDeviceIDAndTelexPresenceSymbolsValidate() throws {
        // AppVersion strictly validates bundle identity and non-empty version
        #expect(AppVersion.current == "2.0.7")
        #expect(AppVersion.resolve(bundleIdentifier: "com.apple.dt.xctest.tool", infoDictionary: ["CFBundleShortVersionString": "27.3"]) == "2.0.7")
        #expect(AppVersion.resolve(bundleIdentifier: "com.opensource.hypermac", infoDictionary: ["CFBundleShortVersionString": "  "]) == "2.0.7")
        #expect(AppVersion.resolve(bundleIdentifier: "com.opensource.hypermac", infoDictionary: ["CFBundleShortVersionString": "2.1.0"]) == "2.1.0")

        // HardwareDeviceID preserves exact 64-char SHA-256 hex derivation for existing encrypted clipboard vaults
        let deviceID = HardwareDeviceID.current()
        #expect(deviceID.count == 64)
        #expect(deviceID.allSatisfy { $0.isHexDigit })

        // Verify a vault sealed with the pre-refactor formula ("hypermac-vault-wrap-v1:\(deviceID):\(uid):\(user)")
        // decrypts seamlessly via HardwareWrappedVaultKeyProvider + ClipboardCryptoVault
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("hm-vault-compat-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let masterKey = SymmetricKey(size: .bits256)
        let uidMaterial = "\(getuid()):\(NSUserName())"
        let ikm = SymmetricKey(data: Data("hypermac-vault-wrap-v1:\(deviceID):\(uidMaterial)".utf8))
        let wrapKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: ikm,
            salt: Data("com.opensource.hypermac.clipvault.wrap".utf8),
            info: Data("aes256-key-wrap".utf8),
            outputByteCount: 32
        )
        let rawMaster = masterKey.withUnsafeBytes { Data($0) }
        let sealed = try AES.GCM.seal(rawMaster, using: wrapKey, authenticating: Data("vault:master_key".utf8))
        var blob = Data([0x48, 0x4D, 0x4B, 0x31]) // "HMK1"
        blob.append(sealed.combined!)
        try blob.write(to: tmpDir.appendingPathComponent(".hm_vault.key"))

        let provider = HardwareWrappedVaultKeyProvider(baseDirectory: tmpDir)
        let unwrapped = try #require(provider.loadKey())
        #expect(unwrapped.withUnsafeBytes { Data($0) } == rawMaster)

        let vault = ClipboardCryptoVault(baseDirectory: tmpDir, keyProvider: provider)
        let item = ClipItem(type: .text, title: "Legacy Item", detail: "compat", plainText: "legacy-clipboard-item")
        try vault.saveIndexSync([item])
        let loaded = try vault.loadIndexSync()
        #expect(loaded.count == 1)
        #expect(loaded.first?.plainText == "legacy-clipboard-item")

        #expect(!VietnameseTelexRules.isConflictingInputSource(type: kTISTypeKeyboardLayout as String, id: "com.apple.keylayout.ABC"))
        #expect(VietnameseTelexRules.isRemoteDesktopClient("com.microsoft.rdc.macos"))
        #expect(PresenceLockMigration.legacyBundleIdentifier == "com.local.PresenceLock")
    }
}

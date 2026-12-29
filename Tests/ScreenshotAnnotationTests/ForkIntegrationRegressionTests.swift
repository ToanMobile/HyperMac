import Carbon
import CryptoKit
import Foundation
import IOKit
import Testing
@testable import HyperMac

@Suite("ForkIntegrationRegressionTests")
struct ForkIntegrationRegressionTests {
    private static func independentLegacyDeviceID() -> String? {
        let service = IOServiceGetMatchingService(
            kIOMainPortDefault,
            IOServiceMatching("IOPlatformExpertDevice")
        )
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let cfVal = IORegistryEntryCreateCFProperty(
            service,
            kIOPlatformUUIDKey as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue(),
              let raw = (cfVal as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        let digest = SHA256.hash(data: Data("hypermac-v2:\(raw)".utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    @Test func forkVersionHardwareDeviceIDAndTelexPresenceSymbolsValidate() throws {
        // AppVersion strictly validates bundle identity and non-empty version
        #expect(AppVersion.current == "2.0.7")
        #expect(AppVersion.resolve(bundleIdentifier: "com.apple.dt.xctest.tool", infoDictionary: ["CFBundleShortVersionString": "27.3"]) == "2.0.7")
        #expect(AppVersion.resolve(bundleIdentifier: "com.opensource.hypermac", infoDictionary: ["CFBundleShortVersionString": "  "]) == "2.0.7")
        #expect(AppVersion.resolve(bundleIdentifier: "com.opensource.hypermac", infoDictionary: ["CFBundleShortVersionString": "2.1.0"]) == "2.1.0")

        // Known pre-refactor SHA-256 vector for "hypermac-v2:TEST-UUID-1234" (#386)
        #expect(HardwareDeviceID.derive(rawUUID: "TEST-UUID-1234") == "cb25b833eaa5e6d96e21051e1100281a406160e9e939fcab30719fa752e50864")

        // Independently derive legacy device ID from IOKit IOPlatformUUID (does NOT call HardwareDeviceID.current())
        let legacyDeviceID = try #require(Self.independentLegacyDeviceID())
        #expect(HardwareDeviceID.current() == legacyDeviceID)
        #expect(legacyDeviceID.count == 64)
        #expect(legacyDeviceID.allSatisfy { $0.isHexDigit })

        // Verify a vault sealed with the independently derived pre-refactor formula decrypts via HardwareWrappedVaultKeyProvider
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("hm-vault-compat-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let masterKey = SymmetricKey(size: .bits256)
        let uidMaterial = "\(getuid()):\(NSUserName())"
        let ikm = SymmetricKey(data: Data("hypermac-vault-wrap-v1:\(legacyDeviceID):\(uidMaterial)".utf8))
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

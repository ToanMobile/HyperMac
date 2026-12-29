import Carbon
import Foundation
import Testing
@testable import HyperMac

@Suite("ForkIntegrationRegressionTests")
struct ForkIntegrationRegressionTests {
    @Test func forkManifestAndTelexPresenceSymbolsExistAndValidate() {
        #expect(UpdateManager.currentVersion == "2.0.7")
        #expect(UpdateManager.validatedForkURL("https://github.com/ToanMobile/HyperMac/releases/download/v2.0.7/HyperMac.zip") != nil)
        #expect(UpdateManager.validatedForkURL("https://github.com/mrgoose000000-gif/HyperMac/releases/download/v2.0.7/HyperMac.zip") == nil)
        #expect(!VietnameseTelexRules.isConflictingInputSource(type: kTISTypeKeyboardLayout as String, id: "com.apple.keylayout.ABC"))
        #expect(VietnameseTelexRules.isRemoteDesktopClient("com.microsoft.rdc.macos"))
        #expect(PresenceLockMigration.legacyBundleIdentifier == "com.local.PresenceLock")
    }
}

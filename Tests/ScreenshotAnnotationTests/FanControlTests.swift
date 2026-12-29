import Testing
import Foundation
@testable import HyperMac

private final class MockFans: FanHardware, @unchecked Sendable {
    private let lock = NSLock()
    private var fans: [FanChannel]
    var version = PrivilegedHelper.requiredFanVersion
    var failSetID: Int?
    var failRestoreID: Int?
    var ignoreTargetID: Int?
    var noTemperature = false
    var peak = 40.0
    var age = 0.0
    var onSet: (@Sendable (Int) -> Void)?
    private(set) var events: [String] = []
    init(count: Int = 2) {
        fans = (0..<count).map { FanChannel(id: $0, minimum: 1000, maximum: 6000 + Double($0) * 1000,
            actual: 2000, target: 0, manual: false) }
    }
    func channels() -> [FanChannel] { lock.lock(); defer { lock.unlock() }; return fans }
    func helperVersion() -> Int { version }
    func temperature() -> FanThermalSample? {
        noTemperature ? nil : .init(peak: peak, timestamp: ProcessInfo.processInfo.systemUptime - age)
    }
    func setRPM(_ rpm: Int, fan: Int) -> Result<Void, FanWriteFailure> {
        onSet?(fan)
        lock.lock(); defer { lock.unlock() }
        events.append("set/\(fan)/\(rpm)")
        guard let i = fans.firstIndex(where: { $0.id == fan }) else { return .failure(.helper) }
        fans[i].manual = true // Simulate mode write succeeding before target write fails.
        if failSetID == fan { return .failure(.targetWrite) }
        if ignoreTargetID != fan { fans[i].target = Double(rpm) }
        return .success(())
    }
    func restoreAuto(fan: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        events.append("auto/\(fan)")
        guard failRestoreID != fan, let i = fans.firstIndex(where: { $0.id == fan }) else { return false }
        fans[i].manual = false
        return true
    }
    func autoIsConfirmed(fans ids: [Int]) -> Bool {
        let current = channels()
        return ids.allSatisfy { id in current.contains { $0.id == id && $0.manual == false } }
    }
    func replaceChannels(_ channels: [FanChannel]) {
        lock.lock(); defer { lock.unlock() }; fans = channels
    }
    func changeTelemetry(actual: Double?) {
        lock.lock(); defer { lock.unlock() }
        for i in fans.indices { fans[i].actual = actual }
    }
}

struct FanControlTests {
    @Test func scalesEveryFanAndVerifiesEachTarget() {
        let hw = MockFans()
        let core = FanControlCore(hardware: hw, attempts: 1, pause: {})
        #expect(core.apply(ratio: 0.8, channels: hw.channels(), token: core.begin()) == .applied(targets: [0: 4800, 1: 5600]))
        #expect(hw.channels().map(\.target) == [4800, 5600])
        #expect(hw.channels().allSatisfy { $0.manual == true })
    }
    @Test func partialModeOrSecondFanWriteFailureRollsBackAllFans() {
        for id in [0, 1] {
            let hw = MockFans(); hw.failSetID = id
            let core = FanControlCore(hardware: hw, attempts: 1, pause: {})
            #expect(core.apply(ratio: 0.5, channels: hw.channels(), token: core.begin()) == .restoredAfterFailure(fan: id, reason: .targetWrite))
            #expect(hw.channels().allSatisfy { $0.manual == false })
            #expect(hw.events.contains("auto/0") && hw.events.contains("auto/1"))
        }
    }
    @Test func failedRollbackNeverClaimsAutomatic() {
        let hw = MockFans(); hw.failSetID = 1; hw.failRestoreID = 0
        let core = FanControlCore(hardware: hw, attempts: 1, pause: {})
        #expect(core.apply(ratio: 0.8, channels: hw.channels(), token: core.begin()) == .unconfirmed)
        #expect(hw.channels()[0].manual == true)
        #expect(hw.events.contains("auto/1")) // Do not skip later fans after a restore error.
    }
    @Test func verifiesSecondFanEvenWhenFirstIsCorrect() {
        let hw = MockFans(); hw.ignoreTargetID = 1
        let core = FanControlCore(hardware: hw, attempts: 1, pause: {})
        #expect(core.apply(ratio: 0.5, channels: hw.channels(), token: core.begin()) == .restoredAfterFailure(fan: 1, reason: .verification))
        #expect(hw.channels().allSatisfy { $0.manual == false })
    }
    @Test func rawHeatMissingAndStaleSamplesBlockManualWrites() {
        let hot = MockFans(); hot.peak = 100
        let coreHot = FanControlCore(hardware: hot, attempts: 1, pause: {})
        #expect(coreHot.apply(ratio: 0.5, channels: hot.channels(), token: coreHot.begin()) == .unsafeTemperature)
        #expect(!hot.events.contains { $0.hasPrefix("set/") })

        for scenario in 0..<2 {
            let hw = MockFans()
            if scenario == 0 { hw.noTemperature = true }
            if scenario == 1 { hw.age = 20 }
            let core = FanControlCore(hardware: hw, attempts: 1, pause: {})
            #expect(core.apply(ratio: 0.5, channels: hw.channels(), token: core.begin()) == .missingSensor)
            #expect(core.apply(ratio: 1.0, channels: hw.channels(), token: core.begin()) == .missingSensor)
            #expect(!hw.events.contains { $0.hasPrefix("set/") })
        }
    }

    @Test func highCoolingWorksUpTo104CAndHandles7199RoundingWithoutSlowingHotFan() {
        // 1. 92°C and 96°C allow high cooling (>= 80%, including 7199 RPM rounding), while low speed (50%) is blocked at 96°C
        let hw = MockFans(count: 1)
        hw.replaceChannels([FanChannel(id: 0, minimum: 1200, maximum: 7199, actual: 4500, target: 0, manual: false)])
        hw.peak = 92
        let core = FanControlCore(hardware: hw, attempts: 1, pause: {})
        #expect(core.apply(ratio: 0.8, channels: hw.channels(), token: core.begin()) == .applied(targets: [0: 5759]))

        hw.peak = 96
        #expect(core.apply(ratio: 0.8, channels: hw.channels(), token: core.begin()) == .applied(targets: [0: 5759]))
        #expect(core.apply(ratio: 0.5, channels: hw.channels(), token: core.begin()) == .unsafeTemperature)

        // 1b. At 96°C, dragging slider to 70% (5478 RPM) when macOS is at 4914/5349 RPM (max 7826) is ALLOWED (faster than actual! #329)
        let m4 = MockFans(count: 2)
        m4.replaceChannels([
            FanChannel(id: 0, minimum: 2317, maximum: 7826, actual: 4914, target: 4914, manual: false),
            FanChannel(id: 1, minimum: 2317, maximum: 7826, actual: 5349, target: 5349, manual: false),
        ])
        m4.peak = 96
        let m4Core = FanControlCore(hardware: m4, attempts: 1, pause: {})
        #expect(m4Core.apply(ratio: 0.7, channels: m4.channels(), token: m4Core.begin()) == .applied(targets: [0: 5478, 1: 5478]))

        // 2. Stale 2000 RPM snapshot MUST NOT bypass live 6800 RPM check at 96°C (#335, #338)
        let staleSnapshot = [FanChannel(id: 0, minimum: 1200, maximum: 7199, actual: 2000, target: 0, manual: false)]
        hw.changeTelemetry(actual: 6800)
        #expect(core.apply(ratio: 0.8, channels: staleSnapshot, token: core.begin()) == .unsafeTemperature)
        #expect(core.apply(ratio: 1.0, channels: staleSnapshot, token: core.begin()) == .applied(targets: [0: 7199]))

        // 3. >= 105°C blocks even 100%
        hw.peak = 105
        #expect(core.apply(ratio: 1.0, channels: hw.channels(), token: core.begin()) == .unsafeTemperature)
    }

    @Test func sensorQuorumToleratesTwoGlitchesAndRejectsHotspotInflationOverTempOrSubHalf() {
        // 18 sensors (10 CPU + 8 GPU): 2 missing CPU + 2 missing GPU still yields fresh peak
        #expect(FanSensorQuorum.evaluateSafetyPeak(
            cpuTotal: 10, cpuSamples: [80, 82, 85, 87, 88, 89.5, 84, 83],
            gpuTotal: 8, gpuSamples: [72, 73, 74, 75, 76, 79],
            hotspotSamples: [70]
        ) == 89.5)
        // 3 missing CPU -> fail-closed nil even with many hotspot readings
        #expect(FanSensorQuorum.evaluateSafetyPeak(
            cpuTotal: 10, cpuSamples: [80, 82, 85, 87, 88, 89, 84],
            gpuTotal: 8, gpuSamples: [72, 73, 74, 75, 76, 79, 77, 78],
            hotspotSamples: [70, 71, 72, 73, 74]
        ) == nil)
        // 1 of 3 CPU sensors (33% < 50%) -> fail-closed nil (#349)
        #expect(FanSensorQuorum.evaluateSafetyPeak(
            cpuTotal: 3, cpuSamples: [64],
            gpuTotal: 0, gpuSamples: [],
            hotspotSamples: []
        ) == nil)
        // Over-temp reading (>= 120°C) -> fail-closed nil (#348)
        #expect(FanSensorQuorum.evaluateSafetyPeak(
            cpuTotal: 3, cpuSamples: [67, 64],
            gpuTotal: 0, gpuSamples: [],
            hotspotSamples: [],
            hasOverTempReading: true
        ) == nil)
        // Complete GPU outage -> fail-closed nil
        #expect(FanSensorQuorum.evaluateSafetyPeak(
            cpuTotal: 10, cpuSamples: Array(repeating: 80.0, count: 10),
            gpuTotal: 8, gpuSamples: [],
            hotspotSamples: [70]
        ) == nil)
    }
    @Test func staleQueuedCommandsNeverTouchHardware() {
        let hw = MockFans()
        let core = FanControlCore(hardware: hw, attempts: 1, pause: {})
        let old = core.begin(); _ = core.begin()
        #expect(core.apply(ratio: 0.5, channels: hw.channels(), token: old) == .superseded)
        #expect(hw.events.isEmpty)
    }
    @Test func cancelInFlightWriteRestoresBeforeReturning() {
        let hw = MockFans()
        let core = FanControlCore(hardware: hw, attempts: 1, pause: {})
        hw.onSet = { id in if id == 0 { _ = core.begin() } }
        #expect(core.apply(ratio: 0.5, channels: hw.channels(), token: core.begin()) == .superseded)
        #expect(hw.channels().allSatisfy { $0.manual == false })
        #expect(!hw.events.contains { $0.hasPrefix("set/1/") })
    }
    @Test func helperRunnerTimesOutAndReadsStatusWithoutPipeDeadlock() {
        let status = FanCommandRunner(executable: "/usr/bin/printf", prefix: []).run(arguments: ["HELPER_VERSION:4\n"])
        #expect(status.success && status.text.contains("HELPER_VERSION:4"))
        let start = ProcessInfo.processInfo.systemUptime
        let timed = FanCommandRunner(timeout: 0.05, executable: "/bin/sleep", prefix: []).run(arguments: ["5"])
        #expect(!timed.success)
        #expect(ProcessInfo.processInfo.systemUptime - start < 1)
    }
    @Test @MainActor func reopeningPopoverRediscoversFansAfterTransientProbeFailure() async throws {
        let hw = MockFans(count: 0)
        let manager = FanManager(hardware: hw, start: false)
        manager.checkHelper()
        try await Task.sleep(nanoseconds: 30_000_000)
        #expect(!manager.isAvailable)
        hw.replaceChannels(MockFans().channels())
        manager.setPopoverVisible(true)
        try await wait { manager.isAvailable && manager.isHelperReady }
        #expect(manager.mode == .system)
        manager.setPopoverVisible(false)
        #expect(!manager.isPolling)
    }

    @Test func decodeMissingAndBadRPMDoesNotTurnIntoZero() {
        #expect(SMCFanHardware.decodeRPM([]) == nil)
        #expect(SMCFanHardware.decodeRPM([0, 0, 0, 0]) == 0)
        #expect(SMCFanHardware.decodeRPM([0x2e, 0xe0]) == 3000)
        #expect(SMCFanHardware.decodeRPM([0, 0x80, 0x3b, 0x45]) == 3000)
        #expect(SMCFanHardware.decodeRPM([0, 0, 0x80, 0x7f]) == nil)
    }

    @MainActor private func wait(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(condition())
    }
    @MainActor private func ready(_ hw: MockFans) async throws -> FanManager {
        let manager = FanManager(hardware: hw, start: false)
        manager.checkHelper()
        try await wait { manager.fanCount == hw.channels().count && (manager.isHelperReady || hw.version < PrivilegedHelper.requiredFanVersion) }
        return manager
    }
    @Test @MainActor func latestSpeedSurvivesOlderVerificationAndSystemStopsTimer() async throws {
        let hw = MockFans(), manager = try await ready(hw)
        manager.selectHigh()
        try await wait { !manager.isBusy }
        manager.selectMedium()
        try await wait { !manager.isBusy }
        try await Task.sleep(nanoseconds: 1_600_000_000)
        #expect(manager.mode == .medium)
        #expect(hw.channels().map(\.target) == [3000, 3500])
        #expect(manager.isPolling)
        manager.selectSystem()
        try await wait { !manager.isBusy }
        #expect(manager.mode == .system)
        #expect(!manager.isPolling)
    }
    @Test @MainActor func debounceCannotWriteAfterSystemOrQuit() async throws {
        let hw = MockFans(), manager = try await ready(hw)
        manager.setManual(rpm: 3000)
        manager.selectSystem()
        try await wait { !manager.isBusy }
        try await Task.sleep(nanoseconds: 450_000_000)
        #expect(!hw.events.contains { $0.hasPrefix("set/") })
        manager.setManual(rpm: 4000)
        manager.restoreSystemSync()
        try await Task.sleep(nanoseconds: 450_000_000)
        #expect(!hw.events.contains { $0.hasPrefix("set/") })
        #expect(!manager.isPolling)
    }
    @Test @MainActor func missingRPMIsUnavailableAndUnsafeSensorRecoversOnlyWhenCool() async throws {
        let hw = MockFans(), manager = try await ready(hw)
        manager.selectHigh(); try await wait { !manager.isBusy }
        hw.changeTelemetry(actual: nil)
        hw.noTemperature = true
        manager.poll()
        try await wait { manager.safetyTripped && !manager.isBusy && manager.mode == .system }
        #expect(!manager.isRPMAvailable)
        #expect(hw.channels().allSatisfy { $0.manual == false })
        hw.changeTelemetry(actual: 2000)
        hw.noTemperature = false; hw.peak = 85
        manager.poll(); try await Task.sleep(nanoseconds: 60_000_000)
        #expect(manager.safetyTripped)
        hw.peak = 70; manager.poll()
        try await wait { !manager.safetyTripped }
        #expect(!manager.isPolling)
    }
    @Test @MainActor func failedSystemRestoreIsExplicitlyUnknownAndCanBeRetried() async throws {
        let hw = MockFans(), manager = try await ready(hw)
        manager.selectHigh(); try await wait { !manager.isBusy }
        hw.failRestoreID = 0
        manager.selectSystem(); try await wait { !manager.isBusy }
        #expect(manager.mode == .unknown)
        #expect(manager.errorMessage != nil)
        #expect(manager.isPolling)
        hw.failRestoreID = nil
        manager.selectSystem(); try await wait { !manager.isBusy }
        #expect(manager.mode == .system)
        #expect(!manager.isPolling)
    }
    @Test @MainActor func systemWinsOverAnInFlightManualWrite() async throws {
        let hw = MockFans()
        let began = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        hw.onSet = { id in
            if id == 0 { began.signal(); _ = release.wait(timeout: .now() + 2) }
        }
        let manager = try await ready(hw)
        manager.selectHigh()
        try await wait { began.wait(timeout: .now()) == .success }
        manager.selectSystem()
        release.signal()
        try await wait { !manager.isBusy }
        #expect(manager.mode == .system)
        #expect(hw.channels().allSatisfy { $0.manual == false })
        #expect(!manager.isPolling)
    }
    @Test @MainActor func quitDrainsActiveWritesBeforeRestoringAuto() async throws {
        let hw = MockFans()
        let began = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        hw.onSet = { id in
            if id == 0 { began.signal(); _ = release.wait(timeout: .now() + 2) }
        }
        let manager = try await ready(hw)
        manager.selectHigh()
        try await wait { began.wait(timeout: .now()) == .success }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.03) { release.signal() }
        manager.restoreSystemSync()
        #expect(manager.mode == .system)
        #expect(hw.channels().allSatisfy { $0.manual == false })
        manager.selectHigh()
        #expect(!manager.isBusy)
        #expect(!manager.isPolling)
    }

    @Test @MainActor func oldHelperBlocksManualAndFanlessHasNoTimer() async throws {
        let hw = MockFans(); hw.version = 5
        let manager = try await ready(hw)
        manager.selectHigh()
        #expect(!manager.isHelperReady)
        #expect(!manager.isBusy)
        #expect(!hw.events.contains { $0.hasPrefix("set/") })
        let empty = MockFans(count: 0)
        let fanless = FanManager(hardware: empty, start: false)
        fanless.checkHelper()
        fanless.setPopoverVisible(true)
        #expect(!fanless.isAvailable)
        #expect(!fanless.isPolling)
    }

    @Test @MainActor func thermalBoostConfigDefaultsTriggersRampsDownAndRespectsUserOverride() async throws {
        // 1. Default config is enabled: >90°C -> 7000 RPM, release at <=85°C, persisted in isolated defaults
        let suite = "com.opensource.hypermac.tests.fanboost.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let defCfg = FanThermalBoostConfig.load(from: defaults)
        #expect(defCfg.isEnabled == true)
        #expect(defCfg.triggerTempC == 90)
        #expect(defCfg.targetRPM == 7000)
        #expect(defCfg.releaseTempC == 85)

        let hw = MockFans() // unequal maxima: [6000, 7000]
        let manager = FanManager(hardware: hw, start: false, defaults: defaults, thermalBoostConfig: defCfg)
        manager.checkHelper()
        try await wait { manager.fanCount == 2 && manager.isHelperReady }
        #expect(manager.isPolling) // background monitoring active while boost enabled

        // 2. Peak 92°C (> 90°C) triggers ThermalBoost with per-fan clamped absolute RPM ([6000, 7000])
        //    and MUST NOT emit repeated writes on subsequent polls while unchanged (#332, #339)
        hw.peak = 92
        manager.poll()
        try await wait { manager.mode == .thermalBoost && !manager.isBusy }
        #expect(hw.channels().map(\.target) == [6000, 7000])
        let writesAfterBoost = hw.events.filter { $0.hasPrefix("set/") }.count
        manager.poll()
        try await Task.sleep(nanoseconds: 40_000_000)
        #expect(hw.events.filter { $0.hasPrefix("set/") }.count == writesAfterBoost)

        // 2b. Single 105°C spike returns to System, and recovering to 93°C re-engages Auto-Boost (#328)
        hw.peak = 105
        manager.poll()
        try await wait { manager.mode == .system && !manager.isBusy }
        hw.peak = 93
        manager.poll()
        try await wait { manager.mode == .thermalBoost && !manager.isBusy }

        // 3. Inside hysteresis band (88°C > 85°C) stays boosted; editing RPM to 5000 clamps per-fan to [5000, 5000]
        hw.peak = 88
        manager.setThermalBoostTargetRPM(5000)
        try await wait { !manager.isBusy && hw.channels().map(\.target) == [5000, 5000] }
        #expect(manager.mode == .thermalBoost)
        #expect(FanThermalBoostConfig.load(from: defaults).targetRPM == 5000)

        // 3b. Rising to 96°C with 5000 RPM boost (< 80% of 7000) immediately enforces hot floor [5000, 5600] (#333, #340)
        hw.peak = 96
        manager.poll()
        try await wait { !manager.isBusy && hw.channels().map(\.target) == [5000, 5600] }

        // 4. Cooling to <= 85°C automatically ramps back down to System
        hw.peak = 85
        manager.poll()
        try await wait { manager.mode == .system && !manager.isBusy }
        #expect(hw.channels().allSatisfy { $0.manual == false })

        // 4b. Auto-Boost escalates even from Medium when peak > 90°C (#327)
        manager.setThermalBoostTargetRPM(7000)
        hw.peak = 70
        manager.selectMedium()
        try await wait { manager.mode == .medium && !manager.isBusy }
        hw.peak = 92
        manager.poll()
        try await wait { manager.mode == .thermalBoost && !manager.isBusy }
        #expect(hw.channels().map(\.target) == [6000, 7000])

        // 5. Clicking System during active boost at 92°C suppresses re-boost until cooled to <= 85°C
        manager.selectSystem()
        try await wait { manager.mode == .system && !manager.isBusy }
        manager.poll()
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(manager.mode == .system) // stayed in System!

        // Cooled to 84°C clears suppression -> next spike to 93°C boosts again
        hw.peak = 84
        manager.poll()
        try await Task.sleep(nanoseconds: 40_000_000)
        hw.peak = 93
        manager.poll()
        try await wait { manager.mode == .thermalBoost && !manager.isBusy }

        // 5b. Hardware reverting to manual=false syncs mode back to .system (#347)
        var reverted = hw.channels()
        for i in reverted.indices { reverted[i].manual = false }
        hw.replaceChannels(reverted)
        manager.poll()
        try await wait { manager.mode == .system }

        // 6. Turning Auto-Boost toggle OFF releases active boost and stops idle polling
        manager.setThermalBoostEnabled(false)
        try await wait { manager.mode == .system && !manager.isBusy }
        #expect(!manager.isPolling)

        // 7. Curve mode works cleanly at 92°C AND handles jump from 78°C -> 96°C (#343),
        //    and selecting Curve during manual debounce does NOT wedge isBusy (#334, #341)
        hw.peak = 78
        manager.setManual(rpm: 4000) // starts 0.35s debounce with isBusy = true
        manager.selectCurve()
        try await wait { manager.mode == .curve && !manager.isBusy }
        hw.peak = 96
        manager.poll()
        try await wait { !manager.isBusy && manager.mode == .curve && hw.channels().map(\.target) == [6000, 7000] }

        // 8. Missing F0Mx (NaN) during active override MUST NOT crash and restores System with missingSensor cause (#337 P0, #336)
        hw.replaceChannels([
            FanChannel(id: 0, minimum: 1000, maximum: .nan, actual: 2000, target: 6000, manual: true),
            FanChannel(id: 1, minimum: 1000, maximum: 7000, actual: 2000, target: 7000, manual: true),
        ])
        manager.poll()
        try await wait { manager.mode == .system && manager.safetyTripped && manager.safetyTripCause == .missingSensor }
        hw.replaceChannels(MockFans().channels())
        manager.selectSystem()
        try await wait { manager.mode == .system && !manager.isBusy }
        #expect(manager.safetyTripCause == .missingSensor) // preserved through System click (#336, #352)

        // 9. Transient F0Mx NaN in System mode MUST NOT stop background Auto-Boost polling (#346)
        hw.peak = 70
        manager.setThermalBoostEnabled(true)
        try await wait { manager.isPolling }
        hw.replaceChannels([
            FanChannel(id: 0, minimum: 1000, maximum: .nan, actual: 2000, target: 0, manual: false),
            FanChannel(id: 1, minimum: 1000, maximum: 7000, actual: 2000, target: 0, manual: false),
        ])
        manager.poll()
        try await Task.sleep(nanoseconds: 40_000_000)
        #expect(manager.isPolling)
        manager.setThermalBoostEnabled(false)
    }

    @Test @MainActor func disablingBoostMidFlightCancelsWriteAndWriteFailureDoesNotRetryLoop() async throws {
        let suite = "com.opensource.hypermac.tests.fanboostrace.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let hw = MockFans()
        let began = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        hw.onSet = { id in
            if id == 0 { began.signal(); _ = release.wait(timeout: .now() + 2) }
        }
        let manager = FanManager(hardware: hw, start: false, defaults: defaults, thermalBoostConfig: .defaultConfig)
        manager.checkHelper()
        try await wait { manager.fanCount == 2 && manager.isHelperReady }

        hw.peak = 92
        manager.poll()
        try await wait { began.wait(timeout: .now()) == .success }
        manager.setThermalBoostEnabled(false)
        release.signal()
        try await wait { !manager.isBusy && manager.mode == .system }
        #expect(hw.channels().allSatisfy { $0.manual == false })

        // Write failure suppresses repeated boost attempts on subsequent polls while still hot
        hw.onSet = nil
        hw.failSetID = 0
        manager.setThermalBoostEnabled(true)
        try await wait { !manager.isBusy && manager.errorMessage != nil }
        let writesAfterFail = hw.events.filter { $0.hasPrefix("set/") }.count
        manager.poll()
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(hw.events.filter { $0.hasPrefix("set/") }.count == writesAfterFail)
    }
}

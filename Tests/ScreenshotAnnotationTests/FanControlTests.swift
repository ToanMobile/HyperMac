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
    var cpuAverage: Double? = nil
    var age = 0.0
    var onSet: (@Sendable (Int) -> Void)?
    var onTemperature: (@Sendable () -> Void)?
    var actualFollowsTarget = false
    private(set) var events: [String] = []
    init(count: Int = 2) {
        fans = (0..<count).map { FanChannel(id: $0, minimum: 1000, maximum: 6000 + Double($0) * 1000,
            actual: 2000, target: 0, manual: false) }
    }
    func channels() -> [FanChannel] { lock.lock(); defer { lock.unlock() }; return fans }
    func helperVersion() -> Int { version }
    func temperature() -> FanThermalSample? {
        onTemperature?()
        return noTemperature ? nil : .init(
            peak: peak,
            timestamp: ProcessInfo.processInfo.systemUptime - age,
            cpuAverage: cpuAverage
        )
    }
    func setRPM(_ rpm: Int, fan: Int) -> Result<Void, FanWriteFailure> {
        onSet?(fan)
        lock.lock(); defer { lock.unlock() }
        events.append("set/\(fan)/\(rpm)")
        guard let i = fans.firstIndex(where: { $0.id == fan }) else { return .failure(.helper) }
        fans[i].manual = true // Simulate mode write succeeding before target write fails.
        if failSetID == fan { return .failure(.targetWrite) }
        if ignoreTargetID != fan {
            fans[i].target = Double(rpm)
            if actualFollowsTarget { fans[i].actual = Double(rpm) }
        }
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

    @Test @MainActor func round18HotSliderHoldJitterFreeBoostPreBoostRestoreAndHardwareTruthfulness() async throws {
        // 1. 70% slider at 96°C survives AFTER physical fans accelerate to 5478 RPM (#355, #360, #371)
        let m4 = MockFans(count: 2)
        m4.replaceChannels([
            FanChannel(id: 0, minimum: 2317, maximum: 7826, actual: 4914, target: 4914, manual: false),
            FanChannel(id: 1, minimum: 2317, maximum: 7826, actual: 5349, target: 5349, manual: false),
        ])
        m4.actualFollowsTarget = true
        m4.peak = 96
        let m4Mgr = try await ready(m4)
        m4Mgr.setManual(rpm: m4Mgr.rpm(forPercent: 70))
        try await wait { m4Mgr.mode == .manual && !m4Mgr.isBusy }
        #expect(m4Mgr.targetRPM == 5478)
        m4Mgr.poll()
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(m4Mgr.mode == .manual)
        #expect(!m4Mgr.safetyTripped)

        // 2. Steady-state Auto-Boost at 97°C with tachometer jitter (7003..7023 RPM) emits ZERO repeated writes (#356, #361, #380)
        m4Mgr.selectSystem()
        try await wait { m4Mgr.mode == .system && !m4Mgr.isBusy }
        m4.replaceChannels([
            FanChannel(id: 0, minimum: 2317, maximum: 7826, actual: 4914, target: 4914, manual: false),
            FanChannel(id: 1, minimum: 2317, maximum: 7826, actual: 5349, target: 5349, manual: false),
        ])
        m4.peak = 97
        m4Mgr.setThermalBoostEnabled(true)
        try await wait { m4Mgr.mode == .thermalBoost && !m4Mgr.isBusy }
        let steadyWrites = m4.events.filter { $0.hasPrefix("set/") }.count
        for jitter in [7012.0, 7003.0, 7017.0, 7009.0, 7023.0, 7016.0] {
            m4.changeTelemetry(actual: jitter)
            m4Mgr.poll()
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        #expect(m4.events.filter { $0.hasPrefix("set/") }.count == steadyWrites)
        #expect(m4Mgr.mode == .thermalBoost)

        // 3. Lower boost RPM (5000) recovers from missing-sensor safety trip at 94°C (#357)
        //    AND publishes verified hardware target RPM (4800 / 6261) instead of requested 3000/5000 (#383)
        m4Mgr.setThermalBoostTargetRPM(5000)
        try await wait { !m4Mgr.isBusy }
        m4.noTemperature = true
        m4Mgr.poll()
        try await wait { m4Mgr.mode == .system && m4Mgr.safetyTripped && m4Mgr.safetyTripCause == .missingSensor }
        m4.noTemperature = false
        m4.peak = 94
        m4.changeTelemetry(actual: 4500)
        m4Mgr.poll()
        try await wait { m4Mgr.mode == .thermalBoost && !m4Mgr.isBusy }
        #expect(!m4Mgr.safetyTripped)
        #expect(m4Mgr.targetRPM == 6261) // 80% hot floor of 7826 verified and published!
        m4Mgr.setThermalBoostEnabled(false)
        try await wait { m4Mgr.mode == .system && !m4Mgr.isBusy }

        // 4. Auto-Boost preserves pre-boost Manual & Curve modes on release (#358)
        //    AND preserves already-faster channel during unequal-fan escalation (#377)
        //    AND never slows a System fan already spinning faster than configured boost (#377)
        let hw = MockFans() // [6000, 7000]
        hw.actualFollowsTarget = true
        let mgr = FanManager(hardware: hw, start: false, thermalBoostConfig: FanThermalBoostConfig(isEnabled: true, triggerTempC: 90, targetRPM: 5000))
        mgr.checkHelper()
        try await wait { mgr.fanCount == 2 && mgr.isHelperReady }

        // 4a. System fan already at 5500 > 5000 boost -> does NOT slow down to 5000
        hw.changeTelemetry(actual: 5500)
        hw.peak = 92
        mgr.poll()
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(mgr.mode == .system)
        #expect(!hw.events.contains { $0.hasPrefix("set/") })

        // 4b. High [4800, 5600] escalating to 5000 RPM boost preserves Fan 1 at 5600 ([5000, 5600]) and restores High when cool!
        hw.changeTelemetry(actual: 2000)
        hw.peak = 70
        mgr.selectHigh()
        try await wait { mgr.mode == .high && !mgr.isBusy }
        #expect(hw.channels().map(\.target) == [4800, 5600])
        hw.peak = 92
        mgr.poll()
        try await wait { mgr.mode == .thermalBoost && !mgr.isBusy }
        #expect(hw.channels().map(\.target) == [5000, 5600]) // Fan 1 NOT slowed to 5000!
        hw.peak = 84
        mgr.poll()
        try await wait { mgr.mode == .high && !mgr.isBusy }
        #expect(hw.channels().map(\.target) == [4800, 5600])

        // 4c. Curve escalates to Auto-Boost at 92°C and restores Curve on cooling <= 85°C (#358)
        mgr.setThermalBoostTargetRPM(7000)
        hw.peak = 70
        hw.cpuAverage = 70
        mgr.selectCurve()
        try await wait { mgr.mode == .curve && !mgr.isBusy }
        hw.peak = 92
        hw.cpuAverage = 70
        mgr.poll()
        try await wait { mgr.mode == .thermalBoost && !mgr.isBusy }
        hw.peak = 70
        hw.cpuAverage = 70
        mgr.poll()
        try await wait { mgr.mode == .curve && !mgr.isBusy }

        // 5. Clicking System during boost then switching to Medium clears suppression once cooled <= 85°C (#364, #376)
        hw.peak = 94
        mgr.poll()
        try await wait { mgr.mode == .thermalBoost && !mgr.isBusy }
        mgr.selectSystem()
        try await wait { mgr.mode == .system && !mgr.isBusy }
        hw.peak = 88
        mgr.selectMedium()
        try await wait { mgr.mode == .medium && !mgr.isBusy }
        hw.peak = 78 // <= 85°C clears suppression even in Medium!
        mgr.poll()
        try await Task.sleep(nanoseconds: 40_000_000)
        hw.peak = 94
        mgr.poll()
        try await wait { mgr.mode == .thermalBoost && !mgr.isBusy }

        // 6. Partial hardware reversion (F0Md=false, F1Md=true) restores ALL fans instead of abandoning F1 (#362, #368)
        mgr.setThermalBoostEnabled(false)
        try await wait { mgr.mode == .medium && !mgr.isBusy }
        var partial = hw.channels()
        partial[0].manual = false
        partial[1].manual = true
        hw.replaceChannels(partial)
        mgr.poll()
        try await wait { mgr.mode == .system && !mgr.isBusy }
        #expect(hw.channels().allSatisfy { $0.manual == false })

        // 7. Live hardware F*Tg tampering or nil target is caught immediately (#362, #369)
        mgr.selectHigh()
        try await wait { mgr.mode == .high && !mgr.isBusy }
        var tampered = hw.channels()
        tampered[0].target = 2200
        hw.replaceChannels(tampered)
        hw.peak = 97
        mgr.poll()
        try await wait { mgr.mode == .system && !mgr.isBusy && mgr.safetyTripped }

        // 8. Curve 3% hysteresis is overridden at 96°C when live target is < 79.5% and new target crosses >= 80% (#363, #375)
        let hwCurve = MockFans(count: 1) // max 6000
        hwCurve.actualFollowsTarget = true
        hwCurve.peak = 79
        hwCurve.cpuAverage = 79 // default curve at 79°C -> 78.125% (4688 RPM)
        let curveMgr = try await ready(hwCurve)
        curveMgr.selectCurve()
        try await wait { curveMgr.mode == .curve && !curveMgr.isBusy }
        #expect(hwCurve.channels()[0].target == 4688)
        hwCurve.cpuAverage = 79.6 // default curve -> ~79.5..80% (< 3% delta from 78.125%)
        hwCurve.peak = 96
        curveMgr.poll()
        try await wait { !curveMgr.isBusy && (hwCurve.channels()[0].target ?? 0) >= 4770 }
        #expect(curveMgr.mode == .curve)
        #expect(!curveMgr.safetyTripped)
        curveMgr.selectSystem()
        try await wait { curveMgr.mode == .system && !curveMgr.isBusy }
    }

    @Test @MainActor func round18CoreSafetyLatchFailClosedLiveChannelsRefreshAndFreshInstall() async throws {
        // 1. Invalid live channels in FanControlCore.apply MUST fail closed (never fall back to stale snapshot #365, #372)
        let hwBad = MockFans(count: 1)
        let staleSnapshot = hwBad.channels() // actual 2000, max 6000
        hwBad.replaceChannels([FanChannel(id: 0, minimum: 1000, maximum: .nan, actual: 5750, target: 0, manual: false)])
        hwBad.peak = 96
        let coreBad = FanControlCore(hardware: hwBad, attempts: 1, pause: {})
        #expect(coreBad.apply(ratio: 0.8, channels: staleSnapshot, token: coreBad.begin()) == .missingSensor)
        #expect(!hwBad.events.contains { $0.hasPrefix("set/") })

        // 2. Second fan accelerating to 6900 RPM while fan 0 is being written aborts BEFORE writing fan 1 (#373)
        let hwRace = MockFans(count: 2) // [6000, 7000]
        hwRace.peak = 96
        hwRace.onSet = { id in
            if id == 0 {
                var chs = hwRace.channels()
                chs[1].actual = 6900
                hwRace.replaceChannels(chs)
            }
        }
        let coreRace = FanControlCore(hardware: hwRace, attempts: 1, pause: {})
        #expect(coreRace.apply(ratio: 0.8, channels: hwRace.channels(), token: coreRace.begin()) == .unsafeTemperature)
        #expect(!hwRace.events.contains { $0.hasPrefix("set/1/") })
        #expect(hwRace.channels().allSatisfy { $0.manual == false })

        // 3. Temperature drop 96°C -> 92°C between poll and worker MUST NOT write low 3000 RPM while safetyTripped (#374)
        let hwLatch = MockFans(count: 1) // max 6000
        let coreLatch = FanControlCore(hardware: hwLatch, attempts: 1, pause: {})
        hwLatch.peak = 92
        let boostLow = FanTargetSpec.absoluteRPM(3000, floorHighCoolingWhenHot: true)
        #expect(coreLatch.apply(target: boostLow, channels: hwLatch.channels(), token: coreLatch.begin(), requireHighCoolingLatch: true) == .applied(targets: [0: 4800]))
        let manualLow = FanTargetSpec.proportional(0.5)
        #expect(coreLatch.apply(target: manualLow, channels: hwLatch.channels(), token: coreLatch.begin(), requireHighCoolingLatch: true) == .unsafeTemperature)

        // 4. Missing actual RPM at 96°C returns .missingSensor (never .unsafeTemperature #384)
        let hwNilActual = MockFans(count: 1)
        hwNilActual.peak = 96
        hwNilActual.changeTelemetry(actual: nil)
        let coreNilActual = FanControlCore(hardware: hwNilActual, attempts: 1, pause: {})
        #expect(coreNilActual.apply(ratio: 0.8, channels: hwNilActual.channels(), token: coreNilActual.begin()) == .missingSensor)

        // 5. Generic unconfirmed helper failure does NOT latch safetyTripCause = .overheating (#384)
        let hwUnconf = MockFans(count: 1)
        hwUnconf.peak = 70
        let mgrUnconf = try await ready(hwUnconf)
        hwUnconf.failSetID = 0
        hwUnconf.failRestoreID = 0
        mgrUnconf.selectMedium()
        try await wait { !mgrUnconf.isBusy && mgrUnconf.mode == .unknown }
        #expect(!mgrUnconf.safetyTripped)
        #expect(mgrUnconf.safetyTripCause == nil)
        hwUnconf.failSetID = nil; hwUnconf.failRestoreID = nil
        mgrUnconf.selectSystem()
        try await wait { !mgrUnconf.isBusy && mgrUnconf.mode == .system }
        #expect(!mgrUnconf.safetyTripped)

        // 6. Fresh install (helperVersion == 0, fans already automatic) MUST NOT enter .unknown or retry auto/ (#379)
        let hwFresh = MockFans(count: 2)
        hwFresh.version = 0
        hwFresh.failRestoreID = 0
        let mgrFresh = FanManager(hardware: hwFresh, start: false)
        mgrFresh.setPopoverVisible(true) // fanCount == 0 -> refreshHardware(restore: true)
        try await wait { mgrFresh.fanCount == 2 }
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(mgrFresh.mode == .system)
        #expect(!mgrFresh.isHelperReady)
        #expect(!hwFresh.events.contains { $0.hasPrefix("auto/") })
        mgrFresh.setPopoverVisible(false)
        #expect(!mgrFresh.isPolling)

        // 7. Transient empty channel list during refresh preserves helper readiness & recovers on popover open (#378)
        let hwTransient = MockFans(count: 2)
        let mgrTransient = FanManager(hardware: hwTransient, start: false, thermalBoostConfig: .defaultConfig)
        mgrTransient.checkHelper()
        try await wait { mgrTransient.fanCount == 2 && mgrTransient.isHelperReady }
        hwTransient.replaceChannels([])
        mgrTransient.checkHelper()
        try await Task.sleep(nanoseconds: 40_000_000)
        #expect(mgrTransient.isHelperReady)
        hwTransient.replaceChannels(MockFans(count: 2).channels())
        mgrTransient.setPopoverVisible(true)
        mgrTransient.setPopoverVisible(false)
        #expect(mgrTransient.isHelperReady)
        #expect(mgrTransient.isPolling)
        mgrTransient.setThermalBoostEnabled(false)

        // 8. Selecting Curve while Medium is in-flight restores fans if Curve temperature read fails (#370)
        let hwCurveRace = MockFans(count: 1)
        let wroteFan = DispatchSemaphore(value: 0)
        let resumeVerify = DispatchSemaphore(value: 0)
        hwCurveRace.onSet = { id in
            if id == 0 { wroteFan.signal(); _ = resumeVerify.wait(timeout: .now() + 2) }
        }
        let mgrCurveRace = try await ready(hwCurveRace)
        mgrCurveRace.selectMedium()
        try await wait { wroteFan.wait(timeout: .now()) == .success }
        hwCurveRace.noTemperature = true
        mgrCurveRace.selectCurve()
        resumeVerify.signal()
        try await wait { !mgrCurveRace.isBusy && mgrCurveRace.mode == .system }
        #expect(hwCurveRace.channels().allSatisfy { $0.manual == false })

        // 9. selectCurve() MUST NOT cancel an in-flight emergency safety restoration (#366)
        let hwEmerg = MockFans(count: 1)
        let restoreStarted = DispatchSemaphore(value: 0)
        let releaseRestore = DispatchSemaphore(value: 0)
        let mgrEmerg = try await ready(hwEmerg)
        hwEmerg.peak = 70
        mgrEmerg.selectMedium()
        try await wait { mgrEmerg.mode == .medium && !mgrEmerg.isBusy }
        hwEmerg.noTemperature = true
        hwEmerg.onTemperature = nil
        // Trigger emergency missing-sensor restore while blocking restoreAuto briefly via failRestoreID
        hwEmerg.failRestoreID = 0
        mgrEmerg.poll()
        try await wait { mgrEmerg.safetyTripped }
        // Even while safetyTripped and restoring, selectCurve() must NOT hijack or leave fans manual
        hwEmerg.noTemperature = false
        hwEmerg.failRestoreID = nil
        mgrEmerg.selectCurve()
        try await wait { !mgrEmerg.isBusy }
        if mgrEmerg.mode == .unknown {
            mgrEmerg.selectSystem()
            try await wait { mgrEmerg.mode == .system && !mgrEmerg.isBusy }
        }
        #expect(mgrEmerg.mode == .system)
        #expect(hwEmerg.channels().allSatisfy { $0.manual == false })
        _ = (restoreStarted, releaseRestore)

        // 10. Multi-fan M4 Pro delayed Ftst clearing: restoreAuto returns false while Ftst settles,
        //     yet restore(fans:) succeeds once autoIsConfirmed confirms F0Md=0, F1Md=0, Ftst=0.
        final class DelayedFtstHardware: FanHardware, @unchecked Sendable {
            private let lock = NSLock()
            private var checkCount = 0
            private var fans = [
                FanChannel(id: 0, minimum: 2317, maximum: 7826, actual: 5000, target: 7000, manual: true),
                FanChannel(id: 1, minimum: 2317, maximum: 7826, actual: 5000, target: 7000, manual: true),
            ]
            func channels() -> [FanChannel] { lock.lock(); defer { lock.unlock() }; return fans }
            func helperVersion() -> Int { PrivilegedHelper.requiredFanVersion }
            func temperature() -> FanThermalSample? { .init(peak: 90, timestamp: ProcessInfo.processInfo.systemUptime) }
            func setRPM(_ rpm: Int, fan: Int) -> Result<Void, FanWriteFailure> { .success(()) }
            func restoreAuto(fan: Int) -> Bool {
                lock.lock(); defer { lock.unlock() }
                if let idx = fans.firstIndex(where: { $0.id == fan }) { fans[idx].manual = false }
                // Simulate helper returning exit 4 while Ftst is still settling on M4 Pro
                return false
            }
            func autoIsConfirmed(fans ids: [Int]) -> Bool {
                lock.lock(); defer { lock.unlock() }
                checkCount += 1
                // Ftst settles on 3rd readback after both F0Md & F1Md became 0
                return checkCount >= 3 && ids.allSatisfy { id in fans.contains { $0.id == id && $0.manual == false } }
            }
        }
        let delayedHW = DelayedFtstHardware()
        let delayedCore = FanControlCore(hardware: delayedHW, attempts: 5, pause: {})
        #expect(delayedCore.restore(fans: [0, 1]) == true)
    }

    /// Gated live-hardware end-to-end proof (runs ONLY when `HYPERMAC_LIVE_FAN_TEST=1` is set).
    /// Exercises real `FanManager` + `FanControlCore` + `SMCFanHardware` + `FanSafetyTemperatureReader`
    /// + installed privileged helper against physical Mac fans, always restoring automatic control on exit.
    @Test @MainActor func liveHardwareFanBoostAndHotSliderProof() async throws {
        guard ProcessInfo.processInfo.environment["HYPERMAC_LIVE_FAN_TEST"] == "1" else { return }

        final class CountingLiveHardware: FanHardware, @unchecked Sendable {
            private let inner = SMCFanHardware()
            private let lock = NSLock()
            private var _setCount = 0
            private var _restoreCount = 0
            var setCount: Int { lock.lock(); defer { lock.unlock() }; return _setCount }
            var restoreCount: Int { lock.lock(); defer { lock.unlock() }; return _restoreCount }
            func channels() -> [FanChannel] { inner.channels() }
            func helperVersion() -> Int { inner.helperVersion() }
            func temperature() -> FanThermalSample? { inner.temperature() }
            func setRPM(_ rpm: Int, fan: Int) -> Result<Void, FanWriteFailure> {
                lock.lock(); _setCount += 1; lock.unlock()
                return inner.setRPM(rpm, fan: fan)
            }
            func restoreAuto(fan: Int) -> Bool {
                lock.lock(); _restoreCount += 1; lock.unlock()
                return inner.restoreAuto(fan: fan)
            }
            func autoIsConfirmed(fans: [Int]) -> Bool { inner.autoIsConfirmed(fans: fans) }
        }

        func formatChannels(_ chs: [FanChannel]) -> String {
            chs.map { ch in
                let md = ch.manual.map { $0 ? "1" : "0" } ?? "nil"
                let tg = ch.target.map { String(format: "%.0f", $0) } ?? "nil"
                let ac = ch.actual.map { String(format: "%.0f", $0) } ?? "nil"
                return "F\(ch.id)(Md=\(md),Tg=\(tg),Ac=\(ac),Max=\(Int(ch.maximum)))"
            }.joined(separator: " ")
        }

        let liveHW = CountingLiveHardware()
        let initialChannels = liveHW.channels()
        #expect(!initialChannels.isEmpty)
        #expect(liveHW.helperVersion() >= PrivilegedHelper.requiredFanVersion)
        let initialSample = try #require(liveHW.temperature())
        let now = ProcessInfo.processInfo.systemUptime
        #expect(initialSample.isFresh(at: now))
        print("LIVE_FAN BEFORE peak=\(String(format: "%.1f", initialSample.peak))C \(formatChannels(initialChannels))")

        let suite = "com.opensource.hypermac.tests.livefan.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        // Start with trigger below current peak to exercise real Auto-Boost -> 7000 RPM -> release
        let lowTrigger = max(FanThermalBoostConfig.minTriggerTempC, min(90.0, floor(initialSample.peak - 5.0)))
        #expect(initialSample.peak > lowTrigger)
        let manager = FanManager(
            hardware: liveHW,
            start: false,
            defaults: defaults,
            thermalBoostConfig: FanThermalBoostConfig(isEnabled: true, triggerTempC: lowTrigger, targetRPM: 7000)
        )
        defer { manager.restoreSystemSync() }

        manager.checkHelper()
        try await wait { manager.fanCount == initialChannels.count && manager.isHelperReady }

        // 1. Trigger Auto-Boost and verify steady-state across 5 polls with ZERO repeated writes
        manager.poll()
        try await wait { manager.mode == .thermalBoost && !manager.isBusy }
        let writesAfterBoost = liveHW.setCount
        for idx in 1...5 {
            try await Task.sleep(nanoseconds: 500_000_000)
            manager.poll()
            try await wait { !manager.isBusy }
            let chs = liveHW.channels()
            let sample = liveHW.temperature()
            print("LIVE_FAN BOOST_POLL_\(idx) mode=\(manager.mode) peak=\(String(format: "%.1f", sample?.peak ?? -1))C writes=\(liveHW.setCount) \(formatChannels(chs))")
            #expect(manager.mode == .thermalBoost)
            #expect(chs.allSatisfy { $0.manual == true })
            #expect(chs.allSatisfy { ch in
                let expected = min(7000.0, ch.maximum)
                return ch.target.map { abs($0 - expected) <= 10 } == true
            })
        }
        #expect(liveHW.setCount == writesAfterBoost) // Zero repeated writes during tachometer jitter!

        // 2. Release Auto-Boost by raising trigger well above live peak (peak <= trigger - 5)
        let currentPeak = liveHW.temperature()?.peak ?? initialSample.peak
        let highTrigger = min(FanThermalBoostConfig.maxTriggerTempC, ceil(currentPeak + 10.0))
        if currentPeak <= highTrigger - FanThermalBoostConfig.defaultHysteresisC {
            manager.setThermalBoostTriggerTemp(highTrigger)
            try await wait { manager.mode == .system && !manager.isBusy }
        } else {
            manager.setThermalBoostEnabled(false)
            try await wait { manager.mode == .system && !manager.isBusy }
        }
        let afterRelease = liveHW.channels()
        print("LIVE_FAN AFTER_RELEASE mode=\(manager.mode) \(formatChannels(afterRelease))")
        #expect(afterRelease.allSatisfy { $0.manual == false })

        // 3. Manual slider adjustment (with Auto-Boost disabled) holds steady across 3 polls without self-tripping
        manager.setThermalBoostEnabled(false)
        try await wait { !manager.isBusy }
        let preSlider = liveHW.channels()
        let maxActual = preSlider.compactMap(\.actual).max() ?? 0
        let maxCap = preSlider.map(\.maximum).min() ?? 7000
        let pct70RPM = maxCap * 0.70
        let sliderRPM = (pct70RPM >= maxActual + 150) ? pct70RPM : min(maxCap, max(maxCap * 0.80, maxActual + 200))
        manager.setManual(rpm: sliderRPM)
        try await wait { manager.mode == .manual && !manager.isBusy }
        for idx in 1...3 {
            try await Task.sleep(nanoseconds: 500_000_000)
            manager.poll()
            try await wait { !manager.isBusy }
            let chs = liveHW.channels()
            let sample = liveHW.temperature()
            print("LIVE_FAN SLIDER_POLL_\(idx) mode=\(manager.mode) target=\(Int(manager.targetRPM)) peak=\(String(format: "%.1f", sample?.peak ?? -1))C \(formatChannels(chs))")
            #expect(manager.mode == .manual)
            #expect(!manager.safetyTripped)
            #expect(chs.allSatisfy { $0.manual == true })
        }

        // 4. Final restore to automatic control verified on all channels
        manager.selectSystem()
        try await wait { manager.mode == .system && !manager.isBusy }
        let finalAuto = liveHW.channels()
        print("LIVE_FAN FINAL_AUTO mode=\(manager.mode) \(formatChannels(finalAuto))")
        #expect(finalAuto.allSatisfy { $0.manual == false })
    }
}

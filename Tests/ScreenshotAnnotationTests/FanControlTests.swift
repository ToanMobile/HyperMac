import Testing
import Foundation
@testable import HyperMac

private final class MockFans: FanHardware, @unchecked Sendable {
    private let lock = NSLock()
    private var fans: [FanChannel]
    var version = PrivilegedHelper.requiredFanVersion
    var isHelperBinaryPresent = false
    var failSetID: Int?
    var failRestoreID: Int?
    var ignoreTargetID: Int?
    var noTemperature = false
    var peak = 40.0
    var cpuAverage: Double? = nil
    var age = 0.0
    var onSet: (@Sendable (Int) -> Void)?
    var onRestore: (@Sendable (Int) -> Void)?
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
        onRestore?(fan)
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
        // 6. Outcome evaluator: over-temperature ALWAYS wins (even with 0 CPU/GPU keys),
        //    while unknown chip with 0 CPU + 0 GPU + healthy hotspot returns .noSensors for HID fallback (#348, #381, #408)
        #expect(FanSensorQuorum.evaluateSMCOutcome(
            cpuTotal: 0, cpuSamples: [],
            gpuTotal: 0, gpuSamples: [],
            hotspotSamples: [45, 48],
            hasOverTempReading: false
        ) == .noSensors(hotspotPeak: 48))
        #expect(FanSensorQuorum.evaluateSMCOutcome(
            cpuTotal: 0, cpuSamples: [],
            gpuTotal: 0, gpuSamples: [],
            hotspotSamples: [],
            hasOverTempReading: true
        ) == .overTemperature)
        #expect(FanSensorQuorum.evaluateSMCOutcome(
            cpuTotal: 3, cpuSamples: [64, 67],
            gpuTotal: 0, gpuSamples: [],
            hotspotSamples: [],
            hasOverTempReading: true
        ) == .overTemperature)
        #expect(FanSensorQuorum.evaluateSMCOutcome(
            cpuTotal: 3, cpuSamples: [64],
            gpuTotal: 0, gpuSamples: [],
            hotspotSamples: [],
            hasOverTempReading: false
        ) == .quorumFailed)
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
        try await wait { !manager.isPollInFlight && !manager.isBusy }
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
        try await wait { !manager.isBusy && !manager.isPollInFlight }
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
        try await wait { !manager.isPollInFlight && !manager.isBusy }
        #expect(manager.mode == .system) // stayed in System!

        // Cooled to 84°C clears suppression -> next spike to 93°C boosts again
        hw.peak = 84
        manager.poll()
        try await wait { !manager.isPollInFlight && !manager.isBusy }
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

        // 9. Transient F0Mx NaN in System mode MUST NOT stop background Auto-Boost polling (#346, #483)
        hw.peak = 70
        manager.setThermalBoostEnabled(true)
        try await wait { manager.isPolling && !manager.isBusy && !manager.isPollInFlight }
        hw.replaceChannels([
            FanChannel(id: 0, minimum: 1000, maximum: .nan, actual: 2000, target: 0, manual: false),
            FanChannel(id: 1, minimum: 1000, maximum: 7000, actual: 2000, target: 0, manual: false),
        ])
        manager.poll()
        try await wait { !manager.isPollInFlight }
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
            try await wait { !m4Mgr.isPollInFlight && !m4Mgr.isBusy }
        }
        #expect(m4.events.filter { $0.hasPrefix("set/") }.count == steadyWrites)
        #expect(m4Mgr.mode == .thermalBoost)

        // 3. Lower boost RPM (5000) recovers from missing-sensor safety trip at 94°C (#357, #388)
        //    AND at 96°C publishes verified hardware hot-floor target RPM (6261) instead of requested 5000 (#383)
        m4Mgr.setThermalBoostTargetRPM(5000)
        try await wait { !m4Mgr.isBusy && !m4Mgr.isPollInFlight }
        m4.noTemperature = true
        m4Mgr.poll()
        try await wait { m4Mgr.mode == .system && m4Mgr.safetyTripped && m4Mgr.safetyTripCause == .missingSensor && !m4Mgr.isPollInFlight }
        m4.noTemperature = false
        m4.peak = 94
        m4.changeTelemetry(actual: 4500)
        m4Mgr.poll()
        try await wait { m4Mgr.mode == .thermalBoost && !m4Mgr.isBusy && !m4Mgr.isPollInFlight }
        #expect(!m4Mgr.safetyTripped)
        #expect(m4Mgr.targetRPM == 5000)
        m4.peak = 96
        m4Mgr.poll()
        try await wait { !m4Mgr.isBusy && !m4Mgr.isPollInFlight && m4Mgr.targetRPM == 6261 }
        #expect(m4Mgr.targetRPM == 6261) // 80% hot floor of 7826 verified and published!
        m4Mgr.setThermalBoostEnabled(false)
        try await wait { m4Mgr.mode == .system && !m4Mgr.isBusy && !m4Mgr.isPollInFlight }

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
        try await wait { !mgr.isBusy && !mgr.isPollInFlight }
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
        try await wait { !mgr.isPollInFlight && !mgr.isBusy }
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

        // 3. Single thermal safety rule: 65% rounding on 7199 RPM passes at 96°C (#409),
        //    slowing/ratcheting downward while manual at 104°C is rejected, and missing actual RPM at 92°C fails closed (#406)
        let hw7199 = MockFans(count: 1)
        hw7199.replaceChannels([FanChannel(id: 0, minimum: 1200, maximum: 7199, actual: 2000, target: 0, manual: false)])
        hw7199.peak = 96
        let core7199 = FanControlCore(hardware: hw7199, attempts: 1, pause: {})
        #expect(core7199.apply(ratio: 0.65, channels: hw7199.channels(), token: core7199.begin()) == .applied(targets: [0: 4679]))

        // Ratcheting downward from 7000 -> 6800 at 104°C is rejected
        hw7199.replaceChannels([FanChannel(id: 0, minimum: 1200, maximum: 7199, actual: 7000, target: 7000, manual: true)])
        hw7199.peak = 104
        #expect(core7199.apply(ratio: 6800.0 / 7199.0, channels: hw7199.channels(), token: core7199.begin()) == .unsafeTemperature)

        // Missing actual RPM even at 92°C (< 95°C) returns .missingSensor (#406)
        let hwNil92 = MockFans(count: 1)
        hwNil92.peak = 92
        hwNil92.changeTelemetry(actual: nil)
        let coreNil92 = FanControlCore(hardware: hwNil92, attempts: 1, pause: {})
        #expect(coreNil92.apply(ratio: 0.5, channels: hwNil92.channels(), token: coreNil92.begin()) == .missingSensor)

        // Fan 0 accelerating to 5800 RPM during initial temperature read aborts BEFORE writing 4800 (#403)
        let hwFan0Race = MockFans(count: 1) // max 6000, actual 2000
        hwFan0Race.peak = 96
        hwFan0Race.onTemperature = {
            var chs = hwFan0Race.channels()
            chs[0].actual = 5800
            hwFan0Race.replaceChannels(chs)
        }
        let coreFan0Race = FanControlCore(hardware: hwFan0Race, attempts: 1, pause: {})
        #expect(coreFan0Race.apply(ratio: 0.8, channels: hwFan0Race.channels(), token: coreFan0Race.begin()) == .unsafeTemperature)
        #expect(!hwFan0Race.events.contains { $0.hasPrefix("set/0/") })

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

        // 8. Selecting Curve while Medium is in-flight restores fans after real write + Curve temperature failure (#370, #414)
        let hwCurveRace = MockFans(count: 1)
        let wroteFan = DispatchSemaphore(value: 0)
        let resumeVerify = DispatchSemaphore(value: 0)
        hwCurveRace.onSet = { id in
            if id == 0 {
                DispatchQueue.global().async {
                    wroteFan.signal()
                }
                _ = resumeVerify.wait(timeout: .now() + 2)
            }
        }
        let mgrCurveRace = try await ready(hwCurveRace)
        mgrCurveRace.selectMedium()
        try await wait { wroteFan.wait(timeout: .now()) == .success }
        hwCurveRace.noTemperature = true
        mgrCurveRace.selectCurve()
        mgrCurveRace.selectCurve() // Repeated click MUST NOT drop restoration ownership (#400)
        resumeVerify.signal()
        try await wait { !mgrCurveRace.isBusy && mgrCurveRace.mode == .system && hwCurveRace.events.contains("auto/0") }
        #expect(hwCurveRace.channels().allSatisfy { $0.manual == false })

        // 9. selectCurve() MUST NOT cancel an in-flight emergency safety restoration while mode is still .medium (#366, #458)
        let hwEmerg = MockFans(count: 1)
        let restoreBlocked = DispatchSemaphore(value: 0)
        let restoreUnblock = DispatchSemaphore(value: 0)
        let mgrEmerg = try await ready(hwEmerg)
        hwEmerg.peak = 70
        mgrEmerg.selectMedium()
        try await wait { mgrEmerg.mode == .medium && !mgrEmerg.isBusy && !mgrEmerg.isPollInFlight }
        hwEmerg.onRestore = { _ in
            DispatchQueue.global().async { restoreBlocked.signal() }
            _ = restoreUnblock.wait(timeout: .now() + 2)
        }
        hwEmerg.noTemperature = true
        mgrEmerg.poll()
        try await wait { restoreBlocked.wait(timeout: .now()) == .success }
        #expect(mgrEmerg.mode == .medium && mgrEmerg.safetyTripped && mgrEmerg.isBusy)
        hwEmerg.noTemperature = false
        mgrEmerg.selectCurve() // MUST be ignored while emergency restore is in flight!
        restoreUnblock.signal()
        try await wait { mgrEmerg.mode == .system && !mgrEmerg.isBusy }
        #expect(hwEmerg.channels().allSatisfy { $0.manual == false })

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

    @Test @MainActor func round19RootRuleNoLatchBlockAt80To94HotNudgeCurveAndOwnership() async throws {
        // 1. Refused Medium at 96°C MUST NOT latch safetyTripped; Medium works immediately at 94°C/85°C,
        //    and after a missing-sensor trip at 85°C, 60% slider works as soon as valid samples return (#388)
        let hw1 = MockFans(count: 2)
        hw1.actualFollowsTarget = true
        let mgr1 = try await ready(hw1)
        hw1.peak = 96
        mgr1.selectMedium()
        try await wait { !mgr1.isBusy && mgr1.errorMessage != nil }
        #expect(mgr1.mode == .system)
        #expect(!mgr1.safetyTripped)
        hw1.peak = 94
        mgr1.selectMedium()
        try await wait { !mgr1.isBusy && mgr1.mode == .medium }

        // Warming Medium (50%) from 70°C to 96°C with Auto-Boost off MUST revert to System (never stay pinned slow!)
        hw1.peak = 96
        mgr1.poll()
        try await wait { !mgr1.isBusy && mgr1.mode == .system && mgr1.safetyTripped }

        // After missing-sensor trip at 85°C, valid 60% slider works immediately at 85°C without waiting for <80°C (#388)
        hw1.peak = 85
        mgr1.setManual(rpm: mgr1.rpm(forPercent: 60))
        try await wait { !mgr1.isBusy && mgr1.mode == .manual }
        #expect(!mgr1.safetyTripped)
        mgr1.selectSystem()
        try await wait { !mgr1.isBusy && mgr1.mode == .system }

        // 2. Nudging already-manual 70% -> 71% (+78 RPM) at 96°C AND editing unrelated Curve node at 96°C succeed (#394, #405)
        let m4 = MockFans(count: 2)
        m4.replaceChannels([
            FanChannel(id: 0, minimum: 2317, maximum: 7826, actual: 4914, target: 4914, manual: false),
            FanChannel(id: 1, minimum: 2317, maximum: 7826, actual: 5349, target: 5349, manual: false),
        ])
        m4.actualFollowsTarget = true
        m4.peak = 96
        let m4Mgr = try await ready(m4)
        m4Mgr.setManual(rpm: m4Mgr.rpm(forPercent: 70))
        try await wait { !m4Mgr.isBusy && m4Mgr.mode == .manual }
        m4Mgr.setManual(rpm: m4Mgr.rpm(forPercent: 71))
        try await wait { !m4Mgr.isBusy && m4Mgr.mode == .manual && Int(m4Mgr.targetRPM) == 5556 }
        #expect(!m4Mgr.safetyTripped)

        // Unrelated Curve node edit while Curve holds 75% (4500 RPM) at 96°C stays in Curve (#405)
        let hwCurve = MockFans(count: 1) // max 6000
        hwCurve.actualFollowsTarget = true
        hwCurve.peak = 96
        hwCurve.cpuAverage = 78 // default curve -> ~75% (4500 RPM)
        let curveMgr = try await ready(hwCurve)
        curveMgr.selectCurve()
        try await wait { !curveMgr.isBusy && curveMgr.mode == .curve }
        let firstNodeID = curveMgr.curveProfile.nodes[0].id
        curveMgr.updateCurveNode(id: firstNodeID, tempC: 47)
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(curveMgr.mode == .curve)
        #expect(!curveMgr.safetyTripped)
        curveMgr.selectSystem()
        try await wait { !curveMgr.isBusy && curveMgr.mode == .system }

        // 3. Turning Auto-Boost OFF while a newly selected Medium is pending does NOT cancel Medium (#390)
        let hwToggle = MockFans(count: 1)
        let medStarted = DispatchSemaphore(value: 0)
        let medRelease = DispatchSemaphore(value: 0)
        let mgrToggle = FanManager(hardware: hwToggle, start: false, thermalBoostConfig: .defaultConfig)
        mgrToggle.checkHelper()
        try await wait { mgrToggle.fanCount == 1 && mgrToggle.isHelperReady }
        hwToggle.peak = 92
        mgrToggle.poll()
        try await wait { !mgrToggle.isBusy && mgrToggle.mode == .thermalBoost }
        hwToggle.onSet = { _ in
            DispatchQueue.global().async { medStarted.signal() }
            _ = medRelease.wait(timeout: .now() + 2)
        }
        mgrToggle.selectMedium()
        try await wait { medStarted.wait(timeout: .now()) == .success }
        mgrToggle.setThermalBoostEnabled(false)
        medRelease.signal()
        try await wait { !mgrToggle.isBusy && mgrToggle.mode == .medium }
        hwToggle.onSet = nil
        mgrToggle.selectSystem()
        try await wait { !mgrToggle.isBusy && mgrToggle.mode == .system }

        // 4. Boost preserves High's faster Fan 1 across RPM edits (#401), updates live Curve demand (#402),
        //    survives transient 106°C spike during boost (#391, #411), holds 100°C trigger safely at 95.0°C (#393),
        //    and avoids hot-floor oscillation between 94.9°C and 95.1°C (#410)
        let hwBoost = MockFans(count: 2) // [6000, 7000]
        hwBoost.actualFollowsTarget = true
        let mgrBoost = FanManager(hardware: hwBoost, start: false, thermalBoostConfig: FanThermalBoostConfig(isEnabled: true, triggerTempC: 90, targetRPM: 5000))
        mgrBoost.checkHelper()
        try await wait { mgrBoost.fanCount == 2 && mgrBoost.isHelperReady }
        hwBoost.peak = 70
        mgrBoost.selectHigh()
        try await wait { !mgrBoost.isBusy && mgrBoost.mode == .high }
        hwBoost.peak = 92
        mgrBoost.poll()
        try await wait { !mgrBoost.isBusy && mgrBoost.mode == .thermalBoost }
        #expect(hwBoost.channels().map(\.target) == [5000, 5600])
        mgrBoost.setThermalBoostTargetRPM(5250)
        try await wait { !mgrBoost.isBusy && hwBoost.channels().map(\.target) == [5250, 5600] } // Fan 1 STILL 5600 (#401)!

        // Single 106°C spike during boost -> re-boosts at 92°C -> cools to 84°C -> STILL restores High (#391, #411)!
        hwBoost.peak = 106
        mgrBoost.poll()
        try await wait { !mgrBoost.isBusy && mgrBoost.mode == .system }
        hwBoost.peak = 92
        mgrBoost.poll()
        try await wait { !mgrBoost.isBusy && mgrBoost.mode == .thermalBoost }
        hwBoost.peak = 84
        mgrBoost.poll()
        try await wait { !mgrBoost.isBusy && mgrBoost.mode == .high }

        // Curve demand rising to 100% at 97°C overrides 5000 RPM boost (#402)
        mgrBoost.setThermalBoostTargetRPM(5000)
        try await wait { !mgrBoost.isBusy && !mgrBoost.isPollInFlight }
        hwBoost.peak = 70; hwBoost.cpuAverage = 70
        mgrBoost.selectCurve()
        try await wait { !mgrBoost.isBusy && mgrBoost.mode == .curve }
        hwBoost.peak = 92; hwBoost.cpuAverage = 70
        mgrBoost.poll()
        try await wait { !mgrBoost.isBusy && mgrBoost.mode == .thermalBoost }
        hwBoost.peak = 99; hwBoost.cpuAverage = 97
        mgrBoost.poll()
        try await wait { !mgrBoost.isBusy && hwBoost.channels().map(\.target) == [6000, 7000] }

        // Trigger 100°C (release 95°C) with Medium does NOT trip overheating at 95.0°C (#393)
        hwBoost.peak = 70
        mgrBoost.selectMedium()
        try await wait { !mgrBoost.isBusy && !mgrBoost.isPollInFlight && mgrBoost.mode == .medium }
        mgrBoost.setThermalBoostTriggerTemp(100)
        try await wait { !mgrBoost.isBusy && !mgrBoost.isPollInFlight }
        mgrBoost.setThermalBoostTargetRPM(7000)
        try await wait { !mgrBoost.isBusy && !mgrBoost.isPollInFlight }
        hwBoost.peak = 101
        mgrBoost.poll()
        try await wait { !mgrBoost.isBusy && !mgrBoost.isPollInFlight && mgrBoost.mode == .thermalBoost }
        hwBoost.peak = 95.0
        mgrBoost.poll()
        try await wait { !mgrBoost.isBusy && !mgrBoost.isPollInFlight }
        #expect(mgrBoost.mode == .thermalBoost)
        #expect(!mgrBoost.safetyTripped)
        hwBoost.peak = 94.0
        mgrBoost.poll()
        try await wait { !mgrBoost.isBusy && !mgrBoost.isPollInFlight && mgrBoost.mode == .medium }

        // Hot-floor hysteresis: alternating 95.1°C and 94.9°C with 3000 RPM boost emits ZERO extra writes (#410)
        mgrBoost.selectSystem()
        try await wait { !mgrBoost.isBusy && !mgrBoost.isPollInFlight && mgrBoost.mode == .system }
        mgrBoost.setThermalBoostTriggerTemp(90)
        try await wait { !mgrBoost.isBusy && !mgrBoost.isPollInFlight }
        mgrBoost.setThermalBoostTargetRPM(3000)
        try await wait { !mgrBoost.isBusy && !mgrBoost.isPollInFlight }
        hwBoost.changeTelemetry(actual: 2000)
        hwBoost.peak = 95.1
        mgrBoost.poll()
        try await wait { !mgrBoost.isBusy && !mgrBoost.isPollInFlight && mgrBoost.mode == .thermalBoost }
        let writesAtFloor = hwBoost.events.filter { $0.hasPrefix("set/") }.count
        for t in [94.9, 95.1, 94.9, 95.1] {
            hwBoost.peak = t
            mgrBoost.poll()
            try await wait { !mgrBoost.isBusy && !mgrBoost.isPollInFlight }
        }
        #expect(hwBoost.events.filter { $0.hasPrefix("set/") }.count == writesAtFloor)

        // External target bump to 5800 RPM at 96°C during 4800 boost restores System instead of lying (#404)
        var bumped = hwBoost.channels()
        bumped[0].target = 5800; bumped[0].actual = 5800
        hwBoost.replaceChannels(bumped)
        hwBoost.peak = 96
        mgrBoost.poll()
        try await wait { !mgrBoost.isBusy && mgrBoost.mode == .system }

        // 5. Shrunk channel list [F0(manual: false)] during 2-fan High STILL restores auto/1 (#398)
        mgrBoost.setThermalBoostEnabled(false)
        hwBoost.replaceChannels(MockFans(count: 2).channels())
        hwBoost.peak = 70
        mgrBoost.selectHigh()
        try await wait { !mgrBoost.isBusy && mgrBoost.mode == .high }
        let auto1Before = hwBoost.events.filter { $0 == "auto/1" }.count
        hwBoost.replaceChannels([FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 2000, target: 2000, manual: false)])
        mgrBoost.poll()
        try await wait { !mgrBoost.isBusy && hwBoost.events.filter { $0 == "auto/1" }.count > auto1Before }

        // 6. Transient helperVersion == 0 with isHelperBinaryPresent = true keeps bounded background recovery (#392, #395, #407)
        let hwRec = MockFans(count: 2)
        hwRec.isHelperBinaryPresent = true
        let mgrRec = FanManager(hardware: hwRec, start: false, thermalBoostConfig: .defaultConfig)
        mgrRec.checkHelper()
        try await wait { mgrRec.fanCount == 2 && mgrRec.isHelperReady }
        hwRec.version = 0
        mgrRec.checkHelper()
        try await wait { !mgrRec.isHelperReady }
        #expect(mgrRec.isPolling) // background recovery timer stays alive!
        mgrRec.setThermalBoostEnabled(false)
        #expect(!mgrRec.isPolling)
    }

    @Test @MainActor func round21JitterToleranceBoostCurveEaseOwnershipReleaseAndCancellation() async throws {
        // 1. Tachometer jitter (+15..+22 RPM above setpoint) on an unchanged channel MUST NOT reject hot writes (#437, #447)
        let hwJit = MockFans(count: 2) // [6000, 7000]
        hwJit.replaceChannels([
            FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 4805, target: 4800, manual: true),
            FanChannel(id: 1, minimum: 1000, maximum: 7000, actual: 5615, target: 5600, manual: true),
        ])
        hwJit.peak = 96
        let coreJit = FanControlCore(hardware: hwJit, attempts: 1, pause: {})
        #expect(coreJit.apply(target: .perChannel([0: 5000, 1: 5600]), channels: hwJit.channels(), token: coreJit.begin()) == .applied(targets: [0: 5000, 1: 5600]))

        // Missing live ch.target during hot manual replacement fails closed with .missingSensor (#450)
        var nilTarget = hwJit.channels()
        nilTarget[0].target = nil
        hwJit.replaceChannels(nilTarget)
        #expect(coreJit.apply(target: .perChannel([0: 4200, 1: 5600]), channels: hwJit.channels(), token: coreJit.begin()) == .missingSensor)

        // Cancellation during pre-write temperature read emits ZERO set/ writes (#454)
        let hwCancel = MockFans(count: 1)
        let coreCancel = FanControlCore(hardware: hwCancel, attempts: 1, pause: {})
        let tok = coreCancel.begin()
        hwCancel.onTemperature = { _ = coreCancel.begin() }
        #expect(coreCancel.apply(ratio: 0.8, channels: hwCancel.channels(), token: tok) == .superseded)
        #expect(!hwCancel.events.contains { $0.hasPrefix("set/") })

        // System-originated boost below 95°C re-floors to live actual inside apply() if fan accelerated mid-flight (#436, #444)
        let hwFloor = MockFans(count: 1) // max 6000, actual 2000
        hwFloor.peak = 92
        hwFloor.onTemperature = {
            var chs = hwFloor.channels()
            chs[0].actual = 5700
            hwFloor.replaceChannels(chs)
        }
        let coreFloor = FanControlCore(hardware: hwFloor, attempts: 1, pause: {})
        #expect(coreFloor.apply(target: .perChannel([0: 5000]), channels: hwFloor.channels(), token: coreFloor.begin(), floorToLiveActual: true) == .applied(targets: [0: 5700]))

        // 2. Curve easing from 100% -> 93% at 96°C during Auto-Boost holds faster target without dropping to System or losing Curve (#435, #438, #446)
        let hwEase = MockFans(count: 2)
        hwEase.replaceChannels([
            FanChannel(id: 0, minimum: 2317, maximum: 7826, actual: 4000, target: 4000, manual: false),
            FanChannel(id: 1, minimum: 2317, maximum: 7826, actual: 4000, target: 4000, manual: false),
        ])
        hwEase.actualFollowsTarget = true
        let mgrEase = FanManager(hardware: hwEase, start: false, thermalBoostConfig: .defaultConfig)
        mgrEase.checkHelper()
        try await wait { mgrEase.fanCount == 2 && mgrEase.isHelperReady }
        hwEase.peak = 80; hwEase.cpuAverage = 80
        mgrEase.selectCurve()
        try await wait { !mgrEase.isBusy && !mgrEase.isPollInFlight && mgrEase.mode == .curve }
        hwEase.peak = 93; hwEase.cpuAverage = 81
        mgrEase.poll()
        try await wait { !mgrEase.isBusy && !mgrEase.isPollInFlight && mgrEase.mode == .thermalBoost }
        hwEase.peak = 97; hwEase.cpuAverage = 87
        mgrEase.poll()
        try await wait { !mgrEase.isBusy && !mgrEase.isPollInFlight && hwEase.channels().map(\.target) == [7826, 7826] }
        hwEase.peak = 96; hwEase.cpuAverage = 84
        mgrEase.poll()
        try await wait { !mgrEase.isBusy && !mgrEase.isPollInFlight }
        #expect(mgrEase.mode == .thermalBoost)
        #expect(hwEase.channels().map(\.target) == [7826, 7826])
        hwEase.peak = 80; hwEase.cpuAverage = 70
        mgrEase.poll()
        try await wait { !mgrEase.isBusy && !mgrEase.isPollInFlight && mgrEase.mode == .curve }

        // 3. High + 100°C trigger (release 95°C) with 5000 RPM boost holds safely at 95.0°C and restores High at 94.0°C (#439, #452)
        let hwRel = MockFans(count: 1) // max 6000
        hwRel.actualFollowsTarget = true
        let mgrRel = FanManager(hardware: hwRel, start: false, thermalBoostConfig: FanThermalBoostConfig(isEnabled: true, triggerTempC: 100, targetRPM: 5000))
        mgrRel.checkHelper()
        try await wait { mgrRel.fanCount == 1 && mgrRel.isHelperReady }
        hwRel.peak = 70
        mgrRel.selectHigh()
        try await wait { !mgrRel.isBusy && !mgrRel.isPollInFlight && mgrRel.mode == .high }
        hwRel.peak = 101
        mgrRel.poll()
        try await wait { !mgrRel.isBusy && !mgrRel.isPollInFlight && mgrRel.mode == .thermalBoost }
        hwRel.peak = 95.0
        mgrRel.poll()
        try await wait { !mgrRel.isBusy && !mgrRel.isPollInFlight }
        #expect(mgrRel.mode == .thermalBoost && !mgrRel.safetyTripped)
        hwRel.peak = 94.0
        mgrRel.poll()
        try await wait { !mgrRel.isBusy && !mgrRel.isPollInFlight && mgrRel.mode == .high }

        // 4. System-originated boost preserves faster Fan 1 (5900 RPM) across RPM edit 5000 -> 5250 (#445)
        let hwSys = MockFans(count: 2)
        hwSys.replaceChannels([
            FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 2000, target: 2000, manual: false),
            FanChannel(id: 1, minimum: 1000, maximum: 7000, actual: 5900, target: 5900, manual: false),
        ])
        hwSys.actualFollowsTarget = true
        let mgrSys = FanManager(hardware: hwSys, start: false, thermalBoostConfig: FanThermalBoostConfig(isEnabled: true, triggerTempC: 90, targetRPM: 5000))
        mgrSys.checkHelper()
        try await wait { mgrSys.fanCount == 2 && mgrSys.isHelperReady }
        hwSys.peak = 92
        mgrSys.poll()
        try await wait { !mgrSys.isBusy && !mgrSys.isPollInFlight && mgrSys.mode == .thermalBoost }
        #expect(hwSys.channels().map(\.target) == [5000, 5900])
        mgrSys.setThermalBoostTargetRPM(5250)
        try await wait { !mgrSys.isBusy && !mgrSys.isPollInFlight && hwSys.channels().map(\.target) == [5250, 5900] }

        // 5. Boosted underlying Curve ACTUALLY enters .thermalBoost and honors 3% hysteresis on 81.0°C <-> 81.1°C (#449, #482)
        let hwHyst = MockFans(count: 1) // max 6000
        hwHyst.actualFollowsTarget = true
        let mgrHyst = FanManager(hardware: hwHyst, start: false, thermalBoostConfig: FanThermalBoostConfig(isEnabled: true, triggerTempC: 90, targetRPM: 4500))
        mgrHyst.checkHelper()
        try await wait { mgrHyst.fanCount == 1 && mgrHyst.isHelperReady }
        hwHyst.peak = 70; hwHyst.cpuAverage = 70.0 // Curve ~3392 RPM (< 4500 boost)
        mgrHyst.selectCurve()
        try await wait { !mgrHyst.isBusy && !mgrHyst.isPollInFlight && mgrHyst.mode == .curve }
        hwHyst.peak = 92; hwHyst.cpuAverage = 70.0 // escalates into .thermalBoost at 4500 RPM!
        mgrHyst.poll()
        try await wait { !mgrHyst.isBusy && !mgrHyst.isPollInFlight && mgrHyst.mode == .thermalBoost }
        hwHyst.cpuAverage = 81.0 // Curve jumps >3% to ~5063 RPM (> 4500) -> writes 5063
        mgrHyst.poll()
        try await wait { !mgrHyst.isBusy && !mgrHyst.isPollInFlight && (hwHyst.channels()[0].target ?? 0) >= 5000 }
        #expect(mgrHyst.mode == .thermalBoost)
        let writesBeforeWiggle = hwHyst.events.filter { $0.hasPrefix("set/") }.count
        for avg in [81.1, 81.0, 81.1, 81.0] {
            hwHyst.cpuAverage = avg
            mgrHyst.poll()
            try await wait { !mgrHyst.isBusy && !mgrHyst.isPollInFlight }
        }
        #expect(hwHyst.events.filter { $0.hasPrefix("set/") }.count == writesBeforeWiggle)

        // 6. Replacement write after shrunk channel list does NOT drop Fan 1 from overriddenFanIDs (#441)
        let hwOwn = MockFans(count: 2)
        let mgrOwn = try await ready(hwOwn)
        hwOwn.peak = 70
        mgrOwn.selectMedium()
        try await wait { !mgrOwn.isBusy && mgrOwn.mode == .medium }
        hwOwn.replaceChannels([FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 3000, target: 3000, manual: true)])
        mgrOwn.checkHelper()
        try await wait { mgrOwn.fanCount == 1 }
        let auto1Prior = hwOwn.events.filter { $0 == "auto/1" }.count
        mgrOwn.selectHigh()
        try await wait { !mgrOwn.isBusy && hwOwn.events.filter { $0 == "auto/1" }.count > auto1Prior }

        // 7. Disabling Auto-Boost while selectCurve() async evaluation is in flight does NOT cancel Curve (#453)
        let hwCurveToggle = MockFans(count: 1)
        let curveEvalStarted = DispatchSemaphore(value: 0)
        let curveEvalRelease = DispatchSemaphore(value: 0)
        let mgrCurveToggle = FanManager(hardware: hwCurveToggle, start: false, thermalBoostConfig: .defaultConfig)
        mgrCurveToggle.checkHelper()
        try await wait { mgrCurveToggle.fanCount == 1 && mgrCurveToggle.isHelperReady }
        hwCurveToggle.peak = 92; hwCurveToggle.cpuAverage = 75
        mgrCurveToggle.poll()
        try await wait { !mgrCurveToggle.isBusy && !mgrCurveToggle.isPollInFlight && mgrCurveToggle.mode == .thermalBoost }
        hwCurveToggle.onTemperature = {
            DispatchQueue.global().async { curveEvalStarted.signal() }
            _ = curveEvalRelease.wait(timeout: .now() + 2)
        }
        mgrCurveToggle.selectCurve()
        try await wait { curveEvalStarted.wait(timeout: .now()) == .success }
        hwCurveToggle.onTemperature = nil
        mgrCurveToggle.setThermalBoostEnabled(false)
        curveEvalRelease.signal()
        try await wait { !mgrCurveToggle.isBusy && mgrCurveToggle.mode == .curve }
        mgrCurveToggle.selectSystem()
        try await wait { !mgrCurveToggle.isBusy && mgrCurveToggle.mode == .system }

        // 8. Curve 3% deadband MUST NOT prevent Auto-Boost from reaching configured 5000 RPM (#448)
        let hwDead = MockFans(count: 1) // max 6000
        hwDead.actualFollowsTarget = true
        let mgrDead = FanManager(hardware: hwDead, start: false, thermalBoostConfig: FanThermalBoostConfig(isEnabled: true, triggerTempC: 90, targetRPM: 5000))
        mgrDead.checkHelper()
        try await wait { mgrDead.fanCount == 1 && mgrDead.isHelperReady }
        hwDead.peak = 80; hwDead.cpuAverage = 80.0 // 4875 RPM
        mgrDead.selectCurve()
        try await wait { !mgrDead.isBusy && !mgrDead.isPollInFlight && mgrDead.mode == .curve }
        hwDead.peak = 92; hwDead.cpuAverage = 80.8 // prospective 5025 suppressed by 3% deadband -> live 4875 < 5000 - 50!
        mgrDead.poll()
        try await wait { !mgrDead.isBusy && !mgrDead.isPollInFlight && mgrDead.mode == .thermalBoost }
        #expect((hwDead.channels()[0].target ?? 0) >= 5000)
        mgrDead.selectSystem()
        try await wait { !mgrDead.isBusy && mgrDead.mode == .system }

        // 9. Worker-raised live actual floor (5700) persists across next poll at 92°C (#460, #465, #471)
        let hwFloorPersist = MockFans(count: 1) // max 6000, actual 2000
        hwFloorPersist.actualFollowsTarget = true
        let mgrFloor = FanManager(hardware: hwFloorPersist, start: false, thermalBoostConfig: FanThermalBoostConfig(isEnabled: true, triggerTempC: 90, targetRPM: 5000))
        mgrFloor.checkHelper()
        try await wait { mgrFloor.fanCount == 1 && mgrFloor.isHelperReady }
        hwFloorPersist.peak = 92
        final class OnceBox: @unchecked Sendable {
            private let lock = NSLock()
            private var seen = false
            func secondCall() -> Bool {
                lock.withLock {
                    if !seen { seen = true; return false }
                    return true
                }
            }
        }
        let bumpOnce = OnceBox()
        hwFloorPersist.onTemperature = {
            if bumpOnce.secondCall() {
                var chs = hwFloorPersist.channels()
                if chs[0].manual == false { chs[0].actual = 5700; hwFloorPersist.replaceChannels(chs) }
            }
        }
        mgrFloor.poll()
        try await wait { !mgrFloor.isBusy && !mgrFloor.isPollInFlight && mgrFloor.mode == .thermalBoost }
        hwFloorPersist.onTemperature = nil
        #expect(hwFloorPersist.channels()[0].target == 5700)
        mgrFloor.poll()
        try await wait { !mgrFloor.isBusy && !mgrFloor.isPollInFlight }
        #expect(hwFloorPersist.channels()[0].target == 5700) // NOT slowed back to 5000!

        // 10. Zero cumulative 5-RPM ratchet at 104°C (#476), hot boost floor enforced on mid-flight 92->96°C rise (#479)
        let hwNoRatchet = MockFans(count: 1) // max 6000
        hwNoRatchet.replaceChannels([FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 5700, target: 5700, manual: true)])
        hwNoRatchet.peak = 104
        let coreNR = FanControlCore(hardware: hwNoRatchet, attempts: 1, pause: {})
        #expect(coreNR.apply(target: .perChannel([0: 5695]), channels: hwNoRatchet.channels(), token: coreNR.begin()) == .unsafeTemperature)

        let hwMidHot = MockFans(count: 1) // max 6000, actual 2000
        hwMidHot.peak = 96
        let coreMH = FanControlCore(hardware: hwMidHot, attempts: 1, pause: {})
        #expect(coreMH.apply(target: .perChannel([0: 4000]), channels: hwMidHot.channels(), token: coreMH.begin(), enforceHotBoostFloor: true) == .applied(targets: [0: 4800]))

        // 11. Unequal-fan Curve escalation when Curve eased at 96°C preserves Fan 1 at 5688 instead of tripping (#466, #472)
        let hwEsc = MockFans(count: 2) // [6000, 7000]
        hwEsc.actualFollowsTarget = true
        let mgrEsc = FanManager(hardware: hwEsc, start: false, thermalBoostConfig: FanThermalBoostConfig(isEnabled: true, triggerTempC: 90, targetRPM: 5000))
        mgrEsc.checkHelper()
        try await wait { mgrEsc.fanCount == 2 && mgrEsc.isHelperReady }
        hwEsc.peak = 80; hwEsc.cpuAverage = 80.0 // [4875, 5688]
        mgrEsc.selectCurve()
        try await wait { !mgrEsc.isBusy && !mgrEsc.isPollInFlight && mgrEsc.mode == .curve }
        hwEsc.peak = 96; hwEsc.cpuAverage = 75.0 // Curve eases, Fan 0 boosts to 5000, Fan 1 holds 5688!
        mgrEsc.poll()
        try await wait { !mgrEsc.isBusy && !mgrEsc.isPollInFlight && mgrEsc.mode == .thermalBoost }
        #expect(hwEsc.channels().map(\.target) == [5000, 5688])
        #expect(!mgrEsc.safetyTripped)

        // 12. Unavailable helper during unsafe 3000 RPM boost at 96°C still falls through to System restoration (#473)
        let hwNoHelp = MockFans(count: 1) // max 6000
        hwNoHelp.actualFollowsTarget = true
        let mgrNoHelp = FanManager(hardware: hwNoHelp, start: false, thermalBoostConfig: FanThermalBoostConfig(isEnabled: true, triggerTempC: 90, targetRPM: 3000))
        mgrNoHelp.checkHelper()
        try await wait { mgrNoHelp.fanCount == 1 && mgrNoHelp.isHelperReady }
        hwNoHelp.peak = 92
        mgrNoHelp.poll()
        try await wait { !mgrNoHelp.isBusy && !mgrNoHelp.isPollInFlight && mgrNoHelp.mode == .thermalBoost }
        hwNoHelp.version = 0
        mgrNoHelp.checkHelper()
        try await wait { !mgrNoHelp.isHelperReady }
        hwNoHelp.peak = 96
        mgrNoHelp.poll()
        try await wait { !mgrNoHelp.isBusy && !mgrNoHelp.isPollInFlight && mgrNoHelp.mode == .system && mgrNoHelp.safetyTripped }

        // 13. Idle System rejection clears transient warning once cooled (#481)
        let hwWarn = MockFans(count: 1)
        let mgrWarn = try await ready(hwWarn)
        hwWarn.peak = 96
        mgrWarn.selectMedium()
        try await wait { !mgrWarn.isBusy && mgrWarn.errorMessage != nil }
        hwWarn.peak = 60
        mgrWarn.poll()
        try await wait { !mgrWarn.isPollInFlight && mgrWarn.errorMessage == nil }
    }

    @Test @MainActor func round23ConvergenceManualFanRestoreHelperLossRetryCapHotFloorAndCatalogMerge() async throws {
        // 1. Ordered monotonic sensor catalog merge preserves order and avoids duplicate GPU labels (#489, #490)
        let catalog = ["Tp09", "Tp0T", "Tg05", "Tg0D", "Tg0L", "TW0P"]
        let kTg0D = SMCSensorKey(code: 1, name: "Tg0D", label: "GPU 1", group: .gpu, dataType: 0)
        let kTp0T = SMCSensorKey(code: 2, name: "Tp0T", label: "CPU 2", group: .cpu, dataType: 0)
        let kTg05 = SMCSensorKey(code: 3, name: "Tg05", label: "GPU 1", group: .gpu, dataType: 0)
        let kTp09 = SMCSensorKey(code: 4, name: "Tp09", label: "CPU 1", group: .cpu, dataType: 0)
        let kTW0P = SMCSensorKey(code: 5, name: "TW0P", label: "Airport", group: .hotspot, dataType: 0)
        let merged = FanSensorCatalogMerge.merge(
            existing: [kTg0D, kTp0T],
            newlyFound: [kTg05, kTp09, kTW0P],
            catalogOrder: catalog
        )
        #expect(merged.map(\.name) == ["Tp09", "Tp0T", "Tg05", "Tg0D", "TW0P"])
        #expect(merged.filter { $0.group == .gpu }.map(\.label) == ["GPU 1", "GPU 2"])

        // 2. Partial startup (Auto-Boost OFF) discovers F0 -> F1 later appears manual -> popover/poll restores F1 (#442, #488, #493)
        let hwPartial = MockFans(count: 2)
        hwPartial.replaceChannels([FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 2000, target: 0, manual: true)])
        let mgrPartial = FanManager(hardware: hwPartial, start: false, thermalBoostConfig: FanThermalBoostConfig(isEnabled: false))
        mgrPartial.setPopoverVisible(true) // triggers startup restore on F0
        try await wait { !mgrPartial.isBusy && mgrPartial.fanCount == 1 && mgrPartial.isHelperReady }
        mgrPartial.setPopoverVisible(false)
        #expect(!mgrPartial.isPolling)
        // Fan 1 appears later in manual mode; next poll (e.g. opening popover) restores it even with needsSafety == false!
        hwPartial.replaceChannels([
            FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 2000, target: 0, manual: false),
            FanChannel(id: 1, minimum: 1000, maximum: 7000, actual: 2000, target: 2000, manual: true),
        ])
        mgrPartial.poll()
        try await wait { !mgrPartial.isBusy && !mgrPartial.isPollInFlight && hwPartial.channels().allSatisfy { $0.manual == false } }

        // 3. No helper installed + external app has manual fan -> HyperMac does NOT fight it or enter .unknown
        let hwNoH = MockFans(count: 1)
        hwNoH.version = 0
        hwNoH.replaceChannels([FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 3000, target: 3000, manual: true)])
        let mgrNoH = FanManager(hardware: hwNoH, start: false)
        mgrNoH.checkHelper()
        try await wait { mgrNoH.fanCount == 1 }
        mgrNoH.setPopoverVisible(true)
        mgrNoH.poll()
        try await wait { !mgrNoH.isPollInFlight }
        #expect(mgrNoH.mode == .system)
        #expect(!hwNoH.events.contains { $0.hasPrefix("auto/") })
        mgrNoH.setPopoverVisible(false)

        // 4. Disabling Auto-Boost over Medium when helper is unavailable (version=0) restores System instead of staying pinned at 96°C (#485, #491, #494)
        let hwLost = MockFans(count: 1) // max 6000
        hwLost.actualFollowsTarget = true
        let mgrLost = FanManager(hardware: hwLost, start: false, thermalBoostConfig: FanThermalBoostConfig(isEnabled: true, triggerTempC: 90, targetRPM: 3500))
        mgrLost.checkHelper()
        try await wait { mgrLost.fanCount == 1 && mgrLost.isHelperReady }
        hwLost.peak = 70
        mgrLost.selectMedium()
        try await wait { !mgrLost.isBusy && mgrLost.mode == .medium }
        hwLost.peak = 92
        mgrLost.poll()
        try await wait { !mgrLost.isBusy && !mgrLost.isPollInFlight && mgrLost.mode == .thermalBoost }
        hwLost.version = 0
        mgrLost.checkHelper()
        try await wait { !mgrLost.isHelperReady }
        mgrLost.setThermalBoostEnabled(false)
        try await wait { !mgrLost.isBusy && mgrLost.mode == .system }
        #expect(hwLost.channels().allSatisfy { $0.manual == false })

        // 5. Disabling Auto-Boost while emergency restore is in flight over Curve neither cancels restore nor wipes Curve (#492, #532)
        let hwEmergToggle = MockFans(count: 1)
        hwEmergToggle.actualFollowsTarget = true
        let rBlocked = DispatchSemaphore(value: 0)
        let rUnblock = DispatchSemaphore(value: 0)
        let mgrET = FanManager(hardware: hwEmergToggle, start: false, thermalBoostConfig: .defaultConfig)
        mgrET.curveProfile = FanCurveProfile(source: .cpuPeak, nodes: [
            FanCurveNode(tempC: 40, speedPercent: 30),
            FanCurveNode(tempC: 95, speedPercent: 60),
        ])
        mgrET.checkHelper()
        try await wait { mgrET.fanCount == 1 && mgrET.isHelperReady }
        hwEmergToggle.peak = 70
        mgrET.selectCurve()
        try await wait { !mgrET.isBusy && mgrET.mode == .curve }
        hwEmergToggle.peak = 92
        mgrET.poll()
        try await wait { !mgrET.isBusy && !mgrET.isPollInFlight && mgrET.mode == .thermalBoost }
        hwEmergToggle.onRestore = { _ in
            DispatchQueue.global().async { rBlocked.signal() }
            _ = rUnblock.wait(timeout: .now() + 2)
        }
        hwEmergToggle.peak = 106
        mgrET.poll()
        try await wait { rBlocked.wait(timeout: .now()) == .success }
        mgrET.setThermalBoostEnabled(false) // during emergency restore! Must NOT cancel restore or start Curve write while restore is queued!
        rUnblock.signal()
        try await wait { !mgrET.isBusy && mgrET.mode == .system }
        #expect(hwEmergToggle.channels().allSatisfy { $0.manual == false })
        hwEmergToggle.onRestore = nil
        hwEmergToggle.peak = 70
        mgrET.poll()
        try await wait { !mgrET.isBusy && !mgrET.isPollInFlight && mgrET.mode == .curve }

        // 6. Mid-flight 92->96°C rise during 2-fan boost rejects partial [4000, 5600] (#495),
        //    AND single-fan 92->96°C hot floor holds through 94°C then returns to 3500 at 91°C without polluting boostEntryActualFloor (#487, #497)
        let hwMultiHot = MockFans(count: 2) // [6000, 7000]
        hwMultiHot.peak = 92
        hwMultiHot.onSet = { id in if id == 0 { hwMultiHot.peak = 96 } }
        let coreMulti = FanControlCore(hardware: hwMultiHot, attempts: 1, pause: {})
        #expect(coreMulti.apply(target: .perChannel([0: 4000, 1: 4000]), channels: hwMultiHot.channels(), token: coreMulti.begin(), enforceHotBoostFloor: true) == .unsafeTemperature)
        #expect(hwMultiHot.channels().allSatisfy { $0.manual == false })

        let hwHotSep = MockFans(count: 1) // max 6000, actual 2000
        hwHotSep.actualFollowsTarget = true
        let mgrHotSep = FanManager(hardware: hwHotSep, start: false, thermalBoostConfig: FanThermalBoostConfig(isEnabled: true, triggerTempC: 90, targetRPM: 3500))
        mgrHotSep.checkHelper()
        try await wait { mgrHotSep.fanCount == 1 && mgrHotSep.isHelperReady }
        hwHotSep.peak = 92
        final class SpikeSecond: @unchecked Sendable {
            private let lock = NSLock()
            private var n = 0
            func bump() -> Bool { lock.withLock { n += 1; return n >= 2 } }
        }
        let spiker = SpikeSecond()
        hwHotSep.onTemperature = { if spiker.bump() { hwHotSep.peak = 96 } }
        mgrHotSep.poll()
        try await wait { !mgrHotSep.isBusy && !mgrHotSep.isPollInFlight && mgrHotSep.mode == .thermalBoost }
        hwHotSep.onTemperature = nil
        #expect(hwHotSep.channels()[0].target == 4800) // 80% hot floor applied
        hwHotSep.peak = 94 // inside 95/92 hysteresis -> holds 4800!
        mgrHotSep.poll()
        try await wait { !mgrHotSep.isBusy && !mgrHotSep.isPollInFlight }
        #expect(hwHotSep.channels()[0].target == 4800)
        hwHotSep.peak = 91 // <= 92°C releases hot floor back to 3500 (not stuck in boostEntryActualFloor!)
        mgrHotSep.poll()
        try await wait { !mgrHotSep.isBusy && !mgrHotSep.isPollInFlight && hwHotSep.channels()[0].target == 3500 }

        // 7. Rejected selectCurve() at 106°C keeps polling to clear warning when cooled (#498),
        //    and failed pre-boost restore obeys retry backoff (#486, #496)
        let hwCurveReject = MockFans(count: 1)
        let mgrCR = try await ready(hwCurveReject)
        hwCurveReject.peak = 106
        mgrCR.selectCurve()
        try await wait { mgrCR.errorMessage != nil }
        #expect(mgrCR.isPolling)
        hwCurveReject.peak = 60
        mgrCR.poll()
        try await wait { !mgrCR.isPollInFlight && mgrCR.errorMessage == nil }
        #expect(!mgrCR.isPolling)

        let hwFailRes = MockFans(count: 1)
        let mgrFR = FanManager(hardware: hwFailRes, start: false, thermalBoostConfig: .defaultConfig)
        mgrFR.checkHelper()
        try await wait { mgrFR.fanCount == 1 && mgrFR.isHelperReady }
        hwFailRes.peak = 70
        mgrFR.selectMedium()
        try await wait { !mgrFR.isBusy && mgrFR.mode == .medium }
        hwFailRes.peak = 92
        mgrFR.poll()
        try await wait { !mgrFR.isBusy && !mgrFR.isPollInFlight && mgrFR.mode == .thermalBoost }
        hwFailRes.failSetID = 0
        hwFailRes.peak = 70
        let setsBefore = hwFailRes.events.filter { $0.hasPrefix("set/") }.count
        for _ in 0..<4 {
            mgrFR.poll()
            try await wait { !mgrFR.isBusy && !mgrFR.isPollInFlight }
        }
        // Backoff prevents consecutive immediate retries (only 1 failed attempt within 10s window!)
        #expect(hwFailRes.events.filter { $0.hasPrefix("set/") }.count == setsBefore + 1)
    }

    @Test @MainActor func round25ConvergenceHotBoostFloorWakeOwnershipBackoffHelperLossAndDiscovery() async throws {
        // 1. Turning Auto-Boost off while in .unknown after unconfirmed emergency restore preserves Medium (#518)
        let hwUnk = MockFans(count: 1)
        hwUnk.actualFollowsTarget = true
        let mgrUnk = FanManager(hardware: hwUnk, start: false, thermalBoostConfig: .defaultConfig)
        mgrUnk.checkHelper()
        try await wait { mgrUnk.fanCount == 1 && mgrUnk.isHelperReady }
        hwUnk.peak = 70
        mgrUnk.selectMedium()
        try await wait { !mgrUnk.isBusy && mgrUnk.mode == .medium }
        hwUnk.peak = 92
        mgrUnk.poll()
        try await wait { !mgrUnk.isBusy && !mgrUnk.isPollInFlight && mgrUnk.mode == .thermalBoost }
        hwUnk.failRestoreID = 0
        hwUnk.peak = 106
        mgrUnk.poll()
        try await wait { !mgrUnk.isBusy && !mgrUnk.isPollInFlight && mgrUnk.mode == .unknown }
        mgrUnk.setThermalBoostEnabled(false) // must NOT wipe preBoostResumeMode while mode == .unknown
        #expect(mgrUnk.mode == .unknown)
        hwUnk.failRestoreID = nil
        mgrUnk.didWake() // triggers refreshHardware(restore: true) -> confirms .system without wiping preBoostResumeMode
        try await wait { !mgrUnk.isBusy && mgrUnk.mode == .system }
        hwUnk.peak = 70
        mgrUnk.poll()
        try await wait { !mgrUnk.isBusy && !mgrUnk.isPollInFlight && mgrUnk.mode == .medium }
        #expect(hwUnk.channels()[0].target == 3000)

        // 2. Startup without helper + external app manual fan MUST NOT enter .unknown or retry auto/ (#519, #531)
        let hwExtManual = MockFans(count: 1)
        hwExtManual.version = 0
        hwExtManual.failRestoreID = 0
        hwExtManual.replaceChannels([FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 3200, target: 3200, manual: true)])
        let mgrExtManual = FanManager(hardware: hwExtManual, start: true, defaults: UserDefaults(suiteName: "hypermac.r25.nohelper.\(UUID().uuidString)")!, thermalBoostConfig: FanThermalBoostConfig(isEnabled: false))
        try await wait { mgrExtManual.fanCount == 1 }
        try await Task.sleep(nanoseconds: 60_000_000)
        #expect(mgrExtManual.mode == .system)
        #expect(!mgrExtManual.isPolling)
        #expect(!hwExtManual.events.contains { $0.hasPrefix("auto/") })
        mgrExtManual.didWake()
        try await Task.sleep(nanoseconds: 60_000_000)
        #expect(mgrExtManual.mode == .system)
        #expect(!mgrExtManual.isPolling)
        #expect(!hwExtManual.events.contains { $0.hasPrefix("auto/") })

        // 3. Stale/out-of-range sample at idx==1 during multi-fan hot boost classifies as .missingSensor (#520)
        let hwStaleHot = MockFans(count: 2) // [6000, 7000]
        hwStaleHot.peak = 92
        hwStaleHot.onSet = { id in
            if id == 0 {
                hwStaleHot.peak = 96
                hwStaleHot.age = 20 // stale!
            }
        }
        let coreStaleHot = FanControlCore(hardware: hwStaleHot, attempts: 1, pause: {})
        #expect(coreStaleHot.apply(target: .perChannel([0: 4000, 1: 4000]), channels: hwStaleHot.channels(), token: coreStaleHot.begin(), enforceHotBoostFloor: true) == .missingSensor)

        // 4. Live actual acceleration (4400 / 5200) during hot 80% boost entry is preserved after cooling below 92°C (#521, #529)
        let hwEntryAcc = MockFans(count: 2) // [6000, 7000], initial actual [2000, 2000]
        hwEntryAcc.actualFollowsTarget = true
        let mgrEntryAcc = FanManager(hardware: hwEntryAcc, start: false, thermalBoostConfig: FanThermalBoostConfig(isEnabled: true, triggerTempC: 90, targetRPM: 3500))
        mgrEntryAcc.checkHelper()
        try await wait { mgrEntryAcc.fanCount == 2 && mgrEntryAcc.isHelperReady }
        hwEntryAcc.peak = 92
        final class EntryAccelBox: @unchecked Sendable {
            private let lock = NSLock()
            private var n = 0
            func next() -> Int { lock.withLock { n += 1; return n } }
        }
        let accelBox = EntryAccelBox()
        hwEntryAcc.onTemperature = {
            let step = accelBox.next()
            if step == 2 {
                // Before Fan 0 write: spike to 96°C and Fan 0 accelerates to 4400 while Fan 1 is 2000
                hwEntryAcc.peak = 96
                var chs = hwEntryAcc.channels()
                chs[0].actual = 4400
                hwEntryAcc.replaceChannels(chs)
            } else if step == 3 {
                // Before Fan 1 write: Fan 1 accelerates to 5200
                var chs = hwEntryAcc.channels()
                chs[1].actual = 5200
                hwEntryAcc.replaceChannels(chs)
            }
        }
        mgrEntryAcc.poll()
        try await wait { !mgrEntryAcc.isBusy && !mgrEntryAcc.isPollInFlight && mgrEntryAcc.mode == .thermalBoost }
        hwEntryAcc.onTemperature = nil
        #expect(hwEntryAcc.channels()[0].target == 4800)
        #expect(hwEntryAcc.channels()[1].target == 5600)
        hwEntryAcc.peak = 91 // cools below 92°C -> releases temporary 80% floor, retains live entry speeds [4400, 5200]!
        mgrEntryAcc.poll()
        try await wait { !mgrEntryAcc.isBusy && !mgrEntryAcc.isPollInFlight && hwEntryAcc.channels()[0].target == 4400 }
        #expect(hwEntryAcc.channels()[1].target == 5200)

        // 5. Supplementary sensor discovery stops after 5 retries on uncatalogued chips (#522) and continues at 60s on catalogued chips (#528)
        let uncat5 = FanSensorCatalogMerge.supplementaryProbeDecision(
            needsInitialDiscovery: false, hasCPU: false, knowsChipCatalog: false,
            missingCatalogKeys: true, supplementaryProbeCount: 4, now: 75, nextSupplementaryProbeAt: 75
        )
        #expect(uncat5.shouldProbe && uncat5.incrementCount)
        let uncat6 = FanSensorCatalogMerge.supplementaryProbeDecision(
            needsInitialDiscovery: false, hasCPU: false, knowsChipCatalog: false,
            missingCatalogKeys: true, supplementaryProbeCount: 5, now: 90, nextSupplementaryProbeAt: 90
        )
        #expect(!uncat6.shouldProbe)
        let catLate5 = FanSensorCatalogMerge.supplementaryProbeDecision(
            needsInitialDiscovery: false, hasCPU: true, knowsChipCatalog: true,
            missingCatalogKeys: true, supplementaryProbeCount: 4, now: 75, nextSupplementaryProbeAt: 75
        )
        #expect(catLate5.shouldProbe && catLate5.incrementCount && catLate5.nextInterval == 60)
        let catLate6 = FanSensorCatalogMerge.supplementaryProbeDecision(
            needsInitialDiscovery: false, hasCPU: true, knowsChipCatalog: true,
            missingCatalogKeys: true, supplementaryProbeCount: 5, now: 135, nextSupplementaryProbeAt: 135
        )
        #expect(catLate6.shouldProbe && !catLate6.incrementCount && catLate6.nextInterval == 60)

        // 6. Auto-Boost below 80% (e.g. 4250 on 6000) with unavailable helper restores System at 96°C (#523)
        let hwHotNoHelper = MockFans(count: 1) // max 6000, 65%=3900, 80%=4800
        hwHotNoHelper.actualFollowsTarget = true
        let mgrHotNoHelper = FanManager(hardware: hwHotNoHelper, start: false, thermalBoostConfig: FanThermalBoostConfig(isEnabled: true, triggerTempC: 90, targetRPM: 4250))
        mgrHotNoHelper.checkHelper()
        try await wait { mgrHotNoHelper.fanCount == 1 && mgrHotNoHelper.isHelperReady }
        hwHotNoHelper.peak = 92
        mgrHotNoHelper.poll()
        try await wait { !mgrHotNoHelper.isBusy && !mgrHotNoHelper.isPollInFlight && mgrHotNoHelper.mode == .thermalBoost }
        #expect(hwHotNoHelper.channels()[0].target == 4250)
        hwHotNoHelper.version = 0
        mgrHotNoHelper.checkHelper()
        try await wait { !mgrHotNoHelper.isHelperReady }
        hwHotNoHelper.peak = 96
        mgrHotNoHelper.poll()
        try await wait { !mgrHotNoHelper.isBusy && !mgrHotNoHelper.isPollInFlight && mgrHotNoHelper.mode == .system }
        #expect(hwHotNoHelper.channels().allSatisfy { $0.manual == false })

        // 7. didWake clears pre-sleep confirmedAutoFanIDs so F1 reappearing manual after partial wake is restored (#524)
        let hwWake = MockFans(count: 2)
        let mgrWake = FanManager(hardware: hwWake, start: false, thermalBoostConfig: FanThermalBoostConfig(isEnabled: false))
        mgrWake.setPopoverVisible(true)
        try await wait { mgrWake.fanCount == 2 && mgrWake.isHelperReady && !mgrWake.isBusy }
        mgrWake.setPopoverVisible(false)
        // Wake discovers only F0
        hwWake.replaceChannels([FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 2000, target: 0, manual: false)])
        mgrWake.didWake()
        try await wait { !mgrWake.isBusy && mgrWake.fanCount == 1 }
        // Later F1 reappears manual!
        hwWake.replaceChannels([
            FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 2000, target: 0, manual: false),
            FanChannel(id: 1, minimum: 1000, maximum: 7000, actual: 2000, target: 2000, manual: true),
        ])
        hwWake.peak = 106
        mgrWake.poll()
        try await wait { !mgrWake.isBusy && !mgrWake.isPollInFlight && hwWake.channels().allSatisfy { $0.manual == false } }

        // 8. Newly discovered manual fan F1 while F0 is in High is NOT ignored (#525)
        let hwNewFan = MockFans(count: 1)
        let mgrNewFan = FanManager(hardware: hwNewFan, start: false, thermalBoostConfig: FanThermalBoostConfig(isEnabled: false))
        mgrNewFan.checkHelper()
        try await wait { mgrNewFan.fanCount == 1 && mgrNewFan.isHelperReady }
        hwNewFan.peak = 70
        mgrNewFan.selectHigh()
        try await wait { !mgrNewFan.isBusy && mgrNewFan.mode == .high }
        hwNewFan.replaceChannels([
            FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 4800, target: 4800, manual: true),
            FanChannel(id: 1, minimum: 1000, maximum: 7000, actual: 2000, target: 2000, manual: true),
        ])
        hwNewFan.peak = 92
        mgrNewFan.poll()
        try await wait { !mgrNewFan.isBusy && !mgrNewFan.isPollInFlight && mgrNewFan.mode == .system }
        #expect(hwNewFan.channels().allSatisfy { $0.manual == false })

        // 9. Pre-boost restoration retry backoff applies to .missingSensor failures during verification (#526)
        let hwMissBackoff = MockFans(count: 1)
        let mgrMissBackoff = FanManager(hardware: hwMissBackoff, start: false, thermalBoostConfig: .defaultConfig)
        mgrMissBackoff.checkHelper()
        try await wait { mgrMissBackoff.fanCount == 1 && mgrMissBackoff.isHelperReady }
        hwMissBackoff.peak = 70
        mgrMissBackoff.selectMedium()
        try await wait { !mgrMissBackoff.isBusy && mgrMissBackoff.mode == .medium }
        hwMissBackoff.peak = 92
        mgrMissBackoff.poll()
        try await wait { !mgrMissBackoff.isBusy && !mgrMissBackoff.isPollInFlight && mgrMissBackoff.mode == .thermalBoost }
        hwMissBackoff.peak = 70
        hwMissBackoff.onSet = { _ in hwMissBackoff.noTemperature = true }
        let setsBeforeMiss = hwMissBackoff.events.filter { $0.hasPrefix("set/") }.count
        for _ in 0..<4 {
            hwMissBackoff.noTemperature = false
            mgrMissBackoff.poll()
            try await wait { !mgrMissBackoff.isBusy && !mgrMissBackoff.isPollInFlight }
        }
        #expect(hwMissBackoff.events.filter { $0.hasPrefix("set/") }.count == setsBeforeMiss + 1)

        // 10. Temporary helper outage during boost release OR Auto-Boost disable preserves Medium and restores it after helper recovers (#527)
        let hwOutage = MockFans(count: 1)
        hwOutage.actualFollowsTarget = true
        let mgrOutage = FanManager(hardware: hwOutage, start: false, thermalBoostConfig: FanThermalBoostConfig(isEnabled: true, triggerTempC: 90, targetRPM: 5000))
        mgrOutage.checkHelper()
        try await wait { mgrOutage.fanCount == 1 && mgrOutage.isHelperReady }
        hwOutage.peak = 70
        mgrOutage.selectMedium()
        try await wait { !mgrOutage.isBusy && mgrOutage.mode == .medium }
        hwOutage.peak = 92
        mgrOutage.poll()
        try await wait { !mgrOutage.isBusy && !mgrOutage.isPollInFlight && mgrOutage.mode == .thermalBoost }
        hwOutage.version = 0
        mgrOutage.checkHelper()
        try await wait { !mgrOutage.isHelperReady }
        hwOutage.peak = 84 // <= 85°C release while helper is down -> falls back to System but preserves Medium!
        mgrOutage.poll()
        try await wait { !mgrOutage.isBusy && !mgrOutage.isPollInFlight && mgrOutage.mode == .system }
        #expect(mgrOutage.isPolling) // bounded helper recovery stays alive
        hwOutage.version = PrivilegedHelper.requiredFanVersion
        mgrOutage.checkHelper()
        try await wait { mgrOutage.isHelperReady }
        hwOutage.peak = 70
        mgrOutage.poll()
        try await wait { !mgrOutage.isBusy && !mgrOutage.isPollInFlight && mgrOutage.mode == .medium }
        #expect(hwOutage.channels()[0].target == 3000)

        // Same rule: disabling Auto-Boost during helper loss also preserves Medium until helper recovers (#527)
        hwOutage.peak = 92
        mgrOutage.poll()
        try await wait { !mgrOutage.isBusy && !mgrOutage.isPollInFlight && mgrOutage.mode == .thermalBoost }
        hwOutage.version = 0
        mgrOutage.checkHelper()
        try await wait { !mgrOutage.isHelperReady }
        mgrOutage.setThermalBoostEnabled(false)
        try await wait { !mgrOutage.isBusy && mgrOutage.mode == .system }
        #expect(mgrOutage.isPolling)
        hwOutage.version = PrivilegedHelper.requiredFanVersion
        mgrOutage.checkHelper()
        try await wait { mgrOutage.isHelperReady }
        hwOutage.peak = 70
        mgrOutage.poll()
        try await wait { !mgrOutage.isBusy && !mgrOutage.isPollInFlight && mgrOutage.mode == .medium }
        #expect(hwOutage.channels()[0].target == 3000)

        // 11. Heat jump (92->96°C) during boost decrease (5500->5250) preserves verified 5500 instead of cancelling boost (#530)
        let hwHotDec = MockFans(count: 1) // max 6000
        hwHotDec.actualFollowsTarget = true
        let mgrHotDec = FanManager(hardware: hwHotDec, start: false, thermalBoostConfig: FanThermalBoostConfig(isEnabled: true, triggerTempC: 90, targetRPM: 5500))
        mgrHotDec.checkHelper()
        try await wait { mgrHotDec.fanCount == 1 && mgrHotDec.isHelperReady }
        hwHotDec.peak = 70
        mgrHotDec.selectMedium()
        try await wait { !mgrHotDec.isBusy && mgrHotDec.mode == .medium }
        hwHotDec.peak = 92
        mgrHotDec.poll()
        try await wait { !mgrHotDec.isBusy && !mgrHotDec.isPollInFlight && mgrHotDec.mode == .thermalBoost }
        #expect(hwHotDec.channels()[0].target == 5500)
        final class JumpHotBox: @unchecked Sendable {
            private let lock = NSLock()
            private var n = 0
            func bump() -> Bool { lock.withLock { n += 1; return n >= 2 } }
        }
        let jumpBox = JumpHotBox()
        hwHotDec.onTemperature = { if jumpBox.bump() { hwHotDec.peak = 96 } }
        mgrHotDec.setThermalBoostTargetRPM(5250) // triggers poll() at 92°C; worker reads 96°C before write!
        try await wait { !mgrHotDec.isBusy && !mgrHotDec.isPollInFlight && hwHotDec.peak == 96 }
        hwHotDec.onTemperature = nil
        #expect(mgrHotDec.mode == .thermalBoost)
        #expect(hwHotDec.channels()[0].target == 5500)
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
            var isHelperBinaryPresent: Bool { inner.isHelperBinaryPresent }
            var setCount: Int { lock.withLock { _setCount } }
            var restoreCount: Int { lock.withLock { _restoreCount } }
            func channels() -> [FanChannel] { lock.withLock { inner.channels() } }
            func helperVersion() -> Int { lock.withLock { inner.helperVersion() } }
            func temperature() -> FanThermalSample? { lock.withLock { inner.temperature() } }
            func setRPM(_ rpm: Int, fan: Int) -> Result<Void, FanWriteFailure> {
                lock.withLock {
                    _setCount += 1
                    return inner.setRPM(rpm, fan: fan)
                }
            }
            func restoreAuto(fan: Int) -> Bool {
                lock.withLock {
                    _restoreCount += 1
                    return inner.restoreAuto(fan: fan)
                }
            }
            func autoIsConfirmed(fans: [Int]) -> Bool { lock.withLock { inner.autoIsConfirmed(fans: fans) } }
        }

        func formatChannels(_ chs: [FanChannel]) -> String {
            chs.map { ch in
                let md = ch.manual.map { $0 ? "1" : "0" } ?? "nil"
                let tg = ch.target.flatMap { $0.isFinite ? String(format: "%.0f", $0) : nil } ?? "nil"
                let ac = ch.actual.flatMap { $0.isFinite ? String(format: "%.0f", $0) : nil } ?? "nil"
                let mx = ch.maximum.isFinite ? String(format: "%.0f", ch.maximum) : "nil"
                return "F\(ch.id)(Md=\(md),Tg=\(tg),Ac=\(ac),Max=\(mx))"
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
        try await wait { manager.mode == .thermalBoost && !manager.isBusy && !manager.isPollInFlight }
        let writesAfterBoost = liveHW.setCount
        for idx in 1...5 {
            try await Task.sleep(nanoseconds: 500_000_000)
            manager.poll()
            try await wait { !manager.isPollInFlight && !manager.isBusy }
            let chs = liveHW.channels()
            let sample = liveHW.temperature()
            print("LIVE_FAN BOOST_POLL_\(idx) mode=\(manager.mode) peak=\(String(format: "%.1f", sample?.peak ?? -1))C writes=\(liveHW.setCount) \(formatChannels(chs))")
            #expect(manager.mode == .thermalBoost)
            #expect(chs.allSatisfy { $0.manual == true })
            #expect(chs.allSatisfy { ch in
                guard ch.maximum.isFinite else { return false }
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
            try await wait { manager.mode == .system && !manager.isBusy && !manager.isPollInFlight }
        } else {
            manager.setThermalBoostEnabled(false)
            try await wait { manager.mode == .system && !manager.isBusy && !manager.isPollInFlight }
        }
        let afterRelease = liveHW.channels()
        print("LIVE_FAN AFTER_RELEASE mode=\(manager.mode) \(formatChannels(afterRelease))")
        #expect(afterRelease.allSatisfy { $0.manual == false })

        // 3. Manual slider adjustment (with Auto-Boost disabled) holds steady across 3 polls without self-tripping
        manager.setThermalBoostEnabled(false)
        try await wait { !manager.isBusy && !manager.isPollInFlight }
        let preSlider = liveHW.channels()
        let maxActual = preSlider.compactMap(\.actual).max() ?? 0
        let maxCap = preSlider.map(\.maximum).filter(\.isFinite).min() ?? 7000
        let pct70RPM = maxCap * 0.70
        let sliderRPM = (pct70RPM >= maxActual + 150) ? pct70RPM : min(maxCap, max(maxCap * 0.80, maxActual + 200))
        manager.setManual(rpm: sliderRPM)
        try await wait { manager.mode == .manual && !manager.isBusy && !manager.isPollInFlight }
        for idx in 1...3 {
            try await Task.sleep(nanoseconds: 500_000_000)
            manager.poll()
            try await wait { !manager.isPollInFlight && !manager.isBusy }
            let chs = liveHW.channels()
            let sample = liveHW.temperature()
            print("LIVE_FAN SLIDER_POLL_\(idx) mode=\(manager.mode) target=\(Int(manager.targetRPM)) peak=\(String(format: "%.1f", sample?.peak ?? -1))C \(formatChannels(chs))")
            #expect(manager.mode == .manual)
            #expect(!manager.safetyTripped)
            #expect(chs.allSatisfy { $0.manual == true })
        }

        // 4. Final restore to automatic control verified on all channels
        manager.selectSystem()
        try await wait { manager.mode == .system && !manager.isBusy && !manager.isPollInFlight }
        let finalAuto = liveHW.channels()
        print("LIVE_FAN FINAL_AUTO mode=\(manager.mode) \(formatChannels(finalAuto))")
        #expect(finalAuto.allSatisfy { $0.manual == false })
    }
}

import Testing
import Foundation
import AppKit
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
    var onChannels: (@Sendable () -> Void)?
    var staleTargetReads = 0
    private var pendingStaleTargets: [Int: (remaining: Int, oldTarget: Double?)] = [:]
    var actualFollowsTarget = false
    var hasFtst = false
    var ftst = 0
    private(set) var events: [String] = []
    private(set) var channelsReadCount = 0
    init(count: Int = 2) {
        fans = (0..<count).map { FanChannel(id: $0, minimum: 1000, maximum: 6000 + Double($0) * 1000,
            actual: 2000, target: 0, manual: false) }
    }
    func channelsRawForCallback() -> [FanChannel] {
        lock.lock(); defer { lock.unlock() }; return fans
    }
    func channels() -> [FanChannel] {
        onChannels?()
        lock.lock(); defer { lock.unlock() }
        channelsReadCount += 1
        var out = fans
        for i in out.indices {
            if let entry = pendingStaleTargets[out[i].id], entry.remaining > 0 {
                out[i].target = entry.oldTarget
                pendingStaleTargets[out[i].id] = (entry.remaining - 1, entry.oldTarget)
            }
        }
        return out
    }
    func clearEvents() { lock.lock(); defer { lock.unlock() }; events.removeAll() }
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
        if hasFtst { ftst = 1 }
        fans[i].manual = true // Simulate mode write succeeding before target write fails.
        if failSetID == fan { return .failure(.targetWrite) }
        if ignoreTargetID != fan {
            if staleTargetReads > 0 {
                pendingStaleTargets[fan] = (staleTargetReads, fans[i].target)
            }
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
        if hasFtst && fans.allSatisfy({ $0.manual == false }) { ftst = 0 }
        return true
    }
    func autoIsConfirmed(fans ids: [Int]) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let modesOK = ids.allSatisfy { id in fans.contains { $0.id == id && $0.manual == false } }
        guard modesOK else { return false }
        guard hasFtst else { return true }
        let otherExternallyManual = fans.contains { !ids.contains($0.id) && $0.manual == true }
        return ftst == 0 || otherExternallyManual
    }
    func replaceChannels(_ channels: [FanChannel]) {
        lock.lock(); defer { lock.unlock() }; fans = channels
    }
    func changeTelemetry(actual: Double?) {
        lock.lock(); defer { lock.unlock() }
        for i in fans.indices { fans[i].actual = actual }
    }
}

private final class LockedBool: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set(_ newValue: Bool) { lock.withLock { value = newValue } }
    func get() -> Bool { lock.withLock { value } }
    func testAndSet() -> Bool {
        lock.withLock {
            if value { return false }
            value = true
            return true
        }
    }
}

private final class LockedInt: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() -> Int {
        lock.withLock { value += 1; return value }
    }
}

private func syncSemaphoreWait(_ sem: DispatchSemaphore, timeout: TimeInterval) -> DispatchTimeoutResult {
    sem.wait(timeout: .now() + timeout)
}

private func syncThreadPause(_ seconds: TimeInterval) {
    Thread.sleep(forTimeInterval: seconds)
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
            if id == 0 {
                // Single-ledger rollback restores only the written Fan 0 and never touches untouched Fan 1 (#771).
                #expect(hw.events.contains("auto/0") && !hw.events.contains("auto/1"))
            } else {
                #expect(hw.events.contains("auto/0") && hw.events.contains("auto/1"))
            }
        }
    }
    @Test func failedRollbackNeverClaimsAutomatic() {
        let hw = MockFans(); hw.failSetID = 1; hw.failRestoreID = 0
        let core = FanControlCore(hardware: hw, attempts: 1, pause: {})
        // Only Fan 0 remained unconfirmed while Fan 1 returned to automatic (#701).
        #expect(core.apply(ratio: 0.8, channels: hw.channels(), token: core.begin()) == .unconfirmed(unrestoredIDs: [0]))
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
        #expect(coreHot.apply(ratio: 0.5, channels: hot.channels(), token: coreHot.begin()) == .unsafeTemperature(isEmergency: false))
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
        #expect(core.apply(ratio: 0.5, channels: hw.channels(), token: core.begin()) == .unsafeTemperature(isEmergency: false))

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
        #expect(core.apply(ratio: 0.8, channels: staleSnapshot, token: core.begin()) == .unsafeTemperature(isEmergency: false))
        #expect(core.apply(ratio: 1.0, channels: staleSnapshot, token: core.begin()) == .applied(targets: [0: 7199]))

        // 3. >= 105°C blocks even 100% and marks isEmergency == true
        hw.peak = 105
        #expect(core.apply(ratio: 1.0, channels: hw.channels(), token: core.begin()) == .unsafeTemperature(isEmergency: true))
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

    @MainActor private func wait(timeout: TimeInterval = 3.0, _ condition: @MainActor () -> Bool) async throws {
        let iterations = max(1, Int((timeout / 0.01).rounded()))
        for _ in 0..<iterations {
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
        // Older v6 helper must be rejected until updated to v7 (#670, #676, #685).
        let hw = MockFans(); hw.version = 6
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

    @Test @MainActor func unifiedCurveIdleWhenCoolProportionalRampUpDownAndSmoothRelease() async throws {
        let suite = "com.opensource.hypermac.tests.unifiedcurve.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let hw = MockFans() // unequal maxima: [6000, 7000]
        hw.actualFollowsTarget = true
        let mgr = FanManager(hardware: hw, start: false, defaults: defaults, autoCurveEnabled: true)
        mgr.checkHelper()
        try await wait { mgr.fanCount == 2 && mgr.isHelperReady }
        #expect(mgr.isPolling) // background monitoring active while autoCurveEnabled

        // 1. At 60°C (<= 85°C): enters waiting .curve with ZERO manual set/ writes; editing curve emits ZERO set/ writes!
        hw.peak = 60
        mgr.poll()
        try await wait { !mgr.isPollInFlight && !mgr.isBusy && mgr.mode == .curve }
        #expect(!mgr.isCurveEngaged)
        #expect(!hw.events.contains { $0.hasPrefix("set/") })

        mgr.setCurveSource(.cpuPeak)
        try await wait { !mgr.isPollInFlight && !mgr.isBusy }
        mgr.updateCurveNode(id: mgr.curveProfile.nodes[3].id, tempC: 101) // edits 100°C -> 101°C (not clamped to 95°C!)
        try await wait { !mgr.isPollInFlight && !mgr.isBusy }
        #expect(mgr.curveProfile.nodes[3].tempC == 101)
        mgr.updateCurveNode(id: mgr.curveProfile.nodes[0].id, tempC: 99) // clamped below node[1] (90°C -> 89°C)
        try await wait { !mgr.isPollInFlight && !mgr.isBusy }
        #expect(mgr.curveProfile.nodes[0].tempC == 89)
        mgr.resetCurveToDefault()
        try await wait { !mgr.isPollInFlight && !mgr.isBusy }
        #expect(mgr.curveProfile.source == .hotspot)
        #expect(mgr.curveProfile.startTempC == 85)
        #expect(!hw.events.contains { $0.hasPrefix("set/") })

        // 2. Proportional ramp UP: 86°C (54%) -> 91°C (73%) -> 97°C (91%, hot-floor step-up without intervening auto/)
        hw.peak = 86
        mgr.poll()
        try await wait { !mgr.isPollInFlight && !mgr.isBusy && mgr.isCurveEngaged }
        let t86 = hw.channels()[0].target!
        #expect(abs(t86 - 3240) <= 5) // 54% of 6000

        hw.peak = 91
        mgr.poll()
        try await wait { !mgr.isPollInFlight && !mgr.isBusy && (hw.channels()[0].target ?? 0) > t86 + 500 }
        let t91 = hw.channels()[0].target!
        #expect(abs(t91 - 4380) <= 5) // 73% of 6000

        let autosBefore97 = hw.events.filter { $0.hasPrefix("auto/") }.count
        hw.peak = 97
        mgr.poll()
        try await wait { !mgr.isPollInFlight && !mgr.isBusy && (hw.channels()[0].target ?? 0) > t91 + 500 }
        let t97 = hw.channels()[0].target!
        #expect(abs(t97 - 5460) <= 5) // 91% of 6000
        #expect(hw.events.filter { $0.hasPrefix("auto/") }.count == autosBefore97) // NO intervening auto/ on 91->97 step-up!
        #expect(!mgr.safetyTripped)

        // 3. Proportional ramp DOWN: 97°C -> 91°C (below 92°C hot floor release) -> 87°C -> 82°C (taper) -> 80°C (returns to System!)
        hw.peak = 91
        mgr.poll()
        try await wait { !mgr.isPollInFlight && !mgr.isBusy && (hw.channels()[0].target ?? 9999) < t97 - 500 }
        let down91 = hw.channels()[0].target!
        #expect(abs(down91 - 4380) <= 5)

        hw.peak = 87
        mgr.poll()
        try await wait { !mgr.isPollInFlight && !mgr.isBusy && (hw.channels()[0].target ?? 9999) < down91 - 500 }
        let down87 = hw.channels()[0].target!
        #expect(abs(down87 - 3480) <= 5)

        hw.peak = 82
        mgr.poll()
        try await wait { !mgr.isPollInFlight && !mgr.isBusy && (hw.channels()[0].target ?? 9999) < down87 - 500 }
        let down82 = hw.channels()[0].target!
        #expect(down82 < down87 && mgr.isCurveEngaged) // smooth taper between 80..85°C

        hw.peak = 80 // <= releaseTempC -> returns cleanly to macOS System while staying in .curve waiting!
        mgr.poll()
        try await wait { !mgr.isPollInFlight && !mgr.isBusy && !mgr.isCurveEngaged }
        #expect(mgr.mode == .curve)
        #expect(hw.channels().allSatisfy { $0.manual == false })

        // 4. Selecting System explicitly disables & persists autoCurveEnabled -> stays in .system at 70°C and 92°C!
        mgr.selectSystem()
        try await wait { !mgr.isBusy && mgr.mode == .system }
        #expect(!mgr.autoCurveEnabled)
        #expect(FanCurveProfile.loadAutoCurveEnabled(from: defaults, defaultValue: true) == false)
        let setsAfterSystem = hw.events.filter { $0.hasPrefix("set/") }.count
        hw.peak = 70
        mgr.poll()
        try await wait { !mgr.isPollInFlight && !mgr.isBusy }
        hw.peak = 92
        mgr.poll()
        try await wait { !mgr.isPollInFlight && !mgr.isBusy }
        #expect(mgr.mode == .system)
        #expect(hw.events.filter { $0.hasPrefix("set/") }.count == setsAfterSystem)
    }

    @Test @MainActor func unifiedCurveTransitionsEntryFloorHotHysteresisAndRecovery() async throws {
        // 1. Legacy hypermac.fan.thermalBoost.v1 opt-out (isEnabled: false) is honored on upgrade
        let legSuite = "com.opensource.hypermac.tests.legacyoptout.\(UUID().uuidString)"
        let legDefaults = UserDefaults(suiteName: legSuite)!
        defer { legDefaults.removePersistentDomain(forName: legSuite) }
        let legacyJSON = Data("{\"isEnabled\":false,\"triggerTempC\":90,\"targetRPM\":7000}".utf8)
        legDefaults.set(legacyJSON, forKey: "hypermac.fan.thermalBoost.v1")
        let hwLeg = MockFans()
        hwLeg.peak = 92
        let mgrLeg = FanManager(hardware: hwLeg, start: true, defaults: legDefaults)
        try await wait { !mgrLeg.isBusy && mgrLeg.fanCount == 2 && mgrLeg.isHelperReady }
        mgrLeg.poll()
        try await wait { !mgrLeg.isPollInFlight && !mgrLeg.isBusy }
        #expect(mgrLeg.mode == .system)
        #expect(!mgrLeg.autoCurveEnabled)
        #expect(!hwLeg.events.contains { $0.hasPrefix("set/") })

        // 2. Startup with start: true & popover closed stays polling and engages at 90°C via the real 2.5s timer (#611)
        let startSuite = "com.opensource.hypermac.tests.autostart.\(UUID().uuidString)"
        let startDefaults = UserDefaults(suiteName: startSuite)!
        defer { startDefaults.removePersistentDomain(forName: startSuite) }
        let hwStart = MockFans()
        hwStart.peak = 70
        let mgrStart = FanManager(hardware: hwStart, start: true, defaults: startDefaults)
        try await wait { !mgrStart.isBusy && mgrStart.fanCount == 2 && mgrStart.isHelperReady }
        #expect(mgrStart.isPolling)
        #expect(mgrStart.autoCurveEnabled)
        hwStart.peak = 90
        try await wait(timeout: 5.0) { !mgrStart.isBusy && !mgrStart.isPollInFlight && mgrStart.mode == .curve && mgrStart.isCurveEngaged }
        mgrStart.selectSystem()
        try await wait { !mgrStart.isBusy && mgrStart.mode == .system }

        // 3. High -> Theo nhiệt at 60°C (steady & mid-write) restores auto cleanly; High -> Theo nhiệt at 86°C drops from 80% to 54%
        let hwTrans = MockFans(count: 2)
        hwTrans.actualFollowsTarget = true
        let mgrTrans = try await ready(hwTrans)
        hwTrans.peak = 60
        mgrTrans.selectHigh()
        try await wait { !mgrTrans.isBusy && mgrTrans.mode == .high }
        mgrTrans.selectCurve()
        try await wait { !mgrTrans.isBusy && !mgrTrans.isPollInFlight && mgrTrans.mode == .curve && !mgrTrans.isCurveEngaged }
        #expect(hwTrans.channels().allSatisfy { $0.manual == false })
        #expect(mgrTrans.autoCurveEnabled)

        // Mid-write High -> Theo nhiệt at 60°C supersedes High and leaves waiting Curve with auto fans
        let beganH = DispatchSemaphore(value: 0), releaseH = DispatchSemaphore(value: 0)
        hwTrans.onSet = { id in if id == 0 { beganH.signal(); _ = releaseH.wait(timeout: .now() + 2) } }
        mgrTrans.selectHigh()
        try await wait { beganH.wait(timeout: .now()) == .success }
        mgrTrans.selectCurve()
        releaseH.signal()
        hwTrans.onSet = nil
        try await wait { !mgrTrans.isBusy && !mgrTrans.isPollInFlight && mgrTrans.mode == .curve && !mgrTrans.isCurveEngaged }
        #expect(hwTrans.channels().allSatisfy { $0.manual == false })

        // High (80%) -> Theo nhiệt at 86°C drops cleanly to 54% (does NOT latch High's 80% into curveEntryActualFloor!)
        hwTrans.peak = 86
        mgrTrans.selectHigh()
        try await wait { !mgrTrans.isBusy && mgrTrans.mode == .high }
        #expect(hwTrans.channels()[0].target == 4800)
        mgrTrans.selectCurve()
        try await wait { !mgrTrans.isBusy && !mgrTrans.isPollInFlight && mgrTrans.mode == .curve && mgrTrans.isCurveEngaged }
        #expect(abs((hwTrans.channels()[0].target ?? 0) - 3240) <= 5)

        // Toggling systemWhenCool false -> true at 60°C releases to System immediately; systemWhenCool == false persists across edits (#610)
        hwTrans.peak = 35 // set temp BEFORE triggering reconcile so there is no race!
        mgrTrans.setCurveSystemWhenCool(false)
        try await wait { !mgrTrans.isBusy && !mgrTrans.isPollInFlight && mgrTrans.isCurveEngaged && hwTrans.channels()[0].target == 3000 }
        #expect(hwTrans.channels()[0].target == 3000) // 50% first node
        mgrTrans.updateCurveNode(id: mgrTrans.curveProfile.nodes[0].id, speedPercent: 45)
        try await wait { !mgrTrans.isBusy && !mgrTrans.isPollInFlight }
        #expect(mgrTrans.curveProfile.systemWhenCool == false) // preserved across edit!
        hwTrans.peak = 60
        mgrTrans.setCurveSystemWhenCool(true)
        try await wait { !mgrTrans.isBusy && !mgrTrans.isPollInFlight && mgrTrans.mode == .curve && !mgrTrans.isCurveEngaged }
        #expect(hwTrans.channels().allSatisfy { $0.manual == false })

        // 4. Multi-fan asymmetric entry [5000, 2000] at 86°C preserves Fan 0 while heating (87°C), emits 0 spam at steady 86°C,
        //    and clears entry floor when cooling (94°C -> 90°C -> 86°C -> 82°C)
        let hwAsym = MockFans(count: 2)
        hwAsym.replaceChannels([
            FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 5000, target: 0, manual: false),
            FanChannel(id: 1, minimum: 1000, maximum: 6000, actual: 2000, target: 0, manual: false),
        ])
        hwAsym.actualFollowsTarget = true
        let mgrAsym = FanManager(hardware: hwAsym, start: false, autoCurveEnabled: true)
        mgrAsym.checkHelper()
        try await wait { mgrAsym.fanCount == 2 && mgrAsym.isHelperReady }
        hwAsym.peak = 86
        mgrAsym.poll()
        try await wait { !mgrAsym.isBusy && !mgrAsym.isPollInFlight && mgrAsym.isCurveEngaged }
        #expect(hwAsym.channels()[0].target == 5000)
        #expect(abs((hwAsym.channels()[1].target ?? 0) - 3240) <= 5)

        // Steady-state 86.0 / 86.2°C emits ZERO repeated writes!
        let writesSteady = hwAsym.events.filter { $0.hasPrefix("set/") }.count
        for t in [86.0, 86.2, 86.0] {
            hwAsym.peak = t
            mgrAsym.poll()
            try await wait { !mgrAsym.isBusy && !mgrAsym.isPollInFlight }
        }
        #expect(hwAsym.events.filter { $0.hasPrefix("set/") }.count == writesSteady)

        // Rising 86°C -> 88°C keeps Fan 0 >= 5000 while raising Fan 1
        hwAsym.peak = 88
        mgrAsym.poll()
        try await wait { !mgrAsym.isBusy && !mgrAsym.isPollInFlight && (hwAsym.channels()[1].target ?? 0) > 3600 }
        #expect((hwAsym.channels()[0].target ?? 0) >= 5000)

        // Cooling from fast entry (94°C with actual 5900) slows down smoothly at 90°C, 86°C, 82°C
        let hwCool = MockFans(count: 1)
        hwCool.replaceChannels([FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 5900, target: 0, manual: false)])
        hwCool.actualFollowsTarget = true
        let mgrCool = FanManager(hardware: hwCool, start: false, autoCurveEnabled: true)
        mgrCool.checkHelper()
        try await wait { mgrCool.fanCount == 1 && mgrCool.isHelperReady }
        hwCool.peak = 94
        mgrCool.curveProfile = FanCurveProfile(source: .hotspot, nodes: [
            FanCurveNode(tempC: 85, speedPercent: 50),
            FanCurveNode(tempC: 90, speedPercent: 70),
            FanCurveNode(tempC: 95, speedPercent: 100),
        ], systemWhenCool: true)
        // Enter at 95°C (6000 > 5900 + 50)
        hwCool.peak = 95
        mgrCool.poll()
        try await wait { !mgrCool.isBusy && !mgrCool.isPollInFlight && mgrCool.isCurveEngaged }
        hwCool.peak = 90
        mgrCool.poll()
        try await wait { !mgrCool.isBusy && !mgrCool.isPollInFlight && (hwCool.channels()[0].target ?? 9999) < 5000 }
        #expect(abs((hwCool.channels()[0].target ?? 0) - 4200) <= 5) // slowed down from 6000 to 4200!

        // 5. GPU overheat (cpuPeak = 78°C, overall peak = 96°C) triggers 80% hot floor even with .cpuAverage source,
        //    holds 80% at 94°C (hotFloorLatched hysteresis), and releases at 91.5°C!
        let hwGPU = MockFans(count: 1) // max 6000
        hwGPU.actualFollowsTarget = true
        let mgrGPU = FanManager(hardware: hwGPU, start: false, autoCurveEnabled: true)
        mgrGPU.curveProfile = FanCurveProfile(source: .cpuAverage, nodes: FanCurveProfile.defaultProfile.nodes, systemWhenCool: true)
        mgrGPU.checkHelper()
        try await wait { mgrGPU.fanCount == 1 && mgrGPU.isHelperReady }
        hwGPU.cpuAverage = 78
        hwGPU.peak = 96
        mgrGPU.poll()
        try await wait { !mgrGPU.isBusy && !mgrGPU.isPollInFlight && mgrGPU.isCurveEngaged }
        #expect(hwGPU.channels()[0].target == 4800) // 80% hot floor!
        hwGPU.peak = 94 // inside 95/92 hysteresis -> stays engaged at 80%!
        mgrGPU.poll()
        try await wait { !mgrGPU.isBusy && !mgrGPU.isPollInFlight }
        #expect(mgrGPU.isCurveEngaged && hwGPU.channels()[0].target == 4800)
        hwGPU.peak = 91.5 // <= 92°C releases hot floor + cpuAverage 78 <= 80°C -> returns to System!
        mgrGPU.poll()
        try await wait { !mgrGPU.isBusy && !mgrGPU.isPollInFlight && !mgrGPU.isCurveEngaged }
        #expect(mgrGPU.mode == .curve)
        #expect(hwGPU.channels()[0].manual == false)
    }

    @Test @MainActor func unifiedCurveSafetyTripsExternalYieldSleepWakeAndHardwareGuards() async throws {
        // 1. 105°C safety trip keeps waiting .curve, stays tripped at 82°C, and clears safetyTripped + errorMessage below 80°C
        let hwTrip = MockFans(count: 1)
        hwTrip.actualFollowsTarget = true
        let mgrTrip = FanManager(hardware: hwTrip, start: false, autoCurveEnabled: true)
        mgrTrip.checkHelper()
        try await wait { mgrTrip.fanCount == 1 && mgrTrip.isHelperReady }
        hwTrip.peak = 90
        mgrTrip.poll()
        try await wait { !mgrTrip.isBusy && !mgrTrip.isPollInFlight && mgrTrip.isCurveEngaged }
        hwTrip.peak = 106
        mgrTrip.poll()
        try await wait { !mgrTrip.isBusy && !mgrTrip.isPollInFlight && !mgrTrip.isCurveEngaged && mgrTrip.safetyTripped }
        #expect(mgrTrip.mode == .curve)
        hwTrip.peak = 82 // still >= recoveryTempC (80°C) -> stays tripped!
        mgrTrip.poll()
        try await wait { !mgrTrip.isPollInFlight && !mgrTrip.isBusy }
        #expect(mgrTrip.safetyTripped)
        hwTrip.peak = 78 // < recoveryTempC (80°C) -> clears banner cleanly while waiting in .curve!
        mgrTrip.poll()
        try await wait { !mgrTrip.isPollInFlight && !mgrTrip.isBusy && !mgrTrip.safetyTripped }
        #expect(mgrTrip.errorMessage == nil)

        // 2. Rejected Medium at 96°C while in engaged .curve does NOT disable persisted autoCurveEnabled
        let medSuite = "com.opensource.hypermac.tests.medreject.\(UUID().uuidString)"
        let medDefaults = UserDefaults(suiteName: medSuite)!
        defer { medDefaults.removePersistentDomain(forName: medSuite) }
        FanCurveProfile.saveAutoCurveEnabled(true, to: medDefaults)
        let hwMed = MockFans(count: 1)
        hwMed.actualFollowsTarget = true
        let mgrMed = FanManager(hardware: hwMed, start: false, defaults: medDefaults, autoCurveEnabled: true)
        mgrMed.checkHelper()
        try await wait { mgrMed.fanCount == 1 && mgrMed.isHelperReady }
        hwMed.peak = 96
        mgrMed.poll()
        try await wait { !mgrMed.isBusy && !mgrMed.isPollInFlight && mgrMed.isCurveEngaged }
        mgrMed.selectMedium()
        try await wait { !mgrMed.isBusy && mgrMed.errorMessage != nil }
        #expect(mgrMed.autoCurveEnabled == true)
        #expect(FanCurveProfile.loadAutoCurveEnabled(from: medDefaults, defaultValue: false) == true)

        // 3. Refused Medium (when helper lost) leaves engaged .curve intact; helper unavailable below 80% at 96°C restores System
        let hwRef = MockFans(count: 1) // max 6000
        hwRef.actualFollowsTarget = true
        let mgrRef = FanManager(hardware: hwRef, start: false, autoCurveEnabled: true)
        mgrRef.checkHelper()
        try await wait { mgrRef.fanCount == 1 && mgrRef.isHelperReady }
        hwRef.peak = 90 // 70% = 4200 (between 65%=3900 and 80%=4800)
        mgrRef.poll()
        try await wait { !mgrRef.isBusy && !mgrRef.isPollInFlight && mgrRef.isCurveEngaged }
        hwRef.version = 0
        mgrRef.checkHelper()
        try await wait { !mgrRef.isHelperReady }
        mgrRef.selectMedium() // refused! must NOT clear isCurveEngaged
        #expect(mgrRef.isCurveEngaged)
        hwRef.peak = 96 // < 80% while helper down -> must restore System safely!
        mgrRef.poll()
        try await wait { !mgrRef.isBusy && !mgrRef.isPollInFlight && !mgrRef.isCurveEngaged }
        #expect(hwRef.channels().allSatisfy { $0.manual == false })

        // 4. External mutation (!allManual or target drift) at 90°C yields cleanly to .system without 2.5s tug-of-war
        let hwExt = MockFans(count: 1)
        hwExt.actualFollowsTarget = true
        let mgrExt = FanManager(hardware: hwExt, start: false, autoCurveEnabled: true)
        mgrExt.checkHelper()
        try await wait { mgrExt.fanCount == 1 && mgrExt.isHelperReady }
        hwExt.peak = 90
        mgrExt.poll()
        try await wait { !mgrExt.isBusy && !mgrExt.isPollInFlight && mgrExt.isCurveEngaged }
        var drifted = hwExt.channels()
        drifted[0].target = 2500
        hwExt.replaceChannels(drifted)
        mgrExt.poll()
        try await wait { !mgrExt.isBusy && !mgrExt.isPollInFlight && mgrExt.mode == .system }
        let setsAfterYield = hwExt.events.filter { $0.hasPrefix("set/") }.count
        mgrExt.poll()
        try await wait { !mgrExt.isBusy && !mgrExt.isPollInFlight }
        #expect(mgrExt.mode == .system)
        #expect(hwExt.events.filter { $0.hasPrefix("set/") }.count == setsAfterYield)

        // 5. Partial wake (F0 only, then F1 manual at 70°C) restores F1 even when autoCurveEnabled == true
        let hwWake = MockFans(count: 2)
        let mgrWake = FanManager(hardware: hwWake, start: false, autoCurveEnabled: true)
        mgrWake.setPopoverVisible(true)
        try await wait { mgrWake.fanCount == 2 && mgrWake.isHelperReady && !mgrWake.isBusy }
        mgrWake.setPopoverVisible(false)
        hwWake.replaceChannels([FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 2000, target: 0, manual: false)])
        mgrWake.didWake()
        try await wait { !mgrWake.isBusy && mgrWake.fanCount == 1 }
        hwWake.replaceChannels([
            FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 2000, target: 0, manual: false),
            FanChannel(id: 1, minimum: 1000, maximum: 7000, actual: 2000, target: 2000, manual: true),
        ])
        hwWake.peak = 70
        mgrWake.poll()
        try await wait { !mgrWake.isBusy && !mgrWake.isPollInFlight && hwWake.channels().allSatisfy { $0.manual == false } }

        // 6. Startup & wake without helper + external manual fan MUST NOT enter .unknown or send auto/
        let hwNoH = MockFans(count: 1)
        hwNoH.version = 0
        hwNoH.failRestoreID = 0
        hwNoH.replaceChannels([FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 3200, target: 3200, manual: true)])
        let mgrNoH = FanManager(
            hardware: hwNoH,
            start: true,
            defaults: UserDefaults(suiteName: "hypermac.nohelper.\(UUID().uuidString)")!,
            autoCurveEnabled: false
        )
        try await wait { mgrNoH.fanCount == 1 }
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(mgrNoH.mode == .system)
        #expect(!mgrNoH.isPolling)
        #expect(!hwNoH.events.contains { $0.hasPrefix("auto/") })
        mgrNoH.didWake()
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(mgrNoH.mode == .system)
        #expect(!hwNoH.events.contains { $0.hasPrefix("auto/") })

        // 7. Write failure sets 10s backoff (no retry storm) and clears isCurveEngaged
        let hwFail = MockFans(count: 1)
        let mgrFail = FanManager(hardware: hwFail, start: false, autoCurveEnabled: true)
        mgrFail.checkHelper()
        try await wait { mgrFail.fanCount == 1 && mgrFail.isHelperReady }
        hwFail.failSetID = 0
        hwFail.peak = 92
        mgrFail.poll()
        try await wait { !mgrFail.isBusy && !mgrFail.isPollInFlight && mgrFail.errorMessage != nil }
        #expect(!mgrFail.isCurveEngaged)
        let setsAfterFail = hwFail.events.filter { $0.hasPrefix("set/") }.count
        for _ in 0..<3 {
            mgrFail.poll()
            try await wait { !mgrFail.isBusy && !mgrFail.isPollInFlight }
        }
        #expect(hwFail.events.filter { $0.hasPrefix("set/") }.count == setsAfterFail)

        // 8. Core safety guards: catalog merge, supplementary discovery scheduling, stale sample at idx==1, and NaN F0Mx recovery
        let catalog = ["Tp09", "Tp0T", "Tg05", "Tg0D", "Tg0L", "TW0P"]
        let merged = FanSensorCatalogMerge.merge(
            existing: [SMCSensorKey(code: 1, name: "Tg0D", label: "GPU 1", group: .gpu, dataType: 0)],
            newlyFound: [
                SMCSensorKey(code: 3, name: "Tg05", label: "GPU 1", group: .gpu, dataType: 0),
                SMCSensorKey(code: 4, name: "Tp09", label: "CPU 1", group: .cpu, dataType: 0),
            ],
            catalogOrder: catalog
        )
        #expect(merged.map(\.name) == ["Tp09", "Tg05", "Tg0D"])
        #expect(merged.filter { $0.group == .gpu }.map(\.label) == ["GPU 1", "GPU 2"])
        #expect(!FanSensorCatalogMerge.supplementaryProbeDecision(
            needsInitialDiscovery: false, hasCPU: false, knowsChipCatalog: false,
            missingCatalogKeys: true, supplementaryProbeCount: 5, now: 90, nextSupplementaryProbeAt: 90
        ).shouldProbe)
        #expect(FanSensorCatalogMerge.supplementaryProbeDecision(
            needsInitialDiscovery: false, hasCPU: true, knowsChipCatalog: true,
            missingCatalogKeys: true, supplementaryProbeCount: 5, now: 135, nextSupplementaryProbeAt: 135
        ).shouldProbe)

        let hwStaleHot = MockFans(count: 2)
        hwStaleHot.peak = 92
        hwStaleHot.onSet = { id in if id == 0 { hwStaleHot.peak = 96; hwStaleHot.age = 20 } }
        let coreStale = FanControlCore(hardware: hwStaleHot, attempts: 1, pause: {})
        #expect(coreStale.apply(target: .perChannel([0: 4000, 1: 4000]), channels: hwStaleHot.channels(), token: coreStale.begin(), enforceHotBoostFloor: true) == .missingSensor)

        // Rejected selectCurve() at 106°C surfaces errorMessage and clears when cooled
        let hw106 = MockFans(count: 1)
        let mgr106 = try await ready(hw106)
        hw106.peak = 106
        mgr106.selectCurve()
        try await wait { !mgr106.isPollInFlight && mgr106.errorMessage != nil }
        hw106.peak = 60
        mgr106.poll()
        try await wait { !mgr106.isPollInFlight && mgr106.errorMessage == nil }
    }

    @Test @MainActor func round29UnifiedCurveRegressionsAndCoreSafetyCoverage() async throws {
        // 1. Clicking Theo nhiệt while engaged Curve has an in-flight High write recovers into engaged Curve (#595, #597, #602)
        let hwCancel = MockFans(count: 2)
        hwCancel.actualFollowsTarget = true
        let mgrCancel = FanManager(hardware: hwCancel, start: false, autoCurveEnabled: true)
        mgrCancel.checkHelper()
        try await wait { mgrCancel.fanCount == 2 && mgrCancel.isHelperReady }
        hwCancel.peak = 90
        mgrCancel.poll()
        try await wait { !mgrCancel.isBusy && !mgrCancel.isPollInFlight && mgrCancel.isCurveEngaged }
        let hitHigh = DispatchSemaphore(value: 0), relHigh = DispatchSemaphore(value: 0)
        hwCancel.onSet = { id in if id == 0 { hitHigh.signal(); _ = relHigh.wait(timeout: .now() + 2) } }
        mgrCancel.selectHigh()
        try await wait { hitHigh.wait(timeout: .now()) == .success }
        mgrCancel.selectCurve()
        hwCancel.onSet = nil
        relHigh.signal()
        try await wait { !mgrCancel.isBusy && !mgrCancel.isPollInFlight && mgrCancel.mode == .curve }
        #expect(mgrCancel.autoCurveEnabled)
        // Once macOS slows fans back down below curve target at 90°C, Curve engages cleanly!
        hwCancel.changeTelemetry(actual: 2000)
        mgrCancel.poll()
        try await wait { !mgrCancel.isBusy && !mgrCancel.isPollInFlight && mgrCancel.mode == .curve && mgrCancel.isCurveEngaged }
        #expect(mgrCancel.autoCurveEnabled)

        // 2. Entry floor clears on cooling from peak (86->94->90->85) and forces reapply even on flat curve segment (#596, #601)
        let hwFlat = MockFans(count: 2)
        hwFlat.replaceChannels([
            FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 5000, target: 0, manual: false),
            FanChannel(id: 1, minimum: 1000, maximum: 6000, actual: 2000, target: 0, manual: false),
        ])
        hwFlat.actualFollowsTarget = true
        let mgrFlat = FanManager(hardware: hwFlat, start: false, autoCurveEnabled: true)
        mgrFlat.curveProfile = FanCurveProfile(source: .hotspot, nodes: [
            FanCurveNode(tempC: 85, speedPercent: 50),
            FanCurveNode(tempC: 90, speedPercent: 50),
            FanCurveNode(tempC: 95, speedPercent: 85),
            FanCurveNode(tempC: 100, speedPercent: 100),
        ], systemWhenCool: true)
        mgrFlat.checkHelper()
        try await wait { mgrFlat.fanCount == 2 && mgrFlat.isHelperReady }
        hwFlat.peak = 90
        mgrFlat.poll()
        try await wait { !mgrFlat.isBusy && !mgrFlat.isPollInFlight && mgrFlat.isCurveEngaged }
        #expect(hwFlat.channels()[0].target == 5000 && hwFlat.channels()[1].target == 3000)
        hwFlat.peak = 94
        mgrFlat.poll()
        try await wait { !mgrFlat.isBusy && !mgrFlat.isPollInFlight }
        hwFlat.peak = 88 // cooled > 1°C below 94°C peak -> clears 5000 floor & reapplies 3000 even on flat 50% segment!
        mgrFlat.poll()
        try await wait { !mgrFlat.isBusy && !mgrFlat.isPollInFlight && hwFlat.channels()[0].target == 3000 }
        #expect(hwFlat.channels()[1].target == 3000)

        // 3. Medium/High applied clears in-memory autoCurveEnabled so safety trips & external drift stay in .system (#598),
        //    while sleep/wake reloads persisted autoCurveEnabled (#578)
        let fixedSuite = "com.opensource.hypermac.tests.fixedyield.\(UUID().uuidString)"
        let fixedDefaults = UserDefaults(suiteName: fixedSuite)!
        defer { fixedDefaults.removePersistentDomain(forName: fixedSuite) }
        FanCurveProfile.saveAutoCurveEnabled(true, to: fixedDefaults)
        let hwFixed = MockFans(count: 1)
        hwFixed.actualFollowsTarget = true
        let mgrFixed = FanManager(hardware: hwFixed, start: false, defaults: fixedDefaults, autoCurveEnabled: true)
        mgrFixed.checkHelper()
        try await wait { mgrFixed.fanCount == 1 && mgrFixed.isHelperReady }
        hwFixed.peak = 70
        mgrFixed.selectMedium()
        try await wait { !mgrFixed.isBusy && mgrFixed.mode == .medium }
        hwFixed.peak = 96 // Medium (50%) trips safety -> stays in .system, does NOT bounce into .curve!
        mgrFixed.poll()
        try await wait { !mgrFixed.isBusy && !mgrFixed.isPollInFlight && mgrFixed.mode == .system && mgrFixed.safetyTripped }
        mgrFixed.poll()
        try await wait { !mgrFixed.isBusy && !mgrFixed.isPollInFlight }
        #expect(mgrFixed.mode == .system && !mgrFixed.isCurveEngaged)
        #expect(FanCurveProfile.loadAutoCurveEnabled(from: fixedDefaults, defaultValue: false) == true)

        // 4. Continuous Curve (systemWhenCool == false) entering from macOS System at 96°C with fast fan (5900) uses floorToLiveActual (#599)
        let hwCont96 = MockFans(count: 1)
        hwCont96.replaceChannels([FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 5900, target: 0, manual: false)])
        hwCont96.actualFollowsTarget = true
        let mgrCont96 = FanManager(hardware: hwCont96, start: false, autoCurveEnabled: true)
        mgrCont96.curveProfile = FanCurveProfile(source: .hotspot, nodes: FanCurveProfile.defaultProfile.nodes, systemWhenCool: false)
        mgrCont96.checkHelper()
        try await wait { mgrCont96.fanCount == 1 && mgrCont96.isHelperReady }
        hwCont96.peak = 96
        mgrCont96.poll()
        try await wait { !mgrCont96.isBusy && !mgrCont96.isPollInFlight && mgrCont96.isCurveEngaged }
        #expect(hwCont96.channels()[0].target == 5900)
        #expect(!mgrCont96.safetyTripped)

        // 5. Editing unrelated node (100°C -> 101°C) while tapering at 83°C does NOT release early (#600, #607)
        let hwTap = MockFans(count: 1)
        hwTap.actualFollowsTarget = true
        let mgrTap = FanManager(hardware: hwTap, start: false, autoCurveEnabled: true)
        mgrTap.checkHelper()
        try await wait { mgrTap.fanCount == 1 && mgrTap.isHelperReady }
        hwTap.peak = 86
        mgrTap.poll()
        try await wait { !mgrTap.isBusy && !mgrTap.isPollInFlight && mgrTap.isCurveEngaged }
        hwTap.peak = 83
        mgrTap.poll()
        try await wait { !mgrTap.isBusy && !mgrTap.isPollInFlight && mgrTap.isCurveEngaged }
        mgrTap.updateCurveNode(id: mgrTap.curveProfile.nodes[3].id, tempC: 101)
        try await wait { !mgrTap.isBusy && !mgrTap.isPollInFlight }
        #expect(mgrTap.isCurveEngaged && hwTap.channels()[0].manual == true)

        // 6. Cancelling pending manual slider debounce at 86°C with macOS fans at 5000 RPM does NOT slow fans (#603)
        let hwDeb = MockFans(count: 2)
        hwDeb.replaceChannels([
            FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 5000, target: 0, manual: false),
            FanChannel(id: 1, minimum: 1000, maximum: 7000, actual: 5000, target: 0, manual: false),
        ])
        hwDeb.peak = 86
        let mgrDeb = try await ready(hwDeb)
        mgrDeb.setManual(rpm: 3000) // pending 0.35s debounce, fans still manual == false!
        mgrDeb.selectCurve()
        try await wait { !mgrDeb.isBusy && !mgrDeb.isPollInFlight }
        #expect(mgrDeb.mode == .curve && !mgrDeb.isCurveEngaged) // 3240/3780 < 5000 -> stays in macOS System, zero slowdown!
        #expect(!hwDeb.events.contains { $0.hasPrefix("set/") })

        // 7. Waiting Curve yields cleanly when an external controller takes manual control of a confirmed-auto fan (#604)
        let hwExtWait = MockFans(count: 2)
        let mgrExtWait = FanManager(hardware: hwExtWait, start: true, defaults: UserDefaults(suiteName: "hypermac.extwait.\(UUID().uuidString)")!, autoCurveEnabled: true)
        try await wait { !mgrExtWait.isBusy && mgrExtWait.fanCount == 2 && mgrExtWait.isHelperReady }
        hwExtWait.peak = 70
        mgrExtWait.poll()
        try await wait { !mgrExtWait.isPollInFlight && mgrExtWait.mode == .curve && !mgrExtWait.isCurveEngaged }
        hwExtWait.replaceChannels([
            FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 5000, target: 5000, manual: true),
            FanChannel(id: 1, minimum: 1000, maximum: 6000, actual: 2000, target: 0, manual: false),
        ])
        hwExtWait.peak = 86
        mgrExtWait.poll()
        try await wait { !mgrExtWait.isPollInFlight && mgrExtWait.mode == .system }
        #expect(!hwExtWait.events.contains { $0.hasPrefix("set/") })
        #expect(hwExtWait.channels()[0].target == 5000)

        // 8. Newly discovered auto Fan 1 while Curve owns Fan 0 reconciles without disabling Curve (#605)
        let hwGrow = MockFans(count: 1)
        hwGrow.actualFollowsTarget = true
        let mgrGrow = FanManager(hardware: hwGrow, start: false, autoCurveEnabled: true)
        mgrGrow.checkHelper()
        try await wait { mgrGrow.fanCount == 1 && mgrGrow.isHelperReady }
        hwGrow.peak = 88
        mgrGrow.poll()
        try await wait { !mgrGrow.isBusy && !mgrGrow.isPollInFlight && mgrGrow.isCurveEngaged }
        hwGrow.replaceChannels([
            FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 3720, target: 3720, manual: true),
            FanChannel(id: 1, minimum: 1000, maximum: 6000, actual: 2000, target: 0, manual: false),
        ])
        hwGrow.peak = 90
        mgrGrow.poll()
        try await wait { !mgrGrow.isBusy && !mgrGrow.isPollInFlight && mgrGrow.mode == .curve && !mgrGrow.isCurveEngaged }
        #expect(mgrGrow.autoCurveEnabled) // NOT disabled!
        mgrGrow.poll()
        try await wait { !mgrGrow.isBusy && !mgrGrow.isPollInFlight && mgrGrow.isCurveEngaged }
        #expect(hwGrow.channels().allSatisfy { $0.manual == true && $0.target == 4200 })

        // 9. Continuous Curve does NOT bypass safetyTripped at 82°C before recoveryTempC (80°C) (#606)
        let hwRec82 = MockFans(count: 1)
        hwRec82.actualFollowsTarget = true
        let mgrRec82 = FanManager(hardware: hwRec82, start: false, autoCurveEnabled: true)
        mgrRec82.curveProfile = FanCurveProfile(source: .hotspot, nodes: FanCurveProfile.defaultProfile.nodes, systemWhenCool: false)
        mgrRec82.checkHelper()
        try await wait { mgrRec82.fanCount == 1 && mgrRec82.isHelperReady }
        hwRec82.peak = 90
        mgrRec82.poll()
        try await wait { !mgrRec82.isBusy && !mgrRec82.isPollInFlight && mgrRec82.isCurveEngaged }
        hwRec82.peak = 106
        mgrRec82.poll()
        try await wait { !mgrRec82.isBusy && !mgrRec82.isPollInFlight && mgrRec82.safetyTripped }
        hwRec82.peak = 82
        mgrRec82.poll()
        try await wait { !mgrRec82.isBusy && !mgrRec82.isPollInFlight }
        #expect(mgrRec82.safetyTripped && !mgrRec82.isCurveEngaged) // stays tripped at 82°C!
        hwRec82.peak = 78
        mgrRec82.poll()
        try await wait { !mgrRec82.isBusy && !mgrRec82.isPollInFlight && !mgrRec82.safetyTripped }

        // 10. Missing telemetry while Curve is waiting clears stale lastCurveTempC and surfaces error (#608)
        let hwMissW = MockFans(count: 1)
        let mgrMissW = FanManager(hardware: hwMissW, start: false, autoCurveEnabled: true)
        mgrMissW.checkHelper()
        try await wait { mgrMissW.fanCount == 1 && mgrMissW.isHelperReady }
        hwMissW.peak = 60
        mgrMissW.poll()
        try await wait { !mgrMissW.isPollInFlight && mgrMissW.lastCurveTempC == 60 }
        hwMissW.noTemperature = true
        mgrMissW.poll()
        try await wait { !mgrMissW.isPollInFlight && mgrMissW.lastCurveTempC == nil && mgrMissW.errorMessage != nil }

        // 11. Hardware-independent FanControlCore fail-closed guards (#612):
        //     (a) F0Mx becomes NaN after initial snapshot -> .missingSensor, zero writes
        let hwNaNCore = MockFans(count: 2)
        let coreNaN = FanControlCore(hardware: hwNaNCore, attempts: 1, pause: {})
        let validSnap = hwNaNCore.channels()
        hwNaNCore.replaceChannels([
            FanChannel(id: 0, minimum: 1000, maximum: .nan, actual: 2000, target: 0, manual: false),
            FanChannel(id: 1, minimum: 1000, maximum: 7000, actual: 2000, target: 0, manual: false),
        ])
        #expect(coreNaN.apply(target: .proportional(0.8), channels: validSnap, token: coreNaN.begin()) == .missingSensor)
        #expect(!hwNaNCore.events.contains { $0.hasPrefix("set/") })

        //     (b) Fan 1 accelerates to 5200 during Fan 0 write with floorToLiveActual -> Fan 1 gets 5200, recorded in raisedByActual
        let hwAccCore = MockFans(count: 2) // [6000, 7000]
        hwAccCore.peak = 90
        hwAccCore.onSet = { id in
            if id == 0 {
                var chs = hwAccCore.channels()
                chs[1].actual = 5200
                hwAccCore.replaceChannels(chs)
            }
        }
        let coreAcc = FanControlCore(hardware: hwAccCore, attempts: 1, pause: {})
        final class MapBox: @unchecked Sendable {
            private let lock = NSLock()
            var raised: [Int: Int] = [:]
            func set(_ m: [Int: Int]) { lock.withLock { raised = m } }
            func get() -> [Int: Int] { lock.withLock { raised } }
        }
        let mapBox = MapBox()
        let resAcc = coreAcc.apply(
            target: .perChannel([0: 3500, 1: 3500]),
            channels: hwAccCore.channels(),
            token: coreAcc.begin(),
            floorToLiveActual: true,
            enforceHotBoostFloor: true,
            onBoostAdjustments: { m, _ in mapBox.set(m) }
        )
        #expect(resAcc == .applied(targets: [0: 3500, 1: 5200]))
        #expect(mapBox.get()[1] == 5200)

        //     (c) Cancellation during pre-write temperature read produces ZERO set/ writes
        let hwCancelCore = MockFans(count: 1)
        let coreCancel = FanControlCore(hardware: hwCancelCore, attempts: 1, pause: {})
        let tok = coreCancel.begin()
        hwCancelCore.onTemperature = { _ = coreCancel.begin() }
        #expect(coreCancel.apply(target: .proportional(0.8), channels: hwCancelCore.channels(), token: tok) == .superseded)
        #expect(!hwCancelCore.events.contains { $0.hasPrefix("set/") })

        //     (d) Restored core safety rejections (#632):
        //         - At 96°C, Fan 1 accelerates to 6900 during Fan 0 write while target is 5600 -> .unsafeTemperature, 0 Fan 1 writes, rollback
        let hwAccReject = MockFans(count: 2) // [6000, 7000]
        hwAccReject.peak = 96
        hwAccReject.onSet = { id in
            if id == 0 {
                var chs = hwAccReject.channels()
                chs[1].actual = 6900
                hwAccReject.replaceChannels(chs)
            }
        }
        let coreAccReject = FanControlCore(hardware: hwAccReject, attempts: 1, pause: {})
        #expect(coreAccReject.apply(target: .proportional(0.8), channels: hwAccReject.channels(), token: coreAccReject.begin()) == .unsafeTemperature(isEmergency: false))
        #expect(!hwAccReject.events.contains { $0.hasPrefix("set/1/") })
        #expect(hwAccReject.channels().allSatisfy { $0.manual == false })

        //         - Fan 0 accelerates to 5900 during pre-write read at 96°C while target is 4800 -> .unsafeTemperature, 0 writes
        let hwF0Acc = MockFans(count: 1)
        hwF0Acc.peak = 96
        hwF0Acc.onTemperature = {
            var chs = hwF0Acc.channels()
            chs[0].actual = 5900
            hwF0Acc.replaceChannels(chs)
        }
        let coreF0Acc = FanControlCore(hardware: hwF0Acc, attempts: 1, pause: {})
        #expect(coreF0Acc.apply(target: .proportional(0.8), channels: hwF0Acc.channels(), token: coreF0Acc.begin()) == .unsafeTemperature(isEmergency: false))
        #expect(!hwF0Acc.events.contains { $0.hasPrefix("set/") })

        //         - At 104°C, -5 RPM downward ratchet on HyperMac-owned manual fan -> .unsafeTemperature, rollback (#783)
        let hwRatchet = MockFans(count: 1)
        hwRatchet.actualFollowsTarget = true
        hwRatchet.peak = 90
        let coreRatchet = FanControlCore(hardware: hwRatchet, attempts: 1, pause: {})
        #expect(coreRatchet.apply(target: .perChannel([0: 5000]), channels: hwRatchet.channels(), token: coreRatchet.begin()) == .applied(targets: [0: 5000]))
        hwRatchet.peak = 104
        #expect(coreRatchet.apply(target: .perChannel([0: 4995]), channels: hwRatchet.channels(), token: coreRatchet.begin()) == .unsafeTemperature(isEmergency: false))
        #expect(hwRatchet.channels().allSatisfy { $0.manual == false })

        //         - Fresh 92->96°C crossing between Fan 0 and Fan 1 writes with enforceHotBoostFloor -> .unsafeTemperature(isEmergency: false), rollback
        let hwCross = MockFans(count: 2)
        hwCross.peak = 92
        hwCross.onSet = { id in if id == 0 { hwCross.peak = 96 } }
        let coreCross = FanControlCore(hardware: hwCross, attempts: 1, pause: {})
        #expect(coreCross.apply(target: .perChannel([0: 4000, 1: 4000]), channels: hwCross.channels(), token: coreCross.begin(), enforceHotBoostFloor: true) == .unsafeTemperature(isEmergency: false))
        #expect(hwCross.channels().allSatisfy { $0.manual == false })

        //         - Fresh 92->106°C crossing between Fan 0 and Fan 1 writes with enforceHotBoostFloor -> .unsafeTemperature(isEmergency: true) (#659, #666)
        let hwCrossEmerg = MockFans(count: 2)
        hwCrossEmerg.peak = 92
        hwCrossEmerg.onSet = { id in if id == 0 { hwCrossEmerg.peak = 106 } }
        let coreCrossEmerg = FanControlCore(hardware: hwCrossEmerg, attempts: 1, pause: {})
        #expect(coreCrossEmerg.apply(target: .perChannel([0: 4000, 1: 4000]), channels: hwCrossEmerg.channels(), token: coreCrossEmerg.begin(), enforceHotBoostFloor: true) == .unsafeTemperature(isEmergency: true))
        #expect(hwCrossEmerg.channels().allSatisfy { $0.manual == false })
    }

    @Test @MainActor func round30UnifiedCurveRecoveryStepDownYieldAndDebounceSafety() async throws {
        // 1. Single transient missing-sensor glitch while engaged at 90°C recovers immediately on next valid 90°C poll (#614)
        let hwGlitch = MockFans(count: 2)
        hwGlitch.actualFollowsTarget = true
        let mgrGlitch = FanManager(hardware: hwGlitch, start: false, autoCurveEnabled: true)
        mgrGlitch.checkHelper()
        try await wait { mgrGlitch.fanCount == 2 && mgrGlitch.isHelperReady }
        hwGlitch.peak = 90
        mgrGlitch.poll()
        try await wait { !mgrGlitch.isBusy && !mgrGlitch.isPollInFlight && mgrGlitch.isCurveEngaged }
        hwGlitch.noTemperature = true
        mgrGlitch.poll()
        try await wait { !mgrGlitch.isBusy && !mgrGlitch.isPollInFlight && !mgrGlitch.isCurveEngaged && mgrGlitch.safetyTripped }
        hwGlitch.changeTelemetry(actual: 2000)
        hwGlitch.noTemperature = false
        hwGlitch.peak = 90
        mgrGlitch.poll()
        try await wait { !mgrGlitch.isBusy && !mgrGlitch.isPollInFlight && mgrGlitch.isCurveEngaged && !mgrGlitch.safetyTripped }

        // 2. Cooling 100°C -> 94°C -> 93°C -> 92.5°C steps down proportionally (<= 180 RPM/step) instead of staying pinned at 100% (#615)
        let hwHotDown = MockFans(count: 1) // max 6000
        hwHotDown.actualFollowsTarget = true
        let mgrHotDown = FanManager(hardware: hwHotDown, start: false, autoCurveEnabled: true)
        mgrHotDown.checkHelper()
        try await wait { mgrHotDown.fanCount == 1 && mgrHotDown.isHelperReady }
        hwHotDown.peak = 100
        mgrHotDown.poll()
        try await wait { !mgrHotDown.isBusy && !mgrHotDown.isPollInFlight && hwHotDown.channels()[0].target == 6000 }
        hwHotDown.peak = 94
        mgrHotDown.poll()
        try await wait { !mgrHotDown.isBusy && !mgrHotDown.isPollInFlight && (hwHotDown.channels()[0].target ?? 9999) < 6000 }
        let step1 = hwHotDown.channels()[0].target!
        #expect(step1 >= 5800 && step1 < 6000)
        hwHotDown.peak = 93
        mgrHotDown.poll()
        try await wait { !mgrHotDown.isBusy && !mgrHotDown.isPollInFlight && (hwHotDown.channels()[0].target ?? 9999) < step1 }

        // 3. External controller taking manual control on the VERY FIRST poll after startup yields without overwriting (#616, #620, #623)
        let hwExtFirst = MockFans(count: 2)
        let mgrExtFirst = FanManager(hardware: hwExtFirst, start: true, defaults: UserDefaults(suiteName: "hypermac.extfirst.\(UUID().uuidString)")!, autoCurveEnabled: true)
        try await wait { !mgrExtFirst.isBusy && mgrExtFirst.fanCount == 2 && mgrExtFirst.isHelperReady }
        hwExtFirst.replaceChannels([
            FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 5000, target: 5000, manual: true),
            FanChannel(id: 1, minimum: 1000, maximum: 6000, actual: 2000, target: 0, manual: false),
        ])
        hwExtFirst.peak = 86
        mgrExtFirst.poll()
        try await wait { !mgrExtFirst.isPollInFlight && !mgrExtFirst.isBusy && mgrExtFirst.mode == .system }
        #expect(!mgrExtFirst.autoCurveEnabled)
        #expect(!hwExtFirst.events.contains { $0.hasPrefix("set/") })
        #expect(hwExtFirst.channels()[0].target == 5000)

        // 4. Lowering curve nodes at steady 88°C clears entry floor so Fan 0 drops to the edited curve (#617)
        let hwEditFloor = MockFans(count: 2)
        hwEditFloor.replaceChannels([
            FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 5000, target: 0, manual: false),
            FanChannel(id: 1, minimum: 1000, maximum: 6000, actual: 2000, target: 0, manual: false),
        ])
        hwEditFloor.actualFollowsTarget = true
        let mgrEditFloor = FanManager(hardware: hwEditFloor, start: false, autoCurveEnabled: true)
        mgrEditFloor.checkHelper()
        try await wait { mgrEditFloor.fanCount == 2 && mgrEditFloor.isHelperReady }
        hwEditFloor.peak = 88
        mgrEditFloor.poll()
        try await wait { !mgrEditFloor.isBusy && !mgrEditFloor.isPollInFlight && mgrEditFloor.isCurveEngaged }
        #expect(hwEditFloor.channels()[0].target == 5000)
        mgrEditFloor.updateCurveNode(id: mgrEditFloor.curveProfile.nodes[0].id, speedPercent: 35)
        try await wait { !mgrEditFloor.isBusy && !mgrEditFloor.isPollInFlight }
        mgrEditFloor.updateCurveNode(id: mgrEditFloor.curveProfile.nodes[1].id, speedPercent: 40)
        try await wait { !mgrEditFloor.isBusy && !mgrEditFloor.isPollInFlight && (hwEditFloor.channels()[0].target ?? 9999) < 3000 }
        #expect(abs((hwEditFloor.channels()[0].target ?? 0) - 2280) <= 10)

        // 5. Missing-sensor warning clears on valid 96°C telemetry even when needsSpeedup == false (#618, #622, #631)
        let hwSens96 = MockFans(count: 1)
        hwSens96.replaceChannels([FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 5900, target: 0, manual: false)])
        let mgrSens96 = FanManager(hardware: hwSens96, start: false, autoCurveEnabled: true)
        mgrSens96.checkHelper()
        try await wait { mgrSens96.fanCount == 1 && mgrSens96.isHelperReady }
        hwSens96.noTemperature = true
        mgrSens96.poll()
        try await wait { !mgrSens96.isPollInFlight && mgrSens96.errorMessage != nil }
        hwSens96.noTemperature = false
        hwSens96.peak = 96
        mgrSens96.poll()
        try await wait { !mgrSens96.isPollInFlight && mgrSens96.errorMessage == nil && mgrSens96.lastCurveTempC == 96 }

        // 6. Fresh install (no key in defaults): High -> willSleep stops timer -> didWake reloads autoCurveEnabled == true and engages via real timer (#624, #728, #750)
        let freshWakeSuite = "com.opensource.hypermac.tests.freshwake.\(UUID().uuidString)"
        let freshWakeDefaults = UserDefaults(suiteName: freshWakeSuite)!
        defer { freshWakeDefaults.removePersistentDomain(forName: freshWakeSuite) }
        let hwFW = MockFans(count: 1)
        let mgrFW = FanManager(hardware: hwFW, start: true, defaults: freshWakeDefaults, pollInterval: 0.05)
        try await wait { !mgrFW.isBusy && mgrFW.fanCount == 1 && mgrFW.isHelperReady }
        #expect(mgrFW.autoCurveEnabled)
        mgrFW.selectHigh()
        try await wait { !mgrFW.isBusy && mgrFW.mode == .high }
        #expect(!mgrFW.autoCurveEnabled)
        mgrFW.willSleep()
        #expect(!mgrFW.isPolling)
        hwFW.peak = 90
        let fwReads = hwFW.channelsReadCount
        mgrFW.didWake()
        // Wait for the real wake timer (no manual poll() call) to engage Curve automatically (#750).
        try await wait(timeout: 3.0) { hwFW.channelsReadCount > fwReads && !mgrFW.isBusy && !mgrFW.isPollInFlight && mgrFW.mode == .curve && mgrFW.isCurveEngaged && mgrFW.isPolling }

        // 7. Cancelling 0.35s manual slider debounce at 83°C preserves engaged Curve & cooling hysteresis (#628)
        let hwDeb83 = MockFans(count: 1)
        hwDeb83.actualFollowsTarget = true
        let mgrDeb83 = FanManager(hardware: hwDeb83, start: false, autoCurveEnabled: true)
        mgrDeb83.checkHelper()
        try await wait { mgrDeb83.fanCount == 1 && mgrDeb83.isHelperReady }
        hwDeb83.peak = 86
        mgrDeb83.poll()
        try await wait { !mgrDeb83.isBusy && !mgrDeb83.isPollInFlight && mgrDeb83.isCurveEngaged }
        hwDeb83.peak = 83
        mgrDeb83.poll()
        try await wait { !mgrDeb83.isBusy && !mgrDeb83.isPollInFlight && mgrDeb83.isCurveEngaged }
        let targetBeforeDeb = hwDeb83.channels()[0].target!
        mgrDeb83.setManual(rpm: 4000) // pending 0.35s debounce!
        mgrDeb83.selectCurve()
        try await wait { !mgrDeb83.isBusy && !mgrDeb83.isPollInFlight }
        #expect(mgrDeb83.mode == .curve && mgrDeb83.isCurveEngaged)
        #expect(hwDeb83.channels()[0].target == targetBeforeDeb)

        // 8. Simultaneous external mutation on owned Fan 0 + new auto Fan 1 yields to .system (#629)
        let hwSimul = MockFans(count: 1)
        hwSimul.actualFollowsTarget = true
        let mgrSimul = FanManager(hardware: hwSimul, start: false, autoCurveEnabled: true)
        mgrSimul.checkHelper()
        try await wait { mgrSimul.fanCount == 1 && mgrSimul.isHelperReady }
        hwSimul.peak = 88
        mgrSimul.poll()
        try await wait { !mgrSimul.isBusy && !mgrSimul.isPollInFlight && mgrSimul.isCurveEngaged }
        hwSimul.replaceChannels([
            FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 5000, target: 5000, manual: true),
            FanChannel(id: 1, minimum: 1000, maximum: 6000, actual: 2000, target: 0, manual: false),
        ])
        hwSimul.peak = 90
        mgrSimul.poll()
        try await wait { !mgrSimul.isBusy && !mgrSimul.isPollInFlight && mgrSimul.mode == .system }
        #expect(!mgrSimul.autoCurveEnabled)

        // 9. Explicit selectCurve() after 106°C trip at 90°C re-engages safely (#619)
        let hwManualRe = MockFans(count: 1)
        hwManualRe.actualFollowsTarget = true
        let mgrManualRe = FanManager(hardware: hwManualRe, start: false, autoCurveEnabled: true)
        mgrManualRe.checkHelper()
        try await wait { mgrManualRe.fanCount == 1 && mgrManualRe.isHelperReady }
        hwManualRe.peak = 90
        mgrManualRe.poll()
        try await wait { !mgrManualRe.isBusy && !mgrManualRe.isPollInFlight && mgrManualRe.isCurveEngaged }
        hwManualRe.peak = 106
        mgrManualRe.poll()
        try await wait { !mgrManualRe.isBusy && !mgrManualRe.isPollInFlight && mgrManualRe.safetyTripped }
        hwManualRe.changeTelemetry(actual: 2000)
        hwManualRe.peak = 90
        mgrManualRe.selectCurve()
        try await wait { !mgrManualRe.isBusy && !mgrManualRe.isPollInFlight && mgrManualRe.isCurveEngaged }
    }

    @Test @MainActor func convergenceOwnershipCancellationEmergencyAndWarningInvariants() async throws {
        // 1A. Multi-fan System->Curve takeover with Ftst: external controller takes Fan 1 during Fan 0 write (#604, #645, #652)
        let hwExtF1 = MockFans(count: 2)
        hwExtF1.hasFtst = true
        hwExtF1.peak = 86
        hwExtF1.onSet = { id in
            if id == 0 {
                var chs = hwExtF1.channels()
                chs[1].manual = true
                chs[1].target = 6000
                hwExtF1.replaceChannels(chs)
                hwExtF1.ftst = 1
            }
        }
        let mgrExtF1 = FanManager(hardware: hwExtF1, start: false, autoCurveEnabled: true)
        mgrExtF1.checkHelper()
        try await wait { mgrExtF1.fanCount == 2 && mgrExtF1.isHelperReady }
        mgrExtF1.poll()
        try await wait { !mgrExtF1.isBusy && !mgrExtF1.isPollInFlight && mgrExtF1.mode == .system && !mgrExtF1.autoCurveEnabled }
        #expect(!hwExtF1.events.contains { $0.hasPrefix("set/1/") })
        #expect(!hwExtF1.events.contains("auto/1"))
        #expect(hwExtF1.events.contains("auto/0"))
        #expect(hwExtF1.channels()[0].manual == false)
        #expect(hwExtF1.channels()[1].manual == true && hwExtF1.channels()[1].target == 6000)
        #expect(hwExtF1.ftst == 1) // Global Ftst preserved for external Fan 1!

        // 1B. Unconfirmed takeover rollback (.missingSensorUnconfirmed) keeps ONLY written Fan 0 in overriddenFanIDs (#653, #658, #665)
        let hwUnconfF0 = MockFans(count: 2)
        hwUnconfF0.hasFtst = true
        hwUnconfF0.peak = 86
        hwUnconfF0.failRestoreID = 0
        hwUnconfF0.onSet = { id in
            if id == 0 {
                hwUnconfF0.noTemperature = true // triggers .missingSensorUnconfirmed([0])!
            }
        }
        let mgrUnconfF0 = FanManager(hardware: hwUnconfF0, start: false, autoCurveEnabled: true)
        mgrUnconfF0.checkHelper()
        try await wait { mgrUnconfF0.fanCount == 2 && mgrUnconfF0.isHelperReady }
        mgrUnconfF0.poll()
        try await wait(timeout: 5.0) { !mgrUnconfF0.isBusy && !mgrUnconfF0.isPollInFlight && mgrUnconfF0.mode == .unknown }
        #expect(!hwUnconfF0.events.contains("auto/1"))
        // External controller claims Fan 1 while HyperMac is in .unknown([0]); shutdown restores ONLY Fan 0!
        var chUnconf = hwUnconfF0.channels()
        chUnconf[1].manual = true; chUnconf[1].target = 6100
        hwUnconfF0.replaceChannels(chUnconf)
        hwUnconfF0.clearEvents()
        hwUnconfF0.failRestoreID = nil
        mgrUnconfF0.restoreSystemSync()
        #expect(hwUnconfF0.events.contains("auto/0"))
        #expect(!hwUnconfF0.events.contains("auto/1"))
        #expect(hwUnconfF0.channels()[1].manual == true && hwUnconfF0.channels()[1].target == 6100)

        // 1C. Cancelled takeover while Fan 0 was written and Fan 1 is externally manual -> zero auto/1 or set/1 (#658, #686)
        let hwCancTake = MockFans(count: 2)
        hwCancTake.hasFtst = true
        hwCancTake.peak = 88
        let takeBegan = DispatchSemaphore(value: 0), takeRel = DispatchSemaphore(value: 0)
        hwCancTake.onSet = { id in
            if id == 0 {
                var chs = hwCancTake.channels()
                chs[1].manual = true
                chs[1].target = 5800
                hwCancTake.replaceChannels(chs)
                hwCancTake.ftst = 1
                takeBegan.signal()
                _ = takeRel.wait(timeout: .now() + 2)
            }
        }
        let mgrCancTake = FanManager(hardware: hwCancTake, start: false, autoCurveEnabled: true)
        mgrCancTake.checkHelper()
        try await wait { mgrCancTake.fanCount == 2 && mgrCancTake.isHelperReady }
        mgrCancTake.poll()
        try await wait { takeBegan.wait(timeout: .now()) == .success }
        mgrCancTake.selectCurve()
        takeRel.signal()
        try await wait { !mgrCancTake.isBusy && !mgrCancTake.isPollInFlight && mgrCancTake.mode == .system && !mgrCancTake.autoCurveEnabled }
        #expect(!hwCancTake.events.contains("auto/1"))
        #expect(!hwCancTake.events.contains { $0.hasPrefix("set/1/") })
        #expect(hwCancTake.channels()[1].manual == true && hwCancTake.channels()[1].target == 5800)

        // 2. Engaged Curve -> High starts hardware write -> slider debounce -> selectCurve() recovers cleanly (#634, #640, #646)
        let hwTriple = MockFans(count: 2)
        hwTriple.actualFollowsTarget = true
        hwTriple.peak = 90
        let mgrTriple = FanManager(hardware: hwTriple, start: false, autoCurveEnabled: true)
        mgrTriple.checkHelper()
        try await wait { mgrTriple.fanCount == 2 && mgrTriple.isHelperReady }
        mgrTriple.poll()
        try await wait { !mgrTriple.isBusy && !mgrTriple.isPollInFlight && mgrTriple.isCurveEngaged }
        let hiStart = DispatchSemaphore(value: 0), hiRelease = DispatchSemaphore(value: 0)
        hwTriple.onSet = { id in
            if id == 0 { hiStart.signal(); _ = hiRelease.wait(timeout: .now() + 2) }
        }
        mgrTriple.selectHigh()
        try await wait { hiStart.wait(timeout: .now()) == .success }
        mgrTriple.setManual(rpm: 3500) // cancels running High via cancelPending(), 0.35s debounce
        mgrTriple.selectCurve()        // within 0.35s debounce!
        hiRelease.signal()
        hwTriple.onSet = nil
        try await wait { !mgrTriple.isBusy && !mgrTriple.isPollInFlight && mgrTriple.mode == .curve }
        #expect(mgrTriple.autoCurveEnabled)
        // Once temperature rises above High's spun-up speed (94°C), Curve immediately engages instead of staying stuck in System (#634)
        hwTriple.peak = 94
        mgrTriple.poll()
        try await wait { !mgrTriple.isBusy && !mgrTriple.isPollInFlight && mgrTriple.mode == .curve && mgrTriple.isCurveEngaged }
        #expect(mgrTriple.autoCurveEnabled)

        // 3. State 2 unconfirmed rollback (manual==false but Ftst==1 -> autoIsConfirmed==false) retries restore instead of slowing automatic fan (#638, #647)
        let hwFtstStuck = MockFans(count: 1)
        hwFtstStuck.hasFtst = true
        hwFtstStuck.peak = 86
        let mgrFtstStuck = FanManager(hardware: hwFtstStuck, start: false, autoCurveEnabled: true)
        mgrFtstStuck.checkHelper()
        try await wait { mgrFtstStuck.fanCount == 1 && mgrFtstStuck.isHelperReady }
        let stBegan = DispatchSemaphore(value: 0), stRel = DispatchSemaphore(value: 0)
        hwFtstStuck.onSet = { _ in stBegan.signal(); _ = stRel.wait(timeout: .now() + 2) }
        mgrFtstStuck.selectHigh()
        try await wait { stBegan.wait(timeout: .now()) == .success }
        // Keep Ftst=1 on rollback while macOS spins Fan 0 at 5000 RPM
        hwFtstStuck.onRestore = { _ in
            var chs = hwFtstStuck.channels()
            chs[0].actual = 5000
            chs[0].manual = false
            hwFtstStuck.replaceChannels(chs)
        }
        mgrFtstStuck.selectCurve()
        hwFtstStuck.onSet = nil
        hwFtstStuck.failRestoreID = 0 // makes first rollback unconfirmed
        stRel.signal()
        // Wait for State 2 poll to retry restore and enter .unknown instead of writing 3240 RPM
        try await wait(timeout: 5.0) { !mgrFtstStuck.isBusy && !mgrFtstStuck.isPollInFlight && mgrFtstStuck.mode == .unknown }
        #expect(!hwFtstStuck.events.contains("set/0/3240"))

        // 4A. >= 105°C first seen during write (92->106°C) sets emergencyOverheatLatch and blocks re-entry at 90°C (#635, #641, #643, #659)
        let hwEmergW = MockFans(count: 2)
        hwEmergW.actualFollowsTarget = true
        hwEmergW.peak = 90
        let mgrEmergW = FanManager(hardware: hwEmergW, start: false, autoCurveEnabled: true)
        mgrEmergW.checkHelper()
        try await wait { mgrEmergW.fanCount == 2 && mgrEmergW.isHelperReady }
        mgrEmergW.poll()
        try await wait { !mgrEmergW.isBusy && !mgrEmergW.isPollInFlight && mgrEmergW.isCurveEngaged }
        hwEmergW.onSet = { id in if id == 0 { hwEmergW.peak = 106 } }
        hwEmergW.peak = 94
        mgrEmergW.poll()
        try await wait { !mgrEmergW.isBusy && !mgrEmergW.isPollInFlight && mgrEmergW.safetyTripped }
        hwEmergW.onSet = nil
        // Drop live actual speed to 2000 RPM and clear backoff so ONLY emergencyOverheatLatch blocks re-entry (#703).
        hwEmergW.changeTelemetry(actual: 2000)
        // Tap Theo nhiệt while STILL at 106°C -> must NOT clear emergency latch (#636, #644)
        hwEmergW.peak = 106
        mgrEmergW.selectCurve()
        try await wait { !mgrEmergW.isBusy && !mgrEmergW.isPollInFlight }
        mgrEmergW.clearWriteBackoffForTesting()
        hwEmergW.peak = 90
        mgrEmergW.poll()
        try await wait { !mgrEmergW.isBusy && !mgrEmergW.isPollInFlight }
        #expect(!mgrEmergW.isCurveEngaged) // Latch stayed intact!
        // Tap Theo nhiệt -> Medium at 106°C -> must NOT leave pendingManualLatchClear armed (#678)
        hwEmergW.peak = 106
        mgrEmergW.selectCurve()
        mgrEmergW.selectMedium()
        try await wait { !mgrEmergW.isBusy && !mgrEmergW.isPollInFlight }
        mgrEmergW.clearWriteBackoffForTesting()
        hwEmergW.peak = 90
        mgrEmergW.poll()
        try await wait { !mgrEmergW.isBusy && !mgrEmergW.isPollInFlight }
        #expect(!mgrEmergW.isCurveEngaged)
        // Tap Theo nhiệt at 90°C when macOS already spins fans fast (needsSpeedup == false) -> clears safetyTripped too (#660)
        hwEmergW.changeTelemetry(actual: 6500)
        mgrEmergW.selectCurve()
        try await wait { !mgrEmergW.isBusy && !mgrEmergW.isPollInFlight }
        #expect(!mgrEmergW.safetyTripped)

        // 4B. 106°C during write cancelled by selectCurve() during rollback still preserves emergency latch (#689, #703)
        let hwCancEmerg = MockFans(count: 2)
        hwCancEmerg.actualFollowsTarget = true
        hwCancEmerg.peak = 90
        let mgrCancEmerg = FanManager(hardware: hwCancEmerg, start: false, autoCurveEnabled: true)
        mgrCancEmerg.checkHelper()
        try await wait { mgrCancEmerg.fanCount == 2 && mgrCancEmerg.isHelperReady }
        mgrCancEmerg.poll()
        try await wait { !mgrCancEmerg.isBusy && !mgrCancEmerg.isPollInFlight && mgrCancEmerg.isCurveEngaged }
        let rbPause = DispatchSemaphore(value: 0), rbGo = DispatchSemaphore(value: 0)
        hwCancEmerg.onSet = { id in if id == 0 { hwCancEmerg.peak = 106 } }
        hwCancEmerg.onRestore = { id in
            if id == 0 { rbPause.signal(); _ = rbGo.wait(timeout: .now() + 2) }
        }
        hwCancEmerg.peak = 94
        mgrCancEmerg.poll()
        try await wait { rbPause.wait(timeout: .now()) == .success }
        hwCancEmerg.changeTelemetry(actual: 2000)
        hwCancEmerg.peak = 90
        mgrCancEmerg.selectCurve() // cancels during rollback!
        rbGo.signal()
        hwCancEmerg.onSet = nil; hwCancEmerg.onRestore = nil
        try await wait { !mgrCancEmerg.isBusy && !mgrCancEmerg.isPollInFlight }
        mgrCancEmerg.clearWriteBackoffForTesting()
        hwCancEmerg.changeTelemetry(actual: 2000)
        hwCancEmerg.peak = 90
        mgrCancEmerg.poll()
        try await wait { !mgrCancEmerg.isBusy && !mgrCancEmerg.isPollInFlight }
        #expect(!mgrCancEmerg.isCurveEngaged) // 106°C emergency survived cancellation!

        // 5A. State 4: 106°C + owned Fan 0 manual==false trips overheat with mode == .curve & isPolling == true (#661)
        let hwS4Over = MockFans(count: 1)
        hwS4Over.actualFollowsTarget = true
        hwS4Over.peak = 90
        let mgrS4Over = FanManager(hardware: hwS4Over, start: false, autoCurveEnabled: true)
        mgrS4Over.checkHelper()
        try await wait { mgrS4Over.fanCount == 1 && mgrS4Over.isHelperReady }
        mgrS4Over.poll()
        try await wait { !mgrS4Over.isBusy && !mgrS4Over.isPollInFlight && mgrS4Over.isCurveEngaged }
        var chOver = hwS4Over.channels(); chOver[0].manual = false
        hwS4Over.replaceChannels(chOver)
        hwS4Over.peak = 106
        mgrS4Over.poll()
        try await wait { !mgrS4Over.isBusy && !mgrS4Over.isPollInFlight && mgrS4Over.safetyTripped }
        #expect(mgrS4Over.safetyTripCause == .overheating)
        #expect(mgrS4Over.mode == .curve)
        #expect(mgrS4Over.isPolling)

        // 5B. State 4: owned Fan 0 mutated to 5000 + newly discovered Fan 1 with target==nil -> yields with ZERO auto/0 or auto/1 (#648, #667)
        let hwS4NewNil = MockFans(count: 1)
        hwS4NewNil.actualFollowsTarget = true
        hwS4NewNil.peak = 88
        let mgrS4NewNil = FanManager(hardware: hwS4NewNil, start: false, autoCurveEnabled: true)
        mgrS4NewNil.checkHelper()
        try await wait { mgrS4NewNil.fanCount == 1 && mgrS4NewNil.isHelperReady }
        mgrS4NewNil.poll()
        try await wait { !mgrS4NewNil.isBusy && !mgrS4NewNil.isPollInFlight && mgrS4NewNil.isCurveEngaged }
        hwS4NewNil.clearEvents()
        hwS4NewNil.replaceChannels([
            FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 5000, target: 5000, manual: true),
            FanChannel(id: 1, minimum: 1000, maximum: 6000, actual: 3000, target: nil, manual: true),
        ])
        mgrS4NewNil.poll()
        try await wait { !mgrS4NewNil.isBusy && !mgrS4NewNil.isPollInFlight && mgrS4NewNil.mode == .system }
        #expect(!mgrS4NewNil.autoCurveEnabled)
        #expect(!hwS4NewNil.events.contains("auto/0"))
        #expect(!hwS4NewNil.events.contains("auto/1"))
        // Shutdown after pure yield also emits ZERO auto/ (#667)
        mgrS4NewNil.restoreSystemSync()
        #expect(!hwS4NewNil.events.contains("auto/0"))
        #expect(!hwS4NewNil.events.contains("auto/1"))

        // 5B2. Sleep + wake after yielding to external controller emits ZERO auto/ (#674, #704)
        let hwYieldSleep = MockFans(count: 2)
        hwYieldSleep.actualFollowsTarget = true
        hwYieldSleep.peak = 88
        let mgrYieldSleep = FanManager(hardware: hwYieldSleep, start: false, defaults: UserDefaults(suiteName: "hypermac.yieldsleep.\(UUID().uuidString)")!, autoCurveEnabled: true)
        mgrYieldSleep.checkHelper()
        try await wait { !mgrYieldSleep.isBusy && mgrYieldSleep.fanCount == 2 && mgrYieldSleep.isHelperReady }
        mgrYieldSleep.poll()
        try await wait { !mgrYieldSleep.isBusy && !mgrYieldSleep.isPollInFlight && mgrYieldSleep.isCurveEngaged }
        hwYieldSleep.clearEvents()
        hwYieldSleep.replaceChannels([
            FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 5000, target: 5000, manual: true),
            FanChannel(id: 1, minimum: 1000, maximum: 7000, actual: 5000, target: 5000, manual: true),
        ])
        mgrYieldSleep.poll()
        try await wait { !mgrYieldSleep.isBusy && !mgrYieldSleep.isPollInFlight && mgrYieldSleep.mode == .system }
        mgrYieldSleep.willSleep()
        let readsBeforeWake = hwYieldSleep.channelsReadCount
        mgrYieldSleep.didWake()
        try await wait { hwYieldSleep.channelsReadCount > readsBeforeWake }
        try await Task.sleep(nanoseconds: 80_000_000)
        try await wait { !mgrYieldSleep.isBusy && !mgrYieldSleep.isPollInFlight }
        #expect(!hwYieldSleep.events.contains { $0.hasPrefix("auto/") })
        #expect(hwYieldSleep.channels().allSatisfy { $0.manual == true && $0.target == 5000 })

        // 5C. State 4: owned [0, 1], Fan 0 mutated to 5000 + owned Fan 1 target==nil -> restores ONLY auto/1, zero auto/0 (#671, #679, #688)
        let hwS4Drop = MockFans(count: 2)
        hwS4Drop.actualFollowsTarget = true
        hwS4Drop.peak = 88
        let mgrS4Drop = FanManager(hardware: hwS4Drop, start: false, autoCurveEnabled: true)
        mgrS4Drop.checkHelper()
        try await wait { mgrS4Drop.fanCount == 2 && mgrS4Drop.isHelperReady }
        mgrS4Drop.poll()
        try await wait { !mgrS4Drop.isBusy && !mgrS4Drop.isPollInFlight && mgrS4Drop.isCurveEngaged }
        hwS4Drop.clearEvents()
        hwS4Drop.replaceChannels([
            FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 5000, target: 5000, manual: true),
            FanChannel(id: 1, minimum: 1000, maximum: 7000, actual: 4200, target: nil, manual: true),
        ])
        mgrS4Drop.poll()
        try await wait { !mgrS4Drop.isBusy && !mgrS4Drop.isPollInFlight && mgrS4Drop.mode == .system }
        #expect(hwS4Drop.events.contains("auto/1"))
        #expect(!hwS4Drop.events.contains("auto/0"))
        #expect(hwS4Drop.channels()[0].target == 5000)
        #expect(hwS4Drop.channels()[1].manual == false)

        // 5D. State 4: both owned fans reverted to manual==false while Ftst==1 -> restores owned IDs so Ftst==0 (#673)
        let hwRevFtst = MockFans(count: 2)
        hwRevFtst.hasFtst = true
        hwRevFtst.actualFollowsTarget = true
        hwRevFtst.peak = 88
        let mgrRevFtst = FanManager(hardware: hwRevFtst, start: false, autoCurveEnabled: true)
        mgrRevFtst.checkHelper()
        try await wait { mgrRevFtst.fanCount == 2 && mgrRevFtst.isHelperReady }
        mgrRevFtst.poll()
        try await wait { !mgrRevFtst.isBusy && !mgrRevFtst.isPollInFlight && mgrRevFtst.isCurveEngaged }
        var revCh = hwRevFtst.channels()
        revCh[0].manual = false; revCh[1].manual = false
        hwRevFtst.replaceChannels(revCh)
        #expect(hwRevFtst.ftst == 1)
        mgrRevFtst.poll()
        try await wait { !mgrRevFtst.isBusy && !mgrRevFtst.isPollInFlight && mgrRevFtst.mode == .system }
        #expect(hwRevFtst.ftst == 0)

        // 5E. State 3 late-discovered external Fan 1 (start: false) yields with zero set/1 or auto/1 (#672, #677, #686)
        let hwLateExt = MockFans(count: 2)
        hwLateExt.replaceChannels([
            FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 5000, target: 0, manual: false),
            FanChannel(id: 1, minimum: 1000, maximum: 6000, actual: 5000, target: 5000, manual: true),
        ])
        hwLateExt.peak = 86
        let mgrLateExt = FanManager(hardware: hwLateExt, start: false, autoCurveEnabled: true)
        mgrLateExt.checkHelper()
        try await wait { mgrLateExt.fanCount == 2 && mgrLateExt.isHelperReady }
        mgrLateExt.poll()
        try await wait { !mgrLateExt.isBusy && !mgrLateExt.isPollInFlight && mgrLateExt.mode == .system && !mgrLateExt.autoCurveEnabled }
        #expect(hwLateExt.events.isEmpty)

        // 6. Warnings & recovery (#637, #642, #649, #650, #654, #655, #683)
        // 6A. Engaged Curve missing sensor recovers cleanly at 84°C without staying stuck
        let hwMiss84 = MockFans(count: 1)
        hwMiss84.actualFollowsTarget = true
        hwMiss84.peak = 90
        let mgrMiss84 = FanManager(hardware: hwMiss84, start: false, autoCurveEnabled: true)
        mgrMiss84.checkHelper()
        try await wait { mgrMiss84.fanCount == 1 && mgrMiss84.isHelperReady }
        mgrMiss84.poll()
        try await wait { !mgrMiss84.isBusy && !mgrMiss84.isPollInFlight && mgrMiss84.isCurveEngaged }
        hwMiss84.noTemperature = true
        mgrMiss84.poll()
        try await wait { !mgrMiss84.isBusy && !mgrMiss84.isPollInFlight && mgrMiss84.safetyTripped }
        hwMiss84.noTemperature = false; hwMiss84.peak = 84
        mgrMiss84.poll()
        try await wait { !mgrMiss84.isBusy && !mgrMiss84.isPollInFlight && !mgrMiss84.safetyTripped }
        #expect(mgrMiss84.errorMessage == nil)

        // 6B. Refused Medium at 96°C + missing sensor + valid 96°C restores temp-refusal message (NOT unavailable) (#649)
        let hwMsgSep = MockFans(count: 1)
        hwMsgSep.peak = 96
        let mgrMsgSep = FanManager(hardware: hwMsgSep, start: false, autoCurveEnabled: true)
        mgrMsgSep.checkHelper()
        try await wait { mgrMsgSep.fanCount == 1 && mgrMsgSep.isHelperReady }
        mgrMsgSep.selectMedium()
        try await wait { !mgrMsgSep.isBusy && mgrMsgSep.errorMessage != nil }
        let tempRefusalMsg = mgrMsgSep.errorMessage
        hwMsgSep.noTemperature = true
        mgrMsgSep.poll()
        try await wait { !mgrMsgSep.isPollInFlight }
        hwMsgSep.noTemperature = false; hwMsgSep.peak = 96
        mgrMsgSep.poll()
        try await wait { !mgrMsgSep.isPollInFlight }
        #expect(mgrMsgSep.errorMessage == tempRefusalMsg)

        // 6B2. Refused Medium at 96°C -> missing sensor -> external controller claims Fan 0 restores temp-refusal msg (NOT sensor-unavailable #683)
        hwMsgSep.noTemperature = true
        mgrMsgSep.poll()
        try await wait { !mgrMsgSep.isPollInFlight }
        var extClaim = hwMsgSep.channels(); extClaim[0].manual = true; extClaim[0].target = 5200
        hwMsgSep.replaceChannels(extClaim)
        mgrMsgSep.poll()
        try await wait { !mgrMsgSep.isPollInFlight && mgrMsgSep.mode == .system }
        #expect(mgrMsgSep.errorMessage == tempRefusalMsg)

        // 6C. Failed Medium (.restoredAfterFailure) message survives next valid 70°C poll (#654)
        let hwFailMsg = MockFans(count: 1)
        hwFailMsg.peak = 70; hwFailMsg.failSetID = 0
        let mgrFailMsg = FanManager(hardware: hwFailMsg, start: false, autoCurveEnabled: false)
        mgrFailMsg.checkHelper()
        try await wait { mgrFailMsg.fanCount == 1 && mgrFailMsg.isHelperReady }
        mgrFailMsg.selectMedium()
        try await wait { !mgrFailMsg.isBusy && mgrFailMsg.errorMessage != nil }
        let writeErr = mgrFailMsg.errorMessage
        mgrFailMsg.poll()
        try await wait { !mgrFailMsg.isPollInFlight }
        #expect(mgrFailMsg.errorMessage == writeErr)

        // 6D. Waiting Curve sensor loss -> selectSystem() clears waitingSensorUnavailable and stops polling (#642, #650)
        let hwStopWait = MockFans(count: 1)
        hwStopWait.noTemperature = true
        let mgrStopWait = FanManager(hardware: hwStopWait, start: false, autoCurveEnabled: true)
        mgrStopWait.checkHelper()
        try await wait { mgrStopWait.fanCount == 1 && mgrStopWait.isHelperReady }
        mgrStopWait.poll()
        try await wait { !mgrStopWait.isPollInFlight && mgrStopWait.errorMessage != nil }
        mgrStopWait.selectSystem()
        try await wait { !mgrStopWait.isBusy && mgrStopWait.mode == .system }
        #expect(!mgrStopWait.isPolling)

        // 7. Non-lowering curve edit during AND after entry write preserves live 5000 RPM entry floor (both systemWhenCool true & false #639, #656, #668, #675, #682)
        for continuous in [false, true] {
            let hwFloor = MockFans(count: 2)
            hwFloor.replaceChannels([
                FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 2000, target: 0, manual: false),
                FanChannel(id: 1, minimum: 1000, maximum: 6000, actual: 4000, target: 0, manual: false),
            ])
            hwFloor.peak = 88
            let mgrFloor = FanManager(hardware: hwFloor, start: false, autoCurveEnabled: true)
            mgrFloor.checkHelper()
            try await wait { mgrFloor.fanCount == 2 && mgrFloor.isHelperReady }
            if continuous { mgrFloor.setCurveSystemWhenCool(false) }
            let f0Hit = DispatchSemaphore(value: 0), f0Go = DispatchSemaphore(value: 0)
            hwFloor.onSet = { id in
                if id == 0 {
                    var chs = hwFloor.channels(); chs[1].actual = 5000; hwFloor.replaceChannels(chs)
                    f0Hit.signal(); _ = f0Go.wait(timeout: .now() + 2)
                }
            }
            mgrFloor.poll()
            try await wait { f0Hit.wait(timeout: .now()) == .success }
            // Non-lowering edit (100°C -> 101°C) while entry write is in flight!
            mgrFloor.updateCurveNode(id: mgrFloor.curveProfile.nodes[3].id, tempC: 101)
            f0Go.signal()
            hwFloor.onSet = nil
            try await wait { !mgrFloor.isBusy && !mgrFloor.isPollInFlight && mgrFloor.isCurveEngaged }
            #expect(hwFloor.channels()[1].target == 5000)
            // Post-entry non-lowering edit still keeps 5000 RPM
            mgrFloor.updateCurveNode(id: mgrFloor.curveProfile.nodes[3].id, tempC: 102)
            try await wait { !mgrFloor.isBusy && !mgrFloor.isPollInFlight }
            #expect(hwFloor.channels()[1].target == 5000)
        }
    }

    @Test @MainActor func round34HotCrossingRestoreCancelPartialWakeAndStepDownInvariants() async throws {
        // 1. Mid-write 90->97°C crossing during Curve write immediately re-polls to >= 80% hot floor without 10s backoff (#691)
        let hwJump = MockFans(count: 2)
        hwJump.actualFollowsTarget = true
        hwJump.peak = 86
        let mgrJump = FanManager(hardware: hwJump, start: false, autoCurveEnabled: true)
        mgrJump.checkHelper()
        try await wait { mgrJump.fanCount == 2 && mgrJump.isHelperReady }
        mgrJump.poll()
        try await wait { !mgrJump.isBusy && !mgrJump.isPollInFlight && mgrJump.isCurveEngaged }
        let jumpedOnce = LockedBool()
        hwJump.onSet = { id in
            if id == 0 && jumpedOnce.testAndSet() { hwJump.peak = 97 }
        }
        hwJump.peak = 90
        mgrJump.poll()
        try await wait(timeout: 4.0) {
            !mgrJump.isBusy && !mgrJump.isPollInFlight && mgrJump.mode == .curve && mgrJump.isCurveEngaged
                && (hwJump.channels()[0].target ?? 0) >= 4800
        }
        #expect(!mgrJump.safetyTripped)
        #expect((hwJump.channels()[0].target ?? 0) >= 4800)
        #expect((hwJump.channels()[1].target ?? 0) >= 5600)

        // 2. Cancelling in-flight selectSystem()/cool-release with selectCurve() keeps autoCurveEnabled == true even on mixed partial restore (#692, #700, #727)
        let hwRestCanc = MockFans(count: 2)
        hwRestCanc.actualFollowsTarget = true
        hwRestCanc.peak = 90
        let mgrRestCanc = FanManager(hardware: hwRestCanc, start: false, autoCurveEnabled: true)
        mgrRestCanc.checkHelper()
        try await wait { mgrRestCanc.fanCount == 2 && mgrRestCanc.isHelperReady }
        mgrRestCanc.poll()
        try await wait { !mgrRestCanc.isBusy && !mgrRestCanc.isPollInFlight && mgrRestCanc.isCurveEngaged }
        let rStart = DispatchSemaphore(value: 0), rGo = DispatchSemaphore(value: 0), rFan1Done = DispatchSemaphore(value: 0)
        hwRestCanc.failRestoreID = 0 // Keep armed through Fan 0's failed restore so mixed [manual, auto] state is genuinely reached (#727)!
        hwRestCanc.onRestore = { id in
            if id == 0 { rStart.signal(); _ = rGo.wait(timeout: .now() + 2) }
            else if id == 1 { rFan1Done.signal() }
        }
        hwRestCanc.peak = 80 // triggers cool release selectSystemInternal
        mgrRestCanc.poll()
        try await wait { rStart.wait(timeout: .now()) == .success }
        hwRestCanc.peak = 90
        mgrRestCanc.selectCurve() // cancels release while isCurveEngaged was already cleared!
        rGo.signal()
        try await wait { rFan1Done.wait(timeout: .now()) == .success }
        // Confirm mixed partial state [Fan 0 manual, Fan 1 auto] was actually reached before clearing failure!
        try await Task.sleep(nanoseconds: 40_000_000)
        #expect(hwRestCanc.channels()[0].manual == true && hwRestCanc.channels()[1].manual == false)
        hwRestCanc.onRestore = nil; hwRestCanc.failRestoreID = nil
        try await wait(timeout: 5.0) { !mgrRestCanc.isBusy && !mgrRestCanc.isPollInFlight && mgrRestCanc.mode == .curve && mgrRestCanc.autoCurveEnabled }
        #expect(mgrRestCanc.autoCurveEnabled)

        // 3. Partial ownership .unknown([0]) while external holds Fan 1 (6100 RPM): sleep+wake & selectSystem() touch ONLY Fan 0 (#693, #696)
        let hwPartWake = MockFans(count: 2)
        hwPartWake.hasFtst = true
        hwPartWake.actualFollowsTarget = true
        hwPartWake.peak = 88
        let mgrPartWake = FanManager(hardware: hwPartWake, start: false, autoCurveEnabled: true)
        mgrPartWake.checkHelper()
        try await wait { mgrPartWake.fanCount == 2 && mgrPartWake.isHelperReady }
        mgrPartWake.poll()
        try await wait { !mgrPartWake.isBusy && !mgrPartWake.isPollInFlight && mgrPartWake.isCurveEngaged }
        // External takes Fan 1 (6100); restoring our Fan 0 fails -> .unknown([0])
        hwPartWake.failRestoreID = 0
        var chPart = hwPartWake.channels(); chPart[1].target = 6100; chPart[1].manual = true
        hwPartWake.replaceChannels(chPart)
        mgrPartWake.poll()
        try await wait(timeout: 4.0) { !mgrPartWake.isBusy && !mgrPartWake.isPollInFlight && mgrPartWake.mode == .unknown }
        hwPartWake.clearEvents()
        mgrPartWake.willSleep()
        #expect(hwPartWake.events.contains("auto/0"))
        #expect(!hwPartWake.events.contains("auto/1"))
        hwPartWake.clearEvents()
        hwPartWake.failRestoreID = nil
        let preWakeReads = hwPartWake.channelsReadCount
        mgrPartWake.didWake()
        try await wait { hwPartWake.channelsReadCount > preWakeReads && !mgrPartWake.isBusy && mgrPartWake.mode == .system }
        #expect(hwPartWake.events.contains("auto/0"))
        #expect(!hwPartWake.events.contains("auto/1"))
        #expect(hwPartWake.channels()[1].manual == true && hwPartWake.channels()[1].target == 6100)

        // 4. Engaged Curve adjustment & State 4 106°C emergency never overwrite or restore externally mutated Fan 1 (#695)
        let hwAdjExt = MockFans(count: 2)
        hwAdjExt.hasFtst = true
        hwAdjExt.actualFollowsTarget = true
        hwAdjExt.peak = 86
        let mgrAdjExt = FanManager(hardware: hwAdjExt, start: false, autoCurveEnabled: true)
        mgrAdjExt.checkHelper()
        try await wait { mgrAdjExt.fanCount == 2 && mgrAdjExt.isHelperReady }
        mgrAdjExt.poll()
        try await wait { !mgrAdjExt.isBusy && !mgrAdjExt.isPollInFlight && mgrAdjExt.isCurveEngaged }
        hwAdjExt.clearEvents()
        hwAdjExt.onSet = { id in
            if id == 0 {
                var chs = hwAdjExt.channels(); chs[1].target = 6000; chs[1].manual = true
                hwAdjExt.replaceChannels(chs)
            }
        }
        hwAdjExt.peak = 89
        mgrAdjExt.poll()
        try await wait { !mgrAdjExt.isBusy && !mgrAdjExt.isPollInFlight && mgrAdjExt.mode == .system && !mgrAdjExt.autoCurveEnabled }
        #expect(!hwAdjExt.events.contains { $0.hasPrefix("set/1/") })
        #expect(!hwAdjExt.events.contains("auto/1"))
        #expect(hwAdjExt.events.contains("auto/0"))
        #expect(hwAdjExt.channels()[1].target == 6000)

        // 4B. State 4 106°C emergency with Fan 1 externally changed to 6000 restores ONLY Fan 0 and keeps emergency latch
        let hwEmExt = MockFans(count: 2)
        hwEmExt.hasFtst = true
        hwEmExt.actualFollowsTarget = true
        hwEmExt.peak = 88
        let mgrEmExt = FanManager(hardware: hwEmExt, start: false, autoCurveEnabled: true)
        mgrEmExt.checkHelper()
        try await wait { mgrEmExt.fanCount == 2 && mgrEmExt.isHelperReady }
        mgrEmExt.poll()
        try await wait { !mgrEmExt.isBusy && !mgrEmExt.isPollInFlight && mgrEmExt.isCurveEngaged }
        hwEmExt.clearEvents()
        var chEmExt = hwEmExt.channels(); chEmExt[1].target = 6000; chEmExt[1].manual = true
        hwEmExt.replaceChannels(chEmExt)
        hwEmExt.peak = 106
        mgrEmExt.poll()
        try await wait { !mgrEmExt.isBusy && !mgrEmExt.isPollInFlight && mgrEmExt.safetyTripped }
        #expect(hwEmExt.events.contains("auto/0"))
        #expect(!hwEmExt.events.contains("auto/1"))
        #expect(hwEmExt.channels()[1].target == 6000)

        // 5. Outdated v6 helper + external manual Fan 1: clicking System emits ZERO auto/ commands (#697)
        let hwV6Sys = MockFans(count: 2)
        hwV6Sys.version = 6
        hwV6Sys.replaceChannels([
            FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 2000, target: 0, manual: false),
            FanChannel(id: 1, minimum: 1000, maximum: 7000, actual: 5500, target: 5500, manual: true),
        ])
        let mgrV6Sys = FanManager(hardware: hwV6Sys, start: false, autoCurveEnabled: true)
        mgrV6Sys.checkHelper()
        try await wait { mgrV6Sys.fanCount == 2 && !mgrV6Sys.isHelperReady }
        mgrV6Sys.selectSystem()
        try await wait { !mgrV6Sys.isBusy && mgrV6Sys.mode == .system }
        #expect(!mgrV6Sys.autoCurveEnabled)
        #expect(hwV6Sys.events.isEmpty)
        #expect(hwV6Sys.channels()[1].manual == true && hwV6Sys.channels()[1].target == 5500)

        // 6. Paused poll sampling 106°C cancelled by selectCurve() still restores fans & blocks replacement 90°C poll (#698, #711, #716)
        let hwPollEm = MockFans(count: 2)
        hwPollEm.actualFollowsTarget = true
        hwPollEm.peak = 86
        let mgrPollEm = FanManager(hardware: hwPollEm, start: false, autoCurveEnabled: true)
        mgrPollEm.checkHelper()
        try await wait { mgrPollEm.fanCount == 2 && mgrPollEm.isHelperReady }
        mgrPollEm.poll()
        try await wait { !mgrPollEm.isBusy && !mgrPollEm.isPollInFlight && mgrPollEm.isCurveEngaged }
        let tHit = DispatchSemaphore(value: 0), tGo = DispatchSemaphore(value: 0)
        let pausedOnce = LockedBool()
        let firstPollRead = LockedBool()
        hwPollEm.onTemperature = {
            if pausedOnce.testAndSet() {
                tHit.signal()
                _ = tGo.wait(timeout: .now() + 2)
                // First (cancelled) poll returns 106°C right after this hook; subsequent replacement poll gets 90°C (#711, #716).
            } else if firstPollRead.testAndSet() {
                hwPollEm.peak = 90
            }
        }
        hwPollEm.peak = 106
        mgrPollEm.poll()
        try await wait { tHit.wait(timeout: .now()) == .success }
        mgrPollEm.selectCurve() // advances token while 106°C poll is in flight; replacement poll will read 90°C!
        tGo.signal()
        try await wait { !mgrPollEm.isBusy && !mgrPollEm.isPollInFlight }
        hwPollEm.onTemperature = nil
        #expect(!mgrPollEm.isCurveEngaged)
        #expect(mgrPollEm.safetyTripped)
        #expect(hwPollEm.channels().allSatisfy { $0.manual == false })
        // Follow-up poll at 90°C with actual=2000 & backoff cleared remains blocked by emergencyOverheatLatch
        hwPollEm.changeTelemetry(actual: 2000)
        hwPollEm.peak = 90
        mgrPollEm.clearWriteBackoffForTesting()
        mgrPollEm.poll()
        try await wait { !mgrPollEm.isBusy && !mgrPollEm.isPollInFlight }
        #expect(!mgrPollEm.isCurveEngaged)

        // 6B. Waiting Curve 85 -> 105 -> 100°C latches emergency, surfaces safetyTripped/errorMessage, and stays blocked at 100°C (#698, #710, #725)
        let hwWaitEm = MockFans(count: 1)
        hwWaitEm.peak = 85
        let mgrWaitEm = FanManager(hardware: hwWaitEm, start: false, autoCurveEnabled: true)
        mgrWaitEm.checkHelper()
        try await wait { mgrWaitEm.fanCount == 1 && mgrWaitEm.isHelperReady }
        mgrWaitEm.poll()
        try await wait { !mgrWaitEm.isPollInFlight && mgrWaitEm.mode == .curve }
        hwWaitEm.peak = 105
        mgrWaitEm.poll()
        try await wait { !mgrWaitEm.isPollInFlight }
        #expect(mgrWaitEm.safetyTripped && mgrWaitEm.safetyTripCause == .overheating && mgrWaitEm.errorMessage != nil)
        hwWaitEm.peak = 100
        mgrWaitEm.poll()
        try await wait { !mgrWaitEm.isPollInFlight }
        #expect(!mgrWaitEm.isCurveEngaged)
        #expect(mgrWaitEm.safetyTripped)

        // 7. 92-95°C hot-band cooling step-down progresses even when actual is 175 RPM above target (#699, #723)
        let hwStep94 = MockFans(count: 1)
        hwStep94.peak = 100
        let mgrStep94 = FanManager(hardware: hwStep94, start: false, autoCurveEnabled: true)
        mgrStep94.checkHelper()
        try await wait { mgrStep94.fanCount == 1 && mgrStep94.isHelperReady }
        mgrStep94.poll()
        try await wait { !mgrStep94.isBusy && !mgrStep94.isPollInFlight && mgrStep94.isCurveEngaged }
        #expect(hwStep94.channels()[0].target == 6000)
        hwStep94.peak = 94
        for _ in 0..<80 {
            var ch = hwStep94.channels()
            let t = ch[0].target ?? 6000
            if t <= 4930 { break }
            ch[0].actual = min(6000, t + 175) // tachometer 175 RPM above commanded target (#723)!
            hwStep94.replaceChannels(ch)
            mgrStep94.poll()
            try await wait { !mgrStep94.isBusy && !mgrStep94.isPollInFlight }
        }
        #expect((hwStep94.channels()[0].target ?? 6000) <= 5000) // reached 4920 RPM instead of stalling at 5820!

        // 8. Multi-fan failed restore retains only unconfirmed Fan 1 so external Fan 0 survives quit (#701)
        let hwUnconfSub = MockFans(count: 2)
        hwUnconfSub.hasFtst = true
        hwUnconfSub.actualFollowsTarget = true
        hwUnconfSub.peak = 90
        let mgrUnconfSub = FanManager(hardware: hwUnconfSub, start: false, autoCurveEnabled: true)
        mgrUnconfSub.checkHelper()
        try await wait { mgrUnconfSub.fanCount == 2 && mgrUnconfSub.isHelperReady }
        mgrUnconfSub.poll()
        try await wait { !mgrUnconfSub.isBusy && !mgrUnconfSub.isPollInFlight && mgrUnconfSub.isCurveEngaged }
        hwUnconfSub.failRestoreID = 1
        hwUnconfSub.peak = 75
        mgrUnconfSub.poll()
        try await wait(timeout: 4.0) { !mgrUnconfSub.isBusy && !mgrUnconfSub.isPollInFlight && mgrUnconfSub.mode == .unknown }
        var chSub = hwUnconfSub.channels(); chSub[0].manual = true; chSub[0].target = 5400
        hwUnconfSub.replaceChannels(chSub)
        hwUnconfSub.clearEvents()
        hwUnconfSub.failRestoreID = nil
        mgrUnconfSub.restoreSystemSync()
        #expect(hwUnconfSub.events.contains("auto/1"))
        #expect(!hwUnconfSub.events.contains("auto/0"))
        #expect(hwUnconfSub.channels()[0].target == 5400)

        // 9. Recovered sensor warning clears when waiting Curve yields to external controller (#702)
        let hwRecYield = MockFans(count: 1)
        hwRecYield.actualFollowsTarget = true
        hwRecYield.peak = 90
        let mgrRecYield = FanManager(hardware: hwRecYield, start: false, autoCurveEnabled: true)
        mgrRecYield.checkHelper()
        try await wait { mgrRecYield.fanCount == 1 && mgrRecYield.isHelperReady }
        mgrRecYield.poll()
        try await wait { !mgrRecYield.isBusy && !mgrRecYield.isPollInFlight && mgrRecYield.isCurveEngaged }
        hwRecYield.noTemperature = true
        mgrRecYield.poll()
        try await wait { !mgrRecYield.isBusy && !mgrRecYield.isPollInFlight && mgrRecYield.safetyTripped }
        hwRecYield.noTemperature = false; hwRecYield.peak = 89
        var chRecY = hwRecYield.channels(); chRecY[0].manual = true; chRecY[0].target = 5100
        hwRecYield.replaceChannels(chRecY)
        mgrRecYield.poll()
        try await wait { !mgrRecYield.isBusy && !mgrRecYield.isPollInFlight && mgrRecYield.mode == .system }
        #expect(!mgrRecYield.safetyTripped)
        #expect(mgrRecYield.errorMessage == nil)

        // 10. State 4 Step 2: owned Fan 0 reverts to manual==false with Ftst=1 while new Fan 1 has manual==nil -> restores Fan 0 (#694)
        let hwNilF1 = MockFans(count: 1)
        hwNilF1.hasFtst = true
        hwNilF1.actualFollowsTarget = true
        hwNilF1.peak = 88
        let mgrNilF1 = FanManager(hardware: hwNilF1, start: false, autoCurveEnabled: true)
        mgrNilF1.checkHelper()
        try await wait { mgrNilF1.fanCount == 1 && mgrNilF1.isHelperReady }
        mgrNilF1.poll()
        try await wait { !mgrNilF1.isBusy && !mgrNilF1.isPollInFlight && mgrNilF1.isCurveEngaged }
        hwNilF1.clearEvents()
        hwNilF1.replaceChannels([
            FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 2000, target: 0, manual: false),
            FanChannel(id: 1, minimum: 1000, maximum: 6000, actual: 2000, target: nil, manual: nil),
        ])
        mgrNilF1.poll()
        try await wait { !mgrNilF1.isBusy && !mgrNilF1.isPollInFlight }
        #expect(hwNilF1.events.contains("auto/0"))
    }

    @Test @MainActor func round35StaleTargetsExternalRollbackAndHelperUpgradeInvariants() async throws {
        // 1. Cancelling a completed High write BEFORE main completion runs clears stale appliedTargets instead of abandoning manual fans (#706, #715, #749)
        let hwStale = MockFans(count: 1)
        hwStale.actualFollowsTarget = true
        hwStale.peak = 90
        let mgrStale = FanManager(hardware: hwStale, start: false, autoCurveEnabled: true)
        mgrStale.checkHelper()
        try await wait { mgrStale.fanCount == 1 && mgrStale.isHelperReady }
        mgrStale.poll()
        try await wait { !mgrStale.isBusy && !mgrStale.isPollInFlight && mgrStale.isCurveEngaged }
        let hiSetHit = DispatchSemaphore(value: 0), hiSetGo = DispatchSemaphore(value: 0)
        let hiVerified = DispatchSemaphore(value: 0)
        let hiSetDone = LockedBool()
        hwStale.onSet = { _ in
            if hiSetDone.testAndSet() {
                hiSetHit.signal()
                _ = syncSemaphoreWait(hiSetGo, timeout: 2.0)
            }
        }
        hwStale.onChannels = {
            if hiSetDone.get() && hwStale.channelsRawForCallback()[0].target == 4800 {
                hiVerified.signal()
            }
        }
        mgrStale.selectHigh()
        // Wait asynchronously until core.apply() is actively inside setRPM on queue.
        try await wait { hiSetHit.wait(timeout: .now()) == .success }
        // Now release setRPM and block main synchronously until verification completes so queued .applied CANNOT run before selectCurve() (#749).
        hiSetGo.signal()
        #expect(syncSemaphoreWait(hiVerified, timeout: 2.0) == .success)
        syncThreadPause(0.05) // allow core.apply() to commit 4800 to ledger and post .applied onto main
        #expect(mgrStale.isBusy) // main-thread .applied has NOT run yet!
        mgrStale.selectCurve()
        hwStale.onSet = nil
        hwStale.onChannels = nil
        try await wait { !mgrStale.isBusy && !mgrStale.isPollInFlight && mgrStale.mode == .curve && mgrStale.autoCurveEnabled }
        #expect(mgrStale.isPolling)

        // 2. Outdated v6 helper + crashed manual Fan 0: clicking System shows warning & keeps pendingStartupRestore so v7 checkHelper() frees Fan 0 automatically without manual poll() (#707, #736, #742)
        let hwV6Crash = MockFans(count: 1)
        hwV6Crash.version = 6
        hwV6Crash.isHelperBinaryPresent = true
        hwV6Crash.replaceChannels([FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 1500, target: 1500, manual: true)])
        let mgrV6Crash = FanManager(hardware: hwV6Crash, start: true, defaults: UserDefaults(suiteName: "hypermac.v6crash.\(UUID().uuidString)")!, autoCurveEnabled: true)
        try await wait { mgrV6Crash.fanCount == 1 }
        mgrV6Crash.selectSystem()
        #expect(hwV6Crash.events.isEmpty)
        #expect(mgrV6Crash.errorMessage != nil)
        hwV6Crash.version = PrivilegedHelper.requiredFanVersion
        mgrV6Crash.checkHelper()
        try await wait { mgrV6Crash.isHelperReady && !mgrV6Crash.isBusy && hwV6Crash.channels()[0].manual == false }
        #expect(hwV6Crash.events.contains("auto/0"))

        // 3. Single-fan Curve adjustment when Fan 0 reverts to manual==false with Ftst=1 still restores to clear Ftst=0 (#708, #712, #722)
        let hwRevAdj = MockFans(count: 1)
        hwRevAdj.hasFtst = true
        hwRevAdj.actualFollowsTarget = true
        hwRevAdj.peak = 86
        let mgrRevAdj = FanManager(hardware: hwRevAdj, start: false, autoCurveEnabled: true)
        mgrRevAdj.checkHelper()
        try await wait { mgrRevAdj.fanCount == 1 && mgrRevAdj.isHelperReady }
        mgrRevAdj.poll()
        try await wait { !mgrRevAdj.isBusy && !mgrRevAdj.isPollInFlight && mgrRevAdj.isCurveEngaged }
        hwRevAdj.clearEvents()
        hwRevAdj.onTemperature = {
            var ch = hwRevAdj.channels(); ch[0].manual = false; hwRevAdj.replaceChannels(ch)
        }
        hwRevAdj.peak = 89
        mgrRevAdj.poll()
        try await wait { !mgrRevAdj.isBusy && !mgrRevAdj.isPollInFlight && mgrRevAdj.mode == .system }
        hwRevAdj.onTemperature = nil
        #expect(hwRevAdj.ftst == 0)

        // 4. Engaged Curve adjustment: (a) Fan 0 setRPM failure + external Fan 1=6100 rolls back ONLY Fan 0; (b) external claims Fan 0=6000 during Fan 1 write yields & preserves Fan 0 (#709, #713, #718)
        let hwFailExt = MockFans(count: 2)
        hwFailExt.hasFtst = true
        hwFailExt.actualFollowsTarget = true
        hwFailExt.peak = 86
        let mgrFailExt = FanManager(hardware: hwFailExt, start: false, autoCurveEnabled: true)
        mgrFailExt.checkHelper()
        try await wait { mgrFailExt.fanCount == 2 && mgrFailExt.isHelperReady }
        mgrFailExt.poll()
        try await wait { !mgrFailExt.isBusy && !mgrFailExt.isPollInFlight && mgrFailExt.isCurveEngaged }
        hwFailExt.clearEvents()
        hwFailExt.failSetID = 0
        hwFailExt.onSet = { id in
            if id == 0 { var ch = hwFailExt.channels(); ch[1].target = 6100; ch[1].manual = true; hwFailExt.replaceChannels(ch) }
        }
        hwFailExt.peak = 89
        mgrFailExt.poll()
        try await wait { !mgrFailExt.isBusy && !mgrFailExt.isPollInFlight && mgrFailExt.mode == .system && !mgrFailExt.autoCurveEnabled }
        #expect(hwFailExt.events.contains("auto/0"))
        #expect(!hwFailExt.events.contains("auto/1"))
        #expect(hwFailExt.channels()[1].target == 6100)

        // 5. Partial failed takeover rollback retires confirmed Fan 0 claim individually so external Fan 0 survives quit (#717)
        let hwRetire = MockFans(count: 2)
        hwRetire.hasFtst = true
        hwRetire.peak = 86
        hwRetire.failSetID = 1
        hwRetire.failRestoreID = 1
        let mgrRetire = FanManager(hardware: hwRetire, start: false, autoCurveEnabled: true)
        mgrRetire.checkHelper()
        try await wait { mgrRetire.fanCount == 2 && mgrRetire.isHelperReady }
        mgrRetire.poll()
        try await wait(timeout: 4.0) { !mgrRetire.isBusy && !mgrRetire.isPollInFlight && mgrRetire.mode == .unknown }
        // Fan 0 was confirmed automatic while Fan 1 failed; external controller now claims Fan 0!
        var chRet = hwRetire.channels(); chRet[0].manual = true; chRet[0].target = 5700
        hwRetire.replaceChannels(chRet)
        hwRetire.clearEvents()
        hwRetire.failRestoreID = nil
        mgrRetire.restoreSystemSync()
        #expect(hwRetire.events.contains("auto/1"))
        #expect(!hwRetire.events.contains("auto/0"))
        #expect(hwRetire.channels()[0].target == 5700)

        // 6. Between-poll external takeover on Fan 1 immediately before sleep/quit is preserved (#719)
        let hwPreQuit = MockFans(count: 2)
        hwPreQuit.hasFtst = true
        hwPreQuit.actualFollowsTarget = true
        hwPreQuit.peak = 88
        let mgrPreQuit = FanManager(hardware: hwPreQuit, start: false, autoCurveEnabled: true)
        mgrPreQuit.checkHelper()
        try await wait { mgrPreQuit.fanCount == 2 && mgrPreQuit.isHelperReady }
        mgrPreQuit.poll()
        try await wait { !mgrPreQuit.isBusy && !mgrPreQuit.isPollInFlight && mgrPreQuit.isCurveEngaged }
        hwPreQuit.clearEvents()
        var chPQ = hwPreQuit.channels(); chPQ[1].target = 6100; chPQ[1].manual = true
        hwPreQuit.replaceChannels(chPQ)
        mgrPreQuit.restoreSystemSync()
        #expect(hwPreQuit.events.contains("auto/0"))
        #expect(!hwPreQuit.events.contains("auto/1"))
        #expect(hwPreQuit.channels()[1].target == 6100)

        // 7. Clicking System during partial restore of Fan 0 never expands to external Fan 1 (#714, #720)
        let hwSysBusy = MockFans(count: 2)
        hwSysBusy.hasFtst = true
        hwSysBusy.actualFollowsTarget = true
        hwSysBusy.peak = 88
        let mgrSysBusy = FanManager(hardware: hwSysBusy, start: false, autoCurveEnabled: true)
        mgrSysBusy.checkHelper()
        try await wait { mgrSysBusy.fanCount == 2 && mgrSysBusy.isHelperReady }
        mgrSysBusy.poll()
        try await wait { !mgrSysBusy.isBusy && !mgrSysBusy.isPollInFlight && mgrSysBusy.isCurveEngaged }
        let sbHit = DispatchSemaphore(value: 0), sbGo = DispatchSemaphore(value: 0)
        hwSysBusy.onRestore = { id in if id == 0 { sbHit.signal(); _ = sbGo.wait(timeout: .now() + 2) } }
        hwSysBusy.clearEvents()
        var chSB = hwSysBusy.channels(); chSB[1].target = 6100; chSB[1].manual = true
        hwSysBusy.replaceChannels(chSB)
        mgrSysBusy.poll() // begins restoring ONLY Fan 0
        try await wait { sbHit.wait(timeout: .now()) == .success }
        mgrSysBusy.selectSystem() // clicked while Fan 0 partial restore is in flight!
        hwSysBusy.onRestore = nil
        sbGo.signal()
        try await wait { !mgrSysBusy.isBusy && !mgrSysBusy.isPollInFlight && mgrSysBusy.mode == .system }
        #expect(!hwSysBusy.events.contains("auto/1"))
        #expect(hwSysBusy.channels()[1].target == 6100)

        // 8. Mid-write 97°C crossing followed by 93°C retry retains 95/92°C hotFloorLatched (>= 80% = 4800 RPM) (#721)
        let hwHotRet = MockFans(count: 1)
        hwHotRet.peak = 86
        let mgrHotRet = FanManager(hardware: hwHotRet, start: false, autoCurveEnabled: true)
        mgrHotRet.checkHelper()
        try await wait { mgrHotRet.fanCount == 1 && mgrHotRet.isHelperReady }
        mgrHotRet.poll()
        try await wait { !mgrHotRet.isBusy && !mgrHotRet.isPollInFlight && mgrHotRet.isCurveEngaged }
        let hotCrossOnce = LockedBool()
        hwHotRet.onSet = { _ in
            if hotCrossOnce.testAndSet() { hwHotRet.peak = 97 }
        }
        hwHotRet.onRestore = { _ in hwHotRet.peak = 93 } // retry samples 93°C (still above 92°C release!)
        hwHotRet.peak = 90
        mgrHotRet.poll()
        try await wait(timeout: 4.0) { !mgrHotRet.isBusy && !mgrHotRet.isPollInFlight && mgrHotRet.isCurveEngaged && (hwHotRet.channels()[0].target ?? 0) >= 4800 }
        #expect((hwHotRet.channels()[0].target ?? 0) >= 4800)

        // 9. Engaged Curve missing sensor -> external claim while sensor still missing -> valid 89°C clears warning (#724)
        let hwMissExt = MockFans(count: 1)
        hwMissExt.actualFollowsTarget = true
        hwMissExt.peak = 90
        let mgrMissExt = FanManager(hardware: hwMissExt, start: false, autoCurveEnabled: true)
        mgrMissExt.checkHelper()
        try await wait { mgrMissExt.fanCount == 1 && mgrMissExt.isHelperReady }
        mgrMissExt.poll()
        try await wait { !mgrMissExt.isBusy && !mgrMissExt.isPollInFlight && mgrMissExt.isCurveEngaged }
        hwMissExt.noTemperature = true
        mgrMissExt.poll()
        try await wait { !mgrMissExt.isBusy && !mgrMissExt.isPollInFlight && mgrMissExt.safetyTripped }
        // External takes fan while sensor is STILL missing
        var chME = hwMissExt.channels(); chME[0].manual = true; chME[0].target = 5200
        hwMissExt.replaceChannels(chME)
        mgrMissExt.poll()
        try await wait { !mgrMissExt.isPollInFlight && mgrMissExt.mode == .system }
        // Valid 89°C returns one poll later -> Curve-originated missing-sensor warning clears cleanly!
        hwMissExt.noTemperature = false; hwMissExt.peak = 89
        mgrMissExt.poll()
        try await wait { !mgrMissExt.isPollInFlight && !mgrMissExt.safetyTripped }
        #expect(mgrMissExt.errorMessage == nil)
    }

    /// Gated live-hardware end-to-end proof (runs ONLY when `HYPERMAC_LIVE_FAN_TEST=1` is set).
    /// Exercises real `FanManager` + `FanControlCore` + `SMCFanHardware` + `FanSafetyTemperatureReader`
    /// + installed privileged helper against physical Mac fans with the unified Smart Thermal Curve,
    /// always restoring automatic control on exit.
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
        let installedHelperVersion = liveHW.helperVersion()
        let initialSample = try #require(liveHW.temperature())
        let now = ProcessInfo.processInfo.systemUptime
        #expect(initialSample.isFresh(at: now))
        print("LIVE_FAN BEFORE helperV=\(installedHelperVersion) requiredV=\(PrivilegedHelper.requiredFanVersion) peak=\(String(format: "%.1f", initialSample.peak))C \(formatChannels(initialChannels))")

        let suite = "com.opensource.hypermac.tests.livefan.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let manager = FanManager(hardware: liveHW, start: false, defaults: defaults, autoCurveEnabled: true)
        defer { manager.restoreSystemSync() }
        manager.checkHelper()
        try await wait { manager.fanCount == initialChannels.count && !manager.isBusy }

        // If the host still has an older installed helper (< v7), exercise EVERY exposed mode action INDIVIDUALLY
        // and settle each before the next so no later action cancels an earlier one (#670, #676, #685, #697, #705, #729).
        if installedHelperVersion < PrivilegedHelper.requiredFanVersion {
            #expect(!manager.isHelperReady)
            manager.selectCurve()
            try await Task.sleep(nanoseconds: 100_000_000)
            try await wait { !manager.isBusy && !manager.isPollInFlight }
            #expect(liveHW.setCount == 0 && liveHW.restoreCount == 0)

            manager.selectMedium()
            try await Task.sleep(nanoseconds: 100_000_000)
            try await wait { !manager.isBusy && !manager.isPollInFlight }
            #expect(liveHW.setCount == 0 && liveHW.restoreCount == 0)

            manager.selectHigh()
            try await Task.sleep(nanoseconds: 100_000_000)
            try await wait { !manager.isBusy && !manager.isPollInFlight }
            #expect(liveHW.setCount == 0 && liveHW.restoreCount == 0)

            manager.setManual(rpm: 4000)
            try await Task.sleep(nanoseconds: 450_000_000)
            try await wait { !manager.isBusy && !manager.isPollInFlight }
            #expect(liveHW.setCount == 0 && liveHW.restoreCount == 0)

            manager.selectSystem()
            try await Task.sleep(nanoseconds: 100_000_000)
            try await wait { !manager.isBusy && !manager.isPollInFlight }
            #expect(liveHW.setCount == 0 && liveHW.restoreCount == 0)
            print("LIVE_FAN HELPER_UPGRADE_PRECONDITION_UNMET installedV=\(installedHelperVersion) requiredV=\(PrivilegedHelper.requiredFanVersion) setCount=\(liveHW.setCount) restoreCount=\(liveHW.restoreCount) (each mode action individually settled & blocked; v7 helper verified via FanHelperTests)")
            return
        }
        #expect(manager.isHelperReady)

        // Check whether initial macOS actual speed is below 80% so hot-floor override can be distinguished from live-actual entry floor (#705).
        let entryBelow80 = initialChannels.allSatisfy { ch in
            let minHot = ch.maximum * 0.80 - 50
            return (ch.actual ?? ch.maximum) < minHot
        }
        if !entryBelow80 {
            print("LIVE_FAN ENTRY_SUB80_PRECONDITION_UNMET (macOS fans already >= 80% before Step 1: \(formatChannels(initialChannels)))")
        }

        // Step 1: Curve strictly <= 70% across ALL temperatures up to 102°C with systemWhenCool: false so
        // (a) hot hosts with fast macOS fans still engage, and (b) >= 80% targets at >= 95°C unambiguously prove hot-floor override (#651, #663).
        let lowStart = max(FanCurveNode.minTempC, min(85.0, floor(initialSample.peak - 5.0)))
        manager.curveProfile = FanCurveProfile(
            source: .hotspot,
            nodes: [
                FanCurveNode(tempC: lowStart, speedPercent: 55),
                FanCurveNode(tempC: min(92, lowStart + 4), speedPercent: 60),
                FanCurveNode(tempC: 96, speedPercent: 65),
                FanCurveNode(tempC: 102, speedPercent: 70),
            ],
            systemWhenCool: false
        )

        var hotFloorExpected = initialSample.peak >= FanControlCore.lowSpeedMaxSafeTempC
        var everObservedHotFloor = hotFloorExpected
        manager.poll()
        try await wait { manager.mode == .curve && manager.isCurveEngaged && !manager.isBusy && !manager.isPollInFlight }
        for idx in 1...5 {
            try await Task.sleep(nanoseconds: 500_000_000)
            manager.poll()
            try await wait { !manager.isPollInFlight && !manager.isBusy }
            let chs = liveHW.channels()
            let sample = liveHW.temperature()
            let livePeak = sample?.peak ?? -1
            if livePeak >= FanControlCore.lowSpeedMaxSafeTempC {
                hotFloorExpected = true
                everObservedHotFloor = true
            } else if livePeak <= FanControlCore.hotFloorReleaseTempC {
                hotFloorExpected = false
            }
            let curvePct = manager.curveProfile.activeTargetPercent(forTempC: livePeak)
            print("LIVE_FAN CURVE_POLL_\(idx) mode=\(manager.mode) engaged=\(manager.isCurveEngaged) peak=\(String(format: "%.1f", livePeak))C curvePct=\(String(format: "%.0f", curvePct))% hotFloor=\(hotFloorExpected) writes=\(liveHW.setCount) \(formatChannels(chs))")
            #expect(manager.mode == .curve && manager.isCurveEngaged)
            #expect(chs.allSatisfy { $0.manual == true })
            if livePeak >= FanControlCore.lowSpeedMaxSafeTempC {
                #expect(curvePct <= 70.0)
                #expect(chs.allSatisfy { ch in
                    let minHot = Int(min(max((ch.maximum * 0.80).rounded(), ch.minimum), ch.maximum)) - 5
                    return (ch.target ?? 0) >= Double(minHot)
                })
            }
        }
        if !everObservedHotFloor {
            print("LIVE_FAN HOT_FLOOR_PRECONDITION_UNMET (host stayed < 95C during Step 1; curve <=70% engagement verified)")
        }

        // Step 2: Switch to systemWhenCool: true and verify automatic release when < 92°C;
        // otherwise assert hot-floor >=80% ONLY if hotFloorExpected is true (#669, #684).
        for _ in 0..<12 {
            let p = liveHW.temperature()?.peak ?? 100
            if p >= FanControlCore.lowSpeedMaxSafeTempC { hotFloorExpected = true }
            else if p <= FanControlCore.hotFloorReleaseTempC { hotFloorExpected = false }
            if p < 91.5 { break }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        let releasePeak = liveHW.temperature()?.peak ?? initialSample.peak
        if releasePeak >= FanControlCore.lowSpeedMaxSafeTempC { hotFloorExpected = true }
        else if releasePeak <= FanControlCore.hotFloorReleaseTempC { hotFloorExpected = false }
        let highStart = min(99.0, max(85.0, ceil(releasePeak + 7.0)))
        if releasePeak < FanControlCore.hotFloorReleaseTempC && releasePeak <= highStart - FanCurveProfile.hysteresisC {
            manager.curveProfile = FanCurveProfile(
                source: .hotspot,
                nodes: [
                    FanCurveNode(tempC: highStart, speedPercent: 50),
                    FanCurveNode(tempC: min(100, highStart + 1), speedPercent: 70),
                    FanCurveNode(tempC: min(101, highStart + 2), speedPercent: 85),
                    FanCurveNode(tempC: min(102, highStart + 3), speedPercent: 100),
                ],
                systemWhenCool: true
            )
            manager.poll()
            try await wait { manager.mode == .curve && !manager.isCurveEngaged && !manager.isBusy && !manager.isPollInFlight }
            let afterRelease = liveHW.channels()
            print("LIVE_FAN AUTO_RELEASE_VERIFIED peak=\(String(format: "%.1f", releasePeak))C start=\(Int(highStart))C mode=\(manager.mode) engaged=\(manager.isCurveEngaged) \(formatChannels(afterRelease))")
            #expect(manager.mode == .curve && !manager.isCurveEngaged)
            #expect(afterRelease.allSatisfy { $0.manual == false })
        } else {
            let heldChannels = liveHW.channels()
            print("LIVE_FAN AUTO_RELEASE_PRECONDITION_UNMET peak=\(String(format: "%.1f", releasePeak))C hotFloorExpected=\(hotFloorExpected) \(formatChannels(heldChannels))")
            #expect(manager.mode == .curve && manager.isCurveEngaged)
            #expect(heldChannels.allSatisfy { $0.manual == true })
            if hotFloorExpected {
                #expect(heldChannels.allSatisfy { ch in
                    let minHot = Int(min(max((ch.maximum * 0.80).rounded(), ch.minimum), ch.maximum)) - 5
                    return (ch.target ?? 0) >= Double(minHot)
                })
            }
            manager.selectSystem()
            try await wait { manager.mode == .system && !manager.isBusy && !manager.isPollInFlight }
            #expect(liveHW.channels().allSatisfy { $0.manual == false })
        }

        // 3. Manual slider adjustment holds steady across 3 polls without self-tripping
        manager.selectSystem()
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

    @Test @MainActor func round36SingleLedgerAndHotFloorInvariants() async throws {
        // 1. Completed replacement write (High) before main .applied -> restoreSystemSync() frees BOTH fans (#730, #733, #738)
        let hwQuitNew = MockFans(count: 2)
        hwQuitNew.hasFtst = true
        hwQuitNew.actualFollowsTarget = true
        hwQuitNew.peak = 86
        let mgrQuitNew = FanManager(hardware: hwQuitNew, start: false, autoCurveEnabled: true)
        mgrQuitNew.checkHelper()
        try await wait { mgrQuitNew.fanCount == 2 && mgrQuitNew.isHelperReady }
        mgrQuitNew.poll()
        try await wait { !mgrQuitNew.isBusy && !mgrQuitNew.isPollInFlight && mgrQuitNew.isCurveEngaged }
        hwQuitNew.clearEvents()
        let hi0Hit = DispatchSemaphore(value: 0), hi0Go = DispatchSemaphore(value: 0)
        let hi2Verified = DispatchSemaphore(value: 0)
        let hi1Done = LockedBool()
        hwQuitNew.onSet = { id in
            if id == 0 {
                hi0Hit.signal()
                _ = syncSemaphoreWait(hi0Go, timeout: 2.0)
            } else if id == 1 {
                hi1Done.set(true)
            }
        }
        hwQuitNew.onChannels = {
            if hi1Done.get() && hwQuitNew.channelsRawForCallback()[1].target == 5600 {
                hi2Verified.signal()
            }
        }
        mgrQuitNew.selectHigh()
        try await wait { hi0Hit.wait(timeout: .now()) == .success }
        hi0Go.signal()
        #expect(syncSemaphoreWait(hi2Verified, timeout: 2.0) == .success)
        syncThreadPause(0.05) // let verification finish & commit [0: 4800, 1: 5600] while main is blocked before .applied runs
        #expect(mgrQuitNew.isBusy)
        hwQuitNew.onSet = nil
        hwQuitNew.onChannels = nil
        mgrQuitNew.restoreSystemSync()
        #expect(hwQuitNew.events.contains("auto/0") && hwQuitNew.events.contains("auto/1"))
        #expect(hwQuitNew.channels().allSatisfy { $0.manual == false })
        #expect(hwQuitNew.ftst == 0)

        // 2. Stale F*Tg readback on newly taken fan: cancel during verification frees Fan 0; 2-fan Curve takeover with stale reads applies both (#774, #777, #787)
        let hwStaleCancel = MockFans(count: 1)
        hwStaleCancel.staleTargetReads = 6
        let coreStaleCancel = FanControlCore(hardware: hwStaleCancel, attempts: 12, pause: {})
        let staleReadCounter = LockedInt()
        let staleTok = coreStaleCancel.begin()
        let staleInit = hwStaleCancel.channels()
        hwStaleCancel.onChannels = {
            if hwStaleCancel.events.contains(where: { $0.hasPrefix("set/") }) && staleReadCounter.increment() == 3 {
                _ = coreStaleCancel.begin()
            }
        }
        #expect(coreStaleCancel.apply(ratio: 0.8, channels: staleInit, token: staleTok) == .superseded)
        hwStaleCancel.onChannels = nil
        #expect(hwStaleCancel.events.contains("auto/0"))
        #expect(hwStaleCancel.channels()[0].manual == false)

        let hwStale2Fan = MockFans(count: 2)
        hwStale2Fan.staleTargetReads = 2
        let coreStale2Fan = FanControlCore(hardware: hwStale2Fan, attempts: 10, pause: {})
        let resStale2 = coreStale2Fan.apply(
            target: .proportional(0.7),
            channels: hwStale2Fan.channels(),
            token: coreStale2Fan.begin(),
            floorToLiveActual: true,
            enforceHotBoostFloor: true,
            yieldOnExternalDrift: true
        )
        #expect(resStale2 == .applied(targets: [0: 4200, 1: 4900]))

        // 3. Between-poll external Fan 1 (6100) + selectSystem() preserves Fan 1 (#739); mid-restore external Fan 1 via onRestore(0) preserves Fan 1 (#769)
        let hwSysExt = MockFans(count: 2)
        hwSysExt.hasFtst = true
        hwSysExt.actualFollowsTarget = true
        hwSysExt.peak = 86
        let mgrSysExt = FanManager(hardware: hwSysExt, start: false, autoCurveEnabled: true)
        mgrSysExt.checkHelper()
        try await wait { mgrSysExt.fanCount == 2 && mgrSysExt.isHelperReady }
        mgrSysExt.poll()
        try await wait { !mgrSysExt.isBusy && !mgrSysExt.isPollInFlight && mgrSysExt.isCurveEngaged }
        hwSysExt.clearEvents()
        var chSE = hwSysExt.channels(); chSE[1].manual = true; chSE[1].target = 6100
        hwSysExt.replaceChannels(chSE)
        mgrSysExt.selectSystem()
        try await wait { !mgrSysExt.isBusy && mgrSysExt.mode == .system }
        #expect(hwSysExt.events.contains("auto/0") && !hwSysExt.events.contains("auto/1"))
        #expect(hwSysExt.channels()[1].target == 6100)

        let hwMidExt = MockFans(count: 2)
        hwMidExt.hasFtst = true
        hwMidExt.actualFollowsTarget = true
        hwMidExt.peak = 86
        let mgrMidExt = FanManager(hardware: hwMidExt, start: false, autoCurveEnabled: true)
        mgrMidExt.checkHelper()
        try await wait { mgrMidExt.fanCount == 2 && mgrMidExt.isHelperReady }
        mgrMidExt.poll()
        try await wait { !mgrMidExt.isBusy && !mgrMidExt.isPollInFlight && mgrMidExt.isCurveEngaged }
        hwMidExt.clearEvents()
        hwMidExt.onRestore = { id in
            if id == 0 {
                var ch = hwMidExt.channelsRawForCallback(); ch[1].manual = true; ch[1].target = 6100
                hwMidExt.replaceChannels(ch)
            }
        }
        mgrMidExt.selectSystem()
        try await wait { !mgrMidExt.isBusy && mgrMidExt.mode == .system }
        hwMidExt.onRestore = nil
        #expect(hwMidExt.events.contains("auto/0") && !hwMidExt.events.contains("auto/1"))
        #expect(hwMidExt.channels()[1].target == 6100)

        // 4. Cancelled in-flight Curve adjustment when external takes Fan 1 (6100) -> selectSystem(), selectCurve(), willSleep() all preserve Fan 1 (#731, #740)
        for cancelAction in 0..<3 {
            let hwCanExt = MockFans(count: 2)
            hwCanExt.hasFtst = true
            hwCanExt.actualFollowsTarget = true
            hwCanExt.peak = 86
            let mgrCanExt = FanManager(hardware: hwCanExt, start: false, autoCurveEnabled: true)
            mgrCanExt.checkHelper()
            try await wait { mgrCanExt.fanCount == 2 && mgrCanExt.isHelperReady }
            mgrCanExt.poll()
            try await wait { !mgrCanExt.isBusy && !mgrCanExt.isPollInFlight && mgrCanExt.isCurveEngaged }
            hwCanExt.clearEvents()
            let set0Hit = DispatchSemaphore(value: 0), set0Go = DispatchSemaphore(value: 0)
            hwCanExt.onSet = { id in
                if id == 0 {
                    var ch = hwCanExt.channelsRawForCallback(); ch[1].manual = true; ch[1].target = 6100
                    hwCanExt.replaceChannels(ch)
                    set0Hit.signal()
                    _ = set0Go.wait(timeout: .now() + 2.0)
                }
            }
            hwCanExt.peak = 90
            mgrCanExt.poll()
            try await wait { set0Hit.wait(timeout: .now()) == .success }
            hwCanExt.onSet = nil
            if cancelAction == 0 {
                mgrCanExt.selectSystem()
                set0Go.signal()
                try await wait { !mgrCanExt.isBusy && !mgrCanExt.isPollInFlight && mgrCanExt.mode == .system }
            } else if cancelAction == 1 {
                mgrCanExt.selectCurve()
                set0Go.signal()
                try await wait { !mgrCanExt.isBusy && !mgrCanExt.isPollInFlight && mgrCanExt.mode == .system }
            } else {
                set0Go.signal()
                mgrCanExt.willSleep()
            }
            #expect(!hwCanExt.events.contains("auto/1"))
            #expect(hwCanExt.channels()[1].target == 6100 && hwCanExt.channels()[1].manual == true)
        }

        // 5. pendingStartupRestore == true (3-fan partial wake with Fan 2 absent) + High on [0,1] + external Fan 1 (6100) + willSleep/didWake restores ONLY Fan 2 and spares Fan 1 (#778, #800, #809)
        let hwSleepPending = MockFans(count: 3)
        hwSleepPending.hasFtst = true
        hwSleepPending.actualFollowsTarget = true
        hwSleepPending.version = 6
        hwSleepPending.isHelperBinaryPresent = true
        hwSleepPending.replaceChannels([
            FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 1500, target: 1500, manual: true),
            FanChannel(id: 1, minimum: 1000, maximum: 7000, actual: 1500, target: 1500, manual: true),
            FanChannel(id: 2, minimum: 1000, maximum: 8000, actual: 1500, target: 1500, manual: true),
        ])
        let mgrSleepPending = FanManager(
            hardware: hwSleepPending,
            start: true,
            defaults: UserDefaults(suiteName: "hypermac.sleeppending.\(UUID().uuidString)")!,
            autoCurveEnabled: false
        )
        try await wait { mgrSleepPending.fanCount == 3 }
        mgrSleepPending.willSleep()
        // Wake with v7 and only Fans 0 & 1 present (Fan 2 absent): Fans 0 & 1 restore cleanly, leaving pendingStartupRestore == true for Fan 2!
        hwSleepPending.version = PrivilegedHelper.requiredFanVersion
        hwSleepPending.replaceChannels([
            FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 1500, target: 1500, manual: true),
            FanChannel(id: 1, minimum: 1000, maximum: 7000, actual: 1500, target: 1500, manual: true),
        ])
        mgrSleepPending.didWake()
        try await wait { !mgrSleepPending.isBusy && mgrSleepPending.fanCount == 2 && mgrSleepPending.isHelperReady && hwSleepPending.channels().allSatisfy { $0.manual == false } }
        // User sets High on [0, 1] while pendingStartupRestore is STILL true for Fan 2, then external takes Fan 1 (6100), then willSleep -> didWake with Fan 2 back!
        mgrSleepPending.selectHigh()
        try await wait { !mgrSleepPending.isBusy && mgrSleepPending.mode == .high }
        hwSleepPending.clearEvents()
        var chSP = hwSleepPending.channels(); chSP[1].manual = true; chSP[1].target = 6100
        hwSleepPending.replaceChannels(chSP)
        mgrSleepPending.willSleep()
        #expect(hwSleepPending.events.contains("auto/0") && !hwSleepPending.events.contains("auto/1"))
        hwSleepPending.replaceChannels([
            FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 2000, target: 0, manual: false),
            FanChannel(id: 1, minimum: 1000, maximum: 7000, actual: 6100, target: 6100, manual: true),
            FanChannel(id: 2, minimum: 1000, maximum: 8000, actual: 1500, target: 1500, manual: true),
        ])
        let spWakeReads = hwSleepPending.channelsReadCount
        mgrSleepPending.didWake()
        try await wait { hwSleepPending.channelsReadCount > spWakeReads && !mgrSleepPending.isBusy && !mgrSleepPending.isPollInFlight && mgrSleepPending.fanCount == 3 && hwSleepPending.channels()[2].manual == false }
        #expect(hwSleepPending.events.contains("auto/2"))
        #expect(!hwSleepPending.events.contains("auto/1"))
        #expect(hwSleepPending.channels()[1].target == 6100 && hwSleepPending.channels()[1].manual == true)

        // 6. Pre-write drift on BOTH Fan 0 (6000) & Fan 1 (6100) during engaged Curve adjustment spares both (#734, #741);
        //    failed takeover with unowned Fan 1 (manual=true, target=nil or 6100) yields .automatic and emits auto/0 only (#781, #789)
        let hwBothDrift = MockFans(count: 2)
        hwBothDrift.hasFtst = true
        hwBothDrift.actualFollowsTarget = true
        hwBothDrift.peak = 86
        let coreBoth = FanControlCore(hardware: hwBothDrift, attempts: 1, pause: {})
        #expect(coreBoth.apply(target: .perChannel([0: 3240, 1: 3780]), channels: hwBothDrift.channels(), token: coreBoth.begin(), yieldOnExternalDrift: true) == .applied(targets: [0: 3240, 1: 3780]))
        hwBothDrift.clearEvents()
        let mutatedAfter0 = LockedBool()
        hwBothDrift.onChannels = {
            if hwBothDrift.events.contains("set/0/3960") && mutatedAfter0.testAndSet() {
                var ch = hwBothDrift.channelsRawForCallback()
                ch[0].manual = true; ch[0].target = 6000
                ch[1].manual = true; ch[1].target = 6100
                hwBothDrift.replaceChannels(ch)
            }
        }
        #expect(coreBoth.apply(target: .perChannel([0: 3960, 1: 4620]), channels: hwBothDrift.channels(), token: coreBoth.begin(), yieldOnExternalDrift: true) == .automatic)
        hwBothDrift.onChannels = nil
        #expect(!hwBothDrift.events.contains("auto/0") && !hwBothDrift.events.contains("auto/1"))

        for extTarget in [nil as Double?, 6100.0] {
            let hwFailNil = MockFans(count: 2)
            hwFailNil.hasFtst = true
            hwFailNil.failSetID = 0
            hwFailNil.onSet = { id in
                if id == 0 {
                    var ch = hwFailNil.channelsRawForCallback()
                    ch[1].manual = true; ch[1].target = extTarget
                    hwFailNil.replaceChannels(ch)
                }
            }
            let coreFailNil = FanControlCore(hardware: hwFailNil, attempts: 1, pause: {})
            #expect(coreFailNil.apply(
                target: .proportional(0.7),
                channels: hwFailNil.channels(),
                token: coreFailNil.begin(),
                floorToLiveActual: true,
                enforceHotBoostFloor: true,
                yieldOnExternalDrift: true
            ) == .automatic)
            #expect(hwFailNil.events.contains("auto/0") && !hwFailNil.events.contains("auto/1"))
        }

        // 7. State 2 external-controller exit retires Fan 1 from ledger so even if external sets Fan 1 back to 3500, quit emits zero auto/1 (#790)
        let hwState2Retire = MockFans(count: 2)
        hwState2Retire.hasFtst = true
        hwState2Retire.actualFollowsTarget = true
        let mgrS2 = FanManager(hardware: hwState2Retire, start: false, autoCurveEnabled: false)
        mgrS2.checkHelper()
        try await wait { mgrS2.fanCount == 2 && mgrS2.isHelperReady }
        mgrS2.selectMedium()
        try await wait { !mgrS2.isBusy && mgrS2.mode == .medium }
        hwState2Retire.clearEvents()
        var chS2 = hwState2Retire.channels(); chS2[1].manual = true; chS2[1].target = 6100
        hwState2Retire.replaceChannels(chS2)
        mgrS2.selectCurve()
        try await wait { !mgrS2.isBusy && !mgrS2.isPollInFlight && mgrS2.mode == .system }
        #expect(hwState2Retire.events.contains("auto/0") && !hwState2Retire.events.contains("auto/1"))
        // External controller now sets Fan 1 back to 3500 (HyperMac's old Medium target), then HyperMac quits!
        hwState2Retire.clearEvents()
        chS2 = hwState2Retire.channels(); chS2[1].manual = true; chS2[1].target = 3500
        hwState2Retire.replaceChannels(chS2)
        mgrS2.restoreSystemSync()
        #expect(!hwState2Retire.events.contains("auto/1"))
        #expect(hwState2Retire.channels()[1].manual == true && hwState2Retire.channels()[1].target == 3500)

        // 8. Paused 106°C poll + setManual(rpm: 4000) (0.35s debounce) -> poll's main callback runs during debounce, then 90°C -> ZERO set/ and safetyTripped == true (#735, #780, #788)
        let hwEmergRace = MockFans(count: 1)
        hwEmergRace.peak = 106
        let mgrEmergRace = FanManager(hardware: hwEmergRace, start: false, autoCurveEnabled: true)
        mgrEmergRace.checkHelper()
        try await wait { mgrEmergRace.fanCount == 1 && mgrEmergRace.isHelperReady }
        let tempHit = DispatchSemaphore(value: 0), tempGo = DispatchSemaphore(value: 0)
        let tempPausedOnce = LockedBool()
        hwEmergRace.onTemperature = {
            if tempPausedOnce.testAndSet() {
                tempHit.signal()
                _ = tempGo.wait(timeout: .now() + 2.0)
            }
        }
        mgrEmergRace.poll()
        try await wait { tempHit.wait(timeout: .now()) == .success }
        mgrEmergRace.setManual(rpm: 4000) // 0.35s debounce!
        tempGo.signal() // paused 106°C poll resumes and its main callback runs during the 0.35s debounce!
        try await wait { !mgrEmergRace.isPollInFlight && mgrEmergRace.safetyTripped }
        hwEmergRace.onTemperature = nil
        hwEmergRace.peak = 90
        try await Task.sleep(nanoseconds: 450_000_000) // wait past 0.35s debounce
        try await wait { !mgrEmergRace.isBusy && !mgrEmergRace.isPollInFlight }
        #expect(!hwEmergRace.events.contains { $0.hasPrefix("set/") })
        #expect(mgrEmergRace.safetyTripped)

        // 9. Hot-floor hysteresis:
        //    (a) Waiting Curve 97°C (5900 RPM auto) -> 93°C (2000 RPM auto) retains hotFloorLatched and enters at 4800 RPM (#743)
        let hwWaitHot = MockFans(count: 1)
        hwWaitHot.replaceChannels([FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 5900, target: 0, manual: false)])
        hwWaitHot.peak = 97
        let mgrWaitHot = FanManager(hardware: hwWaitHot, start: false, autoCurveEnabled: true)
        mgrWaitHot.checkHelper()
        try await wait { mgrWaitHot.fanCount == 1 && mgrWaitHot.isHelperReady }
        mgrWaitHot.poll()
        try await wait { !mgrWaitHot.isPollInFlight && !mgrWaitHot.isBusy && !mgrWaitHot.isCurveEngaged }
        hwWaitHot.replaceChannels([FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 2000, target: 0, manual: false)])
        hwWaitHot.peak = 93
        mgrWaitHot.poll()
        try await wait { !mgrWaitHot.isPollInFlight && !mgrWaitHot.isBusy && mgrWaitHot.isCurveEngaged }
        #expect(hwWaitHot.channels()[0].target == 4800)

        //    (b) Default profile 97 -> 91 (verify) -> 93°C releases hotFloorLatched & drops to 79% (4740 RPM) (#782)
        let hw979193 = MockFans(count: 1)
        hw979193.actualFollowsTarget = true
        hw979193.peak = 86
        let mgr979193 = FanManager(hardware: hw979193, start: false, autoCurveEnabled: true)
        mgr979193.checkHelper()
        try await wait { mgr979193.fanCount == 1 && mgr979193.isHelperReady }
        mgr979193.poll()
        try await wait { !mgr979193.isBusy && !mgr979193.isPollInFlight && mgr979193.isCurveEngaged }
        let flippedTo91 = LockedBool()
        hw979193.onSet = { _ in
            if flippedTo91.testAndSet() { hw979193.peak = 91 }
        }
        // Trigger write from 86->90°C, but temperature jumps to 97°C before write, then 91°C at verification
        let flippedTo97 = LockedBool()
        hw979193.onTemperature = {
            // 1st temp read is poll() seeing 90°C; 2nd temp read is apply() pre-write seeing 97°C
            if hw979193.peak == 90 && flippedTo97.testAndSet() {
                // Keep 90 on poll(), bump to 97 on apply()'s pre-write check via onChannels/next call
            }
        }
        hw979193.onTemperature = nil
        let tempSeq = LockedInt()
        hw979193.peak = 90
        hw979193.onTemperature = {
            let n = tempSeq.increment()
            if n == 2 { hw979193.peak = 97 }
        }
        mgr979193.poll()
        try await wait { !mgr979193.isBusy && !mgr979193.isPollInFlight && hw979193.channels()[0].target == 4800 }
        hw979193.onSet = nil; hw979193.onTemperature = nil
        hw979193.peak = 93
        mgr979193.poll()
        try await wait { !mgr979193.isBusy && !mgr979193.isPollInFlight && hw979193.channels()[0].target == 4740 }
        #expect(hw979193.channels()[0].target == 4740)

        //    (c) Custom 79% curve: 100 -> 93 -> 92°C forces reapply down to 4740 RPM (#776, #791)
        let hwCustom79 = MockFans(count: 1)
        hwCustom79.actualFollowsTarget = true
        let mgrC79 = FanManager(hardware: hwCustom79, start: false, autoCurveEnabled: true)
        mgrC79.curveProfile = FanCurveProfile(
            source: .hotspot,
            nodes: [
                FanCurveNode(tempC: 85, speedPercent: 70),
                FanCurveNode(tempC: 90, speedPercent: 79),
                FanCurveNode(tempC: 95, speedPercent: 79),
                FanCurveNode(tempC: 100, speedPercent: 100),
            ],
            systemWhenCool: true
        )
        mgrC79.checkHelper()
        try await wait { mgrC79.fanCount == 1 && mgrC79.isHelperReady }
        hwCustom79.peak = 95
        mgrC79.poll()
        try await wait { !mgrC79.isBusy && !mgrC79.isPollInFlight && hwCustom79.channels()[0].target == 4800 }
        hwCustom79.peak = 92
        mgrC79.poll()
        try await wait { !mgrC79.isBusy && !mgrC79.isPollInFlight && hwCustom79.channels()[0].target == 4740 }
        #expect(hwCustom79.channels()[0].target == 4740)

        //    (d) Paused 97°C poll cancelled by selectSystem() never leaks into later 93°C selectCurve() (#779)
        let hwLeak97 = MockFans(count: 1)
        hwLeak97.peak = 97
        let mgrLeak97 = FanManager(hardware: hwLeak97, start: false, autoCurveEnabled: true)
        mgrLeak97.checkHelper()
        try await wait { mgrLeak97.fanCount == 1 && mgrLeak97.isHelperReady }
        let p97Hit = DispatchSemaphore(value: 0), p97Go = DispatchSemaphore(value: 0)
        let p97Once = LockedBool()
        hwLeak97.onTemperature = {
            if p97Once.testAndSet() { p97Hit.signal(); _ = p97Go.wait(timeout: .now() + 2.0) }
        }
        mgrLeak97.poll()
        try await wait { p97Hit.wait(timeout: .now()) == .success }
        mgrLeak97.selectSystem()
        p97Go.signal()
        try await wait { !mgrLeak97.isPollInFlight && !mgrLeak97.isBusy && mgrLeak97.mode == .system }
        hwLeak97.onTemperature = nil
        hwLeak97.peak = 93
        mgrLeak97.selectCurve()
        try await wait { !mgrLeak97.isPollInFlight && !mgrLeak97.isBusy && mgrLeak97.isCurveEngaged }
        #expect(hwLeak97.channels()[0].target == 4740)

        // 10. Overshoot cooling +185 RPM & +191 RPM converges below 5000 (#746); +90 RPM overshoot with 94->95°C verify stays engaged (#775); 94->95°C inertia bounce steps safely (#784)
        for overshoot in [185.0, 191.0] {
            let hwOv = MockFans(count: 1)
            hwOv.actualFollowsTarget = true
            let mgrOv = FanManager(hardware: hwOv, start: false, autoCurveEnabled: true)
            mgrOv.checkHelper()
            try await wait { mgrOv.fanCount == 1 && mgrOv.isHelperReady }
            hwOv.peak = 100
            mgrOv.poll()
            try await wait { !mgrOv.isBusy && !mgrOv.isPollInFlight && hwOv.channels()[0].target == 6000 }
            hwOv.actualFollowsTarget = false
            hwOv.peak = 94
            for _ in 0..<150 {
                let t = hwOv.channels()[0].target!
                hwOv.changeTelemetry(actual: min(6000, t + overshoot))
                mgrOv.poll()
                try await wait { !mgrOv.isBusy && !mgrOv.isPollInFlight }
                if (hwOv.channels()[0].target ?? 9999) <= 4930 { break }
            }
            #expect((hwOv.channels()[0].target ?? 9999) <= 4930)
        }

        let hwBounce = MockFans(count: 1)
        hwBounce.actualFollowsTarget = true
        let mgrBounce = FanManager(hardware: hwBounce, start: false, autoCurveEnabled: true)
        mgrBounce.checkHelper()
        try await wait { mgrBounce.fanCount == 1 && mgrBounce.isHelperReady }
        hwBounce.peak = 100
        mgrBounce.poll()
        try await wait { !mgrBounce.isBusy && !mgrBounce.isPollInFlight && hwBounce.channels()[0].target == 6000 }
        hwBounce.actualFollowsTarget = false
        hwBounce.peak = 94
        mgrBounce.poll()
        try await wait { !mgrBounce.isBusy && !mgrBounce.isPollInFlight }
        let bTarget = hwBounce.channels()[0].target!
        hwBounce.changeTelemetry(actual: min(6000, bTarget + 90))
        hwBounce.clearEvents()
        let bSeq = LockedInt()
        hwBounce.onTemperature = {
            if bSeq.increment() >= 3 { hwBounce.peak = 95 }
        }
        mgrBounce.poll()
        try await wait { !mgrBounce.isBusy && !mgrBounce.isPollInFlight }
        hwBounce.onTemperature = nil
        #expect(!hwBounce.events.contains("auto/0"))
        #expect(mgrBounce.isCurveEngaged && !mgrBounce.safetyTripped)

        // 11. 2-click System escape hatch probed fresh + popover close & release clear warning + no false warning after High -> System -> System (#732, #786, #793, #799, #808)
        let hwStuck = MockFans(count: 1)
        hwStuck.replaceChannels([FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 2000, target: 0, manual: false)])
        let mgrStuck = FanManager(hardware: hwStuck, start: false, autoCurveEnabled: false)
        mgrStuck.checkHelper()
        try await wait { mgrStuck.fanCount == 1 && mgrStuck.isHelperReady }
        // External fan becomes manual AFTER cached snapshot -> fresh probe in selectSystem still detects it (#808)
        hwStuck.replaceChannels([FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 1500, target: 1500, manual: true)])
        mgrStuck.selectSystem() // 1st click probes fresh, warns & arms
        try await wait { !mgrStuck.isBusy }
        #expect(hwStuck.events.isEmpty && mgrStuck.errorMessage != nil)
        mgrStuck.setPopoverVisible(false) // closes popover -> disarms AND clears warning! (#786, #799)
        #expect(mgrStuck.errorMessage == nil)
        mgrStuck.selectSystem() // must warn again, NOT force-restore on 1st click after reopen!
        try await wait { !mgrStuck.isBusy }
        #expect(hwStuck.events.isEmpty && mgrStuck.errorMessage != nil)
        mgrStuck.selectSystem() // 2nd consecutive click force-restores!
        try await wait { !mgrStuck.isBusy && hwStuck.channels()[0].manual == false }
        #expect(hwStuck.events.contains("auto/0"))
        // High -> System -> System before next poll must NOT produce false warning (#793)
        mgrStuck.selectHigh()
        try await wait { !mgrStuck.isBusy && mgrStuck.mode == .high }
        mgrStuck.selectSystem()
        try await wait { !mgrStuck.isBusy && mgrStuck.mode == .system }
        mgrStuck.selectSystem()
        try await wait { !mgrStuck.isBusy && mgrStuck.mode == .system }
        #expect(mgrStuck.errorMessage == nil)

        // 12. checkHelper() during active High after partial wake never cancels High (#785); concurrent checkHelper() coalesces startup restore to strictly one auto/0 (#792)
        let hwPWHi = MockFans(count: 2)
        hwPWHi.version = 6
        hwPWHi.isHelperBinaryPresent = true
        hwPWHi.actualFollowsTarget = true
        hwPWHi.replaceChannels([
            FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 1500, target: 1500, manual: true),
            FanChannel(id: 1, minimum: 1000, maximum: 7000, actual: 1500, target: 1500, manual: true),
        ])
        let mgrPWHi = FanManager(hardware: hwPWHi, start: true, defaults: UserDefaults(suiteName: "hypermac.pwhi.\(UUID().uuidString)")!, autoCurveEnabled: false)
        try await wait { mgrPWHi.fanCount == 2 }
        mgrPWHi.willSleep()
        // On wake, helper is v7, expectedRestoreFanIDs captures {0, 1}, but only Fan 0 enumerates initially -> Fan 0 restores cleanly while pendingStartupRestore stays true!
        hwPWHi.version = PrivilegedHelper.requiredFanVersion
        hwPWHi.replaceChannels([FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 1500, target: 1500, manual: true)])
        mgrPWHi.didWake()
        try await wait { !mgrPWHi.isBusy && mgrPWHi.fanCount == 1 && mgrPWHi.isHelperReady && hwPWHi.channels()[0].manual == false }
        // User activates High on Fan 0 while pendingStartupRestore is still true for absent Fan 1, then checkHelper() runs
        mgrPWHi.selectHigh()
        try await wait { !mgrPWHi.isBusy && mgrPWHi.mode == .high }
        hwPWHi.clearEvents()
        mgrPWHi.checkHelper()
        try await Task.sleep(nanoseconds: 100_000_000)
        try await wait { !mgrPWHi.isBusy && !mgrPWHi.isPollInFlight }
        #expect(mgrPWHi.mode == .high && !hwPWHi.events.contains("auto/0"))

        let hwCoal = MockFans(count: 1)
        hwCoal.version = 6
        hwCoal.isHelperBinaryPresent = true
        hwCoal.replaceChannels([FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 1500, target: 1500, manual: true)])
        let mgrCoal = FanManager(hardware: hwCoal, start: true, defaults: UserDefaults(suiteName: "hypermac.coal.\(UUID().uuidString)")!, autoCurveEnabled: false)
        try await wait { mgrCoal.fanCount == 1 }
        hwCoal.version = PrivilegedHelper.requiredFanVersion
        mgrCoal.checkHelper()
        mgrCoal.checkHelper()
        try await wait { mgrCoal.isHelperReady && !mgrCoal.isBusy && hwCoal.channels()[0].manual == false }
        #expect(hwCoal.events.filter { $0 == "auto/0" }.count == 1)

        // 13. .missingSensorUnconfirmed sets missingSensorTripFromCurve so valid 89°C after selectSystem() clears safetyTripped & stops polling (#737, #747)
        let hwMSU = MockFans(count: 1)
        hwMSU.actualFollowsTarget = true
        hwMSU.peak = 86
        let mgrMSU = FanManager(hardware: hwMSU, start: false, autoCurveEnabled: true)
        mgrMSU.checkHelper()
        try await wait { mgrMSU.fanCount == 1 && mgrMSU.isHelperReady }
        mgrMSU.poll()
        try await wait { !mgrMSU.isBusy && !mgrMSU.isPollInFlight && mgrMSU.isCurveEngaged }
        hwMSU.failRestoreID = 0
        hwMSU.onSet = { _ in hwMSU.noTemperature = true }
        hwMSU.peak = 90
        mgrMSU.poll()
        try await wait(timeout: 4.0) { !mgrMSU.isBusy && !mgrMSU.isPollInFlight && mgrMSU.mode == .unknown && mgrMSU.safetyTripped }
        hwMSU.onSet = nil
        hwMSU.failRestoreID = nil
        mgrMSU.selectSystem()
        try await wait { !mgrMSU.isBusy && mgrMSU.mode == .system }
        hwMSU.noTemperature = false
        hwMSU.peak = 89
        mgrMSU.poll()
        try await wait { !mgrMSU.isPollInFlight && !mgrMSU.safetyTripped }
        #expect(!mgrMSU.safetyTripped && !mgrMSU.isPolling)

        // 14. Explicit selectHigh() after firmware reverted Medium (manual == false) succeeds without yielding (#755, #764)
        let hwExp = MockFans(count: 1)
        hwExp.actualFollowsTarget = true
        let mgrExp = FanManager(hardware: hwExp, start: false, autoCurveEnabled: false)
        mgrExp.checkHelper()
        try await wait { mgrExp.fanCount == 1 && mgrExp.isHelperReady }
        mgrExp.selectMedium()
        try await wait { !mgrExp.isBusy && mgrExp.mode == .medium }
        var chExp = hwExp.channels(); chExp[0].manual = false; chExp[0].target = 2100
        hwExp.replaceChannels(chExp)
        mgrExp.selectHigh()
        try await wait { !mgrExp.isBusy && mgrExp.mode == .high }
        #expect(hwExp.channels()[0].manual == true && hwExp.channels()[0].target == 4800)
    }

    @Test @MainActor func round39EdgeCaseRegressionInvariants() async throws {
        // 1. Confirmed auto Fan 0 is subtracted from expectedRestoreFanIDs and excluded if external later claims Fan 0 before Fan 1 returns (#795, #805)
        let hwConfExcl = MockFans(count: 2)
        hwConfExcl.version = 6
        hwConfExcl.isHelperBinaryPresent = true
        hwConfExcl.replaceChannels([
            FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 1500, target: 1500, manual: true),
            FanChannel(id: 1, minimum: 1000, maximum: 7000, actual: 1500, target: 1500, manual: true),
        ])
        let mgrCE = FanManager(hardware: hwConfExcl, start: true, defaults: UserDefaults(suiteName: "hypermac.confexcl.\(UUID().uuidString)")!, autoCurveEnabled: false)
        try await wait { mgrCE.fanCount == 2 }
        mgrCE.willSleep()
        hwConfExcl.version = PrivilegedHelper.requiredFanVersion
        hwConfExcl.replaceChannels([FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 1500, target: 1500, manual: true)])
        mgrCE.didWake()
        try await wait { !mgrCE.isBusy && mgrCE.fanCount == 1 && hwConfExcl.channels()[0].manual == false }
        // External controller now claims already-confirmed Fan 0 (5900 RPM), and Fan 1 returns!
        hwConfExcl.clearEvents()
        hwConfExcl.replaceChannels([
            FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 5900, target: 5900, manual: true),
            FanChannel(id: 1, minimum: 1000, maximum: 7000, actual: 1500, target: 1500, manual: true),
        ])
        mgrCE.checkHelper()
        try await wait { !mgrCE.isBusy && mgrCE.fanCount == 2 && hwConfExcl.channels()[1].manual == false }
        #expect(hwConfExcl.events.contains("auto/1") && !hwConfExcl.events.contains("auto/0"))
        #expect(hwConfExcl.channels()[0].manual == true && hwConfExcl.channels()[0].target == 5900)

        // 2. Transient write failure at 93°C after 97°C waiting sample preserves hotFloorLatched (retries at 4800, not 4740) (#796, #807)
        let hwFailHot = MockFans(count: 1)
        hwFailHot.replaceChannels([FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 5900, target: 0, manual: false)])
        hwFailHot.peak = 97
        let mgrFH = FanManager(hardware: hwFailHot, start: false, autoCurveEnabled: true)
        mgrFH.checkHelper()
        try await wait { mgrFH.fanCount == 1 && mgrFH.isHelperReady }
        mgrFH.poll()
        try await wait { !mgrFH.isPollInFlight && !mgrFH.isBusy && !mgrFH.isCurveEngaged }
        hwFailHot.replaceChannels([FanChannel(id: 0, minimum: 1000, maximum: 6000, actual: 2000, target: 0, manual: false)])
        hwFailHot.peak = 93
        hwFailHot.failSetID = 0
        mgrFH.poll()
        try await wait { !mgrFH.isPollInFlight && !mgrFH.isBusy && mgrFH.errorMessage != nil }
        hwFailHot.failSetID = nil
        mgrFH.clearWriteBackoffForTesting()
        mgrFH.poll()
        try await wait { !mgrFH.isPollInFlight && !mgrFH.isBusy && mgrFH.isCurveEngaged }
        #expect(hwFailHot.channels()[0].target == 4800)

        // 3. Hot-floor retry loop is strictly bounded even if temperature oscillates 92 -> 95 -> 92 (#801)
        let hwOsc = MockFans(count: 1)
        hwOsc.peak = 92
        let oscSeq = LockedInt()
        hwOsc.onTemperature = {
            // Every poll sees 92°C; verify inside apply sees 95°C -> triggers bounded retry (at most 2 retries, never infinite!)
            let n = oscSeq.increment()
            hwOsc.peak = (n % 3 == 0) ? 95 : 92
        }
        let mgrOsc = FanManager(hardware: hwOsc, start: false, autoCurveEnabled: true)
        mgrOsc.checkHelper()
        try await wait { mgrOsc.fanCount == 1 && mgrOsc.isHelperReady }
        mgrOsc.poll()
        try await wait(timeout: 3.0) { !mgrOsc.isBusy && !mgrOsc.isPollInFlight && mgrOsc.mode == .system }
        hwOsc.onTemperature = nil
        let setCountOsc = hwOsc.events.filter { $0.hasPrefix("set/") }.count
        #expect(setCountOsc >= 1 && setCountOsc <= 4)

        // 4. Second speed request (Medium) during slider debounce after 106°C poll cannot erase emergency without restoring owned fans (#802)
        let hwEm2 = MockFans(count: 1)
        hwEm2.actualFollowsTarget = true
        hwEm2.peak = 86
        let mgrEm2 = FanManager(hardware: hwEm2, start: false, autoCurveEnabled: true)
        mgrEm2.checkHelper()
        try await wait { mgrEm2.fanCount == 1 && mgrEm2.isHelperReady }
        mgrEm2.poll()
        try await wait { !mgrEm2.isBusy && !mgrEm2.isPollInFlight && mgrEm2.isCurveEngaged }
        let em2Hit = DispatchSemaphore(value: 0), em2Go = DispatchSemaphore(value: 0)
        let em2Paused = LockedBool()
        hwEm2.peak = 106
        hwEm2.onTemperature = {
            if em2Paused.testAndSet() { em2Hit.signal(); _ = syncSemaphoreWait(em2Go, timeout: 2.0) }
        }
        mgrEm2.poll()
        try await wait { em2Hit.wait(timeout: .now()) == .success }
        mgrEm2.setManual(rpm: 4000) // 0.35s debounce
        em2Go.signal()
        try await wait { !mgrEm2.isPollInFlight && mgrEm2.safetyTripped }
        hwEm2.onTemperature = nil
        hwEm2.peak = 90
        hwEm2.clearEvents()
        mgrEm2.selectMedium()
        try await wait { !mgrEm2.isBusy && !mgrEm2.isPollInFlight && hwEm2.channels()[0].manual == false }
        #expect(!hwEm2.events.contains { $0.hasPrefix("set/") })
        #expect(hwEm2.events.contains("auto/0") && mgrEm2.safetyTripped)

        // 5. Initial 2-fan Curve takeover: Fan 0 reaches 4200 RPM, then external sets Fan 0 to 5800 while Fan 1 is written -> spares Fan 0, emits auto/1 only (#803)
        let hwProm = MockFans(count: 2)
        hwProm.hasFtst = true
        let coreProm = FanControlCore(hardware: hwProm, attempts: 2, pause: {})
        hwProm.onSet = { id in
            if id == 1 {
                var ch = hwProm.channelsRawForCallback()
                ch[0].manual = true; ch[0].target = 5800
                hwProm.replaceChannels(ch)
            }
        }
        let promRes = coreProm.apply(
            target: .proportional(0.7),
            channels: hwProm.channels(),
            token: coreProm.begin(),
            floorToLiveActual: true,
            enforceHotBoostFloor: true,
            yieldOnExternalDrift: true
        )
        hwProm.onSet = nil
        #expect(promRes == .automatic)
        #expect(!hwProm.events.contains("auto/0") && hwProm.events.contains("auto/1"))
        #expect(hwProm.channels()[0].target == 5800 && hwProm.channels()[0].manual == true)

        // 6. State 2 & State 4 retire detected external Fan 1 immediately so returning Fan 1 to old target before restore still spares Fan 1 (#804)
        let hwRetIm = MockFans(count: 2)
        hwRetIm.hasFtst = true
        hwRetIm.actualFollowsTarget = true
        let mgrRI = FanManager(hardware: hwRetIm, start: false, autoCurveEnabled: false)
        mgrRI.checkHelper()
        try await wait { mgrRI.fanCount == 2 && mgrRI.isHelperReady }
        mgrRI.selectMedium()
        try await wait { !mgrRI.isBusy && mgrRI.mode == .medium }
        hwRetIm.clearEvents()
        var chRI = hwRetIm.channels(); chRI[1].manual = true; chRI[1].target = 6100
        hwRetIm.replaceChannels(chRI)
        hwRetIm.onRestore = { id in
            if id == 0 {
                // External controller flips Fan 1 back to 3500 while Fan 0 is restoring!
                var ch = hwRetIm.channelsRawForCallback(); ch[1].manual = true; ch[1].target = 3500
                hwRetIm.replaceChannels(ch)
            }
        }
        mgrRI.selectCurve()
        try await wait { !mgrRI.isBusy && !mgrRI.isPollInFlight && mgrRI.mode == .system }
        hwRetIm.onRestore = nil
        #expect(hwRetIm.events.contains("auto/0") && !hwRetIm.events.contains("auto/1"))
        #expect(hwRetIm.channels()[1].manual == true && hwRetIm.channels()[1].target == 3500)

        // 6B. Engaged Curve State 4 poll variant of immediate retirement (#834)
        let hwRetS4 = MockFans(count: 2); hwRetS4.hasFtst = true; hwRetS4.actualFollowsTarget = true; hwRetS4.peak = 86
        let mgrRS4 = FanManager(hardware: hwRetS4, start: false, autoCurveEnabled: true)
        mgrRS4.checkHelper(); try await wait { mgrRS4.fanCount == 2 && mgrRS4.isHelperReady }
        mgrRS4.poll(); try await wait { !mgrRS4.isBusy && !mgrRS4.isPollInFlight && mgrRS4.isCurveEngaged }
        let oldF1Target = hwRetS4.channels()[1].target!; hwRetS4.clearEvents()
        var chS4 = hwRetS4.channels(); chS4[1].manual = true; chS4[1].target = 6100; hwRetS4.replaceChannels(chS4)
        hwRetS4.onRestore = { id in if id == 0 { var ch = hwRetS4.channelsRawForCallback(); ch[1].manual = true; ch[1].target = oldF1Target; hwRetS4.replaceChannels(ch) } }
        mgrRS4.poll(); try await wait { !mgrRS4.isBusy && !mgrRS4.isPollInFlight && mgrRS4.mode == .system }; hwRetS4.onRestore = nil
        #expect(hwRetS4.events.contains("auto/0") && !hwRetS4.events.contains("auto/1") && hwRetS4.channels()[1].target == oldF1Target)

        // 7. Queued debounced manual slider write is cancelled when helper drops to v6 during debounce (#806)
        let hwDropH = MockFans(count: 1)
        let mgrDH = FanManager(hardware: hwDropH, start: false, autoCurveEnabled: false)
        mgrDH.checkHelper()
        try await wait { mgrDH.fanCount == 1 && mgrDH.isHelperReady }
        mgrDH.setManual(rpm: 2500) // 0.35s debounce
        hwDropH.version = 6
        mgrDH.checkHelper()
        try await wait { !mgrDH.isHelperReady }
        try await Task.sleep(nanoseconds: 450_000_000)
        #expect(!hwDropH.events.contains { $0.hasPrefix("set/") })
        #expect(mgrDH.mode == .system)
    }
}

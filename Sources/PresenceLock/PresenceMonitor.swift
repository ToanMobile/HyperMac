import Foundation

@MainActor
public final class PresenceMonitor {
    nonisolated public static let defaultCheckIntervalSeconds: TimeInterval = 5
    nonisolated public static let minCheckIntervalSeconds: TimeInterval = 1
    nonisolated public static let maxCheckIntervalSeconds: TimeInterval = 300
    nonisolated public static let presetCheckIntervals: [Int] = [3, 5, 10, 15, 30, 60, 120]
    nonisolated internal static let postLockVerificationDelaySeconds: TimeInterval = 3

    nonisolated public static func clampCheckInterval(
        _ seconds: TimeInterval,
        fallback: TimeInterval = PresenceMonitor.defaultCheckIntervalSeconds
    ) -> TimeInterval {
        let safeFallback: TimeInterval
        if fallback.isFinite, fallback >= minCheckIntervalSeconds {
            safeFallback = min(maxCheckIntervalSeconds, max(minCheckIntervalSeconds, fallback.rounded()))
        } else {
            safeFallback = defaultCheckIntervalSeconds
        }
        guard seconds.isFinite else { return safeFallback }
        return min(maxCheckIntervalSeconds, max(minCheckIntervalSeconds, seconds.rounded()))
    }

    public private(set) var checkIntervalSeconds: TimeInterval
    public private(set) var activeSchedule: ActiveSchedule

    private let checker: PresenceChecking
    private let screenLocker: ScreenLocking
    private let sessionObserver: SystemSessionObserving
    private let timerScheduler: TimerScheduling
    private let clock: ClockProviding
    private let activityManager: AppActivityManaging
    private let inputIdleProvider: UserInputIdleProviding
    private let intervalStore: CheckIntervalStoring?
    private let scheduleStore: ActiveScheduleStoring?
    private let calendar: Calendar

    private enum PostPermissionDesiredState {
        case none
        case active
        case paused
    }

    private var state: MonitorState = .idle
    private var nextCheckDate: Date?
    private var lastOutcome: PresenceCheckOutcome?
    private var lastCheckDate: Date?
    private var autoLockCount: Int = 0
    private var lastMessage: String?
    private var lastFailureMessage: String?

    private var stateGeneration: UInt64 = 0
    private var pendingTimer: CancellableToken?
    private var activeCheckTask: Task<Void, Never>?
    private var isRequestingPermission: Bool = false
    private var postPermissionDesiredState: PostPermissionDesiredState = .none
    private var hasUnconfirmedLockAttempt: Bool = false

    public var onSnapshotChange: (@MainActor (MonitorSnapshot) -> Void)?

    public var snapshot: MonitorSnapshot {
        MonitorSnapshot(
            state: state,
            checkIntervalSeconds: checkIntervalSeconds,
            activeSchedule: activeSchedule,
            nextCheckDate: nextCheckDate,
            lastOutcome: lastOutcome,
            lastCheckDate: lastCheckDate,
            autoLockCount: autoLockCount,
            lastMessage: lastMessage,
            lastFailureMessage: lastFailureMessage,
            isDryRun: screenLocker.isDryRun
        )
    }

    public init(
        checkIntervalSeconds: TimeInterval? = nil,
        activeSchedule: ActiveSchedule? = nil,
        checker: PresenceChecking,
        screenLocker: ScreenLocking,
        sessionObserver: SystemSessionObserving,
        timerScheduler: TimerScheduling,
        clock: ClockProviding = SystemClock(),
        activityManager: AppActivityManaging,
        inputIdleProvider: UserInputIdleProviding = MacOSUserInputIdleProvider(),
        intervalStore: CheckIntervalStoring? = nil,
        scheduleStore: ActiveScheduleStoring? = nil,
        calendar: Calendar = .autoupdatingCurrent
    ) {
        let resolvedInterval: TimeInterval
        if let explicit = checkIntervalSeconds {
            resolvedInterval = Self.clampCheckInterval(explicit)
        } else if let loaded = intervalStore?.loadCheckIntervalSeconds(),
                  loaded.isFinite,
                  loaded >= Self.minCheckIntervalSeconds {
            resolvedInterval = Self.clampCheckInterval(loaded)
        } else {
            resolvedInterval = Self.defaultCheckIntervalSeconds
        }

        let resolvedSchedule: ActiveSchedule
        if let explicitSchedule = activeSchedule {
            resolvedSchedule = explicitSchedule
        } else if let loadedSchedule = scheduleStore?.loadActiveSchedule() {
            resolvedSchedule = loadedSchedule
        } else {
            resolvedSchedule = .defaultOfficeHours
        }

        self.checkIntervalSeconds = resolvedInterval
        self.activeSchedule = resolvedSchedule
        self.checker = checker
        self.screenLocker = screenLocker
        self.sessionObserver = sessionObserver
        self.timerScheduler = timerScheduler
        self.clock = clock
        self.activityManager = activityManager
        self.inputIdleProvider = inputIdleProvider
        self.intervalStore = intervalStore
        self.scheduleStore = scheduleStore
        self.calendar = calendar

        self.sessionObserver.onSessionDidLock = { [weak self] in
            self?.handleSessionDidLock()
        }
        self.sessionObserver.onSessionDidUnlock = { [weak self] in
            self?.handleSessionDidUnlock()
        }
        self.sessionObserver.onSystemWakeOrClockChange = { [weak self] in
            self?.reconcileSessionLockState()
            self?.reevaluateSchedule()
        }
    }

    public func start() async {
        if isRequestingPermission {
            postPermissionDesiredState = .active
            return
        }
        guard state != .monitoring, state != .checking else {
            return
        }
        if case .pausedScreenLocked = state, hasUnconfirmedLockAttempt { return }

        let status = checker.currentPermissionStatus()
        switch status {
        case .authorized:
            enterActiveOrLockedState()

        case .notDetermined:
            isRequestingPermission = true
            postPermissionDesiredState = .active
            lastMessage = "Đang chờ cấp quyền truy cập Camera từ macOS..."
            emitSnapshot()
            let granted = await checker.requestPermission()
            isRequestingPermission = false

            let desired = postPermissionDesiredState
            postPermissionDesiredState = .none

            switch desired {
            case .none:
                return
            case .paused:
                return
            case .active:
                if granted {
                    enterActiveOrLockedState()
                } else {
                    enterPermissionRequired(message: "Chưa được cấp quyền Camera. Hãy bật quyền trong Cài đặt Hệ thống.")
                }
            }

        case .denied, .restricted:
            enterPermissionRequired(message: "Chưa được cấp quyền Camera. Hãy bật quyền trong Cài đặt Hệ thống.")
        }
    }

    public func refreshPermissionIfNeeded() {
        guard state == .permissionRequired else { return }
        if checker.currentPermissionStatus() == .authorized {
            enterActiveOrLockedState()
        }
    }

    public func reconcileSessionLockState() {
        guard state == .pausedScreenLocked,
              !hasUnconfirmedLockAttempt,
              !sessionObserver.isScreenLocked else {
            return
        }
        handleSessionDidUnlock()
    }

    public func pause() {
        stateGeneration &+= 1
        if isRequestingPermission {
            postPermissionDesiredState = .paused
        }
        if hasUnconfirmedLockAttempt && !sessionObserver.isScreenLocked { autoLockCount = max(0, autoLockCount - 1) }
        hasUnconfirmedLockAttempt = false
        cancelScheduledAndActiveWork()
        activityManager.endMonitoringActivity()
        state = .pausedByUser
        nextCheckDate = nil
        lastMessage = "Đã tạm dừng theo dõi camera."
        emitSnapshot()
    }

    public func resume() async {
        if isRequestingPermission {
            postPermissionDesiredState = .active
            return
        }
        switch state {
        case .permissionRequired:
            await start()
        case .pausedByUser, .idle:
            if checker.currentPermissionStatus() == .authorized {
                stateGeneration &+= 1
                enterActiveOrLockedState()
            } else {
                await start()
            }
        case .monitoring, .checking, .pausedOutsideSchedule, .pausedScreenLocked:
            return
        }
    }

    public func stop() {
        stateGeneration &+= 1
        postPermissionDesiredState = .none
        if hasUnconfirmedLockAttempt && !sessionObserver.isScreenLocked { autoLockCount = max(0, autoLockCount - 1) }
        hasUnconfirmedLockAttempt = false
        cancelScheduledAndActiveWork()
        sessionObserver.stopObserving()
        activityManager.endMonitoringActivity()
        state = .idle
        nextCheckDate = nil
        lastFailureMessage = nil
        emitSnapshot()
    }

    public func checkNow() {
        guard state == .monitoring else { return }
        beginCheck(respectInputIdle: false)
    }

    public func updateCheckInterval(_ seconds: TimeInterval) {
        let clamped = Self.clampCheckInterval(seconds, fallback: checkIntervalSeconds)
        guard clamped != checkIntervalSeconds else { return }

        checkIntervalSeconds = clamped
        intervalStore?.saveCheckIntervalSeconds(clamped)
        switch state {
        case .monitoring:
            lastMessage = "Đã đổi thời gian chờ sang \(Int(clamped)) giây."
            scheduleNextCheck()
            emitSnapshot()
        case .checking, .pausedByUser, .pausedOutsideSchedule, .pausedScreenLocked, .permissionRequired, .idle:
            emitSnapshot()
        }
    }

    public func updateActiveSchedule(_ schedule: ActiveSchedule) {
        guard schedule != activeSchedule else { return }

        activeSchedule = schedule
        scheduleStore?.saveActiveSchedule(schedule)

        switch state {
        case .monitoring:
            let now = clock.now()
            if !activeSchedule.contains(now, calendar: calendar) {
                enterPausedOutsideSchedule(at: now)
            } else {
                lastMessage = "Đã cập nhật khung giờ hoạt động: \(activeSchedule.displaySummary)."
                scheduleNextCheck()
                emitSnapshot()
            }
        case .pausedOutsideSchedule:
            let now = clock.now()
            if activeSchedule.contains(now, calendar: calendar) {
                enterActiveOrLockedState()
            } else {
                enterPausedOutsideSchedule(at: now)
            }
        case .checking:
            let now = clock.now()
            if !activeSchedule.contains(now, calendar: calendar) {
                enterPausedOutsideSchedule(at: now)
            } else {
                scheduleClosingBoundaryTimerDuringCheck(generation: stateGeneration, now: now)
                emitSnapshot()
            }
        case .pausedByUser, .pausedScreenLocked, .permissionRequired, .idle:
            emitSnapshot()
        }
    }

    // MARK: - Private State Transitions

    private func enterActiveOrLockedState() {
        cancelScheduledAndActiveWork()
        lastFailureMessage = nil
        sessionObserver.startObserving()

        if sessionObserver.isScreenLocked {
            activityManager.endMonitoringActivity()
            state = .pausedScreenLocked
            nextCheckDate = nil
            lastMessage = "Màn hình đang khóa — tạm dừng kiểm tra camera."
            emitSnapshot()
            return
        }

        let now = clock.now()
        if !activeSchedule.contains(now, calendar: calendar) {
            enterPausedOutsideSchedule(at: now)
            return
        }

        state = .monitoring
        lastMessage = "Đang theo dõi — đứng yên phím/chuột \(Int(checkIntervalSeconds)) giây mới kiểm tra camera."
        activityManager.beginMonitoringActivity()
        scheduleNextCheck()
        emitSnapshot()
    }

    private func enterPausedOutsideSchedule(at evaluatedNow: Date? = nil) {
        let now = evaluatedNow ?? clock.now()
        if activeSchedule.contains(now, calendar: calendar) {
            enterActiveOrLockedState()
            return
        }

        stateGeneration &+= 1
        cancelScheduledAndActiveWork()
        activityManager.endMonitoringActivity()
        state = .pausedOutsideSchedule
        lastMessage = "Ngoài giờ hoạt động (\(activeSchedule.displaySummary)) — tạm dừng camera."

        if let nextStart = activeSchedule.nextTransitionDate(after: now, calendar: calendar) {
            let delay = max(1, nextStart.timeIntervalSince(now))
            let generation = stateGeneration
            nextCheckDate = nextStart
            pendingTimer = timerScheduler.schedule(after: delay) { [weak self] in
                guard let self else { return }
                guard self.state == .pausedOutsideSchedule, self.stateGeneration == generation else { return }
                self.reevaluateSchedule()
            }
        } else {
            nextCheckDate = nil
        }

        emitSnapshot()
    }

    private func enterPermissionRequired(message: String) {
        stateGeneration &+= 1
        cancelScheduledAndActiveWork()
        activityManager.endMonitoringActivity()
        state = .permissionRequired
        nextCheckDate = nil
        lastMessage = message
        emitSnapshot()
    }

    private func scheduleNextCheck(after delaySeconds: TimeInterval? = nil) {
        pendingTimer?.cancel()
        pendingTimer = nil

        guard state == .monitoring else {
            nextCheckDate = nil
            return
        }

        let now = clock.now()
        guard activeSchedule.contains(now, calendar: calendar) else {
            enterPausedOutsideSchedule(at: now)
            return
        }

        var effectiveDelay = min(checkIntervalSeconds, max(0.5, delaySeconds ?? checkIntervalSeconds))
        if let windowEnd = activeSchedule.nextTransitionDate(after: now, calendar: calendar) {
            let remainingInWindow = windowEnd.timeIntervalSince(now)
            if remainingInWindow <= 0 {
                enterPausedOutsideSchedule(at: now)
                return
            }
            if remainingInWindow < effectiveDelay {
                effectiveDelay = remainingInWindow
            }
        }

        let generation = stateGeneration
        nextCheckDate = now.addingTimeInterval(effectiveDelay)
        pendingTimer = timerScheduler.schedule(after: effectiveDelay) { [weak self] in
            guard let self else { return }
            guard self.state == .monitoring, self.stateGeneration == generation else { return }
            self.beginCheck(respectInputIdle: true)
        }
    }

    private func beginCheck(respectInputIdle: Bool) {
        guard state == .monitoring, activeCheckTask == nil else { return }

        pendingTimer?.cancel()
        pendingTimer = nil
        nextCheckDate = nil

        if sessionObserver.isScreenLocked {
            transitionToScreenLocked(message: "Màn hình đã khóa — bỏ qua lần kiểm tra.")
            return
        }

        let checkNow = clock.now()
        if !activeSchedule.contains(checkNow, calendar: calendar) {
            enterPausedOutsideSchedule(at: checkNow)
            return
        }

        if respectInputIdle {
            let idleSeconds = normalizedIdleSeconds()
            if idleSeconds < checkIntervalSeconds {
                let remaining = min(checkIntervalSeconds, max(0.5, checkIntervalSeconds - idleSeconds))
                lastMessage = "Đang có thao tác phím/chuột — chưa cần mở camera."
                scheduleNextCheck(after: remaining)
                emitSnapshot()
                return
            }
        }

        let armNow = clock.now()
        guard activeSchedule.contains(armNow, calendar: calendar) else {
            enterPausedOutsideSchedule(at: armNow)
            return
        }

        let generation = stateGeneration
        state = .checking
        scheduleClosingBoundaryTimerDuringCheck(generation: generation, now: armNow)
        emitSnapshot()

        guard state == .checking, stateGeneration == generation else {
            return
        }

        activeCheckTask = Task { @MainActor [weak self] in
            guard let self else { return }
            guard !Task.isCancelled,
                  generation == self.stateGeneration,
                  self.state == .checking else {
                return
            }

            if self.sessionObserver.isScreenLocked {
                self.transitionToScreenLocked(message: "Màn hình đã khóa trước khi kiểm tra.")
                return
            }

            let taskStartNow = self.clock.now()
            if !self.activeSchedule.contains(taskStartNow, calendar: self.calendar) {
                self.enterPausedOutsideSchedule(at: taskStartNow)
                return
            }

            let outcome = await self.checker.checkPresence()

            guard !Task.isCancelled,
                  generation == self.stateGeneration,
                  self.state == .checking else {
                return
            }

            self.activeCheckTask = nil
            self.pendingTimer?.cancel()
            self.pendingTimer = nil

            if self.sessionObserver.isScreenLocked {
                self.transitionToScreenLocked(message: "Màn hình đã khóa trong lúc kiểm tra.")
                return
            }

            self.handleCheckOutcome(outcome, respectInputIdle: respectInputIdle)
        }
    }

    private func scheduleClosingBoundaryTimerDuringCheck(generation: UInt64, now: Date) {
        pendingTimer?.cancel()
        pendingTimer = nil

        guard state == .checking else {
            return
        }

        guard activeSchedule.contains(now, calendar: calendar) else {
            enterPausedOutsideSchedule(at: now)
            return
        }

        guard let windowEnd = activeSchedule.nextTransitionDate(after: now, calendar: calendar) else {
            return
        }

        let remaining = windowEnd.timeIntervalSince(now)
        guard remaining > 0 else {
            enterPausedOutsideSchedule(at: now)
            return
        }

        pendingTimer = timerScheduler.schedule(after: remaining) { [weak self] in
            guard let self else { return }
            guard self.state == .checking, self.stateGeneration == generation else { return }
            self.reevaluateSchedule()
        }
    }

    private func handleCheckOutcome(_ outcome: PresenceCheckOutcome, respectInputIdle: Bool) {
        let outcomeNow = clock.now()
        lastOutcome = outcome
        lastCheckDate = outcomeNow

        if case .permissionDenied = outcome {
            enterPermissionRequired(message: "Quyền Camera bị từ chối. Không khóa màn hình.")
            return
        }

        if !activeSchedule.contains(outcomeNow, calendar: calendar) {
            enterPausedOutsideSchedule(at: outcomeNow)
            return
        }

        switch outcome {
        case .present(let faceCount, let humanCount):
            lastFailureMessage = nil
            lastMessage = "Có người ngồi tại bàn (\(faceCount) khuôn mặt, \(humanCount) thân trên)."
            state = .monitoring
            scheduleNextCheck()
            emitSnapshot()

        case .absent:
            if respectInputIdle {
                let postCheckIdle = normalizedIdleSeconds()
                if postCheckIdle < checkIntervalSeconds {
                    let remaining = min(checkIntervalSeconds, max(0.5, checkIntervalSeconds - postCheckIdle))
                    lastMessage = "Phát hiện thao tác phím/chuột — hủy khóa màn hình."
                    state = .monitoring
                    scheduleNextCheck(after: remaining)
                    emitSnapshot()
                    return
                }
            }

            let lockNow = clock.now()
            guard activeSchedule.contains(lockNow, calendar: calendar) else {
                enterPausedOutsideSchedule(at: lockNow)
                return
            }

            let lockResult = screenLocker.lockScreen()
            switch lockResult {
            case .locked:
                lastFailureMessage = nil
                autoLockCount += 1
                if screenLocker.isDryRun {
                    lastMessage = "Dry-run: không có người ngồi tại bàn — đã giả lập khóa màn hình (Cmd+Ctrl+Q)."
                    state = .monitoring
                    scheduleNextCheck()
                    emitSnapshot()
                } else {
                    transitionToScreenLocked(
                        message: "Không có người ngồi tại bàn — đã tự khóa màn hình (Cmd+Ctrl+Q).",
                        verifyLock: true
                    )
                }

            case .failed(let reason):
                lastFailureMessage = "Khóa màn hình thất bại: \(reason)"
                lastMessage = "Không có người ngồi tại bàn nhưng khóa màn hình thất bại: \(reason)"
                state = .monitoring
                scheduleNextCheck()
                emitSnapshot()
            }

        case .permissionDenied:
            lastFailureMessage = nil
            enterPermissionRequired(message: "Quyền Camera bị từ chối. Không khóa màn hình.")

        case .error(let reason):
            lastFailureMessage = "Lỗi camera: \(reason)"
            lastMessage = "Lỗi camera (không khóa máy): \(reason)"
            state = .monitoring
            scheduleNextCheck()
            emitSnapshot()
        }
    }

    private func normalizedIdleSeconds() -> TimeInterval {
        let raw = inputIdleProvider.secondsSinceLastUserInput()
        guard raw.isFinite, raw >= 0 else { return 0 }
        return raw
    }

    private func handleSessionDidLock() {
        if state == .pausedScreenLocked {
            if sessionObserver.isScreenLocked {
                hasUnconfirmedLockAttempt = false
                pendingTimer?.cancel()
                pendingTimer = nil
            }
            return
        }
        guard state == .monitoring || state == .checking else {
            return
        }
        transitionToScreenLocked(message: "Màn hình đã khóa / sleep — tạm dừng camera.")
    }

    private func handleSessionDidUnlock() {
        if state == .pausedOutsideSchedule {
            reevaluateSchedule()
            return
        }

        guard state == .pausedScreenLocked else {
            return
        }
        guard !sessionObserver.isScreenLocked else {
            return
        }
        if hasUnconfirmedLockAttempt {
            recoverFromUnconfirmedLock()
            return
        }
        guard checker.currentPermissionStatus() == .authorized else {
            enterPermissionRequired(message: "Chưa có quyền Camera sau khi mở khóa.")
            return
        }

        let unlockNow = clock.now()
        if !activeSchedule.contains(unlockNow, calendar: calendar) {
            enterPausedOutsideSchedule(at: unlockNow)
            return
        }

        stateGeneration &+= 1
        state = .monitoring
        lastMessage = "Đã mở khóa màn hình — tiếp tục chu kỳ \(Int(checkIntervalSeconds)) giây."
        activityManager.beginMonitoringActivity()
        scheduleNextCheck()
        emitSnapshot()
    }

    private func reevaluateSchedule() {
        switch state {
        case .pausedOutsideSchedule:
            let now = clock.now()
            if activeSchedule.contains(now, calendar: calendar) {
                enterActiveOrLockedState()
            } else {
                enterPausedOutsideSchedule(at: now)
            }
        case .monitoring:
            let now = clock.now()
            if !activeSchedule.contains(now, calendar: calendar) {
                enterPausedOutsideSchedule(at: now)
            } else {
                scheduleNextCheck()
                emitSnapshot()
            }
        case .checking:
            let now = clock.now()
            if !activeSchedule.contains(now, calendar: calendar) {
                enterPausedOutsideSchedule(at: now)
            } else {
                scheduleClosingBoundaryTimerDuringCheck(generation: stateGeneration, now: now)
            }
        case .pausedByUser, .pausedScreenLocked, .permissionRequired, .idle:
            return
        }
    }

    private func transitionToScreenLocked(message: String, verifyLock: Bool = false) {
        stateGeneration &+= 1
        cancelScheduledAndActiveWork()
        activityManager.endMonitoringActivity()
        state = .pausedScreenLocked
        hasUnconfirmedLockAttempt = verifyLock
        nextCheckDate = nil
        lastMessage = message

        if verifyLock {
            let generation = stateGeneration
            pendingTimer = timerScheduler.schedule(after: Self.postLockVerificationDelaySeconds) { [weak self] in
                guard let self else { return }
                guard self.state == .pausedScreenLocked, self.stateGeneration == generation else { return }
                guard !self.sessionObserver.isScreenLocked else {
                    self.hasUnconfirmedLockAttempt = false
                    return
                }
                self.recoverFromUnconfirmedLock()
            }
        }

        emitSnapshot()
    }

    private func recoverFromUnconfirmedLock() {
        if hasUnconfirmedLockAttempt {
            hasUnconfirmedLockAttempt = false
            autoLockCount = max(0, autoLockCount - 1)
        }
        cancelScheduledAndActiveWork()

        guard checker.currentPermissionStatus() == .authorized else {
            enterPermissionRequired(message: "Chưa có quyền Camera.")
            return
        }
        let recoverNow = clock.now()
        if !activeSchedule.contains(recoverNow, calendar: calendar) {
            enterPausedOutsideSchedule(at: recoverNow)
            return
        }

        stateGeneration &+= 1
        state = .monitoring
        lastFailureMessage = "Lệnh khóa màn hình chưa có hiệu lực — tiếp tục theo dõi."
        lastMessage = "Lệnh khóa màn hình chưa có hiệu lực — tiếp tục theo dõi."
        activityManager.beginMonitoringActivity()
        scheduleNextCheck()
        emitSnapshot()
    }

    private func cancelScheduledAndActiveWork() {
        pendingTimer?.cancel()
        pendingTimer = nil
        activeCheckTask?.cancel()
        activeCheckTask = nil
    }

    private func emitSnapshot() {
        onSnapshotChange?(snapshot)
    }
}

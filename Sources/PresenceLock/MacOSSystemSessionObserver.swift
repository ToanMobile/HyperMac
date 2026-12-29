import AppKit
import CoreGraphics
import Foundation

@MainActor
public final class MacOSSystemSessionObserver: SystemSessionObserving {
    public var onSessionDidLock: (@MainActor () -> Void)?
    public var onSessionDidUnlock: (@MainActor () -> Void)?
    public var onSystemWakeOrClockChange: (@MainActor () -> Void)?

    private var distributedTokens: [NSObjectProtocol] = []
    private var workspaceTokens: [NSObjectProtocol] = []
    private var defaultCenterTokens: [NSObjectProtocol] = []
    private var unlockProbeWorkItem: DispatchWorkItem?
    private var remainingUnlockProbeRetries: Int = 0
    private let unlockProbeInterval: TimeInterval
    private let sessionDictionaryProvider: () -> [String: Any]?

    public init(
        unlockProbeInterval: TimeInterval = 0.25,
        sessionDictionaryProvider: (() -> [String: Any]?)? = nil
    ) {
        self.unlockProbeInterval = max(0.01, unlockProbeInterval)
        self.sessionDictionaryProvider = sessionDictionaryProvider ?? {
            CGSessionCopyCurrentDictionary() as? [String: Any]
        }
    }

    public var isScreenLocked: Bool {
        Self.isSessionInactive(dictionary: sessionDictionaryProvider())
    }

    nonisolated public static func isSessionInactive(dictionary: [String: Any]?) -> Bool {
        guard let dictionary else { return false }

        if let locked = boolValue(dictionary["CGSSessionScreenIsLocked"]), locked {
            return true
        }

        if let onConsole = boolValue(dictionary[kCGSessionOnConsoleKey as String]), !onConsole {
            return true
        }

        return false
    }

    public func startObserving() {
        guard distributedTokens.isEmpty && workspaceTokens.isEmpty && defaultCenterTokens.isEmpty else { return }

        let distributed = DistributedNotificationCenter.default()
        distributedTokens.append(
            distributed.addObserver(
                forName: Notification.Name("com.apple.screenIsLocked"),
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.cancelUnlockProbe()
                    self?.onSessionDidLock?()
                }
            }
        )
        distributedTokens.append(
            distributed.addObserver(
                forName: Notification.Name("com.apple.screenIsUnlocked"),
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.handleUnlockNotificationWithRetry(maxRetries: 12)
                }
            }
        )

        let workspace = NSWorkspace.shared.notificationCenter
        let lockNames: [Notification.Name] = [
            NSWorkspace.willSleepNotification,
            NSWorkspace.sessionDidResignActiveNotification,
        ]
        for name in lockNames {
            workspaceTokens.append(
                workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor in
                        self?.cancelUnlockProbe()
                        self?.onSessionDidLock?()
                    }
                }
            )
        }

        let wakeNames: [Notification.Name] = [
            NSWorkspace.screensDidWakeNotification,
            NSWorkspace.didWakeNotification,
            NSWorkspace.sessionDidBecomeActiveNotification,
        ]
        for name in wakeNames {
            workspaceTokens.append(
                workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor in
                        self?.handleUnlockNotificationWithRetry(maxRetries: 12)
                        self?.onSystemWakeOrClockChange?()
                    }
                }
            )
        }

        let defaultCenter = NotificationCenter.default
        let clockNames: [Notification.Name] = [
            .NSSystemClockDidChange,
            .NSSystemTimeZoneDidChange,
            .NSCalendarDayChanged,
        ]
        for name in clockNames {
            defaultCenterTokens.append(
                defaultCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor in
                        self?.onSystemWakeOrClockChange?()
                    }
                }
            )
        }
    }

    public func stopObserving() {
        cancelUnlockProbe()

        let distributed = DistributedNotificationCenter.default()
        for token in distributedTokens {
            distributed.removeObserver(token)
        }
        distributedTokens.removeAll()

        let workspace = NSWorkspace.shared.notificationCenter
        for token in workspaceTokens {
            workspace.removeObserver(token)
        }
        workspaceTokens.removeAll()

        let defaultCenter = NotificationCenter.default
        for token in defaultCenterTokens {
            defaultCenter.removeObserver(token)
        }
        defaultCenterTokens.removeAll()
    }

    internal func handlePotentialUnlock() {
        guard !isScreenLocked else { return }
        cancelUnlockProbe()
        onSessionDidUnlock?()
    }

    internal func handleUnlockNotificationWithRetry(maxRetries: Int) {
        if !isScreenLocked {
            cancelUnlockProbe()
            onSessionDidUnlock?()
            return
        }
        scheduleUnlockProbe(remainingRetries: maxRetries)
    }

    private func scheduleUnlockProbe(remainingRetries: Int) {
        let effectiveRetries = max(remainingUnlockProbeRetries, remainingRetries)
        cancelUnlockProbe()
        guard effectiveRetries > 0 else { return }

        remainingUnlockProbeRetries = effectiveRetries
        // Fast retries first (at `unlockProbeInterval`), then bounded slower backoff for delayed
        // WindowServer session dictionary updates so monitoring does not stay stuck paused.
        let delay: TimeInterval
        if effectiveRetries > 4 {
            delay = unlockProbeInterval
        } else {
            delay = unlockProbeInterval * Double(1 << (4 - effectiveRetries))
        }
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.unlockProbeWorkItem = nil
            if !self.isScreenLocked {
                self.remainingUnlockProbeRetries = 0
                self.onSessionDidUnlock?()
            } else if effectiveRetries > 1 {
                self.remainingUnlockProbeRetries = 0
                self.scheduleUnlockProbe(remainingRetries: effectiveRetries - 1)
            } else {
                self.remainingUnlockProbeRetries = 0
                self.scheduleUnlockProbe(remainingRetries: 1)
            }
        }
        unlockProbeWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + (effectiveRetries == 1 ? 5.0 : delay), execute: workItem)
    }

    private func cancelUnlockProbe() {
        unlockProbeWorkItem?.cancel()
        unlockProbeWorkItem = nil
        remainingUnlockProbeRetries = 0
    }

    nonisolated private static func boolValue(_ raw: Any?) -> Bool? {
        if let bool = raw as? Bool {
            return bool
        }
        if let number = raw as? NSNumber {
            return number.boolValue
        }
        return nil
    }
}

@MainActor
public final class MacOSTimerScheduler: TimerScheduling {
    public init() {}

    public func schedule(after seconds: TimeInterval, action: @escaping @MainActor () -> Void) -> CancellableToken {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        let clampedSeconds = seconds.isFinite ? min(86_400 * 14, max(0, seconds)) : 0
        let delayNs = Int64(clampedSeconds * 1_000_000_000)
        timer.schedule(deadline: .now() + .nanoseconds(Int(delayNs)), leeway: .milliseconds(0))
        let token = DispatchTimerToken(timer: timer)
        timer.setEventHandler {
            guard !token.isCancelled else { return }
            token.cancel()
            action()
        }
        timer.resume()
        return token
    }
}

@MainActor
private final class DispatchTimerToken: CancellableToken {
    private var timer: DispatchSourceTimer?
    private(set) var isCancelled = false

    init(timer: DispatchSourceTimer) {
        self.timer = timer
    }

    func cancel() {
        guard !isCancelled else { return }
        isCancelled = true
        timer?.cancel()
        timer = nil
    }
}

@MainActor
public final class MacOSAppActivityManager: AppActivityManaging {
    private var activityToken: NSObjectProtocol?

    public init() {}

    public func beginMonitoringActivity() {
        guard activityToken == nil else { return }
        activityToken = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep,
            reason: "PresenceLock periodic camera presence check"
        )
    }

    public func endMonitoringActivity() {
        guard let token = activityToken else { return }
        ProcessInfo.processInfo.endActivity(token)
        activityToken = nil
    }
}

public struct MacOSUserInputIdleProvider: UserInputIdleProviding {
    private static let fallbackEventTypes: [CGEventType] = [
        .keyDown,
        .keyUp,
        .flagsChanged,
        .mouseMoved,
        .leftMouseDown,
        .leftMouseUp,
        .leftMouseDragged,
        .rightMouseDown,
        .rightMouseUp,
        .rightMouseDragged,
        .otherMouseDown,
        .otherMouseUp,
        .otherMouseDragged,
        .scrollWheel,
    ]

    public init() {}

    public func secondsSinceLastUserInput() -> TimeInterval {
        if let anyInputType = CGEventType(rawValue: UInt32.max) {
            let seconds = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInputType)
            return Self.normalizeIdleSeconds(seconds)
        }

        let minimum = Self.fallbackEventTypes
            .map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }
            .filter { $0.isFinite && $0 >= 0 }
            .min() ?? 0
        return Self.normalizeIdleSeconds(minimum)
    }

    public static func normalizeIdleSeconds(_ seconds: TimeInterval) -> TimeInterval {
        guard seconds.isFinite, seconds >= 0 else { return 0 }
        return seconds
    }
}

public struct UserDefaultsCheckIntervalStore: CheckIntervalStoring {
    public static let defaultKey = "PresenceLock.checkIntervalSeconds"

    public let suiteName: String?
    public let key: String

    public init(
        suiteName: String? = nil,
        key: String = UserDefaultsCheckIntervalStore.defaultKey
    ) {
        self.suiteName = suiteName
        self.key = key
    }

    public func loadCheckIntervalSeconds() -> TimeInterval? {
        guard let defaults = resolveDefaults(),
              let raw = defaults.object(forKey: key) else {
            return nil
        }

        if CFGetTypeID(raw as AnyObject) == CFBooleanGetTypeID() {
            return nil
        }

        guard let number = raw as? NSNumber else {
            return nil
        }

        let value = number.doubleValue
        guard value.isFinite, value >= PresenceMonitor.minCheckIntervalSeconds else {
            return nil
        }
        return value
    }

    public func saveCheckIntervalSeconds(_ seconds: TimeInterval) {
        guard seconds.isFinite,
              seconds >= PresenceMonitor.minCheckIntervalSeconds,
              let defaults = resolveDefaults() else {
            return
        }
        defaults.set(PresenceMonitor.clampCheckInterval(seconds), forKey: key)
    }

    private func resolveDefaults() -> UserDefaults? {
        guard let suiteName else {
            return .standard
        }
        guard !suiteName.isEmpty else {
            return nil
        }
        return UserDefaults(suiteName: suiteName)
    }
}

public struct UserDefaultsActiveScheduleStore: ActiveScheduleStoring {
    public static let defaultKeyPrefix = "PresenceLock.activeSchedule"

    public let suiteName: String?
    public let keyPrefix: String

    private var enabledKey: String { "\(keyPrefix).enabled" }
    private var startMinutesKey: String { "\(keyPrefix).startMinutes" }
    private var endMinutesKey: String { "\(keyPrefix).endMinutes" }
    private var weekdaysMaskKey: String { "\(keyPrefix).weekdaysMask" }

    public init(
        suiteName: String? = nil,
        keyPrefix: String = UserDefaultsActiveScheduleStore.defaultKeyPrefix
    ) {
        self.suiteName = suiteName
        self.keyPrefix = keyPrefix
    }

    public func loadActiveSchedule() -> ActiveSchedule? {
        guard let defaults = resolveDefaults(),
              let rawEnabled = defaults.object(forKey: enabledKey),
              let rawStart = defaults.object(forKey: startMinutesKey),
              let rawEnd = defaults.object(forKey: endMinutesKey) else {
            return nil
        }

        guard CFGetTypeID(rawEnabled as AnyObject) == CFBooleanGetTypeID(),
              let enabledNumber = rawEnabled as? NSNumber,
              let startMinutes = parseBoundedInt(rawStart, in: 0..<1440),
              let endMinutes = parseBoundedInt(rawEnd, in: 0..<1440),
              let start = TimeOfDay(minutesFromMidnight: startMinutes),
              let end = TimeOfDay(minutesFromMidnight: endMinutes) else {
            return nil
        }

        let activeWeekdays: Set<Weekday>
        if let rawWeekdaysMask = defaults.object(forKey: weekdaysMaskKey) {
            guard let mask = parseBoundedInt(rawWeekdaysMask, in: 0..<128),
                  let parsedWeekdays = Weekday.set(fromBitmask: mask) else {
                return nil
            }
            activeWeekdays = parsedWeekdays
        } else {
            // Backward compatibility for schedules saved before weekday support.
            activeWeekdays = Weekday.mondayToFriday
        }

        return ActiveSchedule(
            isEnabled: enabledNumber.boolValue,
            start: start,
            end: end,
            activeWeekdays: activeWeekdays
        )
    }

    public func saveActiveSchedule(_ schedule: ActiveSchedule) {
        guard let defaults = resolveDefaults() else { return }
        defaults.set(schedule.isEnabled, forKey: enabledKey)
        defaults.set(schedule.start.minutesFromMidnight, forKey: startMinutesKey)
        defaults.set(schedule.end.minutesFromMidnight, forKey: endMinutesKey)
        defaults.set(Weekday.bitmask(for: schedule.activeWeekdays), forKey: weekdaysMaskKey)
    }

    private func parseBoundedInt(_ raw: Any, in range: Range<Int>) -> Int? {
        if CFGetTypeID(raw as AnyObject) == CFBooleanGetTypeID() {
            return nil
        }
        guard let number = raw as? NSNumber else {
            return nil
        }
        let value = number.doubleValue
        guard value.isFinite,
              value == value.rounded(),
              value >= Double(range.lowerBound),
              value < Double(range.upperBound) else {
            return nil
        }
        return Int(value)
    }

    private func resolveDefaults() -> UserDefaults? {
        guard let suiteName else {
            return .standard
        }
        guard !suiteName.isEmpty else {
            return nil
        }
        return UserDefaults(suiteName: suiteName)
    }
}

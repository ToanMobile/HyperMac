import Foundation

public enum PresenceCheckOutcome: Equatable, Sendable {
    case present(faceCount: Int, humanCount: Int)
    case absent
    case permissionDenied
    case error(String)
}

public enum MonitorState: Equatable, Sendable {
    case idle
    case monitoring
    case checking
    case pausedByUser
    case pausedOutsideSchedule
    case pausedScreenLocked
    case permissionRequired
}

public enum CameraPermissionStatus: Equatable, Sendable {
    case authorized
    case notDetermined
    case denied
    case restricted
}

public enum ScreenLockResult: Equatable, Sendable {
    case locked
    case failed(String)
}

public struct MonitorSnapshot: Equatable, Sendable {
    public let state: MonitorState
    public let checkIntervalSeconds: TimeInterval
    public let activeSchedule: ActiveSchedule
    public let nextCheckDate: Date?
    public let lastOutcome: PresenceCheckOutcome?
    public let lastCheckDate: Date?
    public let autoLockCount: Int
    public let lastMessage: String?
    public let lastFailureMessage: String?
    public let isDryRun: Bool

    public init(
        state: MonitorState,
        checkIntervalSeconds: TimeInterval,
        activeSchedule: ActiveSchedule = .defaultOfficeHours,
        nextCheckDate: Date?,
        lastOutcome: PresenceCheckOutcome?,
        lastCheckDate: Date?,
        autoLockCount: Int,
        lastMessage: String?,
        lastFailureMessage: String? = nil,
        isDryRun: Bool
    ) {
        self.state = state
        self.checkIntervalSeconds = checkIntervalSeconds
        self.activeSchedule = activeSchedule
        self.nextCheckDate = nextCheckDate
        self.lastOutcome = lastOutcome
        self.lastCheckDate = lastCheckDate
        self.autoLockCount = autoLockCount
        self.lastMessage = lastMessage
        self.lastFailureMessage = lastFailureMessage
        self.isDryRun = isDryRun
    }
}

public protocol PresenceChecking: Sendable {
    func currentPermissionStatus() -> CameraPermissionStatus
    func requestPermission() async -> Bool
    func checkPresence() async -> PresenceCheckOutcome
}

public protocol ScreenLocking: Sendable {
    var isDryRun: Bool { get }
    func lockScreen() -> ScreenLockResult
}

@MainActor
public protocol SystemSessionObserving: AnyObject {
    var isScreenLocked: Bool { get }
    var onSessionDidLock: (@MainActor () -> Void)? { get set }
    var onSessionDidUnlock: (@MainActor () -> Void)? { get set }
    var onSystemWakeOrClockChange: (@MainActor () -> Void)? { get set }
    func startObserving()
    func stopObserving()
}

@MainActor
public protocol CancellableToken: AnyObject {
    func cancel()
}

@MainActor
public protocol TimerScheduling: AnyObject {
    func schedule(after seconds: TimeInterval, action: @escaping @MainActor () -> Void) -> CancellableToken
}

public protocol ClockProviding: Sendable {
    func now() -> Date
}

public protocol UserInputIdleProviding: Sendable {
    func secondsSinceLastUserInput() -> TimeInterval
}

public protocol CheckIntervalStoring: Sendable {
    func loadCheckIntervalSeconds() -> TimeInterval?
    func saveCheckIntervalSeconds(_ seconds: TimeInterval)
}

public protocol ActiveScheduleStoring: Sendable {
    func loadActiveSchedule() -> ActiveSchedule?
    func saveActiveSchedule(_ schedule: ActiveSchedule)
}

@MainActor
public protocol AppActivityManaging: AnyObject {
    func beginMonitoringActivity()
    func endMonitoringActivity()
}

public struct SystemClock: ClockProviding {
    public init() {}
    public func now() -> Date { Date() }
}

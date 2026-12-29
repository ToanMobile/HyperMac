import Foundation

public enum Weekday: Int, CaseIterable, Hashable, Sendable {
    case sunday = 1
    case monday = 2
    case tuesday = 3
    case wednesday = 4
    case thursday = 5
    case friday = 6
    case saturday = 7

    public static let mondayToFriday: Set<Weekday> = [.monday, .tuesday, .wednesday, .thursday, .friday]
    public static let weekend: Set<Weekday> = [.saturday, .sunday]
    public static let allDays: Set<Weekday> = Set(Weekday.allCases)
    public static let displayOrder: [Weekday] = [
        .monday, .tuesday, .wednesday, .thursday, .friday, .saturday, .sunday,
    ]

    public var shortLabel: String {
        switch self {
        case .monday: return "T2"
        case .tuesday: return "T3"
        case .wednesday: return "T4"
        case .thursday: return "T5"
        case .friday: return "T6"
        case .saturday: return "T7"
        case .sunday: return "CN"
        }
    }

    public static func bitmask(for weekdays: Set<Weekday>) -> Int {
        weekdays.reduce(0) { partial, day in
            partial | (1 << (day.rawValue - 1))
        }
    }

    public static func set(fromBitmask bitmask: Int) -> Set<Weekday>? {
        guard (0...127).contains(bitmask) else {
            return nil
        }
        var result: Set<Weekday> = []
        for day in Weekday.allCases where (bitmask & (1 << (day.rawValue - 1))) != 0 {
            result.insert(day)
        }
        return result
    }
}

public struct TimeOfDay: Equatable, Hashable, Comparable, Sendable {
    public let hour: Int
    public let minute: Int

    public var minutesFromMidnight: Int {
        hour * 60 + minute
    }

    public var formatted: String {
        String(format: "%02d:%02d", hour, minute)
    }

    public init?(hour: Int, minute: Int) {
        guard (0...23).contains(hour), (0...59).contains(minute) else {
            return nil
        }
        self.hour = hour
        self.minute = minute
    }

    public init?(minutesFromMidnight: Int) {
        guard (0..<1440).contains(minutesFromMidnight) else {
            return nil
        }
        self.hour = minutesFromMidnight / 60
        self.minute = minutesFromMidnight % 60
    }

    public static func < (lhs: TimeOfDay, rhs: TimeOfDay) -> Bool {
        lhs.minutesFromMidnight < rhs.minutesFromMidnight
    }

    /// Parses "HH:mm", "H:mm", "Hh", "HHh", "Hhmm", or "HHhmm" (case-insensitive `h`).
    public static func parse(_ raw: String) -> TimeOfDay? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }

        if let colonIndex = trimmed.firstIndex(of: ":") {
            let hourPart = trimmed[..<colonIndex]
            let minutePart = trimmed[trimmed.index(after: colonIndex)...]
            guard (1...2).contains(hourPart.count),
                  minutePart.count == 2,
                  isASCIIDigits(hourPart),
                  isASCIIDigits(minutePart),
                  let hour = Int(hourPart),
                  let minute = Int(minutePart) else {
                return nil
            }
            return TimeOfDay(hour: hour, minute: minute)
        }

        if let hIndex = trimmed.firstIndex(of: "h") {
            let hourPart = trimmed[..<hIndex]
            let minutePart = trimmed[trimmed.index(after: hIndex)...]
            guard (1...2).contains(hourPart.count),
                  isASCIIDigits(hourPart),
                  let hour = Int(hourPart) else {
                return nil
            }
            if minutePart.isEmpty {
                return TimeOfDay(hour: hour, minute: 0)
            }
            guard minutePart.count == 2,
                  isASCIIDigits(minutePart),
                  let minute = Int(minutePart) else {
                return nil
            }
            return TimeOfDay(hour: hour, minute: minute)
        }

        return nil
    }

    private static func isASCIIDigits(_ slice: Substring) -> Bool {
        !slice.isEmpty && slice.allSatisfy { $0.isASCII && $0.isNumber }
    }
}

public struct ActiveSchedule: Equatable, Sendable {
    public static let defaultOfficeHours = ActiveSchedule(
        isEnabled: true,
        start: TimeOfDay(hour: 9, minute: 0)!,
        end: TimeOfDay(hour: 17, minute: 30)!,
        activeWeekdays: Weekday.mondayToFriday
    )

    public static let alwaysActive = ActiveSchedule(
        isEnabled: false,
        start: TimeOfDay(hour: 9, minute: 0)!,
        end: TimeOfDay(hour: 17, minute: 30)!,
        activeWeekdays: Weekday.mondayToFriday
    )

    public let isEnabled: Bool
    public let start: TimeOfDay
    public let end: TimeOfDay
    public let activeWeekdays: Set<Weekday>

    public init(
        isEnabled: Bool,
        start: TimeOfDay,
        end: TimeOfDay,
        activeWeekdays: Set<Weekday> = Weekday.mondayToFriday
    ) {
        self.isEnabled = isEnabled
        self.start = start
        self.end = end
        self.activeWeekdays = activeWeekdays
    }

    public var displaySummary: String {
        guard isEnabled else {
            return "Cả ngày (24/7)"
        }
        guard !activeWeekdays.isEmpty else {
            return "Chưa chọn ngày"
        }

        let dayLabel: String
        if activeWeekdays == Weekday.mondayToFriday {
            dayLabel = "T2–T6"
        } else if activeWeekdays == Weekday.weekend {
            dayLabel = "T7–CN"
        } else if activeWeekdays == Weekday.allDays {
            dayLabel = "Hàng ngày"
        } else {
            dayLabel = Weekday.displayOrder
                .filter { activeWeekdays.contains($0) }
                .map(\.shortLabel)
                .joined(separator: ", ")
        }

        let timeLabel = (start == end) ? "cả ngày" : "\(start.formatted)–\(end.formatted)"
        return "\(dayLabel), \(timeLabel)"
    }

    public func contains(_ date: Date, calendar: Calendar = .autoupdatingCurrent) -> Bool {
        guard isEnabled else {
            return true
        }
        guard !activeWeekdays.isEmpty else {
            return false
        }
        guard let todayWeekday = Weekday(rawValue: calendar.component(.weekday, from: date)) else {
            return false
        }
        if start == end {
            return activeWeekdays.contains(todayWeekday)
        }

        let components = calendar.dateComponents([.hour, .minute], from: date)
        guard let hour = components.hour, let minute = components.minute else {
            return false
        }
        let currentMinutes = hour * 60 + minute

        if start < end {
            return activeWeekdays.contains(todayWeekday)
                && currentMinutes >= start.minutesFromMidnight
                && currentMinutes < end.minutesFromMidnight
        }

        if currentMinutes >= start.minutesFromMidnight {
            return activeWeekdays.contains(todayWeekday)
        }
        if currentMinutes < end.minutesFromMidnight {
            let todayStart = calendar.startOfDay(for: date)
            guard let rawYesterday = calendar.date(byAdding: .day, value: -1, to: todayStart) else {
                return false
            }
            let yesterdayStart = calendar.startOfDay(for: rawYesterday)
            guard let yesterdayWeekday = Weekday(rawValue: calendar.component(.weekday, from: yesterdayStart)) else {
                return false
            }
            return activeWeekdays.contains(yesterdayWeekday)
        }
        return false
    }

    public func nextTransitionDate(after date: Date, calendar: Calendar = .autoupdatingCurrent) -> Date? {
        guard isEnabled, !activeWeekdays.isEmpty else {
            return nil
        }
        if start == end && activeWeekdays == Weekday.allDays {
            return nil
        }

        let currentlyContained = contains(date, calendar: calendar)
        let todayStart = calendar.startOfDay(for: date)

        func dayStart(offset: Int) -> Date? {
            if offset == 0 {
                return todayStart
            }
            guard let shifted = calendar.date(byAdding: .day, value: offset, to: todayStart) else {
                return nil
            }
            return calendar.startOfDay(for: shifted)
        }

        func timeDate(onDay targetDay: Date, target: TimeOfDay) -> Date? {
            let dayAnchor = targetDay.addingTimeInterval(-1)
            let components = DateComponents(hour: target.hour, minute: target.minute, second: 0)
            var candidates: [Date] = []

            for policy in [Calendar.RepeatedTimePolicy.first, Calendar.RepeatedTimePolicy.last] {
                if let candidate = calendar.nextDate(
                    after: dayAnchor,
                    matching: components,
                    matchingPolicy: .nextTime,
                    repeatedTimePolicy: policy,
                    direction: .forward
                ) {
                    candidates.append(candidate)
                }
            }

            // Foundation's `.last` can miss non-1-hour DST rollbacks (e.g., 30-minute
            // fall-back in Australia/Lord_Howe). Derive the second occurrence directly
            // from the timezone's actual offset delta on `targetDay`.
            if let firstCandidate = candidates.first,
               let dst = calendar.timeZone.nextDaylightSavingTimeTransition(after: dayAnchor),
               calendar.isDate(dst, inSameDayAs: targetDay) {
                let beforeOffset = calendar.timeZone.secondsFromGMT(for: dst.addingTimeInterval(-1))
                let afterOffset = calendar.timeZone.secondsFromGMT(for: dst)
                let fallbackShift = TimeInterval(beforeOffset - afterOffset)
                if fallbackShift > 0 {
                    let shifted = firstCandidate.addingTimeInterval(fallbackShift)
                    let shiftedComps = calendar.dateComponents([.hour, .minute, .second], from: shifted)
                    if shiftedComps.hour == target.hour,
                       shiftedComps.minute == target.minute,
                       shiftedComps.second == 0 {
                        candidates.append(shifted)
                    }
                }
            }

            return candidates
                .filter { $0 > date && calendar.isDate($0, inSameDayAs: targetDay) }
                .min()
        }

        var wallClockCandidate: Date?

        if start == end {
            for offset in 1...7 {
                guard let day = dayStart(offset: offset), day > date else { continue }
                if contains(day, calendar: calendar) != currentlyContained {
                    wallClockCandidate = day
                    break
                }
            }
        } else if currentlyContained {
            if start < end {
                if let endCandidate = timeDate(onDay: todayStart, target: end),
                   !contains(endCandidate, calendar: calendar) {
                    wallClockCandidate = endCandidate
                } else if let nextDay = dayStart(offset: 1),
                          nextDay > date,
                          !contains(nextDay, calendar: calendar) {
                    wallClockCandidate = nextDay
                }
            } else {
                for offset in 0...14 {
                    guard let targetDay = dayStart(offset: offset) else { continue }
                    if offset >= 1, targetDay > date, !contains(targetDay, calendar: calendar) {
                        wallClockCandidate = targetDay
                        break
                    }
                    if let endCandidate = timeDate(onDay: targetDay, target: end),
                       !contains(endCandidate, calendar: calendar) {
                        wallClockCandidate = endCandidate
                        break
                    }
                }
            }
        } else {
            for offset in 0...14 {
                guard let targetDay = dayStart(offset: offset) else { continue }
                guard let weekday = Weekday(rawValue: calendar.component(.weekday, from: targetDay)),
                      activeWeekdays.contains(weekday) else {
                    continue
                }
                if let startCandidate = timeDate(onDay: targetDay, target: start),
                   contains(startCandidate, calendar: calendar) {
                    wallClockCandidate = startCandidate
                    break
                }
            }
        }

        if let dstTransition = calendar.timeZone.nextDaylightSavingTimeTransition(after: date),
           dstTransition > date,
           contains(dstTransition, calendar: calendar) != currentlyContained {
            if let existing = wallClockCandidate {
                wallClockCandidate = min(existing, dstTransition)
            } else {
                wallClockCandidate = dstTransition
            }
        }

        return wallClockCandidate
    }
}

import Foundation

// MARK: - Routine schedules
//
// The installed host parses a schedule string (`cron/jobs.py parse_schedule`):
// "every 30m" (recurring interval), five-field cron, or an ISO timestamp
// (one-shot). The app composes only those forms, pins an explicit IANA zone on
// the job, and previews the next runs locally. The preview is an estimate; the
// host's stored `next_run_at` is authoritative once the routine is saved.

/// A wall-clock date and time with no zone attached.
struct RoutineWallClock: Equatable {
    var year: Int
    var month: Int
    var day: Int
    var hour: Int
    var minute: Int

    init(year: Int, month: Int, day: Int, hour: Int, minute: Int) {
        self.year = year
        self.month = month
        self.day = day
        self.hour = hour
        self.minute = minute
    }

    init(_ date: Date, in timeZone: TimeZone) {
        let parts = RoutineWallClock.calendar(timeZone).dateComponents([.year, .month, .day, .hour, .minute], from: date)
        self.init(year: parts.year ?? 1970, month: parts.month ?? 1, day: parts.day ?? 1,
                  hour: parts.hour ?? 0, minute: parts.minute ?? 0)
    }

    static func calendar(_ timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        calendar.locale = Locale(identifier: "en_US_POSIX")
        return calendar
    }

    /// The wall time read as if it were UTC; used only to probe zone offsets.
    fileprivate var naiveUTC: Date? {
        let utc = RoutineWallClock.calendar(TimeZone(secondsFromGMT: 0)!)
        let parts = DateComponents(year: year, month: month, day: day, hour: hour, minute: minute)
        guard let date = utc.date(from: parts),
              utc.dateComponents([.year, .month, .day, .hour, .minute], from: date) == parts else { return nil }
        return date
    }

    /// Cron weekday: 0 = Sunday ... 6 = Saturday.
    var cronWeekday: Int? {
        guard let naiveUTC else { return nil }
        return RoutineWallClock.calendar(TimeZone(secondsFromGMT: 0)!).component(.weekday, from: naiveUTC) - 1
    }
}

/// How a wall-clock time maps onto real instants in one zone.
enum RoutineWallClockResolution: Equatable {
    case exact(Date)
    /// Fall-back fold: the wall time occurs twice. `first` is the earlier instant.
    case ambiguous(first: Date, second: Date)
    /// Spring-forward gap: the wall time never happens.
    case nonexistent
    case invalid

    var firstInstant: Date? {
        switch self {
        case .exact(let date): return date
        case .ambiguous(let first, _): return first
        case .nonexistent, .invalid: return nil
        }
    }

    static func resolve(_ wall: RoutineWallClock, in timeZone: TimeZone) -> Self {
        guard let naive = wall.naiveUTC else { return .invalid }
        // Every offset in force within a day of the wall time is a candidate.
        var offsets: [Int] = []
        for probe in stride(from: -26.0, through: 26.0, by: 2.0) {
            let offset = timeZone.secondsFromGMT(for: naive.addingTimeInterval(probe * 3600))
            if !offsets.contains(offset) { offsets.append(offset) }
        }
        let instants = Set(offsets.compactMap { offset -> Date? in
            let candidate = naive.addingTimeInterval(TimeInterval(-offset))
            return timeZone.secondsFromGMT(for: candidate) == offset ? candidate : nil
        }).sorted()
        switch instants.count {
        case 0: return .nonexistent
        case 1: return .exact(instants[0])
        default: return .ambiguous(first: instants[0], second: instants[instants.count - 1])
        }
    }
}

/// One five-field cron expression, parsed for validation and preview.
struct RoutineCronExpression: Equatable {
    let minutes: Set<Int>
    let hours: Set<Int>
    let daysOfMonth: Set<Int>
    let months: Set<Int>
    let weekdays: Set<Int>
    let dayOfMonthRestricted: Bool
    let weekdayRestricted: Bool
    let source: String

    private static let monthNames = ["JAN": 1, "FEB": 2, "MAR": 3, "APR": 4, "MAY": 5, "JUN": 6,
                                     "JUL": 7, "AUG": 8, "SEP": 9, "OCT": 10, "NOV": 11, "DEC": 12]
    private static let dayNames = ["SUN": 0, "MON": 1, "TUE": 2, "WED": 3, "THU": 4, "FRI": 5, "SAT": 6]

    static func parse(_ text: String) -> Result<RoutineCronExpression, RoutineScheduleError> {
        let fields = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard fields.count == 5 else { return .failure(.invalidCron("Use five fields: minute, hour, day, month and weekday.")) }
        do {
            let minutes = try field(fields[0], 0...59, names: [:], label: "minute")
            let hours = try field(fields[1], 0...23, names: [:], label: "hour")
            let days = try field(fields[2], 1...31, names: [:], label: "day of month")
            let months = try field(fields[3], 1...12, names: monthNames, label: "month")
            var weekdays = try field(fields[4], 0...7, names: dayNames, label: "weekday")
            if weekdays.remove(7) != nil { weekdays.insert(0) }
            return .success(RoutineCronExpression(
                minutes: minutes, hours: hours, daysOfMonth: days, months: months, weekdays: weekdays,
                dayOfMonthRestricted: fields[2] != "*", weekdayRestricted: fields[4] != "*",
                source: fields.joined(separator: " ")))
        } catch let error as RoutineScheduleError {
            return .failure(error)
        } catch {
            return .failure(.invalidCron("The cron expression could not be read."))
        }
    }

    private static func field(_ text: String, _ range: ClosedRange<Int>, names: [String: Int], label: String) throws -> Set<Int> {
        var values = Set<Int>()
        for part in text.split(separator: ",", omittingEmptySubsequences: false).map(String.init) {
            guard !part.isEmpty else { throw RoutineScheduleError.invalidCron("The \(label) field has an empty item.") }
            let pieces = part.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard pieces.count <= 2 else { throw RoutineScheduleError.invalidCron("The \(label) field has an invalid step.") }
            var step = 1
            if pieces.count == 2 {
                guard let value = Int(pieces[1]), value > 0 else {
                    throw RoutineScheduleError.invalidCron("The \(label) step must be a positive number.")
                }
                step = value
            }
            let base = pieces[0]
            let bounds: ClosedRange<Int>
            if base == "*" {
                bounds = range
            } else if base.contains("-") {
                let ends = base.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
                guard ends.count == 2, let low = value(ends[0], names), let high = value(ends[1], names),
                      range.contains(low), range.contains(high), low <= high else {
                    throw RoutineScheduleError.invalidCron("The \(label) range is outside \(range.lowerBound)-\(range.upperBound).")
                }
                bounds = low...high
            } else {
                guard let single = value(base, names), range.contains(single) else {
                    throw RoutineScheduleError.invalidCron("The \(label) value is outside \(range.lowerBound)-\(range.upperBound).")
                }
                bounds = pieces.count == 2 ? single...range.upperBound : single...single
            }
            values.formUnion(stride(from: bounds.lowerBound, through: bounds.upperBound, by: step))
        }
        return values
    }

    private static func value(_ text: String, _ names: [String: Int]) -> Int? {
        Int(text) ?? names[text.uppercased()]
    }

    func matchesDay(_ wall: RoutineWallClock) -> Bool {
        guard months.contains(wall.month), let weekday = wall.cronWeekday else { return false }
        let dayMatch = daysOfMonth.contains(wall.day)
        let weekdayMatch = weekdays.contains(weekday)
        // Standard cron: when both day fields are restricted either may match.
        switch (dayOfMonthRestricted, weekdayRestricted) {
        case (true, true): return dayMatch || weekdayMatch
        case (true, false): return dayMatch
        case (false, true): return weekdayMatch
        case (false, false): return true
        }
    }
}

enum RoutineScheduleError: Error, Equatable {
    case invalidTimeZone(String)
    case oneShotInPast
    case nonexistentLocalTime
    case intervalOutOfRange
    case invalidTime
    case invalidDayOfMonth
    case invalidCron(String)
    case neverRuns

    var message: String {
        switch self {
        case .invalidTimeZone(let id): return "“\(id)” is not a recognised time zone."
        case .oneShotInPast: return "Choose a time in the future."
        case .nonexistentLocalTime: return "That time does not exist on this date because the clocks move forward. Choose another time."
        case .intervalOutOfRange: return "Choose an interval between 1 minute and 365 days."
        case .invalidTime: return "Choose a valid time of day."
        case .invalidDayOfMonth: return "Choose a day between 1 and 31."
        case .invalidCron(let reason): return reason
        case .neverRuns: return "This schedule never runs in the next year."
        }
    }
}

/// Daylight-saving facts the preview found within its window.
enum RoutineDSTNote: Equatable {
    /// A matching wall time falls in a spring-forward gap on that local date.
    case skippedLocalTime(RoutineWallClock)
    /// A matching wall time occurs twice; the preview shows the first one.
    case repeatedLocalTime(RoutineWallClock)

    var message: String {
        switch self {
        case .skippedLocalTime(let wall):
            return "On \(RoutineScheduleFormatter.dayLabel(wall)) that time does not exist because the clocks move forward. Hermes decides whether that run is skipped or shifted."
        case .repeatedLocalTime(let wall):
            return "On \(RoutineScheduleFormatter.dayLabel(wall)) that time happens twice because the clocks move back. The preview shows the first."
        }
    }
}

/// What the user chose in the editor.
struct RoutineSchedule: Equatable {
    enum Kind: String, CaseIterable, Identifiable {
        case once, interval, daily, weekdays, weekly, monthly, custom
        var id: String { rawValue }
        var title: String {
            switch self {
            case .once: return "One time"
            case .interval: return "Every few minutes or hours"
            case .daily: return "Every day"
            case .weekdays: return "Weekdays"
            case .weekly: return "Every week"
            case .monthly: return "Every month"
            case .custom: return "Custom (cron)"
            }
        }
        var isRecurring: Bool { self != .once }
    }

    var kind: Kind = .daily
    var once = RoutineWallClock(year: 2027, month: 1, day: 1, hour: 9, minute: 0)
    var intervalMinutes = 60
    var hour = 9
    var minute = 0
    /// Cron weekday, 0 = Sunday.
    var weekday = 1
    var dayOfMonth = 1
    var cronExpression = "0 9 * * *"
}

/// A validated schedule ready to send, with a human-readable preview.
struct RoutineScheduleSpec: Equatable {
    let hostSchedule: String
    let summary: String
    let timeZoneID: String
    let nextRuns: [Date]
    let notes: [RoutineDSTNote]
    let isRecurring: Bool
    /// Intervals anchor on the host's save time; the preview is approximate.
    let previewIsApproximate: Bool
}

enum RoutineScheduleFormatter {
    static let maximumIntervalMinutes = 365 * 24 * 60

    static func timeZone(_ identifier: String) -> TimeZone? {
        // Foundation's known list omits some current IANA names such as
        // Asia/Kolkata, so accept any resolvable Area/Location key, but
        // never a bare offset abbreviation.
        guard identifier == "UTC" || TimeZone.knownTimeZoneIdentifiers.contains(identifier)
                || identifier.contains("/") else { return nil }
        return TimeZone(identifier: identifier)
    }

    /// Validates the schedule in the job's pinned zone and builds the host
    /// schedule string plus a next-run preview. Invalid schedules never reach
    /// the host from the editor.
    static func validate(_ schedule: RoutineSchedule, timeZoneID: String, now: Date = Date(),
                         previewCount: Int = 3) -> Result<RoutineScheduleSpec, RoutineScheduleError> {
        guard let zone = timeZone(timeZoneID) else { return .failure(.invalidTimeZone(timeZoneID)) }
        switch schedule.kind {
        case .once:
            let wall = schedule.once
            guard (0...23).contains(wall.hour), (0...59).contains(wall.minute) else { return .failure(.invalidTime) }
            let resolution = RoutineWallClockResolution.resolve(wall, in: zone)
            var notes: [RoutineDSTNote] = []
            let instant: Date
            switch resolution {
            case .invalid: return .failure(.invalidTime)
            case .nonexistent: return .failure(.nonexistentLocalTime)
            case .exact(let date): instant = date
            case .ambiguous(let first, _):
                instant = first
                notes.append(.repeatedLocalTime(wall))
            }
            guard instant > now else { return .failure(.oneShotInPast) }
            return .success(RoutineScheduleSpec(
                hostSchedule: isoTimestamp(instant, in: zone), summary: summary(schedule),
                timeZoneID: timeZoneID, nextRuns: [instant], notes: notes, isRecurring: false,
                previewIsApproximate: false))
        case .interval:
            guard (1...maximumIntervalMinutes).contains(schedule.intervalMinutes) else { return .failure(.intervalOutOfRange) }
            let step = TimeInterval(schedule.intervalMinutes * 60)
            // Intervals add elapsed time, so they are unaffected by offset changes.
            let runs = (1...max(1, previewCount)).map { now.addingTimeInterval(step * Double($0)) }
            return .success(RoutineScheduleSpec(
                hostSchedule: "every \(schedule.intervalMinutes)m", summary: summary(schedule),
                timeZoneID: timeZoneID, nextRuns: runs, notes: [], isRecurring: true, previewIsApproximate: true))
        case .daily, .weekdays, .weekly, .monthly, .custom:
            let expression: String
            switch cronString(schedule) {
            case .success(let value): expression = value
            case .failure(let error): return .failure(error)
            }
            let cron: RoutineCronExpression
            switch RoutineCronExpression.parse(expression) {
            case .success(let value): cron = value
            case .failure(let error): return .failure(error)
            }
            let preview = nextRuns(cron, after: now, in: zone, count: previewCount)
            guard !preview.runs.isEmpty else { return .failure(.neverRuns) }
            return .success(RoutineScheduleSpec(
                hostSchedule: cron.source, summary: summary(schedule), timeZoneID: timeZoneID,
                nextRuns: preview.runs, notes: preview.notes, isRecurring: true, previewIsApproximate: false))
        }
    }

    static func cronString(_ schedule: RoutineSchedule) -> Result<String, RoutineScheduleError> {
        let time = "\(schedule.minute) \(schedule.hour)"
        switch schedule.kind {
        case .daily, .weekdays, .weekly, .monthly:
            guard (0...23).contains(schedule.hour), (0...59).contains(schedule.minute) else { return .failure(.invalidTime) }
        default: break
        }
        switch schedule.kind {
        case .daily: return .success("\(time) * * *")
        case .weekdays: return .success("\(time) * * 1-5")
        case .weekly:
            guard (0...6).contains(schedule.weekday) else { return .failure(.invalidTime) }
            return .success("\(time) * * \(schedule.weekday)")
        case .monthly:
            guard (1...31).contains(schedule.dayOfMonth) else { return .failure(.invalidDayOfMonth) }
            return .success("\(time) \(schedule.dayOfMonth) * *")
        case .custom:
            let text = schedule.cronExpression.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return .failure(.invalidCron("Enter a cron expression.")) }
            return .success(text)
        case .once, .interval:
            return .failure(.invalidCron("This schedule is not a calendar schedule."))
        }
    }

    /// Finds the next matching instants in the zone's wall clock. Gap times
    /// are reported, not invented; fold times use the first occurrence.
    static func nextRuns(_ cron: RoutineCronExpression, after start: Date, in zone: TimeZone,
                         count: Int, horizonDays: Int = 400) -> (runs: [Date], notes: [RoutineDSTNote]) {
        let calendar = RoutineWallClock.calendar(zone)
        let startDay = calendar.startOfDay(for: start)
        var runs: [Date] = []
        var notes: [RoutineDSTNote] = []
        let hours = cron.hours.sorted()
        let minutes = cron.minutes.sorted()
        for offset in 0..<horizonDays {
            guard runs.count < count,
                  let day = calendar.date(byAdding: .day, value: offset, to: startDay) else { break }
            let dayWall = RoutineWallClock(day, in: zone)
            guard cron.matchesDay(dayWall) else { continue }
            for hour in hours {
                for minute in minutes {
                    guard runs.count < count else { break }
                    let wall = RoutineWallClock(year: dayWall.year, month: dayWall.month, day: dayWall.day,
                                                hour: hour, minute: minute)
                    switch RoutineWallClockResolution.resolve(wall, in: zone) {
                    case .exact(let date):
                        if date > start { runs.append(date) }
                    case .ambiguous(let first, _):
                        if first > start {
                            runs.append(first)
                            if !notes.contains(.repeatedLocalTime(wall)) { notes.append(.repeatedLocalTime(wall)) }
                        }
                    case .nonexistent:
                        if let probe = calendar.date(byAdding: .day, value: 1, to: day), probe > start,
                           !notes.contains(.skippedLocalTime(wall)) {
                            notes.append(.skippedLocalTime(wall))
                        }
                    case .invalid:
                        break
                    }
                }
            }
        }
        return (runs, notes)
    }

    // MARK: Human-readable text

    static func clock(hour: Int, minute: Int) -> String {
        let display = hour % 12 == 0 ? 12 : hour % 12
        return "\(display):\(minute < 10 ? "0" : "")\(minute)\(hour < 12 ? "am" : "pm")"
    }

    static let weekdayNames = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
    private static let monthNames = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

    static func dayLabel(_ wall: RoutineWallClock) -> String {
        let weekday = wall.cronWeekday.map { String(weekdayNames[$0].prefix(3)) + " " } ?? ""
        let month = (1...12).contains(wall.month) ? monthNames[wall.month - 1] : "\(wall.month)"
        return "\(weekday)\(wall.day) \(month) \(wall.year)"
    }

    static func intervalLabel(minutes: Int) -> String {
        let (value, unit): (Int, String)
        if minutes % 1440 == 0 { (value, unit) = (minutes / 1440, "day") }
        else if minutes % 60 == 0 { (value, unit) = (minutes / 60, "hour") }
        else { (value, unit) = (minutes, "minute") }
        return value == 1 ? "Every \(unit)" : "Every \(value) \(unit)s"
    }

    static func ordinal(_ day: Int) -> String {
        let suffix: String
        switch (day % 10, day % 100) {
        case (_, 11...13): suffix = "th"
        case (1, _): suffix = "st"
        case (2, _): suffix = "nd"
        case (3, _): suffix = "rd"
        default: suffix = "th"
        }
        return "\(day)\(suffix)"
    }

    static func summary(_ schedule: RoutineSchedule) -> String {
        let at = clock(hour: schedule.hour, minute: schedule.minute)
        switch schedule.kind {
        case .once:
            return "Once on \(dayLabel(schedule.once)) at \(clock(hour: schedule.once.hour, minute: schedule.once.minute))"
        case .interval: return intervalLabel(minutes: schedule.intervalMinutes)
        case .daily: return "Every day at \(at)"
        case .weekdays: return "Weekdays at \(at)"
        case .weekly:
            let name = (0...6).contains(schedule.weekday) ? weekdayNames[schedule.weekday] : "day \(schedule.weekday)"
            return "Every \(name) at \(at)"
        case .monthly:
            let base = "Monthly on the \(ordinal(schedule.dayOfMonth)) at \(at)"
            return schedule.dayOfMonth > 28 ? base + ", skipping shorter months" : base
        case .custom:
            return describeCron(schedule.cronExpression) ?? "Custom schedule (\(schedule.cronExpression.trimmingCharacters(in: .whitespaces)))"
        }
    }

    /// Plain-language text for common cron shapes; nil when it would guess.
    static func describeCron(_ expression: String) -> String? {
        guard case .success(let cron) = RoutineCronExpression.parse(expression) else { return nil }
        let fields = cron.source.split(separator: " ").map(String.init)
        let schedule = RoutineSchedule(cronExpression: cron.source)
        if let matched = recognise(cron.source, base: schedule) { return summary(matched) }
        if fields[0].hasPrefix("*/"), fields[1] == "*", fields[2...4].allSatisfy({ $0 == "*" }),
           let step = Int(fields[0].dropFirst(2)) {
            return intervalLabel(minutes: step)
        }
        return nil
    }

    /// Maps a stored cron expression back onto an editor choice when exact.
    static func recognise(_ expression: String, base: RoutineSchedule = RoutineSchedule()) -> RoutineSchedule? {
        let fields = expression.split(whereSeparator: \.isWhitespace).map(String.init)
        guard fields.count == 5, let minute = Int(fields[0]), let hour = Int(fields[1]),
              (0...59).contains(minute), (0...23).contains(hour), fields[3] == "*" else { return nil }
        var schedule = base
        schedule.hour = hour
        schedule.minute = minute
        switch (fields[2], fields[4]) {
        case ("*", "*"): schedule.kind = .daily
        case ("*", "1-5"): schedule.kind = .weekdays
        case ("*", let day):
            guard let value = Int(day), (0...7).contains(value) else { return nil }
            schedule.kind = .weekly
            schedule.weekday = value % 7
        case (let dom, "*"):
            guard let value = Int(dom), (1...31).contains(value) else { return nil }
            schedule.kind = .monthly
            schedule.dayOfMonth = value
        default: return nil
        }
        return schedule
    }

    /// Prefills the editor from a stored host schedule.
    static func schedule(from record: RoutineRecord, timeZone zone: TimeZone, now: Date = Date()) -> RoutineSchedule {
        var schedule = RoutineSchedule()
        schedule.once = RoutineWallClock(now.addingTimeInterval(3600), in: zone)
        switch record.scheduleKind {
        case "once":
            if let runAt = record.runAt { schedule.kind = .once; schedule.once = RoutineWallClock(runAt, in: zone) }
        case "interval":
            if let minutes = record.intervalMinutes { schedule.kind = .interval; schedule.intervalMinutes = minutes }
        default:
            if let expr = record.cronExpression {
                schedule.cronExpression = expr
                schedule = recognise(expr, base: schedule) ?? { var custom = schedule; custom.kind = .custom; return custom }()
            }
        }
        return schedule
    }

    static func isoTimestamp(_ date: Date, in zone: TimeZone) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = zone
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    static func previewLabel(_ date: Date, in zone: TimeZone) -> String {
        let wall = RoutineWallClock(date, in: zone)
        return "\(dayLabel(wall)) at \(clock(hour: wall.hour, minute: wall.minute))"
    }
}

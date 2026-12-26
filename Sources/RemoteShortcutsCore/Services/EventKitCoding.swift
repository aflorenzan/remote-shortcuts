import CoreGraphics
import CoreLocation
import EventKit
import Foundation

/// JSON ⇄ EventKit value types: recurrence rules, alarms and structured
/// locations. Needs no store and no permission, so all of it is unit-tested.
///
/// Every range is checked before EventKit sees it: its initialisers raise
/// Objective-C exceptions on bad input, which Swift cannot catch and which
/// would take the server down.
enum EventKitCoding {
    // MARK: - Recurrence

    static let recurrenceFields: Set<String> = [
        "frequency", "interval", "days_of_week", "days_of_month", "months",
        "weeks_of_year", "days_of_year", "set_positions", "count", "until",
    ]

    /// iCalendar's two-letter codes, in `EKWeekday` order (Sunday = 1).
    private static let weekdayCodes = ["SU", "MO", "TU", "WE", "TH", "FR", "SA"]

    static func recurrenceRule(from raw: Any) throws -> EKRecurrenceRule {
        let body = try object(raw, field: "recurrence")
        try body.rejectUnknownFields(allowed: recurrenceFields)

        let frequency: EKRecurrenceFrequency
        switch try body.nonEmptyString("frequency").lowercased() {
        case "daily": frequency = .daily
        case "weekly": frequency = .weekly
        case "monthly": frequency = .monthly
        case "yearly": frequency = .yearly
        default: throw APIError.badRequest("'recurrence.frequency' must be daily, weekly, monthly or yearly")
        }

        let interval = try body.optionalInt("interval") ?? 1
        guard interval >= 1 else { throw APIError.badRequest("'recurrence.interval' must be 1 or more") }

        // EventKit silently drops selectors that do not fit the frequency,
        // which would create a different series from the one asked for.
        func integers(_ key: String, _ limit: Int, negative: Bool, with allowed: [EKRecurrenceFrequency]) throws -> [NSNumber]? {
            guard body.has(key) else { return nil }
            guard allowed.contains(frequency) else {
                throw APIError.badRequest("'recurrence.\(key)' does not apply to a \(describe(frequency: frequency)) recurrence")
            }
            guard let values = body.raw[key] as? [Int], !values.isEmpty else {
                throw APIError.badRequest("'recurrence.\(key)' must be a non-empty array of whole numbers")
            }
            guard values.allSatisfy({ (1...limit).contains($0) || (negative && (-limit ... -1).contains($0)) }) else {
                throw APIError.badRequest("'recurrence.\(key)' values must be 1 to \(limit)\(negative ? ", or -1 to -\(limit) to count from the end" : "")")
            }
            return values.map { NSNumber(value: $0) }
        }

        let daysOfWeek = try body.optionalStringArray("days_of_week")?.map { code -> EKRecurrenceDayOfWeek in
            guard let day = weekday(from: code) else {
                throw APIError.badRequest("'recurrence.days_of_week' takes iCalendar codes: MO TU WE TH FR SA SU, with an optional week number such as 1MO (first Monday) or -1FR (last Friday)")
            }
            return day
        }
        if frequency == .daily, daysOfWeek != nil {
            throw APIError.badRequest("'recurrence.days_of_week' does not apply to a daily recurrence; use weekly")
        }
        if frequency == .weekly, daysOfWeek?.contains(where: { $0.weekNumber != 0 }) == true {
            throw APIError.badRequest("Week numbers such as 1MO need a monthly or yearly recurrence")
        }

        let end: EKRecurrenceEnd?
        let count = try body.optionalInt("count")
        let until = try body.optionalString("until")
        switch (count, until) {
        case (.some, .some):
            throw APIError.badRequest("'recurrence' takes 'count' or 'until', not both")
        case let (count?, nil):
            guard count >= 1 else { throw APIError.badRequest("'recurrence.count' must be 1 or more") }
            end = EKRecurrenceEnd(occurrenceCount: count)
        case let (nil, until?):
            guard var date = DateParsing.parse(until) else {
                throw APIError.badRequest("'recurrence.until' must be an ISO-8601 date")
            }
            // A bare day means "through that day", not "until its midnight".
            if !until.contains("T"), let next = Calendar.current.date(byAdding: .day, value: 1, to: date) {
                date = next.addingTimeInterval(-1)
            }
            end = EKRecurrenceEnd(end: date)
        case (nil, nil):
            end = nil
        }

        return EKRecurrenceRule(
            recurrenceWith: frequency,
            interval: interval,
            daysOfTheWeek: daysOfWeek,
            daysOfTheMonth: try integers("days_of_month", 31, negative: true, with: [.monthly]),
            monthsOfTheYear: try integers("months", 12, negative: false, with: [.yearly]),
            weeksOfTheYear: try integers("weeks_of_year", 53, negative: true, with: [.yearly]),
            daysOfTheYear: try integers("days_of_year", 366, negative: true, with: [.yearly]),
            setPositions: try integers("set_positions", 366, negative: true, with: [.weekly, .monthly, .yearly]),
            end: end
        )
    }

    static func serialise(recurrence rule: EKRecurrenceRule) -> [String: Any] {
        var payload: [String: Any] = [
            "frequency": describe(frequency: rule.frequency),
            "interval": rule.interval,
        ]
        if let days = rule.daysOfTheWeek, !days.isEmpty {
            payload["days_of_week"] = days.map { day in
                (day.weekNumber == 0 ? "" : String(day.weekNumber)) + weekdayCodes[day.dayOfTheWeek.rawValue - 1]
            }
        }
        for (key, values) in [
            ("days_of_month", rule.daysOfTheMonth), ("months", rule.monthsOfTheYear),
            ("weeks_of_year", rule.weeksOfTheYear), ("days_of_year", rule.daysOfTheYear),
            ("set_positions", rule.setPositions),
        ] {
            if let values, !values.isEmpty { payload[key] = values }
        }
        if let end = rule.recurrenceEnd {
            if end.occurrenceCount > 0 {
                payload["count"] = end.occurrenceCount
            } else {
                payload["until"] = DateParsing.formatOptional(end.endDate)
            }
        }
        return payload
    }

    private static func describe(frequency: EKRecurrenceFrequency) -> String {
        switch frequency {
        case .daily: return "daily"
        case .weekly: return "weekly"
        case .monthly: return "monthly"
        case .yearly: return "yearly"
        @unknown default: return "unknown"
        }
    }

    private static func weekday(from code: String) -> EKRecurrenceDayOfWeek? {
        let upper = code.uppercased()
        guard let index = weekdayCodes.firstIndex(of: String(upper.suffix(2))),
              let day = EKWeekday(rawValue: index + 1) else { return nil }
        let prefix = upper.dropLast(2)
        if prefix.isEmpty { return EKRecurrenceDayOfWeek(day) }
        guard let week = Int(prefix), week != 0, abs(week) <= 53 else { return nil }
        return EKRecurrenceDayOfWeek(dayOfTheWeek: day, weekNumber: week)
    }

    // MARK: - Alarms

    static func alarms(from raw: Any) throws -> [EKAlarm] {
        guard let items = raw as? [Any] else {
            throw APIError.badRequest("Field 'alarms' must be an array of objects")
        }
        return try items.map(alarm(from:))
    }

    private static func alarm(from raw: Any) throws -> EKAlarm {
        let body = try object(raw, field: "alarms")
        try body.rejectUnknownFields(allowed: ["minutes_before", "at", "on", "location", "sound", "email"])
        guard ["minutes_before", "at", "on"].filter(body.has).count == 1 else {
            throw APIError.badRequest("Each alarm needs exactly one of 'minutes_before', 'at' or 'on'")
        }

        let alarm: EKAlarm
        if let minutes = try body.optionalDouble("minutes_before") {
            // Signed, unlike `alarms_minutes_before`: a negative value is after
            // the start, the only way to say "9:00 that day" for an all-day event.
            alarm = EKAlarm(relativeOffset: -minutes * 60)
        } else if let date = try body.optionalDate("at") {
            alarm = EKAlarm(absoluteDate: date)
        } else {
            alarm = EKAlarm()
            switch try body.nonEmptyString("on").lowercased() {
            case "arrive": alarm.proximity = .enter
            case "leave": alarm.proximity = .leave
            default: throw APIError.badRequest("Alarm field 'on' must be 'arrive' or 'leave'")
            }
            guard let place = body.raw["location"] else {
                throw APIError.badRequest("An alarm with 'on' needs a 'location' with latitude and longitude")
            }
            alarm.structuredLocation = try location(from: place, field: "location", needsCoordinates: true)
        }
        if body.has("location"), !body.has("on") {
            throw APIError.badRequest("Alarm field 'location' needs 'on' set to 'arrive' or 'leave'")
        }
        if let sound = try body.optionalString("sound") { alarm.soundName = sound }
        if let email = try body.optionalString("email") { alarm.emailAddress = email }
        return alarm
    }

    static func serialise(alarm: EKAlarm) -> [String: Any] {
        var payload: [String: Any] = [:]
        if alarm.proximity != .none {
            payload["on"] = alarm.proximity == .enter ? "arrive" : "leave"
            if let place = alarm.structuredLocation { payload["location"] = serialise(location: place) }
        } else if let date = alarm.absoluteDate {
            payload["at"] = DateParsing.format(date)
        } else {
            payload["minutes_before"] = Int((-alarm.relativeOffset / 60).rounded())
        }
        if let sound = alarm.soundName { payload["sound"] = sound }
        if let email = alarm.emailAddress { payload["email"] = email }
        return payload
    }

    /// Minutes between an alarm and the start, for the `alarms_minutes_before`
    /// shape. An absolute alarm has a `relativeOffset` of 0, so reading that
    /// reported "at the start" for an alarm set to any other moment.
    static func minutesBefore(_ alarm: EKAlarm, start: Date?) -> Int {
        let offset = alarm.absoluteDate.flatMap { date in start.map { date.timeIntervalSince($0) } } ?? alarm.relativeOffset
        return Int((-offset / 60).rounded())
    }

    // MARK: - Locations

    static func location(from raw: Any, field: String, needsCoordinates: Bool = false) throws -> EKStructuredLocation {
        let body = try object(raw, field: field)
        try body.rejectUnknownFields(allowed: ["title", "latitude", "longitude", "radius"])
        let latitude = try body.optionalDouble("latitude")
        let longitude = try body.optionalDouble("longitude")
        let title = try body.optionalString("title")

        switch (latitude, longitude) {
        case let (latitude?, longitude?):
            guard (-90...90).contains(latitude), (-180...180).contains(longitude) else {
                throw APIError.badRequest("'\(field)' needs a latitude of -90 to 90 and a longitude of -180 to 180")
            }
            let place = EKStructuredLocation(title: title ?? "\(latitude), \(longitude)")
            place.geoLocation = CLLocation(latitude: latitude, longitude: longitude)
            if let radius = try body.optionalDouble("radius") {
                guard radius >= 0 else { throw APIError.badRequest("'\(field).radius' must be 0 or more metres") }
                place.radius = radius
            }
            return place
        case (nil, nil):
            guard !needsCoordinates, let title, !title.isEmpty else {
                throw APIError.badRequest("'\(field)' needs \(needsCoordinates ? "latitude and longitude" : "a title, or latitude and longitude")")
            }
            return EKStructuredLocation(title: title)
        default:
            throw APIError.badRequest("'\(field)' needs both latitude and longitude, or neither")
        }
    }

    static func serialise(location: EKStructuredLocation) -> [String: Any] {
        var payload: [String: Any] = ["title": JSONValueOrNull(location.title)]
        if let geo = location.geoLocation {
            payload["latitude"] = geo.coordinate.latitude
            payload["longitude"] = geo.coordinate.longitude
        }
        if location.radius > 0 { payload["radius"] = location.radius }
        return payload
    }

    // MARK: - Colours

    /// `#RRGGBB`, the same form calendars are reported in.
    static func color(fromHex raw: String) throws -> CGColor {
        let digits = raw.hasPrefix("#") ? String(raw.dropFirst()) : raw
        guard digits.count == 6, digits.allSatisfy(\.isHexDigit), let value = UInt32(digits, radix: 16) else {
            throw APIError.badRequest("Field 'color' must look like #1BADF8")
        }
        func channel(_ shift: UInt32) -> CGFloat { CGFloat((value >> shift) & 0xFF) / 255 }
        return CGColor(srgbRed: channel(16), green: channel(8), blue: channel(0), alpha: 1)
    }

    private static func object(_ raw: Any, field: String) throws -> JSONBody {
        guard let object = raw as? [String: Any] else {
            throw APIError.badRequest("'\(field)' must be \(field == "alarms" ? "an array of objects" : "an object")")
        }
        return JSONBody(object)
    }
}

import EventKit
import XCTest
@testable import RemoteShortcutsCore

/// What v1.1.0 promised. n8n workflows and agents are written against these
/// routes and keys, so a change here may add and must never remove or retype.
/// If one of these fails, the fix is in the source, not in the list.
final class ContractTests: XCTestCase {
    private let store = EKEventStore()

    private func router(readOnly: Bool = false) -> Router {
        RouteBuilder(
            configuration: Configuration(token: String(repeating: "a", count: 32)),
            eventKit: EventKitService(),
            notes: NotesService(),
            shortcuts: ShortcutsService()
        ).build()
    }

    func testEveryV110RouteIsStillAdvertised() throws {
        let response = try router().handle(HTTPRequest(method: "GET", path: "/v1"), readOnly: false)
        let body = try JSON.decodeObject(response.body)
        let endpoints = Set(try XCTUnwrap(body["endpoints"] as? [String]))
        let promised: Set<String> = [
            "GET /v1", "GET /v1/health", "GET /v1/system/permissions", "POST /v1/system/permissions/request",
            "GET /v1/shortcuts", "POST /v1/shortcuts/run",
            "GET /v1/calendars", "GET /v1/calendars/events", "POST /v1/calendars/events",
            "GET /v1/calendars/events/:id", "PATCH /v1/calendars/events/:id", "DELETE /v1/calendars/events/:id",
            "GET /v1/diagnostics/event-resolution/:id",
            "GET /v1/reminders/lists", "GET /v1/reminders", "POST /v1/reminders",
            "PATCH /v1/reminders/:id", "POST /v1/reminders/:id/complete", "DELETE /v1/reminders/:id",
            "GET /v1/notes/folders", "GET /v1/notes", "POST /v1/notes",
            "GET /v1/notes/:id", "PATCH /v1/notes/:id", "DELETE /v1/notes/:id",
        ]
        XCTAssertEqual(promised.subtracting(endpoints), [])
    }

    func testEventKeepsItsV110Shape() {
        let event = EKEvent(eventStore: store)
        event.title = "Dentist"
        event.startDate = Date(timeIntervalSince1970: 1_800_000_000)
        event.endDate = Date(timeIntervalSince1970: 1_800_003_600)
        event.location = "Clinic"
        event.addAlarm(EKAlarm(relativeOffset: -600))
        let payload = EventKitService.serialise(event: event)

        let keys: Set<String> = [
            "id", "series_id", "title", "start", "end", "all_day", "calendar", "calendar_id", "location", "notes",
            "url", "time_zone", "is_recurring", "status", "last_modified", "alarms_minutes_before",
        ]
        XCTAssertEqual(keys.subtracting(payload.keys), [])
        XCTAssertEqual(payload["title"] as? String, "Dentist")
        XCTAssertEqual(payload["start"] as? String, "2027-01-15T08:00:00.000Z")
        XCTAssertEqual(payload["all_day"] as? Bool, false)
        XCTAssertEqual(payload["location"] as? String, "Clinic")
        XCTAssertEqual(payload["alarms_minutes_before"] as? [Int], [10])
        XCTAssertNoThrow(try JSON.encode(payload), "every added value must be JSON")
    }

    func testReminderKeepsItsV110Shape() {
        let reminder = EKReminder(eventStore: store)
        reminder.title = "Renew"
        reminder.priority = 1
        let payload = EventKitService.serialise(reminder: reminder)
        let keys: Set<String> = [
            "id", "title", "notes", "list", "list_id", "completed", "completion_date", "due", "priority", "url",
            "created", "last_modified",
        ]
        XCTAssertEqual(keys.subtracting(payload.keys), [])
        XCTAssertEqual(payload["priority"] as? Int, 1)
        XCTAssertEqual(payload["completed"] as? Bool, false)
        XCTAssertNoThrow(try JSON.encode(payload))
    }

    func testCalendarKeepsItsV110Shape() {
        let calendar = EKCalendar(for: .event, eventStore: store)
        calendar.title = "Work"
        let payload = EventKitService.serialise(calendar: calendar)
        let keys: Set<String> = ["id", "title", "type", "source", "allows_modification", "is_subscribed", "color"]
        XCTAssertEqual(keys.subtracting(payload.keys), [])
        XCTAssertNoThrow(try JSON.encode(payload))
    }

    /// New greedy routes must not swallow old ones. A dangling id lands on the
    /// collection route, which only accepts an exact identifier.
    func testCollectionRoutesDoNotShadowItemRoutes() throws {
        for (method, path) in [("PATCH", "/v1/calendars/events/abc"), ("DELETE", "/v1/calendars/events/abc")] {
            let request = HTTPRequest(method: method, path: path, query: ["bogus": "1"])
            XCTAssertThrowsError(try router().handle(request, readOnly: false)) { error in
                guard case let .badRequest(message)? = error as? APIError else { return XCTFail("\(error)") }
                XCTAssertFalse(message.contains("confirm_title"), "\(method) \(path) reached the calendar route")
            }
        }
    }

    /// `prefix(-1)` traps: this query used to end the process.
    func testNegativeLimitIsRefused() {
        XCTAssertThrowsError(try HTTPRequest(method: "GET", path: "/x", query: ["limit": "-1"]).queryCount("limit", default: 5, max: 9))
        XCTAssertEqual(try HTTPRequest(method: "GET", path: "/x", query: ["limit": "50"]).queryCount("limit", default: 5, max: 9), 9)
        XCTAssertEqual(try HTTPRequest(method: "GET", path: "/x").queryCount("limit", default: 5, max: 9), 5)
    }

    func testFileResponseNameCannotEscapeTheHeader() {
        let response = HTTPResponse.file(Data(), name: "año\"\r\nX-Evil: 1.png")
        XCTAssertEqual(response.headers["Content-Type"], "image/png")
        let disposition = response.headers["Content-Disposition"] ?? ""
        XCTAssertFalse(disposition.contains("\n") || disposition.contains("\"") || disposition.contains("X-Evil: "), disposition)
    }
}

final class EventKitCodingTests: XCTestCase {
    private func roundTrip(_ rule: [String: Any]) throws -> [String: Any] {
        EventKitCoding.serialise(recurrence: try EventKitCoding.recurrenceRule(from: rule))
    }

    func testRecurrenceRoundTrips() throws {
        let rules: [[String: Any]] = [
            ["frequency": "daily", "interval": 3, "count": 5],
            ["frequency": "weekly", "interval": 1, "days_of_week": ["MO", "WE", "FR"]],
            ["frequency": "monthly", "interval": 1, "days_of_week": ["-1FR"]],
            ["frequency": "monthly", "interval": 2, "days_of_month": [1, -1]],
            ["frequency": "monthly", "interval": 1, "days_of_week": ["MO", "TU"], "set_positions": [-1]],
            ["frequency": "yearly", "interval": 1, "months": [1, 7]],
            ["frequency": "yearly", "interval": 1, "until": "2030-01-01T00:00:00.000Z"],
        ]
        for rule in rules {
            XCTAssertEqual(try roundTrip(rule) as NSDictionary, rule as NSDictionary)
        }
    }

    /// `"until": "2026-12-31"` has to include the 31st.
    func testUntilADayIncludesThatDay() throws {
        let rule = try EventKitCoding.recurrenceRule(from: ["frequency": "daily", "until": "2026-12-31"])
        let evening = try XCTUnwrap(DateParsing.parse("2026-12-31T20:00:00"))
        XCTAssertGreaterThan(try XCTUnwrap(rule.recurrenceEnd?.endDate), evening)
    }

    /// Bad input must be a 400. Reaching EventKit, some of it raises an
    /// Objective-C exception that ends the process.
    func testInvalidRecurrenceIsRefused() {
        let bad: [Any] = [
            "weekly", [:] as [String: Any], ["frequency": "hourly"], ["frequency": "daily", "interval": 0],
            ["frequency": "daily", "count": 0], ["frequency": "daily", "count": 2, "until": "2030-01-01"],
            ["frequency": "daily", "days_of_week": ["MO"]], ["frequency": "weekly", "days_of_week": ["1MO"]],
            ["frequency": "weekly", "days_of_week": ["XX"]], ["frequency": "monthly", "days_of_month": [0]],
            ["frequency": "monthly", "days_of_month": [32]], ["frequency": "weekly", "days_of_month": [1]],
            ["frequency": "monthly", "months": [1]], ["frequency": "yearly", "months": [13]],
            ["frequency": "daily", "bogus": 1],
        ]
        for rule in bad {
            XCTAssertThrowsError(try EventKitCoding.recurrenceRule(from: rule), "\(rule)") { XCTAssertTrue($0 is APIError) }
        }
    }

    func testAlarmsRoundTrip() throws {
        let alarms: [[String: Any]] = [
            ["minutes_before": 15],
            ["minutes_before": -540],
            ["at": "2027-01-15T08:00:00.000Z"],
            ["on": "arrive", "location": ["title": "Home", "latitude": 18.5, "longitude": -69.9, "radius": 100.0]],
        ]
        let encoded = try EventKitCoding.alarms(from: alarms).map(EventKitCoding.serialise(alarm:))
        XCTAssertEqual(encoded as NSArray, alarms as NSArray)
    }

    func testInvalidAlarmsAreRefused() {
        let bad: [Any] = [
            5, [5], [[:] as [String: Any]], [["minutes_before": 5, "at": "2027-01-15"]], [["on": "arrive"]],
            [["on": "near", "location": ["latitude": 1, "longitude": 1]]],
            [["on": "leave", "location": ["title": "no coordinates"]]],
            [["on": "leave", "location": ["latitude": 91, "longitude": 0]]],
            [["minutes_before": 5, "location": ["latitude": 1, "longitude": 1]]],
        ]
        for alarm in bad {
            XCTAssertThrowsError(try EventKitCoding.alarms(from: alarm), "\(alarm)") { XCTAssertTrue($0 is APIError) }
        }
    }

    /// An absolute alarm has a relative offset of 0 and used to read as "at start".
    func testAbsoluteAlarmReportsItsRealDistance() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(EventKitCoding.minutesBefore(EKAlarm(absoluteDate: start.addingTimeInterval(-1800)), start: start), 30)
        XCTAssertEqual(EventKitCoding.minutesBefore(EKAlarm(relativeOffset: -900), start: start), 15)
    }

    func testColours() throws {
        XCTAssertEqual(EventKitService.hexString(from: try EventKitCoding.color(fromHex: "#1BADF8")), "#1BADF8")
        XCTAssertThrowsError(try EventKitCoding.color(fromHex: "blue"))
        XCTAssertThrowsError(try EventKitCoding.color(fromHex: "+1BADF"))
    }

    func testClearNamesOnlyClearableFieldsNotAlsoSet() throws {
        let allowed = RouteBuilder.clearableReminderFields
        XCTAssertEqual(try RouteBuilder.clearedFields(from: JSONBody(["clear": ["due"]]), allowed: allowed), ["due"])
        XCTAssertEqual(try RouteBuilder.clearedFields(from: JSONBody([:]), allowed: allowed), [])
        XCTAssertThrowsError(try RouteBuilder.clearedFields(from: JSONBody(["clear": ["title"]]), allowed: allowed))
        XCTAssertThrowsError(try RouteBuilder.clearedFields(from: JSONBody(["clear": ["due"], "due": "2027-01-01"]), allowed: allowed))
    }
}

final class ShortcutListingTests: XCTestCase {
    func testSplitsTheIdentifierOffTheName() {
        let id = "0F5A4F0E-6C1B-4B8E-9B0C-0D3E6A1B2C3D"
        XCTAssertEqual(ShortcutsService.splitIdentifier("Daily (\(id))").name, "Daily")
        XCTAssertEqual(ShortcutsService.splitIdentifier("Daily (v2) (\(id))").name, "Daily (v2)")
        XCTAssertEqual(ShortcutsService.splitIdentifier("Daily (\(id))").identifier, id)
        XCTAssertEqual(ShortcutsService.splitIdentifier("Daily (v2)").name, "Daily (v2)")
        XCTAssertNil(ShortcutsService.splitIdentifier("Daily (v2)").identifier)
    }

    func testFilenamesStayInsideTheirDirectory() throws {
        XCTAssertEqual(try ShortcutsService.safeFilename("año 1.pdf"), "año 1.pdf")
        for bad in ["", "..", "a/b", "../x", "/etc/passwd", "a\u{0}b", String(repeating: "x", count: 300)] {
            XCTAssertThrowsError(try ShortcutsService.safeFilename(bad))
        }
    }
}

final class NotesScriptTests: XCTestCase {
    /// Compiles every script against the Notes dictionary of this macOS. It
    /// cannot prove a script works, but a wrong term or a syntax error used to
    /// surface only on a real Mac.
    func testEveryScriptCompiles() throws {
        let scratch = try TemporaryDirectory()
        defer { scratch.cleanUp() }
        for (name, source) in Scripts.all {
            let result = try ProcessRunner.run(
                executable: "/usr/bin/osacompile",
                arguments: ["-o", scratch.url.appendingPathComponent("\(name).scpt").path, "-"],
                standardInput: Data(source.utf8),
                timeout: 60
            )
            XCTAssertEqual(result.exitCode, 0, "\(name): \(result.stderrString)")
        }
    }
}

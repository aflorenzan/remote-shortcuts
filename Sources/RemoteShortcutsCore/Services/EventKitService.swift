import CoreGraphics
import EventKit
import Foundation

/// Calendars and Reminders through EventKit — Apple's own framework, so every
/// account the Mac already syncs (iCloud, Google, Exchange, CalDAV, local)
/// is visible with no extra credentials anywhere.
public final class EventKitService: @unchecked Sendable {
    /// `EKEventStore` is not documented as thread-safe and mutating it from
    /// several connection queues at once produces sporadic save failures, so
    /// every touch of the store is serialised here.
    private let queue = DispatchQueue(label: "com.remoteshortcuts.eventkit")
    private let store = EKEventStore()

    /// How long to wait for the user to answer a permission prompt raised from
    /// inside a request. Short on purpose: see `promptOutcomes`.
    private let promptTimeout: TimeInterval

    /// What happened the one time this process asked for each entity.
    ///
    /// The prompt is raised **at most once per process**. Under launchd there
    /// is frequently nobody watching to accept it, and re-asking on every
    /// request meant paying the full timeout every time — a permission problem
    /// presenting as a hang, with n8n seeing 60-second requests.
    private var promptOutcomes: [UInt: PromptResult] = [:]
    private let promptLock = NSLock()

    /// Serialises the prompt itself, which `promptLock` cannot: that one guards
    /// the dictionary and is released long before the user answers. Without
    /// this, ten concurrent requests arriving at an undetermined permission
    /// each raise their own prompt and each wait out the timeout — exactly the
    /// pile-up the once-per-process rule exists to prevent. Held across the
    /// wait, so latecomers block briefly and then read the answer.
    private let promptGate = NSLock()

    public enum PromptResult {
        case granted
        case denied
        /// Raised, never answered. Usually means nobody was looking at the
        /// screen, which is the normal state for a background service.
        case unanswered
    }

    public init(promptTimeoutSeconds: TimeInterval = 8) {
        self.promptTimeout = promptTimeoutSeconds
    }

    // MARK: - Authorisation

    /// Access levels, including macOS 14's write-only grant.
    ///
    /// `writeOnly` has to be its own case. Collapsing it into `granted` — which
    /// is what this did — is silently dangerous: with write-only calendar
    /// access, reads do not fail. `calendars(for:)` returns a single placeholder
    /// (`VIRTUAL_APP_CALENDAR_UUID`) and event queries return empty, so a
    /// machine with ten real calendars answered `200 {"count": 0}` and no client
    /// could tell "nothing scheduled" from "not allowed to look".
    public enum Access {
        case granted
        case writeOnly
        case denied
        case notDetermined
        case restricted

        /// Whether reads can be trusted. Write-only can create but not see.
        var allowsReading: Bool { self == .granted }
        var allowsWriting: Bool { self == .granted || self == .writeOnly }
    }

    /// macOS 14 split `.authorized` into `.fullAccess` / `.writeOnly`; both the
    /// old and new cases are mapped here so one binary covers macOS 13+.
    public static func authorisationStatus(for entity: EKEntityType) -> Access {
        let status = EKEventStore.authorizationStatus(for: entity)
        if #available(macOS 14.0, *) {
            if status == .fullAccess { return .granted }
            if status == .writeOnly { return .writeOnly }
        }
        switch status {
        case .authorized: return .granted
        case .denied: return .denied
        case .restricted: return .restricted
        case .notDetermined: return .notDetermined
        // `.fullAccess` / `.writeOnly` are handled above on macOS 14+; this
        // covers any case a future SDK adds.
        default: return .denied
        }
    }

    /// Triggers the macOS permission prompt. Called by `preflight` during
    /// install so the user approves everything once, up front.
    @discardableResult
    public func requestAccess(to entity: EKEntityType, timeout: TimeInterval = 120) -> PromptResult {
        let semaphore = DispatchSemaphore(value: 0)
        var granted = false

        let completion: (Bool, Error?) -> Void = { result, error in
            granted = result
            if let error { Log.debug("EventKit access request error: \(error.localizedDescription)") }
            semaphore.signal()
        }

        if #available(macOS 14.0, *) {
            switch entity {
            case .event: store.requestFullAccessToEvents(completion: completion)
            case .reminder: store.requestFullAccessToReminders(completion: completion)
            @unknown default: return .denied
            }
        } else {
            store.requestAccess(to: entity, completion: completion)
        }

        // Distinguish "nobody answered" from "the user said no": they need
        // different remedies, and reporting one as the other sends people to
        // System Settings for a dialog they simply did not see.
        guard semaphore.wait(timeout: .now() + timeout) == .success else {
            recordPrompt(.unanswered, for: entity)
            return .unanswered
        }
        let outcome: PromptResult = granted ? .granted : .denied
        recordPrompt(outcome, for: entity)
        return outcome
    }

    private func recordPrompt(_ outcome: PromptResult, for entity: EKEntityType) {
        promptLock.lock()
        promptOutcomes[UInt(entity.rawValue)] = outcome
        promptLock.unlock()
    }

    private func priorPrompt(for entity: EKEntityType) -> PromptResult? {
        promptLock.lock()
        defer { promptLock.unlock() }
        return promptOutcomes[UInt(entity.rawValue)]
    }

    /// Prompts once per process, however many callers ask at once.
    private func promptOnce(for entity: EKEntityType, timeout: TimeInterval) -> PromptResult {
        if let prior = priorPrompt(for: entity) { return prior }
        promptGate.lock()
        defer { promptGate.unlock() }
        // Somebody may have prompted while this thread waited for the gate.
        if let prior = priorPrompt(for: entity) { return prior }
        return requestAccess(to: entity, timeout: timeout)
    }

    /// The status TCC reports, corrected by what the process can actually do.
    ///
    /// `authorizationStatus(for:)` keeps saying `notDetermined` after the user
    /// has granted access, until this process exercises that access for the
    /// first time. A permissions endpoint that reports it raw therefore claims
    /// nothing is granted right up until some other call proves otherwise,
    /// which reads as "TCC is broken" when everything is fine.
    ///
    /// `calendars(for:)` never prompts and returns an empty array without
    /// access, so it is a safe probe for a read-only endpoint to make.
    public func effectiveAccess(for entity: EKEntityType) -> Access {
        let declared = EventKitService.authorisationStatus(for: entity)
        guard declared == .notDetermined else { return declared }

        // With write-only access this returns one placeholder calendar
        // (VIRTUAL_APP_CALENDAR_UUID), so counting rows is not enough — filter
        // it out or the probe reports full access.
        let visible = (try? sync { store in
            store.calendars(for: entity).filter { !EventKitService.isPlaceholder($0) }.count
        }) ?? 0
        return visible > 0 ? .granted : .notDetermined
    }

    /// Raises the macOS prompts from **inside the service process**.
    ///
    /// This is the only way to grant the service anything. A privacy grant is
    /// attributed to the responsible process: `preflight` run from a terminal
    /// grants the terminal app, which tells you nothing about the LaunchAgent
    /// and leaves it with no access at all.
    ///
    /// Generous timeout — unlike a request-path prompt, the caller here is a
    /// person deliberately waiting to click Allow.
    public func requestAllAccess(timeout: TimeInterval = 120) -> [String: Any] {
        // Deliberately *not* `promptOnce`: this endpoint exists to be called
        // when somebody is finally at the screen, so a cached `unanswered` from
        // a request that nobody saw must not suppress the prompt. It still
        // takes the gate, so it cannot race a request-path prompt.
        promptGate.lock()
        defer { promptGate.unlock() }

        var report: [String: Any] = [:]
        for (label, entity) in [("calendars", EKEntityType.event), ("reminders", .reminder)] {
            let current = effectiveAccess(for: entity)
            if current == .granted {
                report[label] = "granted"
                continue
            }
            switch requestAccess(to: entity, timeout: timeout) {
            case .granted: report[label] = "granted"
            case .denied: report[label] = "denied"
            case .unanswered: report[label] = "unanswered"
            }
        }
        return report
    }

    enum AccessKind { case read, write }

    /// Checks access for what the caller is about to do.
    ///
    /// Reads and writes are distinguished because a write-only grant permits one
    /// and quietly ruins the other: reads come back empty rather than failing.
    /// A caller told "200, no events" makes worse decisions than one told
    /// "you cannot read calendars".
    private func requireAccess(_ entity: EKEntityType, for kind: AccessKind = .read) throws {
        let service = entity == .event ? "Calendars" : "Reminders"
        // Effective, not declared: otherwise a granted-but-not-yet-exercised
        // permission sends every first request into a 60-second prompt wait.
        let access = effectiveAccess(for: entity)

        switch access {
        case .granted:
            return
        case .writeOnly:
            if kind == .write { return }
            throw APIError.permissionDenied(
                service: service,
                detail: "This Mac granted write-only access, so events can be created but not read. Reading would silently return nothing rather than fail, so the request is refused instead."
            )
        case .notDetermined:
            // Raise the prompt at most once per process, and briefly.
            //
            // Asking on every request with a 60-second wait meant each call sat
            // for a full minute before its 403 — a permission problem
            // presenting to n8n as a hang. Under launchd there is usually
            // nobody watching to accept it, so the second request should fail
            // in milliseconds with the same explanation.
            let outcome = promptOnce(for: entity, timeout: promptTimeout)
            switch outcome {
            case .granted:
                return
            case .denied:
                throw APIError.permissionDenied(
                    service: service,
                    detail: "The permission prompt was declined. Re-enable it in System Settings → Privacy & Security → \(service)."
                )
            case .unanswered:
                throw APIError.permissionDenied(
                    service: service,
                    detail: "The permission prompt went unanswered — most likely nobody was at the screen, which is normal for a background service. Ask the service to raise it again with POST /v1/system/permissions/request while you are watching, or grant it in System Settings → Privacy & Security → \(service)."
                )
            }
        case .denied:
            throw APIError.permissionDenied(service: service, detail: "Access was previously denied.")
        case .restricted:
            throw APIError.permissionDenied(service: service, detail: "Access is restricted by a device policy or parental controls.")
        }
    }

    /// The stand-in calendar EventKit exposes under a write-only grant. It is
    /// not a calendar the user has, and reporting it as one is misleading.
    static func isPlaceholder(_ calendar: EKCalendar) -> Bool {
        calendar.calendarIdentifier.uppercased().contains("VIRTUAL_APP_CALENDAR")
    }

    private func sync<T>(_ work: @escaping (EKEventStore) throws -> T) throws -> T {
        try queue.sync { try work(store) }
    }

    // MARK: - Calendars

    public func listCalendars(entity: EKEntityType) throws -> [[String: Any]] {
        try requireAccess(entity)
        return try sync { store in
            let fallback = entity == .event ? store.defaultCalendarForNewEvents : store.defaultCalendarForNewReminders()
            return store.calendars(for: entity)
                .filter { !EventKitService.isPlaceholder($0) }
                .map { calendar in
                    var payload = EventKitService.serialise(calendar: calendar)
                    payload["is_default"] = calendar.calendarIdentifier == fallback?.calendarIdentifier
                    return payload
                }
        }
    }

    /// The accounts calendars and lists live in: iCloud, Google, On My Mac…
    public func listSources(entity: EKEntityType) throws -> [[String: Any]] {
        try requireAccess(entity)
        return try sync { store in
            store.sources.map { source in
                [
                    "id": source.sourceIdentifier,
                    "title": source.title,
                    "type": EventKitService.describe(sourceType: source.sourceType),
                    "count": source.calendars(for: entity).count,
                    "is_delegate": source.isDelegate,
                ]
            }
        }
    }

    public func createCalendar(entity: EKEntityType, title: String, source: String?, color: String?) throws -> [String: Any] {
        try requireAccess(entity)
        let cgColor = try color.map(EventKitCoding.color(fromHex:))
        return try sync { store in
            let calendar = EKCalendar(for: entity, eventStore: store)
            calendar.title = title
            calendar.source = try self.resolveSource(source, entity: entity, in: store)
            if let cgColor { calendar.cgColor = cgColor }
            try EventKitService.save(calendar, in: store)
            return EventKitService.serialise(calendar: calendar)
        }
    }

    public func updateCalendar(entity: EKEntityType, identifier: String, title: String?, color: String?) throws -> [String: Any] {
        try requireAccess(entity)
        let cgColor = try color.map(EventKitCoding.color(fromHex:))
        return try sync { store in
            let calendar = try self.calendar(withExactIdentifier: identifier, entity: entity, in: store)
            if let title { calendar.title = title }
            if let cgColor { calendar.cgColor = cgColor }
            try EventKitService.save(calendar, in: store)
            return EventKitService.serialise(calendar: calendar)
        }
    }

    /// Takes every item in it along, on every device that syncs the account, so
    /// the caller has to repeat the title: an id from the wrong n8n item is
    /// otherwise indistinguishable from the right one.
    public func deleteCalendar(entity: EKEntityType, identifier: String, confirmTitle: String?) throws {
        try requireAccess(entity)
        try sync { store in
            let calendar = try self.calendar(withExactIdentifier: identifier, entity: entity, in: store)
            guard confirmTitle == calendar.title else {
                throw APIError.badRequest("Deleting '\(calendar.title)' deletes everything in it. Repeat its exact title in the query to confirm: ?confirm_title=…")
            }
            do {
                try store.removeCalendar(calendar, commit: true)
            } catch {
                throw APIError.upstreamFailure("macOS rejected the deletion: \(error.localizedDescription)")
            }
        }
    }

    /// By identifier only, never by title: `/v1/calendars/events/` with an empty
    /// id arrives here as a calendar called "events".
    private func calendar(withExactIdentifier identifier: String, entity: EKEntityType, in store: EKEventStore) throws -> EKCalendar {
        guard let calendar = store.calendar(withIdentifier: identifier),
              calendar.allowedEntityTypes.contains(entity == .event ? .event : .reminder) else {
            throw APIError.notFound("No calendar or list with id '\(identifier)'. This endpoint takes the 'id', not the title.")
        }
        guard !calendar.isImmutable else {
            throw APIError.forbidden("'\(calendar.title)' cannot be changed: its account does not allow it.")
        }
        return calendar
    }

    private func resolveSource(_ reference: String?, entity: EKEntityType, in store: EKEventStore) throws -> EKSource {
        if let reference {
            guard let source = store.source(withIdentifier: reference)
                ?? store.sources.first(where: { $0.title.compare(reference, options: .caseInsensitive) == .orderedSame }) else {
                throw APIError.notFound("No account named or identified by '\(reference)'. See the 'sources' endpoint.")
            }
            return source
        }
        let fallback = entity == .event ? store.defaultCalendarForNewEvents : store.defaultCalendarForNewReminders()
        guard let source = fallback?.source ?? store.sources.first(where: { $0.sourceType == .local }) else {
            throw APIError.unprocessable("This Mac has no default account for that. Pass 'source' explicitly.")
        }
        return source
    }

    private static func save(_ calendar: EKCalendar, in store: EKEventStore) throws {
        do {
            try store.saveCalendar(calendar, commit: true)
        } catch {
            throw APIError.upstreamFailure("macOS rejected the change: \(error.localizedDescription)")
        }
    }

    /// Asks macOS to pull remote accounts now instead of on its own schedule.
    /// Returns before the sync finishes; EventKit offers no completion for it.
    public func refreshSources() throws {
        try sync { $0.refreshSourcesIfNecessary() }
    }

    static func describe(sourceType: EKSourceType) -> String {
        switch sourceType {
        case .local: return "local"
        case .exchange: return "exchange"
        case .calDAV: return "caldav"
        case .mobileMe: return "icloud"
        case .subscribed: return "subscribed"
        case .birthdays: return "birthdays"
        @unknown default: return "unknown"
        }
    }

    static func serialise(calendar: EKCalendar) -> [String: Any] {
        var availabilities: [String] = []
        for (mask, name) in [
            (EKCalendarEventAvailabilityMask.busy, "busy"), (.free, "free"),
            (.tentative, "tentative"), (.unavailable, "unavailable"),
        ] where calendar.supportedEventAvailabilities.contains(mask) {
            availabilities.append(name)
        }
        return [
            "id": calendar.calendarIdentifier,
            "title": calendar.title,
            "type": describe(calendarType: calendar.type),
            "source": JSONValueOrNull(calendar.source?.title),
            "allows_modification": calendar.allowsContentModifications,
            "is_subscribed": calendar.isSubscribed,
            "color": JSONValueOrNull(calendar.cgColor.flatMap(EventKitService.hexString(from:))),
            "source_id": JSONValueOrNull(calendar.source?.sourceIdentifier),
            "source_type": JSONValueOrNull(calendar.source.map { describe(sourceType: $0.sourceType) }),
            "is_immutable": calendar.isImmutable,
            "supported_availabilities": availabilities,
        ]
    }

    static func describe(calendarType: EKCalendarType) -> String {
        switch calendarType {
        case .local: return "local"
        case .calDAV: return "caldav"
        case .exchange: return "exchange"
        case .subscription: return "subscription"
        case .birthday: return "birthday"
        @unknown default: return "unknown"
        }
    }

    /// EventKit hands back a `CGColor`; `EKCalendar.color` is an `NSColor` and
    /// would drag AppKit into a background service for no reason.
    ///
    /// The colour is converted to sRGB first. Reading `components` directly
    /// assumes an RGB space, and a calendar stored as greyscale has two
    /// components (white, alpha) — so the old code reported the alpha as the
    /// green channel and invented a blue one.
    static func hexString(from color: CGColor) -> String? {
        let resolved: CGColor
        if let srgb = CGColorSpace(name: CGColorSpace.sRGB),
           let converted = color.converted(to: srgb, intent: .defaultIntent, options: nil) {
            resolved = converted
        } else {
            resolved = color
        }

        guard let components = resolved.components, components.count >= 3 else { return nil }

        func channel(_ value: CGFloat) -> Int {
            Int((max(0, min(1, value)) * 255).rounded())
        }
        return String(format: "#%02X%02X%02X", channel(components[0]), channel(components[1]), channel(components[2]))
    }

    /// Resolves a calendar by identifier or by title (case-insensitive), so
    /// automations can be written against readable names.
    private func resolveCalendar(_ reference: String, entity: EKEntityType, in store: EKEventStore) throws -> EKCalendar {
        if let calendar = store.calendar(withIdentifier: reference) { return calendar }
        let candidates = store.calendars(for: entity).filter {
            $0.title.compare(reference, options: .caseInsensitive) == .orderedSame
        }
        if candidates.count > 1 {
            throw APIError.unprocessable("More than one calendar is named '\(reference)'. Use its 'id' instead — see GET /v1/calendars.")
        }
        guard let calendar = candidates.first else {
            throw APIError.notFound("No calendar named or identified by '\(reference)'")
        }
        return calendar
    }

    private func defaultCalendar(entity: EKEntityType, in store: EKEventStore) throws -> EKCalendar {
        let fallback = entity == .event
            ? store.defaultCalendarForNewEvents
            : store.defaultCalendarForNewReminders()
        guard let calendar = fallback else {
            throw APIError.unprocessable("This Mac has no default \(entity == .event ? "calendar" : "reminders list"). Pass 'calendar' explicitly.")
        }
        return calendar
    }

    // MARK: - Events

    public struct EventQuery {
        public var start: Date
        public var end: Date
        public var calendars: [String]?
        public var search: String?
        public var limit: Int
        public var offset: Int

        public init(start: Date, end: Date, calendars: [String]? = nil, search: String? = nil, limit: Int = 250, offset: Int = 0) {
            self.start = start
            self.end = end
            self.calendars = calendars
            self.search = search
            self.limit = limit
            self.offset = offset
        }
    }

    /// `total` counts every match, before `offset` and `limit`.
    public func events(matching query: EventQuery) throws -> (items: [[String: Any]], total: Int) {
        try requireAccess(.event)
        guard query.end > query.start else {
            throw APIError.badRequest("'end' must be after 'start'")
        }
        // EKEventStore refuses predicates spanning more than four years.
        guard query.end.timeIntervalSince(query.start) <= 4 * 365 * 24 * 3600 else {
            throw APIError.badRequest("The requested range is longer than 4 years, which EventKit does not support")
        }

        return try sync { store in
            var calendars: [EKCalendar]?
            if let references = query.calendars {
                calendars = try references.map { try self.resolveCalendar($0, entity: .event, in: store) }
            }
            let predicate = store.predicateForEvents(withStart: query.start, end: query.end, calendars: calendars)
            var events = store.events(matching: predicate)

            if let search = query.search?.lowercased(), !search.isEmpty {
                events = events.filter {
                    ($0.title?.lowercased().contains(search) ?? false)
                        || ($0.notes?.lowercased().contains(search) ?? false)
                        || ($0.location?.lowercased().contains(search) ?? false)
                }
            }

            let page = events
                .sorted { ($0.startDate ?? .distantPast) < ($1.startDate ?? .distantPast) }
                .dropFirst(query.offset)
                .prefix(query.limit)
            return (page.map(EventKitService.serialise(event:)), events.count)
        }
    }

    public func event(withIdentifier identifier: String) throws -> [String: Any] {
        try requireAccess(.event)
        return try sync { store in
            let resolved = try self.resolve(identifier, in: store)
            return EventKitService.serialise(event: resolved.event)
        }
    }

    struct ResolvedEvent {
        let event: EKEvent
        /// True when the caller named a specific occurrence, so `.thisEvent`
        /// and `.futureEvents` act from *there* rather than from the series
        /// start. That is the whole point of the composite id.
        let pinnedToOccurrence: Bool
    }

    /// Resolves either id form to a concrete `EKEvent`.
    ///
    /// Order matters. The verbatim lookup comes first because a detached
    /// occurrence's own identifier already contains a `/RID=` suffix, and
    /// EventKit will resolve that string directly — re-deriving it from the
    /// parsed parts would be a slower route to the same object, and would fail
    /// if the suffix were ever not a timestamp.
    /// `preferOccurrenceQuery` skips the identifier shortcut and locates the
    /// occurrence through a date predicate instead.
    ///
    /// `EKSpan.futureEvents` is documented against an occurrence obtained from
    /// `events(matching:)`. An object from `event(withIdentifier:)` is not
    /// obviously the same thing, and a `.futureEvents` save on one was observed
    /// detaching that single occurrence rather than splitting the series. This
    /// makes the span operations take the documented route.
    func resolve(
        _ raw: String,
        in store: EKEventStore,
        preferOccurrenceQuery: Bool = false
    ) throws -> ResolvedEvent {
        let reference = EventReference.parse(raw)

        if let event = store.event(withIdentifier: raw), !preferOccurrenceQuery {
            guard let wantedStart = reference.occurrenceStart else {
                return ResolvedEvent(event: event, pinnedToOccurrence: false)
            }
            // Confirm the event starts where the id says before trusting it.
            //
            // Measured through /v1/diagnostics/event-resolution on macOS 15,
            // `event(withIdentifier:)` given a composite id returns either nil
            // (occurrence not detached) or that exact occurrence (detached) —
            // never the series master. So this comparison always succeeds when
            // the lookup returns anything, and the fall-through below is dead
            // code on that machine.
            //
            // Kept anyway, as an assertion rather than a branch anyone expects
            // to take. It costs one date comparison; removing it would mean
            // trusting that no macOS version, calendar backend or detached-state
            // combination ever hands back the master, and the price of being
            // wrong is writing to an occurrence the caller did not name. If a
            // later diagnostic run shows the fall-through executing, that is
            // worth knowing rather than having silently absorbed.
            let actualStart = event.startDate ?? .distantPast
            if abs(actualStart.timeIntervalSince(wantedStart)) < 1 {
                return ResolvedEvent(event: event, pinnedToOccurrence: true)
            }
        }

        guard let start = reference.occurrenceStart else {
            guard let event = store.event(withIdentifier: reference.identifier) else {
                throw APIError.notFound("No event with id '\(raw)'")
            }
            // A bare id names the series, so re-fetch its first occurrence
            // through a query when a span operation needs one.
            if preferOccurrenceQuery, event.hasRecurrenceRules,
               let occurrence = self.occurrence(of: event, startingAt: event.startDate, in: store) {
                return ResolvedEvent(event: occurrence, pinnedToOccurrence: false)
            }
            return ResolvedEvent(event: event, pinnedToOccurrence: false)
        }

        if preferOccurrenceQuery, let master = store.event(withIdentifier: reference.identifier),
           let occurrence = self.occurrence(of: master, startingAt: start, in: store) {
            return ResolvedEvent(event: occurrence, pinnedToOccurrence: true)
        }

        // A composite id for an occurrence that has not been detached: the
        // identifier alone resolves to the master, so find the occupant of the
        // window the id names.
        guard let master = store.event(withIdentifier: reference.identifier) else {
            throw APIError.notFound("No event series with id '\(reference.identifier)'")
        }

        let predicate = store.predicateForEvents(
            withStart: start.addingTimeInterval(-1),
            end: start.addingTimeInterval(1),
            calendars: master.calendar.map { [$0] }
        )
        let occurrence = store.events(matching: predicate).first { candidate in
            EventReference.baseIdentifier(of: candidate.eventIdentifier ?? "") == reference.identifier
                && abs((candidate.startDate ?? .distantPast).timeIntervalSince(start)) < 1
        }

        guard let occurrence else {
            throw APIError.notFound(
                "No occurrence of '\(reference.identifier)' starts at \(DateParsing.format(start)). It may have been deleted or moved — query GET /v1/calendars/events for current ids."
            )
        }
        return ResolvedEvent(event: occurrence, pinnedToOccurrence: true)
    }

    /// Reports what the identifier lookups actually return for an id.
    ///
    /// Read-only, and it exists because the question cannot be answered from
    /// outside the service. `event(withIdentifier:)` with a composite id might
    /// return the occurrence, the series master, or nil — and all three make
    /// `resolve` hand back the same occurrence, so no experiment against the
    /// public API can tell them apart. Only a process holding the calendar
    /// grant can look, and that process is this one.
    ///
    /// Whichever branch turns out to be dead can then be deleted with evidence
    /// rather than by guess.
    public func diagnoseResolution(of raw: String) throws -> [String: Any] {
        try requireAccess(.event)
        return try sync { store in
            let reference = EventReference.parse(raw)

            func describe(_ event: EKEvent?) -> [String: Any] {
                guard let event else { return ["nil": true] }
                return [
                    "nil": false,
                    "identifier": event.eventIdentifier ?? "",
                    "start": event.startDate.map(DateParsing.format) ?? "",
                    "title": event.title ?? "",
                    "is_detached": event.isDetached,
                    "has_recurrence_rules": event.hasRecurrenceRules,
                ]
            }

            let verbatim = store.event(withIdentifier: raw)
            let bare = store.event(withIdentifier: reference.identifier)

            // Which branch of `resolve` a real call would take, named the same
            // way the source names them.
            let verdict: String
            if let verbatim {
                if let wantedStart = reference.occurrenceStart {
                    let actualStart = verbatim.startDate ?? .distantPast
                    verdict = abs(actualStart.timeIntervalSince(wantedStart)) < 1
                        ? "verbatim lookup returned the occurrence"
                        : "verbatim lookup returned something else, most likely the series master"
                } else {
                    verdict = "verbatim lookup returned an event; the id named no occurrence"
                }
            } else {
                verdict = "verbatim lookup returned nil, so resolve falls through to the occurrence query"
            }

            return [
                "requested": raw,
                "parsed": [
                    "identifier": reference.identifier,
                    "occurrence_start": reference.occurrenceStart.map(DateParsing.format) ?? "",
                    "is_composite": reference.occurrenceStart != nil,
                ],
                "lookup_verbatim": describe(verbatim),
                "lookup_bare": describe(bare),
                "verdict": verdict,
            ]
        }
    }

    public struct EventDraft {
        public var title: String?
        public var start: Date?
        public var end: Date?
        public var isAllDay: Bool?
        public var location: String?
        public var notes: String?
        public var url: String?
        public var calendar: String?
        public var timeZone: String?
        /// Minutes before the start; negative values are normalised.
        public var alarms: [Int]?
        public var availability: String?
        /// Every alarm EventKit supports; `alarms` above is the short form.
        public var detailedAlarms: [EKAlarm]?
        public var recurrence: EKRecurrenceRule?
        public var structuredLocation: EKStructuredLocation?
        /// Fields to empty. A `null` in the body has always been ignored, and
        /// n8n sends `null` for an expression with no value, so clearing has to
        /// be asked for by name.
        public var clear: Set<String> = []

        public init() {}
    }

    public func createEvent(_ draft: EventDraft) throws -> [String: Any] {
        try requireAccess(.event, for: .write)
        guard let title = draft.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else {
            throw APIError.badRequest("Missing required field 'title'")
        }
        guard let start = draft.start else {
            throw APIError.badRequest("Missing required field 'start'")
        }

        return try sync { store in
            let event = EKEvent(eventStore: store)
            let calendar = try draft.calendar.map { try self.resolveCalendar($0, entity: .event, in: store) }
                ?? self.defaultCalendar(entity: .event, in: store)
            guard calendar.allowsContentModifications else {
                throw APIError.forbidden("Calendar '\(calendar.title)' is read-only (subscribed or delegated).")
            }
            event.calendar = calendar
            event.title = title
            event.startDate = start
            event.isAllDay = draft.isAllDay ?? false
            // An all-day event still needs an end date; default to same day.
            event.endDate = draft.end ?? start.addingTimeInterval(event.isAllDay ? 0 : 3600)

            guard event.endDate >= event.startDate else {
                throw APIError.badRequest("'end' must not be before 'start'")
            }

            try EventKitService.apply(draft, to: event)

            do {
                try store.save(event, span: .thisEvent, commit: true)
            } catch {
                throw APIError.upstreamFailure("Calendar rejected the event: \(error.localizedDescription)")
            }
            return EventKitService.serialise(event: event)
        }
    }

    public func updateEvent(identifier: String, draft: EventDraft, span: EKSpan) throws -> [String: Any] {
        try requireAccess(.event, for: .write)
        return try sync { store in
            let resolved = try self.resolve(
                identifier,
                in: store,
                preferOccurrenceQuery: span == .futureEvents
            )
            let event = resolved.event
            let wasRecurring = event.hasRecurrenceRules
            let seriesIdentifier = event.eventIdentifier.map(EventReference.baseIdentifier(of:))
            let editStart = event.startDate
            let editCalendar = event.calendar
            // Kept to tell a split from a detachment afterwards: a later
            // occurrence still wearing the old title proves nothing was split.
            let titleBeforeEdit = event.title
            guard event.calendar?.allowsContentModifications ?? false else {
                throw APIError.forbidden("Event belongs to a read-only calendar.")
            }
            if wasRecurring, span == .thisEvent, draft.recurrence != nil || draft.clear.contains("recurrence") {
                throw APIError.badRequest("Changing how a series repeats affects its later occurrences: send \"span\": \"future_events\".")
            }

            // Same phantom as in `deleteEvent`, with a nastier outcome: saving
            // the resolved master with `.thisEvent` makes EventKit
            // re-materialise an occurrence the user had already deleted.
            let target = EventKitService.OccurrenceRef(event)
            if target.isRecurring, span == .thisEvent, !resolved.pinnedToOccurrence,
               !self.occurrenceExists(target, in: store) {
                throw APIError.notFound(
                    "The occurrence this id points at no longer exists — it was already deleted or detached from the series. Editing it would recreate it. Query GET /v1/calendars/events to get a current id."
                )
            }

            if let title = draft.title { event.title = title }
            if let start = draft.start { event.startDate = start }
            if let end = draft.end { event.endDate = end }
            if let isAllDay = draft.isAllDay { event.isAllDay = isAllDay }
            if let reference = draft.calendar {
                let calendar = try self.resolveCalendar(reference, entity: .event, in: store)
                guard calendar.allowsContentModifications else {
                    throw APIError.forbidden("Calendar '\(calendar.title)' is read-only.")
                }
                event.calendar = calendar
            }
            try EventKitService.apply(draft, to: event)

            guard event.endDate >= event.startDate else {
                throw APIError.badRequest("'end' must not be before 'start'")
            }

            do {
                try store.save(event, span: span, commit: true)
            } catch {
                throw APIError.upstreamFailure("Calendar rejected the update: \(error.localizedDescription)")
            }

            // Confirm EventKit did what was asked rather than something else.
            //
            // A belt-and-braces check, not a workaround: on real hardware a
            // `.futureEvents` save splits the series correctly, changing this
            // occurrence and every later one. The reports that said otherwise
            // came from requests that sent `span` in the query string, which
            // this endpoint never read — so they ran as `this_event` and
            // changed one occurrence, exactly as asked. See SpanOutcome.
            //
            // It stays because a wrong 200 on a calendar write is expensive and
            // this costs one query, and it is tuned to stay quiet.
            // Not when the rule itself changed: a series told to stop repeating
            // is supposed to lose its rule.
            if span == .futureEvents, wasRecurring, draft.recurrence == nil, !draft.clear.contains("recurrence"),
               self.futureEventsOnlyDetached(
                   savedEvent: event,
                   seriesIdentifier: seriesIdentifier,
                   editStart: editStart,
                   calendar: editCalendar,
                   titleBeforeEdit: titleBeforeEdit,
                   newTitle: draft.title,
                   in: store
               ) {
                throw APIError.upstreamFailure(
                    "Calendar applied this edit to one occurrence only, not to this and all later ones. "
                        + "EventKit detached the occurrence instead of splitting the series, so the later "
                        + "occurrences are unchanged. The edit to this occurrence has been kept. To change "
                        + "the rest, edit each one using the composite ids from GET /v1/calendars/events."
                )
            }
            return EventKitService.serialise(event: event)
        }
    }

    public func deleteEvent(identifier: String, span: EKSpan) throws {
        try requireAccess(.event, for: .write)
        try sync { store in
            // Go through `resolve`, not a bare identifier lookup: a composite
            // id names one occurrence, and `event(withIdentifier:)` on a series
            // always hands back the master anchored at the series' original
            // start — whether or not that occurrence still exists. Deleting
            // that phantom silently succeeds, and reporting a deletion that did
            // not happen is worse than any error.
            let resolved = try self.resolve(
                identifier,
                in: store,
                preferOccurrenceQuery: span == .futureEvents
            )
            let event = resolved.event
            let seriesIdentifier = event.eventIdentifier.map(EventReference.baseIdentifier(of:))
            let deletionStart = event.startDate
            let deletionCalendar = event.calendar
            let wasRecurring = event.hasRecurrenceRules

            // Recurring events only, and only when the caller did not name a
            // specific occurrence: `resolve` already found the real one, so
            // there is nothing stale to guard against. For a one-off the
            // resolve above proved it exists, and gating an ordinary delete on
            // a post-hoc lookup would risk reporting failure for a deletion
            // that succeeded — that path already worked.
            let target = EventKitService.OccurrenceRef(event)
            let needsOccurrenceCheck = target.isRecurring
                && span == .thisEvent
                && !resolved.pinnedToOccurrence

            if needsOccurrenceCheck, !self.occurrenceExists(target, in: store) {
                throw APIError.notFound(
                    "The occurrence this id points at no longer exists — it was already deleted or detached from the series. Query GET /v1/calendars/events to get a current id."
                )
            }

            let before = wasRecurring && span == .thisEvent
                ? self.occurrences(ofSeries: seriesIdentifier, around: deletionStart, calendar: deletionCalendar, in: store)
                : nil

            do {
                try store.remove(event, span: span, commit: true)
            } catch {
                throw APIError.upstreamFailure("Calendar rejected the deletion: \(error.localizedDescription)")
            }

            // Deleting the last occurrence of a series makes EventKit shorten
            // its rule. Shortened to a single repeat, the series becomes a
            // one-off on its first date, even if that date had been deleted, or
            // was the one just deleted: the event comes back. Whatever is there
            // beyond "what there was, minus this one" goes. That is only ever
            // one event; more would be something else, and not ours to delete.
            if let before {
                var expected = SpanOutcome.remaining(before.compactMap(\.startDate), afterDeleting: deletionStart)
                let revived = self.occurrences(ofSeries: seriesIdentifier, around: deletionStart, calendar: deletionCalendar, in: store).filter {
                    guard let start = $0.startDate else { return false }
                    guard let count = expected[start], count > 0 else { return true }
                    expected[start] = count - 1
                    return false
                }
                guard revived.count <= 1 else {
                    throw APIError.upstreamFailure("The occurrence was deleted, but \(revived.count) others appeared in the series. They were left alone: check it in Calendar.")
                }
                do {
                    try revived.first.map { try store.remove($0, span: .thisEvent, commit: true) }
                } catch {
                    throw APIError.upstreamFailure("Calendar put back an occurrence that had been deleted, and removing it failed: \(error.localizedDescription)")
                }
            }

            // Confirm the occurrence actually went away rather than trusting
            // that `remove` not throwing means it did.
            if needsOccurrenceCheck, self.occurrenceExists(target, in: store) {
                throw APIError.upstreamFailure(
                    "Calendar accepted the deletion but the occurrence is still present. Nothing was deleted."
                )
            }

            // For `future_events`, "did it work" means the later occurrences
            // are gone too — not just this one.
            if span == .futureEvents, wasRecurring,
               let seriesIdentifier, let deletionStart,
               self.hasOccurrences(
                   ofSeries: seriesIdentifier,
                   after: deletionStart,
                   calendar: deletionCalendar,
                   in: store
               ) {
                throw APIError.upstreamFailure(
                    "Calendar removed this occurrence but left the later ones in place, so the series was "
                        + "not truncated as 'future_events' asks. Delete the remaining occurrences "
                        + "individually using the composite ids from GET /v1/calendars/events."
                )
            }
        }
    }

    /// Identifies one occurrence: its series identifier plus where it sits.
    struct OccurrenceRef {
        let identifier: String?
        let start: Date?
        let isRecurring: Bool
        let calendar: EKCalendar?

        init(_ event: EKEvent) {
            self.identifier = event.eventIdentifier
            self.start = event.startDate
            self.isRecurring = event.hasRecurrenceRules
            self.calendar = event.calendar
        }
    }

    /// Finds the occurrence of `event` that starts at `start`, via a date
    /// predicate — the route EventKit's span semantics are defined against.
    private func occurrence(of event: EKEvent, startingAt start: Date?, in store: EKEventStore) -> EKEvent? {
        guard let start, let identifier = event.eventIdentifier else { return nil }
        let base = EventReference.baseIdentifier(of: identifier)
        let predicate = store.predicateForEvents(
            withStart: start.addingTimeInterval(-1),
            end: start.addingTimeInterval(1),
            calendars: event.calendar.map { [$0] }
        )
        return store.events(matching: predicate).first { candidate in
            EventReference.baseIdentifier(of: candidate.eventIdentifier ?? "") == base
                && abs((candidate.startDate ?? .distantPast).timeIntervalSince(start)) < 1
        }
    }

    /// Every occurrence of a series within two years either side of `date`,
    /// which is as wide as one EventKit query goes.
    private func occurrences(ofSeries identifier: String?, around date: Date?, calendar: EKCalendar?, in store: EKEventStore) -> [EKEvent] {
        guard let identifier, let date else { return [] }
        let reach: TimeInterval = 2 * 365 * 24 * 3600
        let predicate = store.predicateForEvents(
            withStart: date.addingTimeInterval(-reach),
            end: date.addingTimeInterval(reach),
            calendars: calendar.map { [$0] }
        )
        return store.events(matching: predicate).filter {
            EventReference.baseIdentifier(of: $0.eventIdentifier ?? "") == identifier
        }
    }

    /// Whether any occurrence of the series still starts after `start`.
    ///
    /// The window is a year, which covers any series worth calling
    /// `future_events` on without asking EventKit for an unbounded query.
    private func hasOccurrences(
        ofSeries identifier: String,
        after start: Date,
        calendar: EKCalendar?,
        in store: EKEventStore
    ) -> Bool {
        let predicate = store.predicateForEvents(
            withStart: start.addingTimeInterval(1),
            end: start.addingTimeInterval(365 * 24 * 3600),
            calendars: calendar.map { [$0] }
        )
        return store.events(matching: predicate).contains { candidate in
            EventReference.baseIdentifier(of: candidate.eventIdentifier ?? "") == identifier
        }
    }

    /// Did a `.futureEvents` save detach one occurrence instead of splitting
    /// the series?
    ///
    /// Gathers what `SpanOutcome` decides on: whether the saved event still
    /// recurs, whether the original series still runs past this date, and
    /// whether one of those later occurrences still wears the pre-edit title.
    /// All three are read after the save, two of them out of the store.
    ///
    /// `EKEvent.isDetached` is deliberately not among them. It is not refreshed
    /// on the in-memory object after a save, so it answers a question about the
    /// past.
    private func futureEventsOnlyDetached(
        savedEvent: EKEvent,
        seriesIdentifier: String?,
        editStart: Date?,
        calendar: EKCalendar?,
        titleBeforeEdit: String?,
        newTitle: String?,
        in store: EKEventStore
    ) -> Bool {
        var laterOccurrenceKeptOldTitle = false
        var laterOccurrencesRemain = false

        if let seriesIdentifier, let editStart {
            let predicate = store.predicateForEvents(
                withStart: editStart.addingTimeInterval(1),
                end: editStart.addingTimeInterval(365 * 24 * 3600),
                calendars: calendar.map { [$0] }
            )
            let later = store.events(matching: predicate).filter { candidate in
                EventReference.baseIdentifier(of: candidate.eventIdentifier ?? "") == seriesIdentifier
            }
            laterOccurrencesRemain = !later.isEmpty
            if let newTitle, let titleBeforeEdit, newTitle != titleBeforeEdit {
                laterOccurrenceKeptOldTitle = later.contains { $0.title == titleBeforeEdit }
            }
        }

        return SpanOutcome.detachedInsteadOfSplit(
            savedEventStillRecurring: savedEvent.hasRecurrenceRules,
            laterOccurrencesRemainInOldSeries: laterOccurrencesRemain,
            laterOccurrenceKeptOldTitle: laterOccurrenceKeptOldTitle
        )
    }

    /// Whether the occurrence is really there.
    ///
    /// For a one-off event the identifier lookup is the answer. For a series it
    /// is not: the identifier resolves to the master anchored at the series'
    /// original start whether or not that occurrence still exists, so the only
    /// honest check is to look in the window it claims to occupy.
    private func occurrenceExists(_ target: OccurrenceRef, in store: EKEventStore) -> Bool {
        guard let identifier = target.identifier else { return false }
        guard target.isRecurring, let start = target.start else {
            return store.event(withIdentifier: identifier) != nil
        }

        let predicate = store.predicateForEvents(
            withStart: start.addingTimeInterval(-1),
            end: start.addingTimeInterval(1),
            calendars: target.calendar.map { [$0] }
        )
        return store.events(matching: predicate).contains { candidate in
            candidate.eventIdentifier == identifier
                && abs((candidate.startDate ?? .distantPast).timeIntervalSince(start)) < 1
        }
    }

    private static func apply(_ draft: EventDraft, to event: EKEvent) throws {
        if draft.clear.contains("location") {
            event.structuredLocation = nil
            event.location = nil
        }
        if draft.clear.contains("notes") { event.notes = nil }
        if draft.clear.contains("url") { event.url = nil }
        if draft.clear.contains("alarms") { event.alarms = nil }
        if draft.clear.contains("recurrence") { event.recurrenceRules = nil }

        if let location = draft.location { event.location = location }
        if let place = draft.structuredLocation { event.structuredLocation = place }
        if let rule = draft.recurrence { event.recurrenceRules = [rule] }
        if let alarms = draft.detailedAlarms { event.alarms = alarms }
        if let notes = draft.notes { event.notes = notes }
        if let raw = draft.url {
            guard let url = URL(string: raw), url.scheme != nil else {
                throw APIError.badRequest("Field 'url' must be an absolute URL")
            }
            event.url = url
        }
        if let identifier = draft.timeZone {
            guard let zone = TimeZone(identifier: identifier) else {
                throw APIError.badRequest("Unknown time zone '\(identifier)'")
            }
            event.timeZone = zone
        }
        if let availability = draft.availability {
            switch availability.lowercased() {
            case "busy": event.availability = .busy
            case "free": event.availability = .free
            case "tentative": event.availability = .tentative
            case "unavailable": event.availability = .unavailable
            default: throw APIError.badRequest("Field 'availability' must be busy, free, tentative or unavailable")
            }
        }
        if let alarms = draft.alarms {
            event.alarms?.forEach { event.removeAlarm($0) }
            for minutes in alarms {
                let offset = -abs(Double(minutes)) * 60
                event.addAlarm(EKAlarm(relativeOffset: offset))
            }
        }
    }

    /// The id handed to clients.
    ///
    /// For a recurring event this is the composite form, so each row of an
    /// expanded series is individually addressable. For a one-off it is the
    /// plain identifier, unchanged.
    static func referenceIdentifier(for event: EKEvent) -> String? {
        guard let identifier = event.eventIdentifier else { return nil }
        guard event.hasRecurrenceRules, let start = event.startDate else { return identifier }
        // A detached occurrence's identifier already carries the suffix.
        if identifier.contains(EventReference.occurrenceMarker) { return identifier }
        return EventReference(identifier: identifier, occurrenceStart: start).composite
    }

    static func serialise(event: EKEvent) -> [String: Any] {
        var payload: [String: Any] = [
            "id": JSONValueOrNull(referenceIdentifier(for: event)),
            // The series identifier, for callers that mean the whole series.
            "series_id": JSONValueOrNull(event.eventIdentifier.map(EventReference.baseIdentifier(of:))),
            "title": event.title ?? "",
            "start": DateParsing.formatOptional(event.startDate),
            "end": DateParsing.formatOptional(event.endDate),
            "all_day": event.isAllDay,
            "calendar": JSONValueOrNull(event.calendar?.title),
            "calendar_id": JSONValueOrNull(event.calendar?.calendarIdentifier),
            "location": JSONValueOrNull(event.location),
            "notes": JSONValueOrNull(event.notes),
            "url": JSONValueOrNull(event.url?.absoluteString),
            "time_zone": JSONValueOrNull(event.timeZone?.identifier),
            "is_recurring": event.hasRecurrenceRules,
            "status": describe(status: event.status),
            "last_modified": DateParsing.formatOptional(event.lastModifiedDate),
            "created": DateParsing.formatOptional(event.creationDate),
            "availability": describe(availability: event.availability),
            // The server-side UID: the same on every device, unlike `id`.
            "external_id": JSONValueOrNull(event.calendarItemExternalIdentifier),
            "is_detached": event.isDetached,
            // Where the series put it, which a moved occurrence's `start` is not.
            "occurrence_date": DateParsing.formatOptional(event.occurrenceDate),
        ]

        if let alarms = event.alarms, !alarms.isEmpty {
            payload["alarms_minutes_before"] = alarms.map { EventKitCoding.minutesBefore($0, start: event.startDate) }
            payload["alarms"] = alarms.map(EventKitCoding.serialise(alarm:))
        }
        if let rule = event.recurrenceRules?.first {
            payload["recurrence"] = EventKitCoding.serialise(recurrence: rule)
        }
        if let place = event.structuredLocation, place.geoLocation != nil {
            payload["structured_location"] = EventKitCoding.serialise(location: place)
        }
        if let contact = event.birthdayContactIdentifier { payload["birthday_contact_id"] = contact }
        if let attendees = event.attendees, !attendees.isEmpty {
            payload["attendees"] = attendees.map { attendee -> [String: Any] in
                [
                    "name": JSONValueOrNull(attendee.name),
                    "email": attendee.url.absoluteString.replacingOccurrences(of: "mailto:", with: ""),
                    "status": describe(participantStatus: attendee.participantStatus),
                    "role": describe(participantRole: attendee.participantRole),
                    "type": describe(participantType: attendee.participantType),
                    "is_current_user": attendee.isCurrentUser,
                ]
            }
        }
        if let organizer = event.organizer {
            payload["organizer"] = organizer.name ?? organizer.url.absoluteString
            payload["organizer_email"] = organizer.url.absoluteString.replacingOccurrences(of: "mailto:", with: "")
            payload["organizer_is_current_user"] = organizer.isCurrentUser
        }
        return payload
    }

    static func describe(status: EKEventStatus) -> String {
        switch status {
        case .none: return "none"
        case .confirmed: return "confirmed"
        case .tentative: return "tentative"
        case .canceled: return "cancelled"
        @unknown default: return "unknown"
        }
    }

    static func describe(participantStatus: EKParticipantStatus) -> String {
        switch participantStatus {
        case .unknown: return "unknown"
        case .pending: return "pending"
        case .accepted: return "accepted"
        case .declined: return "declined"
        case .tentative: return "tentative"
        case .delegated: return "delegated"
        case .completed: return "completed"
        case .inProcess: return "in_process"
        @unknown default: return "unknown"
        }
    }

    static func describe(availability: EKEventAvailability) -> String {
        switch availability {
        case .notSupported: return "not_supported"
        case .busy: return "busy"
        case .free: return "free"
        case .tentative: return "tentative"
        case .unavailable: return "unavailable"
        @unknown default: return "unknown"
        }
    }

    static func describe(participantRole: EKParticipantRole) -> String {
        switch participantRole {
        case .unknown: return "unknown"
        case .required: return "required"
        case .optional: return "optional"
        case .chair: return "chair"
        case .nonParticipant: return "non_participant"
        @unknown default: return "unknown"
        }
    }

    static func describe(participantType: EKParticipantType) -> String {
        switch participantType {
        case .unknown: return "unknown"
        case .person: return "person"
        case .room: return "room"
        case .resource: return "resource"
        case .group: return "group"
        @unknown default: return "unknown"
        }
    }

    // MARK: - Reminders

    public struct ReminderQuery {
        public var lists: [String]?
        public var completed: Bool?
        public var dueAfter: Date?
        public var dueBefore: Date?
        public var offset = 0
        public var completedAfter: Date?
        public var completedBefore: Date?
        public var search: String?
        public var limit: Int

        public init(
            lists: [String]? = nil,
            completed: Bool? = nil,
            dueAfter: Date? = nil,
            dueBefore: Date? = nil,
            search: String? = nil,
            limit: Int = 250
        ) {
            self.lists = lists
            self.completed = completed
            self.dueAfter = dueAfter
            self.dueBefore = dueBefore
            self.search = search
            self.limit = limit
        }
    }

    public func reminders(matching query: ReminderQuery) throws -> (items: [[String: Any]], total: Int) {
        try requireAccess(.reminder)

        return try sync { store in
            var calendars: [EKCalendar]?
            if let references = query.lists {
                calendars = try references.map { try self.resolveCalendar($0, entity: .reminder, in: store) }
            }

            let predicate: NSPredicate
            switch query.completed {
            case .some(false):
                predicate = store.predicateForIncompleteReminders(
                    withDueDateStarting: query.dueAfter, ending: query.dueBefore, calendars: calendars
                )
            case .some(true):
                predicate = store.predicateForCompletedReminders(
                    withCompletionDateStarting: query.completedAfter, ending: query.completedBefore, calendars: calendars
                )
            case .none:
                predicate = store.predicateForReminders(in: calendars)
            }

            // `fetchReminders` is asynchronous; bridge it back to the caller.
            let semaphore = DispatchSemaphore(value: 0)
            var fetched: [EKReminder] = []
            store.fetchReminders(matching: predicate) { result in
                fetched = result ?? []
                semaphore.signal()
            }
            guard semaphore.wait(timeout: .now() + 30) == .success else {
                throw APIError.timeout("Reminders did not respond within 30 seconds")
            }

            var reminders = fetched
            if query.completed == nil || query.completed == true {
                if let after = query.dueAfter {
                    reminders = reminders.filter { (EventKitService.dueDate(of: $0) ?? .distantFuture) >= after }
                }
                if let before = query.dueBefore {
                    reminders = reminders.filter { (EventKitService.dueDate(of: $0) ?? .distantPast) <= before }
                }
            }
            if let search = query.search?.lowercased(), !search.isEmpty {
                // `title` is an implicitly-unwrapped optional in EventKit;
                // treating it as one avoids a crash on a title-less item.
                reminders = reminders.filter {
                    ($0.title ?? "").lowercased().contains(search)
                        || ($0.notes?.lowercased().contains(search) ?? false)
                }
            }

            let page = reminders
                .sorted { EventKitService.sortKey($0) < EventKitService.sortKey($1) }
                .dropFirst(query.offset)
                .prefix(query.limit)
            return (page.map(EventKitService.serialise(reminder:)), reminders.count)
        }
    }

    public func reminder(withIdentifier identifier: String) throws -> [String: Any] {
        try requireAccess(.reminder)
        return try sync { store in
            EventKitService.serialise(reminder: try self.fetchReminder(identifier: identifier, in: store))
        }
    }

    /// `DateComponents.date` only resolves when the components carry a
    /// calendar, which EventKit does not always populate. Resolving against
    /// `Calendar.current` avoids silently reporting every due date as null.
    static func dueDate(of reminder: EKReminder) -> Date? {
        date(from: reminder.dueDateComponents)
    }

    private static func date(from components: DateComponents?) -> Date? {
        guard let components else { return nil }
        if let date = components.date { return date }
        return Calendar.current.date(from: components)
    }

    private static func sortKey(_ reminder: EKReminder) -> Date {
        EventKitService.dueDate(of: reminder) ?? reminder.creationDate ?? .distantFuture
    }

    public struct ReminderDraft {
        public var title: String?
        public var notes: String?
        public var list: String?
        public var due: Date?
        /// When false the due date carries no time component.
        public var dueHasTime: Bool = true
        public var priority: Int?
        public var completed: Bool?
        public var url: String?
        public var start: Date?
        public var startHasTime: Bool = true
        public var detailedAlarms: [EKAlarm]?
        public var recurrence: EKRecurrenceRule?
        /// See `EventDraft.clear`.
        public var clear: Set<String> = []

        public init() {}
    }

    public func createReminder(_ draft: ReminderDraft) throws -> [String: Any] {
        try requireAccess(.reminder, for: .write)
        guard let title = draft.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else {
            throw APIError.badRequest("Missing required field 'title'")
        }

        return try sync { store in
            let reminder = EKReminder(eventStore: store)
            reminder.calendar = try draft.list.map { try self.resolveCalendar($0, entity: .reminder, in: store) }
                ?? self.defaultCalendar(entity: .reminder, in: store)
            reminder.title = title
            try EventKitService.apply(draft, to: reminder)

            do {
                try store.save(reminder, commit: true)
            } catch {
                throw APIError.upstreamFailure("Reminders rejected the item: \(error.localizedDescription)")
            }
            return EventKitService.serialise(reminder: reminder)
        }
    }

    public func updateReminder(identifier: String, draft: ReminderDraft) throws -> [String: Any] {
        try requireAccess(.reminder, for: .write)
        return try sync { store in
            let reminder = try self.fetchReminder(identifier: identifier, in: store)
            if let title = draft.title { reminder.title = title }
            if let reference = draft.list {
                reminder.calendar = try self.resolveCalendar(reference, entity: .reminder, in: store)
            }
            try EventKitService.apply(draft, to: reminder)

            do {
                try store.save(reminder, commit: true)
            } catch {
                throw APIError.upstreamFailure("Reminders rejected the update: \(error.localizedDescription)")
            }
            return EventKitService.serialise(reminder: reminder)
        }
    }

    public func deleteReminder(identifier: String) throws {
        try requireAccess(.reminder, for: .write)
        try sync { store in
            let reminder = try self.fetchReminder(identifier: identifier, in: store)
            do {
                try store.remove(reminder, commit: true)
            } catch {
                throw APIError.upstreamFailure("Reminders rejected the deletion: \(error.localizedDescription)")
            }
        }
    }

    private func fetchReminder(identifier: String, in store: EKEventStore) throws -> EKReminder {
        guard let item = store.calendarItem(withIdentifier: identifier) as? EKReminder else {
            throw APIError.notFound("No reminder with id '\(identifier)'")
        }
        return item
    }

    private static func apply(_ draft: ReminderDraft, to reminder: EKReminder) throws {
        if let notes = draft.notes { reminder.notes = notes }
        if let priority = draft.priority {
            guard (0...9).contains(priority) else {
                throw APIError.badRequest("Field 'priority' must be between 0 (none) and 9 (low); 1 is high, 5 is medium")
            }
            reminder.priority = priority
        }
        if let completed = draft.completed {
            reminder.isCompleted = completed
        }
        if let raw = draft.url {
            guard let url = URL(string: raw), url.scheme != nil else {
                throw APIError.badRequest("Field 'url' must be an absolute URL")
            }
            reminder.url = url
        }
        if draft.clear.contains("notes") { reminder.notes = nil }
        if draft.clear.contains("url") { reminder.url = nil }
        if draft.clear.contains("start") { reminder.startDateComponents = nil }
        if draft.clear.contains("recurrence") { reminder.recurrenceRules = nil }
        if draft.clear.contains("alarms") { reminder.alarms = nil }

        if let start = draft.start {
            reminder.startDateComponents = components(from: start, hasTime: draft.startHasTime)
        }
        if draft.due != nil || draft.clear.contains("due") {
            // The alarm that marks the due time moves with it. Leaving it behind
            // made a rescheduled reminder ring at the old time and not the new.
            let previous = dueDate(of: reminder)
            let marksDue = (reminder.alarms ?? []).filter { alarm in
                guard let date = alarm.absoluteDate, let previous else { return false }
                return abs(date.timeIntervalSince(previous)) < 1
            }
            marksDue.forEach(reminder.removeAlarm)

            reminder.dueDateComponents = draft.due.map { components(from: $0, hasTime: draft.dueHasTime) }
            // Without an alarm a timed reminder never notifies, which surprises
            // everyone the first time. Match what the Reminders app does.
            if let due = draft.due, draft.dueHasTime, !marksDue.isEmpty || (reminder.alarms?.isEmpty ?? true) {
                reminder.addAlarm(EKAlarm(absoluteDate: due))
            }
        }
        if let alarms = draft.detailedAlarms { reminder.alarms = alarms }
        if let rule = draft.recurrence {
            guard reminder.dueDateComponents != nil else {
                throw APIError.badRequest("A repeating reminder needs a 'due' date")
            }
            reminder.recurrenceRules = [rule]
        }
    }

    private static func components(from date: Date, hasTime: Bool) -> DateComponents {
        Calendar.current.dateComponents(
            hasTime ? [.year, .month, .day, .hour, .minute, .second] : [.year, .month, .day],
            from: date
        )
    }

    static func serialise(reminder: EKReminder) -> [String: Any] {
        var payload: [String: Any] = [
            "id": reminder.calendarItemIdentifier,
            "title": reminder.title ?? "",
            "notes": JSONValueOrNull(reminder.notes),
            "list": JSONValueOrNull(reminder.calendar?.title),
            "list_id": JSONValueOrNull(reminder.calendar?.calendarIdentifier),
            "completed": reminder.isCompleted,
            "completion_date": DateParsing.formatOptional(reminder.completionDate),
            "due": DateParsing.formatOptional(EventKitService.dueDate(of: reminder)),
            "priority": reminder.priority,
            "url": JSONValueOrNull(reminder.url?.absoluteString),
            "created": DateParsing.formatOptional(reminder.creationDate),
            "last_modified": DateParsing.formatOptional(reminder.lastModifiedDate),
            // Distinguishes "due that day" from "due at midnight": `due` cannot.
            "due_all_day": reminder.dueDateComponents.map { $0.hour == nil } ?? false,
            "start": DateParsing.formatOptional(date(from: reminder.startDateComponents)),
            "external_id": JSONValueOrNull(reminder.calendarItemExternalIdentifier),
            "is_recurring": reminder.hasRecurrenceRules,
        ]
        if let alarms = reminder.alarms, !alarms.isEmpty {
            payload["alarms"] = alarms.map(EventKitCoding.serialise(alarm:))
        }
        if let rule = reminder.recurrenceRules?.first {
            payload["recurrence"] = EventKitCoding.serialise(recurrence: rule)
        }
        return payload
    }
}

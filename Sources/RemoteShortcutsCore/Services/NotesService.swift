import CoreServices
import Foundation

/// Apple Notes access.
///
/// Notes has no public Swift/Obj-C SDK — the supported automation surface is
/// its AppleScript dictionary, driven here through `/usr/bin/osascript`.
///
/// SECURITY — the single most important property of this file: **no user data
/// is ever interpolated into a script**. Every script below is a compile-time
/// constant with an `on run argv` entry point, and caller values arrive as
/// process arguments. That makes AppleScript injection structurally impossible
/// rather than something we try to escape our way out of.
///
/// Records come back delimited by ASCII US (31) between fields and RS (30)
/// between records. Those control characters cannot occur in Notes content,
/// which keeps parsing unambiguous without asking AppleScript to emit JSON.
public final class NotesService: @unchecked Sendable {
    private static let osascript = "/usr/bin/osascript"
    static let fieldSeparator = "\u{001F}"
    private static let recordSeparator = "\u{001E}"

    /// Serialised: AppleScript sends Apple Events to a single-threaded app, so
    /// firing several at once just queues them badly.
    private let queue = DispatchQueue(label: "com.remoteshortcuts.notes")
    private let timeout: Double

    /// Characters of note body one reply may carry.
    ///
    /// Held here rather than passed per call, so `POST` and `PATCH` — which
    /// return the note they just wrote — honour the same configured budget as
    /// `GET`. Threading it through each call site is how they came to differ.
    private let bodyBudgetBytes: Int

    public init(timeout: Double = 30, bodyBudgetBytes: Int = 6_000_000) {
        self.timeout = timeout
        self.bodyBudgetBytes = bodyBudgetBytes
    }

    // MARK: - Script runner

    private func run(_ script: String, _ arguments: [String]) throws -> String {
        try queue.sync {
            let result: ProcessRunner.Result
            do {
                // Script via stdin ("-"), user data strictly via argv.
                result = try ProcessRunner.run(
                    executable: NotesService.osascript,
                    arguments: ["-"] + arguments,
                    standardInput: Data(script.utf8),
                    timeout: timeout
                )
            } catch let error as ProcessRunner.RunError {
                switch error {
                case .timedOut:
                    throw APIError.timeout("Apple Notes did not respond within \(Int(timeout)) seconds. It may be showing a dialog or syncing.")
                case let .outputTooLarge(_, limitBytes):
                    // Almost always `include_body=true` over a folder of long
                    // notes: the bodies alone can run to megabytes.
                    throw APIError.payloadTooLarge(
                        "Apple Notes returned more than \(limitBytes / (1024 * 1024)) MB, more than this server will buffer. Bodies are normally budgeted before they are fetched, so reaching this means a single note is larger than 'note_body_budget_bytes' allows for — add '?include_body=false' to get the note's metadata without it, or lower 'limit' on a listing."
                    )
                default:
                    throw APIError.upstreamFailure(error.description)
                }
            }

            guard result.exitCode == 0 else {
                throw NotesService.translate(stderr: result.stderrString, exitCode: result.exitCode)
            }

            // The scripts fall back to per-note property access when the bulk
            // form fails. That is correct but much slower, so surface it rather
            // than letting the API quietly get sluggish.
            if result.stderrString.contains("RS_BULK_FALLBACK") {
                Log.warn("Apple Notes bulk property fetch failed; using the slow per-note path. \(NotesService.fallbackDetail(result.stderrString))")
            }

            return result.stdoutString.trimmingCharacters(in: .newlines)
        }
    }

    /// Turns AppleScript's error text into an actionable HTTP error.
    static func translate(stderr: String, exitCode: Int32) -> APIError {
        let message = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = message.lowercased()

        if lowered.contains("-1743") || lowered.contains("not allowed to send apple events") || lowered.contains("not authorized") {
            return .permissionDenied(
                service: "Automation",
                detail: "This Mac has not allowed Remote Shortcuts to control Apple Notes."
            )
        }
        if lowered.contains("-600") || lowered.contains("application isn't running") {
            return .upstreamFailure("Apple Notes is not running and could not be launched.")
        }
        // Only our own sentinel means "the caller asked for something that is
        // not there". A bare -1728 is AppleScript failing to get a property,
        // which is a fault on our side.
        //
        // These used to share the 404 mapping, and that is precisely how a
        // total failure of `GET /v1/notes` — every non-empty folder erroring
        // out — was mistaken for "folder not found" for as long as it was.
        // Report the real message so the next one is diagnosable.
        if message.contains("REMOTE_SHORTCUTS_NOT_FOUND") {
            return .notFound("No matching note or folder")
        }
        if message.contains("REMOTE_SHORTCUTS_AMBIGUOUS_FOLDER") {
            return .unprocessable("More than one Notes folder has that name. Use its 'id' from GET /v1/notes/folders, or say which 'account'.")
        }
        if lowered.contains("-1728") {
            return .upstreamFailure(
                "Apple Notes could not read a property (-1728). This is a fault in the script, not a missing item: \(message.isEmpty ? "no detail" : message)"
            )
        }
        return .upstreamFailure("Apple Notes returned an error (exit \(exitCode)): \(message.isEmpty ? "no detail" : message)")
    }

    /// Pulls the AppleScript error out of the fallback log line, for the warning.
    static func fallbackDetail(_ stderr: String) -> String {
        guard let line = stderr.components(separatedBy: .newlines).first(where: { $0.contains("RS_BULK_FALLBACK") }) else {
            return ""
        }
        return line.replacingOccurrences(of: "RS_BULK_FALLBACK", with: "").trimmingCharacters(in: .whitespaces)
    }

    private static func parseRecords(_ output: String) -> [[String]] {
        guard !output.isEmpty else { return [] }
        return output
            .components(separatedBy: recordSeparator)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map { $0.components(separatedBy: fieldSeparator) }
    }

    private static func field(_ record: [String], _ index: Int) -> String {
        index < record.count ? record[index] : ""
    }

    // MARK: - Availability

    public static func isAvailable() -> Bool {
        FileManager.default.fileExists(atPath: "/System/Applications/Notes.app")
            || FileManager.default.fileExists(atPath: "/Applications/Notes.app")
    }

    /// Cheap round-trip used by `doctor` and `preflight` to trigger (and
    /// verify) the Automation permission prompt.
    public func probe() throws -> Int {
        let output = try run(Scripts.countFolders, [])
        return Int(output.trimmingCharacters(in: .whitespaces)) ?? 0
    }

    /// Whether macOS lets this process script Notes, without prompting.
    /// `isAvailable` only says the app is installed.
    public static func automationAccess() -> String {
        guard let target = NSAppleEventDescriptor(bundleIdentifier: "com.apple.Notes").aeDesc else { return "unknown" }
        switch Int(AEDeterminePermissionToAutomateTarget(target, AEEventClass(typeWildCard), AEEventID(typeWildCard), false)) {
        case Int(noErr): return "granted"
        case errAEEventNotPermitted: return "denied"
        case -1744: return "not_determined" // errAEEventWouldRequireUserConsent
        case procNotFound: return "unknown" // Notes is not running, so macOS will not say.
        default: return "unknown"
        }
    }

    // MARK: - Folders

    public func listFolders() throws -> [[String: Any]] {
        let output = try run(Scripts.listFolders, [])
        return NotesService.parseRecords(output).map { record in
            [
                "id": NotesService.field(record, 0),
                "name": NotesService.field(record, 1),
                "note_count": Int(NotesService.field(record, 2)) ?? 0,
                "account": NotesService.field(record, 3),
                "shared": NotesService.field(record, 4) == "true",
            ]
        }
    }

    public func listAccounts() throws -> [[String: Any]] {
        NotesService.parseRecords(try run(Scripts.listAccounts, [])).map { record in
            [
                "id": NotesService.field(record, 0),
                "name": NotesService.field(record, 1),
                "default_folder": NotesService.field(record, 2),
                "is_default": NotesService.field(record, 3) == "true",
            ]
        }
    }

    public func createFolder(name: String, account: String?, parent: String?) throws -> [String: Any] {
        let identifier = try run(Scripts.createFolder, [name, account ?? "", parent ?? ""])
        return ["id": identifier.trimmingCharacters(in: .whitespacesAndNewlines), "name": name]
    }

    public func renameFolder(id: String, name: String) throws -> [String: Any] {
        _ = try run(Scripts.renameFolder, [id, name])
        return ["id": id, "name": name]
    }

    /// Takes its notes along to Recently Deleted, so the caller repeats the
    /// name; the comparison happens in the same script that deletes.
    public func deleteFolder(id: String, confirmName: String?) throws {
        let outcome = try run(Scripts.deleteFolder, [id, confirmName ?? ""])
        guard outcome.trimmingCharacters(in: .whitespacesAndNewlines) == "ok" else {
            throw APIError.badRequest("Deleting a folder deletes the notes in it. Repeat its exact name in the query to confirm: ?confirm_name=…")
        }
    }

    // MARK: - Attachments

    public func listAttachments(noteID: String) throws -> [[String: Any]] {
        NotesService.parseRecords(try run(Scripts.listAttachments, [noteID])).map { record in
            func text(_ index: Int) -> Any {
                let value = NotesService.field(record, index)
                return value.isEmpty ? NSNull() : value
            }
            return [
                "id": NotesService.field(record, 0),
                "name": text(1),
                "content_identifier": text(2),
                "url": text(3),
                "created": NotesService.appleDate(NotesService.field(record, 4)),
                "modified": NotesService.appleDate(NotesService.field(record, 5)),
            ]
        }
    }

    public struct AttachmentFile {
        public let name: String
        public let data: Data
    }

    /// shortcut: the file is held in memory, so 50 MB is the ceiling; stream it
    /// from disk if larger attachments are ever needed.
    static let maxAttachmentBytes = 50_000_000

    public func attachment(id: String) throws -> AttachmentFile {
        let scratch = try TemporaryDirectory()
        defer { scratch.cleanUp() }
        let file = scratch.url.appendingPathComponent("attachment")
        let name = try run(Scripts.saveAttachment, [id, file.path]).trimmingCharacters(in: .whitespacesAndNewlines)
        // Notes may add an extension, or write a package; take what it wrote.
        guard let written = try FileManager.default.contentsOfDirectory(at: scratch.url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]).first,
              let values = try? written.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]), values.isRegularFile == true else {
            throw APIError.unprocessable("This attachment has no file to download. Links, tables and drawings live inside the note; see 'url' in the attachment list.")
        }
        guard values.fileSize ?? 0 <= NotesService.maxAttachmentBytes else {
            throw APIError.payloadTooLarge("This attachment is larger than \(NotesService.maxAttachmentBytes / 1_000_000) MB. Open it in Notes.app.")
        }
        return AttachmentFile(name: name.isEmpty ? written.lastPathComponent : name, data: try Data(contentsOf: written))
    }

    public func addAttachment(noteID: String, filename: String, data: Data) throws -> [[String: Any]] {
        let scratch = try TemporaryDirectory()
        defer { scratch.cleanUp() }
        let file = scratch.url.appendingPathComponent(try ShortcutsService.safeFilename(filename))
        try data.write(to: file)
        _ = try run(Scripts.addAttachment, [noteID, file.path])
        return try listAttachments(noteID: noteID)
    }

    // MARK: - Notes

    public func listNotes(
        folder: String?,
        search: String?,
        limit: Int,
        includeBody: Bool,
        offset: Int = 0,
        searchBody: Bool = false
    ) throws -> [[String: Any]] {
        let output = try run(
            Scripts.listNotes,
            [
                folder ?? "", search ?? "", String(max(1, min(limit, 500))),
                includeBody ? "1" : "0", String(max(0, bodyBudgetBytes)),
                String(max(0, offset)), searchBody ? "1" : "0",
            ]
        )
        return NotesService.parseRecords(output).map { record in
            var payload: [String: Any] = [
                "id": NotesService.field(record, 0),
                "title": NotesService.field(record, 1),
                "folder": NotesService.field(record, 2),
                "created": NotesService.appleDate(NotesService.field(record, 3)),
                "modified": NotesService.appleDate(NotesService.field(record, 4)),
            ]
            if includeBody {
                if let omitted = NotesService.omissionNote(NotesService.field(record, 6)) {
                    payload["body_omitted"] = omitted
                } else {
                    payload["body"] = NotesService.field(record, 5)
                }
            }
            return payload
        }
    }

    /// Turns the script's character count into something worth reading, or nil
    /// when nothing was omitted.
    static func omissionNote(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let characters = Int(trimmed), characters > 0 else { return nil }
        let megabytes = Double(characters) / 1_000_000
        return String(
            format: "Body omitted: roughly %.1f MB, more than this server returns in one reply. "
                + "Open the note in Notes.app, or raise 'note_body_budget_bytes' in the config.",
            megabytes
        )
    }

    /// `folderHint` skips the folder scan.
    ///
    /// Finding the folder means walking every folder comparing ids, which costs
    /// roughly as much as `GET /v1/notes/folders` (~2.4s on a 43-folder
    /// library). `createNote` already knows the folder, so making it pay that
    /// again would have doubled the cost of a create for no information.
    public func note(
        id: String,
        folderHint: String? = nil,
        includeBody: Bool = true
    ) throws -> [String: Any] {
        let output = try run(
            Scripts.getNote,
            [id, folderHint ?? "", includeBody ? "1" : "0", String(max(0, bodyBudgetBytes))]
        )
        guard let record = NotesService.parseRecords(output).first else {
            throw APIError.notFound("No note with id '\(id)'")
        }
        var payload: [String: Any] = [
            "id": NotesService.field(record, 0),
            "title": NotesService.field(record, 1),
            "folder": NotesService.field(record, 2),
            "created": NotesService.appleDate(NotesService.field(record, 3)),
            "modified": NotesService.appleDate(NotesService.field(record, 4)),
            "shared": NotesService.field(record, 8) == "true",
            // A locked note reads as an empty one; this is how to tell.
            "password_protected": NotesService.field(record, 9) == "true",
        ]
        guard includeBody else { return payload }
        if let omitted = NotesService.omissionNote(NotesService.field(record, 7)) {
            payload["body_omitted"] = omitted
        } else {
            payload["body"] = NotesService.field(record, 5)
            payload["plain_text"] = NotesService.field(record, 6)
        }
        return payload
    }

    /// `body` is HTML — Notes stores rich text and renders the markup it is
    /// given. Callers sending plain text get it escaped and wrapped first.
    public func createNote(title: String, body: String, folder: String?, isHTML: Bool, account: String? = nil) throws -> [String: Any] {
        let html = isHTML ? body : NotesService.plainTextToHTML(body)
        // Notes derives the visible title from the first line of the body, so
        // the title is prepended as a heading rather than set as a property.
        let document = "<h1>\(NotesService.escapeHTML(title))</h1>\n\(html)"
        let output = try run(Scripts.createNote, [title, document, folder ?? "", account ?? ""])
        // The script returns "<id><FS><folder it used>", so the folder is known
        // without scanning for it.
        let parts = output.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: NotesService.fieldSeparator)
        let identifier = parts.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !identifier.isEmpty else {
            throw APIError.upstreamFailure("Apple Notes did not return an id for the new note")
        }
        let createdIn = parts.count > 1 ? parts[1] : (folder ?? "")
        return try note(id: identifier, folderHint: createdIn.isEmpty ? nil : createdIn)
    }

    public struct NoteEdit {
        public var body: String?
        public var append: String?
        public var prepend: String?
        public var isHTML: Bool = true
        /// Moves the note. A folder name or id.
        public var folder: String?
        public init() {}
    }

    public func updateNote(id: String, edit: NoteEdit) throws -> [String: Any] {
        func markup(_ value: String?) -> String {
            guard let value else { return "" }
            return edit.isHTML ? value : NotesService.plainTextToHTML(value)
        }

        if let replacement = edit.body {
            _ = try run(Scripts.replaceBody, [id, markup(replacement)])
        }
        if edit.append != nil || edit.prepend != nil {
            _ = try run(Scripts.appendBody, [id, markup(edit.append), markup(edit.prepend)])
        }
        guard let folder = edit.folder else { return try note(id: id) }
        // Moving to another account gives the note a new id.
        let moved = try run(Scripts.moveNote, [id, folder]).trimmingCharacters(in: .whitespacesAndNewlines)
        return try note(id: moved.isEmpty ? id : moved)
    }

    public func deleteNote(id: String) throws {
        _ = try run(Scripts.deleteNote, [id])
    }

    // MARK: - Conversions

    static func escapeHTML(_ raw: String) -> String {
        raw.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    static func plainTextToHTML(_ raw: String) -> String {
        raw.components(separatedBy: .newlines)
            .map { "<div>\(escapeHTML($0))</div>" }
            .joined()
    }

    /// AppleScript emits dates as ISO-8601 (we ask for it explicitly), but a
    /// missing date comes back empty.
    static func appleDate(_ raw: String) -> Any {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, let date = DateParsing.parse(trimmed) else { return NSNull() }
        return DateParsing.format(date)
    }
}

// MARK: - Scripts

/// Every script here is a constant. Values reach them through `argv` only.
///
/// ## The specifier rule
///
/// The single thing to understand before editing these: **`repeat with f in
/// (folders whose name is X)` yields evaluated references, not object
/// specifiers.** Ask such a reference for `notes of f` and AppleScript hands
/// back a *list* of note references; ask that list for `id of …` and it fails
/// with -1728, because a list has no `id` property.
///
/// That is what broke `GET /v1/notes` for every folder that actually contained
/// notes — empty folders returned 200 because the bulk fetch was skipped.
///
/// So these scripts address folders by index (`folder i`), which stays a real
/// specifier, and `notes of folder i` is therefore a plural specifier that
/// supports bulk property access.
///
/// Each bulk fetch is nonetheless wrapped in a `try` that falls back to
/// per-note access. It is slower, but a slow correct answer beats a 404, and
/// the fallback logs `RS_BULK_FALLBACK` to stderr so the degradation is
/// visible rather than silent.
enum Scripts {
    /// Shared prelude.
    ///
    /// Handlers only. A script with an explicit `on run` handler may not also
    /// carry loose top-level statements, so the separators are properties.
    ///
    /// `isoDate` exists because AppleScript renders dates in the user's locale
    /// ("Friday, 15 August 2026 at 09:00"), which no date parser should have to
    /// guess at.
    private static let prelude = """
    property fieldSep : (character id 31)
    property recordSep : (character id 30)

    on isoDate(theDate)
        if theDate is missing value then return ""
        set y to (year of theDate)
        set m to ((month of theDate) as integer)
        set d to (day of theDate)
        set hh to (hours of theDate)
        set mm to (minutes of theDate)
        set ss to (seconds of theDate)
        return (my pad(y, 4)) & "-" & (my pad(m, 2)) & "-" & (my pad(d, 2)) & "T" & ¬
            (my pad(hh, 2)) & ":" & (my pad(mm, 2)) & ":" & (my pad(ss, 2))
    end isoDate

    on pad(n, width)
        set s to ((n as integer) as text)
        repeat while (count of s) < width
            set s to "0" & s
        end repeat
        return s
    end pad
    """

    /// Everything `run` can be given, so a test can compile each one against the
    /// real Notes dictionary.
    static let all: [String: String] = [
        "countFolders": countFolders, "listFolders": listFolders, "listNotes": listNotes, "getNote": getNote,
        "createNote": createNote, "replaceBody": replaceBody, "appendBody": appendBody, "deleteNote": deleteNote,
        "listAccounts": listAccounts, "createFolder": createFolder, "renameFolder": renameFolder,
        "deleteFolder": deleteFolder, "moveNote": moveNote, "listAttachments": listAttachments,
        "saveAttachment": saveAttachment, "addAttachment": addAttachment,
    ]

    private static let resolveNote = """
    on resolveNote(noteID)
        tell application "Notes"
            try
                set theNote to note id noteID
                set probe to (name of theNote)
                return theNote
            end try
            set matches to (notes whose id is noteID)
            if (count of matches) is 0 then
                error "REMOTE_SHORTCUTS_NOT_FOUND" number -1728
            end if
            return item 1 of matches
        end tell
    end resolveNote
    """

    /// A folder by id, or by name within one account or all of them. A name in
    /// more than one place is an error: writing to whichever came first is a
    /// wrong answer that looks like a right one.
    private static let resolveFolder = """
    on resolveFolder(folderRef, accountName)
        tell application "Notes"
            if folderRef starts with "x-coredata:" then
                try
                    set theFolder to folder id folderRef
                    set probe to (name of theFolder)
                    return theFolder
                on error message number code
                    -- Only "can't get it" means missing; a refused permission
                    -- must not read as a 404.
                    if code is not -1728 then error message number code
                    error "REMOTE_SHORTCUTS_NOT_FOUND" number -1728
                end try
            end if
            set foundID to ""
            repeat with a from 1 to (count of accounts)
                if accountName is "" or ((name of account a) as text) is accountName then
                    set idList to (id of folders of account a)
                    set nameList to (name of folders of account a)
                    repeat with i from 1 to (count of idList)
                        if ((item i of nameList) as text) is folderRef then
                            if foundID is not "" then error "REMOTE_SHORTCUTS_AMBIGUOUS_FOLDER"
                            set foundID to ((item i of idList) as text)
                        end if
                    end repeat
                end if
            end repeat
            if foundID is "" then error "REMOTE_SHORTCUTS_NOT_FOUND" number -1728
            return folder id foundID
        end tell
    end resolveFolder
    """

    static let listAccounts = """
    \(prelude)
    on run argv
        set output to ""
        tell application "Notes"
            set defaultID to ((id of default account) as text)
            repeat with a from 1 to (count of accounts)
                set accountID to ((id of account a) as text)
                set folderName to ""
                try
                    set theFolder to default folder of account a
                    set folderName to ((name of theFolder) as text)
                end try
                set output to output & accountID & fieldSep & ((name of account a) as text) & fieldSep & ¬
                    folderName & fieldSep & ((accountID is defaultID) as text) & recordSep
            end repeat
        end tell
        return output
    end run
    """

    /// argv: 1 name, 2 account name (may be ""), 3 parent folder (may be "").
    static let createFolder = """
    \(prelude)
    \(resolveFolder)
    on run argv
        set folderName to item 1 of argv
        set accountName to item 2 of argv
        set parentRef to item 3 of argv
        tell application "Notes"
            if parentRef is not "" then
                set target to my resolveFolder(parentRef, accountName)
            else if accountName is not "" then
                set target to account accountName
            else
                set target to default account
            end if
            set newFolder to make new folder at target with properties {name:folderName}
            return ((id of newFolder) as text)
        end tell
    end run
    """

    /// argv: 1 folder id, 2 new name.
    static let renameFolder = """
    \(prelude)
    \(resolveFolder)
    on run argv
        tell application "Notes"
            set name of (my resolveFolder(item 1 of argv, "")) to (item 2 of argv)
        end tell
        return "ok"
    end run
    """

    /// argv: 1 folder id, 2 its name, repeated by the caller.
    static let deleteFolder = """
    \(prelude)
    \(resolveFolder)
    on run argv
        tell application "Notes"
            set theFolder to my resolveFolder(item 1 of argv, "")
            considering case
                if ((name of theFolder) as text) is not (item 2 of argv) then return "mismatch"
            end considering
            delete theFolder
        end tell
        return "ok"
    end run
    """

    /// argv: 1 note id, 2 folder name or id. Returns the id after the move.
    static let moveNote = """
    \(prelude)
    \(resolveNote)
    \(resolveFolder)
    on run argv
        tell application "Notes"
            set theNote to my resolveNote(item 1 of argv)
            set theFolder to my resolveFolder(item 2 of argv, "")
            set moved to move theNote to theFolder
            try
                return ((id of moved) as text)
            end try
        end tell
        return ""
    end run
    """

    /// argv: 1 note id.
    static let listAttachments = """
    \(prelude)
    \(resolveNote)
    on run argv
        set output to ""
        tell application "Notes"
            set theNote to my resolveNote(item 1 of argv)
            repeat with i from 1 to (count of attachments of theNote)
                set theItem to attachment i of theNote
                set itemName to ""
                set itemCID to ""
                set itemURL to ""
                set createdAt to missing value
                set modifiedAt to missing value
                -- Each on its own: a table has no name, a photo has no URL.
                try
                    if (name of theItem) is not missing value then set itemName to ((name of theItem) as text)
                end try
                try
                    if (content identifier of theItem) is not missing value then set itemCID to ((content identifier of theItem) as text)
                end try
                try
                    if (URL of theItem) is not missing value then set itemURL to ((URL of theItem) as text)
                end try
                try
                    set createdAt to (creation date of theItem)
                    set modifiedAt to (modification date of theItem)
                end try
                set output to output & ((id of theItem) as text) & fieldSep & itemName & fieldSep & itemCID & fieldSep & ¬
                    itemURL & fieldSep & my isoDate(createdAt) & fieldSep & my isoDate(modifiedAt) & recordSep
            end repeat
        end tell
        return output
    end run
    """

    /// argv: 1 attachment id, 2 destination path. Returns the file's name.
    static let saveAttachment = """
    \(prelude)
    on run argv
        tell application "Notes"
            set itemName to ""
            try
                set theItem to attachment id (item 1 of argv)
                set itemID to (id of theItem)
            on error message number code
                if code is not -1728 then error message number code
                error "REMOTE_SHORTCUTS_NOT_FOUND" number -1728
            end try
            try
                if (name of theItem) is not missing value then set itemName to ((name of theItem) as text)
            end try
            save theItem in (POSIX file (item 2 of argv))
            return itemName
        end tell
    end run
    """

    /// argv: 1 note id, 2 path of the file to attach.
    static let addAttachment = """
    \(prelude)
    \(resolveNote)
    on run argv
        set theFile to (POSIX file (item 2 of argv))
        tell application "Notes"
            set theNote to my resolveNote(item 1 of argv)
            make new attachment at end of attachments of theNote with data theFile
        end tell
        return "ok"
    end run
    """

    static let countFolders = """
    \(prelude)
    on run argv
        tell application "Notes" to return ((count of folders) as text)
    end run
    """

    /// Enumerates folders per account.
    ///
    /// `container of folder i` fails on nested folders, and the `try` around it
    /// swallowed the error — which is why 35 of 43 folders reported
    /// `account: ""`, exactly the nested ones. Even when it does resolve, a
    /// nested folder's container is its *parent folder*, not the account, so it
    /// was the wrong value anyway.
    ///
    /// `folders of account a` returns every folder including nested ones, so the
    /// account is known without walking a container chain. Verified on a real
    /// Mac: 43 folders, all with an account, and faster than the old form.
    static let listFolders = """
    \(prelude)
    on run argv
        set output to ""
        tell application "Notes"
            set accountCount to (count of accounts)
        end tell

        repeat with a from 1 to accountCount
            tell application "Notes"
                set accountName to ((name of account a) as text)
                set folderCount to (count of folders of account a)
                set sharedList to {}
                try
                    if folderCount > 0 then set sharedList to (shared of folders of account a)
                end try
            end tell

            repeat with i from 1 to folderCount
                tell application "Notes"
                    set folderID to ((id of folder i of account a) as text)
                    set folderName to ((name of folder i of account a) as text)
                    set noteTotal to ((count of notes of folder i of account a) as text)
                end tell
                set sharedFlag to ""
                if i ≤ (count of sharedList) then set sharedFlag to ((item i of sharedList) as text)
                set output to output & folderID & fieldSep & folderName & fieldSep & ¬
                    noteTotal & fieldSep & accountName & fieldSep & sharedFlag & recordSep
            end repeat
        end repeat
        return output
    end run
    """

    /// argv: 1 folder filter (may be ""), 2 search text (may be ""),
    ///       3 limit, 4 "1" to include the HTML body.
    ///
    /// ## `a reference to` is the load-bearing part
    ///
    /// `set candidates to notes of folder i` *materialises* the plural into a
    /// list of individual references, and AppleScript will not map a property
    /// over a list — `id of candidates` then fails with
    /// "Can't get id of {note id …, note id …}" (-1728).
    ///
    /// Addressing the folder by index was necessary but not sufficient; what
    /// broke the bulk fetch was assigning the plural to a variable.
    /// `a reference to` keeps it a specifier. Measured on a real 389-note
    /// folder: without it the bulk failed and the request timed out past 30s;
    /// with it, 389 ids in 0.30s.
    ///
    /// ## Bodies are requested separately
    ///
    /// `body of candidates` in bulk works to at least 55 notes and fails at 389
    /// with -1741 — a limit on the *size* of the Apple Event reply, not the
    /// count. So bodies get their own `try`: a failure there degrades only the
    /// bodies, and the per-note fallback walks just the notes about to be
    /// emitted, so its cost is bounded by `limit` rather than by folder size.
    /// Bodies are opt-in (`include_body`) and `limit` defaults to 50, which
    /// keeps the common case comfortably inside the bulk path.
    static let listNotes = """
    \(prelude)

    on run argv
        set folderFilter to item 1 of argv
        set searchText to item 2 of argv
        set maxCount to (item 3 of argv) as integer
        set wantBody to ((item 4 of argv) is "1")
        -- Characters of note body this run may return in total. Measured here,
        -- inside osascript, because the reply is written in one go at the end:
        -- by the time the pipe knows it is too big, all the work is done.
        set budgetLeft to (item 5 of argv) as integer
        set toSkip to (item 6 of argv) as integer
        set searchBodies to ((item 7 of argv) is "1")

        set output to ""
        set emitted to 0
        set matchedFolder to false

        tell application "Notes"
            set accountCount to (count of accounts)
        end tell

        repeat with a from 1 to accountCount
            if emitted < maxCount then
                tell application "Notes"
                    set folderCount to (count of folders of account a)
                    set folderNames to {}
                    if folderCount > 0 then set folderNames to (name of folders of account a)
                end tell

                repeat with i from 1 to folderCount
                    if emitted < maxCount then
                        set folderName to ((item i of folderNames) as text)

                        if (folderFilter is "") or (folderName is folderFilter) then
                            set matchedFolder to true

                            tell application "Notes"
                                if searchText is not "" and searchBodies then
                                    set candidates to a reference to (notes of folder i of account a whose plaintext contains searchText)
                                else if searchText is not "" then
                                    set candidates to a reference to (notes of folder i of account a whose name contains searchText)
                                else
                                    set candidates to a reference to (notes of folder i of account a)
                                end if
                                set noteCount to (count of candidates)
                            end tell

                            -- Whole folders before the requested page cost one
                            -- count, not a property fetch.
                            if noteCount ≤ toSkip then
                                set toSkip to toSkip - noteCount
                                set noteCount to 0
                            end if

                            if noteCount > 0 then
                                set firstIndex to toSkip + 1
                                set toSkip to 0
                                set idList to {}
                                set nameList to {}
                                set createdList to {}
                                set modifiedList to {}

                                try
                                    tell application "Notes"
                                        set idList to (id of candidates)
                                        set nameList to (name of candidates)
                                        set createdList to (creation date of candidates)
                                        set modifiedList to (modification date of candidates)
                                    end tell
                                on error bulkError
                                    log "RS_BULK_FALLBACK properties: " & bulkError
                                    set idList to {}
                                    set nameList to {}
                                    set createdList to {}
                                    set modifiedList to {}
                                    tell application "Notes"
                                        repeat with n in candidates
                                            set end of idList to ((id of n) as text)
                                            set end of nameList to ((name of n) as text)
                                            set end of createdList to (creation date of n)
                                            set end of modifiedList to (modification date of n)
                                        end repeat
                                    end tell
                                end try

                                set wanted to (count of idList) - firstIndex + 1
                                if (emitted + wanted) > maxCount then set wanted to (maxCount - emitted)
                                set lastIndex to firstIndex + wanted - 1

                                -- Bodies are asked for separately, with their own
                                -- try, so an oversized reply (-1741, a limit on
                                -- Apple Event *size* — reproduced at 389 notes,
                                -- fine at 55) cannot drag the ids and dates onto
                                -- the slow path with it.
                                --
                                -- The per-note fallback walks only the notes
                                -- about to be emitted, so its cost is bounded by
                                -- `limit` rather than by the size of the folder.
                                set bodyList to {}
                                if wantBody and wanted > 0 then
                                    try
                                        tell application "Notes"
                                            set bodyList to (body of candidates)
                                        end tell
                                    on error bodyError
                                        log "RS_BULK_FALLBACK bodies: " & bodyError
                                        set bodyList to {}
                                        tell application "Notes"
                                            repeat with k from 1 to lastIndex
                                                if k < firstIndex then
                                                    set end of bodyList to ""
                                                else
                                                    set end of bodyList to ((body of (item k of candidates)) as text)
                                                end if
                                            end repeat
                                        end tell
                                    end try
                                end if

                                repeat with k from firstIndex to lastIndex
                                    set bodyField to ""
                                    set omitField to ""
                                    if wantBody and (k ≤ (count of bodyList)) then
                                        set candidateBody to ((item k of bodyList) as text)
                                        set bodyLen to (count of candidateBody)
                                        -- One note can be larger than the whole
                                        -- budget: a single note of embedded
                                        -- images measured 17.8 MB. Skipping its
                                        -- body keeps the other notes, and the
                                        -- caller is told which one and why.
                                        if bodyLen > budgetLeft then
                                            set omitField to (bodyLen as text)
                                        else
                                            set bodyField to candidateBody
                                            set budgetLeft to budgetLeft - bodyLen
                                        end if
                                    end if
                                    set output to output & ((item k of idList) as text) & fieldSep & ¬
                                        ((item k of nameList) as text) & fieldSep & folderName & fieldSep & ¬
                                        my isoDate(item k of createdList) & fieldSep & ¬
                                        my isoDate(item k of modifiedList) & fieldSep & bodyField & fieldSep & ¬
                                        omitField & recordSep
                                    set emitted to emitted + 1
                                end repeat
                            end if
                        end if
                    end if
                end repeat
            end if
        end repeat

        if (folderFilter is not "") and (matchedFolder is false) then
            error "REMOTE_SHORTCUTS_NOT_FOUND" number -1728
        end if
        return output
    end run
    """

    /// argv: 1 note id.
    ///
    /// The folder is found by scanning, not by reading `container`.
    ///
    /// `container of <note>` fails the same way `container of folder i` does, and
    /// the `try` around it swallowed the error — which is why `POST /v1/notes`
    /// and `GET /v1/notes/:id` reported `folder: ""` while the list endpoint,
    /// which knows the folder because it iterated to it, reported it correctly.
    ///
    /// Scanning is affordable now that ids come back in bulk: one request per
    /// folder, and it stops at the first match.
    static let getNote = """
    \(prelude)
    on run argv
        set noteID to item 1 of argv
        set folderHint to ""
        if (count of argv) > 1 then set folderHint to item 2 of argv
        set wantBody to true
        if (count of argv) > 2 then set wantBody to ((item 3 of argv) is "1")
        set maxBody to 6000000
        if (count of argv) > 3 then set maxBody to (item 4 of argv) as integer

        set noteBody to ""
        set notePlain to ""
        set omitted to ""
        set folderName to folderHint
        set gotProperties to false
        set sharedFlag to ""
        set lockedFlag to ""

        tell application "Notes"
            set resolved to false
            try
                -- The name is read here rather than in a separate probe: this
                -- doubles as the check that the id resolved, and every property
                -- read is a round trip to Notes. Nine of them is what made this
                -- endpoint take 1.2s where the equivalent four-event script
                -- took 0.33s.
                set theNote to note id noteID
                set noteName to ((name of theNote) as text)
                set resolved to true
            end try

            if resolved is false then
                set matches to (notes whose id is noteID)
                if (count of matches) is 0 then
                    error "REMOTE_SHORTCUTS_NOT_FOUND" number -1728
                end if
                set theNote to item 1 of matches
                set noteName to ((name of theNote) as text)
            end if

            -- One round trip for everything, when the body is wanted anyway.
            --
            -- `properties` hands back name, dates, body, plaintext and the
            -- container together, replacing five separate reads. It is only
            -- worth it when the body is being fetched regardless: asking for
            -- properties always transfers the body, and a 17.8 MB note must not
            -- pay that just to have its title read.
            if wantBody then
                try
                    set props to (properties of theNote)
                    set noteName to ((name of props) as text)
                    set createdAt to (creation date of props)
                    set modifiedAt to (modification date of props)
                    set rawBody to ((body of props) as text)
                    set rawPlain to ((plaintext of props) as text)
                    if folderName is "" then
                        try
                            set theContainer to (container of props)
                            set folderName to ((name of theContainer) as text)
                        end try
                    end if
                    set sharedFlag to ((shared of props) as text)
                    set lockedFlag to ((password protected of props) as text)
                    set gotProperties to true
                on error propsError
                    log "RS_PROPS_FALLBACK: " & propsError
                end try
            end if

            if gotProperties is false then
                set createdAt to (creation date of theNote)
                set modifiedAt to (modification date of theNote)
                try
                    set sharedFlag to ((shared of theNote) as text)
                    set lockedFlag to ((password protected of theNote) as text)
                end try
                if wantBody then
                    set rawBody to ((body of theNote) as text)
                    set rawPlain to ((plaintext of theNote) as text)
                end if
                -- Read the container here, in the block that is already open.
                --
                -- Without this, `include_body=false` fell through to the
                -- `folderOf` handler below: a second `tell` block for the same
                -- two reads, with the whole-library scan behind it if anything
                -- went wrong. That made the endpoint's cheapest path its most
                -- expensive one — measured slower than fetching the body,
                -- which gets the container free inside `properties`.
                if folderName is "" then
                    try
                        set theContainer to (container of theNote)
                        set folderName to ((name of theContainer) as text)
                    end try
                end if
            end if

            -- The body is measured before it is returned. A note of embedded
            -- images measured 17.8 MB, which blew the 8 MB output cap and made
            -- the note unreachable through this endpoint: no title, no folder,
            -- no dates, because one field was too big. Metadata always comes
            -- back now; only the body can be missing.
            if wantBody then
                set totalLen to (count of rawBody) + (count of rawPlain)
                if totalLen > maxBody then
                    set omitted to (totalLen as text)
                else
                    set noteBody to rawBody
                    set notePlain to rawPlain
                end if
            end if
        end tell

        if folderName is "" then
            set folderName to my folderOf(theNote)
            if folderName is "" then set folderName to my folderContaining(noteID)
        end if

        return noteID & fieldSep & noteName & fieldSep & folderName & fieldSep & ¬
            my isoDate(createdAt) & fieldSep & my isoDate(modifiedAt) & fieldSep & ¬
            noteBody & fieldSep & notePlain & fieldSep & omitted & fieldSep & ¬
            sharedFlag & fieldSep & lockedFlag & recordSep
    end run

    -- Reads the note's container directly. ~0.35s against ~1.9s for the scan.
    --
    -- The binding matters: `name of container of n` in one expression fails
    -- with -1700, "Can't make name of «class cntr» ... into type Unicode
    -- text". The container has to be bound to a variable first and coerced
    -- separately. That single-expression form is why this looked unreadable
    -- and sent us scanning every folder instead.
    on folderOf(theNote)
        set folderName to ""
        try
            tell application "Notes"
                set theContainer to container of theNote
                set folderName to ((name of theContainer) as text)
            end tell
        end try
        return folderName
    end folderOf

    -- Fallback only, for when `container` cannot be read at all. Costs one
    -- request per folder and stops at the first match.
    on folderContaining(noteID)
        tell application "Notes"
            set accountCount to (count of accounts)
        end tell

        repeat with a from 1 to accountCount
            tell application "Notes"
                set folderCount to (count of folders of account a)
                set folderNames to {}
                if folderCount > 0 then set folderNames to (name of folders of account a)
            end tell

            repeat with i from 1 to folderCount
                tell application "Notes"
                    set idList to {}
                    try
                        set idList to (id of (a reference to (notes of folder i of account a)))
                    end try
                end tell
                repeat with candidateID in idList
                    if ((candidateID as text) is noteID) then
                        return ((item i of folderNames) as text)
                    end if
                end repeat
            end repeat
        end repeat

        return ""
    end folderContaining
    """

    /// argv: 1 title (unused by Notes but kept for clarity), 2 HTML body,
    ///       3 folder name or id (may be "" for the default folder),
    ///       4 account name (may be "" to search every account).
    static let createNote = """
    \(prelude)
    \(resolveFolder)
    on run argv
        set noteBody to item 2 of argv
        set folderName to item 3 of argv
        set accountName to item 4 of argv

        if accountName is not "" or folderName starts with "x-coredata:" then
            tell application "Notes"
                if folderName is "" then
                    set targetFolder to default folder of account accountName
                else
                    set targetFolder to my resolveFolder(folderName, accountName)
                end if
                set newNote to make new note at targetFolder with properties {body:noteBody}
                set usedFolder to ((name of targetFolder) as text)
                return ((id of newNote) as text) & fieldSep & usedFolder
            end tell
        end if

        tell application "Notes"
            if folderName is not "" then
                set targetIndex to 0
                set folderCount to (count of folders)
                set folderNames to {}
                if folderCount > 0 then set folderNames to (name of folders)
                repeat with i from 1 to folderCount
                    if ((item i of folderNames) as text) is folderName then
                        set targetIndex to i
                        exit repeat
                    end if
                end repeat
                if targetIndex is 0 then
                    error "REMOTE_SHORTCUTS_NOT_FOUND" number -1728
                end if
                set newNote to make new note at folder targetIndex with properties {body:noteBody}
                set usedFolder to folderName
            else
                set newNote to make new note with properties {body:noteBody}
                set usedFolder to ""
                try
                    set usedFolder to ((name of container of newNote) as text)
                end try
            end if
            return ((id of newNote) as text) & fieldSep & usedFolder
        end tell
    end run
    """

    /// argv: 1 note id, 2 replacement HTML.
    static let replaceBody = """
    \(prelude)
    \(resolveNote)
    on run argv
        set noteID to item 1 of argv
        set newBody to item 2 of argv
        tell application "Notes"
            set body of (my resolveNote(noteID)) to newBody
        end tell
        return "ok"
    end run
    """

    /// argv: 1 note id, 2 HTML to append (may be ""), 3 HTML to prepend (may be "").
    static let appendBody = """
    \(prelude)
    \(resolveNote)
    on run argv
        set noteID to item 1 of argv
        set appendHTML to item 2 of argv
        set prependHTML to item 3 of argv
        tell application "Notes"
            set n to my resolveNote(noteID)
            set current to ((body of n) as text)
            if prependHTML is not "" then set current to prependHTML & current
            if appendHTML is not "" then set current to current & appendHTML
            set body of n to current
        end tell
        return "ok"
    end run
    """

    /// argv: 1 note id. Notes moves deletions to "Recently Deleted".
    static let deleteNote = """
    \(prelude)
    \(resolveNote)
    on run argv
        set noteID to item 1 of argv
        tell application "Notes"
            delete (my resolveNote(noteID))
        end tell
        return "ok"
    end run
    """
}

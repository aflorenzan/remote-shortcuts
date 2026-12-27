#!/usr/bin/env python3
"""Exercises a running server against the real Calendar, Reminders and Notes.

    scripts/integration-test.py [--skip notes] [--skip shortcuts]

Creates its own calendar, reminder list and Notes folder, works only inside
them, and removes them at the end, so it is safe on a Mac with real data. (The
Notes folder ends up in Recently Deleted, where Notes puts everything.)

CI runs it on a disposable Mac. Standard library only, like everything here.
"""

import argparse
import base64
import json
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

NAME = "RS-Test-%d" % time.time()
failures = []


def cli(*arguments):
    return subprocess.run(["remote-shortcuts", *arguments], check=True, capture_output=True, text=True).stdout.strip()


def call(method, path, body=None, raw=False, **query):
    url = BASE + path + ("?" + urllib.parse.urlencode(query) if query else "")
    request = urllib.request.Request(url, method=method, headers={"Authorization": "Bearer " + TOKEN})
    if body is not None:
        request.data = json.dumps(body).encode()
        request.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(request, timeout=90) as response:
            data = response.read()
            return response.status, data if raw else json.loads(data)
    except urllib.error.HTTPError as error:
        if error.code == 429:  # the default limit is 120 a minute; this makes more
            time.sleep(5)
            return call(method, path, body, raw, **query)
        return error.code, json.loads(error.read())


def check(label, condition, detail=None):
    print("  %s %s" % ("\u2713" if condition else "\u2717", label), flush=True)
    if not condition:
        failures.append(label)
        print("      got:", json.dumps(detail, ensure_ascii=False, default=str)[:900], flush=True)


def quote(identifier):
    return urllib.parse.quote(identifier, safe="")


def calendars():
    print("Calendars")
    status, sources = call("GET", "/v1/calendars/sources")
    check("sources", status == 200 and sources["count"] > 0, sources)
    status, made = call("POST", "/v1/calendars", {"title": NAME, "color": "#1BADF8"})
    check("create a calendar", status == 201 and made["calendar"]["title"] == NAME, made)
    if status != 201:
        return
    calendar = made["calendar"]["id"]
    try:
        events(calendar)
        status, renamed = call("PATCH", "/v1/calendars/" + quote(calendar), {"title": NAME + "b"})
        check("rename it", status == 200 and renamed["calendar"]["title"] == NAME + "b", renamed)
        status, body = call("DELETE", "/v1/calendars/" + quote(calendar))
        check("deleting needs the title", status == 400, body)
        status, body = call("DELETE", "/v1/calendars/events/")
        check("a missing event id cannot delete a calendar", status in (400, 404), body)
    finally:
        title = next((c["title"] for c in call("GET", "/v1/calendars")[1]["calendars"] if c["id"] == calendar), "")
        status, body = call("DELETE", "/v1/calendars/" + quote(calendar), confirm_title=title)
        check("delete the calendar", status == 200, body)


def series(calendar):
    status, body = call("GET", "/v1/calendars/events", start="2027-03-01", end="2027-06-01", calendars=calendar)
    return [e for e in body.get("events", [])]


def new_series(calendar, title):
    for event in series(calendar):
        call("DELETE", "/v1/calendars/events/" + quote(event["id"]))
    status, body = call("POST", "/v1/calendars/events", {
        "title": title, "start": "2027-03-01T10:00:00", "end": "2027-03-01T11:00:00", "calendar": calendar,
        "recurrence": {"frequency": "weekly", "count": 4},
    })
    check("create a weekly series of four", status == 201 and len(series(calendar)) == 4, [body, len(series(calendar))])
    return series(calendar)


def events(calendar):
    status, body = call("POST", "/v1/calendars/events", {
        "title": "Rich", "start": "2027-03-10T10:00:00Z", "calendar": calendar, "notes": "n", "url": "https://example.com",
        "alarms": [{"minutes_before": 15}, {"at": "2027-03-10T08:00:00Z"}],
        "structured_location": {"title": "Zona Colonial", "latitude": 18.4735, "longitude": -69.8846, "radius": 150},
        "time_zone": "America/Santo_Domingo",
    })
    event = body.get("event", {})
    check("create with alarms and coordinates", status == 201, body)
    identifier = quote(event.get("id") or "missing")
    status, body = call("GET", "/v1/calendars/events/" + identifier)
    event = body.get("event", {})
    check("both alarms survive", sorted(event.get("alarms_minutes_before", [])) == [15, 120] and len(event.get("alarms", [])) == 2, event)
    check("coordinates survive", abs(event.get("structured_location", {}).get("latitude", 0) - 18.4735) < 0.001, event)
    check("location text matches the place", event.get("location") == "Zona Colonial", event)

    status, body = call("PATCH", "/v1/calendars/events/" + identifier, {"notes": None, "title": "Rich 2"})
    check("null is still ignored", status == 200 and body["event"]["notes"] == "n", body)
    status, body = call("PATCH", "/v1/calendars/events/" + identifier, {"clear": ["notes", "alarms", "url", "location"]})
    event = call("GET", "/v1/calendars/events/" + identifier)[1].get("event", {})
    check("clear empties fields", status == 200 and event.get("notes") is None and event.get("url") is None
          and "alarms" not in event and not event.get("location"), event)
    status, body = call("PATCH", "/v1/calendars/events/" + identifier, {"title": "Never", "end": "2020-01-01"})
    title = call("GET", "/v1/calendars/events/" + identifier)[1]["event"]["title"]
    check("a refused edit leaves the event alone", status == 400 and title == "Rich 2", [status, title])
    check("delete it", call("DELETE", "/v1/calendars/events/" + identifier)[0] == 200)

    status, body = call("GET", "/v1/calendars/events", limit=-1)
    check("a negative limit is a 400, not a crash", status == 400, body)

    def titles():
        return [e["title"] for e in series(calendar)]

    print("Recurring series")
    rows = new_series(calendar, "S")
    check("the rule reads back", rows and rows[0].get("recurrence", {}).get("count") == 4, rows[:1])
    status, body = call("PATCH", "/v1/calendars/events/" + quote(rows[2]["id"]), {"title": "X", "span": "future_events"})
    check("future_events from the third", status == 200 and titles() == ["S", "S", "X", "X"], [status, titles(), body])

    rows = new_series(calendar, "S")
    status, body = call("PATCH", "/v1/calendars/events/" + quote(rows[3]["id"]), {"title": "X", "span": "future_events"})
    check("future_events on the last one", status == 200 and titles() == ["S", "S", "S", "X"], [status, titles(), body])
    status, body = call("DELETE", "/v1/calendars/events/" + quote(series(calendar)[3]["id"]))
    check("and that one can be deleted", status == 200 and titles() == ["S"] * 3, [status, titles(), body])

    rows = new_series(calendar, "S")
    status, body = call("PATCH", "/v1/calendars/events/" + quote(rows[2]["id"]), {"start": "2027-03-15T14:00:00", "end": "2027-03-15T15:00:00", "span": "future_events"})
    hours = [e["start"][11:13] for e in series(calendar)]
    check("future_events moving only the time", status == 200 and hours[0] == hours[1] != hours[2] == hours[3], [status, hours, body])

    rows = new_series(calendar, "S")
    status, body = call("PATCH", "/v1/calendars/events/" + quote(rows[0]["series_id"]), {"title": "X", "span": "future_events"})
    check("future_events with the series id", status == 200 and titles() == ["X"] * 4, [status, titles(), body])

    rows = new_series(calendar, "S")
    status, body = call("PATCH", "/v1/calendars/events/" + quote(rows[1]["id"]), {"title": "X"})
    check("this_event changes one", status == 200 and titles() == ["S", "X", "S", "S"], [status, titles(), body])
    status, body = call("PATCH", "/v1/calendars/events/" + quote(rows[2]["id"]) + "?span=future_events", {"title": "Y"})
    check("span in the query is refused", status == 400, body)
    status, body = call("PATCH", "/v1/calendars/events/" + quote(rows[2]["id"]), {"recurrence": {"frequency": "daily"}})
    check("changing the rule needs future_events", status == 400, body)

    rows = new_series(calendar, "S")
    status, body = call("DELETE", "/v1/calendars/events/" + quote(rows[2]["id"]), span="future_events")
    check("delete from the third on", status == 200 and titles() == ["S", "S"], [status, titles(), body])

    # EventKit turns a two-event series whose first event is gone into a one-off
    # on that first date. It must not come back.
    for label, finish in [
        ("deleting", lambda row: call("DELETE", "/v1/calendars/events/" + quote(row["id"]))),
        ("editing", lambda row: call("PATCH", "/v1/calendars/events/" + quote(row["id"]), {"title": "X"})),
    ]:
        rows = new_series(calendar, "S")
        call("DELETE", "/v1/calendars/events/" + quote(rows[2]["id"]), span="future_events")
        call("DELETE", "/v1/calendars/events/" + quote(rows[0]["id"]))
        status, body = finish(series(calendar)[0])
        left = [(e["title"], e["start"][:10]) for e in series(calendar)]
        check("%s the last one does not revive the first" % label, status == 200 and left == ([] if label == "deleting" else [("X", "2027-03-08")]), [status, left, body])

    rows = new_series(calendar, "S")
    status, body = call("PATCH", "/v1/calendars/events/" + quote(rows[0]["series_id"]), {"recurrence": {"frequency": "weekly", "count": 2}, "span": "future_events"})
    check("shorten the series", status == 200 and titles() == ["S", "S"], [status, titles(), body])
    status, body = call("PATCH", "/v1/calendars/events/" + quote(series(calendar)[0]["series_id"]), {"clear": ["recurrence"], "span": "future_events"})
    check("stop it repeating", status == 200 and titles() == ["S"], [status, titles(), body])

    page = call("GET", "/v1/calendars/events", start="2027-03-01", end="2027-06-01", calendars=calendar, limit=1, offset=0)[1]
    check("total and count", page.get("count") == 1 and page.get("total") == 1, page)


def reminders():
    print("Reminders")
    status, made = call("POST", "/v1/reminders/lists", {"title": NAME})
    check("create a list", status == 201, made)
    if status != 201:
        return
    listing = made["list"]["id"]
    try:
        status, body = call("POST", "/v1/reminders", {"title": "R", "list": listing, "due": "2027-03-01T09:00:00Z", "notes": "n"})
        item = body.get("reminder", {})
        check("create with a due time", status == 201 and [a.get("at") for a in item.get("alarms", [])] == ["2027-03-01T09:00:00.000Z"], body)
        path = "/v1/reminders/" + quote(item.get("id") or "missing")
        status, body = call("PATCH", path, {"due": "2027-03-02T15:00:00Z"})
        item = call("GET", path)[1].get("reminder", {})
        check("rescheduling moves the alarm", [a.get("at") for a in item.get("alarms", [])] == ["2027-03-02T15:00:00.000Z"], item)
        status, body = call("PATCH", path, {"alarms": [{"on": "arrive", "location": {"title": "Casa", "latitude": 18.5, "longitude": -69.9, "radius": 100}}]})
        item = call("GET", path)[1].get("reminder", {})
        check("location alarm", status == 200 and item.get("alarms", [{}])[0].get("on") == "arrive", [body, item])
        status, body = call("PATCH", path, {"recurrence": {"frequency": "monthly", "days_of_month": [1]}})
        item = call("GET", path)[1].get("reminder", {})
        check("repeat monthly", status == 200 and item.get("recurrence", {}).get("days_of_month") == [1], [body, item])
        status, body = call("PATCH", path, {"clear": ["recurrence", "due", "alarms", "notes"]})
        item = call("GET", path)[1].get("reminder", {})
        check("clear", status == 200 and item.get("due") is None and not item.get("notes") and "alarms" not in item and "recurrence" not in item, [body, item])
        status, body = call("POST", path + "/complete")
        check("complete", status == 200 and body["reminder"]["completed"], body)
        body = call("GET", "/v1/reminders", lists=listing, completed_after="2020-01-01")[1]
        check("find it by completion date", body.get("total") == 1, body)
        body = call("GET", "/v1/reminders", lists=listing, completed_before="2020-01-01")[1]
        check("and not outside the range", body.get("total") == 0, body)
        status, body = call("POST", "/v1/reminders", {"title": "Day", "list": listing, "due": "2027-03-01"})
        check("a bare day is all day, without alarm", body.get("reminder", {}).get("due_all_day") is True and "alarms" not in body["reminder"], body)
        check("delete it", call("DELETE", path)[0] == 200)
        check("a deleted reminder is a 404", call("GET", path)[0] == 404)
    finally:
        status, body = call("DELETE", "/v1/reminders/lists/" + quote(listing), confirm_title=NAME)
        check("delete the list", status == 200, body)


def notes():
    print("Notes")
    status, body = call("GET", "/v1/notes/accounts")
    check("accounts", status == 200 and body["count"] > 0, body)
    status, made = call("POST", "/v1/notes/folders", {"name": NAME})
    check("create a folder", status == 201, made)
    if status != 201:
        return
    folder = made["folder"]["id"]
    try:
        ids = []
        for number in range(3):
            status, body = call("POST", "/v1/notes", {"title": "N%d" % number, "body": "needle-%d" % number, "folder": folder})
            check("create a note by folder id", status == 201 and body["note"]["folder"] == NAME, body)
            ids.append(body.get("note", {}).get("id", ""))
        pages = [call("GET", "/v1/notes", folder=NAME, limit=1, offset=n)[1]["notes"] for n in range(4)]
        check("offset walks the folder", sorted(p[0]["id"] for p in pages[:3] if p) == sorted(ids) and pages[3] == [], pages)
        body = call("GET", "/v1/notes", folder=NAME, limit=1, offset=1, include_body="true")[1]
        note = body["notes"][0]
        check("the body belongs to the note on that page", note.get("title", "?")[1:] and "needle-" + note["title"][1:] in note.get("body", ""), body)
        body = call("GET", "/v1/notes", folder=NAME, q="needle-1", search_in="body")[1]
        check("search inside notes", [n["title"] for n in body["notes"]] == ["N1"], body)
        note = "/v1/notes/" + quote(ids[0])
        body = call("GET", note)[1]
        check("locked and shared flags", body["note"].get("password_protected") is False and body["note"].get("shared") is False, body)
        picture = base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")
        status, body = call("POST", note + "/attachments", {"filename": "dot.png", "base64": base64.b64encode(picture).decode()})
        check("attach a file", status == 201 and body["count"] >= 1, body)
        if status == 201 and body["count"]:
            status, data = call("GET", "/v1/notes/attachments/" + quote(body["attachments"][0]["id"]), raw=True)
            check("download it back", status == 200 and data == picture, [status, str(data)[:300]])
        status, sub = call("POST", "/v1/notes/folders", {"name": NAME + "-sub", "parent": folder})
        check("create a subfolder", status == 201, sub)
        if status == 201:
            status, body = call("PATCH", note, {"folder": sub["folder"]["id"]})
            check("move the note", status == 200 and body["note"]["folder"] == NAME + "-sub", body)
        status, body = call("DELETE", "/v1/notes/folders/" + quote(folder))
        check("deleting a folder needs its name", status == 400, body)
    finally:
        status, body = call("DELETE", "/v1/notes/folders/" + quote(folder), confirm_name=NAME)
        check("delete the folder", status == 200, body)


def shortcuts():
    print("Shortcuts (listing only: running one would have side effects)")
    status, body = call("GET", "/v1/shortcuts")
    check("list", status == 200 and all(set(s) >= {"name", "allowed", "id"} for s in body["shortcuts"]), body)
    status, body = call("GET", "/v1/shortcuts/folders")
    check("folders", status == 200, body)
    status, body = call("POST", "/v1/shortcuts/run", {"name": NAME})
    check("a missing shortcut is refused", status in (403, 404), body)  # 403 with an allow-list


MODULES = {"calendars": calendars, "reminders": reminders, "notes": notes, "shortcuts": shortcuts}
parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
parser.add_argument("--skip", action="append", default=[], choices=MODULES)
options = parser.parse_args()
BASE, TOKEN = cli("endpoint"), cli("token", "show")

print("Permissions", json.dumps(call("GET", "/v1/system/permissions")[1]))
for name, run in MODULES.items():
    if name in options.skip:
        print("Skipped: " + name)
        continue
    try:
        run()
    except Exception as error:  # one broken module must not hide the others
        check("%s ran to the end" % name, False, repr(error))

print("\n%s" % ("FAILED: " + "; ".join(failures) if failures else "All passed."))
sys.exit(bool(failures))

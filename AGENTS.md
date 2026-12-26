# Working on remote-shortcuts

An HTTP server that exposes Shortcuts, Calendar, Reminders and Notes on a Mac.
To *use* it, see the skill in `.claude/skills/remote-shortcuts`. This file is for
changing it; [CONTRIBUTING.md](CONTRIBUTING.md) has the setup and house style.

- **The v1 contract only grows.** n8n flows depend on every route, field and
  default. Never remove, rename or retype one, or change a default.
  `ContractTests.swift` holds what v1.1.0 promised; if it fails, fix the source.
- **No third-party dependencies.** `make audit` enforces it, including the list
  of SDK modules that may be imported.
- **Never let bad input reach EventKit or `prefix(_:)`.** They trap or raise
  exceptions Swift cannot catch, and the whole server goes down.
- **No user data inside AppleScript.** Scripts are constants; values go in `argv`.
- **Do not accept a parameter nothing reads.** An ignored `span` once cost two
  rounds of testing. Unknown fields are a `400`.

## Checking a change

```bash
make test                      # unit tests, macOS only
make audit
scripts/integration-test.py    # an installed server against the real apps
```

The integration test makes its own calendar, list and folder and removes them, so
it is safe on a Mac with real data. CI runs it on macOS 15 and 26 with
`scripts/ci-integration.sh`, which is also how to check anything here from a
machine that is not a Mac: push a branch and read the job.

It does not cover iCloud, Exchange or Google accounts, or running a shortcut.
Say so when a change depends on one of those.

## Releasing

Bump `BuildInfo.version` and `Resources/Info.plist`, move `Unreleased` in
`CHANGELOG.md` under the version, merge, then run the *Release* workflow.

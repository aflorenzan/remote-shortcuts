#!/bin/bash
#
# Installs for real on a disposable CI Mac and runs the integration tests.
#
# GitHub's macOS images boot with System Integrity Protection off, so the
# privacy grants a person would click can be written straight into the TCC
# database. That is only sane on a machine that is about to be destroyed, hence
# the refusal to run anywhere else.

set -euo pipefail

[[ "${GITHUB_ACTIONS:-}" == "true" ]] || { echo "This edits the privacy database; it only runs on a CI Mac." >&2; exit 1; }
cd "$(dirname "${BASH_SOURCE[0]}")/.."

readonly TCC="${HOME}/Library/Application Support/com.apple.TCC/TCC.db"
grant() { # service, indirect object
    sqlite3 "${TCC}" "INSERT OR REPLACE INTO access
        (service, client, client_type, auth_value, auth_reason, auth_version, indirect_object_identifier_type, indirect_object_identifier, flags, last_modified)
        VALUES ('$1', 'com.remoteshortcuts.server', 0, 2, 4, 1, 0, '$2', 0, strftime('%s','now'));"
}
grant kTCCServiceCalendar UNUSED
grant kTCCServiceReminders UNUSED
grant kTCCServiceAppleEvents com.apple.Notes

# The configuration that once left the installer with no way to finish: bound to
# the LAN address, with an allow-list that does not include this machine.
mkdir -p ~/.config/remote-shortcuts
ADDRESS="$(ipconfig getifaddr en0)"
umask 077
printf '{"host":"%s","port":8787,"token":"%s","allowed_origins":["192.0.2.1/32"]}\n' \
    "${ADDRESS}" "$(openssl rand -hex 24)" > ~/.config/remote-shortcuts/config.json

./scripts/install.sh | sed -E 's/[0-9a-f]{48}/<token>/g'
export PATH="${HOME}/.local/bin:${PATH}"

status=0
scripts/integration-test.py "$@" || status=$?
tail -40 ~/Library/Logs/remote-shortcuts/server.error.log ~/Library/Logs/remote-shortcuts/server.log
exit "${status}"

#!/bin/zsh
# Prints your claude.ai usage as JSON (the same data as Claude Code's /usage),
# including five_hour.resets_at: when the current 5-hour window ends. Sends no
# message, so it doesn't use any of your usage. Used by the menu bar app; you can
# also run it by hand.
#
# Reads the Claude Code sign-in from the macOS Keychain. The first time, macOS
# asks whether to allow it: choose "Always Allow".
# Note: /api/oauth/usage is the endpoint Claude Code itself uses; it isn't a
# documented API, so it may change. If it fails, the app falls back to its own
# record of when windows started.
DIR="${0:A:h}"
source "$DIR/ping.conf" 2>/dev/null
source "$DIR/find-claude.sh" || exit 127
URL="https://api.anthropic.com/api/oauth/usage"
body=$(mktemp -t claude-usage) || exit 1
trap 'rm -f "$body"' EXIT

# Prints the HTTP status; the reply goes to $body.
fetch() {
  local creds token
  creds=$(security find-generic-password -s "Claude Code-credentials" -w 2>/dev/null)
  if [[ -z "$creds" ]]; then
    echo "no Claude Code sign-in found in the Keychain" >&2
    return 2
  fi
  token=$(print -r -- "$creds" | plutil -extract claudeAiOauth.accessToken raw -o - - 2>/dev/null)
  if [[ -z "$token" ]]; then
    echo "could not read the access token from the Keychain item" >&2
    return 2
  fi
  # The token goes in on stdin, so it never shows up in the process list.
  printf 'Authorization: Bearer %s\n' "$token" | curl -sS --max-time 15 -o "$body" -w '%{http_code}' \
    -H @- -H "anthropic-beta: oauth-2025-04-20" -H "User-Agent: session-ping" "$URL"
}

code=$(fetch) || exit $?
if [[ "$code" == 401 ]]; then
  # The sign-in token expires after a while without use. "claude auth status"
  # sends no message; Claude Code renews the token when it finds it expired.
  env -i HOME="$HOME" USER="$USER" PATH="$CLAUDE_PATH" \
    "$CLAUDE" auth status >/dev/null 2>&1
  code=$(fetch) || exit $?
  [[ "$code" == 200 ]] && echo "sign-in renewed by claude auth status" >&2
fi
if [[ "$code" != 200 ]]; then
  echo "usage check got HTTP $code: $(head -c 200 "$body")" >&2
  exit 22
fi
cat "$body"

# Sourced by ping.sh and usage.sh. Sets CLAUDE to the Claude Code CLI and
# CLAUDE_PATH to a minimal PATH that can run it.
#
# The menu bar app starts scripts with almost no environment, so the usual shell
# PATH isn't there. CLAUDE_BIN in ping.conf wins; otherwise this looks in the
# common install locations, then asks a login shell.
if [[ -n "$CLAUDE_BIN" ]]; then
  CLAUDE="${CLAUDE_BIN/#\~/$HOME}"
else
  CLAUDE=""
  for c in "$HOME/.local/bin/claude" "$HOME/.claude/local/claude" \
           /opt/homebrew/bin/claude /usr/local/bin/claude; do
    if [[ -x "$c" ]]; then CLAUDE="$c"; break; fi
  done
  if [[ -z "$CLAUDE" ]]; then
    CLAUDE=$(/bin/zsh -lc 'command -v claude' 2>/dev/null)
  fi
fi
if [[ -z "$CLAUDE" || ! -x "$CLAUDE" ]]; then
  echo "Claude Code CLI not found. Install it, or set CLAUDE_BIN in ping.conf." >&2
  return 127 2>/dev/null || exit 127
fi
# npm and Homebrew installs are a script that needs `node`, which normally sits
# in the same folder (Homebrew, nvm, fnm, volta).
CLAUDE_PATH="${CLAUDE:h}:/usr/bin:/bin:/usr/sbin:/sbin"

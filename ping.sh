#!/bin/zsh
# Sends one tiny message with the Claude Code CLI to start a usage window.
# Used by the menu bar app; you can also run it by hand.
# Prints Claude's reply, appends it to ping.log, exits with claude's exit code.
DIR="${0:A:h}"
LOG="$DIR/ping.log"
source "$DIR/ping.conf"
if ! source "$DIR/find-claude.sh" 2>"$DIR/.find-claude.err"; then
  {
    echo "=== $(date '+%Y-%m-%d %H:%M:%S')  model=$MODEL effort=$EFFORT  ${PING_REASON:-manual}"
    cat "$DIR/.find-claude.err"
    echo "exit=127"
  } >> "$LOG"
  cat "$DIR/.find-claude.err"; rm -f "$DIR/.find-claude.err"
  exit 127
fi
rm -f "$DIR/.find-claude.err"

# Run from this folder so no project CLAUDE.md or settings get loaded.
cd "$DIR" || exit 1
# Clean environment: don't inherit variables from whatever started us (e.g. the
# Claude desktop app sets CLAUDE_CODE_ENTRYPOINT, which tags usage as desktop app).
reply=$(env -i HOME="$HOME" USER="$USER" LOGNAME="${LOGNAME:-$USER}" PATH="$CLAUDE_PATH" \
  LANG="${LANG:-en_US.UTF-8}" "$CLAUDE" -p "$PROMPT" --model "$MODEL" --effort "$EFFORT" \
  --tools "" --no-session-persistence --setting-sources user 2>&1)
code=$?
{
  echo "=== $(date '+%Y-%m-%d %H:%M:%S')  model=$MODEL effort=$EFFORT  ${PING_REASON:-manual}"
  echo "$reply"
  echo "exit=$code"
} >> "$LOG"
echo "$reply"
exit $code

#!/usr/bin/env bash
# SessionEnd hook: release this session's edit lock, then sync.
#
# This is the release half of the lock taken by edit-lock.sh, and it is what
# makes deferring cheap — instead of waiting up to six hours for the next timer
# slot, a deferred sync happens seconds after the last session stops editing.

CLAUDE_HOME="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LOCKDIR="${CLAUDE_HOME}/.sync-locks"

INPUT="$(cat)"
SESSION="$(printf '%s' "$INPUT" | sed -n 's/.*"session_id"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')"
SESSION="$(printf '%s' "$SESSION" | tr -c 'A-Za-z0-9._-' '_')"

[ -n "$SESSION" ] && rm -f "${LOCKDIR}/session-${SESSION}.edit" 2>/dev/null

# Detached, so ending a session never waits on git or the network. sync-skills.sh
# takes its own lock, so this racing the timer is harmless.
#
# setsid(1) does not exist on macOS, and the failure was invisible: the lock was
# released, `sync.log` got one "setsid: command not found" line, and the sync
# that is supposed to follow a session within seconds silently waited for the
# next 6-hour timer slot instead. The whole point of releasing the lock promptly
# is that a deferred sync then happens immediately, so this mattered.
#
# The portable equivalent is a subshell that backgrounds the job and exits: the
# child is reparented to init/launchd, and nohup makes it immune to the SIGHUP
# sent when the session's process group goes away.
LOG="${CLAUDE_HOME}/hooks/sync.log"
if command -v setsid >/dev/null 2>&1; then
  setsid "${CLAUDE_HOME}/scripts/sync-skills.sh" >>"$LOG" 2>&1 &
else
  ( nohup "${CLAUDE_HOME}/scripts/sync-skills.sh" >>"$LOG" 2>&1 & )
fi

exit 0

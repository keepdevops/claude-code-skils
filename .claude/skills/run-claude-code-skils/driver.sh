#!/usr/bin/env bash
# Sandboxed smoke harness for the claude-code-skils repo.
#
#   ./driver.sh              build a sandbox and run every check
#   ./driver.sh lint         skill frontmatter only (runs against the checkout)
#   ./driver.sh hooks        install-hooks merge + edit-lock/session-end lifecycle
#   ./driver.sh sync         sync-skills against a throwaway bare origin
#   ./driver.sh metrics      verify_metrics_generic.py + verify-metrics.sh
#   ./driver.sh reflect      reflect-batch.sh against a fixture transcript
#   ./driver.sh check        install.sh --check
#   ./driver.sh sandbox      build the sandbox, print its path, stop
#
# WHY A SANDBOX. Every script here resolves CLAUDE_HOME from its own parent
# directory and then writes to it: settings.json, .sync-locks/, reflect-state.json,
# and `git commit && git push`. Running them against the live checkout would edit
# the user's real Claude Code config and push to their real GitHub remote. So the
# harness copies the repo to a temp dir, gives it a bare local origin, and drives
# that. Nothing outside $SBX is written.
#
# Set SBX=<dir> to keep the sandbox for inspection; otherwise it is rebuilt each run.

set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
SBX="${SBX:-${TMPDIR:-/tmp}/ccs-driver}"
# TMPDIR carries a trailing slash on macOS; the scripts under test normalise their
# own paths with cd+pwd, so a doubled slash here makes every path assertion miss.
SBX="$(printf '%s' "$SBX" | sed 's|//*|/|g; s|/$||')"
CLAUDE="${SBX}/claude"

PASS=0; FAIL=0
ok()   { printf '  \033[32mok\033[0m   %s\n' "$*"; PASS=$((PASS+1)); }
bad()  { printf '  \033[31mFAIL\033[0m %s\n' "$*"; FAIL=$((FAIL+1)); }
note() { printf '  --   %s\n' "$*"; }
head_() { printf '\n\033[1m%s\033[0m\n' "$*"; }

# assert <label> <needle> -- <command...>   : command output must contain needle
assert() {
  local label="$1" needle="$2"; shift 3
  local out; out="$("$@" 2>&1)"
  case "$out" in
    *"$needle"*) ok "$label" ;;
    *) bad "$label"; printf '       wanted: %s\n' "$needle"
       printf '%s\n' "$out" | sed 's/^/       got:    /' | head -8 ;;
  esac
}

# ------------------------------------------------------------------ sandbox --

build_sandbox() {
  head_ "sandbox: ${SBX}"
  rm -rf "$SBX"; mkdir -p "$SBX"
  git init -q --bare "${SBX}/origin.git"
  mkdir -p "$CLAUDE"
  # -a not --delete: this is a fresh dir. .git excluded so the sandbox gets its
  # own history and can never push to the real remote.
  rsync -a --exclude .git "${REPO}/" "${CLAUDE}/"
  ln -s claude "${SBX}/.claude"          # verify-metrics.sh hardcodes $HOME/.claude
  (
    cd "$CLAUDE" || exit 1
    git init -q -b main .
    git remote add origin "${SBX}/origin.git"
    git -c user.email=driver@local -c user.name=driver commit -q --allow-empty -m base
    git add -A
    git -c user.email=driver@local -c user.name=driver commit -q -m seed
    git push -q -u origin main
  ) || { bad "sandbox build"; exit 1; }
  ok "sandbox built, bare origin at ${SBX}/origin.git"
  seed_fixtures
}

# Fixtures are seeded at build time, not by the target that uses them, so the
# by-hand recipes in SKILL.md work against a bare `driver.sh sandbox`.
seed_fixtures() {
  local P="${SBX}/proj/runs/r1" Q="${SBX}/proj/runs/r2"
  local FX="${SBX}/fixtures/projects/-Users-x-demo"
  mkdir -p "$P" "$Q" "$FX"
  # Two names, one series -> the failure the metric checker exists for.
  python3 -c "
import json,sys
rows=[{'step':i,'train/loss':2.0-i*0.1,'train/grad_norm':1.0+i*0.05,'grad_norm':1.0+i*0.05} for i in range(12)]
open(sys.argv[1],'w').write(''.join(json.dumps(r)+'\n' for r in rows))" "$P/metrics.jsonl"
  # No step-like key at all -> every panel plots against a constant.
  python3 -c "
import json,sys
open(sys.argv[1],'w').write(''.join(json.dumps({'train/loss':2.0-i*0.1})+'\n' for i in range(12)))" "$Q/metrics.jsonl"
  # Real transcripts have no space after the colon; reflect-batch greps literally.
  python3 -c "
import sys
rows=[]
for i in range(8):
    rows.append('{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"do thing %d\"}}' % i)
    rows.append('{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":\"ok\"}}')
open(sys.argv[1],'w').write('\n'.join(rows)+'\n')" "$FX/sess-0001.jsonl"
  touch -t 202501010000 "$FX/sess-0001.jsonl"   # older than reflect's QUIET_SECONDS
  ok "seeded metric runs under proj/ and a transcript under fixtures/"
}

need_sandbox() { [ -d "$CLAUDE/.git" ] || build_sandbox; }

# --------------------------------------------------------------------- lint --
#
# Runs against the real checkout: it only reads. Claude Code silently ignores a
# skill whose frontmatter name does not match its directory, which is invisible
# until someone notices the slash command is missing.

lint() {
  head_ "skill frontmatter"
  local n=0 f d name desc
  for f in "$REPO"/skills/*/SKILL.md "$REPO"/skills-disabled/*/SKILL.md; do
    [ -f "$f" ] || continue
    n=$((n+1))
    d="$(basename "$(dirname "$f")")"
    name="$(sed -n '/^---$/,/^---$/p' "$f" | sed -n 's/^name: *//p' | head -1)"
    desc="$(sed -n '/^---$/,/^---$/p' "$f" | sed -n 's/^description: *//p' | head -1)"
    [ -n "$name" ] || bad "$d: no 'name:' in frontmatter"
    [ -n "$desc" ] || bad "$d: no 'description:' in frontmatter"
    [ "$name" = "$d" ] || bad "$d: frontmatter name is '$name'"
  done
  for d in "$REPO"/skills/*/; do
    [ -f "${d}SKILL.md" ] || bad "$(basename "$d"): directory has no SKILL.md"
  done
  ok "${n} skill(s) have a well-formed name/description matching their directory"
  python3 -c "import json,sys; json.load(open(sys.argv[1]))" "$REPO/hooks/hooks.json" \
    && ok "hooks/hooks.json is valid JSON" || bad "hooks/hooks.json is not valid JSON"
}

# -------------------------------------------------------------------- hooks --

hooks() {
  need_sandbox
  head_ "hook registration"
  assert "install-hooks --dry-run expands {{CLAUDE_HOME}}" "${CLAUDE}/hooks/edit-lock.sh" \
    -- bash "$CLAUDE/scripts/install-hooks.sh" --dry-run
  assert "--dry-run writes nothing" "writing nothing" \
    -- bash "$CLAUDE/scripts/install-hooks.sh" --dry-run
  assert "merge registers PreToolUse" "registered PreToolUse[Edit|Write|NotebookEdit]" \
    -- bash "$CLAUDE/scripts/install-hooks.sh"
  assert "merge is idempotent" "already matches hooks.json" \
    -- bash "$CLAUDE/scripts/install-hooks.sh"
  python3 -c "import json,sys; d=json.load(open(sys.argv[1])); assert 'SessionEnd' in d['hooks']" \
    "$CLAUDE/settings.json" && ok "settings.json parses with a SessionEnd entry" \
    || bad "settings.json is missing SessionEnd"

  head_ "edit lock lifecycle"
  printf '{"session_id":"drv-1","tool_name":"Edit"}' | bash "$CLAUDE/hooks/edit-lock.sh"
  [ -f "$CLAUDE/.sync-locks/session-drv-1.edit" ] \
    && ok "edit-lock.sh took session-drv-1.edit" || bad "edit-lock.sh took no lock"
  # A session id with path separators must not escape the lock directory.
  printf '{"session_id":"../../pwn"}' | bash "$CLAUDE/hooks/edit-lock.sh"
  [ -e "${SBX}/pwn" ] && bad "edit-lock.sh wrote outside .sync-locks" \
    || ok "edit-lock.sh sanitises a traversal in session_id"
  # The traversal probe above left a second lock behind. Drop every lock but
  # drv-1's, or the sync that session-end spawns correctly defers instead of
  # running, and this reads as a broken detach.
  find "$CLAUDE/.sync-locks" -name 'session-*.edit' ! -name 'session-drv-1.edit' \
    -exec rm -f {} + 2>/dev/null
  rm -f "$CLAUDE/hooks/sync.log"
  printf '{"session_id":"drv-1"}' | bash "$CLAUDE/hooks/session-end.sh" >/dev/null 2>&1
  [ -f "$CLAUDE/.sync-locks/session-drv-1.edit" ] \
    && bad "session-end.sh left the lock behind" || ok "session-end.sh released the lock"

  # The whole point of releasing the lock is that a sync follows within seconds.
  # It is detached, so poll rather than assume. The tree is clean here, so the
  # quiescence gate does not apply and this lands almost immediately.
  local waited=0
  while [ "$waited" -lt 15 ]; do
    grep -q 'up to date with origin/main\|no local changes' "$CLAUDE/hooks/sync.log" 2>/dev/null && break
    sleep 1; waited=$((waited+1))
  done
  if grep -q 'up to date with origin/main\|no local changes' "$CLAUDE/hooks/sync.log" 2>/dev/null; then
    ok "session-end.sh detached a follow-up sync that ran (${waited}s)"
  else
    bad "session-end.sh spawned no working sync within 15s"
    sed 's/^/       /' "$CLAUDE/hooks/sync.log" 2>/dev/null | head -4
  fi
  grep -q 'command not found' "$CLAUDE/hooks/sync.log" 2>/dev/null \
    && bad "session-end.sh hit a missing command: $(grep -m1 'command not found' "$CLAUDE/hooks/sync.log")" \
    || ok "session-end.sh used no command this host lacks"
  rm -f "$CLAUDE/.sync-locks"/session-*.edit
}

# --------------------------------------------------------------------- sync --

sync() {
  need_sandbox
  head_ "sync-skills against the throwaway origin"
  local run=(env GIT_AUTHOR_NAME=driver GIT_AUTHOR_EMAIL=driver@local
             GIT_COMMITTER_NAME=driver GIT_COMMITTER_EMAIL=driver@local
             QUIET_SECONDS=0 bash "$CLAUDE/scripts/sync-skills.sh")

  printf '\n<!-- driver smoke %s -->\n' "$(date -u +%FT%TZ)" >> "$CLAUDE/skills/tldr/SKILL.md"
  printf '{"session_id":"drv-hold"}' | bash "$CLAUDE/hooks/edit-lock.sh"
  assert "defers while a session holds an edit lock" "1 session(s) currently editing" -- "${run[@]}"
  rm -f "$CLAUDE/.sync-locks/session-drv-hold.edit"

  # One run does both; asserting them separately would push an empty second time.
  local out; out="$("${run[@]}" 2>&1)"
  case "$out" in *"committed 1 file(s): skills"*) ok "commits the change" ;;
    *) bad "commits the change"; printf '%s\n' "$out" | sed 's/^/       /' ;; esac
  case "$out" in *"pushed to origin/main"*) ok "pushes to origin/main" ;;
    *) bad "pushes to origin/main"; printf '%s\n' "$out" | sed 's/^/       /' ;; esac
  git -C "${SBX}/origin.git" log --oneline -1 | grep -q '^[0-9a-f]* sync: 1 file' \
    && ok "the commit landed on the bare origin" || bad "origin has no sync commit"
  assert "second run is a no-op" "no local changes" -- "${run[@]}"

  head_ "sync refuses to act on a broken tree"
  git -C "$CLAUDE" checkout -q --detach HEAD
  assert "stops on detached HEAD" "not on a branch" -- "${run[@]}"
  git -C "$CLAUDE" checkout -q main
}

# ------------------------------------------------------------------ metrics --

metrics() {
  need_sandbox
  head_ "metric verification"
  local P="${SBX}/proj/runs/r1" Q="${SBX}/proj/runs/r2"
  assert "catches two names for one series" "are bit-identical across 12 points" \
    -- python3 "$CLAUDE/hooks/verify_metrics_generic.py" "$P/metrics.jsonl"
  assert "catches a missing x-axis" "no usable x-axis" \
    -- python3 "$CLAUDE/hooks/verify_metrics_generic.py" "$Q/metrics.jsonl"
  python3 "$CLAUDE/hooks/verify_metrics_generic.py" "$P/metrics.jsonl" >/dev/null 2>&1
  [ $? -eq 1 ] && ok "exits 1 on a finding" || bad "did not exit 1 on a finding"

  head_ "verify-metrics.sh end to end"
  local out
  out="$(HOME="$SBX" CLAUDE_PROJECT_DIR="${SBX}/proj" bash "$CLAUDE/hooks/verify-metrics.sh" </dev/null 2>&1)"
  case "$out" in
    *"mapfile: command not found"*)
      bad "verify-metrics.sh needs bash 4+ (mapfile); this host has $(bash --version | sed -n '1s/.*version \([0-9.]*\).*/\1/p')"
      note "it still emits a 'metrics did not check out' verdict with an EMPTY body — a false alarm"
      note "it is not registered in hooks/hooks.json, so nothing fires it today" ;;
    *"are bit-identical"*) ok "reported the seeded finding through the hook envelope" ;;
    *) bad "unexpected output"; printf '%s\n' "$out" | sed 's/^/       /' | head -6 ;;
  esac
}

# ------------------------------------------------------------------ reflect --

reflect() {
  need_sandbox
  head_ "reflect-batch against a fixture transcript"
  local ST="${SBX}/fixtures/state.json"
  local run=(env REFLECT_PROJECTS="${SBX}/fixtures/projects" REFLECT_STATE="$ST"
             bash "$CLAUDE/scripts/reflect-batch.sh")
  assert "sees the unreflected session" "1 session(s) to reflect" -- "${run[@]}" --dry-run
  assert "dry run changes no state" "nothing invoked, state unchanged" -- "${run[@]}" --dry-run
  assert "--status summarises" "recorded sessions: 0" -- "${run[@]}" --status

  local out; out="$("${run[@]}" --mark-seen 2>&1)"
  case "$out" in
    *"flock: command not found"*)
      bad "reflect-batch needs flock(1), absent on macOS"
      note "every run and --mark-seen then reports 'another reflect pass is already running' and does nothing" ;;
    *) grep -q '"sess-0001"' "$ST" && ok "--mark-seen recorded the session" \
         || bad "--mark-seen recorded nothing" ;;
  esac
  # Re-scanning exercises prefix_sha on the read side: the digest recorded by
  # --mark-seen must match the one recomputed here, or the session looks changed
  # and comes back forever. This is what catches a sha256sum/shasum mismatch.
  assert "a marked session is not re-offered" "no unreflected sessions" -- "${run[@]}" --dry-run

  # The digest is the staleness check. An empty or short one silently disables it
  # for that session forever, so assert the shape, not just that something landed.
  local got; got="$(jq -r '.sessions["sess-0001"].prefix_sha256 // ""' "$ST")"
  case "$got" in
    [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]*)
      [ "${#got}" -eq 64 ] && ok "recorded a full 64-hex digest" \
        || bad "digest is ${#got} chars, not 64: ${got}" ;;
    *) bad "recorded digest is empty or not hex: '${got}'" ;;
  esac

  # macOS has shasum, Linux has sha256sum, and this state file syncs between
  # them — so the two must agree or every session looks changed on the other host.
  if command -v sha256sum >/dev/null 2>&1 && command -v shasum >/dev/null 2>&1; then
    local a b
    a="$(head -n 16 "${SBX}/fixtures/projects/-Users-x-demo/sess-0001.jsonl" | sha256sum | cut -d' ' -f1)"
    b="$(head -n 16 "${SBX}/fixtures/projects/-Users-x-demo/sess-0001.jsonl" | shasum -a 256 | cut -d' ' -f1)"
    [ "$a" = "$b" ] && [ "$a" = "$got" ] \
      && ok "sha256sum and shasum agree, and match what was recorded" \
      || bad "hasher disagreement: sha256sum=${a} shasum=${b} recorded=${got}"
  else
    note "only one sha256 tool on this host; cross-tool agreement not checked"
  fi

  # A hasher that fails must stop the pass loudly, not record an empty digest.
  local shim; shim="${SBX}/brokenbin"
  mkdir -p "$shim"; printf '#!/bin/sh\nexit 127\n' > "${shim}/sha256sum"
  chmod +x "${shim}/sha256sum"
  local st2="${SBX}/fixtures/state-broken.json"; rm -f "$st2"
  local out2
  out2="$(PATH="${shim}:$PATH" REFLECT_PROJECTS="${SBX}/fixtures/projects" REFLECT_STATE="$st2" \
          bash "$CLAUDE/scripts/reflect-batch.sh" --mark-seen 2>&1)"
  local rc=$?
  case "$out2" in
    *"refusing to record"*) [ "$rc" -ne 0 ] && ok "a broken hasher fails the pass loudly (exit ${rc})" \
                              || bad "reported the hash failure but still exited 0" ;;
    *) bad "a broken hasher did not stop the pass"; printf '%s\n' "$out2" | sed 's/^/       /' | head -4 ;;
  esac
  [ "$(jq -c '.sessions' "$st2" 2>/dev/null)" = "{}" ] \
    && ok "nothing was recorded when hashing failed" \
    || bad "recorded state despite a hash failure: $(jq -c '.sessions' "$st2" 2>/dev/null)"
}

# -------------------------------------------------------------------- check --

check() {
  need_sandbox
  head_ "install.sh --check"
  # CLAUDE_CONFIG_DIR must equal the checkout or install.sh stops at a tty prompt.
  assert "reports the sandbox remote" "${SBX}/origin.git" \
    -- env CLAUDE_CONFIG_DIR="$CLAUDE" bash "$CLAUDE/install.sh" --check
  assert "reports the hook merge state" "already matches hooks.json" \
    -- env CLAUDE_CONFIG_DIR="$CLAUDE" bash "$CLAUDE/install.sh" --check
}

# --------------------------------------------------------------------- main --

case "${1:-all}" in
  sandbox) build_sandbox; printf '\n%s\n' "$SBX"; exit 0 ;;
  lint)    lint ;;
  hooks)   hooks ;;
  sync)    sync ;;
  metrics) metrics ;;
  reflect) reflect ;;
  check)   check ;;
  all)     build_sandbox; lint; hooks; sync; metrics; reflect; check ;;
  *)       printf 'unknown target: %s\n' "$1" >&2; exit 2 ;;
esac

printf '\n\033[1m%d passed, %d failed\033[0m  (sandbox: %s)\n' "$PASS" "$FAIL" "$SBX"
[ "$FAIL" -eq 0 ]

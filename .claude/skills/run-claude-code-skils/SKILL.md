---
name: run-claude-code-skils
description: Build, run, test, and drive the claude-code-skils repo — the skills, the install.sh front door, the sync timer, and the Claude Code hooks. Use when asked to run or smoke-test this repo, verify a hook or skill change, exercise sync-skills.sh, install-hooks.sh, reflect-batch.sh or the metric verifier, or check that a change here actually works before committing.
---

There is no server and no UI here: the "app" is a set of bash scripts plus a
tree of Claude Code skills that install into `~/.claude`. Drive it with
`.claude/skills/run-claude-code-skils/driver.sh`, which builds a throwaway
sandbox and runs the real scripts inside it.

All paths below are relative to the repo root.

## Why a sandbox, and why you must not skip it

Every script in `scripts/` and `hooks/` resolves `CLAUDE_HOME` from its own
parent directory and then **writes to it**: `settings.json`, `.sync-locks/`,
`reflect-state.json`, and `git commit && git push origin main`. Running any of
them against the checkout edits the user's live Claude Code config and pushes to
their real GitHub remote.

`driver.sh` `rsync`s the repo to a temp dir, gives it its own `git init` history
and a **bare local origin**, and drives that copy. Nothing outside `$SBX` is
written. Never run `scripts/sync-skills.sh` or `scripts/install-hooks.sh`
directly to "test" a change.

## Prerequisites

Nothing was installed to make this run. Verified present on this host
(macOS 15, Darwin 25.6.0):

```bash
git --version && python3 --version && jq --version && rsync --version | head -1
```

`bash` is only ever invoked as `#!/usr/bin/env bash`; this host has 3.2.57 and
two scripts assume newer — see Gotchas.

There is no build step, no package manager, no lockfile. `install.sh` says so
explicitly: skills need no installation — Claude Code reads them from
`~/.claude/skills` the moment they are on disk.

## Run (agent path)

```bash
./.claude/skills/run-claude-code-skils/driver.sh
```

Full run on this host: **35 passed, 0 failed** in about 3 seconds. Exit status
is 0 only when every check passes.

Targets, each runnable alone (each builds the sandbox first if there isn't one):

| target | what it drives |
|---|---|
| `all` (default) | everything below, in order |
| `lint` | `skills/*/SKILL.md` + `skills-disabled/*/SKILL.md` frontmatter, and `hooks/hooks.json` parses. Reads the real checkout; writes nothing. |
| `hooks` | `scripts/install-hooks.sh` `--dry-run` → merge → idempotent re-merge; then `hooks/edit-lock.sh` takes a lock (including a `../../` traversal in `session_id`) and `hooks/session-end.sh` releases it |
| `sync` | `scripts/sync-skills.sh`: defers under an edit lock, commits, pushes to the bare origin, no-ops on a second run, refuses on detached HEAD |
| `metrics` | `hooks/verify_metrics_generic.py` against two seeded bad runs, then `hooks/verify-metrics.sh` end to end |
| `reflect` | `scripts/reflect-batch.sh` `--dry-run` / `--status` / `--mark-seen` against a fixture transcript |
| `check` | `install.sh --check` |
| `sandbox` | build the sandbox, print its path, stop |

Keep a sandbox around to poke at by hand. `sandbox` gives you the copied repo,
the bare origin, and the seeded fixtures — but no `settings.json` or
`.sync-locks/` until something creates them, so run a target too:

```bash
SBX=/tmp/ccs ./.claude/skills/run-claude-code-skils/driver.sh sandbox
SBX=/tmp/ccs ./.claude/skills/run-claude-code-skils/driver.sh hooks
ls /tmp/ccs/claude/settings.json /tmp/ccs/proj/runs/r1 /tmp/ccs/fixtures/projects/*
git -C /tmp/ccs/origin.git log --oneline
```

The sandbox defaults to `$TMPDIR/ccs-driver` and is **rebuilt from scratch** by
`sandbox` and by a full run, so nothing accumulates between runs. Every target
other than `sandbox` reuses an existing sandbox and builds one only if none is
there.

### Driving one script by hand

`sync-skills.sh` waits `QUIET_SECONDS` (default 120) for the working tree to
stop moving. Set it to 0 or you will sit there for two minutes:

```bash
SBX=/tmp/ccs ./.claude/skills/run-claude-code-skils/driver.sh sandbox
echo x >> /tmp/ccs/claude/skills/tldr/SKILL.md
QUIET_SECONDS=0 bash /tmp/ccs/claude/scripts/sync-skills.sh
```

The hooks read JSON on stdin and will hang forever waiting for it if you forget:

```bash
printf '{"session_id":"drv-1","tool_name":"Edit"}' | bash /tmp/ccs/claude/hooks/edit-lock.sh
```

`reflect-batch.sh` takes `REFLECT_PROJECTS` and `REFLECT_STATE` overrides — that
is the whole reason it can be tested without reading real transcripts. The
sandbox seeds a fixture transcript at build time, so this works immediately:

```bash
REFLECT_PROJECTS=/tmp/ccs/fixtures/projects REFLECT_STATE=/tmp/ccs/fixtures/state.json \
  bash /tmp/ccs/claude/scripts/reflect-batch.sh --dry-run
```

## Run (human path)

```bash
CLAUDE_CONFIG_DIR="$PWD" ./install.sh --check
```

Read-only: sync timer, reflect timer, hook merge state, remote, branch. On this
machine it reports `sync: not installed` and `reflect: not installed`.

`CLAUDE_CONFIG_DIR="$PWD"` is not optional here — see the prompt gotcha below.
Bare `./install.sh --check` from this checkout gets as far as
`Continue anyway? [y/N] ./install.sh: line 61: /dev/tty: Device not configured`
and prints `Stopped.` with exit 0.

`./install.sh` with no argument and `./install.sh --uninstall` are **not** smoke
tests — the first registers a launchd/systemd job that commits and pushes this
repo every 6 hours, the second tears down whatever is installed. Neither was run
while writing this skill, and neither belongs in a verification pass.

## Test

There is no test suite. `driver.sh` is it.

## Gotchas

- **This checkout is not at `~/.claude`.** It lives at `~/claude-code-skils`, so
  Claude Code does not load these skills as-is — `install.sh` warns about exactly
  this and offers `ln -s <checkout>/skills ~/.claude/skills`. A skill edit here
  changes nothing in a live session until that symlink exists.
- **`.gitignore` is an allowlist (`/*` then `!/…`), so any new top-level path is
  invisible to git by default.** This skill lives in a dotdir and needed an
  explicit `!/.claude/` + `/.claude/*` + `!/.claude/skills/` stanza added to
  `.gitignore` before `git status` would even see it. Add anything new to that
  allowlist or `sync-skills.sh` will happily push without it, forever.
- **Detaching a background job here must not assume `setsid`.** It does not
  exist on Darwin, and `hooks/session-end.sh` used it — releasing the lock but
  never spawning the sync, so the "sync seconds after the last session ends"
  design silently degraded to the 6-hour timer, with one
  `setsid: command not found` line in `sync.log` as the only trace. It now falls
  back to `( nohup … & )`, which reparents to launchd. The driver polls
  `sync.log` and asserts the sync actually ran (~1s).
- **Two bash-4/GNU assumptions used to break this repo on macOS. Both are fixed;
  do not reintroduce them.** `hooks/verify-metrics.sh` used `mapfile` (bash 4+,
  and `/bin/bash` here is 3.2.57 with no newer bash on the box) plus GNU
  `find -newermt`; `scripts/reflect-batch.sh` called `flock(1)`, which Darwin
  does not have. Both now use the portable idiom already in `sync-skills.sh` —
  a `stat -c %Y || stat -f %m` fallback for mtimes, and an atomic `mkdir` lock
  with a staleness timeout when `flock` is missing. The driver's `metrics` and
  `reflect` targets assert the fixed behaviour.
- **In bash 3.2 under `set -u`, an empty array is an *unset* variable.**
  `${#fresh[@]}` on no matches is itself an error, which is how the old
  `verify-metrics.sh` fell through to its error branch and emitted a
  `"metric verification found problems"` verdict with an **empty** body — a
  false alarm on every training run. It now counts matches in a separate integer.
  Any new array in these scripts needs the same treatment.
- **`reflect-batch.sh` hashes with `sha256sum` *or* `shasum -a 256`.** macOS
  normally has only the latter (this host is unusual in having `/sbin/sha256sum`).
  They produce identical digests, which matters because `reflect-state.json`
  syncs between machines — a digest mismatch would make every session look
  changed on the other host. The driver asserts the two agree.
- **A command substitution swallows `fail()`.** `prefix_sha` is always called as
  `$(prefix_sha …)`, and an `exit` inside that subshell does not stop the script:
  the old code recorded an **empty** digest and sailed on, which permanently
  disabled the staleness check for that session (the `[ -n "$known_sha" ]` guard
  downstream reads empty as "nothing recorded"). `prefix_sha` now returns
  non-zero and every caller checks. Same trap applied to the two
  `printf … | while read` record loops — a pipeline runs the loop in a subshell,
  so `fail()` inside it could not stop the pass, and the tally was printed from a
  precomputed count regardless of what was actually written. Both now read from
  a heredoc and count real successes.
- **`hooks/verify-metrics.sh` is still not registered.** Only `PreToolUse`
  (`edit-lock.sh`) and `SessionEnd` (`session-end.sh`) are under the `hooks` key
  in `hooks/hooks.json`, so nothing fires the metric verifier today. It works
  when invoked directly; wiring it up is a separate decision.
- **`grep -c '"type":"user"'` in `reflect-batch.sh` is a literal match with no
  space after the colon.** A fixture transcript built with `json.dumps` gets
  `"type": "user"`, matches zero turns, and is classified `too-short` — which
  looks like a working scan finding nothing. The driver builds its fixture with
  raw strings for this reason.
- **`install.sh --check` prompts before it checks.** The "am I at `~/.claude`?"
  block runs before the `--check` branch, and answers `n` when there is no tty —
  printing "Stopped." and exiting 0 with no status at all. Pass
  `CLAUDE_CONFIG_DIR=<checkout>` to suppress it, which is what the driver does.
- **`edit-lock.sh` parses `session_id` with `sed`, not a JSON parser** — a
  deliberate speed choice, and it does sanitise the value with
  `tr -c 'A-Za-z0-9._-' '_'`. The driver asserts the traversal case
  (`"session_id":"../../pwn"`) because that sanitiser is the only thing standing
  between hook input and an arbitrary write.
- **`$TMPDIR` has a trailing slash on macOS**, and the scripts under test
  normalise their own paths with `cd && pwd`. Any path assertion built from a raw
  `$TMPDIR` misses by a doubled slash; the driver collapses it up front.

## Troubleshooting

- **`ERROR: no transcripts directory at <path>/projects`**: `reflect-batch.sh`
  needs `projects/*/*.jsonl` under `CLAUDE_HOME`. The sandbox has none. Point it
  at the driver's fixture with `REFLECT_PROJECTS=` instead.
- **`reflect-batch.sh` prints "another reflect pass is already running" on a
  clean machine**: a leftover `.sync-locks/reflect.lock.d` from a killed pass.
  It self-clears after `LOCK_STALE_AFTER` (3600s, overridable); `rmdir
  <sandbox>/claude/.sync-locks/reflect.lock.d` to reclaim it now. Before the
  portability fix this same message meant "`flock` is missing" and never cleared.
- **`sync-skills.sh` prints "N session(s) currently editing; deferring"**: a
  stale `.sync-locks/session-*.edit` from an earlier run. They expire after
  `STALE_AFTER` (900s); `rm -f <sandbox>/claude/.sync-locks/session-*.edit` to
  clear them now.
- **`sync-skills.sh` prints "edit in progress … waiting for it to settle" and
  sits there**: the quiescence gate. `QUIET_SECONDS=0` for an interactive run.
- **`verify-metrics.sh` exits 0 with no output**: no `metrics.jsonl` under
  `CLAUDE_PROJECT_DIR` was modified within `FRESH_SECONDS` (600). That is the
  correct quiet path — the hook keys off a *recent* run, not the command text.
  `touch` a fixture's `metrics.jsonl` to make it fire.
- **`mapfile: command not found` / `fresh: unbound variable` from
  `verify-metrics.sh`**: the bash 3.2 bug, fixed. If you see it again, someone
  reintroduced a bash 4 builtin.

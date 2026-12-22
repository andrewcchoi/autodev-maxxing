#!/usr/bin/env bash
# entrypoint.sh self_delete: posts one "## Trace" comment, then deletes, whatever else fails.
source "$(dirname "$0")/lib.sh"
mk_stubs
EP="$RUNNER/entrypoint.sh"
FNS=$(extract_fn "$EP" scrub log jqs upload_transcripts post_trace self_delete)
for f in scrub log jqs upload_transcripts post_trace self_delete; do
  assert_true "extracted $f" grep -q "^$f() *{" <<<"$FNS"
done

exec 2>>"$TMP/stderr"   # log() tees to stderr; keep the report readable

# Each case runs in a fresh subshell with its own state dir and stub log.
# Usage: run_case <name> [VAR=value ...] -- <commands using self_delete>
new_case() {
  C="$TMP/$1"; mkdir -p "$C/state" "$C/cfg"
  export STUB_LOG="$C/stub.log"; : >"$STUB_LOG"
  STATE="$C/state"; LOG="$STATE/session.log"
  ISSUE=7; REPO=o/r; RG=rg; CG=cg-1; RUN_ID=abc123
  TRACE_SH="$RUNNER/trace.sh"; TRACE_TIMEOUT=5; DELETE_WAIT=0
  TRACE_POSTED=0; SELF_DELETE_RAN=0
  export CLAUDE_CONFIG_DIR="$C/cfg"
  echo '{"run_id":"abc123","azure":{"resource_group":"rg","container_group":"cg-1"}}' >"$STATE/spec.json"
  eval "$FNS"
}
comments() { find "$C" -maxdepth 1 -name 'comment.*' | wc -l; }
deleted()  { grep -c '^az container delete' "$STUB_LOG"; }
first_comment() { cat "$C/comment.1" 2>/dev/null; }

( new_case normal
  self_delete; rc=$?
  assert_eq "normal: rc 0" 0 "$rc"
  assert_eq "normal: one comment" 1 "$(comments)"
  assert_eq "normal: comment starts with ## Trace" "## Trace" "$(first_comment | head -1)"
  assert_contains "normal: comment goes to the run issue" "$(cat "$STUB_LOG")" "gh issue comment 7 --repo o/r"
  assert_eq "normal: deleted once" 1 "$(deleted)"
  assert_true "normal: trace before delete" test "$(grep -n '^gh issue comment' "$STUB_LOG" | cut -d: -f1)" -lt "$(grep -n '^az container delete' "$STUB_LOG" | cut -d: -f1)"
)
( new_case twice
  self_delete; self_delete
  assert_eq "twice: still one comment" 1 "$(comments)"
)
( new_case trace_fails
  printf '#!/bin/sh\nexit 1\n' >"$C/bad.sh"; chmod +x "$C/bad.sh"; TRACE_SH="$C/bad.sh"
  self_delete; rc=$?
  assert_eq "trace fails: rc 0" 0 "$rc"
  assert_eq "trace fails: fallback comment posted" "## Trace" "$(first_comment | head -1)"
  assert_contains "trace fails: warn logged" "$(cat "$LOG")" "warn:"
  assert_eq "trace fails: still deleted" 1 "$(deleted)"
)
( new_case trace_hangs
  printf '#!/bin/sh\nsleep 30\n' >"$C/slow.sh"; chmod +x "$C/slow.sh"; TRACE_SH="$C/slow.sh"; TRACE_TIMEOUT=1
  start=$(date +%s); self_delete; took=$(( $(date +%s) - start ))
  assert_true "trace hangs: bounded by the timeout (took ${took}s)" test "$took" -lt 10
  assert_eq "trace hangs: fallback comment posted" "## Trace" "$(first_comment | head -1)"
  assert_eq "trace hangs: still deleted" 1 "$(deleted)"
)
( new_case trace_missing
  TRACE_SH="$C/nope.sh"
  self_delete
  assert_eq "trace missing: still deleted" 1 "$(deleted)"
)
( new_case gh_fails
  export GH_FAIL=1
  self_delete; rc=$?
  assert_eq "gh fails: rc 0" 0 "$rc"
  assert_contains "gh fails: warn logged" "$(cat "$LOG")" "warn:"
  assert_eq "gh fails: still deleted" 1 "$(deleted)"
)
( new_case login_fails
  export AZ_FAIL_LOGIN=1
  self_delete; rc=$?
  assert_eq "login fails: rc 0" 0 "$rc"
  assert_eq "login fails: trace still posted" 1 "$(comments)"
  assert_eq "login fails: no delete attempted" 0 "$(deleted)"
  assert_contains "login fails: warn logged" "$(cat "$LOG")" "warn: MI login failed"
)
( new_case no_self_delete
  export AUTODEV_NO_SELF_DELETE=1
  self_delete
  assert_eq "NO_SELF_DELETE: trace posted" 1 "$(comments)"
  assert_eq "NO_SELF_DELETE: no delete" 0 "$(deleted)"
)
( new_case no_issue
  ISSUE=""
  self_delete
  assert_eq "no issue: no comment" 0 "$(comments)"
  assert_contains "no issue: warn logged" "$(cat "$LOG")" "warn:"
  assert_eq "no issue: still deleted" 1 "$(deleted)"
)
( new_case secret_in_trace
  export GH_TOKEN="tok$(printf 'q%.0s' {1..30})"
  printf '#!/bin/sh\necho "## Trace"\necho "leak %s"\n' "$GH_TOKEN" >"$C/leak.sh"; chmod +x "$C/leak.sh"; TRACE_SH="$C/leak.sh"
  self_delete
  assert_not_contains "trace body is scrubbed before posting" "$(first_comment)" "$GH_TOKEN"
)

# Every path that ends the run reaches self_delete.
fl=$(extract_fn "$EP" force_land)
assert_contains "force_land calls self_delete" "$fl" "self_delete"
assert_true "TERM trap force-lands" grep -qE "^trap '.*force_land' TERM" "$EP"
assert_true "INT trap force-lands" grep -qE "^trap '.*force_land' INT" "$EP"
assert_true "DONE tail calls self_delete" bash -c "sed -n '/^set_phase DONE/,\$p' '$EP' | grep -q '^self_delete'"
assert_true "TRACE_SH points at the installed trace.sh" grep -qE 'TRACE_SH=/opt/autodev/trace\.sh' "$EP"
finish

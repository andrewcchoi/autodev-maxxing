#!/usr/bin/env bash
# One runner per container, and the agent's environment carries neither the spec nor the token
# (run a9af34: a test eval'd the entrypoint inside a live run and started a second runner).
# shellcheck disable=SC2034  # run_claude, extracted below, reads these
source "$(dirname "$0")/lib.sh"
mk_stubs
EP="$RUNNER/entrypoint.sh"
RG="$RUNNER/repo-guard.sh"

# ── already_running ──
eval "$(extract_fn "$EP" already_running)"
assert_true "already_running extracted" test -n "$(declare -F already_running)"
S="$TMP/state"; mkdir -p "$S"
if already_running "$S"; then fail "no main.pid: not running"; else pass "no main.pid: not running"; fi
echo $$ >"$S/main.pid"
if already_running "$S"; then fail "our own pid is not another runner"; else pass "our own pid is not another runner"; fi
bash -c 'exit 0' & dead=$!; wait "$dead"; echo "$dead" >"$S/main.pid"
if already_running "$S"; then fail "a dead pid is not a runner"; else pass "a dead pid is not a runner"; fi
sleep 30 & other=$!; echo "$other" >"$S/main.pid"
if already_running "$S"; then fail "a reused pid running something else is not a runner"; else pass "a reused pid running something else is not a runner"; fi
kill "$other" 2>/dev/null
mkdir -p "$TMP/fake"; printf 'sleep 30\n' >"$TMP/fake/entrypoint.sh"
bash "$TMP/fake/entrypoint.sh" & live=$!; sleep 0.2; echo "$live" >"$S/main.pid"
assert_true "a live entrypoint holding main.pid is a runner" already_running "$S"

# ── the lock comes before anything writes to $STATE ──
lock=$(grep -n '^if already_running "\$STATE"' "$EP" | head -1); lock=${lock%%:*}
first_write=$(grep -nE '^(mkdir -p "\$STATE"|: >"\$STATE/)' "$EP" | head -1); first_write=${first_write%%:*}
pid_write=$(grep -n '^echo \$\$ >"\$STATE/main.pid"' "$EP" | head -1); pid_write=${pid_write%%:*}
events_reset=$(grep -n '^: >"\$STATE/events.jsonl"' "$EP" | head -1); events_reset=${events_reset%%:*}
assert_true "the lock is checked before the first write to STATE" test -n "$lock" -a "${lock:-0}" -lt "${first_write:-0}"
assert_true "main.pid is written before the event log is reset" test -n "$pid_write" -a "${pid_write:-0}" -lt "${events_reset:-0}"

# ── a second copy of the real entrypoint leaves a live run alone ──
# A copy whose home is a temp dir, so even a broken lock could only touch files the test made.
H="$TMP/home"; mkdir -p "$H/state"
sed "s#^readonly HOME_DIR=.*#readonly HOME_DIR=$H#" "$EP" >"$TMP/fake/entrypoint.sh"
printf '{"kind":"live"}\n' >"$H/state/events.jsonl"
echo "$live" >"$H/state/main.pid"
: >"$STUB_LOG"
AUTODEV_SPEC=e30= GH_TOKEN=fake-token bash "$TMP/fake/entrypoint.sh" >"$TMP/second.out" 2>&1; rc=$?
assert_eq "a second runner exits 0" 0 "$rc"
assert_contains "it says why" "$(cat "$TMP/second.out")" "already running"
assert_eq "the live run's event log is untouched" '{"kind":"live"}' "$(cat "$H/state/events.jsonl")"
assert_eq "the live run's main.pid is untouched" "$live" "$(cat "$H/state/main.pid")"
assert_true "no spec or token file written" test ! -e "$H/state/spec.json" -a ! -e "$H/state/gh_token"
assert_eq "no gh, az or claude call made" "" "$(cat "$STUB_LOG")"
kill "$live" 2>/dev/null

# ── the agent's environment ──
STATE="$TMP/rc"; LOG="$STATE/session.log"; mkdir -p "$STATE"
BUDGET=10; SPENT=0; PLUGIN_ARGS=(); SESSION=""; FAIL_REASON=""
write_status() { :; }
log() { echo "$*" >>"$LOG"; }
eval "$(extract_fn "$EP" save_claude_out run_claude)"
: >"$STUB_LOG"
GH_TOKEN=fake-token AUTODEV_SPEC=e30= AUTODEV_TRANSCRIPTS_SAS=sig=x run_claude "do it"
assert_contains "claude starts without GH_TOKEN" "$(cat "$STUB_LOG")" "GH_TOKEN=unset"
assert_contains "claude starts without AUTODEV_SPEC" "$(cat "$STUB_LOG")" "AUTODEV_SPEC=unset"
assert_true "the entrypoint unsets AUTODEV_SPEC once decoded" grep -q '^unset AUTODEV_SPEC' "$EP"
assert_contains "claude starts without the transcripts SAS" "$(cat "$STUB_LOG")" "AUTODEV_TRANSCRIPTS_SAS=unset"
assert_true "the entrypoint keeps the SAS unexported" grep -q '^TRANSCRIPTS_SAS=\${AUTODEV_TRANSCRIPTS_SAS:-}; unset AUTODEV_TRANSCRIPTS_SAS' "$EP"
assert_true "the entrypoint writes the token file 0600" grep -q 'umask 077; printf .%s. "\$GH_TOKEN" >"\$STATE/gh_token"' "$EP"

# ── the repo guard's helper and shim read the token file ──
# The heredocs as repo-guard.sh writes them, pointed at a temp state dir instead of the live one.
G="$TMP/guard"; mkdir -p "$G/state"
printf 'owner/repo\n' >"$G/state/allowed_repo"; printf 'file-token' >"$G/state/gh_token"
awk '/^cat >"\$BIN\/autodev-cred" <<.HELPER.$/{f=1;next} f&&/^HELPER$/{exit} f' "$RG" \
  | sed "s#/home/autodev/state#$G/state#g" >"$G/autodev-cred"
out=$(printf 'protocol=https\nhost=github.com\npath=owner/repo.git\n\n' | env -u GH_TOKEN bash "$G/autodev-cred" get)
assert_contains "helper gives the file's token for the allowed repo" "$out" "password=file-token"
out=$(printf 'protocol=https\nhost=github.com\npath=other/repo.git\n\n' | env -u GH_TOKEN bash "$G/autodev-cred" get 2>/dev/null)
assert_eq "helper still refuses another repo" "" "$out"

printf '#!/bin/sh\necho "real gh token=$GH_TOKEN"\n' >"$G/real-gh"; chmod +x "$G/real-gh"
{ echo "BIN=$G; REAL_GH=$G/real-gh"
  awk '/^cat >"\$BIN\/gh" <<HELPER$/{p=1} p{print} p&&/^HELPER$/{exit}' "$RG"
} | sed "s#/home/autodev/state#$G/state#g" >"$G/make-shim.sh"
bash "$G/make-shim.sh"
out=$(env -u GH_TOKEN bash "$G/gh" issue list --repo owner/repo 2>&1)
assert_eq "shim hands gh the file's token" "real gh token=file-token" "$out"
out=$(env -u GH_TOKEN bash "$G/gh" issue list --repo other/repo 2>&1)
assert_contains "shim still blocks another repo" "$out" "blocked gh call"
finish

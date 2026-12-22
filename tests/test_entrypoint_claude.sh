#!/usr/bin/env bash
# entrypoint.sh: every claude -p result is kept, and events stream to the container log.
source "$(dirname "$0")/lib.sh"
mk_stubs
EP="$RUNNER/entrypoint.sh"
STATE="$TMP/state"; LOG="$STATE/session.log"; mkdir -p "$STATE"
BUDGET=10; SPENT=0; PLUGIN_ARGS=(); SESSION=""; FAIL_REASON=""
write_status() { :; }
log() { echo "$*" >>"$LOG"; }
eval "$(extract_fn "$EP" save_claude_out run_claude)"
assert_true "run_claude extracted" test -n "$(declare -F run_claude)"

run_claude "do it"
kept=$(find "$STATE" -name 'claude-*-rc0.out' | head -1)
assert_true "rc0 result kept as claude-HHMMSS-rc0.out" grep -qE '/claude-[0-9]{6}-rc0\.out$' <<<"$kept"
assert_true "kept copy equals claude.out" cmp -s "$kept" "$STATE/claude.out"

sleep 1   # distinct HHMMSS
CLAUDE_RC=3 run_claude "again"
assert_true "failed call kept as -rc3.out" test -n "$(find "$STATE" -name 'claude-*-rc3.out')"

# EVENT streaming: started before BOOTSTRAP so the very first tool call reaches the ACI log.
tail_line=$(grep -n 'tail -n0 -F' "$EP" | head -1)
boot_line=$(grep -n '^PHASE=BOOTSTRAP' "$EP" | head -1)
assert_true "EVENT tail present" test -n "$tail_line"
assert_true "EVENT tail starts before BOOTSTRAP" test "${tail_line%%:*}" -lt "${boot_line%%:*}"

# Run the shipped line itself (minus its trailing &) in its own process group, fire the real hook,
# then kill the group. A hook trim of events.jsonl must not replay old events into the log.
cmd=$(grep -m1 'tail -n0 -F' "$EP" | sed -E 's/&[[:space:]]*(#.*)?$//')
if [[ -n "$cmd" ]]; then
  : >"$STATE/events.jsonl"; : >"$STATE/events.stream"
  seq 5001 | sed 's/.*/{"kind":"old"}/' >"$STATE/events.jsonl"
  STATE="$STATE" setsid bash -c "$cmd" >/dev/null 2>"$TMP/stderr" &
  pg=$!
  sleep 1
  for c in a b; do
    printf '{"tool_name":"Bash","tool_input":{"command":"echo %s"}}' "$c" | AUTODEV_STATE="$STATE" bash "$RUNNER/hooks/record-event.sh"
  done
  sleep 2
  kill -- -"$pg" 2>/dev/null
fi
err=$(cat "$TMP/stderr" 2>/dev/null)
assert_contains "event copied to stderr with EVENT prefix" "$err" '"summary":"echo a'
assert_eq "exactly the new events reach the log, even across a trim" 2 "$(grep -c '^EVENT ' <<<"$err")"
assert_true "events.jsonl was trimmed" test "$(wc -l <"$STATE/events.jsonl")" -le 2001

# Same-second calls with the same rc must not overwrite each other's record.
rm -f "$STATE"/claude-*-rc5.out
CLAUDE_RC=5 run_claude x; CLAUDE_RC=5 run_claude y
assert_eq "same-second results both kept" 2 "$(find "$STATE" -name 'claude-*-rc5*.out' | wc -l)"
finish

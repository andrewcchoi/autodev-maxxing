#!/usr/bin/env bash
# launch.sh mint_transcripts_sas: a user-delegation SAS signed as you, cw on one blob, HTTPS only, and
# it rides in a secure env var, never a plain one.
source "$(dirname "$0")/lib.sh"
mk_stubs
LA="$SCRIPTS/launch.sh"
eval "$(extract_fn "$LA" mint_transcripts_sas)"
assert_true "mint_transcripts_sas extracted" test -n "$(declare -F mint_transcripts_sas)"

sas=$(mint_transcripts_sas stacct autodev-transcripts abc123 7200); rc=$?
assert_eq "mints: rc 0" 0 "$rc"
assert_contains "mints: prints the SAS" "$sas" "sig=stubSIG"
call=$(grep 'generate-sas' "$STUB_LOG")
assert_contains "signed as you" "$call" "--as-user --auth-mode login"
assert_contains "one blob: <run_id>/transcripts.tar.gz" "$call" "--name abc123/transcripts.tar.gz"
assert_contains "create+write only" "$call" "--permissions cw"
assert_contains "HTTPS only" "$call" "--https-only"
exp=$(sed -E 's/.*--expiry ([^ ]+).*/\1/' <<<"$call")
want=$(date -u -d '+7200 seconds' +%s)
got=$(date -u -d "$(sed -E 's/Z$//; s/T/ /' <<<"$exp") UTC" +%s 2>/dev/null || echo 0)
assert_true "expiry is about now + the seconds given (got $exp)" test "$(( got - want ))" -ge -120 -a "$(( got - want ))" -le 120

: >"$STUB_LOG"; mint_transcripts_sas stacct autodev-transcripts abc123 99999999 >/dev/null
exp=$(sed -E 's/.*--expiry ([^ ]+).*/\1/' <<<"$(grep generate-sas "$STUB_LOG")")
got=$(date -u -d "$(sed -E 's/Z$//; s/T/ /' <<<"$exp") UTC" +%s 2>/dev/null || echo 0)
assert_true "expiry capped below the 7-day user-delegation limit" test "$(( got - $(date +%s) ))" -le 518460

: >"$STUB_LOG"
if mint_transcripts_sas Bad_Name autodev-transcripts abc123 7200 >/dev/null 2>&1; then fail "bad account refused"; else pass "bad account refused"; fi
assert_eq "bad account: az never called" "" "$(cat "$STUB_LOG")"
if AZ_FAIL_SAS=1 mint_transcripts_sas stacct autodev-transcripts abc123 7200 >/dev/null 2>&1; then fail "az failure is a failure"; else pass "az failure is a failure"; fi

assert_true "the SAS goes in SECRETS (secure env), not ENVS" grep -q 'SECRETS+=("AUTODEV_TRANSCRIPTS_SAS=' "$LA"
assert_true "launch refuses when the SAS cannot be minted" bash -c "grep -A4 'mint_transcripts_sas \"\$TX_ACCT\"' '$LA' | grep -q 'exit 1'"
finish

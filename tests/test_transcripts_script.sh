#!/usr/bin/env bash
# scripts/transcripts.sh: downloads <run_id>/transcripts.tar.gz as the laptop user and unpacks it.
source "$(dirname "$0")/lib.sh"
mk_stubs
TS="$SCRIPTS/transcripts.sh"
mkdir -p "$TMP/fx/projects/-w" "$TMP/run"
echo '{}' >"$TMP/fx/projects/-w/s1.jsonl"; echo '{}' >"$TMP/fx/events.jsonl"
tar -czf "$TMP/fixture.tar.gz" -C "$TMP/fx" .
export AZ_DOWNLOAD_SRC="$TMP/fixture.tar.gz"
jq -n '{run_id:"abc123",azure:{transcripts:{account:"stacct",container:"autodev-transcripts"}}}' >"$TMP/run/spec.json"

out=$(bash "$TS" --spec "$TMP/run/spec.json" 2>&1); rc=$?
assert_eq "download: exit 0" 0 "$rc"
assert_contains "download: as the signed-in user, right blob" "$(grep '^az storage blob download' "$STUB_LOG")" \
  "--auth-mode login --account-name stacct --container-name autodev-transcripts --name abc123/transcripts.tar.gz"
assert_true "unpacked beside the spec" test -f "$TMP/run/transcripts-abc123/projects/-w/s1.jsonl"
assert_true "events.jsonl unpacked" test -f "$TMP/run/transcripts-abc123/events.jsonl"
assert_contains "prints where it went" "$out" "transcripts-abc123"

bash "$TS" --spec "$TMP/run/spec.json" --out "$TMP/elsewhere" >/dev/null 2>&1
assert_true "--out overrides the destination" test -f "$TMP/elsewhere/events.jsonl"

jq -n '{run_id:"abc123",azure:{}}' >"$TMP/run/plain.json"
out=$(bash "$TS" --spec "$TMP/run/plain.json" 2>&1); rc=$?
assert_eq "no azure.transcripts: exit 2" 2 "$rc"
assert_contains "no azure.transcripts: says why" "$out" "azure.transcripts"

out=$(AZ_FAIL_DOWNLOAD=1 bash "$TS" --spec "$TMP/run/spec.json" --out "$TMP/x" 2>&1); rc=$?
assert_eq "download fails: exit 1" 1 "$rc"
assert_contains "download fails: hints at the role" "$out" "Storage Blob Data Reader"

out=$(bash "$TS" 2>&1); rc=$?
assert_eq "no args: usage, exit 2" 2 "$rc"
finish

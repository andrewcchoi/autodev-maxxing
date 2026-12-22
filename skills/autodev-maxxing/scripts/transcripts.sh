#!/usr/bin/env bash
# Downloads and unpacks a run's full transcripts, uploaded by the runner just before it self-deleted.
# Only exists when the spec set azure.transcripts; the "## Trace" issue comment is the summary.
#
#   transcripts.sh --spec <spec.json> [--out <dir>]     default dir: <spec dir>/transcripts-<run_id>
#
# Signs in as YOU (--auth-mode login), so your account needs Storage Blob Data Reader on the container
# — see references/azure-setup.md. The tarball is already redacted, but it still holds every command
# and file the run read: keep it off shared drives.
set -uo pipefail
SPEC="" OUT=""
usage() { echo "usage: transcripts.sh --spec <spec.json> [--out <dir>]" >&2; exit 2; }
while [[ $# -gt 0 ]]; do
  case "$1" in
    --spec) SPEC="${2:-}"; shift 2 || usage ;;
    --out)  OUT="${2:-}"; shift 2 || usage ;;
    *) usage ;;
  esac
done
[[ -f "$SPEC" ]] || usage

RUN_ID=$(jq -r '.run_id // empty' "$SPEC")
ACCT=$(jq -r '.azure.transcripts.account // empty' "$SPEC")
CONT=$(jq -r '.azure.transcripts.container // empty' "$SPEC")
if [[ -z "$ACCT" || -z "$CONT" ]]; then
  echo "spec has no azure.transcripts {account, container} — this run uploaded no transcripts." >&2
  echo "The '## Trace' comment on the run's issue is the summary that always exists." >&2
  exit 2
fi
[[ -n "$RUN_ID" ]] || { echo "spec has no run_id" >&2; exit 2; }
OUT=${OUT:-"$(cd "$(dirname "$SPEC")" && pwd)/transcripts-$RUN_ID"}
BLOB="$RUN_ID/transcripts.tar.gz"

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
if ! az storage blob download --auth-mode login --account-name "$ACCT" --container-name "$CONT" \
       --name "$BLOB" --file "$TMP/t.tar.gz" --only-show-errors >/dev/null; then
  echo "download of $ACCT/$CONT/$BLOB failed. Either the run did not upload (see the trace comment's" >&2
  echo "'Transcripts upload' line), or your account lacks Storage Blob Data Reader on the container." >&2
  exit 1
fi
mkdir -p "$OUT" && tar -xzf "$TMP/t.tar.gz" -C "$OUT" || { echo "could not unpack into $OUT" >&2; exit 1; }
echo "transcripts unpacked into $OUT"
echo "  main sessions:  $OUT/projects/*/*.jsonl"
echo "  subagents:      $OUT/projects/*/*/subagents/agent-*.jsonl"
echo "  runner:         $OUT/events.jsonl, session.log, claude-*.out"

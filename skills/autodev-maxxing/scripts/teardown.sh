#!/usr/bin/env bash
# Stops a run, or reaps orphans.
#
#   --spec <f>   graceful stop. Adds an `autodev:stop` label to the run's issue; the container's
#                heartbeat sees it within 60s and signals the entrypoint, which force-lands (commit,
#                push, draft PR, post-mortem) and self-deletes. Falls back to a hard delete.
#
#   --reap       backstop sweep. The container normally deletes itself, but a hard crash can kill it
#                first, and an orphaned group bills quietly. Deletes groups past their expiry tag.
#
# Why the label rather than a signal: ACI cannot deliver one. `az container stop` deallocates without
# running any trap, and `az container restart` is actively harmful — it re-executes the entrypoint,
# starting a SECOND full run against the same repo.

set -uo pipefail

MODE="" SPEC="" RG="rg-autodev" FORCE=0 WAIT=240
while [[ $# -gt 0 ]]; do
  case "$1" in
    --spec) MODE=stop; SPEC="$2"; shift 2 ;;
    --reap) MODE=reap; shift ;;
    --rg) RG="$2"; shift 2 ;;
    --force) FORCE=1; shift ;;
    --wait) WAIT="$2"; shift 2 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done
[[ -n "$MODE" ]] || { echo "usage: teardown.sh --spec <spec.json> [--force] | --reap [--rg rg]" >&2; exit 2; }

# Distinguishes "resource is gone" from "az call failed". Conflating them is a money bug: one
# transient CLI error would make the script report a clean self-delete and stop watching.
group_state() {  # echoes state, or GONE, or UNKNOWN
  local out rc
  out=$(az container show -g "$1" -n "$2" --query 'instanceView.state' -o tsv 2>/tmp/.td.err); rc=$?
  if (( rc == 0 )); then printf '%s' "${out:-Unknown}" | tr -d '\r'; return 0; fi
  grep -qiE 'not found|ResourceNotFound|could not be found' /tmp/.td.err && { printf 'GONE'; return 0; }
  printf 'UNKNOWN'
}

# ── reap ───────────────────────────────────────────────────────────────────────────────────────
if [[ "$MODE" == reap ]]; then
  now=$(date -u +%s); found=0
  # `|| 'MISSING'` in the query matters: a null tag would otherwise collapse the tab run and shift
  # `state` into the `exp` field, silently skipping the very groups that need reaping.
  while IFS=$'\t' read -r name exp state; do
    [[ -z "$name" ]] && continue
    if [[ ! "$exp" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T ]]; then
      echo "SKIP $name: unusable autodev-expires ('$exp'), state=$state — inspect manually"; found=1; continue
    fi
    exp_s=$(date -u -d "$exp" +%s 2>/dev/null) || { echo "SKIP $name: unparseable expiry"; found=1; continue; }
    if (( now > exp_s )); then
      found=1; echo "reaping $name (expired $exp, state=$state)"
      az container delete -g "$RG" -n "$name" --yes --output none 2>/dev/null \
        && echo "  deleted" || echo "  delete FAILED — check manually"
    fi
  done < <(az container list -g "$RG" \
            --query "[?tags.autodev=='1'].[name, tags.\"autodev-expires\" || 'MISSING', instanceView.state || 'unknown']" \
            -o tsv 2>/dev/null)
  (( found )) || echo "no expired autodev container groups in $RG"
  exit 0
fi

# ── stop ───────────────────────────────────────────────────────────────────────────────────────
[[ -f "$SPEC" ]] || { echo "spec not found: $SPEC" >&2; exit 2; }
j() { jq -r "$1" "$SPEC"; }
RG=$(j '.azure.resource_group'); CG=$(j '.azure.container_group')
REPO=$(j '.repo.full_name'); RUN_ID=$(j '.run_id'); BRANCH=$(j '.repo.branch')

state=$(group_state "$RG" "$CG")
case "$state" in
  GONE)    echo "container group $CG is already gone. Nothing to stop."; exit 0 ;;
  UNKNOWN) echo "WARNING: could not query $CG (az call failed). Not assuming it is gone." >&2 ;;
  *)       echo "run $RUN_ID · $CG is $state" ;;
esac

if (( ! FORCE )); then
  issue=$(gh issue list --repo "$REPO" --label "autodev:$RUN_ID" --limit 1 --json number --jq '.[0].number' 2>/dev/null)
  if [[ -n "$issue" && "$issue" != null ]]; then
    echo "Requesting graceful stop via issue #$issue (force-land: commit, push, draft PR, post-mortem)…"
    gh label create "autodev:stop" --repo "$REPO" --color B60205 --description "autodev: stop requested" \
      >/dev/null 2>&1 || true
    gh issue edit "$issue" --repo "$REPO" --add-label "autodev:stop" >/dev/null 2>&1 \
      || echo "  warn: could not add the stop label; falling through to hard delete"
    echo "Waiting up to ${WAIT}s for the run to land its work and self-delete…"
    for _ in $(seq 1 $((WAIT/5))); do
      sleep 5
      [[ "$(group_state "$RG" "$CG")" == "GONE" ]] && { echo "container self-deleted cleanly after force-land."; exit 0; }
    done
    echo "Still present after ${WAIT}s — force-deleting (work since the last commit may be lost)."
  else
    echo "No issue found for run $RUN_ID — the run never got far enough to file one."
    echo "There is no graceful path before the issue exists; deleting."
  fi
fi

az container delete -g "$RG" -n "$CG" --yes --output none 2>/dev/null \
  && echo "deleted $CG" || { echo "delete FAILED — run manually:"; echo "  az container delete -g $RG -n $CG --yes"; exit 1; }

cat <<EOF

Stopped. Check what survived:
  branch  https://github.com/$REPO/tree/$BRANCH
  issue   https://github.com/$REPO/issues?q=label%3Aautodev%3A$RUN_ID

If the branch is missing, the container died before it could push — the issue's last status comment
is then the only record, because ACI keeps just 16 KB of log after a container stops.
EOF

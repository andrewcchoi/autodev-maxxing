#!/usr/bin/env bash
# Renders live run status in the terminal.
#
# Reads the pinned GitHub issue comment rather than `az container logs`, for the same reason the
# runner writes there: ACI caps live logs at 4 MB and keeps only 16 KB once stopped, so the issue is
# the channel that actually survives. Container state is shown alongside so you can tell "the agent
# is quiet" from "the container is gone".

set -uo pipefail
SPEC="" ONCE=0 INTERVAL=30
while [[ $# -gt 0 ]]; do
  case "$1" in
    --spec) SPEC="$2"; shift 2 ;;
    --once) ONCE=1; shift ;;
    --interval) INTERVAL="$2"; shift 2 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done
[[ -f "$SPEC" ]] || { echo "usage: watch.sh --spec <spec.json> [--once] [--interval 30]" >&2; exit 2; }

j() { jq -r "$1" "$SPEC"; }
REPO=$(j '.repo.full_name'); RUN_ID=$(j '.run_id')
RG=$(j '.azure.resource_group'); CG=$(j '.azure.container_group')

render() {
  local state issue body out rc
  # Distinguish "gone" from "az call failed" — conflating them makes one transient CLI error look
  # like the run finished, and the watch loop exits while the container is still working.
  out=$(az container show -g "$RG" -n "$CG" --query 'instanceView.state' -o tsv 2>/tmp/.w.err); rc=$?
  if (( rc == 0 )); then state=$(tr -d '\r' <<<"${out:-Unknown}")
  elif grep -qiE 'not found|ResourceNotFound|could not be found' /tmp/.w.err; then state="(deleted)"
  else state="(az query failed)"; fi

  issue=$(gh issue list --repo "$REPO" --label "autodev:$RUN_ID" --limit 1 --json number --jq '.[0].number' 2>/dev/null)

  printf '\033[1mautodev %s\033[0m   container: %s   %s\n' "$RUN_ID" "$state" "$(date -u +%H:%M:%SZ)"
  if [[ -z "$issue" || "$issue" == null ]]; then
    printf '  no issue filed yet — still bootstrapping or planning\n'
    return
  fi
  printf '  issue: https://github.com/%s/issues/%s\n\n' "$REPO" "$issue"

  # The heartbeat keeps exactly one status comment and edits it in place, so the earliest comment
  # containing the marker is always the current status.
  # No --paginate: gh applies --jq per page, so `map(...)|.[0]` would emit one result per page rather
  # than one overall. The status comment is always the earliest match, hence always on page 1.
  body=$(gh api "repos/$REPO/issues/$issue/comments?per_page=100" \
         --jq 'map(select(.body|test("── autodev ·")))|.[0].body // ""' 2>/dev/null)
  if [[ -n "$body" ]]; then
    sed 's/^```$//' <<<"$body" | sed '/^$/d;s/^/  /'
  else
    printf '  status comment not posted yet\n'
  fi

  if [[ "$state" == "(deleted)" || "$state" == "Terminated" ]]; then
    printf '\n  run finished. Branch: https://github.com/%s/tree/%s\n' "$REPO" "$(j '.repo.branch')"
    return 1
  fi
}

if (( ONCE )); then render; exit 0; fi
while true; do
  clear 2>/dev/null || true
  render || break
  sleep "$INTERVAL"
done

#!/usr/bin/env bash
# Pushes run status to a single GitHub issue comment, edited in place, every 60s.
#
# Push, not pull: ACI caps live logs at 4 MB and keeps only 16 KB once the container stops, so the
# issue comment is the only status channel that outlives the container it describes.
#
# One comment PATCHed repeatedly, never a new comment per tick — 240 comments would make the issue
# unreadable. 1 PATCH/min is ~1.2% of the 5,000/hr limit, well clear of secondary abuse limits.
#
# Usage: heartbeat.sh STATE REPO RUN_ID [--once]
#   --once renders a single update and exits; the entrypoint calls it that way at DONE and at
#   force-land so the final state is published rather than frozen mid-run by the loop's sleep.
#
# This must never take the run down with it. Losing status is not a reason to lose work.

set -uo pipefail
readonly STATE="$1" REPO="$2" RUN_ID="$3" MODE="${4:-}"
readonly CID_FILE="$STATE/status_comment_id"
readonly HB_LOG="$STATE/heartbeat.log"

hb() { printf '%s %s\n' "$(date -u +%H:%M:%SZ)" "$*" >>"$HB_LOG"; }
human_elapsed() { printf '%dh %02dm' $(($1/3600)) $((($1%3600)/60)); }

render() {
  local st="$STATE/status.json"
  [[ -f "$st" ]] || { echo '_(starting up…)_'; return; }

  local phase branch commits spend health started tests
  phase=$(jq -r '.phase // "?"' "$st" 2>/dev/null)
  branch=$(jq -r '.branch // "?"' "$st" 2>/dev/null)
  commits=$(jq -r '.commits // 0' "$st" 2>/dev/null)
  spend=$(jq -r '.spend_usd // 0' "$st" 2>/dev/null)
  health=$(jq -r '.health // "ok"' "$st" 2>/dev/null)
  started=$(jq -r '.started_at // ""' "$st" 2>/dev/null)
  tests=$(jq -r 'if .tests then "\(.tests.result // "running")   (\(.tests.cmd))" else "not run yet" end' "$st" 2>/dev/null)

  # Timestamp the RENDER, not status.json's updated_at — the main process only rewrites that on
  # phase transitions, so echoing it would make a live run look stalled for long stretches.
  local now es=0
  now=$(date -u +%s)
  [[ -n "$started" ]] && es=$(( now - $(date -u -d "$started" +%s 2>/dev/null || echo "$now") ))
  (( es < 0 )) && es=0

  local badge=""
  case "$health" in
    retrying)      badge="  ⚠︎ RETRYING" ;;
    stalled)       badge="  ⚠︎ STALLED" ;;
    force_landing) badge="  ✖ FORCE-LANDING" ;;
  esac

  {
    printf '```\n'
    printf '── autodev · run %s · %s ──%s\n\n' "$RUN_ID" "$(date -u +%H:%M:%SZ)" "$badge"
    printf '%-8s %-24s %-9s %s\n' phase "$phase" elapsed "$(human_elapsed "$es")"
    printf '%-8s %-24s %-9s %s\n' branch "$branch" commits "$commits"
    printf '%-8s %s\n'            tests "$tests"
    printf '%-8s ~$%s\n\n'        spend "$spend"
    printf 'last actions\n'
    if [[ -s "$STATE/events.jsonl" ]]; then
      tail -5 "$STATE/events.jsonl" | jq -r '"  \(.t)  \(.kind)  \(.summary)"' 2>/dev/null | cut -c1-96
    else
      printf '  (none yet)\n'
    fi
    printf '```\n'
  }
}

# Returns nonzero on a real failure so the caller's backoff engages. The previous version ended on a
# successful printf in every branch, pinning backoff at 60s and hammering a refusing API.
post_or_patch() {
  local issue body cid
  issue=$(jq -r '.issue // ""' "$STATE/status.json" 2>/dev/null)
  [[ -n "$issue" && "$issue" != null ]] || { hb "no issue yet"; return 0; }
  body=$(render)

  if [[ -f "$CID_FILE" ]]; then
    cid=$(<"$CID_FILE")
    if gh api -X PATCH "repos/$REPO/issues/comments/$cid" -f body="$body" >/dev/null 2>&1; then
      hb "patched $cid"; return 0
    fi
    hb "patch of $cid failed; recreating"; rm -f "$CID_FILE"
  fi

  cid=$(gh api -X POST "repos/$REPO/issues/$issue/comments" -f body="$body" --jq '.id' 2>/dev/null)
  if [[ -n "$cid" ]]; then echo "$cid" >"$CID_FILE"; hb "created $cid"; return 0; fi
  hb "create failed"; return 1
}

# Graceful-stop channel. ACI has no way to deliver a signal into a running container — `az container
# stop` deallocates and `az container restart` would re-run the whole agent from scratch. So the stop
# request travels over the one channel that already exists: the laptop adds an `autodev:stop` label
# to the issue, and we notice within 60s and signal the entrypoint, whose TERM trap force-lands the
# work (commit, push, draft PR, post-mortem) before the container dies.
check_stop() {
  local issue; issue=$(jq -r '.issue // ""' "$STATE/status.json" 2>/dev/null)
  [[ -n "$issue" && "$issue" != null ]] || return 0
  gh api "repos/$REPO/issues/$issue/labels" --jq '.[].name' 2>/dev/null | grep -qx 'autodev:stop' || return 0
  hb "STOP requested via issue label — signalling entrypoint to force-land"
  kill -TERM "$(cat "$STATE/claude.pid" 2>/dev/null)" 2>/dev/null
  kill -TERM "$(cat "$STATE/main.pid"   2>/dev/null)" 2>/dev/null
  exit 0
}

[[ "$MODE" == "--once" ]] && { post_or_patch; exit 0; }

backoff=60
while true; do
  if post_or_patch; then backoff=60; else backoff=$(( backoff < 480 ? backoff*2 : 480 )); fi
  check_stop
  sleep "$backoff"
done

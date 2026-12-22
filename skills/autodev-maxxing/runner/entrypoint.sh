#!/usr/bin/env bash
# autodev-maxxing runner entrypoint.
#
# This script MUST NOT exit nonzero. ACI may restart a container that exits nonzero even under
# --restart-policy Never, which would resurrect a crashed agent into a billing loop. Every failure
# path routes through force_land(), and `trap 'exit 0' EXIT` catches anything that escapes.
#
# No `set -e`: we handle failures explicitly. No `trap ... ERR` either — without -e, ERR fires on
# every ordinary non-zero command (a failing `[[ ]]`, a `jq -e` miss) and would force-land healthy
# runs.

set -uo pipefail

readonly HOME_DIR=/home/autodev
readonly WORK="$HOME_DIR/work"
readonly STATE="$HOME_DIR/state"        # outside the worktree so `git add -A` cannot commit it
readonly LOG="$STATE/session.log"
readonly PLUGINS=/opt/autodev/plugins
readonly PLANNERS=/opt/autodev/planners  # one <name>.txt + <name>.plugins per planner this image carries
readonly TRACE_SH=/opt/autodev/trace.sh TRACE_TIMEOUT=120
readonly DELETE_WAIT=5                  # lets `az container delete` get its request out before we exit

# One runner per container. Everything the agent runs inherits this container, and a copy of this
# script started from inside a run (a test that eval'd it, run a9af34, 2026-12-21) emptied the live
# run's event log, force-landed it and got as far as self-deleting it. So before anything touches
# $STATE: if main.pid names a live entrypoint that isn't us, leave quietly. Checked against the
# process's command line, so a stale pid reused by something else doesn't block a restart.
already_running() {
  local other
  other=$(cat "$1/main.pid" 2>/dev/null) || return 1
  [[ "$other" =~ ^[0-9]+$ && "$other" != "$$" ]] || return 1
  kill -0 "$other" 2>/dev/null || return 1
  # Not `tr | grep -q`: under pipefail, grep -q exiting early can fail the pipe and let a copy through.
  grep -q 'entrypoint\.sh' < <(tr '\0' ' ' <"/proc/$other/cmdline" 2>/dev/null)
}
if already_running "$STATE"; then
  echo "autodev: a runner (pid $(cat "$STATE/main.pid")) is already running in this container; not starting another" >&2
  exit 0
fi

mkdir -p "$STATE" "$WORK"
echo $$ >"$STATE/main.pid"   # the lock above, and the heartbeat signals it to request a graceful stop
: >"$STATE/events.jsonl"
# Copy every tool-call event into the container log as it happens. The status comment samples only
# 5 calls a minute, so `az container logs` is the only full live record while the run is up.
# events.stream, not events.jsonl: the hook trims the latter, and tail -F would replay it.
: >"$STATE/events.stream"
tail -n0 -F "$STATE/events.stream" 2>/dev/null | sed -u 's/^/EVENT /' >&2 &

trap 'exit 0' EXIT                      # the exit-0 invariant, enforced structurally

# ── secret scrubbing ───────────────────────────────────────────────────────────────────────────
# Everything published to GitHub goes through this. The log can pick up a token from any repo
# subprocess that echoes its environment, and force_land publishes log tails to a PR body that may
# be public.
# NOTE the '#' delimiter. Using '|' collided with the alternation inside the pattern itself, so sed
# died with "unknown option to `s'" and every force-land published its log tail UNREDACTED.
scrub_expr() {
  printf '%s' "s#(ghp_|gho_|ghs_|ghu_|ghr_|github_pat_)[A-Za-z0-9_]{20,}#<redacted>#g
s#sk-ant-[A-Za-z0-9_-]{20,}#<redacted>#g
s#://[^/@[:space:]]+:[^/@[:space:]]+@#://<redacted>@#g
${GH_TOKEN:+s#${GH_TOKEN}#<redacted>#g}"
}
scrub() { sed -E "$(scrub_expr)"; }

log() { printf '%s  %s\n' "$(date -u +%H:%M:%SZ)" "$*" | tee -a "$LOG" >&2; }
die_soft() { log "FATAL: $*"; FAIL_REASON="$*"; force_land; }

# ── spec ───────────────────────────────────────────────────────────────────────────────────────
if [[ -z "${AUTODEV_SPEC:-}" ]]; then log "FATAL: AUTODEV_SPEC empty"; exit 0; fi
echo "$AUTODEV_SPEC" | base64 -d >"$STATE/spec.json" 2>/dev/null || { log "FATAL: bad base64 spec"; exit 0; }
unset AUTODEV_SPEC   # decoded; nothing started from here on, the agent included, should inherit it
# The transcripts upload SAS, if launch.sh minted one. Kept in an unexported variable, so nothing the
# runner starts inherits it; it can only create and write this run's one blob anyway.
TRANSCRIPTS_SAS=${AUTODEV_TRANSCRIPTS_SAS:-}; unset AUTODEV_TRANSCRIPTS_SAS
jqs() { jq -r "$1" "$STATE/spec.json" 2>/dev/null; }

RUN_ID=$(jqs '.run_id');       GOAL=$(jqs '.goal')
REPO=$(jqs '.repo.full_name'); BRANCH=$(jqs '.repo.branch'); BASE=$(jqs '.repo.default_branch')
WALL=$(jqs '.caps.wall_clock_sec'); BUDGET=$(jqs '.caps.max_spend_usd'); STALL=$(jqs '.caps.stall_sec')
PR_MODE=$(jqs '.landing.pr');  RG=$(jqs '.azure.resource_group'); CG=$(jqs '.azure.container_group')
PLANNER=$(jqs '.plan.planner')

[[ -n "$RUN_ID" && "$RUN_ID" != null ]] || { log "FATAL: no run_id"; exit 0; }
[[ -n "$GOAL"   && "$GOAL"   != null ]] || { log "FATAL: no goal — refusing to run"; exit 0; }
[[ -n "${GH_TOKEN:-}" ]] || { log "FATAL: GH_TOKEN unset — refusing to run"; exit 0; }
# The agent runs without GH_TOKEN in its environment (run_claude), so nothing it starts inherits the
# token by accident; the repo guard's gh shim and git credential helper read it from here instead.
( umask 077; printf '%s' "$GH_TOKEN" >"$STATE/gh_token" ) \
  || { log "FATAL: cannot write the token file — refusing to run"; exit 0; }

# Caps arrive as the string "null" when absent. Unvalidated, `sleep null` fails instantly (wall rail
# gone) and `(( x > null ))` aborts the background watchdog under set -u — both silent.
[[ "$WALL"   =~ ^[0-9]+$ ]]            || { log "warn: caps.wall_clock_sec invalid ('$WALL') → 14400"; WALL=14400; }
[[ "$STALL"  =~ ^[0-9]+$ ]]            || { log "warn: caps.stall_sec invalid ('$STALL') → 1800";     STALL=1800; }
[[ "$BUDGET" =~ ^[0-9]+([.][0-9]+)?$ ]]|| { log "warn: caps.max_spend_usd invalid ('$BUDGET') → 15";  BUDGET=15; }
[[ "$PR_MODE" == null ]] && PR_MODE=draft

# The planner names a file under $PLANNERS, so constrain it to a bare slug before it is ever joined
# to a path. It arrives from the spec, and "../../etc/shadow" is a plausible typo even where it is
# not an attack. Absent means the shareable default.
[[ -z "$PLANNER" || "$PLANNER" == null ]] && PLANNER=superpowers
[[ "$PLANNER" =~ ^[a-z0-9-]+$ ]] || { log "FATAL: plan.planner '$PLANNER' is not a bare slug"; exit 0; }

STARTED_AT=$(date -u +%FT%TZ)
PHASE=BOOTSTRAP; ISSUE=""; PR_URL=""; SPENT=0; COMMITS=0; FAIL_REASON=""; LANDED=0; HB_PID=""
TRACE_POSTED=0; SELF_DELETE_RAN=0
export GH_TOKEN GIT_TERMINAL_PROMPT=0

log "run $RUN_ID · repo $REPO · branch $BRANCH"
log "goal: $GOAL"

# ── status ─────────────────────────────────────────────────────────────────────────────────────
write_status() {
  local health="${1:-ok}"
  COMMITS=$( (cd "$WORK" 2>/dev/null && git rev-list --count "$BASE..HEAD" 2>/dev/null) || echo "${COMMITS:-0}")
  jq -n --arg r "$RUN_ID" --arg p "$PHASE" --arg b "$BRANCH" --arg s "$STARTED_AT" \
        --arg u "$(date -u +%FT%TZ)" --arg h "$health" --arg i "$ISSUE" --arg pr "$PR_URL" \
        --arg tc "$(cat "$STATE/test_cmd" 2>/dev/null)" --arg tr "$(cat "$STATE/test_result" 2>/dev/null)" \
        --argjson c "${COMMITS:-0}" --argjson sp "${SPENT:-0}" \
    '{run_id:$r,phase:$p,branch:$b,started_at:$s,updated_at:$u,health:$h,
      issue:(if $i=="" then null else ($i|tonumber) end),pr:(if $pr=="" then null else $pr end),
      commits:$c,spend_usd:$sp,
      tests:(if $tc=="" then null else {cmd:$tc,result:$tr} end)}' \
    >"$STATE/status.json.tmp" 2>/dev/null && mv "$STATE/status.json.tmp" "$STATE/status.json"
}

milestone() {
  [[ -n "$ISSUE" ]] || return 0
  gh issue comment "$ISSUE" --repo "$REPO" --body "$1" >/dev/null 2>&1 || log "warn: milestone failed"
}

# Clearing the stall flags at every phase boundary matters: a stall detected during the long,
# commit-free BOOTSTRAP/PLAN window would otherwise be read as EXECUTE's strike and force-land a
# healthy run.
set_phase() {
  PHASE="$1"; rm -f "$STATE/stalled" "$STATE/stalled2"; date +%s >"$STATE/progress.stamp"
  write_status; log "== phase: $PHASE"
}

flush_status() { /opt/autodev/heartbeat.sh "$STATE" "$REPO" "$RUN_ID" --once >/dev/null 2>&1 || true; }

# ── force-land ─────────────────────────────────────────────────────────────────────────────────
force_land() {
  [[ "$LANDED" -eq 1 ]] && return 0
  LANDED=1
  PHASE=FORCE_LAND; write_status force_landing
  log "force-landing: ${FAIL_REASON:-cap or signal}"

  # Stop the rails first, or the heartbeat can publish a stale "health: ok" over the post-mortem.
  kill "${WALL_PID:-}" "${STALL_PID:-}" "${HB_PID:-}" 2>/dev/null

  # A pre-PLAN failure has no issue to report into, and ACI keeps only 16 KB of log after exit —
  # so the run would evaporate with no record anywhere. File one now.
  if [[ -z "$ISSUE" ]]; then
    # The reason can carry log output (the smoke test's reply, a log tail), so it is scrubbed
    # like every other log text that leaves the container.
    local reason; reason=$(printf '%s' "${FAIL_REASON:-unknown}" | scrub)
    ISSUE=$(gh issue create --repo "$REPO" --title "[autodev][FAILED] $GOAL" \
      --label "autodev" --label "autodev:$RUN_ID" \
      --body "Run \`$RUN_ID\` failed before a plan was filed.

**Goal:** $GOAL
**Reason:** $reason" 2>/dev/null | grep -oE '[0-9]+$') || true
    # `--label` fails the whole create when a label doesn't exist in the repo, which would leave
    # this failure with no record at all. Without labels the laptop still finds it by title.
    [[ -n "$ISSUE" ]] || ISSUE=$(gh issue create --repo "$REPO" \
      --title "[autodev][FAILED] $(printf '%.70s' "$GOAL")" \
      --body "Run \`$RUN_ID\` (label \`autodev:$RUN_ID\` missing in this repo) failed before a plan was filed.

**Reason:** $reason" 2>/dev/null | grep -oE '[0-9]+$') || true
    [[ -n "$ISSUE" ]] && log "filed failure issue #$ISSUE"
  fi

  cd "$WORK" 2>/dev/null || { flush_status; self_delete; exit 0; }

  git add -A >/dev/null 2>&1
  # --no-verify: the repo guard's pre-commit hook polices the agent's commits, not this last-resort
  # salvage. Without it a staged deny-glob path silently rejects the commit and the work is lost.
  if ! git -c user.name=autodev -c user.email=autodev@users.noreply.github.com \
       commit --no-verify -m "wip(autodev): force-land run $RUN_ID

Reason: ${FAIL_REASON:-cap exceeded or signal received}" >>"$LOG" 2>&1; then
    log "note: no WIP commit created (nothing staged, or commit refused)"
  fi

  local body
  body=$(printf '## Force-landed\n\n**Reason:** %s\n\n**Goal:** %s\n\n### Last events\n```\n%s\n```\n\n### Log tail\n```\n%s\n```\n' \
    "${FAIL_REASON:-cap exceeded}" "$GOAL" \
    "$(tail -50 "$STATE/events.jsonl" 2>/dev/null | cut -c1-200 | scrub)" \
    "$(tail -80 "$LOG" 2>/dev/null | scrub)")

  if git push -u origin "$BRANCH" >>"$LOG" 2>&1; then
    log "pushed $BRANCH"
    [[ "$PR_MODE" != "none" ]] && PR_URL=$(gh pr create --repo "$REPO" --head "$BRANCH" --base "$BASE" \
      --draft --title "[autodev][FAILED] $GOAL" --body "$body" 2>/dev/null) && log "draft PR: $PR_URL"
  else
    log "warn: push failed — work exists only in the container"
    body="$body

> **Push failed.** The branch never reached GitHub; this comment is the only record."
  fi
  milestone "$body"

  write_status force_landing
  flush_status
  self_delete
  exit 0
}

# Optional: uploads the full transcripts, which the trace only summarises, as one tar.gz to the
# blob container named in spec azure.transcripts. Absent field = no upload. Prints a one-line note
# for the trace; every failure is a warning, never a failed run.
#
# With the SAS launch.sh minted as the person launching: create+write on <run_id>/transcripts.tar.gz
# only, until the wall cap plus grace. Never as the managed identity. That identity is shared by
# every run, so a storage role on it would let any run read or rewrite every other run's transcripts.
upload_transcripts() {
  local acct cont tmp blob
  acct=$(jqs '.azure.transcripts.account // empty'); cont=$(jqs '.azure.transcripts.container // empty')
  [[ -n "$acct$cont" ]] || return 0
  # Both land in az argv; Azure's own naming rules double as an injection guard.
  if ! [[ "$acct" =~ ^[a-z0-9]{3,24}$ && "$cont" =~ ^[a-z0-9][a-z0-9-]{2,62}$ ]]; then
    log "warn: azure.transcripts account/container names are invalid — transcripts not uploaded"
    echo "**Transcripts upload:** not uploaded — azure.transcripts in the spec has an invalid account or container name."
    return 0
  fi
  if [[ -z "$TRANSCRIPTS_SAS" ]]; then
    log "warn: azure.transcripts is set but launch passed no upload SAS — transcripts not uploaded"
    echo "**Transcripts upload:** skipped — no upload SAS (launched with an older launch.sh?)."
    return 0
  fi
  tmp=$(mktemp -d) || { log "warn: mktemp failed — transcripts not uploaded"; echo "**Transcripts upload:** FAILED (no temp dir)."; return 0; }
  mkdir -p "$tmp/t"
  cp -r "${CLAUDE_CONFIG_DIR:-/home/autodev/.claude}/projects" "$tmp/t/" 2>/dev/null
  cp "$STATE/events.jsonl" "$STATE/events.stream" "$STATE/session.log" "$STATE"/claude-*.out "$tmp/t/" 2>/dev/null
  # Redact a copy: transcripts hold every command and tool result, tokens included. If redaction
  # fails (e.g. a token that breaks the sed script), nothing is uploaded.
  if ! sed -E "$(scrub_expr)" </dev/null >/dev/null 2>&1 \
     || ! find "$tmp/t" -type f -exec sed -E -i "$(scrub_expr)" {} + 2>>"$LOG"; then
    rm -rf "$tmp"
    log "warn: could not redact the transcripts — not uploaded"
    echo "**Transcripts upload:** not uploaded — redaction failed."
    return 0
  fi
  blob="$RUN_ID/transcripts.tar.gz"
  # The SAS goes in a 0600 curl config, never argv (/proc/*/cmdline is world-readable), and the
  # response body is discarded: nothing that echoes the URL reaches the log.
  ( umask 077; printf 'url = "https://%s.blob.core.windows.net/%s/%s?%s"\n' \
      "$acct" "$cont" "$blob" "$TRANSCRIPTS_SAS" >"$tmp/curl.cfg" )
  if tar -czf "$tmp/transcripts.tar.gz" -C "$tmp/t" . 2>>"$LOG" \
     && timeout 300 curl -sS --fail --config "$tmp/curl.cfg" -T "$tmp/transcripts.tar.gz" \
          -H "x-ms-blob-type: BlockBlob" -H "x-ms-version: 2021-08-06" -o /dev/null 2>>"$LOG"; then
    log "transcripts uploaded to $acct/$cont/$blob"
    echo "**Transcripts upload:** \`$acct/$cont/$blob\` — fetch with \`scripts/transcripts.sh --spec <spec.json>\`."
  else
    log "warn: transcripts upload failed (SAS expired, or its signer lacks write on $acct/$cont)"
    echo "**Transcripts upload:** upload FAILED — see the container log."
  fi
  rm -rf "$tmp"
  return 0
}

# Posts the "## Trace" comment at most once. Best-effort by design: it runs on the way to the delete,
# so every failure is a log line and a fallback body, never a reason to stop.
post_trace() {
  (( TRACE_POSTED )) && return 0
  TRACE_POSTED=1
  [[ -n "$ISSUE" ]] || { log "warn: no issue to post the trace into"; return 0; }
  local body
  if ! body=$(timeout "$TRACE_TIMEOUT" "$TRACE_SH" "$STATE" "${1:-}" 2>>"$LOG" | scrub) \
     || [[ "$body" != "## Trace"* ]]; then
    log "warn: trace.sh failed or timed out — posting a fallback trace"
    body="## Trace
_trace.sh failed or timed out; nothing more was recorded._${1:+

$1}"
  fi
  timeout 60 gh issue comment "$ISSUE" --repo "$REPO" --body "$body" >/dev/null 2>>"$LOG" \
    || log "warn: could not post the trace comment"
  return 0
}

# Every path that ends the run lands here (DONE, force_land, SIGTERM/SIGINT via force_land). Order:
# MI login once → transcripts upload → trace → delete. The trace is posted before the delete decision
# so it exists even when the delete cannot happen; nothing before the delete can stop it.
self_delete() {
  (( SELF_DELETE_RAN )) && return 0
  SELF_DELETE_RAN=1
  local mi_ok=0 note newest
  # A TERM during `wait` in run_claude never returns there, so the call that was running (usually
  # the costliest) would be missing from the trace. Save it unless it was already saved.
  newest=$(ls -t "$STATE"/claude-*.out 2>/dev/null | head -1)
  if [[ -s "$STATE/claude.out" && ( -z "$newest" || "$STATE/claude.out" -nt "$newest" ) ]]; then
    save_claude_out term
  fi
  # The upload needs no login (it carries its own SAS); the login is for the delete below.
  note=$(upload_transcripts)
  post_trace "$note"
  { az login --identity ${AZURE_CLIENT_ID:+--username "$AZURE_CLIENT_ID"} >/dev/null 2>&1 \
      || az login --identity >/dev/null 2>&1; } && mi_ok=1

  # Escape hatch for debugging a failing run: the container is the only place the full log exists
  # (ACI keeps 16 KB after stop, and nothing at all once the group is deleted).
  if [[ "${AUTODEV_NO_SELF_DELETE:-0}" == "1" ]]; then
    log "AUTODEV_NO_SELF_DELETE=1 — leaving the container group up for inspection. DELETE IT MANUALLY."
    return 0
  fi
  (( mi_ok )) || { log "warn: MI login failed — container will NOT self-delete (reaper will catch it)"; return 0; }
  log "self-deleting $CG"
  az container delete --resource-group "$RG" --name "$CG" --yes >/dev/null 2>&1 &
  sleep "$DELETE_WAIT"
}

trap 'FAIL_REASON="received SIGTERM"; force_land' TERM
trap 'FAIL_REASON="received SIGINT";  force_land' INT

# ── rails ──────────────────────────────────────────────────────────────────────────────────────
# The wall timer must kill the `claude` CHILD, not just signal bash. Bash defers trap handlers until
# the current foreground command returns, so signalling $$ alone leaves a wedged inference running
# until it finishes — which for a hung stream is never.
( sleep "$WALL"
  log "wall-clock cap ${WALL}s reached"
  kill -TERM "$(cat "$STATE/claude.pid" 2>/dev/null)" 2>/dev/null
  sleep 15
  kill -KILL "$(cat "$STATE/claude.pid" 2>/dev/null)" 2>/dev/null
  kill -TERM $$ ) &
WALL_PID=$!

stall_watchdog() {
  local last_sig="" sig now
  while sleep 60; do
    sig="$( (cd "$WORK" 2>/dev/null && git rev-parse HEAD 2>/dev/null) )|$(stat -c %Y "$STATE/tests.stamp" 2>/dev/null)"
    if [[ "$sig" != "$last_sig" ]]; then last_sig="$sig"; date +%s >"$STATE/progress.stamp"; continue; fi
    now=$(date +%s)
    if (( now - $(cat "$STATE/progress.stamp" 2>/dev/null || echo "$now") > STALL )); then
      log "stall: no commit and no test run in ${STALL}s"
      if [[ -f "$STATE/stalled" ]]; then
        touch "$STATE/stalled2"                    # second strike → EXECUTE gate force-lands
      else
        touch "$STATE/stalled"
        # Actually interrupt the session; run_claude then returns nonzero and the resilient wrapper
        # resumes with a recovery prompt. Merely touching a file actuates nothing.
        kill -TERM "$(cat "$STATE/claude.pid" 2>/dev/null)" 2>/dev/null
      fi
      date +%s >"$STATE/progress.stamp"
    fi
  done
}
date +%s >"$STATE/progress.stamp"
stall_watchdog & STALL_PID=$!

# ── bootstrap ──────────────────────────────────────────────────────────────────────────────────
write_status

# The planner is the ONE thing that varies between runner images: the shareable image carries only
# the superpowers planner, a private image may add others. Resolve it here, in the first seconds of
# BOOTSTRAP, rather than at PLAN — a spec naming a planner this image does not carry should cost 30
# seconds and a clear message, not the 20 minutes the stall watchdog needs to notice a wedged run.
PLANNER_FILE="$PLANNERS/$PLANNER.txt"
PLANNER_PLUGINS="$PLANNERS/$PLANNER.plugins"
[[ -f "$PLANNER_FILE" ]] || die_soft \
  "planner '$PLANNER' is not in this image (carries: $(cd "$PLANNERS" 2>/dev/null && echo *.txt | sed 's/\.txt//g')) — launch against a matching image or change plan.planner"
[[ -f "$PLANNER_PLUGINS" ]] || die_soft \
  "planner '$PLANNER' has no .plugins manifest — the image was built wrong"
PLANNER_BLOCK=$(cat "$PLANNER_FILE")

# Every plugin the planner declares is REQUIRED, not best-effort. superpowers is on all of them:
# test-driven-development drives the execute loop, systematic-debugging is how a stuck run recovers
# with nobody to ask, verification-before-completion is why "done" means verified rather than merely
# asserted. Plugins are baked into the image, never fetched, so a missing directory means the image
# was built wrong — failing loudly beats running an undisciplined agent for 4h.
declare -a PLUGIN_ARGS=()
while read -r p || [[ -n "$p" ]]; do   # `|| [[ -n ]]` so a manifest with no trailing newline keeps its last line
  [[ -z "$p" || "$p" == \#* ]] && continue
  [[ -f "$PLUGINS/$p/.claude-plugin/plugin.json" ]] || die_soft \
    "planner '$PLANNER' needs plugin '$p', missing from image at $PLUGINS/$p — rebuild the runner image"
  PLUGIN_ARGS+=(--plugin-dir "$PLUGINS/$p")
done <"$PLANNER_PLUGINS"
(( ${#PLUGIN_ARGS[@]} )) || die_soft "planner '$PLANNER' declares no plugins — the image was built wrong"
log "planner: $PLANNER · plugins ok: $(tr '\n' ' ' <"$PLANNER_PLUGINS")"

/opt/autodev/repo-guard.sh || die_soft "repo guard refused to initialise — refusing to run unconfined"

log "cloning $REPO"
# Start from the spec's base branch, which need not be the GitHub default: a repo whose work flows
# feature -> dev -> ... -> main keeps `main` far behind, and branching from it hands the agent a
# near-empty tree. Only when that branch doesn't exist does the clone fall back to the default.
CLONE_URL="https://x-access-token:${GH_TOKEN}@github.com/${REPO}.git"
if [[ -n "$BASE" && "$BASE" != "null" ]] \
   && git clone --depth 50 --branch "$BASE" "$CLONE_URL" "$WORK" >>"$LOG" 2>&1; then
  BASE_FROM_SPEC=1
else
  log "warn: could not clone spec base branch '$BASE' — falling back to the repo default"
  rm -rf "$WORK"; BASE_FROM_SPEC=0
  git clone --depth 50 "$CLONE_URL" "$WORK" >>"$LOG" 2>&1 \
    || die_soft "clone failed — check PAT contents:read and repo name"
fi
unset CLONE_URL
# Strip the token out of .git/config immediately. Left in place it persists the all-repo PAT to disk
# where a prompt-injected agent can read it, AND it bypasses the credential helper entirely (git
# skips helpers when the URL already carries credentials), disabling the repo guard's push control.
git -C "$WORK" remote set-url origin "https://github.com/${REPO}.git"
cd "$WORK" || die_soft "cannot enter worktree"

# After a fallback clone, trust the clone over the spec: a wrong default_branch makes
# `git rev-list "$BASE..HEAD"` fail, and COMMITS collapses to 0 — force-landing a run that actually
# succeeded. A clone of the spec's own branch already has $BASE checked out, so it keeps it.
real_base=$(git symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null | sed 's#^origin/##')
if [[ "$BASE_FROM_SPEC" -eq 0 && -n "$real_base" && "$real_base" != "$BASE" ]]; then
  log "warn: spec default_branch '$BASE' != repo default '$real_base' — using '$real_base'"; BASE="$real_base"
fi

git config user.name "autodev[bot]"; git config user.email "autodev@users.noreply.github.com"
mkdir -p .git/info   # a fresh clone does not always create info/, and the redirect fails silently
printf '/.autodev/\n.venv/\nnode_modules/\ntarget/\n' >>.git/info/exclude
git checkout -b "$BRANCH" >>"$LOG" 2>&1 || die_soft "branch $BRANCH already exists"

/opt/autodev/bootstrap-project.sh "$WORK" "$STATE" 2>&1 | tee -a "$LOG"

# Retried, not single-shot. Azure data-plane RBAC is eventually consistent: a freshly-assigned role
# flaps between 401 and 200 for several minutes. A one-shot check would force-land a healthy run
# purely because the container started before the assignment settled.
smoke_ok=0
for attempt in 1 2 3 4 5; do
  # Combined output to a DEDICATED file. Previously claude's stderr went to $LOG and the diagnostic
  # tailed $LOG — which log() also writes to — so it echoed itself recursively and never showed the
  # actual error.
  claude -p 'reply with exactly: ready' --output-format json \
    ${ANTHROPIC_DEFAULT_HAIKU_MODEL:+--model "$ANTHROPIC_DEFAULT_HAIKU_MODEL"} \
    >"$STATE/smoke.out" 2>&1
  smoke_rc=$?
  if jq -e '.is_error==false' <<<"$(tail -1 "$STATE/smoke.out")" >/dev/null 2>&1; then
    smoke_ok=1; break
  fi
  log "smoke attempt $attempt rc=$smoke_rc: $(tr '\n' ' ' <"$STATE/smoke.out" | head -c 500)"
  sleep 20
done
(( smoke_ok )) || die_soft "provider smoke test failed 5x: $(tr '\n' ' ' <"$STATE/smoke.out" | head -c 500)"
log "provider ok"

/opt/autodev/heartbeat.sh "$STATE" "$REPO" "$RUN_ID" & HB_PID=$!

# ── claude driver ──
# claude.out is overwritten by the next call; the trace reports cost/turns/models for each one, so
# each result is kept as claude-<HHMMSS>-rc<rc>.out (with a -N suffix when that name is taken).
save_claude_out() {
  local base dest n=1
  base="$STATE/claude-$(date -u +%H%M%S)-rc$1"; dest="$base.out"
  while [[ -e "$dest" ]]; do n=$((n + 1)); dest="$base-$n.out"; done
  cp "$STATE/claude.out" "$dest" 2>/dev/null
}

SESSION=""
run_claude() {
  local prompt="$1" resume="${2:-}" out remaining rc cpid
  remaining=$(awk -v b="$BUDGET" -v s="$SPENT" 'BEGIN{r=b-s; print (r>0?r:0)}')
  if awk -v r="$remaining" 'BEGIN{exit !(r<=0.01)}'; then
    FAIL_REASON="spend cap \$$BUDGET exhausted"; return 1
  fi

  local -a args=(-p "$prompt" --output-format json --dangerously-skip-permissions
                 --max-budget-usd "$remaining" --settings /opt/autodev/claude-settings.json
                 "${PLUGIN_ARGS[@]}")
  [[ -n "$resume" ]] && args+=(--resume "$resume")

  # Background + wait, so bash can service TERM while claude runs, and so the rails have a PID to
  # kill. A command substitution here would make the whole run uninterruptible.
  # Without GH_TOKEN (gh and git get it from $STATE/gh_token through the repo guard) or the spec
  # (already unset above; stripped here too so no later change can hand it back).
  env -u GH_TOKEN -u AUTODEV_SPEC -u AUTODEV_TRANSCRIPTS_SAS claude "${args[@]}" >"$STATE/claude.out" 2>>"$LOG" &
  cpid=$!; echo "$cpid" >"$STATE/claude.pid"
  wait "$cpid"; rc=$?
  rm -f "$STATE/claude.pid"
  save_claude_out "$rc"
  out=$(tail -1 "$STATE/claude.out" 2>/dev/null)

  if (( rc != 0 )); then
    FAIL_REASON="claude exited $rc: $(tail -3 "$LOG" | tr '\n' ' ' | head -c 200)"; return 1
  fi
  [[ -n "$out" ]] || { FAIL_REASON="claude produced no output"; return 1; }
  jq -e . <<<"$out" >/dev/null 2>&1 || { FAIL_REASON="claude last line is not JSON"; return 1; }

  local cost; cost=$(jq -r '.total_cost_usd // 0' <<<"$out")
  SESSION=$(jq -r '.session_id // ""' <<<"$out")
  if awk -v c="$cost" 'BEGIN{exit !(c>0)}'; then
    SPENT=$(awk -v s="$SPENT" -v c="$cost" 'BEGIN{printf "%.4f", s+c}')
  else
    log "warn: total_cost_usd absent/zero — SPEND RAIL NOT ENFORCED this invocation"
  fi
  write_status
  jq -r '.result // ""' <<<"$out" >"$STATE/last_result.txt"

  if jq -e '.is_error==true' <<<"$out" >/dev/null 2>&1; then
    FAIL_REASON="claude error: $(jq -r '.result // .stop_reason // "unknown"' <<<"$out" | head -c 300)"
    return 1
  fi
  return 0
}

# Called WITHOUT command substitution everywhere. A $( ) wrapper runs this in a subshell, discarding
# SPENT/SESSION/FAIL_REASON — which silently doubles the effective budget and erases the error text.
run_claude_resilient() {
  run_claude "$1" && return 0
  log "retrying after: $FAIL_REASON"
  write_status retrying
  rm -f "$STATE/stalled"
  run_claude "You were interrupted. Previous failure: ${FAIL_REASON}
Re-read $STATE/commands.json and the git log, work out where you actually got to, and continue.
Do not restart from scratch and do not repeat completed work." "$SESSION"
}

# ── PLAN ───────────────────────────────────────────────────────────────────────────────────────
set_phase PLAN

# The RUNNER files the issue, before planning — it is not delegated to the model.
# Previously the model was asked to create it and the runner then tried to find it by label, falling
# back to scraping the last integer out of the model's prose. When the model skipped the step, that
# fallback matched a number in ordinary text and the run posted its status into an UNRELATED,
# already-closed issue. Creating it here makes the number knowable, correctly labelled, and available
# to the heartbeat from the first tick.
# Labels must already exist — `gh issue create --label` does NOT create them, it fails the whole
# command with "could not add label: not found". That killed the run before it filed anything.
gh label create "autodev" --repo "$REPO" --color 0E8A16 --description "autonomous dev run" >/dev/null 2>&1 || true
gh label create "autodev:$RUN_ID" --repo "$REPO" --color C5DEF5 --description "autodev run $RUN_ID" >/dev/null 2>&1 || true

ISSUE=$(gh issue create --repo "$REPO" \
  --title "[autodev] $(printf '%.70s' "$GOAL")" \
  --label "autodev" --label "autodev:$RUN_ID" \
  --body "## Goal
$GOAL

## Acceptance criteria
$(jq -r '.acceptance[]? | "- [ ] " + .' "$STATE/spec.json")

## Plan
_planning in progress…_

---
autodev run \`$RUN_ID\` · branch \`$BRANCH\`" 2>>"$LOG" | grep -oE '[0-9]+$') || true
if [[ -z "$ISSUE" ]]; then
  log "warn: labelled issue create failed; retrying without labels"
  ISSUE=$(gh issue create --repo "$REPO" --title "[autodev] $(printf '%.70s' "$GOAL")" \
    --body "## Goal
$GOAL

## Plan
_planning in progress…_

---
autodev run \`$RUN_ID\` · branch \`$BRANCH\`" 2>>"$LOG" | grep -oE '[0-9]+$') || true
fi
[[ -n "$ISSUE" ]] || die_soft "could not create the plan issue: $(tail -3 "$LOG" | tr '\n' ' ' | head -c 250)"
log "plan issue #$ISSUE"
write_status
PLAN_PROMPT=$(cat <<EOF
You are running fully autonomously inside a disposable container. No human will answer questions.
When something is ambiguous, choose the most conservative interpretation, write the assumption down,
and continue.

GOAL: $GOAL

ACCEPTANCE CRITERIA:
$(jq -r '.acceptance[]? | "- " + .' "$STATE/spec.json")

SCOPE — you may modify: $(jq -r '.scope.allow // ["**"] | join(", ")' "$STATE/spec.json")
SCOPE — you must NOT modify: $(jq -r '.scope.deny // [] | join(", ")' "$STATE/spec.json")
Never use 'git commit --no-verify' or alter core.hooksPath; the scope guard depends on that hook.

Discovered project commands are in $STATE/commands.json. If "confidence" is not "high", establish the
real build/test commands empirically FIRST and rewrite that file — every TDD cycle downstream depends
on the test command being right, and a wrong one produces a green run that proved nothing.

$PLANNER_BLOCK

GitHub issue #$ISSUE on $REPO has already been created for this run. Do NOT create another one.
Edit its body with \`gh issue edit $ISSUE --repo $REPO --body-file <file>\`, replacing the
"## Plan" section with a markdown checklist, one line per task, keeping the Goal and Acceptance
sections intact.
EOF
)
run_claude_resilient "$PLAN_PROMPT" || die_soft "planning failed: $FAIL_REASON"
log "plan recorded in issue #$ISSUE"
milestone "**PLAN complete.** Executing on \`$BRANCH\`. Spend so far: \$$SPENT"

# ── EXECUTE ────────────────────────────────────────────────────────────────────────────────────
set_phase EXECUTE
EXEC_PROMPT=$(cat <<EOF
Implement the plan in GitHub issue #$ISSUE on $REPO, strictly test-first.

Use the superpowers:test-driven-development skill — it is installed and it defines the loop below.
Two more installed skills matter here because no human can rescue you:
  - superpowers:systematic-debugging — use it for ANY test failure or unexpected behaviour before
    proposing a fix. Guessing at a plausible cause is how an unattended run burns hours.
  - superpowers:verification-before-completion — use it before you declare anything done. Run the
    command and read the output; never claim green from memory.

For every task, in order:
  1. RED     — write a test that fails for the right reason. Run it. Confirm it fails.
  2. GREEN   — minimum code to pass. Run the tests.
  3. REFACTOR— tidy while green.
  4. COMMIT  — one focused conventional commit.
  5. Tick that task's checkbox in issue #$ISSUE.

After each test run write the outcome to $STATE/test_result (e.g. "47 pass / 0 fail") and the command
to $STATE/test_cmd — those feed the live status a human is watching.

If the plan turns out to be wrong, revise it: edit the issue body and append to "## Plan changes" a
one-line note on what changed and why. A revised plan is a good outcome; silently diverging is not.

Run lint and typecheck from $STATE/commands.json before your final commit.
Never use 'git commit --no-verify'.

You cannot ask for help. If stuck, try another approach and record the dead ends in a comment on
issue #$ISSUE so the next reader does not repeat them.

Stop when every acceptance criterion is satisfied.
EOF
)
run_claude_resilient "$EXEC_PROMPT" || die_soft "execution failed: $FAIL_REASON"
[[ -f "$STATE/stalled2" ]] && die_soft "stalled twice — no progress in ${STALL}s"

COMMITS=$(git rev-list --count "$BASE..HEAD" 2>/dev/null || echo 0)
[[ "$COMMITS" -gt 0 ]] || die_soft "execution produced no commits"

# ── LAND ───────────────────────────────────────────────────────────────────────────────────────
set_phase LAND
git push -u origin "$BRANCH" >>"$LOG" 2>&1 || die_soft "push failed after $COMMITS commits"

if [[ "$PR_MODE" != "none" ]]; then
  declare -a pr_args=(--repo "$REPO" --head "$BRANCH" --base "$BASE"
    --title "$(git log -1 --pretty=%s)"
    --body "Closes #$ISSUE

Autonomous run \`$RUN_ID\`. $COMMITS commits, test-first.

**Goal:** $GOAL

$(jq -r '.acceptance[]? | "- [x] " + .' "$STATE/spec.json")")
  [[ "$PR_MODE" == "draft" ]] && pr_args+=(--draft)
  while IFS= read -r l; do [[ -n "$l" ]] && pr_args+=(--label "$l"); done \
    < <(jq -r '.landing.labels[]?' "$STATE/spec.json")
  PR_URL=$(gh pr create "${pr_args[@]}" 2>/dev/null) || log "warn: PR creation failed (branch is pushed)"
fi

LANDED=1
set_phase DONE
milestone "## Done
Branch \`$BRANCH\` · **$COMMITS commits** · spend \$$SPENT
${PR_URL:+PR: $PR_URL}"
log "complete: $COMMITS commits, \$$SPENT, ${PR_URL:-no PR}"

kill "${WALL_PID:-}" "${STALL_PID:-}" "${HB_PID:-}" 2>/dev/null
flush_status                            # final render, or the pinned comment freezes mid-run
self_delete
exit 0

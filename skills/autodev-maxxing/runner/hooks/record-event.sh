#!/usr/bin/env bash
# PostToolUse hook: appends one line to events.jsonl per tool call.
#
# A hook rather than asking Claude to narrate, because a hook fires whether or not the model
# remembers. For an unattended run, "status stopped updating" must mean "the run is wedged" and never
# "the model got absorbed and stopped mentioning things" — the stall watchdog is only trustworthy
# because of that distinction.
#
# Also stamps tests.stamp, which is half the watchdog's progress signal.

set -uo pipefail
readonly STATE=/home/autodev/state
readonly EVENTS="$STATE/events.jsonl"
mkdir -p "$STATE"

payload=$(cat 2>/dev/null) || exit 0
[[ -n "$payload" ]] || exit 0
tool=$(jq -r '.tool_name // "?"' <<<"$payload" 2>/dev/null)

case "$tool" in
  Bash)      summary=$(jq -r '.tool_input.command // ""' <<<"$payload" 2>/dev/null | tr '\n' ' ') ;;
  Edit|Write|NotebookEdit|Read)
             summary=$(jq -r '.tool_input.file_path // ""' <<<"$payload" 2>/dev/null) ;;
  Grep|Glob) summary=$(jq -r '.tool_input.pattern // ""' <<<"$payload" 2>/dev/null) ;;
  Task|Skill) summary=$(jq -r '.tool_input.description // .tool_input.skill // ""' <<<"$payload" 2>/dev/null) ;;
  *)         summary="" ;;
esac

# Redact before storing, not before publishing. These strings are rendered into a GitHub issue
# comment every 60s and into the force-land PR body, both potentially public, and a Bash command is
# exactly the shape that carries a token (`git push https://x-access-token:...@github.com/...`).
summary=$(sed -E 's/(github_pat_|ghp_|ghs_|gho_|ghu_|ghr_)[A-Za-z0-9_]{20,}/<redacted>/g
                  s/sk-ant-[A-Za-z0-9_-]{20,}/<redacted>/g
                  s#://[^/@ ]+:[^/@ ]+@#://<redacted>@#g' <<<"${summary//$'\n'/ }")
summary=$(printf '%.140s' "$summary")

jq -cn --arg t "$(date -u +%H:%M:%SZ)" --arg k "$tool" --arg s "$summary" \
  '{t:$t,kind:$k,summary:$s}' >>"$EVENTS" 2>/dev/null

# Progress signal for the stall watchdog. Deliberately broad: a false positive delays the watchdog by
# one interval, whereas a miss force-lands a healthy run. `make check`, `./gradlew build`, `tox` and
# `npm run verify` are all real project test commands that a narrow pattern would never stamp.
if [[ "$tool" == "Bash" ]]; then
  case "${summary,,}" in
    *test*|*pytest*|*jest*|*vitest*|*rspec*|*tox*|*nox*|*check*|*verify*|*spec*|*gradlew*|*mvn*|*cargo*|*"go "*|*make*|*npm*|*pnpm*|*yarn*)
      touch "$STATE/tests.stamp" ;;
  esac
fi

# Bound the file; a long run emits tens of thousands of events and only the tail is ever read.
# $$-suffixed tmp: a fixed name races between concurrent hook invocations and can tear the file the
# status renderer is reading.
if (( $(wc -l <"$EVENTS" 2>/dev/null || echo 0) > 5000 )); then
  tail -2000 "$EVENTS" >"$EVENTS.$$.tmp" 2>/dev/null && mv "$EVENTS.$$.tmp" "$EVENTS"
  rm -f "$EVENTS.$$.tmp"
fi
exit 0

#!/usr/bin/env bash
# Prints a markdown "## Trace" of what this run's Claude sessions did (subagents, skills, tools,
# models, cost per claude -p call). The transcripts it reads die with the container, and the status
# comment only ever sampled 5 calls a minute, so this is the only lasting record of how a run worked.
#
#   trace.sh <state dir> [note]     note: one extra line, e.g. the transcripts upload result
#
# Never fails: self_delete posts whatever this prints, and a trace must not cost the delete.
set -uo pipefail
STATE=${1:-/home/autodev/state}
NOTE=${2:-}
CFG=${CLAUDE_CONFIG_DIR:-/home/autodev/.claude}
readonly CAP=60000   # GitHub rejects comments over 65536 chars

main=(); sub=()
while IFS= read -r f; do
  case "$f" in */subagents/*|*/agent-*.jsonl) sub+=("$f") ;; *) main+=("$f") ;; esac
done < <(find "$CFG/projects" -name '*.jsonl' -type f 2>/dev/null | sort)

uses() {  # tool_use blocks of the given files, one compact JSON object each
  (( $# )) || return 0
  jq -c 'select(.type=="assistant") | .message.content[]? | select(.type=="tool_use")
         | {name, st: .input.subagent_type, d: .input.description, sk: .input.skill}' "$@" 2>/dev/null
}
# Scrub before cutting to 100 chars: a cut through a token leaves a fragment no pattern matches.
agents() { uses "$@" | jq -r 'select(.name=="Agent" or .name=="Task")
  | "- `" + (.st // "general-purpose") + "`: " + ((.d // "") | gsub("\n"; " "))' | scrub \
  | sed -E 's/^(- `[^`]*`: .{0,100}).*/\1/'; }
skills() { uses "$@" | jq -r 'select(.name=="Skill") | "- " + (.sk // "?")'; }
# "Bash 12, Read 7" — most used first.
tools()  { uses "$@" | jq -r .name | sort | uniq -c | sort -rn | awk '{printf "%s%s %s", (NR>1?", ":""), $2, $1}'; }
models() {
  (( $# )) || return 0
  jq -r 'select(.type=="assistant") | .message.model // empty' "$@" 2>/dev/null \
    | sort | uniq -c | sort -rn | awk '{printf "%s%s x%s", (NR>1?", ":""), $2, $1}'
}
or_none() { [[ -n "$1" ]] && printf '%s\n' "$1" || echo "- none"; }

# Same expressions as entrypoint.sh scrub(): descriptions and prompts can quote anything.
scrub() {
  sed -E "s#(ghp_|gho_|ghs_|ghu_|ghr_|github_pat_)[A-Za-z0-9_]{20,}#<redacted>#g
          s#sk-ant-[A-Za-z0-9_-]{20,}#<redacted>#g
          s#://[^/@[:space:]]+:[^/@[:space:]]+@#://<redacted>@#g
          ${GH_TOKEN:+s#${GH_TOKEN}#<redacted>#g}"
}

side=0
(( ${#main[@]} )) && side=$(jq -r 'select(.isSidechain==true) | 1' "${main[@]}" 2>/dev/null | wc -l)

body=$({
  echo "## Trace"
  echo "Claude Code \`$(claude --version 2>/dev/null | head -1)\`"
  [[ -n "$NOTE" ]] && { echo; echo "$NOTE"; }
  echo
  echo "**Transcripts:** ${#main[@]} main session file(s), ${#sub[@]} subagent file(s), $side sidechain message(s) in the main files."
  echo
  echo "**Agent/Task calls from the main sessions:**"
  or_none "$(agents "${main[@]}")"
  echo
  echo "**Agent/Task calls from inside subagents:**"
  or_none "$(agents "${sub[@]}")"
  echo
  echo "**Skills loaded:**"
  or_none "$(skills "${main[@]}" "${sub[@]}" | sort | uniq)"
  echo
  t=$(tools "${main[@]}"); echo "**Tool calls, main sessions:** ${t:-none}"
  echo
  t=$(tools "${sub[@]}"); echo "**Tool calls, subagents:** ${t:-none}"
  echo
  echo "**Models:** main: $(models "${main[@]}") · subagents: $(models "${sub[@]}")"
  echo
  echo "**Each claude -p call:**"
  n=0
  # Oldest first by mtime: the HHMMSS names do not sort across midnight UTC.
  while IFS= read -r o; do
    [[ -f "$o" ]] || continue
    n=$((n + 1))
    # Empty: claude was killed before it printed a result.
    [[ -s "$o" ]] || { echo "- $(basename "$o" .out): no result (killed mid-call?)"; continue; }
    tail -1 "$o" | jq -r --arg n "$(basename "$o" .out)" '"- " + $n + ": $" + ((.total_cost_usd // 0) * 100 | round / 100 | tostring)
      + ", " + ((.num_turns // 0) | tostring) + " turns, " + ((.duration_ms // 0) / 60000 | floor | tostring) + " min; "
      + ((.modelUsage // {}) | to_entries | map(.key + " $" + ((.value.costUSD // 0) * 100 | round / 100 | tostring)) | join(", "))' \
      2>/dev/null || echo "- $(basename "$o" .out): result not JSON"
  done < <(ls -tr "$STATE"/claude-*.out 2>/dev/null)
  (( n )) || echo "- none"
} | scrub)

# Cut on a line boundary so a truncated trace never ends mid-token or mid-code-span.
if (( $(printf '%s' "$body" | wc -c) > CAP )); then
  printf '%s' "$body" | head -c $((CAP - 200)) | sed '$d'
  echo
  echo "_… trace truncated at ${CAP} chars (GitHub comment limit)._"
else
  printf '%s\n' "$body"
fi
exit 0

#!/usr/bin/env bash
# trace.sh: markdown summary of a run's transcripts (main + subagents) and claude -p results.
source "$(dirname "$0")/lib.sh"
mk_stubs
TRACE="$RUNNER/trace.sh"
export CLAUDE_CONFIG_DIR="$TMP/cfg"
STATE="$TMP/state"; mkdir -p "$STATE" "$CLAUDE_CONFIG_DIR/projects/-w/s1/subagents"

# One assistant line holding the given tool_use blocks.
asst() {  # model json-array-of-blocks
  jq -cn --arg m "$1" --argjson c "$2" '{type:"assistant",message:{model:$m,content:$c}}'
}
use() { jq -cn --arg n "$1" --argjson i "${2:-{\}}" '{type:"tool_use",name:$n,input:$i}'; }

M="$CLAUDE_CONFIG_DIR/projects/-w/s1.jsonl"
S="$CLAUDE_CONFIG_DIR/projects/-w/s1/subagents/agent-a1.jsonl"
{
  echo '{"type":"user","message":{"content":"hi"}}'
  asst claude-opus-5-5 "[$(use Agent '{"subagent_type":"Explore","description":"Map runner"}')]"
  asst claude-opus-5-5 "[$(use Skill '{"skill":"superpowers:brainstorming"}'),$(use Bash '{"command":"ls"}')]"
  asst claude-opus-5-5 "[$(use Bash '{"command":"pwd"}'),$(use Read '{"file_path":"/a"}'),{\"type\":\"text\",\"text\":\"x\"}]"
} >"$M"
{
  asst claude-haiku-5-5 "[$(use Read),$(use Read),$(use Read)]"
  asst claude-haiku-5-5 "[$(use Grep),$(use Task '{"subagent_type":"general-purpose","description":"nested look"}')]"
} >"$S"
echo '{"type":"result","total_cost_usd":5.854,"num_turns":42,"duration_ms":1800000,"modelUsage":{"claude-opus-5-5":{"costUSD":5.854}}}' \
  >"$STATE/claude-101500-rc0.out"

out=$(bash "$TRACE" "$STATE" "transcripts: upload skipped (test)"); rc=$?
assert_eq "exits 0" 0 "$rc"
assert_eq "first line is the ## Trace header" "## Trace" "$(head -1 <<<"$out")"
assert_contains "Claude Code version" "$out" "9.9.9 (Claude Code)"
assert_contains "file counts" "$out" "1 main session file(s), 1 subagent file(s)"
main_part=$(sed -n '/from the main sessions/,/from inside subagents/p' <<<"$out")
sub_part=$(sed -n '/from inside subagents/,/Skills loaded/p' <<<"$out")
assert_contains "main Agent call listed" "$main_part" '- `Explore`: Map runner'
assert_contains "in-subagent Task call listed" "$sub_part" '- `general-purpose`: nested look'
assert_not_contains "main Agent call not under subagents" "$sub_part" "Map runner"
assert_contains "skill listed" "$out" "- superpowers:brainstorming"
assert_contains "main tool counts" "$(grep 'Tool calls, main' <<<"$out")" "Bash 2"
assert_contains "subagent tool counts" "$(grep 'Tool calls, subagents' <<<"$out")" "Read 3"
models=$(grep '^\*\*Models' <<<"$out")
assert_contains "main model" "${models%%subagents:*}" "claude-opus-5-5"
assert_contains "subagent model" "${models##*subagents:}" "claude-haiku-5-5"
assert_contains "claude -p call line" "$out" '- claude-101500-rc0: $5.85, 42 turns, 30 min; claude-opus-5-5 $5.85'
assert_contains "note argument printed" "$out" "transcripts: upload skipped (test)"

# Empty tree: still a valid trace, never a failure.
out=$(CLAUDE_CONFIG_DIR="$TMP/empty" bash "$TRACE" "$TMP/nostate"); rc=$?
assert_eq "empty tree exits 0" 0 "$rc"
assert_contains "empty tree prints none" "$out" "- none"
assert_contains "empty tree counts" "$out" "0 main session file(s), 0 subagent file(s)"

# Redaction of token shapes that reach the output through descriptions.
pat="ghp_$(printf 'a%.0s' {1..36})"; ghpat="github_pat_$(printf 'c%.0s' {1..40})"
ant="sk-ant-$(printf 'b%.0s' {1..30})"; secret="tok$(printf 'z%.0s' {1..30})"
asst claude-opus-5-5 "[$(use Agent "$(jq -cn --arg d "$pat $ghpat $ant https://u:p@h/x $secret" '{subagent_type:"x",description:$d}')")]" >>"$M"
out=$(GH_TOKEN="$secret" bash "$TRACE" "$STATE")
for t in "$pat" "$ghpat" "$ant" "u:p@" "$secret"; do assert_not_contains "redacts ${t:0:12}" "$out" "$t"; done
assert_contains "redaction marker" "$out" "<redacted>"

# A token straddling the 100-char description cut must still be redacted (scrub before cutting).
edge="$(printf 'e%.0s' {1..90}) ghp_$(printf 'f%.0s' {1..36})"
asst claude-opus-5-5 "[$(use Agent "$(jq -cn --arg d "$edge" '{subagent_type:"x",description:$d}')")]" >>"$M"
out=$(bash "$TRACE" "$STATE")
assert_not_contains "token at the cut boundary redacted" "$out" "ghp_ffff"

# An empty result file (claude killed mid-call) still gets a line.
: >"$STATE/claude-235959-rc143.out"
out=$(bash "$TRACE" "$STATE")
assert_contains "empty result listed" "$out" "- claude-235959-rc143: no result"
rm -f "$STATE/claude-235959-rc143.out"

# Cap below GitHub's 65536-char comment limit, with a visible marker.
for i in $(seq 1 800); do
  asst claude-opus-5-5 "[$(use Agent "$(jq -cn --arg d "$(printf 'd%.0s' {1..95}) $i" '{subagent_type:"x",description:$d}')")]"
done >>"$M"
out=$(bash "$TRACE" "$STATE")
assert_true "output capped at 60000 bytes (got ${#out})" test "$(printf '%s' "$out" | wc -c)" -le 60000
assert_contains "truncation marker" "$out" "truncated"

# Dockerfile ships it executable.
df="$RUNNER/Dockerfile"
assert_true "Dockerfile copies trace.sh" grep -qE '^COPY .*trace\.sh' "$df"
assert_true "Dockerfile asserts trace.sh is executable" grep -q 'test -x /opt/autodev/trace.sh' "$df"
finish

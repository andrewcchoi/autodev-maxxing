#!/usr/bin/env bash
# record-event.sh: one events.jsonl line per tool call, with a readable, redacted summary.
source "$(dirname "$0")/lib.sh"
mk_stubs
export AUTODEV_STATE="$TMP/state"
HOOK="$RUNNER/hooks/record-event.sh"

last_summary() { tail -1 "$AUTODEV_STATE/events.jsonl" | jq -r .summary; }
fire() { printf '%s' "$1" | bash "$HOOK"; }

fire '{"tool_name":"Agent","tool_input":{"subagent_type":"Explore","description":"Map runner"}}'
assert_eq "Agent records subagent_type: description" "Explore: Map runner" "$(last_summary)"

fire '{"tool_name":"Task","tool_input":{"description":"old style"}}'
assert_eq "Task without subagent_type is general-purpose" "general-purpose: old style" "$(last_summary)"

fire '{"tool_name":"Skill","tool_input":{"skill":"superpowers:brainstorming"}}'
assert_eq "Skill records the skill name" "superpowers:brainstorming" "$(last_summary)"

fire '{"tool_name":"Read","agent_type":"Explore","agent_id":"a1","tool_input":{"file_path":"/x/y"}}'
assert_eq "call inside a subagent is prefixed" "[in Explore] /x/y" "$(last_summary)"

fire '{"tool_name":"Read","tool_input":{"file_path":"/x/z"}}'
assert_eq "main-session call has no prefix" "/x/z" "$(last_summary)"

tok="ghp_$(printf 'a%.0s' {1..36})"; ant="sk-ant-$(printf 'b%.0s' {1..30})"
fire "$(jq -cn --arg c "echo $tok $ant https://u:p@github.com/x" '{tool_name:"Bash",tool_input:{command:$c}}')"
s=$(last_summary)
assert_not_contains "ghp_ token redacted" "$s" "$tok"
assert_not_contains "sk-ant- token redacted" "$s" "$ant"
assert_not_contains "URL credentials redacted" "$s" "u:p@"
assert_contains "redaction marker present" "$s" "<redacted>"

seq 5001 | sed 's/.*/{"t":"x","kind":"k","summary":"s"}/' >"$AUTODEV_STATE/events.jsonl"
fire '{"tool_name":"Grep","tool_input":{"pattern":"p"}}'
n=$(wc -l <"$AUTODEV_STATE/events.jsonl")
assert_true "5000-line cap trims the file (got $n)" test "$n" -le 2001
finish

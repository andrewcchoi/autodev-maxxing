#!/usr/bin/env bash
# Runs every tests/test_*.sh in its own bash process and totals the PASS/FAIL lines they print.
# Needs only bash, jq, coreutils and the stubs in tests/stubs: no network, Azure or GitHub.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
pass=0; fail=0
for t in "$here"/test_*.sh; do
  [[ -n "${1:-}" && "$(basename "$t")" != *"$1"* ]] && continue
  out=$(bash "$t" 2>&1); rc=$?
  p=$(grep -c '^PASS ' <<<"$out"); f=$(grep -c '^FAIL ' <<<"$out")
  # A test file that dies before reporting must still count as a failure.
  (( rc != 0 && f == 0 )) && { f=1; out+=$'\n'"FAIL $(basename "$t") exited $rc"; }
  pass=$((pass + p)); fail=$((fail + f))
  grep -v '^PASS ' <<<"$out" | sed "s#^#[$(basename "$t" .sh)] #"
done
echo "$pass pass / $fail fail"
(( fail == 0 ))

#!/usr/bin/env bash
# Shared helpers for tests/test_*.sh. Each assert prints one PASS/FAIL line that run.sh counts.
# shellcheck disable=SC2034  # variables here are consumed by the sourcing test files
TESTS_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$TESTS_DIR/.." && pwd)
SKILL="$ROOT/skills/autodev-maxxing"
RUNNER="$SKILL/runner"
SCRIPTS="$SKILL/scripts"
_FAILED=0

# Tests run inside a live runner container, whose env carries the real spec, PAT and identity. A test
# that reaches real code with those set can push, comment or self-delete for real (it happened once:
# an eval of the whole entrypoint force-landed the run). Strip them before anything else runs.
unset AUTODEV_SPEC GH_TOKEN GITHUB_TOKEN GH_REPO AZURE_CLIENT_ID AUTODEV_NO_SELF_DELETE

pass() { echo "PASS $1"; }
fail() { echo "FAIL $1"; _FAILED=1; }

assert_eq() {  # name expected actual
  if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1"; printf '  expected: %q\n  actual:   %q\n' "$2" "$3"; fi
}
assert_contains() {  # name haystack needle
  if [[ "$2" == *"$3"* ]]; then pass "$1"; else fail "$1"; printf '  missing: %s\n  in: %s\n' "$3" "$(head -c 2000 <<<"$2")"; fi
}
assert_not_contains() {  # name haystack needle
  if [[ "$2" != *"$3"* ]]; then pass "$1"; else fail "$1"; printf '  unexpected: %s\n' "$3"; fi
}
assert_true() {  # name command...
  local n=$1; shift
  if "$@"; then pass "$n"; else fail "$n"; fi
}

# Prints the definitions of the named functions from a script, so tests exercise the code that
# ships instead of a copy. Handles `name() { ...; }` on one line and multi-line bodies ending `^}`.
extract_fn() {
  local file=$1; shift
  local n
  for n in "$@"; do
    awk -v n="$n" '
      !inside && $0 ~ "^" n "\\(\\) *\\{" {
        print; if ($0 ~ /\} *$/ && $0 !~ /\{ *$/) next; inside=1; next }
      inside { print; if ($0 ~ /^\}/) inside=0 }' "$file"
  done
}

# Puts tests/stubs first on PATH and gives the stubs a fresh call log.
mk_stubs() {
  TMP=$(mktemp -d); export TMP
  export STUB_LOG="$TMP/stub.log"; : >"$STUB_LOG"
  export PATH="$TESTS_DIR/stubs:$PATH"
}

finish() { rm -rf "${TMP:-/nonexistent-tmp}"; exit "$_FAILED"; }

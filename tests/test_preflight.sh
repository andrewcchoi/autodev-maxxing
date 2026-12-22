#!/usr/bin/env bash
# preflight.sh: with --transcripts-* flags it checks the UAMI's blob role and reports PASS/FAIL.
source "$(dirname "$0")/lib.sh"
mk_stubs
unset GITHUB_FINE_GRAIN_PAT ANTHROPIC_API_KEY
PF="$SCRIPTS/preflight.sh"
section() {  # the "Transcripts upload" section of the preflight output, colour codes stripped
  bash "$PF" --repo o/r --uami /sub/uami --transcripts-account stacct --transcripts-container autodev-transcripts "$@" 2>&1 \
    | sed 's/\x1b\[[0-9;]*m//g' | sed -n '/^Transcripts upload/,/^$/p'
}

out=$(AZ_ROLES="Storage Blob Data Contributor" section)
assert_contains "role held: PASS" "$out" "PASS"
assert_not_contains "role held: no FAIL" "$out" "FAIL"
assert_contains "role checked at container scope" "$(grep 'role assignment list' "$STUB_LOG" | grep blobServices)" \
  "--scope /subscriptions/sub/resourceGroups/rg-st/providers/Microsoft.Storage/storageAccounts/stacct/blobServices/default/containers/autodev-transcripts"
assert_contains "role checked for the UAMI principal" "$(grep 'role assignment list' "$STUB_LOG" | grep blobServices)" "--assignee pid-0001"
assert_contains "inherited roles count" "$(grep 'role assignment list' "$STUB_LOG" | grep blobServices)" "--include-inherited"

out=$(AZ_ROLES="Storage Blob Data Owner" section)
assert_contains "Data Owner also passes" "$out" "PASS"

out=$(AZ_ROLES="" section)
assert_contains "role missing: FAIL" "$out" "FAIL"
assert_contains "role missing: remedy" "$out" 'az role assignment create'
assert_contains "role missing: remedy names the role" "$out" '"Storage Blob Data Contributor"'

out=$(AZ_NO_ACCOUNT=1 AZ_ROLES="Storage Blob Data Contributor" section)
assert_contains "unknown storage account: FAIL" "$out" "FAIL"

out=$(AZ_PRINCIPAL="" AZ_ROLES="Storage Blob Data Contributor" section)
assert_contains "UAMI does not resolve: FAIL" "$out" "FAIL"

out=$(bash "$PF" --repo o/r --uami /sub/uami 2>&1)
assert_not_contains "no flags: no transcripts section" "$out" "Transcripts upload"

out=$(bash "$PF" --repo o/r --uami /sub/uami --transcripts-account stacct 2>&1 | sed 's/\x1b\[[0-9;]*m//g' | sed -n '/^Transcripts upload/,/^$/p')
assert_contains "only one flag: FAIL" "$out" "FAIL"
finish

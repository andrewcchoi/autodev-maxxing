#!/usr/bin/env bash
# preflight.sh: with --transcripts-* flags it checks that YOU can sign the upload SAS and write the
# container, and warns if the shared managed identity still holds a blob role there.
source "$(dirname "$0")/lib.sh"
mk_stubs
unset GITHUB_FINE_GRAIN_PAT ANTHROPIC_API_KEY
PF="$SCRIPTS/preflight.sh"
SCOPE="/subscriptions/sub/resourceGroups/rg-st/providers/Microsoft.Storage/storageAccounts/stacct/blobServices/default/containers/autodev-transcripts"
section() {  # the "Transcripts upload" section of the preflight output, colour codes stripped
  : >"$STUB_LOG"
  bash "$PF" --repo o/r --uami /sub/uami --transcripts-account stacct --transcripts-container autodev-transcripts "$@" 2>&1 \
    | sed 's/\x1b\[[0-9;]*m//g' | sed -n '/^Transcripts upload/,/^$/p'
}

out=$(AZ_ROLES="Storage Blob Data Contributor" section)
assert_contains "your role held: PASS" "$out" "PASS  you hold Storage Blob Data Contributor"
assert_contains "SAS signable: PASS" "$out" "PASS  you can sign the upload SAS"
assert_not_contains "all good: no FAIL" "$out" "FAIL"
assert_not_contains "all good: no WARN" "$out" "WARN"
q=$(grep 'role assignment list' "$STUB_LOG" | grep -- '--assignee me-0001')
assert_contains "your role checked at container scope" "$q" "--scope $SCOPE"
assert_contains "inherited roles count" "$q" "--include-inherited"
assert_contains "SAS signed as you, cw only" "$(grep 'generate-sas' "$STUB_LOG")" "--as-user --auth-mode login"
assert_contains "SAS check asks for cw only" "$(grep 'generate-sas' "$STUB_LOG")" "--permissions cw"

out=$(AZ_ROLES="Storage Blob Data Owner" section)
assert_contains "Data Owner also passes" "$out" "PASS  you hold Storage Blob Data Owner"

out=$(AZ_ROLES="" section)
assert_contains "your role missing: FAIL" "$out" "FAIL  you lack Storage Blob Data Contributor"
assert_contains "your role missing: remedy for you" "$out" "az role assignment create --assignee me-0001"

out=$(AZ_ROLES="Storage Blob Data Contributor" AZ_FAIL_SAS=1 section)
assert_contains "cannot sign a SAS: FAIL" "$out" "FAIL  could not sign"

out=$(AZ_ROLES="Storage Blob Data Contributor" AZ_ME="" section)
assert_contains "not a user login: WARN, not FAIL" "$out" "WARN  signed in as something other than a user"

out=$(AZ_ROLES="Storage Blob Data Contributor" AZ_UAMI_ROLES="Storage Blob Data Contributor" section)
assert_contains "UAMI still holds a blob role: WARN" "$out" "WARN  the UAMI holds Storage Blob Data Contributor"
assert_contains "UAMI role: remedy removes it" "$out" "az role assignment delete --assignee pid-0001"

out=$(AZ_NO_ACCOUNT=1 AZ_ROLES="Storage Blob Data Contributor" section)
assert_contains "unknown storage account: FAIL" "$out" "FAIL"

out=$(bash "$PF" --repo o/r --uami /sub/uami 2>&1)
assert_not_contains "no flags: no transcripts section" "$out" "Transcripts upload"

out=$(bash "$PF" --repo o/r --uami /sub/uami --transcripts-account stacct 2>&1 | sed 's/\x1b\[[0-9;]*m//g' | sed -n '/^Transcripts upload/,/^$/p')
assert_contains "only one flag: FAIL" "$out" "FAIL"
finish

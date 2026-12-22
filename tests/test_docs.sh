#!/usr/bin/env bash
# Docs describe the trace comment, EVENT log lines, the optional transcripts upload and its setup.
source "$(dirname "$0")/lib.sh"
R="$SKILL/references"
has() { assert_true "$1 mentions $2" grep -qF -- "$2" "$1"; }
for w in '## Trace' 'EVENT ' 'azure.transcripts' 'claude-<HHMMSS>-rc<rc>.out' 'transcripts.tar.gz' 'AUTODEV_TRANSCRIPTS_SAS' 'user-delegation SAS'; do
  has "$R/runner-contract.md" "$w"
done
for w in 'azure.transcripts' 'Storage Blob Data Contributor' 'user-delegation SAS' \
         '--allow-blob-public-access false' 'management-policy' 'transcripts.sh'; do
  has "$R/azure-setup.md" "$w"
done
# The shared UAMI must never be told to take a blob role: it would expose every run's transcripts.
assert_true "azure-setup.md gives the UAMI no blob role" bash -c "! grep -qE -- '--assignee \"?\\\$PRINCIPAL\"? --role \"Storage Blob' '$R/azure-setup.md'"
for w in '## Trace' 'EVENT ' 'transcripts.sh' 'REST'; do has "$R/troubleshooting.md" "$w"; done
for w in '## Trace' 'transcripts.sh' '--transcripts-account' 'EVENT '; do has "$SKILL/SKILL.md" "$w"; done
has "$ROOT/README.md" "## Trace"
finish

#!/usr/bin/env bash
# Docs describe the trace comment, EVENT log lines, the optional transcripts upload and its setup.
source "$(dirname "$0")/lib.sh"
R="$SKILL/references"
has() { assert_true "$1 mentions $2" grep -qF -- "$2" "$1"; }
for w in '## Trace' 'EVENT ' 'azure.transcripts' 'claude-<HHMMSS>-rc<rc>.out' 'transcripts.tar.gz' '--auth-mode login'; do
  has "$R/runner-contract.md" "$w"
done
for w in 'azure.transcripts' 'Storage Blob Data Contributor' 'Storage Blob Data Reader' \
         '--allow-blob-public-access false' 'management-policy' 'transcripts.sh'; do
  has "$R/azure-setup.md" "$w"
done
for w in '## Trace' 'EVENT ' 'transcripts.sh' 'REST'; do has "$R/troubleshooting.md" "$w"; done
for w in '## Trace' 'transcripts.sh' '--transcripts-account' 'EVENT '; do has "$SKILL/SKILL.md" "$w"; done
has "$ROOT/README.md" "## Trace"
finish

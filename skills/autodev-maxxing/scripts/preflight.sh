#!/usr/bin/env bash
# Verifies everything an unattended run depends on, BEFORE spending money on a container.
#
# Ordered cheapest-first so a missing az login fails in a second rather than after a 40s ACR probe.
# Every check prints PASS/FAIL/WARN with the remedy inline — a preflight that says "failed" without
# saying "here is the fix" just moves the debugging session later.
#
# Exit 0 = safe to launch. Exit 1 = do not launch.

set -uo pipefail

REPO="" BRANCH="" RG="rg-autodev" IMAGE="" UAMI="" CPU=4 MEM=16 LOC="eastus2" PROVIDER="auto" FOUNDRY_ACCT=""
PLANNER="superpowers"   # must match spec.plan.planner; the one field whose valid values depend on the image
TX_ACCT="" TX_CONT=""   # spec azure.transcripts {account, container}; both or neither
while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo) REPO="$2"; shift 2 ;;
    --branch) BRANCH="$2"; shift 2 ;;
    --rg) RG="$2"; shift 2 ;;
    --image) IMAGE="$2"; shift 2 ;;
    --planner) PLANNER="$2"; shift 2 ;;
    --uami) UAMI="$2"; shift 2 ;;
    --cpu) CPU="$2"; shift 2 ;;
    --memory) MEM="$2"; shift 2 ;;
    --location) LOC="$2"; shift 2 ;;
    --provider) PROVIDER="$2"; shift 2 ;;
    --foundry-account) FOUNDRY_ACCT="$2"; shift 2 ;;
    --transcripts-account) TX_ACCT="$2"; shift 2 ;;
    --transcripts-container) TX_CONT="$2"; shift 2 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done
[[ -n "$REPO" ]] || { echo "usage: preflight.sh --repo owner/name [--branch b] [--rg rg] [--image ref] [--planner name]" >&2; exit 2; }

# mktemp -d is 0700, which fixes three things at once: world-readable response bodies in shared /tmp,
# a symlink-clobber race on the fixed filenames, and two concurrent preflights overwriting each
# other's header file (which would make the permission read come from a different request entirely).
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

FAILED=0
pass() { printf '  \033[32mPASS\033[0m  %s\n' "$*"; }
warn() { printf '  \033[33mWARN\033[0m  %s\n' "$*"; }
fail() { printf '  \033[31mFAIL\033[0m  %s\n' "$*"; FAILED=1; }
sect() { printf '\n\033[1m%s\033[0m\n' "$*"; }

# ── azure ──────────────────────────────────────────────────────────────────────────────────────
sect "Azure"
if SUB=$(az account show --query id -o tsv 2>/dev/null | tr -d '\r'); then
  pass "subscription $SUB ($(az account show --query name -o tsv 2>/dev/null | tr -d '\r'))"
else
  fail "not logged in — run: az login"; echo; echo "Preflight FAILED"; exit 1
fi

if az group show -n "$RG" >/dev/null 2>&1; then
  pass "resource group $RG"
else
  fail "resource group $RG missing — see references/azure-setup.md"
fi

# ── image ──────────────────────────────────────────────────────────────────────────────────────
sect "Runner image"
if [[ -n "$IMAGE" ]]; then
  ACR="${IMAGE%%.azurecr.io/*}"; REST="${IMAGE#*.azurecr.io/}"; NAME="${REST%%:*}"; TAG="${REST##*:}"
  # Capture first, then match. Piping az into `grep -q` is a trap under `set -o pipefail`: grep exits
  # on the first match, az takes SIGPIPE, and pipefail reports the whole pipeline as failed — so this
  # check fails *intermittently*, depending on whether az finished writing before grep quit.
  tags=$(az acr repository show-tags -n "$ACR" --repository "$NAME" -o tsv 2>/dev/null | tr -d '\r')
  if grep -qx "$TAG" <<<"$tags"; then
    pass "$IMAGE present in ACR"
  else
    fail "$IMAGE not found — build it: scripts/build-image.sh"
  fi

  # Planner/image agreement. plan.planner is the only spec field whose valid values depend on which
  # image you launch against, so it is the only one preflight cannot check from the spec alone. The
  # image advertises its planners in a label; reading it costs a manifest + config fetch — a few KB,
  # not a layer pull.
  #
  # Defence in depth, not the primary gate: the entrypoint catches a mismatch ~30s into BOOTSTRAP.
  # So an unreadable label WARNS (no docker/buildx, not logged in to the registry, or an image built
  # before planners were labelled), while a label that definitively lacks the planner FAILS — that
  # launch cannot succeed, and spending a container to find out is exactly what preflight is for.
  planners=$(docker buildx imagetools inspect "$IMAGE" --format '{{json .Image}}' 2>/dev/null \
    | jq -r '[.. | objects | .Labels? // empty | ."autodev.planners"? // empty]
             | map(select(type=="string" and . != "")) | first // empty' 2>/dev/null)
  if [[ -z "$planners" ]]; then
    warn "cannot read the planner label from $IMAGE — no docker/buildx, not logged in (az acr login -n $ACR),
        or the image predates planner labelling. A wrong planner would surface ~30s into BOOTSTRAP."
  else
    case " $planners " in
      *" $PLANNER "*) pass "image carries planner '$PLANNER' (has: $planners)" ;;
      *) fail "spec wants planner '$PLANNER' but $IMAGE carries: $planners.
        The run would die in BOOTSTRAP. Launch against the image that has it, or set
        plan.planner to one of the above." ;;
    esac
  fi
  used=$(az acr show-usage -n "$ACR" --query "value[?name=='Size'].currentValue|[0]" -o tsv 2>/dev/null | tr -d '\r')
  limit=$(az acr show-usage -n "$ACR" --query "value[?name=='Size'].limit|[0]" -o tsv 2>/dev/null | tr -d '\r')
  if [[ -n "$used" && -n "$limit" && "$limit" != "0" ]]; then
    pct=$(( used * 100 / limit ))
    (( pct > 85 )) && warn "ACR ${pct}% full ($((used/1024/1024)) MB of $((limit/1024/1024)) MB) — Basic SKU overage bills silently" \
                   || pass "ACR ${pct}% full"
  fi
else
  warn "--image not supplied; skipping image check"
fi

# ── self-delete identity ───────────────────────────────────────────────────────────────────────
# The single most expensive thing to get wrong. Without this the container cannot delete itself and
# bills until a human notices.
sect "Self-delete identity"
if [[ -n "$UAMI" ]]; then
  if PRINCIPAL=$(az identity show --ids "$UAMI" --query principalId -o tsv 2>/dev/null | tr -d '\r'); then
    pass "UAMI resolves (principal $PRINCIPAL)"
    scope="/subscriptions/$SUB/resourceGroups/$RG"
    # --include-inherited: granting the UAMI Contributor at subscription scope is normal and common,
    # and without this flag that setup reports as missing and blocks a perfectly good launch.
    roles=$(az role assignment list --assignee "$PRINCIPAL" --scope "$scope" --include-inherited \
         --query "[?contains(roleDefinitionName,'Contributor') || roleDefinitionName=='Owner'].roleDefinitionName" \
         -o tsv 2>/dev/null | tr -d '\r')
    if [[ -n "$roles" ]]; then
      pass "UAMI holds Contributor on $RG — container can delete itself"
    else
      fail "UAMI lacks Contributor on $RG. Without it the run CANNOT self-delete and will bill until
        you notice. Fix:
          az role assignment create --assignee $PRINCIPAL --role Contributor --scope $scope"
    fi
  else
    fail "UAMI $UAMI does not resolve"
  fi
else
  fail "--uami not supplied — self-delete is impossible without it"
fi

# ── transcripts upload (optional) ──────────────────────────────────────────────────────────────
# Only when the spec sets azure.transcripts. The upload uses a SAS launch.sh signs as you, so these
# checks are about YOU, not the managed identity. A missing role does not break the run (the upload
# only warns), but it silently loses the one full record of what the run did, so it blocks here.
# Data-plane roles only: control-plane Owner/Contributor grant nothing under --auth-mode login.
if [[ -n "$TX_ACCT" || -n "$TX_CONT" ]]; then
  sect "Transcripts upload"
  if [[ -z "$TX_ACCT" || -z "$TX_CONT" ]]; then
    fail "pass both --transcripts-account and --transcripts-container (spec azure.transcripts needs both)"
  elif ! ACCT_ID=$(az storage account show -n "$TX_ACCT" --query id -o tsv 2>/dev/null | tr -d '\r') || [[ -z "$ACCT_ID" ]]; then
    fail "storage account $TX_ACCT not found (or not visible to you) — see references/azure-setup.md"
  else
    tx_scope="$ACCT_ID/blobServices/default/containers/$TX_CONT"
    data_roles="[?roleDefinitionName=='Storage Blob Data Contributor' || roleDefinitionName=='Storage Blob Data Owner'].roleDefinitionName"
    # launch.sh signs the upload SAS as you, and a SAS can never do more than its signer: you need
    # write on the container, and the right to sign (the user delegation key). Minting one here is
    # harmless: a SAS creates nothing and this one names no real blob.
    if ME=$(az ad signed-in-user show --query id -o tsv 2>/dev/null | tr -d '\r') && [[ -n "$ME" ]]; then
      roles=$(az role assignment list --assignee "$ME" --scope "$tx_scope" --include-inherited \
           --query "$data_roles" -o tsv 2>/dev/null | tr -d '\r')
      if [[ -n "$roles" ]]; then pass "you hold $(head -1 <<<"$roles") on $TX_ACCT/$TX_CONT"
      else fail "you lack Storage Blob Data Contributor on $TX_ACCT/$TX_CONT, so the upload SAS could not write. Fix:
          az role assignment create --assignee $ME --role \"Storage Blob Data Contributor\" --scope $tx_scope"
      fi
    else
      warn "signed in as something other than a user, so your blob role was not checked"
    fi
    # Not `az … | grep -q`: under pipefail, grep -q exiting early can fail the pipe.
    if grep -q 'sig=' < <(az storage blob generate-sas --as-user --auth-mode login --account-name "$TX_ACCT" \
         --container-name "$TX_CONT" --name preflight-check --permissions cw \
         --expiry "$(date -u -d '+10 minutes' +%Y-%m-%dT%H:%MZ)" --https-only -o tsv 2>/dev/null); then
      pass "you can sign the upload SAS (user delegation key)"
    else
      fail "could not sign a user-delegation SAS on $TX_ACCT/$TX_CONT as you — launch would refuse"
    fi
    # The managed identity needs no storage role now, and must not keep one: it is shared by every
    # run, so it would let any run read or rewrite every other run's transcripts.
    if [[ -n "${PRINCIPAL:-}" ]]; then
      uroles=$(az role assignment list --assignee "$PRINCIPAL" --scope "$tx_scope" --include-inherited \
           --query "[?starts_with(roleDefinitionName, 'Storage Blob Data')].roleDefinitionName" -o tsv 2>/dev/null | tr -d '\r')
      [[ -z "$uroles" ]] || warn "the UAMI holds $(head -1 <<<"$uroles") on $TX_ACCT/$TX_CONT: no longer needed, and it lets any run read every run's transcripts. Remove it:
          az role assignment delete --assignee $PRINCIPAL --role \"$(head -1 <<<"$uroles")\" --scope $tx_scope"
    fi
  fi
fi

# ── github ─────────────────────────────────────────────────────────────────────────────────────
sect "GitHub"
PAT="${GITHUB_FINE_GRAIN_PAT:-${GH_TOKEN:-}}"
if [[ -z "$PAT" ]]; then
  fail "no PAT in \$GITHUB_FINE_GRAIN_PAT or \$GH_TOKEN"
else
  # Header in a 0600 file rather than argv: /proc/*/cmdline is world-readable, so a PAT on the curl
  # command line is visible to every process on the box for the life of the request.
  printf 'Authorization: Bearer %s\n' "$PAT" >"$TMP/authhdr"; chmod 0600 "$TMP/authhdr"
  api() { curl -s -o "$TMP/body" -D "$TMP/hdr" -X "$1" -H @"$TMP/authhdr" \
          -H "Accept: application/vnd.github+json" -H "X-GitHub-Api-Version: 2022-11-28" \
          ${3:+-d "$3"} "https://api.github.com$2" -w '%{http_code}'; }

  if [[ "$(api GET "/repos/$REPO")" == "200" ]]; then pass "repo $REPO reachable"
  else fail "repo $REPO not reachable with this token"; fi

  # Empty-body writes: 422 means authorized (validation failed), 403 means the permission is absent.
  # Nothing is created either way, so this is safe to run against a real repo.
  # Fails closed. Only 422 (validation failed => authorized) counts as a pass; every other status,
  # including a dropped connection, refuses the launch. Previously anything but 403 was a non-blocking
  # warn, so the gate could print "safe to launch" having never established push permission.
  probe_w() {
    local code need; code=$(api "$1" "$2" '{}')
    need=$(grep -i '^x-accepted-github-permissions:' "$TMP/hdr" | sed 's/^[^:]*: *//' | tr -d '\r' | head -c 60)
    case "$code" in
      422) if [[ -n "$need" && "$need" != *"${4%%=*}"* ]]; then
             fail "$3 NOT verified — GitHub reported required permission '$need' instead"
           else pass "$3 authorized"; fi ;;
      403) fail "$3 DENIED — token needs: ${need:-$4}" ;;
      410) fail "$3 — the feature is disabled on $REPO; the run depends on it" ;;
      *)   fail "$3 INCONCLUSIVE (HTTP ${code:-no-response}) — refusing to launch on an unverified write permission" ;;
    esac
  }
  probe_w POST "/repos/$REPO/issues"                               "issues:write"        "issues=write"
  probe_w POST "/repos/$REPO/pulls"                                "pull_requests:write" "pull_requests=write"
  probe_w PUT  "/repos/$REPO/contents/.autodev-probe"              "contents:write"      "contents=write"
  probe_w PUT  "/repos/$REPO/contents/.github/workflows/probe.yml" "workflows:write"     "workflows=write"

  if [[ "$(api GET "/repos/$REPO/actions/runs")" == "200" ]]; then
    pass "actions:read — agent can see whether its own CI passed"
  else
    warn "actions:read missing — agent can push CI fixes but cannot verify them"
  fi

  n=$(curl -s -H "Authorization: Bearer $PAT" "https://api.github.com/user/repos?per_page=100" \
      | jq 'if type=="array" then length else 0 end' 2>/dev/null)
  (( n >= 100 )) && warn "token reaches 100+ repos — the in-container repo guard is what confines it to $REPO" \
                 || pass "token reaches $n repo(s)"

  if [[ -n "$BRANCH" ]]; then
    # Three-way, not two: treating every non-404 as "exists" turns a 5xx or a dropped connection into
    # a bogus "branch already exists" and blocks a valid launch for the wrong reason.
    case "$(api GET "/repos/$REPO/git/ref/heads/$BRANCH")" in
      404) pass "branch $BRANCH is free" ;;
      200) fail "branch $BRANCH already exists — pick another" ;;
      *)   fail "could not determine whether $BRANCH exists (HTTP ${code:-no-response})" ;;
    esac
  fi
fi

# ── model provider ─────────────────────────────────────────────────────────────────────────────
# Tracked explicitly: with --provider auto it is possible for BOTH paths to be merely "warn", which
# previously still printed "safe to launch" even though the run would fail its BOOTSTRAP smoke test
# within a minute and force-land. A gate that permits an impossible run is worse than no gate.
sect "Model provider"
PROVIDER_OK=0
if [[ "$PROVIDER" == "foundry" || "$PROVIDER" == "auto" ]]; then
  n=$(az cognitiveservices model list -l "$LOC" --query "length([?model.format=='Anthropic'])" -o tsv 2>/dev/null | tr -d '\r')
  if [[ "${n:-0}" -gt 0 ]]; then
    pass "$LOC offers ${n} Anthropic models"
    # Check the NAMED account when given, otherwise scan every account in the region. Taking the
    # first account in the list was wrong: an unrelated resource that happens to sort first made a
    # correctly-deployed Foundry look absent.
    found_acct=""
    while IFS=$'\t' read -r acc arg; do
      [[ -z "$acc" ]] && continue
      [[ -n "$FOUNDRY_ACCT" && "$acc" != "$FOUNDRY_ACCT" ]] && continue
      deps=$(az cognitiveservices account deployment list -n "$acc" -g "$arg" \
           --query "[?contains(properties.model.format,'Anthropic')].name" -o tsv 2>/dev/null | tr -d '\r')
      if [[ -n "$deps" ]]; then
        found_acct="$acc"
        pass "Anthropic deployment live on $acc ($(tr '\n' ' ' <<<"$deps"))"; PROVIDER_OK=1
        break
      fi
    done < <(az cognitiveservices account list --query "[?location=='$LOC'].[name,resourceGroup]" -o tsv 2>/dev/null | tr -d '\r')
    if [[ -z "$found_acct" ]]; then
      [[ "$PROVIDER" == "foundry" ]] \
        && fail "no Anthropic deployment found in $LOC${FOUNDRY_ACCT:+ on account $FOUNDRY_ACCT} — see references/azure-setup.md" \
        || warn "no Anthropic deployment found; will fall back to API key"
    fi
  else
    [[ "$PROVIDER" == "foundry" ]] && fail "$LOC offers no Anthropic models (westus2 has zero; use eastus2)" \
                                   || warn "$LOC has no Anthropic models; falling back to API key"
  fi
fi
if [[ "$PROVIDER" == "apikey" || "$PROVIDER" == "auto" ]]; then
  if [[ -n "${ANTHROPIC_API_KEY:-}" ]]; then pass "ANTHROPIC_API_KEY present for fallback"; PROVIDER_OK=1
  else warn "no ANTHROPIC_API_KEY fallback configured"; fi
fi
if (( ! PROVIDER_OK )); then
  fail "NO usable model provider. The run would fail its BOOTSTRAP smoke test and force-land within a
        minute. Fix one of:
          (a) deploy Anthropic models to a Foundry resource in $LOC — see references/azure-setup.md
          (b) export ANTHROPIC_API_KEY and launch with provider.kind=\"apikey\""
fi

# ── quota ──────────────────────────────────────────────────────────────────────────────────────
sect "Capacity"
if (( CPU > 4 || MEM > 16 )); then
  warn "${CPU} vCPU / ${MEM} GB exceeds the 4 vCPU / 16 GB regional soft cap — may need a quota increase"
else
  pass "${CPU} vCPU / ${MEM} GB within regional defaults"
fi
pass "ACI limits: 50 GB storage, 15 GB max image — ample for a clone plus dependency tree"

echo
if (( FAILED )); then
  printf '\033[31mPreflight FAILED — do not launch.\033[0m\n'; exit 1
fi
printf '\033[32mPreflight passed — safe to launch.\033[0m\n'

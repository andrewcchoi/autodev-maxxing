#!/usr/bin/env bash
# Creates the ACI container group from a run spec.
#
# Secrets go in --secure-environment-variables, which are write-only: unlike plain environment
# variables they cannot be read back out of the Azure control plane by anyone with Reader on the RG.
# The spec itself is deliberately NOT secret and rides in a plain variable, because being able to
# read it in the portal is genuinely useful during triage.

set -euo pipefail

SPEC=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --spec) SPEC="$2"; shift 2 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done
[[ -f "$SPEC" ]] || { echo "usage: launch.sh --spec <spec.json>" >&2; exit 2; }

# For the optional transcripts upload: a user-delegation SAS signed as YOU (--as-user), good only to
# create and write one blob, <run_id>/transcripts.tar.gz, over HTTPS, until $4 seconds from now
# (capped below the 7-day user-delegation limit). The runner's managed identity is shared by every
# run, so it holds no storage role: with one, any run could read or rewrite every other run's
# transcripts. A SAS can never do more than its signer, so you need write on the container.
mint_transcripts_sas() {  # account container run_id seconds → SAS on stdout
  local acct=$1 cont=$2 run=$3 secs=$4 expiry sas
  [[ "$acct" =~ ^[a-z0-9]{3,24}$ && "$cont" =~ ^[a-z0-9][a-z0-9-]{2,62}$ && "$run" =~ ^[A-Za-z0-9-]+$ ]] \
    || { echo "azure.transcripts: invalid account, container or run id" >&2; return 1; }
  [[ "$secs" =~ ^[0-9]+$ ]] || secs=0
  (( secs > 518400 )) && secs=518400   # 6 days
  (( secs < 3600 )) && secs=3600
  expiry=$(date -u -d "+$secs seconds" +%Y-%m-%dT%H:%MZ)
  sas=$(az storage blob generate-sas --as-user --auth-mode login --account-name "$acct" \
          --container-name "$cont" --name "$run/transcripts.tar.gz" --permissions cw \
          --expiry "$expiry" --https-only -o tsv 2>/dev/null | tr -d '\r"') || return 1
  [[ "$sas" == *sig=* ]] || return 1
  printf '%s' "$sas"
}

j() { jq -r "$1" "$SPEC"; }
RUN_ID=$(j '.run_id'); RG=$(j '.azure.resource_group'); CG=$(j '.azure.container_group')
IMAGE=$(j '.azure.image'); UAMI=$(j '.azure.uami_resource_id')
CPU=$(j '.azure.cpu'); MEM=$(j '.azure.memory_gb'); REPO=$(j '.repo.full_name')
WALL=$(j '.caps.wall_clock_sec'); PROVIDER=$(j '.provider.kind')
LOC=$(j '.azure.location // "eastus2"')

PAT="${GITHUB_FINE_GRAIN_PAT:-${GH_TOKEN:-}}"
[[ -n "$PAT" ]] || { echo "no GitHub PAT in environment" >&2; exit 1; }

ACR="${IMAGE%%.azurecr.io/*}"
# Pull via the managed identity's AcrPull role, NOT the registry admin account. Admin is a single
# registry-wide credential shared by every consumer and it has to be passed on the az command line
# (world-readable via /proc). --acr-identity reuses the UAMI we already attach for self-delete.
if [[ "$IMAGE" == *.azurecr.io/* ]]; then
  acr_id=$(az acr show -n "$ACR" --query id -o tsv 2>/dev/null | tr -d '\r')
  principal=$(az identity show --ids "$UAMI" --query principalId -o tsv 2>/dev/null | tr -d '\r')
  pull=$(az role assignment list --assignee "$principal" --scope "$acr_id" --include-inherited \
         --query "[?roleDefinitionName=='AcrPull'].roleDefinitionName" -o tsv 2>/dev/null | tr -d '\r')
  if [[ -z "$acr_id" || -z "$principal" || -z "$pull" ]]; then
    echo "UAMI lacks AcrPull on $ACR — the container could never pull its image. Fix:" >&2
    echo "  az role assignment create --assignee-object-id $principal \\" >&2
    echo "    --assignee-principal-type ServicePrincipal --role AcrPull --scope $acr_id" >&2
    exit 1
  fi
fi

# Hoisted out of the array literal: inside `declare -a E=("X=$(cmd)")`, a failing substitution does
# NOT trip `set -e` — it yields an empty value and the run ships with no managed-identity client id,
# so the container silently loses its ability to self-delete.
CLIENT_ID=$(az identity show --ids "$UAMI" --query clientId -o tsv | tr -d '\r')
[[ -n "$CLIENT_ID" ]] || { echo "could not resolve UAMI clientId; refusing to launch" >&2; exit 1; }

SPEC_B64=$(base64 -w0 <"$SPEC")

# Plain (readable in the portal — intentional, aids triage)
declare -a ENVS=(
  "AUTODEV_RUN_ID=$RUN_ID"
  "CLAUDE_CONFIG_DIR=/home/autodev/.claude"
  "DISABLE_AUTOUPDATER=1"
  "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1"
  "AZURE_CLIENT_ID=$CLIENT_ID"
)
[[ "${AUTODEV_NO_SELF_DELETE:-0}" == "1" ]] && ENVS+=("AUTODEV_NO_SELF_DELETE=1")
# Foundry has no startup model check, so a bad alias fails at first inference rather than at launch.
# Pinning the three aliases explicitly is what turns that into a fast, obvious failure.
if [[ "$PROVIDER" == "foundry" ]]; then
  # ANTHROPIC_FOUNDRY_RESOURCE lets the CLI build the URL itself; the Anthropic path lives on the
  # AI Foundry endpoint (<resource>.services.ai.azure.com), NOT the account's primary
  # .cognitiveservices.azure.com endpoint, which 404s/401s for /anthropic/v1/*.
  # Set the BASE_URL *or* the RESOURCE, never both. Run 978200 succeeded with BASE_URL alone; adding
  # ANTHROPIC_FOUNDRY_RESOURCE on top was the single env change that broke every subsequent run's
  # provider smoke test, so the two evidently disagree on which URL to build.
  ENVS+=("CLAUDE_CODE_USE_FOUNDRY=1"
         "ANTHROPIC_DEFAULT_OPUS_MODEL=$(j '.provider.models.opus')"
         "ANTHROPIC_DEFAULT_SONNET_MODEL=$(j '.provider.models.sonnet')"
         "ANTHROPIC_DEFAULT_HAIKU_MODEL=$(j '.provider.models.haiku')")
  # RESOURCE, never BASE_URL. Verified in ACI: with ANTHROPIC_FOUNDRY_BASE_URL set, Claude Code
  # cannot enumerate the account's deployments and rejects every model with "not available on your
  # foundry deployment" — even models that are Succeeded and answer a raw REST call with HTTP 200.
  # Swapping to ANTHROPIC_FOUNDRY_RESOURCE makes discovery work (is_error=false, real cost billed).
  ENVS+=("ANTHROPIC_FOUNDRY_RESOURCE=$(j '.provider.resource')")
fi

# Secure (write-only; not retrievable via the control plane)
declare -a SECRETS=("GH_TOKEN=$PAT" "AUTODEV_SPEC=$SPEC_B64")
[[ "$PROVIDER" == "apikey" ]] && SECRETS+=("ANTHROPIC_API_KEY=${ANTHROPIC_API_KEY:?apikey provider selected but ANTHROPIC_API_KEY unset}")

# Optional transcripts upload: the SAS covers the whole run plus the reaper's 30-minute grace.
TX_ACCT=$(j '.azure.transcripts.account // empty'); TX_CONT=$(j '.azure.transcripts.container // empty')
if [[ -n "$TX_ACCT$TX_CONT" ]]; then
  if ! TX_SAS=$(mint_transcripts_sas "$TX_ACCT" "$TX_CONT" "$RUN_ID" "$(( WALL + 1800 ))"); then
    echo "could not mint the transcripts upload SAS on $TX_ACCT/$TX_CONT as you. You need Storage Blob" >&2
    echo "Data Contributor on that container (preflight checks it); or drop azure.transcripts from the spec." >&2
    exit 1
  fi
  SECRETS+=("AUTODEV_TRANSCRIPTS_SAS=$TX_SAS")
fi

# Expiry tag: a backstop reaper (scripts/teardown.sh --reap) uses this to clean up groups whose
# container died before it could delete itself. Self-delete is the primary path; this is the net.
EXPIRES=$(date -u -d "+$(( WALL + 1800 )) seconds" +%FT%TZ)

echo "Creating $CG in $RG ($LOC) · $CPU vCPU / ${MEM} GB · image $IMAGE"
# `|| true` + explicit verification below: current az mishandles the ACI long-running-operation
# poller and reports `Operation returned an invalid status 'OK'` on a SUCCESSFUL create. Under
# `set -e` that aborts the script after the container is already running — leaving it untagged and
# therefore invisible to the orphan reaper, which is the one thing that must never happen.
az container create \
  --resource-group "$RG" --name "$CG" --location "$LOC" \
  --image "$IMAGE" --cpu "$CPU" --memory "$MEM" \
  --os-type Linux --restart-policy Never \
  --assign-identity "$UAMI" \
  ${IMAGE:+--acr-identity "$UAMI"} \
  --environment-variables "${ENVS[@]}" \
  --secure-environment-variables "${SECRETS[@]}" \
  --output none || echo "note: az reported an error; verifying whether the group was created anyway…"

CG_ID=""
for _ in $(seq 1 12); do
  CG_ID=$(az container show -g "$RG" -n "$CG" --query id -o tsv 2>/dev/null | tr -d '\r')
  [[ -n "$CG_ID" ]] && break
  sleep 5
done
[[ -n "$CG_ID" ]] || { echo "container group $CG was NOT created — see the az error above" >&2; exit 1; }

# Tag AFTER create: `az container create` has no --tags flag in current az, so the expiry tag the
# orphan reaper keys on has to be applied at the ARM layer. Not optional — an untagged group is
# invisible to `teardown.sh --reap` and bills silently if the container dies before self-deleting.
if [[ -n "$CG_ID" ]]; then
  az tag update --resource-id "$CG_ID" --operation merge \
    --tags "autodev=1" "autodev-run=$RUN_ID" "autodev-repo=$REPO" "autodev-expires=$EXPIRES" \
    --output none 2>/dev/null \
    || echo "WARNING: could not tag $CG — the reaper will not see it; note the name and delete manually" >&2
else
  echo "WARNING: container group created but could not be read back to tag it" >&2
fi

cat <<EOF

Launched · run $RUN_ID

  status     https://github.com/$REPO/issues  (labelled autodev:$RUN_ID, ~90s to first update)
  watch      $(dirname "$0")/watch.sh --spec $SPEC
  logs       az container logs -g $RG -n $CG --follow      # 4 MB cap; the issue is the real record
  stop       $(dirname "$0")/teardown.sh --spec $SPEC       # force-lands work first, then deletes

The container self-deletes on completion or force-land. Expiry tag set to $EXPIRES as a backstop.
EOF

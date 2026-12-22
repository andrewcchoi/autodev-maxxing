#!/usr/bin/env bash
# Prints a run's container log: `az container logs`, falling back to the ARM REST API when az fails.
#
# The fallback is necessary, not stylistic: the Windows Azure CLI decodes ACI log content as cp1252
# and dies with `UnicodeEncodeError: 'charmap' codec can't encode...` the moment a log line holds a
# non-latin1 character (e.g. U+26A0). Any repo's build output can produce one, and when a 3am run
# has failed, "the log tool crashes" is not an acceptable answer.
#
# Lines starting "EVENT " are the runner's live copy of every tool call (see runner-contract.md).
set -uo pipefail
SPEC="" TAIL=200
while [[ $# -gt 0 ]]; do
  case "$1" in
    --spec) SPEC="$2"; shift 2 ;;
    --tail) TAIL="$2"; shift 2 ;;
    *) echo "usage: logs.sh --spec <spec.json> [--tail N]" >&2; exit 2 ;;
  esac
done
[[ -f "$SPEC" ]] || { echo "usage: logs.sh --spec <spec.json> [--tail N]" >&2; exit 2; }
[[ "$TAIL" =~ ^[0-9]+$ ]] || { echo "--tail must be a number" >&2; exit 2; }
RG=$(jq -r '.azure.resource_group' "$SPEC"); CG=$(jq -r '.azure.container_group' "$SPEC")

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
# az has no --tail for ACI logs, so tail its output here.
if az container logs -g "$RG" -n "$CG" --container-name "$CG" >"$TMP/az.out" 2>"$TMP/az.err"; then
  tail -n "$TAIL" "$TMP/az.out"
  exit 0
fi
echo "az container logs failed ($(head -c 200 "$TMP/az.err" | tr '\n' ' ')) — falling back to the ARM REST API" >&2

SUB=$(az account show --query id -o tsv 2>/dev/null | tr -d '\r')
TOKEN=$(az account get-access-token --resource https://management.azure.com --query accessToken -o tsv 2>/dev/null | tr -d '\r')
[[ -n "$TOKEN" ]] || { echo "could not get a management token" >&2; exit 1; }
# Header in a 0600 file rather than argv: /proc/*/cmdline is world-readable.
printf 'Authorization: Bearer %s\n' "$TOKEN" >"$TMP/authhdr"; chmod 0600 "$TMP/authhdr"
curl -s -H @"$TMP/authhdr" \
  "https://management.azure.com/subscriptions/$SUB/resourceGroups/$RG/providers/Microsoft.ContainerInstance/containerGroups/$CG/containers/$CG/logs?api-version=2023-05-01&tail=$TAIL" \
  >"$TMP/rest.json"
jq -r 'if .content != null then (.content | sub("\n+$"; "")) else "no log content: " + (tostring | .[0:300]) end' \
  "$TMP/rest.json" 2>/dev/null || echo "no log content: $(head -c 300 "$TMP/rest.json")"

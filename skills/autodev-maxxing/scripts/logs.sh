#!/usr/bin/env bash
# Fetches container logs via the ARM REST API instead of `az container logs`.
#
# Necessary, not stylistic: the Windows Azure CLI decodes ACI log content as cp1252 and dies with
# `UnicodeEncodeError: 'charmap' codec can't encode...` the moment a log line contains a non-latin1
# character. The runner now emits ASCII, but any non-ASCII from the repo's own build output would
# reproduce it — and when a 3am run has failed, "the log tool crashes" is not an acceptable answer.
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
RG=$(jq -r '.azure.resource_group' "$SPEC"); CG=$(jq -r '.azure.container_group' "$SPEC")
SUB=$(az account show --query id -o tsv 2>/dev/null | tr -d '\r')
TOKEN=$(az account get-access-token --resource https://management.azure.com --query accessToken -o tsv 2>/dev/null | tr -d '\r')
[[ -n "$TOKEN" ]] || { echo "could not get a management token" >&2; exit 1; }
curl -s -H "Authorization: Bearer $TOKEN" \
  "https://management.azure.com/subscriptions/$SUB/resourceGroups/$RG/providers/Microsoft.ContainerInstance/containerGroups/$CG/containers/$CG/logs?api-version=2023-05-01&tail=$TAIL" \
 | python3 -c "
import json,sys
d=json.load(sys.stdin)
c=d.get('content')
print(c.rstrip() if c is not None else 'no log content: '+json.dumps(d)[:300])
"

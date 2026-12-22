#!/usr/bin/env bash
# scripts/logs.sh: `az container logs` first; the ARM REST API only when az fails (Windows cp1252 crash).
source "$(dirname "$0")/lib.sh"
mk_stubs
LS="$SCRIPTS/logs.sh"
jq -n '{azure:{resource_group:"rg",container_group:"cg-1"}}' >"$TMP/spec.json"

out=$(AZ_LOGS_OUT=$'l1\nl2\nl3\nl4' bash "$LS" --spec "$TMP/spec.json" --tail 2 2>/dev/null); rc=$?
assert_eq "az works: exit 0" 0 "$rc"
assert_eq "az works: output tailed" $'l3\nl4' "$out"
assert_contains "az works: right container" "$(grep '^az container logs' "$STUB_LOG")" "-g rg -n cg-1 --container-name cg-1"
assert_eq "az works: no REST call" 0 "$(grep -c '^curl' "$STUB_LOG")"

: >"$STUB_LOG"
err=$(AZ_FAIL_LOGS=1 AZ_TOKEN=tok-secret CURL_OUT='{"content":"from rest\n"}' bash "$LS" --spec "$TMP/spec.json" --tail 50 2>&1 >"$TMP/out"); rc=$?
assert_eq "fallback: exit 0" 0 "$rc"
assert_eq "fallback: prints .content" "from rest" "$(cat "$TMP/out")"
assert_contains "fallback: says it fell back" "$err" "REST"
assert_contains "fallback: ARM logs URL" "$(grep '^curl' "$STUB_LOG")" \
  "https://management.azure.com/subscriptions/sub-1/resourceGroups/rg/providers/Microsoft.ContainerInstance/containerGroups/cg-1/containers/cg-1/logs?api-version=2023-05-01&tail=50"
assert_not_contains "fallback: token not in curl argv" "$(cat "$STUB_LOG")" "tok-secret"
assert_contains "fallback: token sent from a 0600 header file" "$(cat "$TMP/curl-headers" 2>/dev/null)" "mode=600 Authorization: Bearer tok-secret"

out=$(AZ_FAIL_LOGS=1 CURL_OUT='{"error":{"code":"ResourceNotFound"}}' bash "$LS" --spec "$TMP/spec.json" 2>/dev/null)
assert_contains "fallback: no content explained" "$out" "no log content:"
finish

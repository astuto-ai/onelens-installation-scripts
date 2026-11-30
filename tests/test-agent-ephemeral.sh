#!/bin/bash
# The agent's local disk (ephemeral storage). A cluster injected a 1Gi default limit into the
# agent container (LimitRange or admission policy); once a run's data passed 1Gi the kubelet
# evicted every run ("Pod ephemeral local storage usage exceeds the total limit of containers
# 1Gi"). The agent now sets its own request/limit, kept within any LimitRange in the namespace.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib/test-helpers.sh"
source "$(lib_dir)/resource-sizing.sh"
set_test_file "test-agent-ephemeral.sh"
ROOT=$(repo_root)
PATCHING="$ROOT/src/patching.sh"
INSTALL="$ROOT/install.sh"

###############################################################################
# Test 1: _storage_to_mi
###############################################################################
for c in "1Gi 1024" "8Gi 8192" "500Mi 500" "1.5Gi 1536" "2048Ki 2" "1Ti 1048576" "2G 1907" "1536M 1464" "1073741824 1024" "100 0"; do
    set -- $c
    assert_eq "$(_storage_to_mi "$1")" "$2" "_storage_to_mi $1 -> $2"
done
assert_eq "$(_storage_to_mi abc)" "" "_storage_to_mi: unreadable -> empty"
assert_eq "$(_storage_to_mi 5Xi)" "" "_storage_to_mi: unknown suffix -> empty"
assert_eq "$(_storage_to_mi "")" "" "_storage_to_mi: empty -> empty"

###############################################################################
# Test 2: agent_ephemeral_storage within the namespace's LimitRanges
###############################################################################
lr() { # lr <type> <field> <value> -> one LimitRange item
    jq -nc --arg t "$1" --arg f "$2" --arg v "$3" '{spec: {limits: [{type: $t} + {($f): {"ephemeral-storage": $v}}]}}'
}
items() { jq -sc '{items: .}'; }
assert_eq "$(agent_ephemeral_storage '')" "1024 8192" "no LimitRange -> 1Gi request, 8Gi limit"
assert_eq "$(agent_ephemeral_storage '{"items":[]}')" "1024 8192" "empty LimitRange list -> defaults"
assert_eq "$(agent_ephemeral_storage "$(lr Container default 1Gi | items)")" "1024 8192" "LimitRange with only a 1Gi default (the evicting case) -> explicit 8Gi wins"
assert_eq "$(agent_ephemeral_storage "$(lr Container max 2Gi | items)")" "1024 2048 limit capped by a LimitRange max of 2Gi" "max 2Gi -> limit 2Gi, with a note"
assert_eq "$(agent_ephemeral_storage "$(lr Container max 512Mi | items)")" "512 512 limit capped by a LimitRange max of 512Mi" "max below the request -> request lowered to fit"
assert_eq "$(agent_ephemeral_storage "$(lr Pod max 10G | items)")" "1024 8192" "Pod max above 8Gi -> unchanged"
assert_eq "$(agent_ephemeral_storage "$(lr Pod max 4G | items)")" "1024 3814 limit capped by a LimitRange max of 4G" "Pod max 4G (decimal) -> 3814Mi"
assert_eq "$(agent_ephemeral_storage "$(lr Container min 2Gi | items)")" "2048 8192" "min 2Gi -> request raised"
assert_eq "$(agent_ephemeral_storage "$( (lr Container min 4Gi; lr Container max 2Gi) | items)")" "2048 2048 limit capped by a LimitRange max of 2Gi" "min above max (inconsistent) -> request = limit = max"
assert_eq "$(agent_ephemeral_storage "$(lr Container maxLimitRequestRatio 4 | items)")" "2048 8192" "limit/request ratio 4 -> request raised to 2Gi"
assert_eq "$(agent_ephemeral_storage "$(lr Container maxLimitRequestRatio 3 | items)")" "2731 8192" "ratio 3 -> request rounded up"
assert_eq "$(agent_ephemeral_storage "$( (lr Container max 6Gi; lr Container max 3Gi) | items)")" "1024 3072 limit capped by a LimitRange max of 3Gi" "two LimitRanges -> the lower max"
assert_eq "$(agent_ephemeral_storage '{"items":[{"spec":{"limits":[{"type":"PersistentVolumeClaim","max":{"storage":"1Gi"}}]}}]}')" "1024 8192" "PVC-only LimitRange -> ignored"
assert_eq "$(agent_ephemeral_storage '{"items":[{"spec":{"limits":[{"type":"Container","max":{"memory":"1Gi"}}]}}]}')" "1024 8192" "LimitRange without ephemeral-storage -> ignored"
assert_eq "$(agent_ephemeral_storage 'not json')" "1024 8192" "unreadable input (forbidden / no namespace) -> defaults"

###############################################################################
# Test 3: both scripts pass it to helm, after the agent's other resources
###############################################################################
for f in "$PATCHING" "$INSTALL"; do
    n=$(basename "$f")
    assert_contains "$(grep -n 'agent_ephemeral_storage "\$(kubectl get limitrange -n onelens-agent -o json' "$f")" "agent_ephemeral_storage" "$n reads the namespace's LimitRanges"
done
assert_eq "$(grep -c 'onelens-agent.resources.requests.ephemeral-storage=${AGENT_EPHEMERAL_REQUEST_MI}Mi' "$PATCHING")" "1" "patching.sh sets the ephemeral-storage request"
assert_eq "$(grep -c 'onelens-agent.resources.limits.ephemeral-storage=${AGENT_EPHEMERAL_LIMIT_MI}Mi' "$PATCHING")" "1" "patching.sh sets the ephemeral-storage limit"
assert_eq "$(grep -c 'onelens-agent.resources.requests.ephemeral-storage=${AGENT_EPHEMERAL_REQUEST_MI}Mi' "$INSTALL")" "1" "install.sh sets the ephemeral-storage request"
assert_eq "$(grep -c 'onelens-agent.resources.limits.ephemeral-storage=${AGENT_EPHEMERAL_LIMIT_MI}Mi' "$INSTALL")" "1" "install.sh sets the ephemeral-storage limit"

# patching.sh block, run with a fake kubectl: log line, warning, helm flags
es_block=$(sed -n '/^# Agent ephemeral storage: the local disk a run writes before upload/,/^HELM_CMD="\$HELM_CMD --set-string onelens-agent.resources.limits.ephemeral-storage/p' "$PATCHING")
assert_ne "$es_block" "" "patching.sh has the ephemeral-storage block"
_es() {
    local _t_lr="$1"
    ( HELM_CMD="helm upgrade"
      kubectl() { [ -n "$_t_lr" ] || return 1; printf '%s' "$_t_lr"; }
      eval "$es_block"; echo "CMD: $HELM_CMD" )
}
r=$(_es "")
assert_contains "$r" "Agent ephemeral storage: request 1024Mi, limit 8192Mi" "no LimitRange readable -> defaults logged"
assert_contains "$r" "CMD: helm upgrade --set-string onelens-agent.resources.requests.ephemeral-storage=1024Mi --set-string onelens-agent.resources.limits.ephemeral-storage=8192Mi" "...and passed to helm"
assert_eq "$(echo "$r" | grep -c WARNING || true)" "0" "...no warning"
r=$(_es "$(lr Container max 1Gi | items)")
assert_contains "$r" "request 1024Mi, limit 1024Mi (limit capped by a LimitRange max of 1Gi)" "max 1Gi -> capped and logged"
assert_contains "$r" "WARNING: agent runs on busy clusters write over 1Gi before upload" "...with a warning to raise the LimitRange max"

###############################################################################
# Test 4: rendered chart (defaults, and as the scripts set it)
###############################################################################
fp_block=$(grep -n "ContainerStatusUnknown|Evicted" "$PATCHING" || true)
assert_ne "$fp_block" "" "failed agent pods include ContainerStatusUnknown and Evicted (diagnosis runs for them)"
if ! command -v helm &>/dev/null || ! command -v yq &>/dev/null; then
    echo "SKIP: helm or yq not found, skipping chart rendering tests"; test_summary; exit $?
fi
_res() {
    helm template onelens-agent "$ROOT/charts/onelens-agent" -n onelens-agent -f "$ROOT/globalvalues.yaml" "$@" 2>/dev/null \
      | yq -o=json 'select(.kind == "CronJob" and .metadata.name == "onelens-agent") | .spec.jobTemplate.spec.template.spec.containers[0].resources' | jq -c '{r: .requests["ephemeral-storage"], l: .limits["ephemeral-storage"], m: .limits.memory}'
}
assert_eq "$(_res)" '{"r":"1Gi","l":"8Gi","m":"256Mi"}' "chart default (fresh install): 1Gi request, 8Gi limit, memory untouched"
assert_eq "$(_res --set onelens-agent.resources.limits.memory=2300Mi --set-string onelens-agent.resources.requests.ephemeral-storage=1024Mi --set-string onelens-agent.resources.limits.ephemeral-storage=2048Mi)" '{"r":"1024Mi","l":"2048Mi","m":"2300Mi"}' "as the scripts set it: capped limit, alongside memory"

test_summary
exit $?

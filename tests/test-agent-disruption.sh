#!/bin/bash
# Agent runs killed with their node (spot reclaim, drain, node shutdown, preemption): the
# agent Job ignores pods failed with the DisruptionTarget condition (podFailurePolicy), so
# it starts a replacement instead of failing the hour, while an agent error still fails at
# once (backoffLimit stays 0). And the updater logs what ended a failed agent pod.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib/test-helpers.sh"
set_test_file "test-agent-disruption.sh"
ROOT=$(repo_root)
PATCHING="$ROOT/src/patching.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

###############################################################################
# Test 1: the updater's diagnosis of a failed agent pod
###############################################################################
fn_block=$(sed -n '/^diagnose_agent_pod_end() {/,/^}/p' "$PATCHING")
assert_ne "$fn_block" "" "patching.sh defines diagnose_agent_pod_end"
eval "$fn_block"
assert_contains "$(grep -n 'diagnose_agent_pod_end "\$AGENT_FAIL_POD"' "$PATCHING")" "diagnose_agent_pod_end" "...and calls it for the diagnosed agent pod"
def_line=$(grep -n '^diagnose_agent_pod_end() {' "$PATCHING" | cut -d: -f1)
use_line=$(grep -n 'diagnose_agent_pod_end "\$AGENT_FAIL_POD"' "$PATCHING" | cut -d: -f1)
assert_lt "$def_line" "$use_line" "...defined before it is called"

POD_EVICTED='{"spec":{"nodeName":"ip-10-0-1-5.ec2.internal"},"status":{"phase":"Failed","reason":"Evicted","message":"The node was low on resource: memory.","conditions":[{"type":"DisruptionTarget","status":"True","reason":"EvictionByEvictionAPI","message":"Eviction API: evicting"}]}}'
POD_PLAIN='{"spec":{"nodeName":"ip-10-0-1-6.ec2.internal"},"status":{"phase":"Failed","conditions":[{"type":"Ready","status":"False"}]}}'
NODE_SPOT='{"metadata":{"labels":{"karpenter.sh/capacity-type":"spot","karpenter.sh/nodepool":"pool-spot-a"}}}'
NODE_EKS='{"metadata":{"labels":{"eks.amazonaws.com/capacityType":"ON_DEMAND","eks.amazonaws.com/nodegroup":"ng-1"}}}'
NODE_GKE='{"metadata":{"labels":{"cloud.google.com/gke-spot":"true","cloud.google.com/gke-nodepool":"spot-pool"}}}'
# _diag <pod json|""> <node mode: json-string | notfound | forbidden>
_diag() {
    local _t_pod="$1" _t_node="$2"
    (
        kubectl() {
            case "$1 $2" in
                "get pod") [ -n "$_t_pod" ] || { echo 'Error from server (NotFound)' >&2; return 1; }; printf '%s' "$_t_pod" ;;
                "get node")
                    case "$_t_node" in
                        notfound) echo 'Error from server (NotFound): nodes "x" not found'; return 1 ;;
                        forbidden) echo 'Error from server (Forbidden): nodes is forbidden'; return 1 ;;
                        *) printf '%s' "$_t_node" ;;
                    esac ;;
            esac
        }
        diagnose_agent_pod_end "onelens-agent-29933940-mb9l5"
    )
}
r=$(_diag "$POD_EVICTED" "$NODE_SPOT")
assert_contains "$r" "Pod status: phase=Failed reason=Evicted message=The node was low on resource: memory." "pod's own status reason and message"
assert_contains "$r" "DisruptionTarget: reason=EvictionByEvictionAPI message=Eviction API: evicting" "DisruptionTarget condition (who ended it)"
assert_contains "$r" "Node: ip-10-0-1-5.ec2.internal capacity=spot pool=pool-spot-a" "Karpenter node: capacity type and NodePool"
assert_contains "$(_diag "$POD_EVICTED" "$NODE_EKS")" "capacity=ON_DEMAND pool=ng-1" "EKS managed node group labels"
assert_contains "$(_diag "$POD_EVICTED" "$NODE_GKE")" "capacity=spot pool=spot-pool" "GKE spot labels"
assert_contains "$(_diag "$POD_EVICTED" '{"metadata":{}}')" "capacity=unknown pool=-" "node without known labels"
assert_contains "$(_diag "$POD_EVICTED" notfound)" "Node: ip-10-0-1-5.ec2.internal (gone: the node was removed after the pod ran)" "node gone -> says so"
r=$(_diag "$POD_EVICTED" forbidden)
assert_eq "$(echo "$r" | grep -c '^Node:' || true)" "0" "node not readable (RBAC) -> no node line, no error"
r=$(_diag "$POD_PLAIN" "$NODE_SPOT")
assert_contains "$r" "Pod status: phase=Failed reason=- message=-" "no pod reason -> dashes"
assert_eq "$(echo "$r" | grep -c 'DisruptionTarget' || true)" "0" "no DisruptionTarget condition -> no line"
assert_eq "$(_diag "" "$NODE_SPOT")" "" "pod already gone -> prints nothing"

# The event filter keeps eviction and kill events (it used to keep only Failed|Error|OOM|Back)
ev_line=$(grep -n 'AGENT_FAIL_EVENTS=$(kubectl get events' -A1 "$PATCHING" | tail -1)
for w in Evict Kill Preempt Taint Shutdown NodeNotReady; do
    assert_contains "$ev_line" "$w" "agent pod events keep '$w'"
done

###############################################################################
# Test 2: the agent Job's podFailurePolicy
###############################################################################
if ! command -v helm &>/dev/null || ! command -v yq &>/dev/null; then
    echo "SKIP: helm or yq not found, skipping chart rendering tests"
    test_summary
    exit $?
fi
cat > "$TMP/old-deployer-values.yaml" <<'YAML'
onelens-agent:
  cronJob:
    cronSchedule: "0 * * * *"
    backoffLimit: 0
    restartPolicy: "Never"
YAML
# _job <kube version> [helm args...] — the agent CronJob's job spec as compact JSON
_job() {
    local kv="$1"; shift
    helm template onelens-agent "$ROOT/charts/onelens-agent" -n onelens-agent -f "$ROOT/globalvalues.yaml" --kube-version "$kv" "$@" 2>/dev/null \
      | yq -o=json 'select(.kind == "CronJob" and .metadata.name == "onelens-agent") | .spec.jobTemplate.spec | {"backoffLimit": .backoffLimit, "pfp": (.podFailurePolicy // "none")}' \
      | jq -c .
}
PFP='{"rules":[{"action":"Ignore","onPodConditions":[{"type":"DisruptionTarget"}]}]}'
assert_eq "$(_job 1.28.0)" "{\"backoffLimit\":0,\"pfp\":$PFP}" "Kubernetes 1.28: disrupted pods ignored, backoffLimit stays 0"
assert_eq "$(_job v1.29.10-eks-7f9249a)" "{\"backoffLimit\":0,\"pfp\":$PFP}" "EKS-style version string"
assert_eq "$(_job 1.26.0)" "{\"backoffLimit\":0,\"pfp\":$PFP}" "Kubernetes 1.26 (first with podFailurePolicy on by default)"
assert_eq "$(_job 1.25.9)" '{"backoffLimit":0,"pfp":"none"}' "Kubernetes 1.25: field not rendered (API would reject it)"
assert_eq "$(_job 1.28.0 -f "$TMP/old-deployer-values.yaml")" "{\"backoffLimit\":0,\"pfp\":$PFP}" "old deployer values (no retryOnDisruption key) -> chart default on"
assert_eq "$(_job 1.28.0 --set onelens-agent.cronJob.retryOnDisruption=false)" '{"backoffLimit":0,"pfp":"none"}' "retryOnDisruption=false -> off"
assert_eq "$(_job 1.28.0 --set onelens-agent.cronJob.restartPolicy=OnFailure)" '{"backoffLimit":0,"pfp":"none"}' "restartPolicy OnFailure -> off (podFailurePolicy needs Never)"

test_summary
exit $?

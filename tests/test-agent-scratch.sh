#!/bin/bash
# Agent scratch volume. A cluster rewrote the agent's ephemeral-storage limit to 1Gi at
# admission, so an explicit limit didn't help and the kubelet kept evicting every run. With
# the scratch volume the run's files go to a per-run PVC (generic ephemeral volume) via
# TMPDIR, which doesn't count toward that limit. patching.sh turns it on once an agent pod is
# evicted for ephemeral storage and keeps it on via the sizing state. The diagnosis now shows
# a pod's admitted ephemeral-storage next to the template's, and policy-engine annotations.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib/test-helpers.sh"
set_test_file "test-agent-scratch.sh"
ROOT=$(repo_root)
PATCHING="$ROOT/src/patching.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

###############################################################################
# Test 1: patching.sh turns the scratch volume on
###############################################################################
sv_block="$(sed -n '/^# Agent scratch volume: a per-run PVC for those files/,/^    HELM_CMD="\$HELM_CMD --set onelens-agent.cronJob.scratchVolume.enabled=true"/p' "$PATCHING")
fi"
assert_contains "$sv_block" "agent.scratch_volume" "patching.sh has the scratch-volume block"
es_line=$(grep -n '^HELM_CMD="\$HELM_CMD --set-string onelens-agent.resources.limits.ephemeral-storage' "$PATCHING" | cut -d: -f1)
sv_line=$(grep -n '^# Agent scratch volume: a per-run PVC for those files' "$PATCHING" | cut -d: -f1)
helm_run=$(grep -n 'Running helm upgrade (latest chart' "$PATCHING" | head -1 | cut -d: -f1)
assert_gt "$sv_line" "$es_line" "...after the ephemeral-storage flags (HELM_CMD exists)"
assert_lt "$sv_line" "$helm_run" "...before the helm upgrade runs"

pods() { # pods <name> <reason> <message> -> pod list JSON
    jq -nc --arg n "$1" --arg r "$2" --arg m "$3" '{items: [{metadata: {name: $n}, status: {phase: "Failed", reason: $r, message: $m}}]}'
}
EPH='Pod ephemeral local storage usage exceeds the total limit of containers 1Gi. '
# _sv <current flag> <pods json>
_sv() {
    local _t_flag="$1" _t_pods="$2"
    (
        cd "$TMP"; : > svcalls
        HELM_CMD="helm upgrade"
        kubectl() {
            case "$1 $2" in
                "get configmap") printf '%s' "$_t_flag" ;;
                "get pods") printf '%s' "$_t_pods" ;;
                "patch configmap") echo "PATCH ${*: -1}" >> svcalls ;;
            esac
        }
        eval "$sv_block"
        echo "CMD: $HELM_CMD"; cat svcalls
    )
}
r=$(_sv "true" '{"items":[]}')
assert_contains "$r" "Agent scratch volume: on" "already on (sizing state) -> on"
assert_contains "$r" "CMD: helm upgrade --set onelens-agent.cronJob.scratchVolume.enabled=true" "...and passed to helm"
assert_eq "$(echo "$r" | grep -c PATCH || true)" "0" "...without rewriting the sizing state"

r=$(_sv "" "$(pods onelens-agent-29934180-h54x6 Evicted "$EPH")")
assert_contains "$r" "Agent scratch volume: turning on (onelens-agent-29934180-h54x6: Pod ephemeral local storage usage exceeds" "scheduled run evicted for ephemeral storage -> turned on, with the evidence"
assert_contains "$r" 'PATCH {"data":{"agent.scratch_volume":"true","agent.scratch_volume_since":"20' "...recorded in the sizing state"
assert_contains "$r" "CMD: helm upgrade --set onelens-agent.cronJob.scratchVolume.enabled=true" "...and passed to helm in this run"
r=$(_sv "" "$(pods onelens-agent-manual-1796050756-t6z4l Evicted "$EPH")")
assert_contains "$r" "turning on (onelens-agent-manual-1796050756-t6z4l" "manual run evicted for ephemeral storage -> turned on"

for c in "onelens-agent-29934180-x Evicted|The node was low on resource: memory. |memory-pressure eviction" \
         "onelens-agent-prometheus-server-6f8765d8d9-49cpd Evicted|$EPH|another OneLens pod's ephemeral eviction" \
         "onelens-agent-29934180-x Failed||ordinary failure"; do
    IFS='|' read -r who msg desc <<< "$c"
    n=${who% *}; reason=${who#* }
    r=$(_sv "" "$(pods "$n" "$reason" "$msg")")
    assert_eq "$(echo "$r" | grep -c 'scratchVolume.enabled' || true)" "0" "$desc -> stays off"
done
r=$(_sv "false" '{"items":[]}')
assert_eq "$(echo "$r" | grep -c 'scratchVolume.enabled\|Agent scratch volume' || true)" "0" "no eviction, flag not set -> off, nothing logged"

###############################################################################
# Test 2: the diagnosis shows admitted vs template ephemeral storage, and policy annotations
###############################################################################
fn_block=$(sed -n '/^diagnose_agent_pod_end() {/,/^}/p' "$PATCHING")
eval "$fn_block"
POD='{"metadata":{"annotations":{"policies.kyverno.io/last-applied-patches":"set-ephemeral-limit.mutate.kyverno.io: replaced /spec/containers/0/resources/limits/ephemeral-storage","kubectl.kubernetes.io/restartedAt":"x"}},"spec":{"nodeName":"n1","containers":[{"name":"onelens-agent","resources":{"requests":{"ephemeral-storage":"1Gi"},"limits":{"ephemeral-storage":"1Gi"}}}]},"status":{"phase":"Failed","reason":"Evicted","message":"Pod ephemeral local storage usage exceeds the total limit of containers 1Gi."}}'
TPL='{"spec":{"jobTemplate":{"spec":{"template":{"spec":{"containers":[{"name":"onelens-agent","resources":{"requests":{"ephemeral-storage":"1Gi"},"limits":{"ephemeral-storage":"8Gi"}}}]}}}}}}'
_diag() {
    local _t_pod="$1" _t_tpl="$2"
    ( kubectl() { case "$1 $2" in "get pod") printf '%s' "$_t_pod" ;; "get cronjob") printf '%s' "$_t_tpl" ;; "get node") echo 'NotFound'; return 1 ;; esac; }
      diagnose_agent_pod_end p1 )
}
r=$(_diag "$POD" "$TPL")
assert_contains "$r" "Ephemeral storage (request/limit): pod=1Gi/1Gi CronJob template=1Gi/8Gi" "admitted vs template ephemeral storage"
assert_contains "$r" "rewritten at admission" "...limits differ -> flagged as rewritten at admission"
assert_contains "$r" "Pod annotation: policies.kyverno.io/last-applied-patches=set-ephemeral-limit.mutate.kyverno.io" "policy-engine annotation shown (names the policy)"
assert_eq "$(echo "$r" | grep -c 'restartedAt' || true)" "0" "unrelated annotations not shown"
r=$(_diag "$POD" "$(echo "$TPL" | sed 's/8Gi/1Gi/')")
assert_eq "$(echo "$r" | grep -c 'rewritten at admission' || true)" "0" "same limit as the template -> not flagged"
r=$(_diag "$POD" "")
assert_contains "$r" "pod=1Gi/1Gi CronJob template=-" "template unreadable -> shown as -, not flagged"
assert_eq "$(echo "$r" | grep -c 'rewritten' || true)" "0" "...and not flagged"

###############################################################################
# Test 3: rendered chart
###############################################################################
if ! command -v helm &>/dev/null || ! command -v yq &>/dev/null; then
    echo "SKIP: helm or yq not found, skipping chart rendering tests"; test_summary; exit $?
fi
cat > "$TMP/old-deployer-values.yaml" <<'YAML'
onelens-agent:
  cronJob:
    cronSchedule: "0 * * * *"
    restartPolicy: "Never"
YAML
_spec() {
    helm template onelens-agent "$ROOT/charts/onelens-agent" -n onelens-agent -f "$ROOT/globalvalues.yaml" --kube-version 1.30.0 "$@" 2>/dev/null \
      | yq -o=json 'select(.kind == "CronJob" and .metadata.name == "onelens-agent") | .spec.jobTemplate.spec' | jq -c '{env: .template.spec.containers[0].env, mounts: .template.spec.containers[0].volumeMounts, vols: .template.spec.volumes, pfp: (.podFailurePolicy != null), eslim: .template.spec.containers[0].resources.limits["ephemeral-storage"]}'
}
assert_eq "$(_spec)" '{"env":null,"mounts":null,"vols":null,"pfp":true,"eslim":"8Gi"}' "default: no scratch volume (fleet unchanged), retry policy and 8Gi limit kept"
on=$(_spec --set onelens-agent.cronJob.scratchVolume.enabled=true)
assert_eq "$(echo "$on" | jq -c .env)" '[{"name":"TMPDIR","value":"/scratch"}]' "enabled: TMPDIR=/scratch"
assert_eq "$(echo "$on" | jq -c .mounts)" '[{"name":"scratch","mountPath":"/scratch"}]' "enabled: /scratch mounted"
assert_eq "$(echo "$on" | jq -c '.vols[0].ephemeral.volumeClaimTemplate.spec')" '{"accessModes":["ReadWriteOnce"],"storageClassName":"onelens-sc","resources":{"requests":{"storage":"5Gi"}}}' "enabled: per-run 5Gi PVC on onelens-sc"
assert_eq "$(echo "$on" | jq -c '[.pfp, .eslim]')" '[true,"8Gi"]' "enabled: retry policy and limit kept"
assert_eq "$(_spec -f "$TMP/old-deployer-values.yaml" --set onelens-agent.cronJob.scratchVolume.enabled=true | jq -c '.vols[0].ephemeral.volumeClaimTemplate.spec.resources')" '{"requests":{"storage":"5Gi"}}' "old deployer values (no scratchVolume key) + enabled -> chart defaults"
assert_eq "$(_spec --set onelens-agent.cronJob.scratchVolume.enabled=true --set onelens-agent.cronJob.scratchVolume.size=10Gi --set onelens-agent.cronJob.scratchVolume.storageClass=gp3 | jq -c '.vols[0].ephemeral.volumeClaimTemplate.spec | [.storageClassName, .resources.requests.storage]')" '["gp3","10Gi"]' "size and StorageClass can be set"

test_summary
exit $?

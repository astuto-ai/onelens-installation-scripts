#!/bin/bash
# Agent scratch volume. A cluster rewrote the agent's ephemeral-storage limit to 1Gi at
# admission, so an explicit limit didn't help and the kubelet kept evicting every run. With
# the scratch volume the run's files go to a per-run PVC (generic ephemeral volume) via
# TMPDIR, which doesn't count toward that limit. patching.sh turns it on once an agent pod is
# evicted for ephemeral storage and keeps it on via the sizing state. The PVC's StorageClass
# comes from the cluster (onelens-sc is gone on most EBS clusters, and a PVC on a missing class
# left every run Pending); runs stuck on a scratch PVC are cleared and a class that fails to
# provision is skipped for 24h. The diagnosis shows a pod's admitted ephemeral-storage next to
# the template's, and policy-engine annotations.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib/test-helpers.sh"
set_test_file "test-agent-scratch.sh"
ROOT=$(repo_root)
PATCHING="$ROOT/src/patching.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

###############################################################################
# Test 1: the scratch volume's StorageClass (agent_scratch_storage_class)
###############################################################################
source "$ROOT/lib/resource-sizing.sh"
# sc <name> <provisioner> <reclaimPolicy> <bindingMode> [default|beta-default]
sc() {
    jq -nc --arg n "$1" --arg p "$2" --arg r "$3" --arg b "$4" --arg d "${5:-}" '{metadata: {name: $n, annotations: (
        if $d == "default" then {"storageclass.kubernetes.io/is-default-class": "true"}
        elif $d == "beta-default" then {"storageclass.beta.kubernetes.io/is-default-class": "true"} else {} end)},
        provisioner: $p, reclaimPolicy: $r, volumeBindingMode: $b}'
}
scs() { jq -sc '{items: .}'; }
GP3=$(sc gp3 ebs.csi.aws.com Delete WaitForFirstConsumer default)
GP3P=$(sc gp3-persistent ebs.csi.aws.com Retain WaitForFirstConsumer)
GP2=$(sc gp2 kubernetes.io/aws-ebs Delete WaitForFirstConsumer)
OSC=$(sc onelens-sc ebs.csi.aws.com Delete WaitForFirstConsumer)
STAGING=$(printf '%s\n' "$GP3" "$GP3P" | scs)
pick() { agent_scratch_storage_class "$1" "${2:-ebs.csi.aws.com}"; }
assert_eq "$(pick "$(printf '%s\n' "$OSC" "$GP3" | scs)")" "onelens-sc" "onelens-sc exists -> onelens-sc (GKE and the few EBS clusters that kept it)"
assert_eq "$(pick "$STAGING")" "gp3" "onelens-sc gone, default gp3 + Retain gp3-persistent -> gp3"
assert_eq "$(pick "$(printf '%s\n' "$GP3P" "$(sc gp3 ebs.csi.aws.com Delete WaitForFirstConsumer)" | scs)")" "gp3" "no default -> the release's provisioner, Retain class skipped"
assert_eq "$(pick "$(printf '%s\n' "$(sc gp3-persistent ebs.csi.aws.com Retain WaitForFirstConsumer default)" "$GP2" | scs)")" "gp2" "default class is Retain -> skipped; in-tree aws-ebs counts as ebs.csi.aws.com"
assert_eq "$(pick "$(printf '%s\n' "$(sc a-imm ebs.csi.aws.com Delete Immediate)" "$(sc b-wffc ebs.csi.aws.com Delete WaitForFirstConsumer)" | scs)")" "b-wffc" "same provisioner -> WaitForFirstConsumer first"
assert_eq "$(pick "$(printf '%s\n' "$(sc x ebs.csi.aws.com Delete Immediate)" | scs)")" "x" "...an Immediate class still fits when it's the only one"
assert_eq "$(pick "$(printf '%s\n' "$GP3P" "$(sc local kubernetes.io/no-provisioner Delete WaitForFirstConsumer)" | scs)")" "" "only Retain and static classes -> none"
assert_eq "$(pick "$(printf '%s\n' "$(sc lp rancher.io/local-path Delete WaitForFirstConsumer)" | scs)")" "" "unknown provisioner, not default -> none"
assert_eq "$(pick "$(printf '%s\n' "$(sc lp rancher.io/local-path Delete WaitForFirstConsumer default)" | scs)")" "lp" "...the cluster's default class is used whatever its provisioner"
assert_eq "$(pick "$(printf '%s\n' "$(sc old ebs.csi.aws.com Delete WaitForFirstConsumer beta-default)" "$(sc a ebs.csi.aws.com Delete WaitForFirstConsumer)" | scs)")" "old" "beta default annotation honoured"
assert_eq "$(pick "$(printf '%s\n' "$(sc managed kubernetes.io/azure-disk Delete WaitForFirstConsumer)" | scs)" disk.csi.azure.com)" "managed" "Azure in-tree class matches the CSI provisioner"
assert_eq "$(pick "$(printf '%s\n' "$(sc premium-rwo pd.csi.storage.gke.io Delete WaitForFirstConsumer)" | scs)" "")" "premium-rwo" "provisioner unknown -> a known block-disk class"
assert_eq "$(pick "$(printf '%s\n' "$(sc efs efs.csi.aws.com Delete Immediate)" | scs)" "")" "" "...but not EFS unless it's the default or the release's own"
assert_eq "$(pick "$(sc noreclaim ebs.csi.aws.com '' WaitForFirstConsumer | jq -c 'del(.reclaimPolicy)' | scs)")" "noreclaim" "reclaimPolicy unset = Delete"
assert_eq "$(agent_scratch_storage_class "$(printf '%s\n' "$GP3" "$GP2" | scs)" ebs.csi.aws.com gp3)" "gp2" "class to skip (failed to provision) -> the next one"
assert_eq "$(agent_scratch_storage_class "$STAGING" ebs.csi.aws.com gp3)" "" "...none left -> none"
assert_eq "$(pick "")" "" "nothing readable -> none"
assert_eq "$(pick "Error from server (Forbidden)")" "" "not JSON -> none, no error"

###############################################################################
# Test 2: patching.sh turns the scratch volume on, on a class that exists
###############################################################################
sv_block="$(sed -n '/^# Agent scratch volume: a per-run PVC for those files/,/^        HELM_CMD="\$HELM_CMD --set-string onelens-agent.cronJob.scratchVolume.storageClass=/p' "$PATCHING")
    fi
fi"
assert_contains "$sv_block" "agent_scratch_storage_class" "patching.sh has the scratch-volume block"
es_line=$(grep -n '^HELM_CMD="\$HELM_CMD --set-string onelens-agent.resources.limits.ephemeral-storage' "$PATCHING" | cut -d: -f1)
sv_line=$(grep -n '^# Agent scratch volume: a per-run PVC for those files' "$PATCHING" | cut -d: -f1)
helm_run=$(grep -n 'Running helm upgrade (latest chart' "$PATCHING" | head -1 | cut -d: -f1)
scp_line=$(grep -n '^  SC_PROVISIONER=\$(_get' "$PATCHING" | head -1 | cut -d: -f1)
assert_gt "$sv_line" "$es_line" "...after the ephemeral-storage flags (HELM_CMD exists)"
assert_gt "$sv_line" "$scp_line" "...after SC_PROVISIONER is read"
assert_lt "$sv_line" "$helm_run" "...before the helm upgrade runs"

NOW=$(date -u +%s)
iso() { date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }
EPH='Pod ephemeral local storage usage exceeds the total limit of containers 1Gi. '
evicted() { jq -nc --arg n "$1" --arg m "$2" '{metadata: {name: $n, creationTimestamp: "2026-11-30T18:00:00Z"}, status: {phase: "Failed", reason: "Evicted", message: $m}}'; }
# pending <name> <age s> <scratch class|none|default> [job|-] [terminating]
pending() {
    jq -nc --arg n "$1" --arg t "$(iso $(( NOW - $2 )))" --arg sc "$3" --arg j "${4:-job-$1}" --arg term "${5:-}" '{metadata: ({name: $n, creationTimestamp: $t,
        ownerReferences: (if $j == "-" then [] else [{kind: "Job", name: $j}] end)} + (if $term != "" then {deletionTimestamp: $t} else {} end)),
        spec: {volumes: ([{name: "kube-api-access", projected: {}}] + (if $sc == "none" then [] else [{name: "scratch", ephemeral: {volumeClaimTemplate: {spec: (
            {accessModes: ["ReadWriteOnce"]} + (if $sc == "default" then {} else {storageClassName: $sc} end))}}}] end))},
        status: {phase: "Pending"}}'
}
podlist() { jq -sc '{items: .}'; }
# pvc <phase> [selected-node]
pvc() { jq -nc --arg p "$1" --arg node "${2:-}" '{metadata: {annotations: (if $node != "" then {"volume.kubernetes.io/selected-node": $node} else {} end)}, status: {phase: $p}}'; }
# _sv <sizing data JSON> <pods> <storageclasses> [pvc|missing] [events]
_sv() {
    local _t_pods="$2" _t_scs="$3" _t_pvc="${4:-missing}" _t_ev="${5:-}"
    (
        cd "$TMP"; : > svcalls; printf '%s' "$1" > sizing.json
        HELM_CMD="helm upgrade"; SC_PROVISIONER="ebs.csi.aws.com"
        kubectl() {
            case "$1 $2" in
                "get pods") printf '%s' "$_t_pods" ;;
                "get storageclass") printf '%s' "$_t_scs" ;;
                "get configmap") jq -c '{data: .}' sizing.json ;;
                "get pvc") echo "GETPVC $3" >> svcalls; [ "$_t_pvc" = "missing" ] && return 1; printf '%s' "$_t_pvc" ;;
                "get events") jq -nc --arg m "$_t_ev" '{items: (if $m == "" then [] else [{reason: "ProvisioningFailed", message: $m}] end)}' ;;
                "delete job"|"delete pod") echo "DELETE $2 $3" >> svcalls ;;
                "patch configmap")
                    local _p="${*: -1}"; echo "PATCH $_p" >> svcalls
                    jq -c --argjson p "$_p" '. + $p.data' sizing.json > sizing.new && mv sizing.new sizing.json ;;
            esac
        }
        eval "$sv_block"
        echo "CMD: $HELM_CMD"; cat svcalls; echo "SIZING: $(cat sizing.json)"
    )
}
ON='{"agent.scratch_volume":"true"}'
NOPODS='{"items":[]}'
r=$(_sv "$ON" "$NOPODS" "$(printf '%s\n' "$OSC" "$GP3" | scs)")
assert_contains "$r" "Agent scratch volume: on (StorageClass onelens-sc)" "on, onelens-sc exists -> onelens-sc"
assert_contains "$r" "CMD: helm upgrade --set onelens-agent.cronJob.scratchVolume.enabled=true --set-string onelens-agent.cronJob.scratchVolume.storageClass=onelens-sc" "...both passed to helm"
assert_eq "$(echo "$r" | grep -c '^PATCH' || true)" "0" "...sizing state not rewritten"
r=$(_sv "$ON" "$NOPODS" "$STAGING")
assert_contains "$r" "Agent scratch volume: on (StorageClass gp3)" "on, onelens-sc gone (EBS) -> the cluster's gp3"
assert_contains "$r" "scratchVolume.storageClass=gp3" "...passed to helm"
assert_contains "$r" "StorageClasses: gp3 (ebs.csi.aws.com, Delete, WaitForFirstConsumer, default); gp3-persistent (ebs.csi.aws.com, Retain, WaitForFirstConsumer)" "...and the cluster's classes are logged"
r=$(_sv '{}' "$(evicted onelens-agent-29934180-h54x6 "$EPH" | podlist)" "$STAGING")
assert_contains "$r" "Agent scratch volume: turning on (onelens-agent-29934180-h54x6: Pod ephemeral local storage usage exceeds" "evicted for ephemeral storage -> turned on, with the evidence"
assert_contains "$r" '"agent.scratch_volume":"true","agent.scratch_volume_since":"20' "...recorded in the sizing state"
assert_contains "$r" "Agent scratch volume: on (StorageClass gp3)" "...on a class that exists, in this run"
r=$(_sv '{}' "$(evicted onelens-agent-manual-1796050756-t6z4l "$EPH" | podlist)" "$STAGING")
assert_contains "$r" "turning on (onelens-agent-manual-1796050756-t6z4l" "manual run evicted -> turned on"
for c in "onelens-agent-29934180-x|The node was low on resource: memory. |memory-pressure eviction" \
         "onelens-agent-prometheus-server-6f8765d8d9-49cpd|$EPH|another OneLens pod's ephemeral eviction"; do
    IFS='|' read -r n msg desc <<< "$c"
    r=$(_sv '{}' "$(evicted "$n" "$msg" | podlist)" "$STAGING")
    assert_eq "$(echo "$r" | grep -c 'scratchVolume\|Agent scratch volume' || true)" "0" "$desc -> stays off, nothing logged"
done
r=$(_sv "$ON" "$NOPODS" "$(printf '%s\n' "$GP3P" | scs)")
assert_contains "$r" "WARNING: Agent scratch volume: off, no StorageClass fits" "on, but only a Retain class -> off with a warning"
assert_eq "$(echo "$r" | grep -c 'scratchVolume' || true)" "0" "...nothing passed to helm (runs keep the container's storage)"
r=$(_sv "$ON" "$NOPODS" "")
assert_contains "$r" "StorageClasses: (none readable)" "classes unreadable -> logged"
assert_contains "$r" "off, no StorageClass fits" "...and off"

# 24h block of a class that failed to provision
r=$(_sv "{\"agent.scratch_volume\":\"true\",\"agent.scratch_volume_blocked_sc\":\"gp3\",\"agent.scratch_volume_blocked_at\":\"$(( NOW - 3600 ))\",\"agent.scratch_volume_blocked_reason\":\"its PVC (StorageClass gp3) is still Pending\"}" "$NOPODS" "$STAGING")
assert_contains "$r" "Agent scratch volume: skipping StorageClass gp3 for 24h, it did not provision a run's volume (its PVC (StorageClass gp3) is still Pending)" "class blocked 1h ago -> skipped, with the reason"
assert_contains "$r" "WARNING: Agent scratch volume: off, no StorageClass fits (needs a dynamic provisioner and reclaimPolicy Delete, other than gp3)" "...no other class -> off"
assert_eq "$(echo "$r" | grep -c 'scratchVolume.enabled' || true)" "0" "...not passed to helm"
r=$(_sv "{\"agent.scratch_volume\":\"true\",\"agent.scratch_volume_blocked_sc\":\"gp3\",\"agent.scratch_volume_blocked_at\":\"$(( NOW - 3600 ))\"}" "$NOPODS" "$(printf '%s\n' "$GP3" "$GP2" | scs)")
assert_contains "$r" "Agent scratch volume: on (StorageClass gp2)" "...another class fits -> that one"
r=$(_sv "{\"agent.scratch_volume\":\"true\",\"agent.scratch_volume_blocked_sc\":\"gp3\",\"agent.scratch_volume_blocked_at\":\"$(( NOW - 90000 ))\"}" "$NOPODS" "$STAGING")
assert_contains "$r" "Agent scratch volume: on (StorageClass gp3)" "blocked over 24h ago -> retried"
r=$(_sv "{\"agent.scratch_volume\":\"true\",\"agent.scratch_volume_blocked_sc\":\"onelens-sc\",\"agent.scratch_volume_blocked_at\":\"$NOW\"}" "$NOPODS" "$STAGING")
assert_contains "$r" "on (StorageClass gp3)" "a different class blocked -> this one used"

# Runs stuck on a scratch PVC that can't bind
PF='storageclass.storage.k8s.io "onelens-sc" not found'
r=$(_sv "$ON" "$(pending onelens-agent-manual-1796102042-hqvdt 300 onelens-sc onelens-agent-manual-1796102042 | podlist)" "$STAGING" missing "$PF")
assert_contains "$r" "WARNING: Agent run onelens-agent-manual-1796102042-hqvdt stuck Pending for 30" "run on a missing class -> stuck (no 10 min wait)"
assert_contains "$r" "StorageClass onelens-sc does not exist (ProvisioningFailed: storageclass.storage.k8s.io \"onelens-sc\" not found)" "...with the reason and the PVC's event"
assert_contains "$r" "DELETE job onelens-agent-manual-1796102042" "...its Job deleted so the next run can start"
assert_eq "$(echo "$r" | grep -c '^PATCH' || true)" "0" "...nothing blocked (the class just doesn't exist)"
assert_contains "$r" "Agent scratch volume: on (StorageClass gp3)" "...and the volume moves to a class that exists"
GP3_FAIL='failed to provision volume with StorageClass "gp3": rpc error: AccessDenied kms:CreateGrant'
r=$(_sv "$ON" "$(pending onelens-agent-29934480-abcde 700 gp3 | podlist)" "$STAGING" "$(pvc Pending ip-10-0-0-1)" "$GP3_FAIL")
assert_contains "$r" "stuck Pending for 70" "existing class, node picked, PVC unbound after 10 min -> stuck"
assert_contains "$r" "its PVC (StorageClass gp3) is still Pending (ProvisioningFailed: failed to provision volume" "...reason includes the provisioning error"
assert_contains "$r" "DELETE job job-onelens-agent-29934480-abcde" "...Job deleted"
assert_contains "$r" '"agent.scratch_volume_blocked_sc":"gp3"' "...class blocked in the sizing state"
assert_contains "$r" "skipping StorageClass gp3 for 24h" "...and not used in this same run"
assert_eq "$(echo "$r" | grep -c 'scratchVolume.enabled' || true)" "0" "...so helm renders no scratch volume"
r=$(_sv "$ON" "$(pending onelens-agent-29934480-abcde 300 gp3 | podlist)" "$STAGING" "$(pvc Pending ip-10-0-0-1)")
assert_eq "$(echo "$r" | grep -c 'stuck\|^DELETE\|^PATCH' || true)" "0" "node picked but under 10 min -> left alone"
r=$(_sv "$ON" "$(pending onelens-agent-29934480-abcde 3000 gp3 | podlist)" "$STAGING" "$(pvc Pending)")
assert_eq "$(echo "$r" | grep -c 'stuck\|^DELETE\|^PATCH' || true)" "0" "WaitForFirstConsumer, no node picked yet (waiting for capacity) -> not blamed on the class"
assert_contains "$r" "on (StorageClass gp3)" "...and the volume stays on"
r=$(_sv "$ON" "$(pending onelens-agent-29934480-abcde 700 x-imm | podlist)" "$(printf '%s\n' "$GP3" "$(sc x-imm ebs.csi.aws.com Delete Immediate)" | scs)" "$(pvc Pending)")
assert_contains "$r" "its PVC (StorageClass x-imm) is still Pending" "Immediate class, PVC unbound after 10 min -> stuck"
r=$(_sv "$ON" "$(pending onelens-agent-29934480-abcde 700 gp3 | podlist)" "$STAGING" missing)
assert_contains "$r" "its PVC was never created" "PVC never created after 10 min (quota or policy) -> stuck"
assert_contains "$r" '"agent.scratch_volume_blocked_sc":"gp3"' "...class blocked"
r=$(_sv "$ON" "$(pending onelens-agent-29934480-abcde 120 gp3 | podlist)" "$STAGING" missing)
assert_eq "$(echo "$r" | grep -c 'stuck' || true)" "0" "PVC not created yet, 2 min old -> left alone"
r=$(_sv "$ON" "$(pending onelens-agent-29934480-abcde 3000 gp3 | podlist)" "$STAGING" "$(pvc Bound ip-10-0-0-1)")
assert_eq "$(echo "$r" | grep -c 'stuck\|^DELETE' || true)" "0" "PVC Bound, pod Pending for another reason -> left alone"
r=$(_sv "$ON" "$(pending onelens-agent-29934480-abcde 3000 none | podlist)" "$STAGING")
assert_eq "$(echo "$r" | grep -c 'stuck\|GETPVC' || true)" "0" "Pending run without a scratch volume -> not looked at"
r=$(_sv "$ON" "$(pending onelens-agent-prometheus-server-x 3000 onelens-sc | podlist)" "$STAGING")
assert_eq "$(echo "$r" | grep -c 'stuck' || true)" "0" "non-agent pod -> not looked at"
r=$(_sv "$ON" "$(pending onelens-agent-29934480-abcde 3000 onelens-sc job-x terminating | podlist)" "$STAGING")
assert_eq "$(echo "$r" | grep -c 'stuck' || true)" "0" "terminating pod -> not looked at"
r=$(_sv "$ON" "$(pending onelens-agent-29934480-abcde 3000 default | podlist)" "$STAGING" "$(pvc Pending)")
assert_eq "$(echo "$r" | grep -c 'does not exist' || true)" "0" "PVC without a class name (cluster default) -> not 'does not exist'"
r=$(_sv "$ON" "$(pending onelens-agent-manual-1-x 300 onelens-sc - | podlist)" "$STAGING" missing)
assert_contains "$r" "DELETE pod onelens-agent-manual-1-x" "stuck pod without a Job -> the pod is deleted"
r=$(_sv "$ON" "$(pending onelens-agent-29934480-abcde 300 onelens-sc | podlist)" "" missing)
assert_eq "$(echo "$r" | grep -c 'stuck' || true)" "0" "classes unreadable -> a class is never called missing"
r=$(_sv '{}' "$(printf '%s\n' "$(pending onelens-agent-manual-1796102042-hqvdt 300 onelens-sc onelens-agent-manual-1796102042)" | podlist)" "$STAGING" missing)
assert_contains "$r" "DELETE job onelens-agent-manual-1796102042" "stuck run cleared even with the volume turned off"

###############################################################################
# Test 3: the diagnosis shows admitted vs template ephemeral storage, and policy annotations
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
# Test 4: rendered chart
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

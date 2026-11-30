#!/bin/bash
# karpenter.sh/do-not-disrupt on the short-lived OneLens pods: agent runs (a run killed
# with its node leaves the hour unexported) and updater runs (a run killed during helm
# upgrade leaves the release pending). They hold a node only while they run. Long-running
# pods (Prometheus, VictoriaMetrics, KSM, OpenCost, pushgateway) don't get it, as it would
# keep their node out of consolidation and drift for good. Old deployers'
# globalvalues.yaml set podAnnotations: {} and must not wipe the chart default;
# patching.sh adds the annotation to older updater CronJobs.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib/test-helpers.sh"
set_test_file "test-do-not-disrupt.sh"
ROOT=$(repo_root)
PATCHING="$ROOT/src/patching.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
KEY='karpenter.sh/do-not-disrupt'

###############################################################################
# Test 1: patching.sh adds the annotation to the live updater CronJob
###############################################################################
dnd_block=$(sed -n '/^# Karpenter: don.t consolidate or drift the node an updater run is on/,/^fi$/p' "$PATCHING")
assert_ne "$dnd_block" "" "patching.sh has the updater CronJob do-not-disrupt block"

# _dnd <current annotation value> [patch rc] [get rc]
_dnd() {
    local _t_cur="$1" _t_patch_rc="${2:-0}" _t_get_rc="${3:-0}"
    (
        cd "$TMP"; : > calls
        kubectl() {
            case "$1" in
                get) echo "get" >> calls; [ "$_t_get_rc" = 0 ] || return "$_t_get_rc"; printf '%s' "$_t_cur" ;;
                patch) echo "patch ${*: -1}" >> calls; return "$_t_patch_rc" ;;
                *) echo "unexpected: $*" >> calls ;;
            esac
        }
        eval "$dnd_block"
        echo "--"; cat calls
    )
}
r=$(_dnd "")
assert_contains "$r" "CronJob onelensupdater: added $KEY to its pods" "annotation missing -> added, and logged"
assert_contains "$r" "patch -p={\"spec\":{\"jobTemplate\":{\"spec\":{\"template\":{\"metadata\":{\"annotations\":{\"$KEY\":\"true\"}}}}}}}" "...as a merge patch on the job's pod template"
assert_contains "$dnd_block" "field-manager='Helm'" "...owned by Helm's field manager, like the TTL patch above it"
r=$(_dnd "true")
assert_eq "$(echo "$r" | grep -c '^patch' || true)" "0" "annotation already there -> no patch"
r=$(_dnd "false")
assert_eq "$(echo "$r" | grep -c '^patch' || true)" "1" "annotation set to false -> set to true"
r=$(_dnd "" 1)
assert_eq "$(echo "$r" | grep -c 'added' || true)" "0" "patch refused (RBAC) -> nothing logged, run goes on"
r=$(_dnd "" 1 1)
assert_eq "$(echo "$r" | grep -c 'added' || true)" "0" "no updater CronJob (one-shot install) -> nothing logged, run goes on"

###############################################################################
# Test 1b: a failed agent pod's diagnosis — only OOMKilled is an OOM
###############################################################################
# Exit 137 without OOMKilled is a SIGKILL from outside (eviction, node removed); the
# pre-helm bump only raises memory for OOMKilled, so the log must not promise one.
oom_block=$(sed -n '/^                # Agent OOM memory: handled in pre-helm section/,/^                fi$/p' "$PATCHING")
assert_ne "$oom_block" "" "patching.sh has the agent failure diagnosis block"
# _diag <terminated reason> <exit code> [logs] [bumped]
_diag() {
    ( AGENT_TERM_REASON="$1" AGENT_EXIT_CODE="$2" AGENT_FAIL_LOGS="${3:-}" _AGENT_OOM_BUMPED="${4:-false}" ONELENS_MEMORY_LIMIT=2300Mi
      eval "$oom_block" )
}
assert_contains "$(_diag OOMKilled 137)" "Agent OOM detected — will be addressed on next patching run" "OOMKilled -> reported as OOM, raised next run"
assert_contains "$(_diag OOMKilled 137 "" true)" "memory already bumped in pre-helm section (2300Mi)" "OOMKilled, already bumped -> says so"
r=$(_diag Error 137)
assert_contains "$r" "Agent killed from outside (exit 137, reason Error, not OOMKilled at its 2300Mi limit)" "exit 137 with reason Error -> killed from outside"
assert_eq "$(echo "$r" | grep -c 'OOM detected' || true)" "0" "...and not reported as an OOM"
assert_contains "$(_diag "" 137)" "reason unknown" "exit 137, reason unreadable -> killed from outside, reason unknown"
assert_contains "$(_diag Error 1 "MemoryError: cannot allocate")" "ran out of memory inside its process" "MemoryError in its logs -> reported, without promising a raise"
assert_eq "$(_diag Error 1 "Connect call failed")" "" "ordinary failure (exit 1) -> no memory message"

###############################################################################
# Test 2: rendered charts
###############################################################################
if ! command -v helm &>/dev/null || ! command -v yq &>/dev/null; then
    echo "SKIP: helm or yq not found, skipping chart rendering tests"
    test_summary
    exit $?
fi

# An old deployer's globalvalues.yaml: podAnnotations: {} where the new defaults live
cat > "$TMP/old-deployer-values.yaml" <<'EOF'
onelens-agent:
  cronJob:
    podAnnotations: {}
  victoriaMetrics:
    podAnnotations: {}
prometheus:
  server:
    podAnnotations: {}
EOF

# _ann <kind> <name> <backend> [values file...] — the pod template's do-not-disrupt value
_ann() {
    local kind="$1" name="$2" backend="$3"; shift 3
    local args=() f
    for f in "$@"; do args+=(-f "$f"); done
    helm template onelens-agent "$ROOT/charts/onelens-agent" -n onelens-agent -f "$ROOT/globalvalues.yaml" "${args[@]+"${args[@]}"}" \
        --set onelens-agent.metricsBackend="$backend" 2>/dev/null \
      | yq "select(.kind == \"$kind\" and .metadata.name == \"$name\") | (.spec.jobTemplate.spec.template.metadata.annotations // .spec.template.metadata.annotations // {}) | .[\"$KEY\"] // \"none\"" 2>/dev/null \
      | grep -v '^---$' | head -1
}
assert_eq "$(_ann CronJob onelens-agent prometheus)" "true" "agent run pods carry $KEY"
assert_eq "$(_ann CronJob onelens-agent victoriametrics)" "true" "...on the VictoriaMetrics backend too"
assert_eq "$(_ann CronJob onelens-agent prometheus "$TMP/old-deployer-values.yaml")" "true" "old deployer values (podAnnotations: {}) keep it on agent runs"
assert_eq "$(_ann Deployment onelens-agent-prometheus-server prometheus)" "none" "Prometheus server left movable (would hold its node for good)"
assert_eq "$(_ann Deployment onelens-agent-victoriametrics victoriametrics)" "none" "VictoriaMetrics left movable (same)"
for d in onelens-agent-kube-state-metrics onelens-agent-prometheus-opencost-exporter onelens-agent-prometheus-pushgateway; do
    assert_eq "$(_ann Deployment "$d" prometheus)" "none" "$d left movable"
done
vm_set=$(helm template onelens-agent "$ROOT/charts/onelens-agent" -n onelens-agent -f "$ROOT/globalvalues.yaml" \
    --set onelens-agent.metricsBackend=victoriametrics --set-string 'onelens-agent.victoriaMetrics.podAnnotations.example\.com/team=metrics' 2>/dev/null \
  | yq 'select(.kind == "Deployment" and .metadata.name == "onelens-agent-victoriametrics") | .spec.template.metadata.annotations["example.com/team"]' | grep -v '^---$' | head -1)
assert_eq "$vm_set" "metrics" "VictoriaMetrics podAnnotations value reaches its pods when set"

# Annotation values must be strings; a YAML boolean would be rejected by the API server
typ=$(helm template onelens-agent "$ROOT/charts/onelens-agent" -n onelens-agent -f "$ROOT/globalvalues.yaml" 2>/dev/null \
    | yq "select(.kind == \"CronJob\" and .metadata.name == \"onelens-agent\") | .spec.jobTemplate.spec.template.metadata.annotations[\"$KEY\"] | tag" | grep -v '^---$' | head -1)
assert_eq "$typ" "!!str" "the value renders as the string \"true\""

dep=$(helm template onelensdeployer "$ROOT/charts/onelensdeployer" -n onelens-agent 2>/dev/null \
    | yq "select(.kind == \"CronJob\" and .metadata.name == \"onelensupdater\") | .spec.jobTemplate.spec.template.metadata.annotations[\"$KEY\"] // \"none\"" | grep -v '^---$' | head -1)
assert_eq "$dep" "true" "deployer chart: updater run pods carry $KEY"

test_summary
exit $?

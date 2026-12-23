#!/bin/bash
# OpenCost downloads and parses its cloud's price list on every start, before it serves
# /healthz. At 100m CPU that took ~170s on an AWS cluster, past the ~150s the chart's
# liveness probe allowed, so OpenCost was killed on every start and the agent exported
# nothing. patching.sh gives it a 300s liveness delay on every helm upgrade.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib/test-helpers.sh"
set_test_file "test-opencost-liveness.sh"
ROOT=$(repo_root)
PATCHING="$ROOT/src/patching.sh"
FLAG='--set prometheus-opencost-exporter.opencost.exporter.livenessProbe.initialDelaySeconds=300'

###############################################################################
# Test 1: the helm upgrade carries the delay
###############################################################################
block=$(sed -n '/^# OpenCost liveness: /,/^HELM_CMD="\$HELM_CMD --set prometheus-opencost-exporter.opencost.exporter.livenessProbe/p' "$PATCHING")
assert_ne "$block" "" "OpenCost liveness block found"
cmd=$(HELM_CMD="helm upgrade"; eval "$block"; echo "$HELM_CMD")
assert_eq "$cmd" "helm upgrade $FLAG" "adds the 300s liveness delay to the helm command"

block_line=$(grep -n '^# OpenCost liveness: ' "$PATCHING" | cut -d: -f1)
build_line=$(grep -n '^HELM_CMD="helm upgrade onelens-agent' "$PATCHING" | head -1 | cut -d: -f1)
run_line=$(grep -n '^eval "\$HELM_CMD --timeout' "$PATCHING" | head -1 | cut -d: -f1)
retry_line=$(grep -n 'RETRY_CMD="\$HELM_CMD ' "$PATCHING" | head -1 | cut -d: -f1)
assert_gt "$block_line" "$build_line" "added after HELM_CMD is first built"
assert_lt "$block_line" "$run_line" "...before the helm upgrade runs"
assert_lt "$block_line" "$retry_line" "...and before the OOM retry reuses HELM_CMD"
# Unconditional: at top level of the script, not inside an if
assert_eq "$(grep -c "^HELM_CMD=\"\$HELM_CMD $FLAG\"" "$PATCHING")" "1" "set on every run (not behind a condition)"

###############################################################################
# Test 2: the rendered OpenCost Deployment (local chart + globalvalues.yaml)
###############################################################################
if command -v helm >/dev/null 2>&1 && command -v yq >/dev/null 2>&1; then
    render() {
        helm template onelens-agent "$ROOT/charts/onelens-agent" -f "$ROOT/globalvalues.yaml" "$@" \
            --show-only charts/prometheus-opencost-exporter/templates/deployment.yaml 2>/dev/null
    }
    probe() { yq -r ".spec.template.spec.containers[0].$1" <<< "$2"; }
    # shellcheck disable=SC2086
    with=$(render $FLAG)
    without=$(render)
    assert_ne "$with" "" "chart renders with the flag"
    assert_eq "$(probe livenessProbe.initialDelaySeconds "$without")" "120" "without it: 120s (the value OpenCost was killed under)"
    assert_eq "$(probe livenessProbe.initialDelaySeconds "$with")" "300" "with it: 300s"
    assert_eq "$(probe livenessProbe.periodSeconds "$with")/$(probe livenessProbe.failureThreshold "$with")" "10/3" "period and threshold unchanged (a hung OpenCost still restarts 30s after the delay)"
    assert_eq "$(probe livenessProbe.httpGet.path "$with")" "/healthz" "still probes /healthz"
    assert_eq "$(probe readinessProbe.initialDelaySeconds "$with")" "120" "readiness unchanged (it gates Ready, never restarts)"
    # A values file that sets the probe (an older deployer's globalvalues, a customer's
    # values) doesn't win over the --set
    vf=$(mktemp)
    printf 'prometheus-opencost-exporter:\n  opencost:\n    exporter:\n      livenessProbe:\n        initialDelaySeconds: 60\n' > "$vf"
    # shellcheck disable=SC2086
    over=$(render -f "$vf" $FLAG)
    rm -f "$vf"
    assert_eq "$(probe livenessProbe.initialDelaySeconds "$over")" "300" "a values file's probe delay is overridden"
else
    echo "  (helm or yq not found: render checks skipped)"
fi

test_summary
exit $?

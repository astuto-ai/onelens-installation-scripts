#!/bin/bash

# --- Log capture & reporting ---
# Captures all script output and sends it to the API as patching_logs on exit.
# Works regardless of which entrypoint.sh version is running this script.
_PATCH_LOG_FILE=$(mktemp 2>/dev/null || echo "/tmp/_patching_log_$$")
exec > >(tee -a "$_PATCH_LOG_FILE") 2>&1

_send_patching_logs() {
    local exit_code=$?
    # Close stdout/stderr to flush the tee subprocess before reading the log file
    exec 1>&- 2>&-
    sleep 1
    # Only send if we have credentials (extracted later in script from helm release)
    if [ -n "$REGISTRATION_ID" ] && [ -n "$CLUSTER_TOKEN" ]; then
        local log_content
        log_content=$(cat "$_PATCH_LOG_FILE" 2>/dev/null || true)
        # Truncate to 100000 chars (keep tail — most recent diagnostics are at the end)
        if [ ${#log_content} -gt 100000 ]; then
            log_content="[truncated]...${log_content: -99900}"
        fi
        # Send only patching_logs — don't overwrite logs/patch_status/patching_enabled
        # (entrypoint.sh handles those fields separately)
        local payload
        payload=$(jq -n \
            --arg reg_id "$REGISTRATION_ID" \
            --arg token "$CLUSTER_TOKEN" \
            --arg plogs "$log_content" \
            '{registration_id: $reg_id, cluster_token: $token, update_data: {patching_logs: $plogs}}' 2>/dev/null)
        if [ -n "$payload" ]; then
            curl -s --max-time 10 --location --request PUT \
                "${API_BASE_URL:-https://api-in.onelens.cloud}/v1/kubernetes/cluster-version" \
                --header 'Content-Type: application/json' \
                --data "$payload" >/dev/null 2>&1 || true
        fi
    fi
    rm -f "$_PATCH_LOG_FILE"
    exit $exit_code
}
trap _send_patching_logs EXIT

# Bootstrap credentials early so milestone reporting works from the start. They come from
# onelens-agent-secrets: deployer charts from 2.1.138 mount it read-only as files under
# ONELENS_SECRETS_DIR (CIS Kubernetes 5.4.1); older charts inject the keys as env vars.
# Env first, so both work. Values read from files stay unexported. CLUSTER_TOKEN,
# REGISTRATION_ID and API_BASE_URL may be overwritten later by helm get values.
# entrypoint.sh looks for the name ONELENS_SECRETS_DIR to know this script reads the files.
ONELENS_SECRETS_DIR="${ONELENS_SECRETS_DIR:-/var/run/secrets/onelens}"
_secret_file() { cat "$ONELENS_SECRETS_DIR/$1" 2>/dev/null || true; }
REGISTRATION_ID="${REGISTRATION_ID:-$(_secret_file REGISTRATION_ID)}"
CLUSTER_TOKEN="${CLUSTER_TOKEN:-$(_secret_file CLUSTER_TOKEN)}"
API_BASE_URL="${API_BASE_URL:-$(_secret_file API_BASE_URL)}"
GCP_API_KEY="${GCP_API_KEY:-$(_secret_file GCP_API_KEY)}"

# Milestone reporting: send partial patching_logs to the API mid-run.
# If the run OOMs or times out, we can see in the DB how far it got.
# Each call is a single curl (~100ms) — negligible on a 5+ min run.
_report_milestone() {
    if [ -z "$REGISTRATION_ID" ] || [ -z "$CLUSTER_TOKEN" ]; then return; fi
    local log_content
    log_content=$(cat "$_PATCH_LOG_FILE" 2>/dev/null || true)
    if [ ${#log_content} -gt 100000 ]; then
        log_content="[truncated]...${log_content: -99900}"
    fi
    local payload
    payload=$(jq -n \
        --arg reg_id "$REGISTRATION_ID" \
        --arg token "$CLUSTER_TOKEN" \
        --arg plogs "$log_content" \
        '{registration_id: $reg_id, cluster_token: $token, update_data: {patching_logs: $plogs}}' 2>/dev/null)
    if [ -n "$payload" ]; then
        curl -s --max-time 5 --location --request PUT \
            "${API_BASE_URL:-https://api-in.onelens.cloud}/v1/kubernetes/cluster-version" \
            --header 'Content-Type: application/json' \
            --data "$payload" >/dev/null 2>&1 || true
    fi
}

# Phase 1: Prerequisite Checks
echo "Checking prerequisites..."
_report_milestone  # M1: script-started — proves download + credentials work

HELM_VERSION="v3.13.2"
KUBECTL_VERSION="v1.28.2"

ARCH=$(uname -m)
if [[ "$ARCH" == "x86_64" ]]; then
    ARCH_TYPE="amd64"
elif [[ "$ARCH" == "aarch64" || "$ARCH" == "arm64" ]]; then
    ARCH_TYPE="arm64"
else
    echo "Unsupported architecture: $ARCH"
    exit 1
fi

# Phase 2: Install Helm and kubectl (quiet)
echo "Installing helm ${HELM_VERSION} and kubectl ${KUBECTL_VERSION} (${ARCH_TYPE})..."
if command -v helm &>/dev/null; then
    echo "Helm already installed, skipping download."
else
    curl -fsSL "https://get.helm.sh/helm-${HELM_VERSION}-linux-${ARCH_TYPE}.tar.gz" -o helm.tar.gz && \
        tar -xzf helm.tar.gz && \
        mv linux-${ARCH_TYPE}/helm /usr/local/bin/helm && \
        rm -rf linux-${ARCH_TYPE} helm.tar.gz
fi

if command -v kubectl &>/dev/null; then
    echo "kubectl already installed, skipping download."
else
    curl -fsSL "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/${ARCH_TYPE}/kubectl" -o kubectl && \
        chmod +x kubectl && \
        mv kubectl /usr/local/bin/kubectl
fi

if ! command -v helm &>/dev/null || ! command -v kubectl &>/dev/null; then
    echo "Error: helm or kubectl installation failed."
    exit 1
fi
echo "Tools ready: helm $(helm version --short 2>/dev/null), kubectl $(kubectl version --client -o json 2>/dev/null | jq -r '.clientVersion.gitVersion' 2>/dev/null || echo 'unknown')"
_report_milestone  # M2: tools-ready — helm/kubectl installed

# Immediately set 5-min schedule and raise activeDeadlineSeconds — ensures retries
# even if anything below fails, and gives helm --wait room (it is sized to end before the deadline).
# Without this, a daily-schedule cluster waits 24 hours on any failure, and an old
# deployer with low activeDeadlineSeconds kills the pod mid-helm-upgrade.
TARGET_SCHEDULE="*/5 * * * *"
TARGET_DEADLINE=900
CURRENT_SCHEDULE=$(kubectl get cronjob onelensupdater -n onelens-agent -o jsonpath='{.spec.schedule}' 2>/dev/null || true)
CURRENT_DEADLINE=$(kubectl get cronjob onelensupdater -n onelens-agent -o jsonpath='{.spec.activeDeadlineSeconds}' 2>/dev/null || true)

# This run's own Job: its start and activeDeadlineSeconds bound how long helm may wait
# (helm_wait_seconds). Patching the CronJob below doesn't change the Job already running,
# so without the Job itself, fall back to the CronJob's value read above.
_SELF_POD_JSON=$(kubectl get pod "${HOSTNAME:-}" -n onelens-agent -o json 2>/dev/null || true)
JOB_STARTED_AT=$(echo "$_SELF_POD_JSON" | jq -r '.status.startTime // empty' 2>/dev/null || true)
_SELF_JOB=$(echo "$_SELF_POD_JSON" | jq -r '.metadata.ownerReferences[]? | select(.kind == "Job") | .name' 2>/dev/null | head -1 || true)
JOB_DEADLINE="$CURRENT_DEADLINE"
if [ -n "$_SELF_JOB" ] && _self_job_json=$(kubectl get job "$_SELF_JOB" -n onelens-agent -o json 2>/dev/null); then
    JOB_DEADLINE=$(echo "$_self_job_json" | jq -r '.spec.activeDeadlineSeconds // empty' 2>/dev/null || true)
fi

# Seconds since this run's pod started (script time if the pod couldn't be read).
# seconds_since comes from the embedded sizing library, so call this only after it.
_job_elapsed() {
    local s
    s=$(seconds_since "$JOB_STARTED_AT")
    if [[ "$s" =~ ^[0-9]+$ ]]; then echo "$s"; else echo "$SECONDS"; fi
}

PATCH_JSON=""
if [ -n "$CURRENT_SCHEDULE" ] && [ "$CURRENT_SCHEDULE" != "$TARGET_SCHEDULE" ]; then
    PATCH_JSON="{\"spec\":{\"schedule\":\"$TARGET_SCHEDULE\""
    echo "Updating CronJob schedule from '$CURRENT_SCHEDULE' to every 5 min..."
fi
if [ -n "$CURRENT_DEADLINE" ] && [ "$CURRENT_DEADLINE" -lt "$TARGET_DEADLINE" ] 2>/dev/null; then
    if [ -n "$PATCH_JSON" ]; then
        PATCH_JSON="${PATCH_JSON},\"jobTemplate\":{\"spec\":{\"activeDeadlineSeconds\":$TARGET_DEADLINE}}"
    else
        PATCH_JSON="{\"spec\":{\"jobTemplate\":{\"spec\":{\"activeDeadlineSeconds\":$TARGET_DEADLINE}}"
    fi
    echo "Raising activeDeadlineSeconds from $CURRENT_DEADLINE to $TARGET_DEADLINE..."
fi
if [ -n "$PATCH_JSON" ]; then
    PATCH_JSON="${PATCH_JSON}}}"
    kubectl patch cronjob onelensupdater -n onelens-agent -p "$PATCH_JSON" --field-manager='Helm' 2>/dev/null && \
        echo "CronJob patched successfully" || \
        echo "WARNING: Failed to patch CronJob (RBAC?)"
fi

# Ensure CronJob Job TTL is long enough for OOM detection on the next run.
# Old deployer charts set ttlSecondsAfterFinished=120 (2 min), which deletes the
# failed pod before the next run can check its termination reason.
# Raise to 86400 (24h). The history limits (successfulJobsHistoryLimit=1,
# failedJobsHistoryLimit=1) still do the real cleanup — only 2 pods at any time.
CURRENT_TTL=$(kubectl get cronjob onelensupdater -n onelens-agent \
    -o jsonpath='{.spec.jobTemplate.spec.ttlSecondsAfterFinished}' 2>/dev/null || true)
if [ -n "$CURRENT_TTL" ] && [ "$CURRENT_TTL" -lt 86400 ] 2>/dev/null; then
    kubectl patch cronjob onelensupdater -n onelens-agent --type='merge' --field-manager='Helm' -p='{
      "spec":{"jobTemplate":{"spec":{"ttlSecondsAfterFinished":86400}}}
    }' 2>/dev/null && echo "CronJob Job TTL raised to 24h (was ${CURRENT_TTL}s)" || true
fi

# Karpenter: don't consolidate or drift the node an updater run is on. A run killed during
# helm upgrade leaves the release pending until a later run sorts it out. Deployer charts
# from 2.1.133 set this; older ones don't, so add it here (it applies from the next run).
CURRENT_DND=$(kubectl get cronjob onelensupdater -n onelens-agent \
    -o jsonpath='{.spec.jobTemplate.spec.template.metadata.annotations.karpenter\.sh/do-not-disrupt}' 2>/dev/null || true)
if [ "$CURRENT_DND" != "true" ]; then
    kubectl patch cronjob onelensupdater -n onelens-agent --type='merge' --field-manager='Helm' \
        -p='{"spec":{"jobTemplate":{"spec":{"template":{"metadata":{"annotations":{"karpenter.sh/do-not-disrupt":"true"}}}}}}}' \
        >/dev/null 2>&1 && echo "CronJob onelensupdater: added karpenter.sh/do-not-disrupt to its pods" || true
fi

# Check if the previous updater run was OOMKilled.
# The cgroup memory limit (256Mi) counts RSS + kernel page cache. On large clusters,
# helm/kubectl binaries (~50MB each) plus accumulated page cache exceed 256Mi during
# helm upgrade. If OOM detected, bump CronJob memory to 512Mi (takes effect next run).
_UPDATER_OOM=false
LAST_UPDATER_POD=$(kubectl get pods -n onelens-agent --no-headers 2>/dev/null \
    | grep 'onelensupdater' | grep -vE 'Running|ContainerCreating' \
    | tail -1 | awk '{print $1}')
if [ -n "$LAST_UPDATER_POD" ]; then
    # Read by container name — sidecar injectors (Dynatrace, Istio) may insert
    # containers at index 0, which would give us the sidecar's terminated reason
    # instead of onelensupdater's. OOMKilled then never detected → no mem bump.
    LAST_TERM_REASON=$(kubectl get pod "$LAST_UPDATER_POD" -n onelens-agent \
        -o jsonpath='{.status.containerStatuses[?(@.name=="onelensupdater")].state.terminated.reason}' 2>/dev/null || true)
    if [ "$LAST_TERM_REASON" = "OOMKilled" ]; then
        _UPDATER_OOM=true
        echo "Previous updater pod $LAST_UPDATER_POD was OOMKilled."
    fi
fi

# Set CronJob resources: 200m CPU. Memory depends on OOM state.
# Note: _cpu_to_millicores is not available yet (library embedded below), so parse manually.
# Read by container name (not containers[0]) — sidecar injectors (Dynatrace, Istio)
# may insert containers at index 0, which would give us the sidecar's resources
# instead of onelensupdater's, causing wrong patch decisions.
TARGET_CPU_MILLICORES=200
CURRENT_CPU=$(kubectl get cronjob onelensupdater -n onelens-agent -o jsonpath='{.spec.jobTemplate.spec.template.spec.containers[?(@.name=="onelensupdater")].resources.requests.cpu}' 2>/dev/null || true)
CURRENT_MEM=$(kubectl get cronjob onelensupdater -n onelens-agent -o jsonpath='{.spec.jobTemplate.spec.template.spec.containers[?(@.name=="onelensupdater")].resources.requests.memory}' 2>/dev/null || true)

# Parse current memory to Mi for comparison
CURRENT_MEM_MI=""
if [ -n "$CURRENT_MEM" ]; then
    if echo "$CURRENT_MEM" | grep -q 'Gi$'; then
        CURRENT_MEM_MI=$(echo "$CURRENT_MEM" | sed 's/Gi$//' | awk '{printf "%.0f", $1 * 1024}')
    else
        CURRENT_MEM_MI=$(echo "$CURRENT_MEM" | sed 's/Mi$//')
    fi
fi

# Never downsize updater CronJob resources — customer may have set higher values manually.
# Only bump upward: to 512Mi on OOM, or keep current if already higher.
if [ "$_UPDATER_OOM" = "true" ]; then
    if [ -n "$CURRENT_MEM_MI" ] && [ "$CURRENT_MEM_MI" -ge 512 ] 2>/dev/null; then
        TARGET_MEMORY_MI=$CURRENT_MEM_MI
        echo "Updater OOMKilled but already at ${CURRENT_MEM}. Keeping current value."
    else
        TARGET_MEMORY_MI=512
        echo "Bumping CronJob memory to 512Mi (OOM recovery). Takes effect next run."
    fi
else
    TARGET_MEMORY_MI=${CURRENT_MEM_MI:-256}
fi

# Parse current CPU for comparison
CURRENT_CPU_MILLICORES=0
if [ -n "$CURRENT_CPU" ]; then
    if echo "$CURRENT_CPU" | grep -q 'm$'; then
        CURRENT_CPU_MILLICORES=$(echo "$CURRENT_CPU" | sed 's/m$//')
    else
        CURRENT_CPU_MILLICORES=$(echo "$CURRENT_CPU" | awk '{printf "%.0f", $1 * 1000}')
    fi
fi

# Only patch upward — never downsize CPU or memory
NEED_CPU_PATCH=false
NEED_MEM_PATCH=false

if [ "$CURRENT_CPU_MILLICORES" -lt "$TARGET_CPU_MILLICORES" ] 2>/dev/null; then
    NEED_CPU_PATCH=true
fi

if [ -n "$CURRENT_MEM_MI" ] && [ "$CURRENT_MEM_MI" -lt "$TARGET_MEMORY_MI" ] 2>/dev/null; then
    NEED_MEM_PATCH=true
fi

if [ "$NEED_CPU_PATCH" = "true" ] || [ "$NEED_MEM_PATCH" = "true" ]; then
    # Read image by container name — NOT by array index. Sidecar injectors
    # (Dynatrace, Istio, etc.) may insert containers at index zero, which would
    # return the sidecar's image instead of onelensupdater's. The strategic-merge
    # patch uses name=onelensupdater as merge key so it correctly finds the
    # onelensupdater container, but writing the wrong image field would corrupt
    # the CronJob (the v2.1.65 regression — fixed here in v2.1.66).
    UPDATER_IMAGE=$(kubectl get cronjob onelensupdater -n onelens-agent \
        -o jsonpath='{.spec.jobTemplate.spec.template.spec.containers[?(@.name=="onelensupdater")].image}' 2>/dev/null || true)
    if [ -z "$UPDATER_IMAGE" ]; then
        echo "WARNING: Skipping CronJob resource patch — onelensupdater container image not found"
    elif ! echo "$UPDATER_IMAGE" | grep -q 'onelens-deployer'; then
        # Sanity guard: image must look like a deployer image. If not, the CronJob
        # was likely corrupted by the v2.1.65 bug. Refuse to patch — otherwise we
        # would re-apply the corrupted image and lock it in. Manual recovery required.
        echo "ERROR: Refusing to patch — onelensupdater image '$UPDATER_IMAGE' does not look like an onelens-deployer image."
        echo "       Previous state: CURRENT_CPU=${CURRENT_CPU:-unset}, CURRENT_MEM=${CURRENT_MEM:-unset}"
        echo "       CronJob may have been corrupted by a prior bad patch (v2.1.65 sidecar-injection bug)."
        echo "       Manual recovery required — contact support to reset the CronJob image."
    else
        echo "Updating CronJob resources (cpu=${CURRENT_CPU:-?}→${TARGET_CPU_MILLICORES}m, mem=${CURRENT_MEM:-?}→${TARGET_MEMORY_MI}Mi)..."
        # MUST use --type='strategic' (not 'merge') for container-array patches.
        # JSON Merge Patch (--type=merge) treats arrays as opaque and REPLACES the
        # entire containers list, stripping env, command, args, volumeMounts — any
        # field not in the patch. Strategic Merge Patch merges by container name.
        kubectl patch cronjob onelensupdater -n onelens-agent --type='strategic' --field-manager='Helm' -p="{
          \"spec\":{\"jobTemplate\":{\"spec\":{\"template\":{\"spec\":{\"containers\":[{
            \"name\":\"onelensupdater\",
            \"image\":\"$UPDATER_IMAGE\",
            \"resources\":{
              \"requests\":{\"cpu\":\"${TARGET_CPU_MILLICORES}m\",\"memory\":\"${TARGET_MEMORY_MI}Mi\"},
              \"limits\":{\"cpu\":\"${TARGET_CPU_MILLICORES}m\",\"memory\":\"${TARGET_MEMORY_MI}Mi\"}
            }
          }]}}}}}
        }" 2>&1 && \
            echo "CronJob resources updated successfully" || \
            echo "WARNING: Failed to update CronJob resources"
    fi
else
    echo "CronJob resources already at target (${CURRENT_CPU}, ${CURRENT_MEM})"
fi

# Ensure deployer CronJob has backoffLimit=0 (no internal retries).
# The 5-min CronJob schedule is the retry mechanism. Internal retries just burn time
# in exponential backoff (10s, 20s, 40s...) while concurrencyPolicy: Forbid blocks new runs.
# Old deployer charts (<=2.1.21) didn't set this, so Kubernetes defaults to 6.
# Only patch backoffLimit if it's explicitly set to a non-zero value in the spec.
# If empty (not in spec), Kubernetes defaults to 6 — but patching it would steal
# field ownership from helm, causing conflicts on next helm upgrade.
# The chart (>=2.1.22) already sets backoffLimit=0. For old charts, the first
# helm upgrade will set it. Don't kubectl-patch unless it's explicitly wrong.
CURRENT_BACKOFF=$(kubectl get cronjob onelensupdater -n onelens-agent \
    -o jsonpath='{.spec.jobTemplate.spec.backoffLimit}' 2>/dev/null || true)
if [ -n "$CURRENT_BACKOFF" ] && [ "$CURRENT_BACKOFF" != "0" ] 2>/dev/null; then
    echo "Updating CronJob backoffLimit from $CURRENT_BACKOFF to 0..."
    kubectl patch cronjob onelensupdater -n onelens-agent --type='merge' --field-manager='Helm' -p='
      {"spec":{"jobTemplate":{"spec":{"backoffLimit":0}}}}
    ' 2>/dev/null && \
        echo "CronJob backoffLimit patched successfully" || \
        echo "WARNING: Failed to patch CronJob backoffLimit"
fi

# Detect deployer chart version — used for dormant cluster warning and final API report.
# Old deployers (<=2.1.18) set patching_enabled=false after patching.sh exits, causing
# the cluster to go dormant. We can't prevent this from patching.sh (the old entrypoint
# runs AFTER this script and overwrites the flag). Log a warning so it appears in logs.
DEPLOYER_VERSION=""
DEPLOYER_CHART_RAW=$(helm list -n onelens-agent -f '^onelensdeployer$' -o json 2>/dev/null \
    | jq -r '.[0].chart // empty' 2>/dev/null || true)
if [ -n "$DEPLOYER_CHART_RAW" ]; then
    DEPLOYER_VERSION=$(echo "$DEPLOYER_CHART_RAW" | sed 's/onelensdeployer-//')
    DEPLOYER_MAJOR=$(echo "$DEPLOYER_VERSION" | cut -d. -f1)
    DEPLOYER_MINOR=$(echo "$DEPLOYER_VERSION" | cut -d. -f2)
    DEPLOYER_PATCH=$(echo "$DEPLOYER_VERSION" | cut -d. -f3)
    # Proper semver <=2.1.18 check: major < 2, or (major == 2 and minor < 1), or (2.1.x and patch <= 18)
    _deployer_is_old=false
    if [ "$DEPLOYER_MAJOR" -lt 2 ] 2>/dev/null; then _deployer_is_old=true
    elif [ "$DEPLOYER_MAJOR" -eq 2 ] 2>/dev/null && [ "$DEPLOYER_MINOR" -lt 1 ] 2>/dev/null; then _deployer_is_old=true
    elif [ "$DEPLOYER_MAJOR" -eq 2 ] 2>/dev/null && [ "$DEPLOYER_MINOR" -eq 1 ] 2>/dev/null && [ "$DEPLOYER_PATCH" -le 18 ] 2>/dev/null; then _deployer_is_old=true
    fi
    if [ "$_deployer_is_old" = "true" ]; then
        echo "WARNING: Deployer chart $DEPLOYER_VERSION (<=2.1.18) will set patching_enabled=false after this script exits."
        echo "This cluster will go dormant until the deployer chart is manually upgraded by a cluster admin."
    fi
fi

# Phase 4: Cluster Pod Count and Resource Allocation

# BEGIN_EMBED lib/resource-sizing.sh
# --- Embedded from lib/resource-sizing.sh ---
# lib/resource-sizing.sh — Shared resource sizing functions
# Sourced by install.sh. Embedded into patching.sh at build time.
# Do NOT add kubectl/helm calls here — this must be testable without a cluster.

###############################################################################
# Pure math functions
###############################################################################

# apply_memory_multiplier "$mem_str" "$multiplier"
# Multiply a memory string (e.g. "384Mi") by a float multiplier, rounded to clean multiples.
# Values <100Mi round up to nearest 10. Values >=100Mi round up to nearest 100.
# Avoids odd values (768Mi, 1536Mi) that can cause Kubernetes scheduling issues.
# Example: "384Mi" x 1.5 → "600Mi", "64Mi" x 1.25 → "80Mi"
apply_memory_multiplier() {
    local mem_str="$1"
    local multiplier="$2"
    local mem_val="${mem_str%Mi}"
    local result=$(echo "$mem_val $multiplier" | awk '{
        raw = int($1 * $2 + 0.99)
        if (raw < 100) { result = int((raw + 9) / 10) * 10 }
        else           { result = int((raw + 99) / 100) * 100 }
        printf "%d", result
    }')
    echo "${result}Mi"
}

# _cpu_to_millicores "$value"
# Convert a CPU string to integer millicores.
# "100m"→100, "1"→1000, "1.5"→1500, ""→0
_cpu_to_millicores() {
  local v="$1"
  if [[ -z "$v" ]]; then echo "0"; return; fi
  if [[ "$v" =~ ^([0-9]+)m$ ]]; then
    echo "${BASH_REMATCH[1]}"
  elif [[ "$v" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
    echo "$(awk "BEGIN { printf \"%.0f\", $v * 1000 }")"
  else
    echo "0"
  fi
}

# _memory_to_mi "$value"
# Convert a memory string to integer MiB.
# "128Mi"→128, "1Gi"→1024, "512Ki"→0 (integer division)
_memory_to_mi() {
  local v="$1"
  if [[ -z "$v" ]]; then echo "0"; return; fi
  if [[ "$v" =~ ^([0-9]+)Mi$ ]]; then
    echo "${BASH_REMATCH[1]}"
  elif [[ "$v" =~ ^([0-9]+)Gi$ ]]; then
    echo "$(( ${BASH_REMATCH[1]} * 1024 ))"
  elif [[ "$v" =~ ^([0-9]+)Ki$ ]]; then
    echo "$(( ${BASH_REMATCH[1]} / 1024 ))"
  else
    echo "0"
  fi
}

# _max_cpu "$a" "$b"
# Return the larger of two CPU strings (preserving original format).
_max_cpu() {
  local a="$1" b="$2"
  if [[ -z "$a" && -z "$b" ]]; then echo ""; return; fi
  if [[ -z "$a" ]]; then echo "$b"; return; fi
  if [[ -z "$b" ]]; then echo "$a"; return; fi
  local ma=$(_cpu_to_millicores "$a") mb=$(_cpu_to_millicores "$b")
  if [[ "$ma" -ge "$mb" ]]; then echo "$a"; else echo "$b"; fi
}

# _storage_to_mi "$quantity" — a Kubernetes storage quantity (1Gi, 500M, 1.5Gi, 2T, 512Ki,
# 1073741824) in Mi, rounded down; empty when it can't be read
_storage_to_mi() {
  echo "$1" | awk '
    match($0, /^[0-9]+(\.[0-9]+)?/) {
      n = substr($0, 1, RLENGTH); u = substr($0, RLENGTH + 1)
      f["Ki"] = 1024; f["Mi"] = 1048576; f["Gi"] = 1073741824; f["Ti"] = 1099511627776; f["Pi"] = 1125899906842624
      f["k"] = 1e3; f["M"] = 1e6; f["G"] = 1e9; f["T"] = 1e12; f["P"] = 1e15; f[""] = 1
      if (u in f) printf "%d\n", n * f[u] / 1048576
    }'
}

# agent_ephemeral_storage "$limitranges_json" — the agent container's ephemeral-storage request
# and limit (Mi) within the namespace's LimitRanges (kubectl get limitrange -o json):
# "<request> <limit> [note]". An explicit limit replaces the default a LimitRange (or an
# admission policy) would inject; a LimitRange max still caps it, a min raises the request,
# and maxLimitRequestRatio raises the request to fit.
agent_ephemeral_storage() {
  local json="${1:-}" req="$_AGENT_EPHEMERAL_REQUEST_MI" lim="$_AGENT_EPHEMERAL_LIMIT_MI" note="" q v
  local sel='.items[]?.spec.limits[]? | select(.type == "Container" or .type == "Pod")'
  for q in $(echo "$json" | jq -r "$sel | .max[\"ephemeral-storage\"] // empty" 2>/dev/null); do
    v=$(_storage_to_mi "$q")
    if [ -n "$v" ] && [ "$v" -gt 0 ] && [ "$v" -lt "$lim" ]; then lim="$v"; note="limit capped by a LimitRange max of $q"; fi
  done
  [ "$req" -gt "$lim" ] && req="$lim"
  for q in $(echo "$json" | jq -r "$sel | .min[\"ephemeral-storage\"] // empty" 2>/dev/null); do
    v=$(_storage_to_mi "$q")
    if [ -n "$v" ] && [ "$v" -gt "$req" ]; then req="$v"; fi
  done
  [ "$req" -gt "$lim" ] && req="$lim"
  for q in $(echo "$json" | jq -r "$sel | .maxLimitRequestRatio[\"ephemeral-storage\"] // empty" 2>/dev/null); do
    v=$(awk -v l="$lim" -v r="$q" 'BEGIN { if (r + 0 > 0) { x = l / r; y = int(x); if (y < x) y++; print y } }')
    if [ -n "$v" ] && [ "$v" -gt "$req" ]; then req="$v"; fi
  done
  echo "$req $lim${note:+ $note}"
}

# agent_scratch_storage_class "$storageclasses_json" "$provisioner" ["$skip"] — the StorageClass
# for the agent's per-run scratch PVC (kubectl get storageclass -o json): onelens-sc if it
# exists, else the cluster's default class, else a class with the given provisioner (the one
# the release's own volume uses), else one with a known cloud block-disk provisioner;
# WaitForFirstConsumer classes first, then by name. Never a Retain class (every hourly run
# would leave its volume behind), a static one (no-provisioner), or $skip (a class that failed
# to provision). Empty when no class fits. onelens-sc is missing on most EBS clusters: their
# releases run with storageClass.enabled=false, so Helm deleted it.
agent_scratch_storage_class() {
  echo "${1:-}" | jq -r --arg pref "${2:-}" --arg skip "${3:-}" '
    def csi: {"kubernetes.io/aws-ebs": "ebs.csi.aws.com", "kubernetes.io/gce-pd": "pd.csi.storage.gke.io",
              "kubernetes.io/azure-disk": "disk.csi.azure.com"}[.] // .;
    def ranked: sort_by([(.wffc | not), .name]);
    ($pref | csi) as $p
    | [.items[]?
       | select(.metadata.name != $skip and (.reclaimPolicy // "Delete") == "Delete" and (.provisioner // "") != ""
                and .provisioner != "kubernetes.io/no-provisioner")
       | (.metadata.annotations // {}) as $a
       | {name: .metadata.name, prov: (.provisioner | csi), wffc: (.volumeBindingMode == "WaitForFirstConsumer"),
          default: (($a["storageclass.kubernetes.io/is-default-class"] // $a["storageclass.beta.kubernetes.io/is-default-class"] // "") == "true")}] as $c
    | ([$c[] | select(.name == "onelens-sc")]
       + ([$c[] | select(.default)] | ranked)
       + ([$c[] | select($p != "" and .prov == $p)] | ranked)
       + ([$c[] | select(.prov as $x | ["ebs.csi.aws.com", "pd.csi.storage.gke.io", "disk.csi.azure.com"] | map(. == $x) | any)] | ranked))
    | .[0].name // empty' 2>/dev/null || true
}

# _max_memory "$a" "$b"
# Return the larger of two memory strings (preserving original format).
_max_memory() {
  local a="$1" b="$2"
  if [[ -z "$a" && -z "$b" ]]; then echo ""; return; fi
  if [[ -z "$a" ]]; then echo "$b"; return; fi
  if [[ -z "$b" ]]; then echo "$a"; return; fi
  local ma=$(_memory_to_mi "$a") mb=$(_memory_to_mi "$b")
  if [[ "$ma" -ge "$mb" ]]; then echo "$a"; else echo "$b"; fi
}

###############################################################################
# Usage-based sizing — pure math (no I/O)
###############################################################################

# Floor/cap constants for usage-based sizing.
# Floor: tier-tiny minimums. Cap: hard maximums for mega clusters.
# These prevent usage-based from going absurdly low (zero usage) or high (runaway OOM doubling).
_USAGE_FLOOR_PROM_MEM=150   # tiny tier Prometheus memory (Mi)
_USAGE_FLOOR_VM_MEM=512     # VictoriaMetrics minimum (Mi) — OOM-loops at the 150Mi tiny tier once it holds data; matches the chart's default VM request
_USAGE_FLOOR_KSM_MEM=64     # tiny tier KSM memory (Mi)
_USAGE_FLOOR_OPENCOST_MEM=192 # tiny tier OpenCost memory (Mi)
_USAGE_FLOOR_AGENT_MEM=384  # tiny tier Agent memory (Mi)
_USAGE_FLOOR_CPU=50          # tiny tier minimum CPU (millicores)
_USAGE_FLOOR_OPENCOST_CPU=100 # OpenCost needs ≥100m for startup burst (readiness probe)
_USAGE_CAP_PROM_MEM=12288   # max Prometheus/VictoriaMetrics memory for mega clusters (Mi); raised 8192→12288 — clusters of ~4,000 pods peaked at the 8192 cap and OOM-looped
_USAGE_CAP_KSM_MEM=4800     # max KSM memory for mega clusters (Mi)
_USAGE_CAP_OPENCOST_MEM=4800 # max OpenCost memory for mega clusters (Mi)
_USAGE_CAP_AGENT_MEM=8192   # max agent memory (raised 4096→8192 in v2.1.66; agent mem scales with metric cardinality/cost data volume, not just pod count — 5 customer clusters hit the 4GB cap)
_USAGE_CAP_CPU=1200          # 2x very-large maximum CPU (millicores)
_AGENT_EPHEMERAL_REQUEST_MI=1024 # agent container's local disk request (Mi): what a run writes before upload
_AGENT_EPHEMERAL_LIMIT_MI=8192   # ...and limit; busy clusters' runs write up to ~2.4Gi, and a 1Gi limit a cluster injected evicted every run once its data passed 1Gi
_NODE_FIT_PERCENT=85         # a memory raise stops at this share of the largest node's allocatable memory; the rest is left for DaemonSets
_SIZING_MIN_COVERAGE_PERCENT=67 # nothing is lowered until usage data covers this share of the evaluation window; after a days-long Prometheus outage a 72h window held ~10 minutes, and the full evaluation cut KSM, OpenCost and the agent to fit them
_HELM_WAIT_MAX=600           # longest helm --wait (s), as before
_HELM_WAIT_MIN=60            # with less wait time than this left in the Job, the upgrade is skipped and the next run retries
_HELM_RESERVE_SECONDS=180    # Job time kept after helm returns: pod health polling, stabilization, reporting the result

# apply_vm_memory_floor
# PROMETHEUS_MEMORY_{REQUEST,LIMIT} size the metrics backend, including VictoriaMetrics.
# When METRICS_BACKEND=victoriametrics, raise them to _USAGE_FLOOR_VM_MEM. No-op otherwise.
apply_vm_memory_floor() {
    [ "${METRICS_BACKEND:-prometheus}" = "victoriametrics" ] || return 0
    PROMETHEUS_MEMORY_REQUEST=$(_max_memory "$PROMETHEUS_MEMORY_REQUEST" "${_USAGE_FLOOR_VM_MEM}Mi")
    PROMETHEUS_MEMORY_LIMIT=$(_max_memory "$PROMETHEUS_MEMORY_LIMIT" "${_USAGE_FLOOR_VM_MEM}Mi")
}

# apply_cpu_multiplier "$cpu_str" "$multiplier"
# Multiply a CPU string by a float multiplier, rounded up to nearest 50m (cgroup-safe).
# Examples: "100m" x 1.25 → "150m", "200m" x 1.5 → "300m"
apply_cpu_multiplier() {
    local cpu_str="$1" multiplier="$2"
    local mc=$(_cpu_to_millicores "$cpu_str")
    local result=$(echo "$mc $multiplier" | awk '{
        raw = int($1 * $2 + 0.99)
        result = int((raw + 49) / 50) * 50
        printf "%d", result
    }')
    echo "${result}m"
}

# _clamp_resource "$value" "$floor" "$cap"
# Clamp an integer between floor and cap. Returns clamped integer.
_clamp_resource() {
    local val="$1" floor="$2" cap="$3"
    if [ "$val" -lt "$floor" ] 2>/dev/null; then echo "$floor"; return; fi
    if [ "$val" -gt "$cap" ] 2>/dev/null; then echo "$cap"; return; fi
    echo "$val"
}

# calculate_usage_memory "$max_72h_bytes" "$buffer" "$floor" "$cap" ["$current_mem_str"]
# Convert max bytes from Prometheus to Mi with buffer, clamped to floor/cap.
# With $current_mem_str: when usage needs more than the cap, the cap stops a raise but never
# cuts memory already above it (set by hand or by an older cap). The result is then the
# smaller of current and need, which is never below the cap.
# Returns Mi string (e.g. "258Mi"). Returns empty if input is empty/zero.
calculate_usage_memory() {
    local bytes="$1" buffer="$2" floor="$3" cap="$4" current="${5:-}"
    if [ -z "$bytes" ] || [ "$bytes" = "0" ]; then echo ""; return; fi
    local mi=$(echo "$bytes $buffer" | awk '{
        raw = int($1 / 1048576 * $2 + 0.99)
        if (raw < 100) { result = int((raw + 9) / 10) * 10 }
        else           { result = int((raw + 99) / 100) * 100 }
        printf "%d", result
    }')
    local need="$mi"
    mi=$(_clamp_resource "$mi" "$floor" "$cap")
    if [ -n "$current" ] && [ "$need" -gt "$cap" ] 2>/dev/null; then
        local c=$(_memory_to_mi "$current")
        if [ "$c" -gt "$cap" ] 2>/dev/null; then
            mi=$(( c < need ? c : need ))
        fi
    fi
    echo "${mi}Mi"
}

# node_fit_memory_mi "$nodes"
# Most memory (Mi) a pod can be raised to and still fit on a node: _NODE_FIT_PERCENT of the
# largest allocatable memory among nodes that aren't cordoned. $nodes is the output of
# `kubectl get nodes -o custom-columns=MEM:.status.allocatable.memory,UNSCHED:.spec.unschedulable --no-headers`.
# Returns integer Mi, or empty when no node reports allocatable memory.
node_fit_memory_mi() {
    local nodes="$1"
    if [ -z "$nodes" ]; then echo ""; return; fi
    echo "$nodes" | awk -v pct="$_NODE_FIT_PERCENT" '
        $2 == "true" { next }
        {
            n = $1 + 0; s = $1; sub(/^[0-9]+/, "", s)
            if      (s == "Ki") mi = n / 1024
            else if (s == "Mi") mi = n
            else if (s == "Gi") mi = n * 1024
            else if (s == "Ti") mi = n * 1048576
            else if (s == "")   mi = n / 1048576
            else if (s == "k")  mi = n * 1000 / 1048576
            else if (s == "M")  mi = n * 1000000 / 1048576
            else if (s == "G")  mi = n * 1000000000 / 1048576
            else next
            if (mi > max) max = mi
        }
        END { if (max > 0) printf "%d", max * pct / 100 }'
}

# is_window_thin "$steps" "$window_hours"
# True (0) when usage data covers less than _SIZING_MIN_COVERAGE_PERCENT of the evaluation
# window. $steps is the number of 5-minute steps in the window that have data. Empty or
# non-numeric $steps (query failed) counts as thin: lowering limits needs proof of usage.
is_window_thin() {
    local steps="$1" hours="$2"
    [[ "$steps" =~ ^[0-9]+$ ]] || return 0
    [[ "$hours" =~ ^[0-9]+$ ]] && [ "$hours" -gt 0 ] || return 0
    [ $(( steps * 100 )) -lt $(( hours * 12 * _SIZING_MIN_COVERAGE_PERCENT )) ]
}

# helm_wait_seconds "$deadline" "$elapsed"
# Seconds a helm --wait may take so this run still ends before the Job's activeDeadlineSeconds,
# keeping _HELM_RESERVE_SECONDS for what runs after helm. At most _HELM_WAIT_MAX; exactly
# that when the deadline is unknown. Prints nothing when less than _HELM_WAIT_MIN is left.
# A Job killed mid-wait leaves the release pending-upgrade, and the next run rolls it back;
# a wait that times out leaves it failed, and the next run upgrades it again.
helm_wait_seconds() {
    local deadline="$1" elapsed="$2"
    [[ "$deadline" =~ ^[0-9]+$ ]] || { echo "$_HELM_WAIT_MAX"; return 0; }
    [[ "$elapsed" =~ ^[0-9]+$ ]] || elapsed=0
    local left=$(( deadline - elapsed - _HELM_RESERVE_SECONDS ))
    [ "$left" -gt "$_HELM_WAIT_MAX" ] && left=$_HELM_WAIT_MAX
    [ "$left" -ge "$_HELM_WAIT_MIN" ] || return 0
    echo "$left"
}

# fit_cap_to_node "$cap_mi" "$node_fit_mi"
# A component's memory cap (Mi), lowered to the node fit so a raise never asks for more
# memory than the largest node holds. Empty or zero node fit (nodes unreadable) → cap unchanged.
# Memory already above the result is kept: the OOM bumps and calculate_usage_memory never cut it.
fit_cap_to_node() {
    local cap="$1" fit="$2"
    if [ -n "$fit" ] && [ "$fit" -gt 0 ] 2>/dev/null && [ "$fit" -lt "$cap" ] 2>/dev/null; then echo "$fit"; else echo "$cap"; fi
}

# calculate_usage_cpu "$max_72h_cores" "$buffer" "$floor" "$cap"
# Convert max cores from Prometheus to millicores with buffer, clamped.
# Rounded up to nearest 50m (cgroup-safe).
# Returns millicores string (e.g. "150m"). Returns empty if input is empty/zero.
calculate_usage_cpu() {
    local cores="$1" buffer="$2" floor="$3" cap="$4"
    if [ -z "$cores" ] || [ "$cores" = "0" ]; then echo ""; return; fi
    local mc=$(echo "$cores $buffer" | awk '{
        raw = int($1 * 1000 * $2 + 0.99)
        result = int((raw + 49) / 50) * 50
        printf "%d", result
    }')
    mc=$(_clamp_resource "$mc" "$floor" "$cap")
    echo "${mc}m"
}

# should_upsize "$proposed_str" "$current_str" "$unit"
# Returns 0 (true) if proposed > current. Unit is "memory" or "cpu".
# Used by 5-min checks to enforce upsize-only.
should_upsize() {
    local proposed="$1" current="$2" unit="$3"
    if [ -z "$proposed" ] || [ -z "$current" ]; then return 1; fi
    if [ "$unit" = "memory" ]; then
        local p=$(_memory_to_mi "$proposed") c=$(_memory_to_mi "$current")
    else
        local p=$(_cpu_to_millicores "$proposed") c=$(_cpu_to_millicores "$current")
    fi
    [ "$p" -gt "$c" ]
}

# is_safe_downsize "$proposed_str" "$current_str"
# Returns 0 (true) if proposed >= 50% of current. Safety guard against catastrophic downsize.
# A legitimate right-sizing should never halve memory in one step.
is_safe_downsize() {
    local proposed="$1" current="$2"
    if [ -z "$proposed" ] || [ -z "$current" ]; then return 1; fi
    local p=$(_memory_to_mi "$proposed") c=$(_memory_to_mi "$current")
    local half=$(( c / 2 ))
    [ "$p" -ge "$half" ]
}

# calculate_oom_response_memory "$current_mem_str" "$cap" ["$multiplier_num" "$multiplier_den"]
# Bump current memory by multiplier (default 2x), capped at $cap Mi, rounded to clean multiples.
# Multiplier is expressed as numerator/denominator for integer math (e.g., 3 2 = 1.5x).
# Returns Mi string.
calculate_oom_response_memory() {
    local current="$1" cap="$2"
    local mul_num="${3:-2}" mul_den="${4:-1}"
    local c=$(_memory_to_mi "$current")
    local bumped=$(( c * mul_num / mul_den ))
    # Round to clean multiples: <100 → nearest 10, >=100 → nearest 100
    if [ "$bumped" -lt 100 ]; then
        bumped=$(( (bumped + 9) / 10 * 10 ))
    else
        bumped=$(( (bumped + 99) / 100 * 100 ))
    fi
    bumped=$(_clamp_resource "$bumped" "$c" "$cap")
    # Already above the cap (set by hand or by an older cap): a bump must never lower it
    [ "$bumped" -ge "$c" ] 2>/dev/null || bumped="$c"
    echo "${bumped}Mi"
}

# calculate_wal_oom_memory "$current_mem_str" "$cap"
# Bump current memory by 1.5x (for WAL replay OOM recovery), capped at $cap Mi.
# Returns Mi string. Uses a gentler multiplier than the 2x OOM response.
calculate_wal_oom_memory() {
    local current="$1" cap="$2"
    local c=$(_memory_to_mi "$current")
    local bumped=$(( c * 3 / 2 ))
    bumped=$(_clamp_resource "$bumped" "$c" "$cap")
    # Already above the cap (set by hand or by an older cap): a bump must never lower it
    [ "$bumped" -ge "$c" ] 2>/dev/null || bumped="$c"
    echo "${bumped}Mi"
}

###############################################################################
# Usage-based sizing — ConfigMap state parsing (Phase 2)
###############################################################################

# seconds_since "$iso_timestamp"
# Returns seconds since the given ISO 8601 timestamp. Portable (GNU + BSD).
# Returns empty if timestamp is empty or invalid.
seconds_since() {
    local ts="$1"
    if [ -z "$ts" ]; then echo ""; return; fi
    local epoch_then epoch_now
    # Try GNU date (-d), then BSD date (-juf for UTC), then awk mktime
    epoch_then=$(date -d "$ts" +%s 2>/dev/null) || \
        epoch_then=$(date -juf "%Y-%m-%dT%H:%M:%SZ" "$ts" +%s 2>/dev/null) || \
        epoch_then=$(echo "$ts" | awk -F'[-T:Z]' 'BEGIN{ENVIRON["TZ"]="UTC"}{printf "%d", mktime($1" "$2" "$3" "$4" "$5" "int($6))}' 2>/dev/null) || \
        { echo ""; return; }
    epoch_now=$(date +%s)
    echo $(( epoch_now - epoch_then ))
}

# is_oom_recent "$last_oom_timestamp" "$window_days"
# Returns 0 (true) if the OOM happened within $window_days of now.
is_oom_recent() {
    local ts="$1" window_days="$2"
    if [ -z "$ts" ]; then return 1; fi
    local secs
    secs=$(seconds_since "$ts")
    if [ -z "$secs" ]; then return 1; fi
    local window_secs=$(( window_days * 86400 ))
    [ "$secs" -le "$window_secs" ]
}

# is_full_eval_due "$last_full_eval_timestamp" "$interval_hours"
# Returns 0 (true) if $interval_hours have passed since last eval.
# Empty timestamp is NOT treated as due (first run creates ConfigMap with now).
is_full_eval_due() {
    local ts="$1" interval_hours="$2"
    if [ -z "$ts" ]; then return 1; fi
    local secs
    secs=$(seconds_since "$ts")
    if [ -z "$secs" ]; then return 1; fi
    local interval_secs=$(( interval_hours * 3600 ))
    [ "$secs" -ge "$interval_secs" ]
}

# parse_sizing_state "$configmap_json"
# Parse ConfigMap JSON into shell variables. Sets:
#   STATE_LAST_FULL_EVAL, STATE_LAST_OOM_prometheus_server,
#   STATE_LAST_OOM_kube_state_metrics, STATE_LAST_OOM_opencost,
#   STATE_LAST_OOM_pushgateway
# Returns 1 if JSON is empty/invalid.
parse_sizing_state() {
    local json="$1"
    if [ -z "$json" ] || ! echo "$json" | jq -e '.data' >/dev/null 2>&1; then
        STATE_LAST_FULL_EVAL=""
        STATE_LAST_OOM_prometheus_server=""
        STATE_LAST_OOM_kube_state_metrics=""
        STATE_LAST_OOM_opencost=""
        STATE_LAST_OOM_pushgateway=""
        return 1
    fi
    STATE_LAST_FULL_EVAL=$(echo "$json" | jq -r '.data.last_full_evaluation // empty' 2>/dev/null || true)
    STATE_LAST_OOM_prometheus_server=$(echo "$json" | jq -r '.data["prometheus-server.last_oom_at"] // empty' 2>/dev/null || true)
    STATE_LAST_OOM_kube_state_metrics=$(echo "$json" | jq -r '.data["kube-state-metrics.last_oom_at"] // empty' 2>/dev/null || true)
    STATE_LAST_OOM_opencost=$(echo "$json" | jq -r '.data["opencost.last_oom_at"] // empty' 2>/dev/null || true)
    STATE_LAST_OOM_pushgateway=$(echo "$json" | jq -r '.data["pushgateway.last_oom_at"] // empty' 2>/dev/null || true)
    return 0
}

# build_sizing_state_patch "$last_full_eval" "$prom_oom" "$ksm_oom" "$opencost_oom" "$pgw_oom"
# Generate JSON string for kubectl patch. All args are ISO timestamps or empty.
build_sizing_state_patch() {
    local eval_ts="$1" prom_oom="$2" ksm_oom="$3" opencost_oom="$4" pgw_oom="$5"
    jq -n \
        --arg eval "$eval_ts" \
        --arg prom "$prom_oom" \
        --arg ksm "$ksm_oom" \
        --arg oc "$opencost_oom" \
        --arg pgw "$pgw_oom" \
        '{data: {
            last_full_evaluation: $eval,
            "prometheus-server.last_oom_at": $prom,
            "kube-state-metrics.last_oom_at": $ksm,
            "opencost.last_oom_at": $oc,
            "pushgateway.last_oom_at": $pgw
        }}'
}

###############################################################################
# Usage-based sizing — Prometheus response parsing (Phase 3)
###############################################################################

# parse_prom_result "$response_json"
# Parse Prometheus instant query JSON response.
# Returns one line per result: "container_name value"
# Returns empty if response is error or has no results.
parse_prom_result() {
    local json="$1"
    if [ -z "$json" ]; then return 0; fi
    echo "$json" | jq -r '
        if .status == "success" and (.data.result | length) > 0 then
            .data.result[] | "\(.metric.container) \(.value[1])"
        else empty end
    ' 2>/dev/null || true
}

# parse_prom_oom_count "$response_json"
# Parse kube_pod_container_status_last_terminated_reason{reason="OOMKilled"} response.
# Returns one line per container: "container_name count"
# count is the metric value (1 = OOM happened, 0 = no OOM).
parse_prom_oom_count() {
    local json="$1"
    if [ -z "$json" ]; then return 0; fi
    echo "$json" | jq -r '
        if .status == "success" and (.data.result | length) > 0 then
            .data.result[] | "\(.metric.container) \(.value[1])"
        else empty end
    ' 2>/dev/null || true
}

# has_sufficient_data "$data_age_hours" "$min_hours"
# Returns 0 if at least $min_hours of data is available.
has_sufficient_data() {
    local age="$1" min="$2"
    if [ -z "$age" ] || [ "$age" -lt "$min" ] 2>/dev/null; then return 1; fi
    return 0
}

###############################################################################
# Usage-based sizing — Evaluation Engine (Phase 4)
###############################################################################

# evaluate_container_sizing \
#   "$container" "$current_mem" "$current_cpu" \
#   "$max_72h_mem_bytes" "$max_72h_cpu_cores" \
#   "$has_oom_now" "$has_oom_recent" "$is_full_eval" "$is_first_run" \
#   "$mem_buffer" "$cpu_buffer" "$mem_floor" "$mem_cap" "$cpu_floor" "$cpu_cap" \
#   "$mem_now_bytes"
#
# The master decision function for Prometheus, KSM, OpenCost.
# Prints two lines: MEM=<value> and CPU=<value>
# Logic:
#   - OOM now + not first run: bump memory (2x prom, 1.5x others), capped
#   - OOM recent (7d hold): HOLD, upsize allowed
#   - Usage-at-limit: if instantaneous mem usage >= 90% of limit, preemptive bump
#   - First run: HOLD (no downsize, no OOM reaction)
#   - Empty Prometheus data: HOLD, upsize allowed
#   - Full eval (72h): set to usage × buffer (can downsize, with 50% safety guard)
#   - Normal 5-min: set to usage × buffer, UPSIZE ONLY
evaluate_container_sizing() {
    local container="$1" current_mem="$2" current_cpu="$3"
    local max_mem_bytes="$4" max_cpu_cores="$5"
    local has_oom_now="$6" has_oom_recent="$7" is_full_eval="$8" is_first_run="$9"
    local mem_buffer="${10}" cpu_buffer="${11}"
    local mem_floor="${12}" mem_cap="${13}" cpu_floor="${14}" cpu_cap="${15}"
    local mem_now_bytes="${16:-}"

    local new_mem="$current_mem"
    local new_cpu="$current_cpu"

    # First run: hold everything. Don't react to historical OOM or usage.
    if [ "$is_first_run" = "true" ]; then
        # Exception: upsize if usage data suggests buffer is thin
        if [ -n "$max_mem_bytes" ] && [ "$max_mem_bytes" != "0" ]; then
            local proposed_mem
            proposed_mem=$(calculate_usage_memory "$max_mem_bytes" "$mem_buffer" "$mem_floor" "$mem_cap" "$current_mem")
            if [ -n "$proposed_mem" ] && should_upsize "$proposed_mem" "$current_mem" "memory"; then
                new_mem="$proposed_mem"
            fi
        fi
        if [ -n "$max_cpu_cores" ] && [ "$max_cpu_cores" != "0" ]; then
            local proposed_cpu
            proposed_cpu=$(calculate_usage_cpu "$max_cpu_cores" "$cpu_buffer" "$cpu_floor" "$cpu_cap")
            if [ -n "$proposed_cpu" ] && should_upsize "$proposed_cpu" "$current_cpu" "cpu"; then
                new_cpu="$proposed_cpu"
            fi
        fi
        echo "MEM=$new_mem"
        echo "CPU=$new_cpu"
        return 0
    fi

    # OOM just detected: bump memory (capped). Prom gets 2x, KSM/OpenCost get 1.5x.
    if [ "$has_oom_now" = "true" ]; then
        case "$container" in
            prom*) new_mem=$(calculate_oom_response_memory "$current_mem" "$mem_cap" 2 1) ;;
            *)     new_mem=$(calculate_oom_response_memory "$current_mem" "$mem_cap" 3 2) ;;
        esac
        echo "MEM=$new_mem"
        echo "CPU=$new_cpu"
        return 0
    fi

    # OOM recent (within 7-day hold): HOLD, but allow upsize
    if [ "$has_oom_recent" = "true" ]; then
        if [ -n "$max_mem_bytes" ] && [ "$max_mem_bytes" != "0" ]; then
            local proposed_mem
            proposed_mem=$(calculate_usage_memory "$max_mem_bytes" "$mem_buffer" "$mem_floor" "$mem_cap" "$current_mem")
            if [ -n "$proposed_mem" ] && should_upsize "$proposed_mem" "$current_mem" "memory"; then
                new_mem="$proposed_mem"
            fi
        fi
        if [ -n "$max_cpu_cores" ] && [ "$max_cpu_cores" != "0" ]; then
            local proposed_cpu
            proposed_cpu=$(calculate_usage_cpu "$max_cpu_cores" "$cpu_buffer" "$cpu_floor" "$cpu_cap")
            if [ -n "$proposed_cpu" ] && should_upsize "$proposed_cpu" "$current_cpu" "cpu"; then
                new_cpu="$proposed_cpu"
            fi
        fi
        echo "MEM=$new_mem"
        echo "CPU=$new_cpu"
        return 0
    fi

    # Usage-at-limit: if instantaneous memory usage >= 90% of the limit,
    # the container is about to OOM. Bump preemptively. This catches cases
    # where Prometheus missed the OOM spike (container killed between scrapes)
    # and the termination reason wasn't tagged OOMKilled.
    if [ -n "$mem_now_bytes" ] && [ "$mem_now_bytes" != "0" ]; then
        local _ual_limit_mi
        _ual_limit_mi=$(_memory_to_mi "$current_mem")
        # Safely convert potential float/scientific notation from Prometheus to integer.
        # printf handles 8.36e+08 correctly; ${%.*} would break on scientific notation.
        local _ual_now_int
        _ual_now_int=$(printf "%.0f" "$mem_now_bytes" 2>/dev/null || true)

        # Validate numeric before arithmetic
        if [[ "$_ual_now_int" =~ ^[0-9]+$ && "$_ual_limit_mi" =~ ^[0-9]+$ ]]; then
            local _ual_now_mi=$(( _ual_now_int / 1048576 ))
            if [ "$_ual_limit_mi" -gt 0 ] && \
               [ $(( _ual_now_mi * 100 )) -ge $(( _ual_limit_mi * 90 )) ]; then
                case "$container" in
                    prom*) new_mem=$(calculate_oom_response_memory "$current_mem" "$mem_cap" 2 1) ;;
                    *)     new_mem=$(calculate_oom_response_memory "$current_mem" "$mem_cap" 3 2) ;;
                esac
                echo "MEM=$new_mem"
                echo "CPU=$new_cpu"
                return 0
            fi
        fi
    fi

    # No Prometheus data: HOLD, upsize allowed
    if [ -z "$max_mem_bytes" ] || [ "$max_mem_bytes" = "0" ]; then
        echo "MEM=$new_mem"
        echo "CPU=$new_cpu"
        return 0
    fi

    # Calculate proposed values from usage
    local proposed_mem proposed_cpu
    proposed_mem=$(calculate_usage_memory "$max_mem_bytes" "$mem_buffer" "$mem_floor" "$mem_cap" "$current_mem")
    proposed_cpu=$(calculate_usage_cpu "$max_cpu_cores" "$cpu_buffer" "$cpu_floor" "$cpu_cap")

    # Gross over-provisioning override: if current memory is more than 3x what
    # Prometheus data suggests (with buffer), force a downsize even on 5-min
    # checks — don't wait for the 72h full-eval cycle. This catches components
    # that were false-bumped or newly added to the evaluation engine. The 50%
    # safe-downsize guard still applies: if proposed < 50% of current, cut to
    # 50% of current (rounded to nearest 100Mi). Multiple cycles converge.
    if [ -n "$proposed_mem" ]; then
        local _gop_cur_mi _gop_prop_mi
        _gop_cur_mi=$(_memory_to_mi "$current_mem")
        _gop_prop_mi=$(_memory_to_mi "$proposed_mem")
        if [ "$_gop_cur_mi" -gt 0 ] && [ "$_gop_prop_mi" -gt 0 ] && \
           [ "$_gop_cur_mi" -gt $((_gop_prop_mi * 3)) ] 2>/dev/null; then
            if is_safe_downsize "$proposed_mem" "$current_mem"; then
                new_mem="$proposed_mem"
            else
                # Proposed is < 50% of current. Cut to 50% (rounded to 100Mi).
                local _half_mi=$(( (_gop_cur_mi / 2 + 99) / 100 * 100 ))
                new_mem="${_half_mi}Mi"
            fi
            # CPU: also allow adjustment on gross override
            if [ -n "$proposed_cpu" ]; then
                new_cpu="$proposed_cpu"
            fi
            echo "MEM=$new_mem"
            echo "CPU=$new_cpu"
            return 0
        fi
    fi

    if [ "$is_full_eval" = "true" ]; then
        # Full 72h evaluation: can go up OR down
        if [ -n "$proposed_mem" ]; then
            # Safety guard: refuse if new < 50% of current
            if is_safe_downsize "$proposed_mem" "$current_mem"; then
                new_mem="$proposed_mem"
            fi
            # else: keep current (unsafe downsize blocked)
        fi
        if [ -n "$proposed_cpu" ]; then
            new_cpu="$proposed_cpu"
        fi
    else
        # Normal 5-min check: UPSIZE ONLY
        if [ -n "$proposed_mem" ] && should_upsize "$proposed_mem" "$current_mem" "memory"; then
            new_mem="$proposed_mem"
        fi
        if [ -n "$proposed_cpu" ] && should_upsize "$proposed_cpu" "$current_cpu" "cpu"; then
            new_cpu="$proposed_cpu"
        fi
    fi

    echo "MEM=$new_mem"
    echo "CPU=$new_cpu"
    return 0
}

# evaluate_fixed_container_sizing "$container" "$current_mem" "$has_oom_now"
# For pushgateway and agent CronJob: fixed tier sizing, OOM → 1.25x bump.
# Prints: MEM=<value>
evaluate_fixed_container_sizing() {
    local container="$1" current_mem="$2" has_oom_now="$3"
    if [ "$has_oom_now" = "true" ]; then
        local new_mem
        new_mem=$(apply_memory_multiplier "$current_mem" 1.25)
        echo "MEM=$new_mem"
    else
        echo "MEM=$current_mem"
    fi
}

###############################################################################
# Pod counting functions (accept JSON strings as arguments)
###############################################################################

# count_deploy_pods "$deployments_json" "$hpa_json"
# Count expected pods from Deployments, using HPA maxReplicas where available.
# Falls back to deployment's .spec.replicas when no HPA targets it.
count_deploy_pods() {
    local deploy_json="$1"
    local hpa_json="$2"
    echo "$deploy_json" | jq --argjson hpa "$hpa_json" '
        [.items[] | . as $dep |
            ([($hpa.items[] |
                select(.metadata.namespace == $dep.metadata.namespace and
                       .spec.scaleTargetRef.kind == "Deployment" and
                       .spec.scaleTargetRef.name == $dep.metadata.name) |
                .spec.maxReplicas)] | max) // ($dep.spec.replicas // 0)
        ] | add // 0
    ' 2>/dev/null || echo "0"
}

# count_sts_pods "$statefulsets_json" "$hpa_json"
# Count expected pods from StatefulSets, using HPA maxReplicas where available.
# Falls back to statefulset's .spec.replicas when no HPA targets it.
count_sts_pods() {
    local sts_json="$1"
    local hpa_json="$2"
    echo "$sts_json" | jq --argjson hpa "$hpa_json" '
        [.items[] | . as $sts |
            ([($hpa.items[] |
                select(.metadata.namespace == $sts.metadata.namespace and
                       .spec.scaleTargetRef.kind == "StatefulSet" and
                       .spec.scaleTargetRef.name == $sts.metadata.name) |
                .spec.maxReplicas)] | max) // ($sts.spec.replicas // 0)
        ] | add // 0
    ' 2>/dev/null || echo "0"
}

# count_ds_pods "$daemonsets_json"
# Count expected DaemonSet pods from status.desiredNumberScheduled.
# Accepts the full `kubectl get daemonsets -o json` output.
count_ds_pods() {
    local ds_json="$1"
    echo "$ds_json" | jq '[.items[].status.desiredNumberScheduled // 0] | add // 0' 2>/dev/null || echo "0"
}

# calculate_total_pods "$deploy_pods" "$sts_pods" "$ds_pods"
# Sum all pod counts and add a 25% buffer (rounded up).
calculate_total_pods() {
    local desired=$(( $1 + $2 + $3 ))
    echo "$desired" | awk '{printf "%d", int($1 * 1.25 + 0.99)}'
}

###############################################################################
# Label density functions
###############################################################################

# calculate_avg_labels "$pods_json"
# Return the average number of labels per pod (integer, floored).
calculate_avg_labels() {
    echo "$1" | jq '[.items[].metadata.labels | length] | add / length | floor' 2>/dev/null || echo "0"
}

# get_label_multiplier "$avg_labels"
# Map average label count to a memory multiplier.
# <=0 (measurement failed) → 1.3, <=7 → 1.0, <=12 → 1.3, <=17 → 1.6, else → 2.0
get_label_multiplier() {
    local avg="$1"
    if [ "$avg" -le 0 ] 2>/dev/null; then
        echo "1.3"  # default when measurement fails
    elif [ "$avg" -le 7 ]; then
        echo "1.0"
    elif [ "$avg" -le 12 ]; then
        echo "1.3"
    elif [ "$avg" -le 17 ]; then
        echo "1.6"
    else
        echo "2.0"
    fi
}

###############################################################################
# Version handling
###############################################################################

# normalize_chart_version "$raw_version"
# Strip release/ and v prefixes, validate semver format.
# Echoes the cleaned version. Returns 1 if not valid semver.
normalize_chart_version() {
    local ver="$1"
    ver=$(echo "$ver" | sed 's|^release/||' | sed 's|^v||')
    if echo "$ver" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$'; then
        echo "$ver"
        return 0
    else
        echo "$ver"
        return 1
    fi
}

###############################################################################
# Tier selection — resource sizing
###############################################################################

# select_resource_tier "$total_pods"
# Set ALL global resource variables based on pod-count thresholds.
# Sets TIER variable with the tier name. Must be called without $() subshell.
select_resource_tier() {
    local total_pods="$1"

    # CPU values are rounded to cgroup-safe values (multiples of 50m or 100m).
    # Odd values like 125m, 375m, 440m, 565m can cause "invalid argument" errors
    # on nodes with older kernels or cgroup v1 configurations.

    if [ "$total_pods" -lt 50 ]; then
        # ── Tiny ──
        PROMETHEUS_CPU_REQUEST="100m"
        PROMETHEUS_MEMORY_REQUEST="150Mi"
        PROMETHEUS_CPU_LIMIT="100m"
        PROMETHEUS_MEMORY_LIMIT="150Mi"

        OPENCOST_CPU_REQUEST="100m"
        OPENCOST_MEMORY_REQUEST="192Mi"
        OPENCOST_CPU_LIMIT="100m"
        OPENCOST_MEMORY_LIMIT="192Mi"

        ONELENS_CPU_REQUEST="100m"
        ONELENS_MEMORY_REQUEST="256Mi"
        ONELENS_CPU_LIMIT="300m"
        ONELENS_MEMORY_LIMIT="384Mi"

        KSM_CPU_REQUEST="50m"
        KSM_MEMORY_REQUEST="64Mi"
        KSM_CPU_LIMIT="50m"
        KSM_MEMORY_LIMIT="64Mi"

        PROMETHEUS_PUSHGATEWAY_CPU_REQUEST="50m"
        PROMETHEUS_PUSHGATEWAY_MEMORY_REQUEST="64Mi"
        PROMETHEUS_PUSHGATEWAY_CPU_LIMIT="50m"
        PROMETHEUS_PUSHGATEWAY_MEMORY_LIMIT="64Mi"

        TIER="tiny"

    elif [ "$total_pods" -lt 100 ]; then
        # ── Small ──
        PROMETHEUS_CPU_REQUEST="100m"
        PROMETHEUS_MEMORY_REQUEST="275Mi"
        PROMETHEUS_CPU_LIMIT="100m"
        PROMETHEUS_MEMORY_LIMIT="275Mi"

        OPENCOST_CPU_REQUEST="100m"
        OPENCOST_MEMORY_REQUEST="192Mi"
        OPENCOST_CPU_LIMIT="100m"
        OPENCOST_MEMORY_LIMIT="192Mi"

        ONELENS_CPU_REQUEST="150m"
        ONELENS_MEMORY_REQUEST="320Mi"
        ONELENS_CPU_LIMIT="400m"
        ONELENS_MEMORY_LIMIT="480Mi"

        KSM_CPU_REQUEST="50m"
        KSM_MEMORY_REQUEST="128Mi"
        KSM_CPU_LIMIT="50m"
        KSM_MEMORY_LIMIT="128Mi"

        PROMETHEUS_PUSHGATEWAY_CPU_REQUEST="50m"
        PROMETHEUS_PUSHGATEWAY_MEMORY_REQUEST="64Mi"
        PROMETHEUS_PUSHGATEWAY_CPU_LIMIT="50m"
        PROMETHEUS_PUSHGATEWAY_MEMORY_LIMIT="64Mi"

        TIER="small"

    elif [ "$total_pods" -lt 500 ]; then
        # ── Medium ──
        PROMETHEUS_CPU_REQUEST="150m"
        PROMETHEUS_MEMORY_REQUEST="420Mi"
        PROMETHEUS_CPU_LIMIT="150m"
        PROMETHEUS_MEMORY_LIMIT="420Mi"

        OPENCOST_CPU_REQUEST="100m"
        OPENCOST_MEMORY_REQUEST="256Mi"
        OPENCOST_CPU_LIMIT="100m"
        OPENCOST_MEMORY_LIMIT="256Mi"

        ONELENS_CPU_REQUEST="150m"
        ONELENS_MEMORY_REQUEST="480Mi"
        ONELENS_CPU_LIMIT="400m"
        ONELENS_MEMORY_LIMIT="640Mi"

        KSM_CPU_REQUEST="50m"
        KSM_MEMORY_REQUEST="192Mi"
        KSM_CPU_LIMIT="50m"
        KSM_MEMORY_LIMIT="192Mi"

        PROMETHEUS_PUSHGATEWAY_CPU_REQUEST="50m"
        PROMETHEUS_PUSHGATEWAY_MEMORY_REQUEST="100Mi"
        PROMETHEUS_PUSHGATEWAY_CPU_LIMIT="50m"
        PROMETHEUS_PUSHGATEWAY_MEMORY_LIMIT="100Mi"

        TIER="medium"

    elif [ "$total_pods" -lt 1000 ]; then
        # ── Large ──
        PROMETHEUS_CPU_REQUEST="250m"
        PROMETHEUS_MEMORY_REQUEST="720Mi"
        PROMETHEUS_CPU_LIMIT="250m"
        PROMETHEUS_MEMORY_LIMIT="720Mi"

        OPENCOST_CPU_REQUEST="150m"
        OPENCOST_MEMORY_REQUEST="384Mi"
        OPENCOST_CPU_LIMIT="150m"
        OPENCOST_MEMORY_LIMIT="384Mi"

        ONELENS_CPU_REQUEST="150m"
        ONELENS_MEMORY_REQUEST="640Mi"
        ONELENS_CPU_LIMIT="500m"
        ONELENS_MEMORY_LIMIT="800Mi"

        KSM_CPU_REQUEST="50m"
        KSM_MEMORY_REQUEST="256Mi"
        KSM_CPU_LIMIT="50m"
        KSM_MEMORY_LIMIT="256Mi"

        PROMETHEUS_PUSHGATEWAY_CPU_REQUEST="50m"
        PROMETHEUS_PUSHGATEWAY_MEMORY_REQUEST="100Mi"
        PROMETHEUS_PUSHGATEWAY_CPU_LIMIT="50m"
        PROMETHEUS_PUSHGATEWAY_MEMORY_LIMIT="100Mi"

        TIER="large"

    elif [ "$total_pods" -lt 1500 ]; then
        # ── Extra Large ──
        PROMETHEUS_CPU_REQUEST="400m"
        PROMETHEUS_MEMORY_REQUEST="1600Mi"
        PROMETHEUS_CPU_LIMIT="400m"
        PROMETHEUS_MEMORY_LIMIT="1600Mi"

        OPENCOST_CPU_REQUEST="150m"
        OPENCOST_MEMORY_REQUEST="512Mi"
        OPENCOST_CPU_LIMIT="150m"
        OPENCOST_MEMORY_LIMIT="512Mi"

        ONELENS_CPU_REQUEST="150m"
        ONELENS_MEMORY_REQUEST="800Mi"
        ONELENS_CPU_LIMIT="500m"
        ONELENS_MEMORY_LIMIT="960Mi"

        KSM_CPU_REQUEST="100m"
        KSM_MEMORY_REQUEST="384Mi"
        KSM_CPU_LIMIT="100m"
        KSM_MEMORY_LIMIT="384Mi"

        PROMETHEUS_PUSHGATEWAY_CPU_REQUEST="50m"
        PROMETHEUS_PUSHGATEWAY_MEMORY_REQUEST="128Mi"
        PROMETHEUS_PUSHGATEWAY_CPU_LIMIT="50m"
        PROMETHEUS_PUSHGATEWAY_MEMORY_LIMIT="128Mi"

        TIER="extra-large"

    else
        # ── Very Large (1500+) ──
        PROMETHEUS_CPU_REQUEST="600m"
        PROMETHEUS_MEMORY_REQUEST="2400Mi"
        PROMETHEUS_CPU_LIMIT="600m"
        PROMETHEUS_MEMORY_LIMIT="2400Mi"

        OPENCOST_CPU_REQUEST="200m"
        OPENCOST_MEMORY_REQUEST="768Mi"
        OPENCOST_CPU_LIMIT="200m"
        OPENCOST_MEMORY_LIMIT="768Mi"

        ONELENS_CPU_REQUEST="200m"
        ONELENS_MEMORY_REQUEST="960Mi"
        ONELENS_CPU_LIMIT="600m"
        ONELENS_MEMORY_LIMIT="1280Mi"

        KSM_CPU_REQUEST="100m"
        KSM_MEMORY_REQUEST="512Mi"
        KSM_CPU_LIMIT="100m"
        KSM_MEMORY_LIMIT="512Mi"

        PROMETHEUS_PUSHGATEWAY_CPU_REQUEST="50m"
        PROMETHEUS_PUSHGATEWAY_MEMORY_REQUEST="128Mi"
        PROMETHEUS_PUSHGATEWAY_CPU_LIMIT="50m"
        PROMETHEUS_PUSHGATEWAY_MEMORY_LIMIT="128Mi"

        TIER="very-large"
    fi
}

###############################################################################
# Tier selection — retention & volume sizing
###############################################################################

# select_retention_tier "$total_pods"
# Set PROMETHEUS_RETENTION, PROMETHEUS_RETENTION_SIZE, and
# PROMETHEUS_VOLUME_SIZE based on pod-count thresholds.
select_retention_tier() {
    local total_pods="$1"

    PROMETHEUS_RETENTION="10d"

    if [ "$total_pods" -lt 50 ]; then
        PROMETHEUS_RETENTION_SIZE="4GB"
        PROMETHEUS_VOLUME_SIZE="8Gi"
    elif [ "$total_pods" -lt 100 ]; then
        PROMETHEUS_RETENTION_SIZE="6GB"
        PROMETHEUS_VOLUME_SIZE="10Gi"
    elif [ "$total_pods" -lt 500 ]; then
        PROMETHEUS_RETENTION_SIZE="12GB"
        PROMETHEUS_VOLUME_SIZE="20Gi"
    elif [ "$total_pods" -lt 1000 ]; then
        PROMETHEUS_RETENTION_SIZE="20GB"
        PROMETHEUS_VOLUME_SIZE="30Gi"
    elif [ "$total_pods" -lt 1500 ]; then
        PROMETHEUS_RETENTION_SIZE="30GB"
        PROMETHEUS_VOLUME_SIZE="40Gi"
    else
        PROMETHEUS_RETENTION_SIZE="35GB"
        PROMETHEUS_VOLUME_SIZE="50Gi"
    fi
}

# keep_vm_volume_size "$existing_vm_pvc_size"
# VictoriaMetrics only. Our chart templates VM's PVC and a PVC can't shrink, so when the
# existing VM volume is larger than PROMETHEUS_VOLUME_SIZE, keep its size — otherwise the
# helm upgrade fails ("field can not be less than status.capacity"). Gi sizes only;
# anything else is left to the tier value.
keep_vm_volume_size() {
    [ "${METRICS_BACKEND:-prometheus}" = "victoriametrics" ] || return 0
    local existing="$1" existing_gi tier_gi
    existing_gi=$(echo "$existing" | sed -n 's/^\([0-9][0-9]*\)Gi$/\1/p')
    tier_gi=$(echo "$PROMETHEUS_VOLUME_SIZE" | sed -n 's/^\([0-9][0-9]*\)Gi$/\1/p')
    if [ -n "$existing_gi" ] && [ -n "$tier_gi" ] && [ "$existing_gi" -gt "$tier_gi" ]; then
        echo "Existing VictoriaMetrics PVC ($existing) is larger than tier default ($PROMETHEUS_VOLUME_SIZE). Keeping existing size."
        PROMETHEUS_VOLUME_SIZE="$existing"
    fi
}

# retention_size_for_volume "$volume_size"
# The retentionSize select_retention_tier pairs with the largest tier volume that fits in
# $volume_size. Empty for a non-Gi size or one below the smallest tier volume (8Gi).
retention_size_for_volume() {
    local gi
    gi=$(echo "$1" | sed -n 's/^\([0-9][0-9]*\)Gi$/\1/p')
    [ -n "$gi" ] || return 0
    if [ "$gi" -ge 50 ]; then echo "35GB"
    elif [ "$gi" -ge 40 ]; then echo "30GB"
    elif [ "$gi" -ge 30 ]; then echo "20GB"
    elif [ "$gi" -ge 20 ]; then echo "12GB"
    elif [ "$gi" -ge 10 ]; then echo "6GB"
    elif [ "$gi" -ge 8 ]; then echo "4GB"
    fi
}

# keep_retention_size "$current_retention_size" "$volume_size"
# retentionSize is a Prometheus argument, so every change restarts Prometheus. Taken from the
# live pod count, it flipped near a tier boundary (38 pods → 4GB, 39 → 6GB) and restarted
# Prometheus on every run. Never lower it, and raise it only as far as the tier table goes for
# $volume_size (an existing Prometheus PVC is reused as is, never resized). GB sizes only;
# with no current size, the tier value stands.
keep_retention_size() {
    local current="$1" volume="$2" cur_gb tier_gb fit_gb target_gb
    cur_gb=$(echo "$current" | sed -n 's/^\([0-9][0-9]*\)GB$/\1/p')
    tier_gb=$(echo "$PROMETHEUS_RETENTION_SIZE" | sed -n 's/^\([0-9][0-9]*\)GB$/\1/p')
    [ -n "$cur_gb" ] && [ -n "$tier_gb" ] || return 0
    target_gb="$tier_gb"
    fit_gb=$(retention_size_for_volume "$volume" | sed 's/GB$//')
    if [ -n "$fit_gb" ] && [ "$target_gb" -gt "$fit_gb" ]; then
        target_gb="$fit_gb"
    fi
    if [ "$cur_gb" -ge "$target_gb" ]; then
        target_gb="$cur_gb"
    fi
    if [ "${target_gb}GB" != "$PROMETHEUS_RETENTION_SIZE" ]; then
        echo "retentionSize: ${target_gb}GB, not tier default $PROMETHEUS_RETENTION_SIZE (current $current, volume ${volume:-unknown}; never lowered, raised only as far as the volume holds)"
        PROMETHEUS_RETENTION_SIZE="${target_gb}GB"
    fi
}
# --- End embedded content ---
# END_EMBED

# --- Pod count: count running + pending pods across all namespaces ---
echo "Calculating cluster pod count..."
_report_milestone  # M4: pod-counting-start

# Count active pods using raw API pagination — truly memory-bounded.
# kubectl get --all-namespaces buffers ALL objects in Go heap regardless of --chunk-size.
# Raw API with limit=100 keeps memory at ~43MB flat (kubectl acts as HTTP passthrough,
# no Go object deserialization). Each page is counted via jq and discarded.
NUM_PODS=0
_continue=""
while true; do
    _url="/api/v1/pods?limit=100&fieldSelector=status.phase%21%3DSucceeded%2Cstatus.phase%21%3DFailed"
    [ -n "$_continue" ] && _url="${_url}&continue=${_continue}"
    _resp=$(kubectl get --raw "$_url" 2>/dev/null) || break
    _page_count=$(echo "$_resp" | jq '.items | length') || break
    NUM_PODS=$(( NUM_PODS + _page_count ))
    _continue=$(echo "$_resp" | jq -r '.metadata.continue // empty') || break
    [ -z "$_continue" ] && break
done
TOTAL_PODS=$(( NUM_PODS * 130 / 100 ))  # 30% buffer

NUM_NODES=$(kubectl get nodes --no-headers --chunk-size=100 2>/dev/null | wc -l | tr -d '[:space:]')

# Node fit: every memory raise below stops at this, so a raise can't leave a pod with no node
# big enough to schedule it. Empty when nodes can't be read — raises then stop at the caps only.
NODE_FIT_MEM_MI=$(node_fit_memory_mi "$(kubectl get nodes --chunk-size=100 -o custom-columns='MEM:.status.allocatable.memory,UNSCHED:.spec.unschedulable' --no-headers 2>/dev/null || true)")
if [ -n "$NODE_FIT_MEM_MI" ]; then
    echo "Node fit: memory raises stop at ${NODE_FIT_MEM_MI}Mi (${_NODE_FIT_PERCENT}% of the largest node's allocatable memory)"
fi

if [ "$TOTAL_PODS" -le 0 ]; then
    echo "WARNING: No active pods found. Using minimum tier."
    TOTAL_PODS=1
fi

echo "Cluster pod count: $NUM_PODS active pods"
echo "Adjusted pod count (with 30% buffer): $TOTAL_PODS"

# --- Label density ---
# Hardcoded to 6 (multiplier 1.0x) — no runtime measurement needed.
# Removes the kubectl call that could require large memory on 500+ pod clusters.
# If pods OOM due to high label cardinality, bump memory manually.
AVG_LABELS=6
LABEL_MULTIPLIER=$(get_label_multiplier "$AVG_LABELS")
echo "Label density: $AVG_LABELS (default), multiplier: ${LABEL_MULTIPLIER}x"

# --- GPU node detection (Stage 1: kubectl only) ---
# Stage 2 (Prometheus PROF metric check) runs later, after PROM_SVC is available.
# GPU monitoring is opt-in: only runs when gpu.enabled is explicitly "true" in Helm values.
GPU_NODE_COUNT=0
TOTAL_GPU_COUNT=0
GPU_MONITORING_STATUS="not_applicable"
DCGM_PODS_OURS=0
DCGM_PODS_OTHER=0
DCGM_PODS_TOTAL=0
GPU_NODE_LABEL_KEY=""

if [ "${GPU_ENABLED_OVERRIDE:-}" = "true" ]; then
    gpu_capacities=$(kubectl get nodes --chunk-size=100 -o custom-columns='GPU:.status.capacity.nvidia\.com/gpu' --no-headers 2>/dev/null || true)
    if [ -n "$gpu_capacities" ]; then
        GPU_NODE_COUNT=$(echo "$gpu_capacities" | awk '$1 != "<none>" && $1+0 > 0 {c++} END {print c+0}')
        TOTAL_GPU_COUNT=$(echo "$gpu_capacities" | awk '$1 != "<none>" {s+=$1} END {print s+0}')
    fi
    if [ "$GPU_NODE_COUNT" -gt 0 ]; then
        echo "GPU nodes: $GPU_NODE_COUNT nodes, $TOTAL_GPU_COUNT GPUs total"
        GPU_MONITORING_STATUS="cost_only"
        DCGM_PODS_OURS=$(kubectl get pods -n onelens-agent -l app=nvidia-dcgm-exporter --no-headers 2>/dev/null | wc -l | tr -d '[:space:]')
        # Broad detection: check both standalone DCGM label and GPU Operator label
        dcgm_by_app=$(kubectl get pods --all-namespaces -l app=nvidia-dcgm-exporter --no-headers 2>/dev/null | grep -v "^onelens-agent " | wc -l | tr -d '[:space:]')
        dcgm_by_operator=$(kubectl get pods --all-namespaces -l app.kubernetes.io/component=dcgm-exporter --no-headers 2>/dev/null | grep -v "^onelens-agent " | wc -l | tr -d '[:space:]')
        DCGM_PODS_OTHER=$(( dcgm_by_app > dcgm_by_operator ? dcgm_by_app : dcgm_by_operator ))
        DCGM_PODS_TOTAL=$((DCGM_PODS_OURS + DCGM_PODS_OTHER))
        if [ "$DCGM_PODS_TOTAL" -eq 0 ] 2>/dev/null; then
            echo "WARNING: GPU nodes found but NVIDIA DCGM exporter not detected — GPU utilization metrics unavailable"
            echo "  GPU cost (gpuCount, gpuHours, gpuCost) works without DCGM."
            echo "  GPU utilization (gpuUsageAverage, gpuUsageMax, gpuEfficiency) requires DCGM exporter."
        elif [ "$DCGM_PODS_OTHER" -gt 0 ]; then
            echo "DCGM exporter: $DCGM_PODS_OTHER pods (customer-managed, outside onelens-agent namespace)"
        else
            echo "DCGM exporter: $DCGM_PODS_OURS pods (in onelens-agent namespace)"
        fi

        # Discover GPU node label for DCGM DaemonSet scheduling.
        # Different clusters use different labels: NFD sets nvidia.com/gpu.present,
        # some AMIs set it too, GKE uses cloud.google.com/gke-accelerator, etc.
        # We check a priority list and use the first match.
        _gpu_node_name=$(kubectl get nodes --chunk-size=100 -o custom-columns='NAME:.metadata.name,GPU:.status.capacity.nvidia\.com/gpu' --no-headers 2>/dev/null | awk '$2 != "<none>" && $2+0 > 0 {print $1; exit}' || true)
        if [ -n "$_gpu_node_name" ]; then
            _gpu_node_json=$(kubectl get node "$_gpu_node_name" -o json 2>/dev/null || true)
            # Search for any label starting with nvidia.com/gpu (covers all NVIDIA conventions)
            GPU_NODE_LABEL_KEY=$(echo "$_gpu_node_json" | jq -r '.metadata.labels | keys[] | select(startswith("nvidia.com/gpu"))' 2>/dev/null | head -1 || true)
            # Fallback: cloud-specific labels
            if [ -z "$GPU_NODE_LABEL_KEY" ]; then
                for _label in "feature.node.kubernetes.io/pci-10de.present" "cloud.google.com/gke-accelerator"; do
                    _val=$(echo "$_gpu_node_json" | jq -r --arg l "$_label" '.metadata.labels[$l] // empty' 2>/dev/null || true)
                    if [ -n "$_val" ]; then
                        GPU_NODE_LABEL_KEY="$_label"
                        break
                    fi
                done
            fi
            if [ -n "$GPU_NODE_LABEL_KEY" ]; then
                echo "GPU node label: $GPU_NODE_LABEL_KEY (from node $_gpu_node_name)"
            else
                echo "WARNING: GPU nodes detected but no GPU scheduling label found on node $_gpu_node_name"
                echo "  DCGM exporter cannot be deployed. GPU cost metrics still work."
            fi
        fi
    fi
fi

# --- Resource tier selection ---
select_resource_tier "$TOTAL_PODS"
echo "Setting resources for $TIER cluster ($TOTAL_PODS pods)"
# Usage-based sizing never takes KSM CPU below its tier. Its CPU usage averages low,
# but each scrape needs a burst: Prometheus gives up after 10s, and at 50m a large
# cluster's KSM can't answer in time. Every scrape then fails, KSM looks idle, and
# usage-based sizing keeps it at 50m (a 5,000-pod cluster lost 4 days of request data).
KSM_TIER_CPU="$KSM_CPU_LIMIT"
_report_milestone  # M5: pod-counting-done — survived namespace scan, tier selected

# Apply label density multiplier to memory values for KSM, Prometheus, and onelens-agent
if [ "$LABEL_MULTIPLIER" != "1.0" ]; then
    echo "Applying label density multiplier (${LABEL_MULTIPLIER}x) to memory values..."

    # Prometheus memory
    PROMETHEUS_MEMORY_REQUEST=$(apply_memory_multiplier "$PROMETHEUS_MEMORY_REQUEST" "$LABEL_MULTIPLIER")
    PROMETHEUS_MEMORY_LIMIT=$(apply_memory_multiplier "$PROMETHEUS_MEMORY_LIMIT" "$LABEL_MULTIPLIER")

    # KSM memory
    KSM_MEMORY_REQUEST=$(apply_memory_multiplier "$KSM_MEMORY_REQUEST" "$LABEL_MULTIPLIER")
    KSM_MEMORY_LIMIT=$(apply_memory_multiplier "$KSM_MEMORY_LIMIT" "$LABEL_MULTIPLIER")

    # OneLens Agent memory
    ONELENS_MEMORY_REQUEST=$(apply_memory_multiplier "$ONELENS_MEMORY_REQUEST" "$LABEL_MULTIPLIER")
    ONELENS_MEMORY_LIMIT=$(apply_memory_multiplier "$ONELENS_MEMORY_LIMIT" "$LABEL_MULTIPLIER")

    echo "Adjusted resources after label multiplier:"
    echo "  Prometheus: ${PROMETHEUS_MEMORY_REQUEST} request / ${PROMETHEUS_MEMORY_LIMIT} limit"
    echo "  KSM: ${KSM_MEMORY_REQUEST} request / ${KSM_MEMORY_LIMIT} limit"
    echo "  OneLens Agent: ${ONELENS_MEMORY_REQUEST} request / ${ONELENS_MEMORY_LIMIT} limit"
fi

# Configmap-reload sidecar: fixed small footprint, does not scale with cluster size.
# Enforce desired state every run to correct any manual or chart-default drift.
PROMETHEUS_CONFIGMAP_RELOAD_CPU_REQUEST="10m"
PROMETHEUS_CONFIGMAP_RELOAD_MEMORY_REQUEST="32Mi"
PROMETHEUS_CONFIGMAP_RELOAD_CPU_LIMIT="10m"
PROMETHEUS_CONFIGMAP_RELOAD_MEMORY_LIMIT="32Mi"

# Phase 4.5: Read customer-specific values from existing release
# These are values the customer set during install that must be preserved.
# Everything else (images, configs, resources) comes fresh from the chart.

CURRENT_VALUES=$(helm get values onelens-agent -n onelens-agent -a -o json 2>/dev/null || true)

if [[ -n "$CURRENT_VALUES" ]] && command -v jq &>/dev/null; then
  echo "Reading customer-specific values from existing release..."
  _get() { echo "$CURRENT_VALUES" | jq -r "$1 // empty"; }

  # Identity values (set during install, never change)
  CLUSTER_NAME=$(_get '.["onelens-agent"].env.CLUSTER_NAME')
  ACCOUNT_ID=$(_get '.["onelens-agent"].env.ACCOUNT_ID')
  API_BASE_URL=$(_get '.["onelens-agent"].secrets.API_BASE_URL')
  CLUSTER_TOKEN=$(_get '.["onelens-agent"].secrets.CLUSTER_TOKEN')
  REGISTRATION_ID=$(_get '.["onelens-agent"].secrets.REGISTRATION_ID')
  DEFAULT_CLUSTER_ID=$(_get '.["prometheus-opencost-exporter"].opencost.exporter.defaultClusterId')
  REGISTRY_URL=$(_get '.["onelens-agent"].env.REGISTRY_URL')
  PROXY_HTTP=$(_get '.["onelens-agent"].env.HTTP_PROXY')
  PROXY_HTTPS=$(_get '.["onelens-agent"].env.HTTPS_PROXY')
  PROXY_NO=$(_get '.["onelens-agent"].env.NO_PROXY')
  FULL_EVAL_INTERVAL_HOURS=$(_get '.["onelens-agent"].env.FULL_EVAL_INTERVAL_HOURS')
  METRICS_BACKEND=$(_get '.["onelens-agent"].env.METRICS_BACKEND')
  NODE_EXPORTER_OPT_IN=$(_get '.["onelens-agent"].env.NODE_EXPORTER_ENABLED')
  # Read user-supplied values WITHOUT -a flag — chart defaults like "false" would
  # be mistaken for customer overrides with -a. Single call for GPU + NC fields.
  _user_vals=$(helm get values onelens-agent -n onelens-agent -o json 2>/dev/null || true)
  GPU_ENABLED_OVERRIDE=$(echo "$_user_vals" | jq -r '.["onelens-agent"].gpu.enabled // empty' 2>/dev/null || true)
  NC_ENABLED_OVERRIDE=$(echo "$_user_vals" | jq -r '.["onelens-agent"].networkCosts.enabled // empty' 2>/dev/null || true)
  NC_CLOUD_AWS=$(echo "$_user_vals" | jq -r '.["onelens-agent"].networkCosts.cloudProvider.aws // empty' 2>/dev/null || true)
  NC_CLOUD_GCP=$(echo "$_user_vals" | jq -r '.["onelens-agent"].networkCosts.cloudProvider.gcp // empty' 2>/dev/null || true)
  NC_CLOUD_AZURE=$(echo "$_user_vals" | jq -r '.["onelens-agent"].networkCosts.cloudProvider.azure // empty' 2>/dev/null || true)
  # Note: Can't use _get for booleans — jq's `false // empty` returns empty since false is falsy
  PVC_ENABLED=$(echo "$CURRENT_VALUES" | jq -r '.prometheus.server.persistentVolume.enabled // "true"')

  # Detect cloud provider from existing StorageClass provisioner
  SC_PROVISIONER=$(_get '.["onelens-agent"].storageClass.provisioner')
  SC_EFS_FSID=$(_get '.["onelens-agent"].storageClass.efs.fileSystemId')

  # GKE-specific values (API key, disk type, labels, encryption)
  GKE_API_KEY=$(_get '.["prometheus-opencost-exporter"].opencost.exporter.cloudProviderApiKey')
  GKE_DISK_TYPE=$(_get '.["onelens-agent"].storageClass.gke.type')
  GKE_LABELS_ENABLED=$(_get '.["onelens-agent"].storageClass.gke.labels.enabled')
  GKE_LABELS_VALUE=$(_get '.["onelens-agent"].storageClass.gke.labels.value')
  GKE_ENCRYPTION_ENABLED=$(_get '.["onelens-agent"].storageClass.gke.encryption.enabled')
  GKE_ENCRYPTION_KMS_KEY=$(_get '.["onelens-agent"].storageClass.gke.encryption.kmsKey')

  echo "  Cluster: $CLUSTER_NAME | Cloud: $SC_PROVISIONER | PVC: $PVC_ENABLED"
  if [ -n "$REGISTRY_URL" ]; then
      echo "  Air-gapped mode: REGISTRY_URL=$REGISTRY_URL"
  fi
  if [ -n "$PROXY_HTTP" ] || [ -n "$PROXY_HTTPS" ] || [ -n "$PROXY_NO" ]; then
      echo "  Proxy: HTTP=$PROXY_HTTP HTTPS=$PROXY_HTTPS NO=$PROXY_NO"
  elif [ -n "${HTTP_PROXY:-}" ] || [ -n "${HTTPS_PROXY:-}" ]; then
      echo "  WARNING: Deployer has proxy env vars but no proxy config found in Helm release values."
      echo "  Proxy may have been removed manually. The upgrade will proceed without proxy settings."
  fi

  # Extract complex customer values (tolerations, nodeSelector, podLabels) into temp file
  # These are hard to pass via --set due to arrays and special characters in keys
  CUSTOMER_VALUES_FILE=$(mktemp)
  echo "$CURRENT_VALUES" | jq '{
    prometheus: {
      server: {
        tolerations: (.prometheus.server.tolerations // []),
        nodeSelector: (.prometheus.server.nodeSelector // {}),
        podLabels: (.prometheus.server.podLabels // {})
      },
      "kube-state-metrics": {
        tolerations: (.prometheus["kube-state-metrics"].tolerations // []),
        nodeSelector: (.prometheus["kube-state-metrics"].nodeSelector // {}),
        podLabels: (.prometheus["kube-state-metrics"].podLabels // {})
      },
      "prometheus-pushgateway": {
        tolerations: (.prometheus["prometheus-pushgateway"].tolerations // []),
        nodeSelector: (.prometheus["prometheus-pushgateway"].nodeSelector // {}),
        podLabels: (.prometheus["prometheus-pushgateway"].podLabels // {})
      }
    },
    "prometheus-opencost-exporter": {
      opencost: {
        tolerations: (.["prometheus-opencost-exporter"].opencost.tolerations // []),
        nodeSelector: (.["prometheus-opencost-exporter"].opencost.nodeSelector // {})
      },
      podLabels: (.["prometheus-opencost-exporter"].podLabels // {})
    },
    "onelens-agent": {
      cronJob: {
        tolerations: (.["onelens-agent"].cronJob.tolerations // []),
        nodeSelector: (.["onelens-agent"].cronJob.nodeSelector // {}),
        podLabels: (.["onelens-agent"].cronJob.podLabels // {})
      },
      victoriaMetrics: {
        tolerations: (.["onelens-agent"].victoriaMetrics.tolerations // []),
        nodeSelector: (.["onelens-agent"].victoriaMetrics.nodeSelector // {})
      }
    }
  }' > "$CUSTOMER_VALUES_FILE" 2>/dev/null || true

  # Read PVC size from existing PVC (not from helm values — PVC may have been resized)
  EXISTING_PVC_SIZE=$(kubectl get pvc onelens-agent-prometheus-server -n onelens-agent \
      -o jsonpath='{.spec.resources.requests.storage}' 2>/dev/null || true)
  if [ -z "$EXISTING_PVC_SIZE" ]; then
      EXISTING_PVC_SIZE=$(_get '.prometheus.server.persistentVolume.size')
  fi
else
  echo "WARNING: Could not read existing release values. Using defaults."
  CLUSTER_NAME=""
  ACCOUNT_ID=""
  # Preserve API_BASE_URL read at the top (the deployer CronJob's copy of
  # onelens-agent-secrets). Don't blank it — it's our fallback when helm get values
  # fails due to RBAC, and hardcoding it would repoint relocated installs at the old infra.
  API_BASE_URL="${API_BASE_URL:-https://api-in.onelens.cloud}"
  # Preserve CLUSTER_TOKEN and REGISTRATION_ID read at the top (the deployer CronJob's copy
  # of onelens-agent-secrets). Don't blank them — they're our fallback when helm get values
  # fails due to RBAC. Helm upgrade will be skipped but API reporting and diagnostics continue.
  CLUSTER_TOKEN="${CLUSTER_TOKEN:-}"
  REGISTRATION_ID="${REGISTRATION_ID:-}"
  DEFAULT_CLUSTER_ID=""
  REGISTRY_URL=""
  PROXY_HTTP=""
  PROXY_HTTPS=""
  PROXY_NO=""
  GPU_ENABLED_OVERRIDE=""
  NC_ENABLED_OVERRIDE=""
  NC_CLOUD_AWS=""
  NC_CLOUD_GCP=""
  NC_CLOUD_AZURE=""
  PVC_ENABLED="true"
  SC_PROVISIONER=""
  SC_EFS_FSID=""
  # Don't blank the GCP/OpenCost API key when `helm get values` fails. Seed it from
  # the deployer's copy of onelens-agent-secrets (read at the top). The resolver below
  # (runs for both branches) then tries the live OpenCost Deployment as a final source.
  GKE_API_KEY="${GCP_API_KEY:-}"
  GKE_DISK_TYPE=""
  GKE_LABELS_ENABLED=""
  GKE_LABELS_VALUE=""
  GKE_ENCRYPTION_ENABLED=""
  GKE_ENCRYPTION_KMS_KEY=""
  CUSTOMER_VALUES_FILE=""
  EXISTING_PVC_SIZE=""
  FULL_EVAL_INTERVAL_HOURS=""
  METRICS_BACKEND=""
  NODE_EXPORTER_OPT_IN=""
fi

# Default METRICS_BACKEND to prometheus if not set (fresh installs or pre-VM clusters)
: "${METRICS_BACKEND:=prometheus}"

# Metrics backend identity for sizing and remediation. With VictoriaMetrics the
# Prometheus server is scaled to 0, so every lookup of "the metrics pod" (usage,
# OOM state, resource guards, crash recovery, kubectl fallback) must target VM.
# METRICS_COMPONENT doubles as the container name and the pod-name match pattern.
if [ "$METRICS_BACKEND" = "victoriametrics" ]; then
    METRICS_COMPONENT="victoriametrics"
    METRICS_DEPLOYMENT="onelens-agent-victoriametrics"
    METRICS_RESOURCES_PATH='.["onelens-agent"].victoriaMetrics.resources'
    METRICS_MEM_FLOOR="$_USAGE_FLOOR_VM_MEM"
    METRICS_LABEL="VictoriaMetrics"
else
    METRICS_COMPONENT="prometheus-server"
    METRICS_DEPLOYMENT="onelens-agent-prometheus-server"
    METRICS_RESOURCES_PATH='.prometheus.server.resources'
    METRICS_MEM_FLOOR="$_USAGE_FLOOR_PROM_MEM"
    METRICS_LABEL="Prometheus"
fi
apply_vm_memory_floor

# Default and validate full eval interval
FULL_EVAL_INTERVAL_HOURS="${FULL_EVAL_INTERVAL_HOURS:-72}"
if ! echo "$FULL_EVAL_INTERVAL_HOURS" | grep -qE '^[0-9]+$' || [ "$FULL_EVAL_INTERVAL_HOURS" -lt 24 ]; then
    echo "WARNING: FULL_EVAL_INTERVAL_HOURS=$FULL_EVAL_INTERVAL_HOURS is invalid (min 24), using default 72"
    FULL_EVAL_INTERVAL_HOURS=72
fi

# Validate required identity values
SKIP_HELM_UPGRADE=false
if [ -z "$CLUSTER_TOKEN" ] || [ -z "$REGISTRATION_ID" ]; then
    echo "ERROR: Could not read CLUSTER_TOKEN or REGISTRATION_ID from helm release or environment."
    echo "These are required for helm upgrade. Check if onelens-agent is installed."
    echo "Skipping helm upgrade — continuing with diagnostics only."
    SKIP_HELM_UPGRADE=true
fi

# --- OpenCost GCP API key: resolve from durable sources; never drop it ---
# The key is only re-applied to the release via --set (no --reuse-values), so if it is
# empty here it would be blanked on the next upgrade and OpenCost panics ("Supply a GCP
# Key"). Recover it from, in order: the helm release value (read above), the live OpenCost
# Deployment's CLOUD_PROVIDER_API_KEY env, and the deployer's copy of the secret.
# If the release value is empty AND a cluster read errored (so we can't tell whether a key
# exists), skip the upgrade rather than risk shipping an empty key.
GKE_API_KEY_SOURCE="release-values"
if [ -z "$GKE_API_KEY" ]; then
    _oc_deploy=$(kubectl get deploy -n onelens-agent -o name 2>/dev/null | grep -i opencost | head -1)
    if [ -n "$_oc_deploy" ]; then
        _live_key=$(kubectl get "$_oc_deploy" -n onelens-agent -o json 2>/dev/null \
            | jq -r '[.spec.template.spec.containers[]?.env[]? | select(.name=="CLOUD_PROVIDER_API_KEY") | .value] | map(select(. != null and . != "")) | first // empty' 2>/dev/null || true)
        if [ -n "$_live_key" ]; then
            GKE_API_KEY="$_live_key"
            GKE_API_KEY_SOURCE="live-opencost-deployment"
            echo "Recovered OpenCost GCP API key from live Deployment (release value was empty)."
        fi
    fi
fi
if [ -z "$GKE_API_KEY" ] && [ -n "${GCP_API_KEY:-}" ]; then
    GKE_API_KEY="$GCP_API_KEY"
    GKE_API_KEY_SOURCE="deployer-env-secret"
    echo "Recovered OpenCost GCP API key from the deployer's onelens-agent-secrets."
fi
# Guard: on a GKE cluster, if we still have no key AND the OpenCost Deployment exists but
# could not be read (kubectl error, not a confirmed-empty key), don't blank a possibly-good
# key — skip the upgrade this run. A genuinely-absent key (never configured) falls through.
if [ -z "$GKE_API_KEY" ] && echo "$SC_PROVISIONER" | grep -q "pd.csi.storage.gke.io"; then
    if kubectl get deploy -n onelens-agent 2>/dev/null | grep -qi opencost; then
        if ! kubectl get deploy -n onelens-agent -o json >/dev/null 2>&1; then
            echo "ERROR: GKE cluster with OpenCost, but the API key could not be resolved and"
            echo "  the OpenCost Deployment could not be read. Skipping helm upgrade to avoid"
            echo "  dropping a possibly-configured GCP API key. Will retry next healthcheck."
            SKIP_HELM_UPGRADE=true
        fi
    fi
fi

_report_milestone  # M3: credentials-ready — identity extracted, about to diagnose

# Phase 5: Capture pre-patch state (compact — fits in 10K log limit for large clusters)

echo ""
echo "=== PRE-PATCH ==="

# Helm releases (1 line each)
helm list -n onelens-agent --no-headers 2>/dev/null | awk '{printf "%s %s %s %s\n", $1, $7, $9, $4}' || true

# OneLens pod health (compact: only name, ready, status — no IPs/nodes)
echo "Pods:"
kubectl get pods -n onelens-agent --no-headers 2>/dev/null \
    | grep -vE 'Completed|Error|Terminating' \
    | awk '{printf "  %s %s %s\n", $1, $2, $3}' || true
NOT_HEALTHY=$(kubectl get pods -n onelens-agent --no-headers 2>/dev/null \
    | grep -vE 'Completed|Error|Terminating' \
    | awk '{split($2,a,"/"); if (a[1] != a[2] || $3 != "Running") print $1, $3}' || true)
if [ -n "$NOT_HEALTHY" ]; then
    echo "WARNING: unhealthy pods: $NOT_HEALTHY"
fi

# Cluster sizing inputs (the numbers that drive resource allocation)
echo "Sizing: nodes=$NUM_NODES pods=$TOTAL_PODS (active=$NUM_PODS) labels=$AVG_LABELS mult=${LABEL_MULTIPLIER}x tier=$TIER gpuNodes=$GPU_NODE_COUNT gpus=$TOTAL_GPU_COUNT"

# Current resources (compact: cpu/memory limits per component)
if [[ -n "$CURRENT_VALUES" ]] && command -v jq &>/dev/null; then
    echo "Current limits:"
    echo "  prom: cpu=$(_get '.prometheus.server.resources.limits.cpu') mem=$(_get '.prometheus.server.resources.limits.memory')"
    echo "  ksm: cpu=$(_get '.prometheus["kube-state-metrics"].resources.limits.cpu') mem=$(_get '.prometheus["kube-state-metrics"].resources.limits.memory')"
    echo "  opencost: cpu=$(_get '.["prometheus-opencost-exporter"].opencost.exporter.resources.limits.cpu') mem=$(_get '.["prometheus-opencost-exporter"].opencost.exporter.resources.limits.memory')"
    echo "  agent: cpu=$(_get '.["onelens-agent"].resources.limits.cpu') mem=$(_get '.["onelens-agent"].resources.limits.memory')"
fi

# Warning events only (OOMKilled, CrashLoopBackOff, FailedScheduling)
WARN_EVENTS=$(kubectl get events -n onelens-agent --no-headers 2>/dev/null \
    | grep -iE 'OOMKill|CrashLoop|FailedSchedul|FailedMount|BackOff' | tail -3 || true)
if [ -n "$WARN_EVENTS" ]; then
    echo "Warning events:"
    echo "$WARN_EVENTS"
fi
echo ""

# Phase 5.5: Prometheus PV recovery — detect and fix broken volume
# If the underlying disk (EBS/Azure) was deleted, the PVC stays bound to a ghost PV.
# Prometheus pod gets stuck in ContainerCreating with FailedAttachVolume/FailedMount.
# However, if the pod was already running when the disk was deleted, it keeps running
# (volume is cached in kernel VFS) but TSDB writes fail silently. Data collection breaks
# but kubectl shows the pod as Running and PV/PVC as Bound — no visible error.
# To detect this: query Prometheus health endpoint. If unhealthy and pod is Running,
# restart the pod to surface the FailedMount, then the recovery logic handles it.
# Recovery: delete the broken PVC so helm upgrade recreates it using the existing
# StorageClass (onelens-sc), which preserves encryption and KMS settings from install.

echo "Checking Prometheus health..."
_report_milestone  # M6: prometheus-health — values set, checking usage data

# Get the metrics service endpoint and pod
PROM_SVC=$(kubectl get svc -n onelens-agent --no-headers 2>/dev/null | awk '/prometheus-server/{print $1; exit}' || true)
if [ "$METRICS_BACKEND" = "victoriametrics" ]; then
    PROM_POD_PRE=$(kubectl get pods -n onelens-agent --no-headers 2>/dev/null | awk '/onelens-agent-victoriametrics/{print $1; exit}' || true)
else
    PROM_POD_PRE=$(kubectl get pods -n onelens-agent --no-headers 2>/dev/null | awk '/prometheus-server/{print $1; exit}' || true)
fi
PROM_POD_STATUS_PRE=""
if [ -n "$PROM_POD_PRE" ]; then
    PROM_POD_STATUS_PRE=$(kubectl get pod "$PROM_POD_PRE" -n onelens-agent -o jsonpath='{.status.phase}' 2>/dev/null || true)
fi

if [ -n "$PROM_POD_PRE" ] && [ "$PROM_POD_STATUS_PRE" = "Running" ]; then
    # Pod is Running — check for TSDB I/O errors in logs (indicates underlying disk is gone).
    # The /-/healthy and /-/ready endpoints still return 200 even when disk is deleted,
    # because Prometheus HTTP server runs from memory. Only TSDB logs reveal the truth.
    _METRICS_CONTAINER="${METRICS_CONTAINER_NAME:-prometheus-server}"
    TSDB_ERRORS=$(kubectl logs "$PROM_POD_PRE" -n onelens-agent -c "$_METRICS_CONTAINER" --tail=50 2>/dev/null \
        | grep -c 'input/output error' || true)
    if [ "$TSDB_ERRORS" -gt 0 ] 2>/dev/null; then
        echo "Prometheus pod is Running but has $TSDB_ERRORS TSDB I/O errors — underlying disk is gone."
        echo "Restarting pod to surface volume mount failure..."
        kubectl delete pod "$PROM_POD_PRE" -n onelens-agent --grace-period=10 2>/dev/null || true

        # Wait for old pod to terminate and new pod to attempt mount
        echo "Waiting for pod restart..."
        for _rw in 1 2 3 4 5 6; do
            sleep 10
            _POD_PATTERN="prometheus-server"
            [ "$METRICS_BACKEND" = "victoriametrics" ] && _POD_PATTERN="onelens-agent-victoriametrics"
            NEW_POD=$(kubectl get pods -n onelens-agent --no-headers 2>/dev/null \
                | grep "$_POD_PATTERN" | grep -v 'Terminating' | awk '{print $1; exit}' || true)
            if [ -n "$NEW_POD" ] && [ "$NEW_POD" != "$PROM_POD_PRE" ]; then
                NEW_POD_STATUS=$(kubectl get pod "$NEW_POD" -n onelens-agent -o jsonpath='{.status.phase}' 2>/dev/null || true)
                echo "New pod '$NEW_POD': status=$NEW_POD_STATUS"
                # If Running, it remounted fine — was a transient issue
                # If Pending/ContainerCreating, volume mount is failing — recovery will handle
                break
            fi
            echo "Waiting for new pod... (attempt $_rw/6)"
        done
    else
        echo "Prometheus TSDB is healthy (no I/O errors)."
    fi
fi

# ═══════════════════════════════════════════════════════════════════════════
# Usage-based right-sizing — query Prometheus and evaluate resource limits
# ═══════════════════════════════════════════════════════════════════════════
# Queries actual usage data from Prometheus (72h window), reads OOM events,
# manages ConfigMap state, and calls the evaluation engine to determine
# optimal resource limits. Falls back to tier-based sizing if unavailable.

USAGE_BASED_APPLIED=false

if [ -n "$PROM_SVC" ]; then
    PROM_QUERY_URL="http://${PROM_SVC}.onelens-agent.svc.cluster.local:80/api/v1/query"
    _prom_query_raw() {
        curl -s -G --max-time 15 "$PROM_QUERY_URL" --data-urlencode "query=$1" 2>/dev/null || true
    }

    # Query max memory and CPU over the evaluation window for sizing decisions
    _EVAL_WINDOW="${FULL_EVAL_INTERVAL_HOURS}h"
    MEM_72H_RAW=$(_prom_query_raw "max by (container) (max_over_time(container_memory_working_set_bytes{namespace=\"onelens-agent\",container!=\"\",container!=\"POD\"}[${_EVAL_WINDOW}]))")
    CPU_72H_RAW=$(_prom_query_raw "max by (container) (max_over_time(rate(container_cpu_usage_seconds_total{namespace=\"onelens-agent\",container!=\"\",container!=\"POD\"}[5m])[${_EVAL_WINDOW}:5m]))")
    # How much of the window has data: 5-minute steps in which any OneLens container reported memory
    WINDOW_STEPS=$(_prom_query_raw "count_over_time(max(container_memory_working_set_bytes{namespace=\"onelens-agent\",container!=\"\",container!=\"POD\"})[${_EVAL_WINDOW}:5m])" \
        | jq -r 'if .status == "success" then (.data.result[0].value[1] // empty | tonumber | floor) else empty end' 2>/dev/null || true)

    # Query current usage (logged; MEM_NOW also feeds the usage-at-limit check).
    # Per pod (max), not summed: each pod has its own limit. After the metrics backend
    # restarts, a pod that went away meanwhile still returns its last sample for a few
    # minutes; summed with its replacement, it doubled a Prometheus at half its limit.
    MEM_NOW_RAW=$(_prom_query_raw 'max by (container) (container_memory_working_set_bytes{namespace="onelens-agent",container!="",container!="POD"})')
    MEM_1H_RAW=$(_prom_query_raw 'max by (container) (max_over_time(container_memory_working_set_bytes{namespace="onelens-agent",container!="",container!="POD"}[1h]))')
    CPU_NOW_RAW=$(_prom_query_raw 'max by (container) (rate(container_cpu_usage_seconds_total{namespace="onelens-agent",container!="",container!="POD"}[5m]))')

    # Parse results
    MEM_72H=$(parse_prom_result "$MEM_72H_RAW")
    CPU_72H=$(parse_prom_result "$CPU_72H_RAW")
    MEM_NOW=$(parse_prom_result "$MEM_NOW_RAW")
    MEM_1H=$(parse_prom_result "$MEM_1H_RAW")
    CPU_NOW=$(parse_prom_result "$CPU_NOW_RAW")

    # Log current usage (observability)
    if [ -n "$MEM_NOW" ]; then
        echo "Actual usage (now | max 1h | max ${FULL_EVAL_INTERVAL_HOURS}h):"
        (
            echo "$MEM_NOW" | while read c v; do echo "mem_now $c $v"; done
            echo "$MEM_1H" | while read c v; do echo "mem_1h $c $v"; done
            echo "$MEM_72H" | while read c v; do echo "mem_72h $c $v"; done
            echo "$CPU_NOW" | while read c v; do echo "cpu_now $c $v"; done
        ) | awk '
        {
            type=$1; container=$2; val=$3
            if (type == "mem_now") mem_now[container] = val
            if (type == "mem_1h") mem_1h[container] = val
            if (type == "mem_72h") mem_72h[container] = val
            if (type == "cpu_now") cpu_now[container] = val
        }
        END {
            for (c in mem_now) {
                mn = int(mem_now[c] / 1048576)
                m1 = int(mem_1h[c] / 1048576)
                m72 = int(mem_72h[c] / 1048576)
                cpu = cpu_now[c] + 0
                printf "  %s: mem=%dMi|%dMi|%dMi cpu=%dm\n", c, mn, m1, m72, int(cpu * 1000)
            }
        }' | sort
    fi

    # Query OOM events from Prometheus (KSM metric)
    OOM_PROM_RAW=$(_prom_query_raw 'kube_pod_container_status_last_terminated_reason{namespace="onelens-agent",reason="OOMKilled"}')
    OOM_PROM=$(parse_prom_oom_count "$OOM_PROM_RAW")

    # Kubectl-based OOM detection + CrashLoopBackOff detection + Pending pod warning
    OOM_KUBECTL=""
    _pods_json=$(kubectl get pods -n onelens-agent -o json 2>/dev/null || true)
    if [ -n "$_pods_json" ]; then
        # 1) OOMKilled via kubectl — only when Prometheus has no OOM data (fallback)
        if [ -z "$OOM_PROM" ]; then
            _oom_kubectl_terminated=$(echo "$_pods_json" | jq -r '
                .items[].status.containerStatuses[]? |
                select(.lastState.terminated.reason == "OOMKilled") | .name
            ' 2>/dev/null || true)
            if [ -n "$_oom_kubectl_terminated" ]; then
                OOM_KUBECTL="$_oom_kubectl_terminated"
                echo "OOM detected via kubectl (terminated reason):"
                echo "$_oom_kubectl_terminated" | while read -r _oname; do echo "  $_oname"; done
            fi
        fi

        # 2) CrashLoopBackOff — ALWAYS check regardless of OOM_PROM.
        #    Prometheus may report zero OOMs while a pod is crash-looping from
        #    a non-tagged kernel OOM kill (e.g. during WAL replay).
        #    Require exitCode 137 (SIGKILL) to avoid false positives from
        #    config errors or other non-OOM crashes.
        _oom_kubectl_crashloop=$(echo "$_pods_json" | jq -r '
            .items[].status.containerStatuses[]? |
            select(.state.waiting.reason == "CrashLoopBackOff" and .restartCount >= 3 and .lastState.terminated.exitCode == 137) | .name
        ' 2>/dev/null || true)
        if [ -n "$_oom_kubectl_crashloop" ]; then
            # Merge with any existing OOM_KUBECTL, dedup
            OOM_KUBECTL=$(printf '%s\n%s' "$OOM_KUBECTL" "$_oom_kubectl_crashloop" | sort -u | sed '/^$/d')
            echo "OOM detected via kubectl (CrashLoopBackOff + restartCount >= 3 + exitCode 137):"
            echo "$_oom_kubectl_crashloop" | while read -r _oname; do echo "  $_oname"; done
        fi

        # 3) Pending pod warning — always check
        _pending_warn=$(echo "$_pods_json" | jq -r '
            .items[] | select(.status.phase == "Pending") |
            select(now - (.metadata.creationTimestamp | fromdateiso8601) > 1800) |
            .metadata.name
        ' 2>/dev/null || true)
        if [ -n "$_pending_warn" ]; then
            echo "WARNING: pods Pending for >30 minutes (possible node resource exhaustion):"
            echo "$_pending_warn" | while read -r _pname; do echo "  $_pname"; done
        fi
    fi

    # Read ConfigMap state
    IS_FIRST_RUN=false
    CM_JSON=$(kubectl get configmap onelens-agent-sizing-state -n onelens-agent -o json 2>/dev/null || true)
    if [ -z "$CM_JSON" ] || ! echo "$CM_JSON" | jq -e '.data' >/dev/null 2>&1; then
        # First run: create ConfigMap with last_full_evaluation=now
        IS_FIRST_RUN=true
        NOW_TS=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
        kubectl create configmap onelens-agent-sizing-state -n onelens-agent \
            --from-literal=last_full_evaluation="$NOW_TS" \
            --from-literal=prometheus-server.last_oom_at="" \
            --from-literal=kube-state-metrics.last_oom_at="" \
            --from-literal=opencost.last_oom_at="" \
            --from-literal=pushgateway.last_oom_at="" 2>/dev/null || true
        echo "Created sizing state ConfigMap (first run, downsize deferred ${FULL_EVAL_INTERVAL_HOURS}h)"
        STATE_LAST_FULL_EVAL="$NOW_TS"
        STATE_LAST_OOM_prometheus_server=""
        STATE_LAST_OOM_kube_state_metrics=""
        STATE_LAST_OOM_opencost=""
        STATE_LAST_OOM_pushgateway=""
    else
        parse_sizing_state "$CM_JSON"
    fi

    # Determine if full evaluation is due
    FULL_EVAL_DUE=false
    if is_full_eval_due "$STATE_LAST_FULL_EVAL" "$FULL_EVAL_INTERVAL_HOURS"; then
        FULL_EVAL_DUE=true
        echo "${FULL_EVAL_INTERVAL_HOURS}h full evaluation due (last: $STATE_LAST_FULL_EVAL)"
    fi

    # Too little usage data to lower anything: limits can go up, not down. A due full
    # evaluation waits (its timestamp is left as is) until the window has enough data.
    SIZING_WINDOW_THIN=false
    if [ -n "$MEM_72H" ] && is_window_thin "$WINDOW_STEPS" "$FULL_EVAL_INTERVAL_HOURS"; then
        SIZING_WINDOW_THIN=true
        if [[ "$WINDOW_STEPS" =~ ^[0-9]+$ ]]; then
            echo "Usage data covers $(( WINDOW_STEPS * 100 / (FULL_EVAL_INTERVAL_HOURS * 12) ))% of the ${FULL_EVAL_INTERVAL_HOURS}h window (need ${_SIZING_MIN_COVERAGE_PERCENT}%): limits can be raised, not lowered"
        else
            echo "Could not measure how much of the ${FULL_EVAL_INTERVAL_HOURS}h window has usage data: limits can be raised, not lowered"
        fi
        if [ "$FULL_EVAL_DUE" = "true" ]; then
            FULL_EVAL_DUE=false
            echo "${FULL_EVAL_INTERVAL_HOURS}h full evaluation postponed until the window has enough data"
        fi
    fi

    # Only proceed with usage-based if we have 72h data
    if [ -n "$MEM_72H" ]; then
        echo "Usage-based sizing: evaluating..."
        USAGE_BASED_APPLIED=true

        # Helper: extract value for a container from parsed Prometheus output
        _get_container_val() {
            local data="$1" container="$2"
            echo "$data" | awk -v c="$container" '$1 == c {print $2; exit}'
        }

        # Helper: check if container has OOM
        _has_oom() {
            local container="$1"
            # Check Prometheus metric
            if echo "$OOM_PROM" | grep -q "^${container} "; then return 0; fi
            # Check kubectl fallback
            if echo "$OOM_KUBECTL" | grep -qF "$container"; then return 0; fi
            return 1
        }

        # Helper: get OOM-recent state variable for a container
        _get_oom_recent() {
            local container="$1"
            case "$container" in
                prometheus-server|victoriametrics) is_oom_recent "$STATE_LAST_OOM_prometheus_server" 7 && echo "true" || echo "false" ;;
                kube-state-metrics) is_oom_recent "$STATE_LAST_OOM_kube_state_metrics" 7 && echo "true" || echo "false" ;;
                *opencost*) is_oom_recent "$STATE_LAST_OOM_opencost" 7 && echo "true" || echo "false" ;;
                *) echo "false" ;;
            esac
        }

        # Track OOM updates for ConfigMap
        NEW_PROM_OOM="$STATE_LAST_OOM_prometheus_server"
        NEW_KSM_OOM="$STATE_LAST_OOM_kube_state_metrics"
        NEW_OC_OOM="$STATE_LAST_OOM_opencost"
        NEW_PGW_OOM="$STATE_LAST_OOM_pushgateway"
        SIZING_CHANGES=0

        # _is_pod_not_ready "$pod_pattern"
        # Returns 0 (true) if a pod matching $pod_pattern is Running but not fully Ready
        # (ready_count < total_count). Detects CPU-starved pods that can't pass readiness probes.
        _is_pod_not_ready() {
            local pattern="$1"
            local pod_line
            pod_line=$(kubectl get pods -n onelens-agent --no-headers 2>/dev/null \
                | awk -v p="$pattern" '$1 ~ p && $3 == "Running" {print; exit}' || true)
            [ -z "$pod_line" ] && return 1
            local ready_col
            ready_col=$(echo "$pod_line" | awk '{print $2}')
            local ready_count total_count
            ready_count=$(echo "$ready_col" | cut -d/ -f1)
            total_count=$(echo "$ready_col" | cut -d/ -f2)
            [ "$ready_count" -lt "$total_count" ] 2>/dev/null
        }

        # _evaluate_and_log "$label" "$container_name" "$current_mem" "$current_cpu" \
        #   "$mem_floor" "$mem_cap" "$oom_state_var" "$cpu_floor" "$mem_now_bytes"
        # Evaluates one component with full diagnostic logging.
        # Sets: _OUT_MEM, _OUT_CPU, increments SIZING_CHANGES if changed.
        _evaluate_and_log() {
            local label="$1" container="$2" cur_mem="$3" cur_cpu="$4"
            local mem_floor="$5" mem_cap="$6" oom_state_var="$7"
            local cpu_floor="${8:-$_USAGE_FLOOR_CPU}"
            local mem_now_bytes="${9:-}"
            mem_cap=$(fit_cap_to_node "$mem_cap" "$NODE_FIT_MEM_MI")

            local mem_bytes cpu_cores oom_now oom_recent
            mem_bytes=$(_get_container_val "$MEM_72H" "$container")
            cpu_cores=$(_get_container_val "$CPU_72H" "$container")

            # OOM detection (record timestamp on first run too — activates 7-day hold)
            oom_now=false
            if _has_oom "$container"; then
                oom_now=true
                eval "$oom_state_var=\"\$(date -u +\"%Y-%m-%dT%H:%M:%SZ\")\""
                if [ "$IS_FIRST_RUN" = "true" ]; then
                    echo "  $label: OOM detected on first run — recording for 7-day hold (no resize)"
                else
                    echo "  $label: OOM detected — bumping memory from $cur_mem"
                fi
            fi

            oom_recent=$(_get_oom_recent "$container")
            if [ "$oom_recent" = "true" ]; then
                echo "  $label: OOM hold active (7-day window), no downsize"
            fi

            local result new_mem new_cpu
            result=$(evaluate_container_sizing "$container" \
                "$cur_mem" "$cur_cpu" "$mem_bytes" "$cpu_cores" \
                "$oom_now" "$oom_recent" "$FULL_EVAL_DUE" "$IS_FIRST_RUN" \
                1.35 1.25 "$mem_floor" "$mem_cap" "$cpu_floor" "$_USAGE_CAP_CPU" \
                "$mem_now_bytes")
            new_mem=$(echo "$result" | grep '^MEM=' | cut -d= -f2)
            new_cpu=$(echo "$result" | grep '^CPU=' | cut -d= -f2)
            if [ "$SIZING_WINDOW_THIN" = "true" ]; then
                new_mem=$(_max_memory "$new_mem" "$cur_mem")
                new_cpu=$(_max_cpu "$new_cpu" "$cur_cpu")
            fi

            if [ "$new_mem" != "$cur_mem" ] || [ "$new_cpu" != "$cur_cpu" ]; then
                echo "  $label: mem ${cur_mem}→${new_mem} cpu ${cur_cpu}→${new_cpu}"
                SIZING_CHANGES=$((SIZING_CHANGES + 1))
                # Check if safety guard would have blocked a larger downsize
                if [ "$FULL_EVAL_DUE" = "true" ] && [ -n "$mem_bytes" ] && [ "$mem_bytes" != "0" ]; then
                    local proposed
                    proposed=$(calculate_usage_memory "$mem_bytes" 1.35 "$mem_floor" "$mem_cap" "$cur_mem")
                    if [ -n "$proposed" ] && ! is_safe_downsize "$proposed" "$cur_mem"; then
                        echo "  $label: safety guard limited downsize (target was $proposed, >50% reduction)"
                    fi
                fi
            else
                echo "  $label: no change (mem=$cur_mem cpu=$cur_cpu)"
            fi

            _OUT_MEM="$new_mem"
            _OUT_CPU="$new_cpu"
        }

        # Before usage-based evaluation, ensure tier values don't drop below helm-current.
        # Without this, OOM doubling starts from the tier base (e.g., 1600Mi for extra-large)
        # instead of the actual running value (e.g., 4800Mi), causing a downsize.
        if [[ -n "$CURRENT_VALUES" ]] && command -v jq &>/dev/null; then
            _upguard_mem() {
                local path="$1" var="$2"
                local existing
                existing=$(echo "$CURRENT_VALUES" | jq -r "$path // empty")
                if [ -n "$existing" ]; then
                    local kept
                    kept=$(_max_memory "$existing" "${!var}")
                    if [ "$kept" != "${!var}" ]; then
                        echo "  $(echo "$var" | tr '_' ' '): preserving helm-current $existing (tier was ${!var})"
                    fi
                    eval "$var=\"$kept\""
                fi
            }
            _upguard_cpu() {
                local path="$1" var="$2"
                local existing
                existing=$(echo "$CURRENT_VALUES" | jq -r "$path // empty")
                if [ -n "$existing" ]; then
                    local kept
                    kept=$(_max_cpu "$existing" "${!var}")
                    if [ "$kept" != "${!var}" ]; then
                        echo "  $(echo "$var" | tr '_' ' '): preserving helm-current $existing (tier was ${!var})"
                    fi
                    eval "$var=\"$kept\""
                fi
            }
            _upguard_mem "${METRICS_RESOURCES_PATH}.limits.memory" PROMETHEUS_MEMORY_LIMIT
            _upguard_mem "${METRICS_RESOURCES_PATH}.requests.memory" PROMETHEUS_MEMORY_REQUEST
            _upguard_cpu "${METRICS_RESOURCES_PATH}.limits.cpu" PROMETHEUS_CPU_LIMIT
            _upguard_cpu "${METRICS_RESOURCES_PATH}.requests.cpu" PROMETHEUS_CPU_REQUEST
            _upguard_mem '.prometheus["kube-state-metrics"].resources.limits.memory' KSM_MEMORY_LIMIT
            _upguard_mem '.prometheus["kube-state-metrics"].resources.requests.memory' KSM_MEMORY_REQUEST
            _upguard_cpu '.prometheus["kube-state-metrics"].resources.limits.cpu' KSM_CPU_LIMIT
            _upguard_cpu '.prometheus["kube-state-metrics"].resources.requests.cpu' KSM_CPU_REQUEST
            _upguard_mem '.["prometheus-opencost-exporter"].opencost.exporter.resources.limits.memory' OPENCOST_MEMORY_LIMIT
            _upguard_mem '.["prometheus-opencost-exporter"].opencost.exporter.resources.requests.memory' OPENCOST_MEMORY_REQUEST
            _upguard_cpu '.["prometheus-opencost-exporter"].opencost.exporter.resources.limits.cpu' OPENCOST_CPU_LIMIT
            _upguard_cpu '.["prometheus-opencost-exporter"].opencost.exporter.resources.requests.cpu' OPENCOST_CPU_REQUEST
            _upguard_mem '.["onelens-agent"].resources.limits.memory' ONELENS_MEMORY_LIMIT
            _upguard_mem '.["onelens-agent"].resources.requests.memory' ONELENS_MEMORY_REQUEST
        fi

        # Evaluate: metrics backend (Prometheus server or VictoriaMetrics)
        _evaluate_and_log "$METRICS_COMPONENT" "$METRICS_COMPONENT" \
            "$PROMETHEUS_MEMORY_LIMIT" "$PROMETHEUS_CPU_LIMIT" \
            "$METRICS_MEM_FLOOR" "$_USAGE_CAP_PROM_MEM" "NEW_PROM_OOM" \
            "$_USAGE_FLOOR_CPU" "$(_get_container_val "$MEM_NOW" "$METRICS_COMPONENT")"
        PROMETHEUS_MEMORY_REQUEST="$_OUT_MEM"; PROMETHEUS_MEMORY_LIMIT="$_OUT_MEM"
        PROMETHEUS_CPU_REQUEST="$_OUT_CPU"; PROMETHEUS_CPU_LIMIT="$_OUT_CPU"

        # Evaluate: KSM
        _evaluate_and_log "kube-state-metrics" "kube-state-metrics" \
            "$KSM_MEMORY_LIMIT" "$KSM_CPU_LIMIT" \
            "$_USAGE_FLOOR_KSM_MEM" "$_USAGE_CAP_KSM_MEM" "NEW_KSM_OOM" \
            "$(_cpu_to_millicores "$(_max_cpu "${_USAGE_FLOOR_CPU}m" "$KSM_TIER_CPU")")" \
            "$(_get_container_val "$MEM_NOW" "kube-state-metrics")"
        KSM_MEMORY_REQUEST="$_OUT_MEM"; KSM_MEMORY_LIMIT="$_OUT_MEM"
        KSM_CPU_REQUEST="$_OUT_CPU"; KSM_CPU_LIMIT="$_OUT_CPU"

        # Evaluate: OpenCost
        _pre_cpu="$OPENCOST_CPU_LIMIT"
        _evaluate_and_log "opencost" "onelens-agent-prometheus-opencost-exporter" \
            "$OPENCOST_MEMORY_LIMIT" "$OPENCOST_CPU_LIMIT" \
            "$_USAGE_FLOOR_OPENCOST_MEM" "$_USAGE_CAP_OPENCOST_MEM" "NEW_OC_OOM" \
            "$_USAGE_FLOOR_OPENCOST_CPU" \
            "$(_get_container_val "$MEM_NOW" "onelens-agent-prometheus-opencost-exporter")"
        # OpenCost needs ≥100m CPU for startup burst (readiness probe).
        # If pod is Running+NotReady, hold CPU at pre-evaluation value to prevent
        # the vicious cycle where near-zero usage from a starved pod reinforces low CPU.
        if _is_pod_not_ready "prometheus-opencost-exporter"; then
            _held_cpu=$(_max_cpu "$_pre_cpu" "$_OUT_CPU")
            if [ "$_held_cpu" != "$_OUT_CPU" ]; then
                echo "  opencost: Running+NotReady — holding CPU at $_held_cpu (was $_OUT_CPU)"
            fi
            _OUT_CPU="$_held_cpu"
        fi
        OPENCOST_MEMORY_REQUEST="$_OUT_MEM"; OPENCOST_MEMORY_LIMIT="$_OUT_MEM"
        OPENCOST_CPU_REQUEST="$_OUT_CPU"; OPENCOST_CPU_LIMIT="$_OUT_CPU"

        # Evaluate: Pushgateway (fixed, OOM → 1.25x)
        PGW_OOM_NOW=false
        if _has_oom "prometheus-pushgateway"; then
            PGW_OOM_NOW=true
            NEW_PGW_OOM=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
            echo "  pushgateway: OOM detected — bumping 1.25x"
        fi
        PGW_RESULT=$(evaluate_fixed_container_sizing "pushgateway" "$PROMETHEUS_PUSHGATEWAY_MEMORY_LIMIT" "$PGW_OOM_NOW")
        NEW_PGW_MEM=$(echo "$PGW_RESULT" | grep '^MEM=' | cut -d= -f2)
        if [ "$NEW_PGW_MEM" != "$PROMETHEUS_PUSHGATEWAY_MEMORY_LIMIT" ]; then
            echo "  pushgateway: mem ${PROMETHEUS_PUSHGATEWAY_MEMORY_LIMIT}→${NEW_PGW_MEM}"
            SIZING_CHANGES=$((SIZING_CHANGES + 1))
        else
            echo "  pushgateway: no change (mem=$PROMETHEUS_PUSHGATEWAY_MEMORY_LIMIT)"
        fi
        PROMETHEUS_PUSHGATEWAY_MEMORY_REQUEST="$NEW_PGW_MEM"
        PROMETHEUS_PUSHGATEWAY_MEMORY_LIMIT="$NEW_PGW_MEM"

        # Evaluate: Agent (CronJob — runs hourly, but Prometheus captures memory
        # during each run's window). This replaces the heuristic-based Strategy 2
        # (Job-history fallback) that was prone to false-positive bumps.
        _evaluate_and_log "onelens-agent" "onelens-agent" \
            "$ONELENS_MEMORY_LIMIT" "$ONELENS_CPU_LIMIT" \
            "$_USAGE_FLOOR_AGENT_MEM" "$_USAGE_CAP_AGENT_MEM" "NEW_AGENT_OOM" \
            "$_USAGE_FLOOR_CPU" "$(_get_container_val "$MEM_NOW" "onelens-agent")"
        ONELENS_MEMORY_REQUEST="$_OUT_MEM"; ONELENS_MEMORY_LIMIT="$_OUT_MEM"
        ONELENS_CPU_REQUEST="$_OUT_CPU"; ONELENS_CPU_LIMIT="$_OUT_CPU"

        # Summary
        if [ "$SIZING_CHANGES" -gt 0 ]; then
            echo "Usage-based sizing: $SIZING_CHANGES component(s) adjusted"
        else
            echo "Usage-based sizing: no changes needed"
        fi

        # Update ConfigMap with new state
        NEW_EVAL_TS="$STATE_LAST_FULL_EVAL"
        if [ "$FULL_EVAL_DUE" = "true" ]; then
            NEW_EVAL_TS=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
        fi
        PATCH_JSON=$(build_sizing_state_patch "$NEW_EVAL_TS" "$NEW_PROM_OOM" "$NEW_KSM_OOM" "$NEW_OC_OOM" "$NEW_PGW_OOM")
        kubectl patch configmap onelens-agent-sizing-state -n onelens-agent --type merge -p "$PATCH_JSON" 2>/dev/null || true
    else
        echo "Usage-based sizing: no Prometheus data available, keeping tier-based limits"

        # The metrics backend may have no data *because* it is OOM-looping. Still record
        # kubectl-detected OOMs so the 7-day no-downsize hold starts — otherwise the next
        # full evaluation can shrink the component straight back into the OOM.
        # Both backends: the memory raised for an OOM-looping backend (after the memory
        # guard below) must survive the next full evaluation, which on Prometheus can
        # fall on a quiet weekend window.
        if [ -n "${OOM_KUBECTL:-}" ]; then
            _oom_ts=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
            _oom_prom="$STATE_LAST_OOM_prometheus_server"; _oom_ksm="$STATE_LAST_OOM_kube_state_metrics"
            _oom_oc="$STATE_LAST_OOM_opencost"; _oom_pgw="$STATE_LAST_OOM_pushgateway"
            # Exact name: the Prometheus pod's prometheus-server-configmap-reload sidecar contains it
            echo "$OOM_KUBECTL" | grep -qxF "$METRICS_COMPONENT" && _oom_prom="$_oom_ts"
            echo "$OOM_KUBECTL" | grep -qF "kube-state-metrics" && _oom_ksm="$_oom_ts"
            echo "$OOM_KUBECTL" | grep -qF "opencost" && _oom_oc="$_oom_ts"
            echo "$OOM_KUBECTL" | grep -qF "pushgateway" && _oom_pgw="$_oom_ts"
            PATCH_JSON=$(build_sizing_state_patch "$STATE_LAST_FULL_EVAL" "$_oom_prom" "$_oom_ksm" "$_oom_oc" "$_oom_pgw")
            kubectl patch configmap onelens-agent-sizing-state -n onelens-agent --type merge -p "$PATCH_JSON" 2>/dev/null || true
            echo "Recorded OOM for 7-day no-downsize hold: $(echo "$OOM_KUBECTL" | tr '\n' ' ')"
        fi
    fi

fi

# Always update last_sizing_run regardless of whether Prometheus data was
# available. This tells entrypoint.sh that patching.sh ran and evaluated
# sizing (even if it had no data to act on), preventing the 6h staleness
# check from re-triggering every 5 min.
kubectl patch configmap onelens-agent-sizing-state -n onelens-agent \
    --type merge -p "{\"data\":{\"last_sizing_run\":\"$(date -u +%Y-%m-%dT%H:%M:%SZ)\"}}" 2>/dev/null || true

# --- GPU monitoring status (Stage 2: Prometheus check) ---
# Refines GPU_MONITORING_STATUS from Stage 1 by querying for the specific DCGM
# metric OpenCost needs for utilization fields. Only runs when GPU nodes exist,
# DCGM pods were found, and Prometheus is available.
# _prom_query_raw and PROM_QUERY_URL were defined inside the PROM_SVC block above
# (bash functions/variables persist in global scope after the block ends).
if [ "$GPU_NODE_COUNT" -gt 0 ] && [ "$DCGM_PODS_TOTAL" -gt 0 ] 2>/dev/null && [ -n "${PROM_QUERY_URL:-}" ]; then
    PROF_RAW=$(_prom_query_raw 'count(DCGM_FI_PROF_GR_ENGINE_ACTIVE)')
    PROF_HAS_DATA=$(echo "$PROF_RAW" | grep -c '"value"' | head -1 | tr -d '[:space:]' || echo "0")
    if [ "${PROF_HAS_DATA:-0}" -gt 0 ] 2>/dev/null; then
        GPU_MONITORING_STATUS="fully_configured"
        echo "GPU monitoring: fully configured (DCGM_FI_PROF_GR_ENGINE_ACTIVE present in Prometheus)"
    else
        GPU_MONITORING_STATUS="dcgm_misconfigured"
        echo "WARNING: DCGM exporter running but DCGM_FI_PROF_GR_ENGINE_ACTIVE not found in Prometheus"
        echo "  GPU utilization fields (gpuUsageAverage, gpuUsageMax, gpuEfficiency) will be null."
        echo "  Fix: set args: [\"-f\", \"/etc/dcgm-exporter/dcp-metrics-included.csv\"] on your DCGM DaemonSet."
    fi
fi
if [ "$GPU_NODE_COUNT" -gt 0 ]; then
    echo "GPU_MONITORING_STATUS=$GPU_MONITORING_STATUS"
fi

# --- GPU Phase 2: resolve gpu.enabled for helm upgrade ---
# GPU monitoring is opt-in: only enable when gpu.enabled is explicitly "true" in Helm values.
# No auto-detection fallback — users must explicitly opt in.
GPU_ENABLED="false"
if [ "${GPU_ENABLED_OVERRIDE:-}" = "true" ]; then
    GPU_ENABLED="true"
    echo "GPU helm value: gpu.enabled=true (explicit override)"
else
    echo "GPU: disabled (gpu.enabled not set to true)"
fi

# --- Network Costs: resolve enabled + cloud provider for helm upgrade ---
# Unlike GPU (kubectl apply, decoupled from helm), network costs uses helm chart
# templates — so we must pass --set flags to helm upgrade.
NC_ENABLED="false"
if [ "$NC_ENABLED_OVERRIDE" = "true" ]; then
    NC_ENABLED="true"
    echo "Network costs: enabled=true (from existing helm release)"
elif [ "${NETWORK_COSTS_ENABLED:-}" = "true" ]; then
    NC_ENABLED="true"
    echo "Network costs: enabled=true (from deployer env var)"
else
    echo "Network costs: disabled"
fi

NC_CLOUD_FLAG=""
if [ "$NC_ENABLED" = "true" ]; then
    if [ "$NC_CLOUD_AWS" = "true" ]; then
        NC_CLOUD_FLAG="aws"
        echo "Network costs: cloudProvider=aws (from existing helm values)"
    elif [ "$NC_CLOUD_GCP" = "true" ]; then
        NC_CLOUD_FLAG="gcp"
        echo "Network costs: cloudProvider=gcp (from existing helm values)"
    elif [ "$NC_CLOUD_AZURE" = "true" ]; then
        NC_CLOUD_FLAG="azure"
        echo "Network costs: cloudProvider=azure (from existing helm values)"
    elif echo "$SC_PROVISIONER" | grep -q "ebs.csi.aws.com"; then
        NC_CLOUD_FLAG="aws"
        echo "Network costs: cloudProvider=aws (auto-detected from SC provisioner)"
    elif echo "$SC_PROVISIONER" | grep -q "pd.csi.storage.gke.io"; then
        NC_CLOUD_FLAG="gcp"
        echo "Network costs: cloudProvider=gcp (auto-detected from SC provisioner)"
    elif echo "$SC_PROVISIONER" | grep -q "disk.csi.azure.com"; then
        NC_CLOUD_FLAG="azure"
        echo "Network costs: cloudProvider=azure (auto-detected from SC provisioner)"
    else
        NC_CLOUD_FLAG="aws"
        echo "Network costs: cloudProvider=aws (default — unknown provisioner: ${SC_PROVISIONER:-empty})"
    fi
fi

# --- Node Exporter: opt-in or already deployed, then detect existing deployment ---
# Not deployed unless the cluster opted in at install (onelens-agent.env.NODE_EXPORTER_ENABLED=true):
# nothing reads its metrics yet, and air-gapped registries don't carry its image.
# A release that already deploys ours (2.1.113+) keeps it — decided from our own
# release values, so existing clusters are left as they are.
# When node-exporter already runs in the cluster (customer monitoring stack), skip
# deploying ours to avoid port 9100 conflicts. The scrape config targets
# <node_ip>:9100 regardless — it'll scrape whatever is there.
NODE_EXPORTER_ENABLED="false"
_NE_IN_RELEASE=$(echo "${CURRENT_VALUES:-}" | jq -r '.prometheus["prometheus-node-exporter"].enabled // false' 2>/dev/null || true)
if [ "${NODE_EXPORTER_OPT_IN:-}" != "true" ] && [ "$_NE_IN_RELEASE" != "true" ]; then
    echo "Node exporter: disabled (default; set NODE_EXPORTER_ENABLED=true to deploy it)"
else
    _NE_COUNT=$(kubectl get ds --all-namespaces -o json 2>/dev/null \
        | jq '[.items[] | select(.metadata.name | test("node-exporter"; "i")) | select(.metadata.namespace | test("onelens-agent"; "i") | not)] | length' 2>/dev/null)
    _NE_COUNT="${_NE_COUNT:-0}"
    if [ "$_NE_COUNT" -gt 0 ]; then
        echo "Node exporter: using existing deployment (detected $_NE_COUNT DaemonSet(s) outside onelens-agent)"
    else
        NODE_EXPORTER_ENABLED="true"
        echo "Node exporter: deploying (no existing node-exporter detected)"
    fi
fi

# --- Agent OOM pre-helm detection ---
# Agent CronJob OOM must be handled here (before helm upgrade), not in the
# post-helm Agent CronJob Health section. kubectl patches to CronJobs get
# overwritten by the next helm upgrade. Setting ONELENS_MEMORY_LIMIT here
# ensures the helm --set carries the bumped value durably.
#
# Two detection strategies, in order:
#   (1) Live-pod: an agent pod is currently in OOMKilled/Error state — read
#       its terminated reason via name-selector (sidecar-safe; fixed in v2.1.67
#       after the v2.1.65 containers[0] class of bug).
#   (2) Job-history fallback: the live-pod check misses clusters where the
#       agent runs on an infrequent schedule (e.g., hourly) so failed pods
#       get GC'd between runs — by the time patching.sh checks, there's no
#       OOMed pod to inspect. In that case, check Job conditions: if 2+ recent
#       Jobs fell into BackoffLimitExceeded, treat as chronic failure and bump
#       memory up to the cap. Bounded by _USAGE_CAP_AGENT_MEM and one bump
#       per run via _AGENT_OOM_BUMPED, so it can't thrash.
_AGENT_OOM_BUMPED=false
_agent_bump_reason=""
_agent_bump_evidence=""

# Strategy 1: inspect any currently-visible failed agent pod
_agent_oom_pod=$(kubectl get pods -n onelens-agent --no-headers 2>/dev/null \
    | grep -E '^onelens-agent-[0-9]' | grep -E 'OOMKilled|Error' | tail -1 | awk '{print $1}' || true)
if [ -n "$_agent_oom_pod" ]; then
    _agent_term=$(kubectl get pod "$_agent_oom_pod" -n onelens-agent \
        -o jsonpath='{.status.containerStatuses[?(@.name=="onelens-agent")].state.terminated.reason}' 2>/dev/null || true)
    if [ -z "$_agent_term" ]; then
        _agent_term=$(kubectl get pod "$_agent_oom_pod" -n onelens-agent \
            -o jsonpath='{.status.containerStatuses[?(@.name=="onelens-agent")].lastState.terminated.reason}' 2>/dev/null || true)
    fi
    if [ "$_agent_term" = "OOMKilled" ]; then
        _agent_bump_reason="live-pod OOMKilled"
        _agent_bump_evidence="pod=$_agent_oom_pod reason=$_agent_term"
    fi
fi

# Strategy 2 (Job-history fallback) removed in v2.1.68.
# It caused false-positive bumps on 35+ clusters by counting historical Job failures
# (not just current ones). Agent memory is now sized by the usage-based evaluation
# engine (Prometheus container_memory_working_set_bytes over 72h), same as
# Prometheus/KSM/OpenCost. Strategy 1 (live-pod OOM above) is kept for immediate
# OOM response — usage-based handles steady-state right-sizing.

# Apply the bump (Strategy 1 only — live-pod OOM detection)
if [ -n "$_agent_bump_reason" ]; then
    _agent_cur_mi=$(_memory_to_mi "$ONELENS_MEMORY_LIMIT")
    _agent_cap=$(fit_cap_to_node "$_USAGE_CAP_AGENT_MEM" "$NODE_FIT_MEM_MI")
    if [ "$_agent_cur_mi" -ge "$_agent_cap" ] 2>/dev/null; then
        echo "Agent failure detected (${_agent_bump_reason}) but already at memory cap (${ONELENS_MEMORY_LIMIT}). Manual investigation needed. Evidence: ${_agent_bump_evidence}"
    else
        _agent_new=$(calculate_wal_oom_memory "$ONELENS_MEMORY_LIMIT" "$_agent_cap")
        echo "Agent failure detected (${_agent_bump_reason}) — bumping agent memory via helm: ${ONELENS_MEMORY_LIMIT} -> $_agent_new. Evidence: ${_agent_bump_evidence}"
        ONELENS_MEMORY_LIMIT="$_agent_new"
        ONELENS_MEMORY_REQUEST="$_agent_new"
        _AGENT_OOM_BUMPED=true
    fi
fi

echo "Checking $METRICS_LABEL persistent volume health..."
if [ "$METRICS_BACKEND" = "victoriametrics" ]; then
    # VM's PVC has a fixed name (victoriametrics-pvc.yaml). A Prometheus PVC left over
    # from before the switch is unused and must not be checked in its place.
    PROM_PVC_NAME=$(kubectl get pvc -n onelens-agent -o jsonpath='{.items[?(@.metadata.name=="onelens-agent-victoriametrics")].metadata.name}' 2>/dev/null || true)
else
    PROM_PVC_NAME=$(kubectl get pvc -n onelens-agent -l "app.kubernetes.io/name=prometheus,app.kubernetes.io/component=server" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)

    # Fallback: try common PVC name patterns if label selector found nothing
    if [ -z "$PROM_PVC_NAME" ]; then
        PROM_PVC_NAME=$(kubectl get pvc -n onelens-agent -o jsonpath='{.items[?(@.metadata.name=="onelens-agent-prometheus-server")].metadata.name}' 2>/dev/null || true)
    fi
    if [ -z "$PROM_PVC_NAME" ]; then
        PROM_PVC_NAME=$(kubectl get pvc -n onelens-agent --no-headers 2>/dev/null | awk '/prometheus-server/{print $1; exit}' || true)
    fi
fi


_PV_NEEDS_MANUAL_FIX=false

# _auto_recover_pvc "$pvc_name" "$old_size"
# Auto-recover when PV object is gone (deleted from K8s). We have namespace-scoped
# CRUD on PVCs, so we can: remove finalizers → delete PVC → let helm recreate it.
# Returns 0 on success, 1 on failure (falls back to manual steps).
_auto_recover_pvc() {
    local pvc_name="$1" old_size="$2"

    echo "PV is gone from Kubernetes. Auto-recovering PVC '$pvc_name'..."

    # Step 1: Remove PVC finalizers (kubernetes.io/pv-protection prevents deletion while PV is bound)
    if kubectl patch pvc "$pvc_name" -n onelens-agent -p '{"metadata":{"finalizers":null}}' 2>/dev/null; then
        echo "  Removed PVC finalizers."
    else
        echo "  WARNING: Failed to remove PVC finalizers — falling back to manual recovery."
        _do_pv_recovery "$pvc_name" "" "$old_size"
        return 1
    fi

    # Step 2: Delete the ghost PVC (use --wait to ensure it's fully gone before helm runs)
    if kubectl delete pvc "$pvc_name" -n onelens-agent --timeout=30s 2>/dev/null; then
        echo "  Deleted PVC '$pvc_name' (was bound to non-existent PV)."
    else
        echo "  WARNING: Failed to delete PVC — falling back to manual recovery."
        _do_pv_recovery "$pvc_name" "" "$old_size"
        return 1
    fi

    # Step 3: Clear EXISTING_CLAIM_FLAG so helm creates a new PVC instead of binding to the deleted name
    EXISTING_CLAIM_FLAG=""

    if [ -n "$old_size" ]; then
        echo "  Previous PVC size was $old_size. Helm upgrade will create a new PVC via onelens-sc StorageClass."
    else
        echo "  Helm upgrade will create a new PVC via onelens-sc StorageClass."
    fi
    return 0
}

# _do_pv_recovery "$pvc_name" "$pv_name" "$old_size"
# Logs PV recovery error with manual remediation steps.
# Used when the PV object still exists but is broken (Failed/Released state) —
# we can't delete cluster-scoped PVs (intentional security restriction).
# PV recovery must be performed manually by the customer or support team.
_do_pv_recovery() {
    local pvc_name="$1" pv_name="$2" old_size="$3"

    echo ""
    echo "ERROR: $METRICS_LABEL PV recovery required — manual intervention needed."
    echo "The deployer does not have permissions to delete/patch PersistentVolumes (cluster-scoped security restriction)."
    echo ""
    echo "Manual remediation steps:"
    if [ -n "$pv_name" ]; then
        echo "  1. kubectl patch pv $pv_name -p '{\"metadata\":{\"finalizers\":null}}'"
        echo "  2. kubectl delete pv $pv_name"
        echo "  3. kubectl patch pvc $pvc_name -n onelens-agent -p '{\"metadata\":{\"finalizers\":null}}'"
        echo "  4. kubectl delete pvc $pvc_name -n onelens-agent"
    else
        echo "  1. kubectl patch pvc $pvc_name -n onelens-agent -p '{\"metadata\":{\"finalizers\":null}}'"
        echo "  2. kubectl delete pvc $pvc_name -n onelens-agent"
    fi
    echo "  Then re-run patching to apply the upgrade."
    if [ -n "$old_size" ]; then
        echo ""
        echo "Note: Current PVC size is $old_size. Ensure helm values match if PVC was resized outside helm."
    fi
    echo ""
    return 1
}

if [ -n "$PROM_PVC_NAME" ]; then
    # Get the PV name this PVC is bound to
    BOUND_PV=$(kubectl get pvc "$PROM_PVC_NAME" -n onelens-agent -o jsonpath='{.spec.volumeName}' 2>/dev/null || true)

    if [ -n "$BOUND_PV" ]; then
        # Check 1: Does the PV object still exist?
        # Capture stderr to distinguish RBAC errors from genuine "not found".
        # On clusters with broken ClusterRoleBindings, `kubectl get pv` returns Forbidden
        # which was previously swallowed by 2>/dev/null, causing false "PV gone" detection.
        PV_CHECK_RESULT=$(kubectl get pv "$BOUND_PV" --no-headers 2>&1) || true

        if echo "$PV_CHECK_RESULT" | grep -qiE 'forbidden|unauthorized'; then
            echo "WARNING: Cannot verify PV '$BOUND_PV' (RBAC: $(echo "$PV_CHECK_RESULT" | head -1))."
            echo "Skipping PV health check — RBAC prevents reading cluster-scoped PersistentVolumes."
        elif [ -z "$PV_CHECK_RESULT" ] || echo "$PV_CHECK_RESULT" | grep -qiE 'not found|error from server'; then
            # Log the old PVC details before deleting
            OLD_PVC_SIZE=$(kubectl get pvc "$PROM_PVC_NAME" -n onelens-agent -o jsonpath='{.spec.resources.requests.storage}' 2>/dev/null || true)
            OLD_PVC_SC=$(kubectl get pvc "$PROM_PVC_NAME" -n onelens-agent -o jsonpath='{.spec.storageClassName}' 2>/dev/null || true)
            PVC_STATUS=$(kubectl get pvc "$PROM_PVC_NAME" -n onelens-agent -o jsonpath='{.status.phase}' 2>/dev/null || true)
            echo "PV '$BOUND_PV' referenced by PVC '$PROM_PVC_NAME' does not exist."
            echo "Old PVC: size=$OLD_PVC_SIZE storageClass=$OLD_PVC_SC status=$PVC_STATUS"

            # Check 2: Confirm PVC is in Lost state, or pod is not running due to volume issues
            # When PV is deleted, PVC goes to "Lost" and pod gets FailedScheduling (not even FailedMount).
            PROM_POD=$(kubectl get pods -n onelens-agent --no-headers 2>/dev/null | awk -v p="$METRICS_COMPONENT" '$0 ~ p {print $1; exit}' || true)
            POD_STATUS=""
            POD_ISSUES=""
            if [ -n "$PROM_POD" ]; then
                POD_STATUS=$(kubectl get pod "$PROM_POD" -n onelens-agent -o jsonpath='{.status.phase}' 2>/dev/null || true)
                POD_ISSUES=$(kubectl describe pod "$PROM_POD" -n onelens-agent 2>/dev/null \
                    | grep -E 'FailedAttachVolume|FailedMount|AttachVolume.Attach failed|FailedScheduling|bound to non-existent' || true)
            fi

            # Recovery if: PVC is Lost, OR pod has volume/scheduling errors, OR pod is not Running
            if [ "$PVC_STATUS" = "Lost" ] || [ -n "$POD_ISSUES" ] || [ "$POD_STATUS" = "Pending" ]; then
                echo "$METRICS_LABEL pod: status=$POD_STATUS"
                if [ -n "$POD_ISSUES" ]; then
                    echo "Pod issues:"
                    echo "$POD_ISSUES"
                fi

                _auto_recover_pvc "$PROM_PVC_NAME" "$OLD_PVC_SIZE" || _PV_NEEDS_MANUAL_FIX=true
            elif [ "$POD_STATUS" = "Running" ]; then
                # PV is gone but pod is still Running on cached kernel VFS mount.
                # Data persistence is broken — writes may silently fail or the pod
                # will crash on next restart. Proactively restart to surface the issue.
                echo "WARNING: PV '$BOUND_PV' is gone but pod is still Running on cached VFS."

                # Dedup guard: skip restart if pod started recently (< 10 min ago).
                # A previous patching run may have already restarted and validated this pod.
                _skip_restart=false
                _pod_start=$(kubectl get pod "$PROM_POD" -n onelens-agent -o jsonpath='{.status.startTime}' 2>/dev/null || true)
                if [ -n "$_pod_start" ]; then
                    _pod_start_epoch=$(date -d "$_pod_start" "+%s" 2>/dev/null || date -u -j -f "%Y-%m-%dT%H:%M:%SZ" "$_pod_start" "+%s" 2>/dev/null || true)
                    _now_epoch=$(date -u "+%s")
                    if [ -n "$_pod_start_epoch" ] && [ $((_now_epoch - _pod_start_epoch)) -lt 600 ]; then
                        echo "Pod '$PROM_POD' started $((_now_epoch - _pod_start_epoch))s ago (< 600s). Skipping PV restart — likely already validated by a recent run."
                        _skip_restart=true
                    fi
                fi

                if [ "$_skip_restart" = "false" ]; then
                    echo "Data persistence is broken — restarting pod to surface volume failure."
                    kubectl delete pod "$PROM_POD" -n onelens-agent --grace-period=10 2>/dev/null || true

                    echo "Waiting for pod restart..."
                    sleep 45
                    # Re-check: new pod should fail to mount the volume.
                    # Look for FailedMount/FailedAttachVolume events to distinguish from slow image pulls.
                    # Single kubectl call to avoid race condition between name and status extraction.
                    _pod_line=$(kubectl get pods -n onelens-agent --no-headers 2>/dev/null \
                        | awk -v p="$METRICS_COMPONENT" '$0 ~ p && !/Terminating/{print; exit}' || true)
                    _new_pod_name=$(echo "$_pod_line" | awk '{print $1}')
                    _new_pod_status=$(echo "$_pod_line" | awk '{print $3}')
                    echo "Pod status after restart: ${_new_pod_status:-unknown}"

                    if [ "$_new_pod_status" = "Running" ]; then
                        echo "Pod restarted and remounted successfully — volume was not actually gone."
                    elif [ -n "$_new_pod_name" ]; then
                        # Confirm it's a volume issue, not a slow image pull or scheduling delay
                        _mount_events=$(kubectl get events -n onelens-agent \
                            --field-selector "involvedObject.name=$_new_pod_name" --no-headers 2>/dev/null \
                            | grep -iE 'FailedAttachVolume|FailedMount|AttachVolume.Attach failed' || true)
                        if [ -n "$_mount_events" ]; then
                            echo "Volume mount failure confirmed. Auto-recovering PVC..."
                            _auto_recover_pvc "$PROM_PVC_NAME" "$OLD_PVC_SIZE" || _PV_NEEDS_MANUAL_FIX=true
                        else
                            # PV is confirmed gone and pod is not Running after restart.
                            # Even without explicit FailedMount events (may have expired),
                            # a missing PV + non-Running pod is sufficient for recovery.
                            echo "PV is confirmed missing and pod did not recover after restart. Auto-recovering PVC..."
                            _auto_recover_pvc "$PROM_PVC_NAME" "$OLD_PVC_SIZE" || _PV_NEEDS_MANUAL_FIX=true
                        fi
                    else
                        echo "No $METRICS_COMPONENT pod found after restart. Skipping auto-recovery."
                    fi
                fi
            else
                echo "PV is missing but PVC is '$PVC_STATUS' and pod is '$POD_STATUS'. Skipping recovery."
            fi
        else
            # PV exists — check if it's in a failed state
            PV_STATUS=$(kubectl get pv "$BOUND_PV" -o jsonpath='{.status.phase}' 2>/dev/null || true)
            if [ "$PV_STATUS" = "Failed" ] || [ "$PV_STATUS" = "Released" ]; then
                OLD_PVC_SIZE=$(kubectl get pvc "$PROM_PVC_NAME" -n onelens-agent -o jsonpath='{.spec.resources.requests.storage}' 2>/dev/null || true)
                OLD_PVC_SC=$(kubectl get pvc "$PROM_PVC_NAME" -n onelens-agent -o jsonpath='{.spec.storageClassName}' 2>/dev/null || true)
                echo "PV '$BOUND_PV' exists but is in '$PV_STATUS' state."
                echo "Old PVC: size=$OLD_PVC_SIZE storageClass=$OLD_PVC_SC"

                PROM_POD=$(kubectl get pods -n onelens-agent --no-headers 2>/dev/null | awk -v p="$METRICS_COMPONENT" '$0 ~ p {print $1; exit}' || true)
                POD_STATUS=""
                POD_ISSUES=""
                if [ -n "$PROM_POD" ]; then
                    POD_STATUS=$(kubectl get pod "$PROM_POD" -n onelens-agent -o jsonpath='{.status.phase}' 2>/dev/null || true)
                    POD_ISSUES=$(kubectl describe pod "$PROM_POD" -n onelens-agent 2>/dev/null \
                        | grep -E 'FailedAttachVolume|FailedMount|AttachVolume.Attach failed|FailedScheduling|bound to non-existent' || true)
                fi

                if [ -n "$POD_ISSUES" ] || [ "$POD_STATUS" = "Pending" ] || [ "$POD_STATUS" != "Running" ]; then
                    echo "$METRICS_LABEL pod: status=$POD_STATUS"
                    if [ -n "$POD_ISSUES" ]; then
                        echo "Pod issues:"
                        echo "$POD_ISSUES"
                    fi
                    _do_pv_recovery "$PROM_PVC_NAME" "$BOUND_PV" "$OLD_PVC_SIZE" || _PV_NEEDS_MANUAL_FIX=true
                else
                    echo "PV is in '$PV_STATUS' state but pod is '$POD_STATUS'. Skipping recovery."
                fi
            else
                # PV exists and status looks fine — but underlying disk may be deleted.
                # Check if pod has FailedMount errors (EBS gone but PV/PVC still show Bound).
                PROM_POD=$(kubectl get pods -n onelens-agent --no-headers 2>/dev/null | awk -v p="$METRICS_COMPONENT" '$0 ~ p {print $1; exit}' || true)
                POD_STATUS=""
                MOUNT_ERRORS=""
                if [ -n "$PROM_POD" ]; then
                    POD_STATUS=$(kubectl get pod "$PROM_POD" -n onelens-agent -o jsonpath='{.status.phase}' 2>/dev/null || true)
                    MOUNT_ERRORS=$(kubectl describe pod "$PROM_POD" -n onelens-agent 2>/dev/null \
                        | grep -E 'FailedAttachVolume|FailedMount|AttachVolume.Attach failed' || true)
                fi

                if [ -n "$MOUNT_ERRORS" ] && [ "$POD_STATUS" != "Running" ]; then
                    OLD_PVC_SIZE=$(kubectl get pvc "$PROM_PVC_NAME" -n onelens-agent -o jsonpath='{.spec.resources.requests.storage}' 2>/dev/null || true)
                    OLD_PVC_SC=$(kubectl get pvc "$PROM_PVC_NAME" -n onelens-agent -o jsonpath='{.spec.storageClassName}' 2>/dev/null || true)
                    echo "PV '$BOUND_PV' exists (status: $PV_STATUS) but underlying disk is gone."
                    echo "Old PVC: size=$OLD_PVC_SIZE storageClass=$OLD_PVC_SC"
                    echo "$METRICS_LABEL pod: status=$POD_STATUS"
                    echo "Mount errors:"
                    echo "$MOUNT_ERRORS"

                    _do_pv_recovery "$PROM_PVC_NAME" "$BOUND_PV" "$OLD_PVC_SIZE" || _PV_NEEDS_MANUAL_FIX=true
                else
                    CURRENT_PVC_SIZE=$(kubectl get pvc "$PROM_PVC_NAME" -n onelens-agent -o jsonpath='{.spec.resources.requests.storage}' 2>/dev/null || true)
                    CURRENT_PVC_SC=$(kubectl get pvc "$PROM_PVC_NAME" -n onelens-agent -o jsonpath='{.spec.storageClassName}' 2>/dev/null || true)
                    echo "$METRICS_LABEL PV '$BOUND_PV' is healthy (status: $PV_STATUS)."
                    echo "PVC: name=$PROM_PVC_NAME size=$CURRENT_PVC_SIZE storageClass=$CURRENT_PVC_SC"
                fi
            fi
        fi
    else
        echo "PVC '$PROM_PVC_NAME' has no bound PV (may be Pending). Helm upgrade will handle provisioning."
    fi
else
    echo "No $METRICS_LABEL PVC found in onelens-agent namespace. PV may not be enabled."
fi

# ═══════════════════════════════════════════════════════════════════════════
# FailedAttachVolume Remediation — delete pods stuck in ContainerCreating
# ═══════════════════════════════════════════════════════════════════════════
# If a pod is stuck in ContainerCreating/Pending with FailedAttachVolume or
# FailedMount events for >5min, delete it so K8s reschedules with a new volume.
# 30-minute cooldown per component prevents delete-looping.

_remediate_stuck_volume_pod() {
    local component="$1"
    local pod_name pod_status pod_age_secs pod_events last_delete_at

    # Find pod matching component in stuck state
    pod_name=$(kubectl get pods -n onelens-agent --no-headers 2>/dev/null \
        | awk -v c="$component" '$1 ~ c && ($3 == "ContainerCreating" || $3 == "Pending") {print $1; exit}' || true)
    if [ -z "$pod_name" ]; then return 0; fi

    # Check pod age > 5 minutes
    local pod_start
    pod_start=$(kubectl get pod "$pod_name" -n onelens-agent -o jsonpath='{.metadata.creationTimestamp}' 2>/dev/null || true)
    if [ -z "$pod_start" ]; then return 0; fi
    pod_age_secs=$(seconds_since "$pod_start")
    if [ -z "$pod_age_secs" ] || [ "$pod_age_secs" -lt 300 ] 2>/dev/null; then return 0; fi

    # Check events for FailedAttachVolume/FailedMount (not image pull issues)
    pod_events=$(kubectl get events -n onelens-agent --field-selector "involvedObject.name=$pod_name" --no-headers 2>/dev/null \
        | grep -iE 'FailedAttachVolume|FailedMount|AttachVolume.Attach failed' || true)
    if [ -z "$pod_events" ]; then return 0; fi

    # Cooldown: check ConfigMap for last deletion timestamp
    local cm_key="${component}.last_volume_delete_at"
    last_delete_at=$(kubectl get configmap onelens-agent-sizing-state -n onelens-agent \
        -o jsonpath="{.data['${cm_key}']}" 2>/dev/null || true)
    if [ -n "$last_delete_at" ]; then
        local secs_since_delete
        secs_since_delete=$(seconds_since "$last_delete_at")
        if [ -n "$secs_since_delete" ] && [ "$secs_since_delete" -lt 1800 ] 2>/dev/null; then
            echo "Volume remediation: $component pod '$pod_name' still stuck but was deleted ${secs_since_delete}s ago. Requires customer action."
            return 0
        fi
    fi

    # Delete the stuck pod
    echo "Volume remediation: deleting $component pod '$pod_name' stuck for $((pod_age_secs / 60))m with FailedAttachVolume"
    kubectl delete pod "$pod_name" -n onelens-agent --grace-period=0 2>/dev/null || true

    # Record deletion timestamp in ConfigMap
    local now_ts
    now_ts=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
    kubectl patch configmap onelens-agent-sizing-state -n onelens-agent --type merge \
        -p "{\"data\":{\"${cm_key}\":\"${now_ts}\"}}" 2>/dev/null || true

    # Wait briefly for reschedule
    sleep 30
    local new_status
    new_status=$(kubectl get pods -n onelens-agent --no-headers 2>/dev/null \
        | awk -v c="$component" '$1 ~ c && $3 != "Terminating" {print $1, $3; exit}' || true)
    echo "Volume remediation: $component post-delete status: $new_status"
}

# Remediate stuck volume pods for all onelens components
for _vol_component in "$METRICS_COMPONENT" kube-state-metrics opencost prometheus-pushgateway; do
    _remediate_stuck_volume_pod "$_vol_component"
done

# Phase 6: Helm Upgrade with Dynamic Resource Allocation

# Select retention tier based on pod count (sets PROMETHEUS_RETENTION, PROMETHEUS_RETENTION_SIZE, PROMETHEUS_VOLUME_SIZE)
select_retention_tier "$TOTAL_PODS"
echo "Retention tier: retention=$PROMETHEUS_RETENTION retentionSize=$PROMETHEUS_RETENTION_SIZE volumeSize=$PROMETHEUS_VOLUME_SIZE"

# Use existing PVC size if larger than tier default (PVC may have been manually resized)
if [ -n "$EXISTING_PVC_SIZE" ]; then
    EXISTING_SIZE_GI=$(echo "$EXISTING_PVC_SIZE" | sed 's/Gi//')
    TIER_SIZE_GI=$(echo "$PROMETHEUS_VOLUME_SIZE" | sed 's/Gi//')
    if [ "$EXISTING_SIZE_GI" -gt "$TIER_SIZE_GI" ] 2>/dev/null; then
        echo "Existing PVC size ($EXISTING_PVC_SIZE) is larger than tier default ($PROMETHEUS_VOLUME_SIZE). Keeping existing size."
        PROMETHEUS_VOLUME_SIZE="$EXISTING_PVC_SIZE"
    fi
fi
# VictoriaMetrics: EXISTING_PVC_SIZE is the Prometheus PVC (or its helm value); VM's own
# volume can't shrink either
if [ "$METRICS_BACKEND" = "victoriametrics" ]; then
    keep_vm_volume_size "$(kubectl get pvc onelens-agent-victoriametrics -n onelens-agent \
        -o jsonpath='{.spec.resources.requests.storage}' 2>/dev/null || true)"
fi
# A retentionSize change restarts Prometheus: keep the current one unless the tier is larger,
# and size it to the live PVC (reused as is) when there is one, else to the PVC helm creates.
# Not EXISTING_PVC_SIZE: without a PVC it is the old helm value, smaller than the new PVC
# when the tier grew, and the next run would raise retentionSize again (one more restart)
_prom_pvc_size=$(kubectl get pvc onelens-agent-prometheus-server -n onelens-agent \
    -o jsonpath='{.spec.resources.requests.storage}' 2>/dev/null || true)
keep_retention_size "$(echo "$CURRENT_VALUES" | jq -r '.prometheus.server.retentionSize // empty' 2>/dev/null || true)" \
    "${_prom_pvc_size:-$PROMETHEUS_VOLUME_SIZE}"

# Memory guard: usage-based sizing (above) replaces the old "never downsize" guard.
# If usage-based was applied, limits are already set from actual Prometheus data.
# If not (Prometheus unavailable), fall back to the old guard to prevent OOM.
if [ "$USAGE_BASED_APPLIED" != "true" ] && [[ -n "$CURRENT_VALUES" ]] && command -v jq &>/dev/null; then
    _existing() { echo "$CURRENT_VALUES" | jq -r "$1 // empty"; }

    _guard_memory() {
        local component="$1" path="$2" current_var="$3"
        local existing
        existing=$(_existing "$path")
        if [ -n "$existing" ]; then
            local kept
            kept=$(_max_memory "$existing" "${!current_var}")
            if [ "$kept" != "${!current_var}" ]; then
                echo "  $component: keeping existing $existing (tier calculated ${!current_var})"
                eval "$current_var=\"$kept\""
            fi
        fi
    }

    # The metrics backend's CPU too: usage-based sizing sets it when there is data, and
    # without data the tier value would replace it. Every change restarts the backend
    # (and on Prometheus replays its WAL), so a backend that came and went flipped
    # between the two and restarted on each flip.
    _guard_cpu() {
        local component="$1" path="$2" current_var="$3"
        local existing
        existing=$(_existing "$path")
        if [ -n "$existing" ]; then
            local kept
            kept=$(_max_cpu "$existing" "${!current_var}")
            if [ "$kept" != "${!current_var}" ]; then
                echo "  $component: keeping existing $existing (tier calculated ${!current_var})"
                eval "$current_var=\"$kept\""
            fi
        fi
    }

    echo "Fallback: usage-based unavailable, applying legacy memory guard..."
    _guard_memory "$METRICS_LABEL request" "${METRICS_RESOURCES_PATH}.requests.memory" PROMETHEUS_MEMORY_REQUEST
    _guard_memory "$METRICS_LABEL limit" "${METRICS_RESOURCES_PATH}.limits.memory" PROMETHEUS_MEMORY_LIMIT
    _guard_cpu "$METRICS_LABEL CPU request" "${METRICS_RESOURCES_PATH}.requests.cpu" PROMETHEUS_CPU_REQUEST
    _guard_cpu "$METRICS_LABEL CPU limit" "${METRICS_RESOURCES_PATH}.limits.cpu" PROMETHEUS_CPU_LIMIT
    _guard_memory "KSM request" '.prometheus["kube-state-metrics"].resources.requests.memory' KSM_MEMORY_REQUEST
    _guard_memory "KSM limit" '.prometheus["kube-state-metrics"].resources.limits.memory' KSM_MEMORY_LIMIT
    _guard_memory "OpenCost request" '.["prometheus-opencost-exporter"].opencost.exporter.resources.requests.memory' OPENCOST_MEMORY_REQUEST
    _guard_memory "OpenCost limit" '.["prometheus-opencost-exporter"].opencost.exporter.resources.limits.memory' OPENCOST_MEMORY_LIMIT
    _guard_memory "Agent request" '.["onelens-agent"].resources.requests.memory' ONELENS_MEMORY_REQUEST
    _guard_memory "Agent limit" '.["onelens-agent"].resources.limits.memory' ONELENS_MEMORY_LIMIT
fi

# OOM-looping metrics backend: it serves no usage data, so usage-based sizing can't raise
# it and the guard above only keeps its memory. The OOM retry after helm can't either:
# helm's --wait on the crash loop runs until the Job deadline is nearly reached, which
# leaves no time for a second upgrade, so every run upgraded at the same memory and the
# backend never came back. Raise it in this run's upgrade instead: 1.5x, capped at the
# memory cap and the node fit. The replacement pod starts with no OOM in its status, so
# this raises once per OOM. A customer override (applied below) still wins.
if [ "$USAGE_BASED_APPLIED" != "true" ] && printf '%s\n' "${OOM_KUBECTL:-}" | grep -qxF "$METRICS_COMPONENT"; then
    _oom_loop_cap=$(fit_cap_to_node "$_USAGE_CAP_PROM_MEM" "$NODE_FIT_MEM_MI")
    _oom_loop_mem=$(calculate_wal_oom_memory "$PROMETHEUS_MEMORY_LIMIT" "$_oom_loop_cap")
    if [ "$(_memory_to_mi "$_oom_loop_mem")" -gt "$(_memory_to_mi "$PROMETHEUS_MEMORY_LIMIT")" ] 2>/dev/null; then
        echo "$METRICS_LABEL OOM-killed with no usage data: raising memory $PROMETHEUS_MEMORY_LIMIT -> $_oom_loop_mem in this upgrade"
        PROMETHEUS_MEMORY_REQUEST="$_oom_loop_mem"; PROMETHEUS_MEMORY_LIMIT="$_oom_loop_mem"
    else
        echo "$METRICS_LABEL OOM-killed with no usage data: already at its memory cap ($PROMETHEUS_MEMORY_LIMIT, cap ${_oom_loop_cap}Mi)"
        _OOM_LOOP_AT_CAP=true
    fi
fi

# --- Prometheus WAL reset ---
# A Prometheus that dies replaying its write-ahead log can't start again: every start
# replays the same WAL and dies at the same point. Two ways in:
# - OOM-killed at its memory cap: nothing above can give it more memory.
# - Exiting with an error, not an OOM kill (a WAL it can't replay after an unclean stop,
#   a full volume): no memory raise helps, and the helm upgrade's wait on the crash loop
#   leaves no time to act after it, so every run used to end the same way.
# Delete the WAL and the head chunks, i.e. the data not yet written to blocks (a few
# hours, which the dead server wasn't serving anyway). The blocks, its history, stay.
# Only when the previous container's log shows it died replaying (or on a full volume),
# and at most once a day, so a server that also dies after starting can't loop through
# resets. VictoriaMetrics has no WAL replay, so this is Prometheus only.

# prometheus_died_in_wal_replay "$log" — true when a container log shows head-chunk or
# WAL replay and ends before the replay completed
prometheus_died_in_wal_replay() {
    grep -qE 'Replaying WAL|WAL segment loaded|WAL checkpoint loaded|memory mappable chunks' <<< "$1" || return 1
    ! grep -qE 'WAL replay completed|TSDB started|Server is ready to receive web requests' <<< "$1"
}

# prometheus_wal_reset_helps "$log" — true when a container log shows a failure that
# deleting the WAL fixes: it died replaying the WAL or head chunks, or its volume is full
prometheus_wal_reset_helps() {
    prometheus_died_in_wal_replay "$1" || grep -q 'no space left on device' <<< "$1"
}

# prometheus_error_loop_pod "$pods_json" — the pod whose prometheus-server keeps exiting
# with an error: not Ready, 3+ restarts, and its last run ended with a non-zero exit that
# isn't an OOM kill (OOM kills go through the memory raise above first)
prometheus_error_loop_pod() {
    echo "$1" | jq -r '
        [.items[] | select(any(.status.containerStatuses[]?; .name == "prometheus-server"
            and (.ready | not) and (.restartCount // 0) >= 3
            and (.lastState.terminated.exitCode // 0) != 0
            and .lastState.terminated.exitCode != 137
            and .lastState.terminated.reason != "OOMKilled"))
         | .metadata.name][0] // empty' 2>/dev/null || true
}

# prometheus_wal_reset_pod "$deployment_json" — the one-off pod that deletes wal/ and
# chunks_head/: the server's image, data volume (mount and subPath), placement and user
# (no pull secrets: OneLens images are pulled with the node's own access).
# Prints nothing when the data path isn't on a PersistentVolumeClaim.
prometheus_wal_reset_pod() {
    echo "$1" | jq -c '
        .spec.template.spec as $s
        | ([$s.containers[] | select(.name == "prometheus-server")][0]) as $c
        | ([$c.args[]? | select(startswith("--storage.tsdb.path=")) | ltrimstr("--storage.tsdb.path=")][0] // "/data") as $tsdb
        | ([$c.volumeMounts[]? | select((.mountPath | rtrimstr("/")) == ($tsdb | rtrimstr("/")))][0] // {}) as $m
        | ([$s.volumes[]? | select(.name == $m.name and .persistentVolumeClaim != null)][0]) as $v
        | if $c == null or $v == null then empty else
          {apiVersion: "v1", kind: "Pod",
           metadata: {name: "onelens-agent-prometheus-wal-reset",
                      labels: {"app.kubernetes.io/name": "onelens-agent-prometheus-wal-reset"}},
           spec: ({restartPolicy: "Never",
                   containers: [({name: "wal-reset", image: $c.image,
                                  command: ["sh", "-c", "cd \"$TSDB\" || exit 1; du -sk wal chunks_head 2>/dev/null; rm -rf wal chunks_head && echo WAL_RESET_DONE"],
                                  env: [{name: "TSDB", value: $tsdb}],
                                  volumeMounts: [$m],
                                  resources: {requests: {cpu: "10m", memory: "32Mi"}, limits: {cpu: "200m", memory: "128Mi"}}}
                                 + (if $c.securityContext then {securityContext: $c.securityContext} else {} end))],
                   volumes: [$v]}
                  + ($s | {nodeSelector, tolerations, affinity, securityContext}
                     | with_entries(select(.value != null))))}
          end' 2>/dev/null || true
}

# _wal_time_left "$budget_end" — true while the Job is short of budget_end seconds elapsed
# (always true without a budget)
_wal_time_left() {
    [ -z "$1" ] || [ "$(_job_elapsed)" -lt "$1" ] 2>/dev/null
}

# reset_prometheus_wal ["$budget_end"] — scale the server to 0, run the reset pod, scale the
# server back. Every wait also stops when the Job has run budget_end seconds, so the helm
# upgrade after it keeps its time. Returns 1 when the WAL wasn't deleted; the replica count
# is restored either way.
reset_prometheus_wal() {
    local budget_end="${1:-}"
    local ns=onelens-agent deploy=onelens-agent-prometheus-server pod=onelens-agent-prometheus-wal-reset
    local dep spec replicas selector phase="" logs i
    dep=$(kubectl get deployment "$deploy" -n "$ns" -o json 2>/dev/null) || { echo "  can't read deployment $deploy"; return 1; }
    replicas=$(echo "$dep" | jq -r '.spec.replicas // 1')
    selector=$(echo "$dep" | jq -r '.spec.selector.matchLabels // {} | to_entries | map("\(.key)=\(.value)") | join(",")')
    spec=$(prometheus_wal_reset_pod "$dep")
    if [ -z "$spec" ]; then echo "  the server's data path is not on a persistent volume"; return 1; fi
    if [ -z "$selector" ] || [ "$replicas" = "0" ]; then echo "  server has no pod selector or 0 replicas"; return 1; fi

    # Prometheus doesn't stop on SIGTERM while it replays its WAL, so a kill waits out the
    # server's 300s grace period. Shorten it BEFORE the scale-down: once the kubelet has
    # started the scale-down's 300s kill, a shorter grace period sent after it doesn't cut
    # it (a cluster's pod took ~5 min to go). A normal kill, not --force, so the volume is
    # unmounted before it moves. The delete after the scale-down covers a replacement the
    # deployment may have started in between.
    kubectl delete pods -n "$ns" -l "$selector" --grace-period=5 --wait=false >/dev/null 2>&1 || true
    kubectl scale deployment "$deploy" -n "$ns" --replicas=0 >/dev/null 2>&1 || { echo "  scale to 0 failed"; return 1; }
    kubectl delete pods -n "$ns" -l "$selector" --grace-period=5 --wait=false >/dev/null 2>&1 || true
    i=0
    while [ -n "$(kubectl get pods -n "$ns" -l "$selector" -o name 2>/dev/null)" ] && [ "$i" -lt 36 ] && _wal_time_left "$budget_end"; do
        sleep 5; i=$((i + 1))
    done
    if [ -n "$(kubectl get pods -n "$ns" -l "$selector" -o name 2>/dev/null)" ]; then
        echo "  server pod still present after $((i * 5))s:"
        kubectl get pods -n "$ns" -l "$selector" -o json 2>/dev/null | jq -r '.items[] | "    \(.metadata.name) node=\(.spec.nodeName // "-") deleting=\(.metadata.deletionTimestamp // "no") grace=\(.metadata.deletionGracePeriodSeconds // "-")s containers=\([.status.containerStatuses[]? | "\(.name):\(.state | keys[0])"] | join(","))"' 2>/dev/null || true
        kubectl scale deployment "$deploy" -n "$ns" --replicas="$replicas" >/dev/null 2>&1 || true
        return 1
    fi

    kubectl delete pod "$pod" -n "$ns" --ignore-not-found --wait=true --timeout=60s >/dev/null 2>&1 || true
    if echo "$spec" | kubectl create -n "$ns" -f - >/dev/null 2>&1; then
        i=0
        while [ "$i" -lt 48 ] && _wal_time_left "$budget_end"; do
            phase=$(kubectl get pod "$pod" -n "$ns" -o jsonpath='{.status.phase}' 2>/dev/null || true)
            case "$phase" in Succeeded|Failed) break ;; esac
            sleep 5; i=$((i + 1))
        done
        logs=$(kubectl logs "$pod" -n "$ns" 2>/dev/null || true)
        kubectl delete pod "$pod" -n "$ns" --ignore-not-found --wait=true --timeout=30s >/dev/null 2>&1 || true
    else
        logs="could not create pod $pod"
    fi
    kubectl scale deployment "$deploy" -n "$ns" --replicas="$replicas" >/dev/null 2>&1 || true

    if [ "$phase" = "Succeeded" ] && printf '%s\n' "$logs" | grep -q '^WAL_RESET_DONE$'; then
        printf '%s\n' "$logs" | grep -v '^WAL_RESET_DONE$' | sed 's/^/  removed (KiB): /'
        return 0
    fi
    echo "  reset pod ended '${phase:-not started}': $(printf '%s' "$logs" | tail -2 | tr '\n' ' ')"
    return 1
}

# --- Prometheus WAL reset: decision ---
if [ "$METRICS_BACKEND" = "prometheus" ]; then
    _wal_pods_json=$(kubectl get pods -n onelens-agent -o json 2>/dev/null || true)
    _wal_pod=""
    if [ "${_OOM_LOOP_AT_CAP:-false}" = "true" ]; then
        _wal_cause="OOM-killed at its memory cap"
        _wal_pod=$(echo "$_wal_pods_json" | jq -r '
            [.items[] | select(any(.status.containerStatuses[]?; .name == "prometheus-server"
                and (.lastState.terminated.reason == "OOMKilled" or .lastState.terminated.exitCode == 137)))
             | .metadata.name][0] // empty' 2>/dev/null || true)
    else
        _wal_cause="exited with an error"
        _wal_pod=$(prometheus_error_loop_pod "$_wal_pods_json")
        if [ -n "$_wal_pod" ]; then
            echo "Prometheus keeps exiting with an error: $(echo "$_wal_pods_json" | jq -r --arg p "$_wal_pod" '
                [.items[] | select(.metadata.name == $p) | .status.containerStatuses[]? | select(.name == "prometheus-server")][0]
                | "\($p) exit \(.lastState.terminated.exitCode) (\(.lastState.terminated.reason // "-")), \(.restartCount) restarts"' 2>/dev/null || echo "$_wal_pod")"
        fi
    fi
fi
if [ "$METRICS_BACKEND" = "prometheus" ] && { [ "${_OOM_LOOP_AT_CAP:-false}" = "true" ] || [ -n "${_wal_pod:-}" ]; }; then
    _wal_reset_age=$(kubectl get configmap onelens-agent-sizing-state -n onelens-agent -o json 2>/dev/null \
        | jq -r '.data["prometheus-server.last_wal_reset_at"] // empty | now - fromdateiso8601 | floor' 2>/dev/null || true)
    _wal_log=""
    if [ -n "$_wal_pod" ]; then
        _wal_log=$(kubectl logs "$_wal_pod" -n onelens-agent -c prometheus-server --previous --tail=200 2>/dev/null || true)
    fi
    if [[ "$_wal_reset_age" =~ ^[0-9]+$ ]] && [ "$_wal_reset_age" -lt 86400 ]; then
        echo "Prometheus WAL reset: skipped, the last one was $((_wal_reset_age / 3600))h ago (at most one a day)"
    elif ! prometheus_wal_reset_helps "$_wal_log"; then
        echo "Prometheus WAL reset: not needed (its last log doesn't show it died replaying the WAL or on a full volume)"
        if [ -n "$_wal_log" ]; then
            echo "  last log lines of ${_wal_pod}:"
            printf '%s\n' "$_wal_log" | tail -3 | cut -c1-250 | sed 's/^/    /'
        fi
    elif [[ "${JOB_DEADLINE:-}" =~ ^[0-9]+$ ]] && [ "$(_job_elapsed)" -gt $((JOB_DEADLINE - 540)) ] 2>/dev/null; then
        echo "Prometheus WAL reset: no time left in this Job; the next run does it"
    else
        if prometheus_died_in_wal_replay "$_wal_log"; then
            _wal_where=$(printf '%s\n' "$_wal_log" | grep 'WAL segment loaded' | tail -1 | grep -oE 'segment=[0-9]+ maxSegment=[0-9]+' || true)
            echo "Prometheus ${_wal_cause} while replaying its WAL${_wal_where:+ (died after $_wal_where)}"
        else
            echo "Prometheus ${_wal_cause}: no space left on its volume"
        fi
        echo "Prometheus WAL reset: deleting the WAL not yet written to blocks; the blocks (history) stay"
        # The reset may use the Job's time up to 240s before its deadline (helm's minimum
        # wait plus its reserve); it needs at least 300s, checked above
        _wal_budget_end=""
        [[ "${JOB_DEADLINE:-}" =~ ^[0-9]+$ ]] && _wal_budget_end=$((JOB_DEADLINE - 240))
        if reset_prometheus_wal "$_wal_budget_end"; then
            kubectl patch configmap onelens-agent-sizing-state -n onelens-agent --type merge \
                -p "{\"data\":{\"prometheus-server.last_wal_reset_at\":\"$(date -u +%Y-%m-%dT%H:%M:%SZ)\"}}" >/dev/null 2>&1 || true
            echo "Prometheus WAL reset: done"
        else
            echo "Prometheus WAL reset: failed; the next run retries"
        fi
    fi
fi

# --- Customer overrides (deployer chart value agentOverrides) ---
# The deployer chart renders the customer's agentOverrides into ConfigMap
# onelens-agent-overrides, one key per setting:
#   images.<name>                                     repository only; the tag still comes from globalvalues.yaml
#   resources.<component>.<requests|limits>.<cpu|memory>
# Without this, every run rebuilt values from globalvalues.yaml and sizing, so a
# customer's mirrored images and memory settings were undone within 5 minutes.
# They are applied exactly as given, after all sizing above, so tier, usage-based, OOM
# and guard logic can't change them; pod remediation and the retry loop leave them
# alone too. An invalid entry is reported and skipped, and OneLens keeps managing that
# setting. The outcome is written to ConfigMap onelens-agent-overrides-status.
OVERRIDE_IMAGE_NAMES="agent prometheus configReloader pushgateway kubeStateMetrics opencost victoriaMetrics"
OVERRIDE_RESOURCE_COMPONENTS="prometheus agent opencost kubeStateMetrics pushgateway"

# _override_quantity "$value" cpu|memory — millicores or bytes; empty unless the value is
# a positive Kubernetes quantity
_override_quantity() {
    awk -v v="$1" -v r="$2" 'BEGIN {
        if (r == "cpu") {
            if (v !~ /^[0-9]+(\.[0-9]+)?m?$/) exit
            n = (v ~ /m$/) ? v + 0 : (v + 0) * 1000
        } else {
            if (v !~ /^[0-9]+(\.[0-9]+)?(Ki|Mi|Gi|Ti|k|M|G|T)?$/) exit
            u = v; sub(/^[0-9.]+/, "", u)
            f["Ki"] = 1024; f["Mi"] = 1048576; f["Gi"] = 1073741824; f["Ti"] = 1099511627776
            f["k"] = 1e3; f["M"] = 1e6; f["G"] = 1e9; f["T"] = 1e12; f[""] = 1
            n = (v + 0) * f[u]
        }
        if (n >= 1) printf "%.0f", n
    }'
}

# _override_check "$key" "$value" — prints why an entry is invalid; prints nothing when valid
_override_check() {
    local key="$1" value="$2" res
    case "$key" in
        images.*)
            if ! echo " $OVERRIDE_IMAGE_NAMES " | grep -qF " ${key#images.} "; then
                echo "unknown image (supported: $OVERRIDE_IMAGE_NAMES)"
            elif ! echo "$value" | grep -Eq '^[A-Za-z0-9.-]+(:[0-9]+)?(/[a-z0-9]+([._-]+[a-z0-9]+)*)+$'; then
                echo "not an image repository; give registry/path/name without a tag or digest"
            fi
            ;;
        resources.*)
            res="${key##*.}"
            if ! echo "$key" | grep -Eq "^resources\.($(echo $OVERRIDE_RESOURCE_COMPONENTS | tr ' ' '|'))\.(requests|limits)\.(cpu|memory)$"; then
                echo "unknown setting (supported: resources.<$(echo $OVERRIDE_RESOURCE_COMPONENTS | tr ' ' '|')>.<requests|limits>.<cpu|memory>)"
            elif [ -z "$(_override_quantity "$value" "$res")" ]; then
                if [ "$res" = "cpu" ]; then echo "not a CPU quantity (e.g. 500m or 2)"; else echo "not a memory quantity (e.g. 512Mi or 24Gi)"; fi
            fi
            ;;
        *)
            echo "unknown setting"
            ;;
    esac
}

# _override_get "$key" — the accepted override value, or nothing
_override_get() {
    echo "$OVERRIDES_ACCEPTED" | jq -r --arg k "$1" '.[$k] // empty' 2>/dev/null
}

# _override_var_prefix "$component" — the sizing variable prefix for an override component
_override_var_prefix() {
    case "$1" in
        prometheus) echo PROMETHEUS ;;
        agent) echo ONELENS ;;
        opencost) echo OPENCOST ;;
        kubeStateMetrics) echo KSM ;;
        pushgateway) echo PROMETHEUS_PUSHGATEWAY ;;
    esac
}

# _override_holds "$deployment_or_container" cpu|memory — true when the customer set that
# resource's request or limit. Every bump sets request and limit together, so it would
# change an override either way; callers skip the bump instead.
_override_holds() {
    local comp
    case "${1#onelens-agent-}" in
        prometheus-server|victoriametrics) comp=prometheus ;;
        kube-state-metrics) comp=kubeStateMetrics ;;
        prometheus-opencost-exporter) comp=opencost ;;
        prometheus-pushgateway) comp=pushgateway ;;
        onelens-agent) comp=agent ;;
        *) return 1 ;;
    esac
    [ -n "$(_override_get "resources.$comp.requests.$2")$(_override_get "resources.$comp.limits.$2")" ]
}

# apply_customer_overrides "$configmap_data_json"
# Sets OVERRIDES_ACCEPTED, the sizing variables, OVERRIDE_IMAGE_FLAGS (appended to the
# helm command after the air-gapped image settings, so they win), OVERRIDES_REPORT and
# OVERRIDES_REJECTED.
apply_customer_overrides() {
    local data="$1" key value reason comp res up prefix req lim cur_req cur_lim name repo
    OVERRIDES_ACCEPTED="{}"; OVERRIDES_REPORT=""; OVERRIDES_REJECTED=""; OVERRIDE_IMAGE_FLAGS=""
    if [ -z "$data" ] || [ "$data" = "{}" ] || [ "$data" = "null" ]; then
        return 0
    fi

    while IFS=$'\t' read -r key value; do
        [ -n "$key" ] || continue
        reason=$(_override_check "$key" "$value")
        if [ -n "$reason" ]; then
            OVERRIDES_REJECTED="${OVERRIDES_REJECTED}${key}=${value}: ${reason}"$'\n'
        else
            OVERRIDES_ACCEPTED=$(echo "$OVERRIDES_ACCEPTED" | jq -c --arg k "$key" --arg v "$value" '. + {($k): $v}')
        fi
    done <<EOF
$(echo "$data" | jq -r 'to_entries[] | "\(.key)\t\(.value)"' 2>/dev/null)
EOF

    for comp in $OVERRIDE_RESOURCE_COMPONENTS; do
        prefix=$(_override_var_prefix "$comp")
        for res in cpu memory; do
            req=$(_override_get "resources.$comp.requests.$res")
            lim=$(_override_get "resources.$comp.limits.$res")
            [ -n "$req$lim" ] || continue
            up=$(echo "$res" | tr '[:lower:]' '[:upper:]')
            cur_req="${prefix}_${up}_REQUEST"; cur_req="${!cur_req}"
            cur_lim="${prefix}_${up}_LIMIT"; cur_lim="${!cur_lim}"
            if [ -n "$req" ] && [ -n "$lim" ] && \
               [ "$(_override_quantity "$req" "$res")" -gt "$(_override_quantity "$lim" "$res")" ]; then
                OVERRIDES_REJECTED="${OVERRIDES_REJECTED}resources.$comp.requests.$res=$req, resources.$comp.limits.$res=$lim: the request is above the limit"$'\n'
                OVERRIDES_ACCEPTED=$(echo "$OVERRIDES_ACCEPTED" | jq -c \
                    --arg a "resources.$comp.requests.$res" --arg b "resources.$comp.limits.$res" 'del(.[$a], .[$b])')
                continue
            fi
            # Only a limit given: the request matches it, as Kubernetes does for a container
            # with only a limit. Keeping OneLens's request doesn't hold: the next run's
            # sizing starts from the release's values, which carry this limit, and sets
            # request = limit, so the request drifted up to the limit one run later.
            if [ -z "$req" ]; then
                req="$lim"
            fi
            # Only a request given: OneLens keeps the limit, raised to the request if needed
            if [ -z "$lim" ]; then
                lim="$cur_lim"
                if [ -z "$lim" ] || [ "$(_override_quantity "$req" "$res")" -gt "$(_override_quantity "$lim" "$res")" ] 2>/dev/null; then
                    lim="$req"
                fi
            fi
            OVERRIDES_REPORT="${OVERRIDES_REPORT}${comp} ${res}: request ${req}, limit ${lim} (sizing would have set ${cur_req:-none} / ${cur_lim:-none})"$'\n'
            printf -v "${prefix}_${up}_REQUEST" '%s' "$req"
            printf -v "${prefix}_${up}_LIMIT" '%s' "$lim"
        done
    done

    for name in $OVERRIDE_IMAGE_NAMES; do
        repo=$(_override_get "images.$name")
        [ -n "$repo" ] || continue
        case "$name" in
            agent) OVERRIDE_IMAGE_FLAGS="$OVERRIDE_IMAGE_FLAGS --set onelens-agent.image.repository=$repo" ;;
            prometheus) OVERRIDE_IMAGE_FLAGS="$OVERRIDE_IMAGE_FLAGS --set prometheus.server.image.repository=$repo" ;;
            configReloader) OVERRIDE_IMAGE_FLAGS="$OVERRIDE_IMAGE_FLAGS --set prometheus.configmapReload.prometheus.image.repository=$repo" ;;
            pushgateway) OVERRIDE_IMAGE_FLAGS="$OVERRIDE_IMAGE_FLAGS --set prometheus.prometheus-pushgateway.image.repository=$repo" ;;
            victoriaMetrics) OVERRIDE_IMAGE_FLAGS="$OVERRIDE_IMAGE_FLAGS --set onelens-agent.victoriaMetrics.image.repository=$repo" ;;
            # These two charts build the image as {registry}/{repository}:{tag}
            kubeStateMetrics) OVERRIDE_IMAGE_FLAGS="$OVERRIDE_IMAGE_FLAGS --set prometheus.kube-state-metrics.image.registry=${repo%/*} --set prometheus.kube-state-metrics.image.repository=${repo##*/}" ;;
            opencost) OVERRIDE_IMAGE_FLAGS="$OVERRIDE_IMAGE_FLAGS --set prometheus-opencost-exporter.opencost.exporter.image.registry=${repo%/*} --set prometheus-opencost-exporter.opencost.exporter.image.repository=${repo##*/}" ;;
        esac
        OVERRIDES_REPORT="${OVERRIDES_REPORT}${name} image: ${repo} (tag from OneLens)"$'\n'
    done

    echo ""
    echo "=== CUSTOMER OVERRIDES (onelens-agent-overrides) ==="
    if [ -n "$OVERRIDES_REPORT" ]; then printf '%s' "$OVERRIDES_REPORT" | sed 's/^/  Applied: /'; fi
    if [ -n "$OVERRIDES_REJECTED" ]; then printf '%s' "$OVERRIDES_REJECTED" | sed 's/^/  REJECTED (OneLens keeps managing it): /'; fi
    return 0
}

# A transient read error must not be treated as "no overrides": this run would then put
# back OneLens's values and undo the customer's settings. Stop and let the next run
# (5 minutes) try again. Forbidden is not transient: an updater that can't read
# ConfigMaps in its own namespace (broken RBAC from an old deployer) can't have working
# overrides, and stopping would end every run on that cluster, so carry on without them.
OVERRIDES_DATA="{}"
_overrides_out=$(kubectl get configmap onelens-agent-overrides -n onelens-agent -o json 2>&1)
if [ $? -eq 0 ]; then
    OVERRIDES_DATA=$(echo "$_overrides_out" | jq -cS '.data // {}' 2>/dev/null || echo "{}")
elif echo "$_overrides_out" | grep -q 'Forbidden'; then
    echo "WARNING: not allowed to read ConfigMap onelens-agent-overrides; continuing without customer overrides"
elif ! echo "$_overrides_out" | grep -q 'NotFound'; then
    echo "ERROR: could not read ConfigMap onelens-agent-overrides: $_overrides_out"
    echo "Stopping before helm upgrade so the customer's overrides are not undone. Next run retries."
    exit 1
fi
# Same hash as entrypoint.sh's healthcheck computes, so it can tell when overrides changed
OVERRIDES_HASH=$(printf '%s' "$OVERRIDES_DATA" | sha256sum | awk '{print $1}')
apply_customer_overrides "$OVERRIDES_DATA"

# Check for existing bound PVC to preserve data across upgrades
EXISTING_CLAIM_FLAG=""
PVC_NAME="onelens-agent-prometheus-server"
if kubectl get pvc "$PVC_NAME" -n onelens-agent &>/dev/null; then
    PVC_STATUS=$(kubectl get pvc "$PVC_NAME" -n onelens-agent -o jsonpath='{.status.phase}' 2>/dev/null || true)
    if [ "$PVC_STATUS" = "Bound" ]; then
        echo "Found existing Bound PVC '$PVC_NAME' — reusing to preserve prometheus data."
        EXISTING_CLAIM_FLAG="--set prometheus.server.persistentVolume.existingClaim=$PVC_NAME"
    fi
fi

# --- Chart version (computed early — needed by both chart source and helm upgrade) ---
# PATCHING_VERSION is exported by entrypoint.sh from the API response.
# normalize_chart_version strips v/release/ prefix to get a clean semver for --version.
CHART_VERSION=""
if [ -n "${PATCHING_VERSION:-}" ]; then
    CHART_VERSION=$(normalize_chart_version "$PATCHING_VERSION" 2>/dev/null || echo "")
fi

# --- Chart source ---
if [ -n "$REGISTRY_URL" ]; then
    # Air-gapped: try the chart bundled in the deployer image first (new images),
    # then fall back to ConfigMap (old images that pre-date the bundled chart).
    _CHART_FILE=$(ls /charts/onelens-agent-*.tgz 2>/dev/null | head -1)
    if [ -n "$_CHART_FILE" ]; then
        _CHART_EMBEDDED_VERSION=$(tar xzf "$_CHART_FILE" -O onelens-agent/Chart.yaml 2>/dev/null | grep '^version:' | awk '{print $2}')
        echo "Air-gapped mode: using bundled chart v$_CHART_EMBEDDED_VERSION ($(du -h "$_CHART_FILE" | awk '{print $1}'))"
        if [ -n "$CHART_VERSION" ] && [ "$CHART_VERSION" != "$_CHART_EMBEDDED_VERSION" ]; then
            echo "Skipping helm upgrade — bundled chart is v$_CHART_EMBEDDED_VERSION but target is $CHART_VERSION"
            echo "  To upgrade: re-run the migration script with --version $CHART_VERSION,"
            echo "  then update the deployer: helm upgrade <deployer-release> oci://<registry>/charts/onelensdeployer"
            echo "  All other remediation (pod health, OOM recovery, resource sizing) will still run."
            SKIP_HELM_UPGRADE=true
        fi
        CHART_SOURCE="$_CHART_FILE"
    elif _cm_err=$(kubectl get configmap onelens-agent-chart -n onelens-agent -o name 2>&1); then
        # Backward compat: older deployer images don't have /charts/ but may have a ConfigMap.
        echo "Air-gapped mode: reading chart from ConfigMap onelens-agent-chart"
        kubectl get configmap onelens-agent-chart -n onelens-agent \
            -o go-template='{{index .binaryData "chart.tgz"}}' | base64 -d > /tmp/onelens-agent-chart.tgz
        if [ ! -s /tmp/onelens-agent-chart.tgz ]; then
            echo "ERROR: Failed to extract chart from ConfigMap onelens-agent-chart."
            exit 1
        fi
        _CHART_CM_VERSION=$(tar xzf /tmp/onelens-agent-chart.tgz -O onelens-agent/Chart.yaml 2>/dev/null | grep '^version:' | awk '{print $2}')
        echo "Chart from ConfigMap: version $_CHART_CM_VERSION ($(du -h /tmp/onelens-agent-chart.tgz | awk '{print $1}'))"
        if [ -n "$CHART_VERSION" ] && [ "$CHART_VERSION" != "$_CHART_CM_VERSION" ]; then
            echo "Skipping helm upgrade — ConfigMap has chart version $_CHART_CM_VERSION but target is $CHART_VERSION"
            SKIP_HELM_UPGRADE=true
        fi
        CHART_SOURCE="/tmp/onelens-agent-chart.tgz"
    else
        # Distinguish RBAC errors from "not found" to give actionable guidance.
        if echo "$_cm_err" | grep -qi "forbidden\|unauthorized"; then
            echo "ERROR: Permission denied reading ConfigMap onelens-agent-chart."
            echo "  Cause: The deployer pod's service account cannot read configmaps in namespace onelens-agent."
            echo "  Fix:   Ensure the onelensdeployer Role grants get/list on configmaps (this is included by default)."
            echo "         If you customized RBAC, add: resources: [\"configmaps\"] verbs: [\"get\",\"list\"]"
            echo "  Detail: $_cm_err"
        else
            echo "ERROR: No chart available in air-gapped mode."
            echo "  No bundled chart in /charts/ and no ConfigMap onelens-agent-chart."
            echo "  Fix: Upgrade the deployer image by re-running the migration script,"
            echo "  then update the deployer: helm upgrade <deployer-release> oci://<registry>/charts/onelensdeployer"
        fi
        exit 1
    fi
else
    helm repo add onelens https://astuto-ai.github.io/onelens-installation-scripts >/dev/null 2>&1
    helm repo update >/dev/null 2>&1
    CHART_SOURCE="onelens/onelens-agent"
fi

if [ "$_PV_NEEDS_MANUAL_FIX" = "true" ]; then
    echo "Skipping helm upgrade — $METRICS_LABEL PV requires manual recovery first."
    echo "After manual recovery, re-run patching to apply resource updates."
    exit 1
fi

# Phase 5.9: Recover stuck helm release
# If a previous run was killed mid-upgrade (pod OOM, activeDeadlineSeconds, etc.),
# the release gets stuck in pending-upgrade or pending-rollback. Subsequent helm
# upgrade calls fail with "another operation (install/upgrade/rollback) is in progress".
# Fix: rollback to the last successful revision before attempting upgrade.
RELEASE_STATUS=$(helm status onelens-agent -n onelens-agent -o json 2>/dev/null | jq -r '.info.status' || true)
# Note: SKIP_HELM_UPGRADE may already be true (set earlier if identity values are missing).
# Don't reset it here — only set to true, never back to false.
if [ "$RELEASE_STATUS" = "pending-upgrade" ] || [ "$RELEASE_STATUS" = "pending-rollback" ] || [ "$RELEASE_STATUS" = "pending-install" ]; then
    echo "Helm release stuck in '$RELEASE_STATUS' — rolling back to last successful revision..."
    LAST_GOOD_REV=$(helm history onelens-agent -n onelens-agent -o json 2>/dev/null \
        | jq -r '[.[] | select(.status == "deployed" or .status == "superseded")] | last | .revision' || true)
    if [ -n "$LAST_GOOD_REV" ] && [ "$LAST_GOOD_REV" != "null" ]; then
        _rollback_err=$(helm rollback onelens-agent "$LAST_GOOD_REV" -n onelens-agent --timeout=3m 2>&1)
        _rollback_exit=$?
        if [ $_rollback_exit -eq 0 ]; then
            echo "Rolled back to revision $LAST_GOOD_REV"
        else
            echo "WARNING: Rollback failed (exit $_rollback_exit): $_rollback_err"
            # If rollback failed due to RBAC (forbidden), skip helm upgrade entirely.
            # The deployer SA can't write to the namespace — helm upgrade will also fail.
            # Continue to healthcheck/diagnostics so we still get patching_logs.
            if echo "$_rollback_err" | grep -qiE 'forbidden|cannot .* resource'; then
                echo "RBAC ERROR: Deployer SA cannot write to onelens-agent namespace."
                echo "The RoleBinding may be broken (common on clusters upgraded from v1.x deployer)."
                echo "Fix: customer must upgrade the deployer chart as cluster admin to restore RBAC permissions."
                echo "Skipping helm upgrade — continuing with diagnostics only."
                SKIP_HELM_UPGRADE=true
            fi
        fi
    else
        echo "WARNING: No previous successful revision found — attempting upgrade anyway"
    fi
fi

WAL_OOM_APPLIED=false
UPGRADE_FAILED=false
_UPGRADE_RETRIES=0
_MAX_UPGRADE_RETRIES=3

# ═══════════════════════════════════════════════════════════════════════════
# Pod failure detection and remediation functions
# ═══════════════════════════════════════════════════════════════════════════
# Used by both the helm-upgrade retry loop (normal path) and the kubectl-patch
# path (air-gapped/RBAC-blocked). Defined here — before the SKIP_HELM_UPGRADE
# branch — so both paths can call them.

# _detect_pod_failure — check if any onelens pod is failing after upgrade.
# Scans all pods. Returns 0 (true) if a failing pod is found.
# Sets: _FAIL_POD, _FAIL_COMPONENT, _FAIL_REASON ("oom", "cpu_starved", or "other"), _FAIL_DIAG
_detect_pod_failure() {
    _FAIL_POD=""
    _FAIL_COMPONENT=""
    _FAIL_REASON=""
    _FAIL_DIAG=""

    local pods_raw
    pods_raw=$(kubectl get pods -n onelens-agent --no-headers 2>/dev/null \
        | grep -vE 'Completed|Running' || true)
    # Also check Running pods that are NOT fully Ready.
    # A Running+Ready pod has recovered from any transient issue — skip it.
    # A Running but not Ready pod may be crash-looping (restarts >= 2) or
    # CPU-starved (restarts < 2, can't pass readiness probe).
    pods_raw="$pods_raw
$(kubectl get pods -n onelens-agent --no-headers 2>/dev/null \
    | awk '$3 == "Running" {split($2,a,"/"); if(a[1]!=a[2]) print}' || true)"

    if [ -z "$(echo "$pods_raw" | tr -d '[:space:]')" ]; then return 1; fi

    # Check Prometheus readiness first — OpenCost depends on it
    local _prom_ready=false
    local _prom_pod_check
    _prom_pod_check=$(kubectl get pods -n onelens-agent --no-headers 2>/dev/null \
        | awk -v p="$METRICS_COMPONENT" '$1 ~ p {print $2, $3; exit}' || true)
    if echo "$_prom_pod_check" | grep -q 'Running' && echo "$_prom_pod_check" | grep -qE '^2/2|^1/1'; then
        _prom_ready=true
    fi

    # Check each component in dependency order
    local component
    for component in "$METRICS_COMPONENT" kube-state-metrics prometheus-opencost-exporter prometheus-pushgateway; do
        # Skip OpenCost if Prometheus is not ready — OpenCost depends on Prometheus
        if [ "$component" = "prometheus-opencost-exporter" ] && [ "$_prom_ready" != "true" ]; then
            continue
        fi

        local pod_name pod_status container_name restart_count term_reason pod_logs events

        pod_name=$(echo "$pods_raw" | awk -v p="$component" '$1 ~ p {print $1; exit}' || true)
        if [ -z "$pod_name" ]; then continue; fi

        pod_status=$(kubectl get pod "$pod_name" -n onelens-agent \
            -o jsonpath='{.status.phase}' 2>/dev/null || true)
        # Resolve container name — sidecar injectors (Dynatrace, Istio) may insert
        # containers, so we match by name. Try the short component name first (chart
        # default), then the full deployment name (onelens-agent-<component>).
        container_name=$(kubectl get pod "$pod_name" -n onelens-agent \
            -o jsonpath="{.spec.containers[?(@.name==\"$component\")].name}" 2>/dev/null || true)
        if [ -z "$container_name" ]; then
            local deploy_name
            deploy_name=$(echo "$pod_name" | sed 's/-[a-z0-9]*-[a-z0-9]*$//')
            container_name=$(kubectl get pod "$pod_name" -n onelens-agent \
                -o jsonpath="{.spec.containers[?(@.name==\"$deploy_name\")].name}" 2>/dev/null || true)
        fi
        : "${container_name:=$component}"
        restart_count=$(kubectl get pod "$pod_name" -n onelens-agent \
            -o jsonpath="{.status.containerStatuses[?(@.name==\"$container_name\")].restartCount}" 2>/dev/null || true)
        : "${restart_count:=0}"
        term_reason=$(kubectl get pod "$pod_name" -n onelens-agent \
            -o jsonpath="{.status.containerStatuses[?(@.name==\"$container_name\")].state.terminated.reason}" 2>/dev/null || true)
        if [ -z "$term_reason" ]; then
            term_reason=$(kubectl get pod "$pod_name" -n onelens-agent \
                -o jsonpath="{.status.containerStatuses[?(@.name==\"$container_name\")].lastState.terminated.reason}" 2>/dev/null || true)
        fi

        # Skip pods that are Running with low restarts — but only if fully Ready.
        # OpenCost specifically needs ≥100m CPU for startup; if downsized below that it
        # becomes Running+NotReady and can't self-heal (near-zero usage reinforces low CPU).
        if [ "$pod_status" = "Running" ] && [ "$restart_count" -lt 2 ] 2>/dev/null; then
            if [ "$component" = "prometheus-opencost-exporter" ] && _is_pod_not_ready "$component"; then
                local oc_cpu
                oc_cpu=$(kubectl get pod "$pod_name" -n onelens-agent \
                    -o jsonpath="{.spec.containers[?(@.name==\"$container_name\")].resources.limits.cpu}" 2>/dev/null || true)
                local oc_mc=$(_cpu_to_millicores "$oc_cpu")
                if [ "$oc_mc" -lt 100 ] 2>/dev/null; then
                    _FAIL_POD="$pod_name"
                    _FAIL_COMPONENT="$component"
                    _FAIL_REASON="cpu_starved"
                    _FAIL_DIAG="pod=$pod_name component=$component cpu=$oc_cpu restarts=$restart_count reason=Running+NotReady (OpenCost CPU < 100m)"
                    return 0
                fi
            fi
            continue
        fi

        events=$(kubectl get events -n onelens-agent --field-selector "involvedObject.name=$pod_name" --no-headers 2>/dev/null | tail -5 || true)
        pod_logs=$(kubectl logs "$pod_name" -n onelens-agent -c "$container_name" --previous --tail=30 2>/dev/null || \
            kubectl logs "$pod_name" -n onelens-agent -c "$container_name" --tail=30 2>/dev/null || true)

        _FAIL_POD="$pod_name"
        _FAIL_COMPONENT="$component"

        # Classify failure
        if echo "$events" | grep -qiE 'FailedScheduling.*PersistentVolume.*node affinity'; then
            _FAIL_REASON="other"
            _FAIL_DIAG="pod=$pod_name component=$component reason=PV_AZ_MISMATCH (PV is AZ-locked but no nodes available in that AZ. Customer must ensure node capacity in the PV's availability zone, or reinstall with multi-AZ storage: EFS for AWS, Azure Files for Azure)"
        elif echo "$events" | grep -qiE 'FailedScheduling.*Insufficient'; then
            _FAIL_REASON="other"
            _FAIL_DIAG="pod=$pod_name component=$component reason=FailedScheduling (node can't fit resource request)"
        elif [ "$term_reason" = "OOMKilled" ] || echo "$pod_logs" | grep -qiE 'out of memory|cannot allocate memory|MemoryError' 2>/dev/null; then
            _FAIL_REASON="oom"
            _FAIL_DIAG="pod=$pod_name component=$component restarts=$restart_count reason=OOMKilled"
        elif echo "$pod_logs" | grep -qiE 'wal|replay|checkpoint' 2>/dev/null && [ "$restart_count" -ge 2 ] 2>/dev/null; then
            _FAIL_REASON="oom"
            _FAIL_DIAG="pod=$pod_name component=$component restarts=$restart_count reason=crash_during_wal_replay"
        else
            _FAIL_REASON="other"
            local snippet
            snippet=$(echo "$pod_logs" | tail -3 | tr '\n' ' ' | cut -c1-150)
            _FAIL_DIAG="pod=$pod_name component=$component restarts=$restart_count reason=$term_reason logs=$snippet"
        fi

        return 0  # Found a failing pod
    done

    return 1  # No failing pods
}

# _bump_component_memory — bump memory for a failing component.
# Prometheus/KSM/OpenCost: 1.5x (heavy workloads). Pushgateway: 1.25x (lightweight).
# Returns "old_mem new_mem --set flags" for helm retry.
_bump_component_memory() {
    local component="$1"
    local old_mem new_mem cap set_flags=""

    case "$component" in
        prometheus-server)
            old_mem="$PROMETHEUS_MEMORY_LIMIT"
            cap=$(fit_cap_to_node "$_USAGE_CAP_PROM_MEM" "$NODE_FIT_MEM_MI")
            new_mem=$(calculate_wal_oom_memory "$old_mem" "$cap")  # 1.5x
            PROMETHEUS_MEMORY_REQUEST="$new_mem"; PROMETHEUS_MEMORY_LIMIT="$new_mem"
            set_flags="--set prometheus.server.resources.requests.memory=\"$new_mem\" --set prometheus.server.resources.limits.memory=\"$new_mem\""
            ;;
        victoriametrics)
            # Shares PROMETHEUS_MEMORY_* with the Prometheus server (the helm VM branch
            # reads them), so later --set flags in the same upgrade stay consistent.
            old_mem="$PROMETHEUS_MEMORY_LIMIT"
            cap=$(fit_cap_to_node "$_USAGE_CAP_PROM_MEM" "$NODE_FIT_MEM_MI")
            new_mem=$(calculate_wal_oom_memory "$old_mem" "$cap")  # 1.5x
            PROMETHEUS_MEMORY_REQUEST="$new_mem"; PROMETHEUS_MEMORY_LIMIT="$new_mem"
            set_flags="--set onelens-agent.victoriaMetrics.resources.requests.memory=\"$new_mem\" --set onelens-agent.victoriaMetrics.resources.limits.memory=\"$new_mem\""
            ;;
        kube-state-metrics)
            old_mem="$KSM_MEMORY_LIMIT"
            cap=$(fit_cap_to_node "$_USAGE_CAP_KSM_MEM" "$NODE_FIT_MEM_MI")
            new_mem=$(calculate_wal_oom_memory "$old_mem" "$cap")  # 1.5x
            KSM_MEMORY_REQUEST="$new_mem"; KSM_MEMORY_LIMIT="$new_mem"
            set_flags="--set prometheus.kube-state-metrics.resources.requests.memory=\"$new_mem\" --set prometheus.kube-state-metrics.resources.limits.memory=\"$new_mem\""
            ;;
        prometheus-opencost-exporter)
            old_mem="$OPENCOST_MEMORY_LIMIT"
            cap=$(fit_cap_to_node "$_USAGE_CAP_OPENCOST_MEM" "$NODE_FIT_MEM_MI")
            new_mem=$(calculate_wal_oom_memory "$old_mem" "$cap")  # 1.5x
            OPENCOST_MEMORY_REQUEST="$new_mem"; OPENCOST_MEMORY_LIMIT="$new_mem"
            set_flags="--set prometheus-opencost-exporter.opencost.exporter.resources.requests.memory=\"$new_mem\" --set prometheus-opencost-exporter.opencost.exporter.resources.limits.memory=\"$new_mem\""
            ;;
        prometheus-pushgateway)
            old_mem="$PROMETHEUS_PUSHGATEWAY_MEMORY_LIMIT"
            new_mem=$(apply_memory_multiplier "$old_mem" 1.25)  # 1.25x — lightweight
            local new_mi=$(_memory_to_mi "$new_mem")
            if [ "$new_mi" -gt 256 ] 2>/dev/null; then new_mem="256Mi"; fi
            PROMETHEUS_PUSHGATEWAY_MEMORY_REQUEST="$new_mem"; PROMETHEUS_PUSHGATEWAY_MEMORY_LIMIT="$new_mem"
            set_flags="--set prometheus.prometheus-pushgateway.resources.requests.memory=\"$new_mem\" --set prometheus.prometheus-pushgateway.resources.limits.memory=\"$new_mem\""
            ;;
    esac

    echo "$old_mem $new_mem $set_flags"
}

# _bump_component_cpu — restore OpenCost CPU to 100m (startup minimum).
# Only handles prometheus-opencost-exporter. Returns "old_cpu new_cpu --set flags" for helm retry.
_bump_component_cpu() {
    local component="$1"
    local old_cpu new_cpu="100m" set_flags=""

    if [ "$component" != "prometheus-opencost-exporter" ]; then
        echo ""
        return
    fi

    old_cpu="$OPENCOST_CPU_LIMIT"
    OPENCOST_CPU_REQUEST="$new_cpu"; OPENCOST_CPU_LIMIT="$new_cpu"
    set_flags="--set prometheus-opencost-exporter.opencost.exporter.resources.requests.cpu=\"$new_cpu\" --set prometheus-opencost-exporter.opencost.exporter.resources.limits.cpu=\"$new_cpu\""

    echo "$old_cpu $new_cpu $set_flags"
}

# ═══════════════════════════════════════════════════════════════════════════
# Pod Remediation Module (v2.1.33+)
# ═══════════════════════════════════════════════════════════════════════════
# Intelligently remediate stuck OneLens pods: OOMKilled, transient crashes,
# scheduling failures. Prevents infinite loops with 30-min cooldown per pod.
# All actions logged to stdout (visible to customer via patching_logs).

# --- STATE TRACKING (ConfigMap-based) ---
# Prevents infinite remediation loops by tracking last remediation time per pod

_get_remediation_state() {
    local pod_name="$1"
    local state_key="${pod_name}.last_remediation_at"

    kubectl get configmap onelens-agent-remediation-state -n onelens-agent \
        -o jsonpath="{.data['${state_key}']}" 2>/dev/null || echo ""
}

_set_remediation_state() {
    local pod_name="$1"
    local state_key="${pod_name}.last_remediation_at"
    local now_ts=$(date -u +"%Y-%m-%dT%H:%M:%SZ")

    # Ensure ConfigMap exists
    kubectl get configmap onelens-agent-remediation-state -n onelens-agent >/dev/null 2>&1 || \
        kubectl create configmap onelens-agent-remediation-state -n onelens-agent 2>/dev/null || true

    # Update timestamp
    kubectl patch configmap onelens-agent-remediation-state -n onelens-agent --type merge \
        -p "{\"data\":{\"${state_key}\":\"${now_ts}\"}}" 2>/dev/null || true
}

_can_remediate() {
    local pod_name="$1"
    local cooldown_mins="${2:-30}"  # Default 30 min cooldown

    local last_remediation=$(_get_remediation_state "$pod_name")
    if [ -z "$last_remediation" ]; then
        return 0  # Never remediated, can try
    fi

    # Check if cooldown passed (portable date command with fallbacks for GNU and BSD)
    local last_secs=$(
        date -d "$last_remediation" +%s 2>/dev/null || \
        date -juf "%Y-%m-%dT%H:%M:%SZ" "$last_remediation" +%s 2>/dev/null || \
        echo 0
    )
    local now_secs=$(date +%s)
    local secs_since=$((now_secs - last_secs))
    local cooldown_secs=$((cooldown_mins * 60))

    if [ $secs_since -ge $cooldown_secs ]; then
        return 0  # Cooldown passed
    fi

    return 1  # Still in cooldown
}

# --- POD FAILURE CLASSIFICATION ---

_get_pod_failure_reason() {
    local pod_name="$1"

    # Sidecar-safe failure classification. Use jsonpath predicates to find
    # ANY container that is terminated or waiting (skips healthy sidecars at
    # index 0). If multiple containers are failing, jsonpath returns reasons
    # space-separated — prefer OOMKilled over other reasons.
    local term_reasons waiting_reasons crashloop_last_reasons="" pod_json=""
    # A crash-looping container killed by the kernel OOM killer is waiting=CrashLoopBackOff;
    # the OOM is only in lastState (the app's own logs never mention it). VictoriaMetrics
    # clusters only: on Prometheus this would add kubectl bump+restart cycles (WAL replays)
    # on top of the helm OOM retry, which helm then reverts.
    # All reasons come from one pod snapshot: separate reads can straddle a container
    # restart (CrashLoopBackOff on one read, Running on the next), which hid the OOM
    # and raised a false CODE BUG alert.
    if [ "$METRICS_BACKEND" = "victoriametrics" ]; then
        pod_json=$(kubectl get pod "$pod_name" -n onelens-agent -o json 2>/dev/null || true)
        term_reasons=$(echo "$pod_json" | jq -r \
            '[.status.containerStatuses[]? | .state.terminated.reason // empty] | join(" ")' 2>/dev/null || true)
        waiting_reasons=$(echo "$pod_json" | jq -r \
            '[.status.containerStatuses[]? | .state.waiting.reason // empty] | join(" ")' 2>/dev/null || true)
        crashloop_last_reasons=$(echo "$pod_json" | jq -r \
            '[.status.containerStatuses[]? | select(.state.waiting.reason == "CrashLoopBackOff") | .lastState.terminated.reason // empty] | join(" ")' 2>/dev/null || true)
    else
        term_reasons=$(kubectl get pod "$pod_name" -n onelens-agent \
            -o jsonpath='{.status.containerStatuses[?(@.state.terminated)].state.terminated.reason}' 2>/dev/null)
        waiting_reasons=$(kubectl get pod "$pod_name" -n onelens-agent \
            -o jsonpath='{.status.containerStatuses[?(@.state.waiting)].state.waiting.reason}' 2>/dev/null)
    fi

    if [ -n "$term_reasons" ]; then
        # Prefer OOMKilled over other terminated reasons
        if echo "$term_reasons" | grep -q "OOMKilled"; then
            echo "OOMKilled"
        else
            echo "Terminated"
        fi
    elif echo "$crashloop_last_reasons" | grep -q "OOMKilled"; then
        echo "OOMKilled"
    elif [ -n "$waiting_reasons" ]; then
        # Return the first waiting reason (sidecar-order-independent)
        echo "$waiting_reasons" | awk '{print $1}'
    elif [ -n "$pod_json" ]; then
        # Fallback: check pod conditions (same snapshot)
        echo "$pod_json" | jq -r \
            '[.status.conditions[]? | select(.type == "Ready") | .reason // empty] | join(" ")' 2>/dev/null || true
    else
        # Fallback: check pod conditions
        kubectl get pod "$pod_name" -n onelens-agent \
            -o jsonpath='{.status.conditions[?(@.type=="Ready")].reason}' 2>/dev/null || echo "Unknown"
    fi
}

# --- INTELLIGENT REMEDIATION HANDLERS ---

_remediate_oomkilled_pod() {
    local pod_name="$1"
    local component="$2"   # deployment name, e.g. onelens-agent-prometheus-server
    local current_memory

    if _override_holds "$component" memory; then
        echo ""
        echo "Pod $pod_name was OOMKilled, but its memory is set by agentOverrides; not changing it."
        return 1
    fi

    echo ""
    echo "🔧 Attempting remediation: OOMKilled pod $pod_name"

    # Resolve container name from pod spec — sidecar injectors may insert
    # containers, so we cannot assume containers[0] is the app container.
    # The component arg is the deployment name (e.g. onelens-agent-prometheus-server)
    # but the container name may differ (e.g. prometheus-server). Try the deployment
    # name first, then strip the "onelens-agent-" prefix as a fallback.
    local container_name
    container_name=$(kubectl get pod "$pod_name" -n onelens-agent \
        -o jsonpath="{.spec.containers[?(@.name==\"$component\")].name}" 2>/dev/null || true)
    if [ -z "$container_name" ]; then
        local short_name="${component#onelens-agent-}"
        container_name=$(kubectl get pod "$pod_name" -n onelens-agent \
            -o jsonpath="{.spec.containers[?(@.name==\"$short_name\")].name}" 2>/dev/null || true)
    fi
    if [ -z "$container_name" ]; then
        echo "⚠️  Cannot determine container name for $pod_name"
        return 1
    fi

    # Get current memory limit — read by container name to avoid picking up a
    # sidecar at containers[0]. A wrong read would feed into kubectl set resources
    # below and silently mis-size the deployment.
    current_memory=$(kubectl get pod "$pod_name" -n onelens-agent \
        -o jsonpath="{.spec.containers[?(@.name==\"$container_name\")].resources.limits.memory}" 2>/dev/null)

    if [ -z "$current_memory" ]; then
        echo "⚠️  Cannot determine current memory limit for $pod_name"
        return 1
    fi

    # Convert to bytes for calculation (pure bash, no bc dependency)
    local mem_mi="${current_memory%Mi}"  # Remove "Mi" suffix
    if ! [[ "$mem_mi" =~ ^[0-9]+$ ]]; then
        echo "⚠️  Cannot parse memory value: $current_memory"
        return 1
    fi
    local mem_bytes=$((mem_mi * 1024 * 1024))

    # Increase by 1.5x
    local new_bytes=$((mem_bytes * 150 / 100))
    local new_memory_mi=$((new_bytes / 1024 / 1024))

    echo "  Current memory: $current_memory → Increasing to ${new_memory_mi}Mi (1.5x)"

    # Update deployment resource limit — target specific container to avoid
    # silently mis-sizing sidecar containers.
    if kubectl set resources deployment "$component" -n onelens-agent \
        -c "$container_name" \
        --limits=memory="${new_memory_mi}Mi" 2>/dev/null; then

        echo "  ✅ Memory limit increased to ${new_memory_mi}Mi"
        echo "  Deleting $pod_name to restart with new limits..."

        # Delete pod to trigger restart with new limits
        if kubectl delete pod "$pod_name" -n onelens-agent --grace-period=5 2>/dev/null; then
            echo "  ✅ Pod deleted, will restart with increased memory"
            _set_remediation_state "$pod_name"
            return 0
        else
            echo "  ❌ Failed to delete pod $pod_name"
            return 1
        fi
    else
        echo "  ❌ Failed to update memory limit for $component"
        return 1
    fi
}

_remediate_cpu_starved_pod() {
    local pod_name="$1"
    local current_cpu

    echo ""
    echo "🔧 Attempting remediation: CPU-starved OpenCost pod $pod_name (Running+NotReady)"

    # Resolve deployment name from pod (strip pod-template hash + random suffix)
    local deploy_name
    deploy_name=$(echo "$pod_name" | sed 's/-[a-z0-9]*-[a-z0-9]*$//')

    if _override_holds "$deploy_name" cpu; then
        echo "  OpenCost CPU is set by agentOverrides; not changing it."
        return 1
    fi

    # Resolve container name from pod spec — sidecar injectors may insert containers.
    # Try the short chart name first, then the full deployment name.
    local container_name
    container_name=$(kubectl get pod "$pod_name" -n onelens-agent \
        -o jsonpath='{.spec.containers[?(@.name=="prometheus-opencost-exporter")].name}' 2>/dev/null || true)
    if [ -z "$container_name" ]; then
        container_name=$(kubectl get pod "$pod_name" -n onelens-agent \
            -o jsonpath="{.spec.containers[?(@.name==\"$deploy_name\")].name}" 2>/dev/null || true)
    fi
    : "${container_name:=prometheus-opencost-exporter}"

    # Get current CPU limit
    current_cpu=$(kubectl get pod "$pod_name" -n onelens-agent \
        -o jsonpath="{.spec.containers[?(@.name==\"$container_name\")].resources.limits.cpu}" 2>/dev/null)

    if [ -z "$current_cpu" ]; then
        echo "  ⚠️  Cannot determine current CPU limit for $pod_name"
        return 1
    fi

    local current_mc=$(_cpu_to_millicores "$current_cpu")
    if [ "$current_mc" -ge 100 ] 2>/dev/null; then
        echo "  CPU is already ≥100m ($current_cpu). Not a CPU starvation issue."
        return 1
    fi

    local new_cpu="100m"
    echo "  Current CPU: $current_cpu → Restoring to $new_cpu (OpenCost startup minimum)"

    # Update deployment resource limits and requests
    if kubectl set resources deployment "$deploy_name" -n onelens-agent \
        -c "$container_name" \
        --limits=cpu="$new_cpu" --requests=cpu="$new_cpu" 2>/dev/null; then

        echo "  ✅ CPU restored to $new_cpu"
        echo "  Deleting $pod_name to restart with new limits..."

        if kubectl delete pod "$pod_name" -n onelens-agent --grace-period=5 2>/dev/null; then
            echo "  ✅ Pod deleted, will restart with restored CPU"
            _set_remediation_state "$pod_name"
            return 0
        else
            echo "  ❌ Failed to delete pod $pod_name"
            return 1
        fi
    else
        echo "  ❌ Failed to update CPU limit for $deploy_name"
        return 1
    fi
}

_remediate_transient_crash() {
    local pod_name="$1"
    local reason="$2"

    echo ""
    echo "🔧 Attempting remediation: Transient error in $pod_name"
    echo "  Reason: $reason"
    echo "  Deleting pod for retry..."

    if kubectl delete pod "$pod_name" -n onelens-agent --grace-period=5 2>/dev/null; then
        echo "  ✅ Pod deleted, will retry automatically"
        _set_remediation_state "$pod_name"
        return 0
    else
        echo "  ❌ Failed to delete pod $pod_name"
        return 1
    fi
}

_remediate_scheduling_failure() {
    local pod_name="$1"
    local pod_memory

    echo ""
    echo "🔧 Attempting remediation: FailedScheduling pod $pod_name"

    # Get pod memory requests for ALL containers — sidecar-safe. This function
    # is called with only $pod_name (no component context), so we can't name-
    # select a specific container. containers[*] returns a space-separated list
    # of every container's memory request (e.g. "500Mi 100Mi" for main+sidecar).
    # This is informational only (used in logs + node-capacity comparison); a
    # slightly-off value doesn't break remediation logic.
    pod_memory=$(kubectl get pod "$pod_name" -n onelens-agent \
        -o jsonpath='{.spec.containers[*].resources.requests.memory}' 2>/dev/null)

    if [ -z "$pod_memory" ]; then
        echo "  ⚠️  Cannot determine memory request"
        return 1
    fi

    echo "  Pod memory requirement: $pod_memory"
    echo "  Checking node capacity..."

    # Check if any node exists for rescheduling (all schedulable nodes have capacity).
    local nodes_with_capacity
    # Fetch one node name — all schedulable nodes have allocatable.memory.
    # Uses --chunk-size=1 to avoid loading all node objects on large clusters.
    nodes_with_capacity=$(kubectl get nodes --no-headers --chunk-size=1 2>/dev/null | head -1 | awk '{print $1}')

    if [ -n "$nodes_with_capacity" ]; then
        echo "  ✅ Found node with capacity: $nodes_with_capacity"
        echo "  Deleting pod for reschedule..."

        if kubectl delete pod "$pod_name" -n onelens-agent --grace-period=5 2>/dev/null; then
            echo "  ✅ Pod deleted, will reschedule to node with capacity"
            _set_remediation_state "$pod_name"
            return 0
        else
            echo "  ❌ Failed to delete pod"
            return 1
        fi
    else
        echo "  ❌ No nodes have sufficient capacity"
        echo "  ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo "  🚨 ALERT: NODE CAPACITY EXHAUSTED"
        echo "  ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo "  Pod $pod_name cannot be scheduled due to insufficient node memory"
        echo "  "
        echo "  ACTION REQUIRED (Customer):"
        echo "    1. Scale up node group (add more nodes)"
        echo "    2. Increase node instance size"
        echo "    3. Scale down non-OneLens workloads"
        echo "  "
        echo "  Patching will retry once node capacity becomes available."
        echo "  ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo ""
        return 1
    fi
}

_alert_image_build_failed() {
    local pod_name="$1"

    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "🚨 CRITICAL: IMAGE BUILD FAILED"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "Pod: $pod_name (Status: ImagePullBackOff)"
    echo ""
    echo "ACTION REQUIRED (OneLens Team):"
    echo "  1. Check image build logs in CI/CD"
    echo "  2. Verify image exists in registry: docker://..."
    echo "  3. Check image pull secrets in cluster"
    echo "  4. If build failed, fix and redeploy"
    echo ""
    echo "Patching will NOT retry this automatically until image is fixed."
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""
}

_alert_code_bug() {
    local pod_name="$1"
    local logs="$2"

    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "🚨 CODE BUG: POD REPEATEDLY CRASHING"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "Pod: $pod_name (Status: CrashLoopBackOff)"
    echo ""
    echo "Recent logs:"
    echo "$logs" | head -5 | sed 's/^/  /'
    echo ""
    echo "ACTION REQUIRED (OneLens Team):"
    echo "  1. Debug pod logs: kubectl logs -n onelens-agent $pod_name"
    echo "  2. Fix the underlying code/config issue"
    echo "  3. Deploy v2.1.33+ with fix"
    echo ""
    echo "Patching will continue retrying until fixed."
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""
}

# --- MAIN POD REMEDIATION FUNCTION ---

_remediate_stuck_pods() {
    local stuck_pods
    local pod_name pod_status failure_reason pod_logs

    echo ""
    echo "=== POD HEALTH CHECK & REMEDIATION (v2.1.33+) ==="

    # Get all unhealthy pods: non-Running/non-Completed AND Running+NotReady (CPU starvation)
    stuck_pods=$(kubectl get pods -n onelens-agent --no-headers 2>/dev/null | \
        awk '{
            if ($3 !~ /^Running$|^Completed$/) print $1
            else if ($3 == "Running") { split($2,a,"/"); if(a[1]!=a[2]) print $1 }
        }' | sort -u | head -20)

    if [ -z "$stuck_pods" ]; then
        echo "✅ All OneLens pods are healthy"
        echo ""
        return 0
    fi

    # Process each stuck pod
    while IFS= read -r pod_name; do
        [ -z "$pod_name" ] && continue

        # Skip if in cooldown
        if ! _can_remediate "$pod_name"; then
            continue
        fi

        # Get pod status and failure reason
        pod_status=$(kubectl get pod "$pod_name" -n onelens-agent \
            -o jsonpath='{.status.phase}' 2>/dev/null)
        failure_reason=$(_get_pod_failure_reason "$pod_name")

        echo ""
        echo "Pod: $pod_name | Status: $pod_status | Reason: $failure_reason"

        # Running+NotReady OpenCost pod: CPU starvation — restore to 100m
        # OpenCost needs ≥100m CPU for startup burst; other components survive at 50m.
        if [ "$pod_status" = "Running" ] && echo "$pod_name" | grep -q "prometheus-opencost-exporter"; then
            local ready_info
            ready_info=$(kubectl get pod "$pod_name" -n onelens-agent --no-headers 2>/dev/null | awk '{print $2}')
            local rc tc
            rc=$(echo "$ready_info" | cut -d/ -f1)
            tc=$(echo "$ready_info" | cut -d/ -f2)
            if [ "$rc" -lt "$tc" ] 2>/dev/null; then
                echo "  Running+NotReady ($ready_info) — OpenCost CPU starvation suspected"
                _remediate_cpu_starved_pod "$pod_name"
                continue
            fi
        fi

        # Route to appropriate handler
        case "$failure_reason" in
            OOMKilled)
                # Check if pod is owned by a Job (CronJob-created agent pods).
                # Agent OOM is handled separately in the Agent CronJob Health section below,
                # which patches the CronJob spec directly. _remediate_oomkilled_pod only works
                # for Deployment-owned pods (prometheus, KSM, opencost).
                local owner_kind=$(kubectl get pod "$pod_name" -n onelens-agent \
                    -o jsonpath='{.metadata.ownerReferences[0].kind}' 2>/dev/null || true)
                if [ "$owner_kind" = "Job" ]; then
                    echo "  Skipping — agent CronJob pod, handled in Agent CronJob Health section"
                else
                    local component=$(echo "$pod_name" | sed 's/-[a-z0-9]*-[a-z0-9]*$//')
                    _remediate_oomkilled_pod "$pod_name" "$component"
                fi
                ;;

            ConnectionRefused|Timeout|EOF|Failed)
                _remediate_transient_crash "$pod_name" "$failure_reason"
                ;;

            Unschedulable)
                _remediate_scheduling_failure "$pod_name"
                ;;

            ImagePullBackOff|ErrImagePull)
                _alert_image_build_failed "$pod_name"
                # Don't set remediation state - we won't retry this automatically
                ;;

            CrashLoopBackOff)
                # Check logs to distinguish transient vs permanent: the last run of the
                # container that keeps restarting. Without -c, kubectl reads the pod's first
                # container, which in the Prometheus pod is the config-reloader sidecar: its
                # "connection refused" to the down server read as a transient error.
                local crash_container
                crash_container=$(kubectl get pod "$pod_name" -n onelens-agent -o json 2>/dev/null \
                    | jq -r '[.status.containerStatuses[]?] | sort_by(-(.restartCount // 0)) | .[0].name // empty' 2>/dev/null || true)
                pod_logs=$(kubectl logs "$pod_name" -n onelens-agent ${crash_container:+-c "$crash_container"} --previous --tail=20 2>/dev/null \
                    || kubectl logs "$pod_name" -n onelens-agent ${crash_container:+-c "$crash_container"} --tail=20 2>/dev/null || echo "")

                if echo "$pod_logs" | grep -iq "OOMKilled\|out of memory"; then
                    # Skip CronJob-owned pods (agent OOM handled in Agent CronJob Health section)
                    local owner_kind=$(kubectl get pod "$pod_name" -n onelens-agent \
                        -o jsonpath='{.metadata.ownerReferences[0].kind}' 2>/dev/null || true)
                    if [ "$owner_kind" = "Job" ]; then
                        echo "  Skipping — agent CronJob pod, handled in Agent CronJob Health section"
                    else
                        local component=$(echo "$pod_name" | sed 's/-[a-z0-9]*-[a-z0-9]*$//')
                        _remediate_oomkilled_pod "$pod_name" "$component"
                    fi
                elif echo "$pod_logs" | grep -iq "connection.*refused\|timeout\|eof"; then
                    _remediate_transient_crash "$pod_name" "transient error"
                else
                    _alert_code_bug "$pod_name" "$pod_logs"
                fi
                ;;

            Pending)
                # Check if pending > 10 min
                local pod_age=$(kubectl get pod "$pod_name" -n onelens-agent \
                    -o jsonpath='{.metadata.creationTimestamp}' 2>/dev/null)
                # Portable date calculation (GNU and BSD compatible)
                local pod_age_secs=$(
                    date -d "$pod_age" +%s 2>/dev/null || \
                    date -juf "%Y-%m-%dT%H:%M:%SZ" "$pod_age" +%s 2>/dev/null || \
                    echo 0
                )
                local age_secs=$(($(date +%s) - pod_age_secs))

                if [ $age_secs -gt 600 ]; then
                    # Check if it's scheduling issue
                    local events=$(kubectl get events -n onelens-agent \
                        --field-selector involvedObject.name=$pod_name \
                        --no-headers 2>/dev/null | head -1)

                    if echo "$events" | grep -q "FailedScheduling"; then
                        _remediate_scheduling_failure "$pod_name"
                    else
                        echo "  ⚠️  Pod stuck Pending > 10min (no scheduling event found)"
                    fi
                fi
                ;;

            Terminated)
                # Normal for completed/failed Job pods (agent CronJob). The Agent CronJob
                # Health section below handles these (deletes failed jobs, triggers fresh runs).
                # For Deployment-owned pods this shouldn't happen (ReplicaSet replaces immediately).
                local owner_kind=$(kubectl get pod "$pod_name" -n onelens-agent \
                    -o jsonpath='{.metadata.ownerReferences[0].kind}' 2>/dev/null || true)
                if [ "$owner_kind" = "Job" ]; then
                    echo "  Skipping — terminated agent job pod, handled in Agent CronJob Health section"
                else
                    echo "  ⚠️  Terminated non-job pod (ReplicaSet should have replaced it)"
                fi
                ;;

            *)
                echo "  ⚠️  Unknown failure reason: $failure_reason"
                ;;
        esac

    done <<< "$stuck_pods"

    echo ""
}

# Skip helm upgrade if blocked — apply resources via kubectl instead.
# kubectl patch runs FIRST (tier-based sizing), then pod remediation runs
# and overrides specific deployments where OOM/CPU starvation is detected.
# This ordering ensures remediation bumps are not overwritten by tier values.
if [ "$SKIP_HELM_UPGRADE" = "true" ]; then
    echo "Helm blocked — applying resource right-sizing via kubectl patch..."
    _kubectl_set_resources() {
        local deploy="$1" container="$2" cpu_req="$3" mem_req="$4" cpu_lim="$5" mem_lim="$6"
        if ! kubectl get deployment "$deploy" -n onelens-agent >/dev/null 2>&1; then
            return
        fi
        # Discover actual container name — chart versions use different naming conventions.
        local actual_container="$container"
        local containers
        containers=$(kubectl get deployment "$deploy" -n onelens-agent \
            -o jsonpath='{.spec.template.spec.containers[*].name}' 2>/dev/null || true)
        if [ -n "$containers" ] && ! echo " $containers " | grep -q " $container "; then
            for c in $containers; do
                case "$c" in
                    *configmap-reload*|*sidecar*) continue ;;
                    *) actual_container="$c"; break ;;
                esac
            done
            echo "  Container '$container' not found in $deploy, using '$actual_container'"
        fi
        kubectl set resources deployment "$deploy" -n onelens-agent \
            -c "$actual_container" \
            --requests="cpu=${cpu_req},memory=${mem_req}" \
            --limits="cpu=${cpu_lim},memory=${mem_lim}" \
            2>&1 || echo "  WARNING: failed to patch $deploy"
    }
    _kubectl_set_resources "$METRICS_DEPLOYMENT" "$METRICS_COMPONENT" \
        "$PROMETHEUS_CPU_REQUEST" "$PROMETHEUS_MEMORY_REQUEST" "$PROMETHEUS_CPU_LIMIT" "$PROMETHEUS_MEMORY_LIMIT"
    _kubectl_set_resources "onelens-agent-kube-state-metrics" "kube-state-metrics" \
        "$KSM_CPU_REQUEST" "$KSM_MEMORY_REQUEST" "$KSM_CPU_LIMIT" "$KSM_MEMORY_LIMIT"
    _kubectl_set_resources "onelens-agent-prometheus-opencost-exporter" "opencost" \
        "$OPENCOST_CPU_REQUEST" "$OPENCOST_MEMORY_REQUEST" "$OPENCOST_CPU_LIMIT" "$OPENCOST_MEMORY_LIMIT"
    _kubectl_set_resources "onelens-agent-prometheus-pushgateway" "prometheus-pushgateway" \
        "$PROMETHEUS_PUSHGATEWAY_CPU_REQUEST" "$PROMETHEUS_PUSHGATEWAY_MEMORY_REQUEST" \
        "$PROMETHEUS_PUSHGATEWAY_CPU_LIMIT" "$PROMETHEUS_PUSHGATEWAY_MEMORY_LIMIT"
    echo "kubectl resource patching complete."
    UPGRADE_FAILED=true
    WAL_OOM_APPLIED=false

    # Run pod remediation AFTER kubectl patch — so OOM/CPU starvation bumps
    # override the tier-based values applied above.
    _remediate_stuck_pods || true
else

# Run pod remediation before helm upgrade (auto-fix stuck pods)
_remediate_stuck_pods || true  # Don't fail patching if remediation fails

# Build helm upgrade command
# Key design: NO --reuse-values
#   - globalvalues.yaml provides chart defaults (images, configs, scrape jobs)
#   - Customer values file preserves tolerations, nodeSelector, podLabels
#   - --set overrides for identity, resources, retention, PVC
#   - --version pins to the target version from PATCHING_VERSION (set by entrypoint.sh)
#     Without --version, helm would pick latest from repo — uncontrolled upgrades.
#     If PATCHING_VERSION is not set (old entrypoint), omit --version (backward compat).
# Note: CHART_VERSION is computed earlier (before chart source block) so air-gapped
# helm pull can use --version to pin the correct chart version.
HELM_CMD="helm upgrade onelens-agent $CHART_SOURCE \
  -f /globalvalues.yaml \
  --history-max 5 \
  --wait \
  --namespace onelens-agent"
if [ -n "$CHART_VERSION" ]; then
    HELM_CMD="$HELM_CMD --version $CHART_VERSION"
    echo "Pinning chart version to $CHART_VERSION (from PATCHING_VERSION=$PATCHING_VERSION)"
fi

# Apply customer values (tolerations, nodeSelector, podLabels)
if [ -n "$CUSTOMER_VALUES_FILE" ] && [ -f "$CUSTOMER_VALUES_FILE" ]; then
    HELM_CMD="$HELM_CMD -f $CUSTOMER_VALUES_FILE"
fi

# Identity values (preserved from existing release)
HELM_CMD="$HELM_CMD \
  --set onelens-agent.env.CLUSTER_NAME=\"$CLUSTER_NAME\" \
  --set-string onelens-agent.env.ACCOUNT_ID=\"$ACCOUNT_ID\" \
  --set onelens-agent.secrets.API_BASE_URL=\"$API_BASE_URL\" \
  --set onelens-agent.secrets.CLUSTER_TOKEN=\"$CLUSTER_TOKEN\" \
  --set onelens-agent.secrets.REGISTRATION_ID=\"$REGISTRATION_ID\""

# OpenCost cluster ID — only set if extracted value is non-empty.
# Empty --set would override the globalvalues.yaml default ('default-cluster'),
# which breaks OpenCost's idle cost allocation (shareIdle=true → 500 error).
if [ -n "$DEFAULT_CLUSTER_ID" ]; then
    HELM_CMD="$HELM_CMD --set prometheus-opencost-exporter.opencost.exporter.defaultClusterId=\"$DEFAULT_CLUSTER_ID\""
fi

# PVC settings
HELM_CMD="$HELM_CMD \
  --set prometheus.server.persistentVolume.enabled=$PVC_ENABLED \
  $EXISTING_CLAIM_FLAG \
  --set-string prometheus.server.persistentVolume.size=\"$PROMETHEUS_VOLUME_SIZE\""

# StorageClass: EFS requires the SC to stay in the helm manifest because the
# EFS CSI driver dynamically provisions access points via the SC parameters.
# Deleting the SC (enabled=false) makes new PVCs Pending. For EBS/Azure/GKE
# the SC can safely be omitted — existing bound PVs don't need it.
#
# NOTE: There is a theoretical race for EBS/Azure/GKE too — if patching runs
# before the first PVC binds on a fresh install (PVC is WaitForFirstConsumer),
# deleting the SC would leave the PVC Pending. In practice EBS binds within
# 1-2 minutes so the 5-minute CronJob window is rarely hit. If this becomes
# an issue, re-pass SC values for all provisioners (not just EFS).
# Durably resolve the StorageClass provisioner. SC_PROVISIONER comes from `helm get
# values`, which returns empty when that read fails — and an empty value here would take
# the enabled=false branch below and DELETE onelens-sc. On GKE the updater SA cannot
# recreate a StorageClass (create is not granted at cluster scope), so a deletion breaks
# patching permanently. If the value is empty, read it from the live StorageClass object.
_SC_NAME="${SC_NAME:-onelens-sc}"
if [ -z "$SC_PROVISIONER" ]; then
    _live_sc_prov=$(kubectl get storageclass "$_SC_NAME" -o jsonpath='{.provisioner}' 2>/dev/null || true)
    if [ -n "$_live_sc_prov" ]; then
        SC_PROVISIONER="$_live_sc_prov"
        echo "Resolved StorageClass provisioner from live cluster: $SC_PROVISIONER (helm values were empty)"
    fi
fi

# Mark the live StorageClass as un-deletable by Helm. On GKE/EFS the SC stays in the
# release manifest but the updater SA cannot create a StorageClass — only patch the
# existing onelens-sc (create is intentionally NOT granted, same as the AWS/Azure model).
# resource-policy=keep guarantees Helm never deletes it even if detection above fails,
# so Helm only ever patches it and never needs create. The SA can patch onelens-sc, so
# this annotate succeeds; it is a no-op if the SC is absent.
if kubectl get storageclass "$_SC_NAME" >/dev/null 2>&1; then
    kubectl annotate storageclass "$_SC_NAME" helm.sh/resource-policy=keep --overwrite >/dev/null 2>&1 \
        && echo "StorageClass $_SC_NAME marked keep (Helm will not delete it)" || true
fi

if [ -n "$SC_EFS_FSID" ]; then
    HELM_CMD="$HELM_CMD --set onelens-agent.storageClass.enabled=true"
    HELM_CMD="$HELM_CMD --set onelens-agent.storageClass.provisioner=efs.csi.aws.com"
    HELM_CMD="$HELM_CMD --set onelens-agent.storageClass.efs.fileSystemId=\"$SC_EFS_FSID\""
elif echo "$SC_PROVISIONER" | grep -q "pd.csi.storage.gke.io"; then
    HELM_CMD="$HELM_CMD --set onelens-agent.storageClass.enabled=true"
    HELM_CMD="$HELM_CMD --set onelens-agent.storageClass.provisioner=pd.csi.storage.gke.io"
    HELM_CMD="$HELM_CMD --set onelens-agent.storageClass.gke.type=\"${GKE_DISK_TYPE:-pd-balanced}\""
    if [ "$GKE_LABELS_ENABLED" = "true" ] && [ -n "$GKE_LABELS_VALUE" ]; then
        HELM_CMD="$HELM_CMD --set onelens-agent.storageClass.gke.labels.enabled=true"
        HELM_CMD="$HELM_CMD --set onelens-agent.storageClass.gke.labels.value=\"$GKE_LABELS_VALUE\""
    fi
    if [ "$GKE_ENCRYPTION_ENABLED" = "true" ] && [ -n "$GKE_ENCRYPTION_KMS_KEY" ]; then
        HELM_CMD="$HELM_CMD --set onelens-agent.storageClass.gke.encryption.enabled=true"
        HELM_CMD="$HELM_CMD --set onelens-agent.storageClass.gke.encryption.kmsKey=\"$GKE_ENCRYPTION_KMS_KEY\""
    fi
else
    HELM_CMD="$HELM_CMD --set onelens-agent.storageClass.enabled=false"
fi

# OpenCost GCP API key: re-apply whenever we have one, independent of StorageClass
# detection — a transient empty SC_PROVISIONER read must never drop the key. Also persist
# it to onelens-agent-secrets so the deployer (and future runs) can recover it even if
# the helm release value is pruned. GKE_API_KEY was resolved earlier from release values /
# live Deployment / the deployer's copy of the secret.
if [ -n "$GKE_API_KEY" ]; then
    HELM_CMD="$HELM_CMD --set prometheus-opencost-exporter.opencost.exporter.cloudProviderApiKey=\"$GKE_API_KEY\""
    HELM_CMD="$HELM_CMD --set onelens-agent.secrets.GCP_API_KEY=\"$GKE_API_KEY\""
    echo "OpenCost GCP API key: re-applying (source: $GKE_API_KEY_SOURCE)"
fi

# GKE: OpenCost needs a writable /var/configs volume for its GCP pricing config
if echo "$SC_PROVISIONER" | grep -q "pd.csi.storage.gke.io"; then
    HELM_CMD="$HELM_CMD --set prometheus-opencost-exporter.opencost.exporter.extraVolumeMounts[0].name=opencost-config"
    HELM_CMD="$HELM_CMD --set prometheus-opencost-exporter.opencost.exporter.extraVolumeMounts[0].mountPath=/var/configs"
    HELM_CMD="$HELM_CMD --set prometheus-opencost-exporter.extraVolumes[0].name=opencost-config"
    HELM_CMD="$HELM_CMD --set prometheus-opencost-exporter.extraVolumes[0].emptyDir.medium=\"\""
fi

# Retention settings
HELM_CMD="$HELM_CMD \
  --set-string prometheus.server.retention=\"$PROMETHEUS_RETENTION\" \
  --set-string prometheus.server.retentionSize=\"$PROMETHEUS_RETENTION_SIZE\""

# Agent ephemeral storage: the local disk a run writes before upload. Set explicitly so a
# default a LimitRange or admission policy injects doesn't apply (a cluster's 1Gi default
# evicted every run once its hourly data passed 1Gi); a LimitRange max still caps it.
read -r AGENT_EPHEMERAL_REQUEST_MI AGENT_EPHEMERAL_LIMIT_MI _agent_es_note <<< \
    "$(agent_ephemeral_storage "$(kubectl get limitrange -n onelens-agent -o json 2>/dev/null || true)")"
echo "Agent ephemeral storage: request ${AGENT_EPHEMERAL_REQUEST_MI}Mi, limit ${AGENT_EPHEMERAL_LIMIT_MI}Mi${_agent_es_note:+ ($_agent_es_note)}"
if [ "$AGENT_EPHEMERAL_LIMIT_MI" -lt 2048 ] 2>/dev/null; then
    echo "WARNING: agent runs on busy clusters write over 1Gi before upload, and a run that writes more than ${AGENT_EPHEMERAL_LIMIT_MI}Mi is evicted. Raise the LimitRange max for ephemeral-storage in namespace onelens-agent."
fi
HELM_CMD="$HELM_CMD --set-string onelens-agent.resources.requests.ephemeral-storage=${AGENT_EPHEMERAL_REQUEST_MI}Mi"
HELM_CMD="$HELM_CMD --set-string onelens-agent.resources.limits.ephemeral-storage=${AGENT_EPHEMERAL_LIMIT_MI}Mi"

# Agent scratch volume: a per-run PVC for those files, so they don't count toward the pod's
# ephemeral-storage limit at all. An explicit limit isn't enough where an admission policy
# rewrites it (a cluster cut the agent's 8Gi back to 1Gi and the kubelet evicted every run).
# Turned on once an agent pod is evicted for ephemeral storage, and kept on via the sizing
# state (remove agent.scratch_volume from onelens-agent-sizing-state to turn it off).
# The PVC's StorageClass must exist and provision. onelens-sc is gone on most EBS clusters
# (their releases run with storageClass.enabled=false, so Helm deleted it), and a run whose
# PVC never binds stays Pending for its whole deadline. So the class is picked from the
# cluster's own (agent_scratch_storage_class), runs stuck on a scratch PVC that can't bind are
# cleared, and a class that failed to provision is not used again for 24h.
_AGENT_PODS_JSON=$(kubectl get pods -n onelens-agent -o json 2>/dev/null || true)
_SC_LIST_JSON=$(kubectl get storageclass -o json 2>/dev/null || true)
_sc_list_ok=false   # (jq 1.6's -e passes on empty input, so compare the output instead)
[ "$(echo "$_SC_LIST_JSON" | jq -r '.items | type' 2>/dev/null || true)" = "array" ] && _sc_list_ok=true

# Runs stuck Pending on their scratch PVC. With WaitForFirstConsumer the PVC is Pending until
# the pod is scheduled, so a run waiting for a node is left alone: it counts only once the
# scheduler has picked a node (or the class binds immediately), or the class doesn't exist.
_stuck_runs=$(echo "$_AGENT_PODS_JSON" | jq -r '
    .items[]? | select(.metadata.name | test("^onelens-agent-(manual-)?[0-9]+-"))
    | select(.status.phase == "Pending" and .metadata.deletionTimestamp == null)
    | ([.spec.volumes[]? | select(.name == "scratch" and .ephemeral != null)][0]) as $v
    | select($v != null)
    | "\(.metadata.name) \((now - (.metadata.creationTimestamp | fromdateiso8601)) | floor) \($v.ephemeral.volumeClaimTemplate.spec.storageClassName // "-") \([.metadata.ownerReferences[]? | select(.kind == "Job") | .name][0] // "-")"' 2>/dev/null || true)
while read -r _sp _sage _ssc _sjob <&3; do
    [ -n "$_sp" ] || continue
    _pvc_json=$(kubectl get pvc "${_sp}-scratch" -n onelens-agent -o json 2>/dev/null || true)
    _pvc_phase=$(echo "$_pvc_json" | jq -r '.status.phase // empty' 2>/dev/null || true)
    [ "$_pvc_phase" = "Bound" ] && continue
    _pvc_node=$(echo "$_pvc_json" | jq -r '.metadata.annotations["volume.kubernetes.io/selected-node"] // empty' 2>/dev/null || true)
    _sc_mode=$(echo "$_SC_LIST_JSON" | jq -r --arg n "$_ssc" '.items[]? | select(.metadata.name == $n) | .volumeBindingMode // "Immediate"' 2>/dev/null || true)
    _pvc_event=$(kubectl get events -n onelens-agent --field-selector "involvedObject.name=${_sp}-scratch" -o json 2>/dev/null \
        | jq -r '[.items[]? | "\(.reason): \(.message)"] | last // empty' 2>/dev/null || true)
    _why="" _block=false
    if [ "$_ssc" != "-" ] && [ "$_sc_list_ok" = "true" ] && [ -z "$_sc_mode" ]; then
        _why="StorageClass $_ssc does not exist"
    elif [ "$_sage" -ge 600 ] && [ -z "$_pvc_json" ]; then
        _why="its PVC was never created"; _block=true
    elif [ "$_sage" -ge 600 ] && { [ -n "$_pvc_node" ] || [ "$_sc_mode" = "Immediate" ]; }; then
        _why="its PVC (StorageClass $_ssc) is still ${_pvc_phase:-unbound}"; _block=true
    fi
    [ -n "$_why" ] || continue
    echo "WARNING: Agent run $_sp stuck Pending for ${_sage}s: $_why${_pvc_event:+ ($_pvc_event)}"
    if [ "$_sjob" != "-" ]; then
        kubectl delete job "$_sjob" -n onelens-agent --wait=false >/dev/null 2>&1 && echo "  Deleted Job $_sjob so the next run can start" || true
    else
        kubectl delete pod "$_sp" -n onelens-agent --wait=false >/dev/null 2>&1 && echo "  Deleted pod $_sp" || true
    fi
    if [ "$_block" = "true" ] && [ "$_ssc" != "-" ]; then
        kubectl patch configmap onelens-agent-sizing-state -n onelens-agent --type merge -p "$(jq -nc \
            --arg sc "$_ssc" --arg at "$(date -u +%s)" --arg why "$_why${_pvc_event:+ ($_pvc_event)}" \
            '{data: {"agent.scratch_volume_blocked_sc": $sc, "agent.scratch_volume_blocked_at": $at, "agent.scratch_volume_blocked_reason": $why}}')" >/dev/null 2>&1 || true
    fi
done 3<<< "$_stuck_runs"

_SIZING_JSON=$(kubectl get configmap onelens-agent-sizing-state -n onelens-agent -o json 2>/dev/null || true)
AGENT_SCRATCH_VOLUME=$(echo "$_SIZING_JSON" | jq -r '.data["agent.scratch_volume"] // empty' 2>/dev/null || true)
if [ "$AGENT_SCRATCH_VOLUME" != "true" ]; then
    _agent_evicted=$(echo "$_AGENT_PODS_JSON" | jq -r '
        [.items[]? | select(.metadata.name | test("^onelens-agent-(manual-)?[0-9]+-"))
         | select(.status.reason == "Evicted" and ((.status.message // "") | test("ephemeral"; "i")))
         | "\(.metadata.name): \(.status.message)"][0] // empty' 2>/dev/null || true)
    if [ -n "$_agent_evicted" ]; then
        AGENT_SCRATCH_VOLUME=true
        kubectl patch configmap onelens-agent-sizing-state -n onelens-agent --type merge \
            -p "{\"data\":{\"agent.scratch_volume\":\"true\",\"agent.scratch_volume_since\":\"$(date -u +%Y-%m-%dT%H:%M:%SZ)\"}}" >/dev/null 2>&1 || true
        echo "Agent scratch volume: turning on (${_agent_evicted})"
    fi
fi
if [ "$AGENT_SCRATCH_VOLUME" = "true" ]; then
    _sc_summary=$(echo "$_SC_LIST_JSON" | jq -r '[.items[]? | (.metadata.annotations // {}) as $a
        | "\(.metadata.name) (\(.provisioner), \(.reclaimPolicy // "Delete"), \(.volumeBindingMode // "Immediate")\(if ($a["storageclass.kubernetes.io/is-default-class"] // "") == "true" then ", default" else "" end))"]
        | join("; ")' 2>/dev/null || true)
    echo "StorageClasses: ${_sc_summary:-(none readable)}"
    _blocked_sc=$(echo "$_SIZING_JSON" | jq -r '.data["agent.scratch_volume_blocked_sc"] // empty' 2>/dev/null || true)
    _blocked_at=$(echo "$_SIZING_JSON" | jq -r '.data["agent.scratch_volume_blocked_at"] // empty' 2>/dev/null || true)
    _blocked_why=$(echo "$_SIZING_JSON" | jq -r '.data["agent.scratch_volume_blocked_reason"] // empty' 2>/dev/null || true)
    case "$_blocked_at" in ''|*[!0-9]*) _blocked_at=0 ;; esac
    if [ -n "$_blocked_sc" ] && [ $(( $(date -u +%s) - _blocked_at )) -ge 86400 ]; then
        _blocked_sc=""   # blocked over 24h ago: try that class again
    fi
    if [ -n "$_blocked_sc" ]; then
        echo "Agent scratch volume: skipping StorageClass $_blocked_sc for 24h, it did not provision a run's volume ($_blocked_why); remove agent.scratch_volume_blocked_sc from onelens-agent-sizing-state to retry sooner"
    fi
    AGENT_SCRATCH_SC=$(agent_scratch_storage_class "$_SC_LIST_JSON" "$SC_PROVISIONER" "$_blocked_sc")
    if [ -z "$AGENT_SCRATCH_SC" ]; then
        echo "WARNING: Agent scratch volume: off, no StorageClass fits (needs a dynamic provisioner and reclaimPolicy Delete${_blocked_sc:+, other than $_blocked_sc}); agent runs keep using the container's ephemeral storage"
    else
        echo "Agent scratch volume: on (StorageClass $AGENT_SCRATCH_SC)"
        HELM_CMD="$HELM_CMD --set onelens-agent.cronJob.scratchVolume.enabled=true"
        HELM_CMD="$HELM_CMD --set-string onelens-agent.cronJob.scratchVolume.storageClass=$AGENT_SCRATCH_SC"
    fi
fi

# Resource allocations (dynamically calculated based on cluster size)
HELM_CMD="$HELM_CMD \
  --set prometheus.server.resources.requests.cpu=\"$PROMETHEUS_CPU_REQUEST\" \
  --set prometheus.server.resources.requests.memory=\"$PROMETHEUS_MEMORY_REQUEST\" \
  --set prometheus.server.resources.limits.cpu=\"$PROMETHEUS_CPU_LIMIT\" \
  --set prometheus.server.resources.limits.memory=\"$PROMETHEUS_MEMORY_LIMIT\" \
  --set prometheus-opencost-exporter.opencost.exporter.resources.requests.cpu=\"$OPENCOST_CPU_REQUEST\" \
  --set prometheus-opencost-exporter.opencost.exporter.resources.requests.memory=\"$OPENCOST_MEMORY_REQUEST\" \
  --set prometheus-opencost-exporter.opencost.exporter.resources.limits.cpu=\"$OPENCOST_CPU_LIMIT\" \
  --set prometheus-opencost-exporter.opencost.exporter.resources.limits.memory=\"$OPENCOST_MEMORY_LIMIT\" \
  --set onelens-agent.resources.requests.cpu=\"$ONELENS_CPU_REQUEST\" \
  --set onelens-agent.resources.requests.memory=\"$ONELENS_MEMORY_REQUEST\" \
  --set onelens-agent.resources.limits.cpu=\"$ONELENS_CPU_LIMIT\" \
  --set onelens-agent.resources.limits.memory=\"$ONELENS_MEMORY_LIMIT\" \
  --set prometheus.prometheus-pushgateway.resources.requests.cpu=\"$PROMETHEUS_PUSHGATEWAY_CPU_REQUEST\" \
  --set prometheus.prometheus-pushgateway.resources.requests.memory=\"$PROMETHEUS_PUSHGATEWAY_MEMORY_REQUEST\" \
  --set prometheus.prometheus-pushgateway.resources.limits.cpu=\"$PROMETHEUS_PUSHGATEWAY_CPU_LIMIT\" \
  --set prometheus.prometheus-pushgateway.resources.limits.memory=\"$PROMETHEUS_PUSHGATEWAY_MEMORY_LIMIT\" \
  --set prometheus.kube-state-metrics.resources.requests.cpu=\"$KSM_CPU_REQUEST\" \
  --set prometheus.kube-state-metrics.resources.requests.memory=\"$KSM_MEMORY_REQUEST\" \
  --set prometheus.kube-state-metrics.resources.limits.cpu=\"$KSM_CPU_LIMIT\" \
  --set prometheus.kube-state-metrics.resources.limits.memory=\"$KSM_MEMORY_LIMIT\" \
  --set prometheus.configmapReload.prometheus.resources.requests.cpu=\"$PROMETHEUS_CONFIGMAP_RELOAD_CPU_REQUEST\" \
  --set prometheus.configmapReload.prometheus.resources.requests.memory=\"$PROMETHEUS_CONFIGMAP_RELOAD_MEMORY_REQUEST\" \
  --set prometheus.configmapReload.prometheus.resources.limits.cpu=\"$PROMETHEUS_CONFIGMAP_RELOAD_CPU_LIMIT\" \
  --set prometheus.configmapReload.prometheus.resources.limits.memory=\"$PROMETHEUS_CONFIGMAP_RELOAD_MEMORY_LIMIT\""

# VictoriaMetrics: when METRICS_BACKEND=victoriametrics, disable Prometheus server
# but keep KSM and pushgateway (they are subcharts of the prometheus chart).
if [ "$METRICS_BACKEND" = "victoriametrics" ]; then
    echo "Metrics backend: VictoriaMetrics (disabling Prometheus server, keeping KSM/pushgateway)"
    HELM_CMD="$HELM_CMD --set prometheus.server.replicaCount=0"
    HELM_CMD="$HELM_CMD --set prometheus.server.service.enabled=false"
    HELM_CMD="$HELM_CMD --set prometheus.server.persistentVolume.enabled=false"
    HELM_CMD="$HELM_CMD --set prometheus.configmapReload.prometheus.enabled=false"
    HELM_CMD="$HELM_CMD --set onelens-agent.metricsBackend=victoriametrics"
    HELM_CMD="$HELM_CMD --set onelens-agent.victoriaMetrics.resources.requests.cpu=\"$PROMETHEUS_CPU_REQUEST\""
    HELM_CMD="$HELM_CMD --set onelens-agent.victoriaMetrics.resources.requests.memory=\"$PROMETHEUS_MEMORY_REQUEST\""
    HELM_CMD="$HELM_CMD --set onelens-agent.victoriaMetrics.resources.limits.cpu=\"$PROMETHEUS_CPU_LIMIT\""
    HELM_CMD="$HELM_CMD --set onelens-agent.victoriaMetrics.resources.limits.memory=\"$PROMETHEUS_MEMORY_LIMIT\""
    HELM_CMD="$HELM_CMD --set onelens-agent.victoriaMetrics.persistentVolume.enabled=$PVC_ENABLED"
    HELM_CMD="$HELM_CMD --set-string onelens-agent.victoriaMetrics.persistentVolume.size=\"$PROMETHEUS_VOLUME_SIZE\""
    HELM_CMD="$HELM_CMD --set-string onelens-agent.victoriaMetrics.retentionPeriod=\"$PROMETHEUS_RETENTION\""
    HELM_CMD="$HELM_CMD --set onelens-agent.env.PROMETHEUS_HEALTH_CHECKER_URL=\"http://onelens-agent-prometheus-server:80/health\""
    HELM_CMD="$HELM_CMD --set onelens-agent.env.METRICS_BACKEND=victoriametrics"
    HELM_CMD="$HELM_CMD --set onelens-agent.env.METRICS_CONTAINER_NAME=victoriametrics"
fi

# Air-gapped: override all image sources to private registry and persist REGISTRY_URL.
# Charts that use "{repository}:{tag}" get repository=$REGISTRY_URL/<name>.
# Charts that use "{registry}/{repository}:{tag}" get registry=$REGISTRY_URL + repository=<name>
# to produce the flat path $REGISTRY_URL/<name>:{tag} matching what the migration script pushes.
if [ -n "$REGISTRY_URL" ]; then
    echo "Applying air-gapped image overrides for registry: $REGISTRY_URL"
    HELM_CMD="$HELM_CMD \
      --set onelens-agent.image.repository=$REGISTRY_URL/onelens-agent \
      --set prometheus.server.image.repository=$REGISTRY_URL/prometheus \
      --set prometheus.configmapReload.prometheus.image.repository=$REGISTRY_URL/prometheus-config-reloader \
      --set prometheus-opencost-exporter.opencost.exporter.image.registry=$REGISTRY_URL \
      --set prometheus-opencost-exporter.opencost.exporter.image.repository=opencost \
      --set prometheus.kube-state-metrics.image.registry=$REGISTRY_URL \
      --set prometheus.kube-state-metrics.image.repository=kube-state-metrics \
      --set prometheus.prometheus-pushgateway.image.repository=$REGISTRY_URL/pushgateway \
      --set prometheus.kube-state-metrics.kubeRBACProxy.image.registry=$REGISTRY_URL \
      --set prometheus.kube-state-metrics.kubeRBACProxy.image.repository=kube-rbac-proxy \
      --set onelens-agent.env.REGISTRY_URL=$REGISTRY_URL"
    if [ "$METRICS_BACKEND" = "victoriametrics" ]; then
        HELM_CMD="$HELM_CMD --set onelens-agent.victoriaMetrics.image.repository=$REGISTRY_URL/victoria-metrics"
    fi
    if [ "$NODE_EXPORTER_ENABLED" = "true" ]; then
        HELM_CMD="$HELM_CMD --set prometheus.prometheus-node-exporter.image.registry=$REGISTRY_URL"
        HELM_CMD="$HELM_CMD --set prometheus.prometheus-node-exporter.image.repository=node-exporter"
    fi
fi

# Customer image overrides (agentOverrides.images) come after the defaults and the
# air-gapped registry, so they win
if [ -n "$OVERRIDE_IMAGE_FLAGS" ]; then
    HELM_CMD="$HELM_CMD $OVERRIDE_IMAGE_FLAGS"
fi

# Sizing interval: always pass to ensure value is correctly applied or reset across upgrades
HELM_CMD="$HELM_CMD --set-string onelens-agent.env.FULL_EVAL_INTERVAL_HOURS=\"$FULL_EVAL_INTERVAL_HOURS\""

# Proxy: preserve proxy env vars across upgrades
# Commas in --set values are interpreted as list separators by Helm,
# so we must escape them with backslashes for NO_PROXY.
# Double-escape because HELM_CMD is executed via eval (line ~3207).
if [ -n "$PROXY_HTTP" ] || [ -n "$PROXY_HTTPS" ] || [ -n "$PROXY_NO" ]; then
    echo "Preserving proxy configuration across upgrade"
    _PROXY_NO_ESCAPED="${PROXY_NO//,/\\\\,}"
    HELM_CMD="$HELM_CMD \
      --set onelens-agent.env.HTTP_PROXY=\"$PROXY_HTTP\" \
      --set onelens-agent.env.http_proxy=\"$PROXY_HTTP\" \
      --set onelens-agent.env.HTTPS_PROXY=\"$PROXY_HTTPS\" \
      --set onelens-agent.env.https_proxy=\"$PROXY_HTTPS\" \
      --set onelens-agent.env.NO_PROXY=\"$_PROXY_NO_ESCAPED\" \
      --set onelens-agent.env.no_proxy=\"$_PROXY_NO_ESCAPED\""
fi

# GPU settings (opt-in, preserved from existing release)
HELM_CMD="$HELM_CMD --set onelens-agent.gpu.enabled=$GPU_ENABLED"

# Network costs settings (opt-in, preserved from existing release)
HELM_CMD="$HELM_CMD --set onelens-agent.networkCosts.enabled=$NC_ENABLED"
if [ "$NC_ENABLED" = "true" ] && [ -n "$NC_CLOUD_FLAG" ]; then
    HELM_CMD="$HELM_CMD --set onelens-agent.networkCosts.cloudProvider.${NC_CLOUD_FLAG}=true"
fi
if [ -n "$REGISTRY_URL" ] && [ "$NC_ENABLED" = "true" ]; then
    HELM_CMD="$HELM_CMD \
      --set onelens-agent.networkCosts.image.registry=$REGISTRY_URL \
      --set onelens-agent.networkCosts.image.repository=onelens-network-costs"
fi

# Node exporter (opt-in; skip if customer already has one)
HELM_CMD="$HELM_CMD --set prometheus.prometheus-node-exporter.enabled=$NODE_EXPORTER_ENABLED"
HELM_CMD="$HELM_CMD --set prometheus.prometheus-node-exporter.hostPID=false"
if [ "${NODE_EXPORTER_OPT_IN:-}" = "true" ]; then
    # --set-string: env values land in a ConfigMap, which only accepts strings
    HELM_CMD="$HELM_CMD --set-string onelens-agent.env.NODE_EXPORTER_ENABLED=true"
fi

# Force-delete pods stuck in Terminating for >10 min before helm upgrade.
# Pods on dead/unreachable nodes stay Terminating forever because kubelet can't
# acknowledge the deletion. Helm sees them as part of the release and times out
# waiting for the rollout. Force-delete clears the API objects so helm proceeds.
TERMINATING_PODS=$(kubectl get pods -n onelens-agent --no-headers 2>/dev/null \
    | awk '$3 == "Terminating" {print $1}' || true)
if [ -n "$TERMINATING_PODS" ]; then
    for pod in $TERMINATING_PODS; do
        # Age from jq: the deployer's busybox `date -d` can't parse the RFC 3339 timestamp,
        # and its fallback of 0 made every Terminating pod look stuck for decades, so each
        # one (Prometheus included) was force-deleted at once. Unparseable → not deleted.
        STUCK_SECS=$(kubectl get pod "$pod" -n onelens-agent -o json 2>/dev/null \
            | jq -r '.metadata.deletionTimestamp // empty | now - fromdateiso8601 | floor' 2>/dev/null || true)
        if [[ "$STUCK_SECS" =~ ^[0-9]+$ ]] && [ "$STUCK_SECS" -gt 600 ]; then
            echo "Force-deleting pod stuck Terminating for $((STUCK_SECS / 60))m: $pod"
            kubectl delete pod "$pod" -n onelens-agent --force --grace-period=0 2>/dev/null || true
        fi
    done
fi

# ═══════════════════════════════════════════════════════════════════════════
# Helm upgrade with pod failure retry loop
# ═══════════════════════════════════════════════════════════════════════════
# If any pod OOMs after upgrade, bump that component's memory and retry
# immediately instead of waiting for the next 5-min CronJob cycle.

# Prune stale helm release secrets to prevent ResourceQuota deadlocks.
# Helm stores each revision as a secret. With 5-min healthcheck upgrades, secrets
# accumulate fast. If a namespace has a ResourceQuota on secrets, helm upgrade fails
# because it can't create the new secret, and it can't prune old ones until after
# a successful upgrade — deadlock. Prune proactively before upgrade.
_HELM_SECRETS=$(kubectl get secrets -n onelens-agent -l owner=helm,name=onelens-agent \
    --sort-by=.metadata.creationTimestamp -o name 2>/dev/null || true)
if [ -n "$_HELM_SECRETS" ]; then
    _HELM_SECRET_COUNT=$(echo "$_HELM_SECRETS" | grep -c '^' 2>/dev/null || echo "0")
else
    _HELM_SECRET_COUNT=0
fi
if [ "$_HELM_SECRET_COUNT" -gt 5 ]; then
    _PRUNE_COUNT=$(( _HELM_SECRET_COUNT - 5 ))
    echo "Helm release secrets: $_HELM_SECRET_COUNT found, pruning $_PRUNE_COUNT (keeping last 5)"
    echo "$_HELM_SECRETS" | head -n "$_PRUNE_COUNT" | while read -r secret; do
        kubectl delete "$secret" -n onelens-agent 2>/dev/null || true
    done
else
    echo "Helm release secrets: $_HELM_SECRET_COUNT found, no pruning needed"
fi

_elapsed=$(_job_elapsed)
_HELM_WAIT=$(helm_wait_seconds "$JOB_DEADLINE" "$_elapsed")
if [ -z "$_HELM_WAIT" ]; then
    echo "Not running helm upgrade: less than ${_HELM_WAIT_MIN}s of this Job's ${JOB_DEADLINE}s deadline is left for it (${_elapsed}s used). The release is unchanged; the next run retries."
    exit 1
fi
echo "Running helm upgrade (latest chart, fresh values + customer overrides; waiting up to ${_HELM_WAIT}s: Job deadline ${JOB_DEADLINE:-none}, ${_elapsed}s used)..."
_report_milestone  # M7: helm-upgrade-start — all sizing done, about to apply
eval "$HELM_CMD --timeout=${_HELM_WAIT}s"
UPGRADE_EXIT=$?

# --- GPU Phase 2: deploy/cleanup DCGM exporter via kubectl (decoupled from helm) ---
# Deployed separately so DCGM failures (PSA blocking SYS_ADMIN, image pull, etc.)
# cannot block the main helm upgrade via --wait timeout.
if [ $UPGRADE_EXIT -eq 0 ] && [ "$GPU_ENABLED" = "true" ] && [ -n "$GPU_NODE_LABEL_KEY" ]; then
    DCGM_IMAGE="nvcr.io/nvidia/k8s/dcgm-exporter:3.3.9-3.6.1-ubuntu22.04"
    if [ -n "$REGISTRY_URL" ]; then
        DCGM_IMAGE="$REGISTRY_URL/dcgm-exporter:3.3.9-3.6.1-ubuntu22.04"
    fi
    echo "Deploying DCGM exporter DaemonSet (label: $GPU_NODE_LABEL_KEY, image: $DCGM_IMAGE)"
    if kubectl apply -n onelens-agent -f - <<DCGM_EOF 2>&1
apiVersion: apps/v1
kind: DaemonSet
metadata:
  name: nvidia-dcgm-exporter
  namespace: onelens-agent
  labels:
    app: nvidia-dcgm-exporter
    managed-by: onelens
spec:
  selector:
    matchLabels:
      app: nvidia-dcgm-exporter
  template:
    metadata:
      labels:
        app: nvidia-dcgm-exporter
    spec:
      affinity:
        nodeAffinity:
          requiredDuringSchedulingIgnoredDuringExecution:
            nodeSelectorTerms:
              - matchExpressions:
                  - key: $GPU_NODE_LABEL_KEY
                    operator: Exists
      tolerations:
        - operator: Exists
      containers:
        - name: dcgm-exporter
          image: $DCGM_IMAGE
          args: ["-f", "/etc/dcgm-exporter/dcp-metrics-included.csv"]
          ports:
            - name: metrics
              containerPort: 9400
          resources:
            requests:
              cpu: 100m
              memory: 128Mi
            limits:
              cpu: 200m
              memory: 2Gi
          securityContext:
            capabilities:
              add: ["SYS_ADMIN"]
          env:
            - name: DCGM_EXPORTER_KUBERNETES
              value: "true"
            - name: DCGM_EXPORTER_LISTEN
              value: ":9400"
          volumeMounts:
            - name: pod-resources
              mountPath: /var/lib/kubelet/pod-resources
              readOnly: true
      volumes:
        - name: pod-resources
          hostPath:
            path: /var/lib/kubelet/pod-resources
---
apiVersion: v1
kind: Service
metadata:
  name: nvidia-dcgm-exporter
  namespace: onelens-agent
  labels:
    app: nvidia-dcgm-exporter
    managed-by: onelens
  annotations:
    custom_metrics_scrape: "true"
    prometheus.io/port: "9400"
spec:
  selector:
    app: nvidia-dcgm-exporter
  ports:
    - name: gpu-metrics
      port: 9400
      targetPort: 9400
DCGM_EOF
    then
        echo "DCGM exporter deployed successfully"
    else
        echo "WARNING: DCGM exporter kubectl apply failed — GPU utilization monitoring unavailable"
        echo "  This does not affect other OneLens components."
        echo "  Common causes: Pod Security Admission blocking SYS_ADMIN or hostPath mounts."
    fi
elif [ $UPGRADE_EXIT -eq 0 ] && [ "$GPU_ENABLED" = "false" ]; then
    # Clean up OneLens-managed DCGM if it was previously deployed but is no longer needed
    # (e.g., customer installed their own DCGM, or GPU nodes were removed)
    if kubectl get ds -n onelens-agent -l app=nvidia-dcgm-exporter,managed-by=onelens --no-headers 2>/dev/null | grep -q .; then
        echo "Cleaning up OneLens DCGM exporter (no longer needed)"
        kubectl delete ds -n onelens-agent -l app=nvidia-dcgm-exporter,managed-by=onelens 2>/dev/null || true
        kubectl delete svc -n onelens-agent -l app=nvidia-dcgm-exporter,managed-by=onelens 2>/dev/null || true
    fi
fi

# --- DCGM diagnostics (runs on EVERY patching cycle when GPU nodes exist) ---
# Placed outside the GPU_ENABLED conditional so we get data even when deploy is skipped.
if [ $UPGRADE_EXIT -eq 0 ] && [ "$GPU_NODE_COUNT" -gt 0 ]; then
    echo "=== DCGM DIAGNOSTICS ==="
    echo "State: GPU_ENABLED=$GPU_ENABLED GPU_NODE_LABEL_KEY=${GPU_NODE_LABEL_KEY:-empty} GPU_NODE_COUNT=$GPU_NODE_COUNT DCGM_PODS_OTHER=$DCGM_PODS_OTHER"
    # Namespace PSA labels (top suspect for pod creation failures)
    _ns_labels=$(kubectl get ns onelens-agent -o jsonpath='{.metadata.labels}' 2>/dev/null || true)
    _psa=$(echo "$_ns_labels" | jq -r 'to_entries[] | select(.key | startswith("pod-security")) | "\(.key)=\(.value)"' 2>/dev/null || true)
    echo "Namespace PSA: ${_psa:-none}"
    # DaemonSet status + affinity key
    _dcgm_ds=$(kubectl get ds nvidia-dcgm-exporter -n onelens-agent --no-headers 2>/dev/null || true)
    if [ -n "$_dcgm_ds" ]; then
        echo "DaemonSet: $_dcgm_ds"
        _ds_key=$(kubectl get ds nvidia-dcgm-exporter -n onelens-agent -o jsonpath='{.spec.template.spec.affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms[0].matchExpressions[0].key}' 2>/dev/null || true)
        _ds_nodeselector=$(kubectl get ds nvidia-dcgm-exporter -n onelens-agent -o jsonpath='{.spec.template.spec.nodeSelector}' 2>/dev/null || true)
        echo "Affinity key: ${_ds_key:-none} | NodeSelector: ${_ds_nodeselector:-none}"
        _matching_nodes=$(kubectl get nodes -l "${_ds_key:-nvidia.com/gpu}" --no-headers 2>/dev/null | wc -l | tr -d '[:space:]')
        echo "Nodes matching affinity: $_matching_nodes"
    else
        echo "DaemonSet: NOT FOUND"
    fi
    # Pod status
    _dcgm_pods=$(kubectl get pods -n onelens-agent -l app=nvidia-dcgm-exporter -o wide --no-headers 2>/dev/null || true)
    if [ -n "$_dcgm_pods" ]; then
        echo "Pods:"
        echo "$_dcgm_pods" | while read -r line; do echo "  $line"; done
    else
        echo "Pods: NONE"
    fi
    # DaemonSet events (catches PSA FailedCreate — events are on the DaemonSet, not Pod)
    _ds_events=$(kubectl get events -n onelens-agent --field-selector involvedObject.kind=DaemonSet --no-headers 2>/dev/null | grep -i dcgm 2>/dev/null | tail -5 || true)
    if [ -n "$_ds_events" ]; then
        echo "DaemonSet events:"
        echo "$_ds_events" | while read -r line; do echo "  $line"; done
    fi
    # Pod events (image pull, scheduling failures)
    _pod_events=$(kubectl get events -n onelens-agent --field-selector involvedObject.kind=Pod --no-headers 2>/dev/null | grep -i dcgm 2>/dev/null | tail -5 || true)
    if [ -n "$_pod_events" ]; then
        echo "Pod events:"
        echo "$_pod_events" | while read -r line; do echo "  $line"; done
    fi
    # Container logs (if any pod exists)
    _dcgm_logs=$(kubectl logs -n onelens-agent -l app=nvidia-dcgm-exporter --tail=5 2>/dev/null || true)
    if [ -n "$_dcgm_logs" ]; then
        echo "Logs: $_dcgm_logs"
    fi
    # Registry reachability (from deployer pod — may differ from GPU node)
    _dcgm_registry="nvcr.io"
    if [ -n "$REGISTRY_URL" ]; then _dcgm_registry=$(echo "$REGISTRY_URL" | cut -d/ -f1); fi
    _registry_http=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 "https://${_dcgm_registry}/v2/" 2>/dev/null || echo "000")
    echo "Registry ${_dcgm_registry}: HTTP ${_registry_http}"
    # Prometheus PROF metric
    if [ -n "${PROM_QUERY_URL:-}" ]; then
        _prof_raw=$(_prom_query_raw 'count(DCGM_FI_PROF_GR_ENGINE_ACTIVE)' 2>/dev/null || true)
        _prof_has=$(echo "$_prof_raw" | grep -c '"value"' 2>/dev/null | head -1 || echo "0")
        _prof_has=$(echo "$_prof_has" | tr -d '[:space:]')
        echo "Prometheus PROF metric: $([ "${_prof_has:-0}" -gt 0 ] 2>/dev/null && echo 'PRESENT' || echo 'NOT FOUND')"
    fi
    echo "=== END DCGM DIAGNOSTICS ==="
fi

# Retry loop: if any pod OOMs after upgrade, bump that component and retry immediately
while true; do
    if [ $UPGRADE_EXIT -eq 0 ]; then
        # Poll for pods to stabilize — transient startup failures (OpenCost before
        # Prometheus) resolve in 30-60s. Shorter window than install.sh because
        # patching runs under activeDeadlineSeconds.
        _pods_ok=false
        for _poll in 1 2 3; do
            echo "Checking pod health (attempt $_poll/3)..."
            sleep 30
            if ! _detect_pod_failure; then
                _pods_ok=true
                break
            fi
            echo "  Pods not stable yet: $_FAIL_DIAG"
        done
        if [ "$_pods_ok" = "true" ]; then
            UPGRADE_FAILED=false
            break
        fi
        echo "Pods still failing after 90s: $_FAIL_DIAG"

        # OpenCost transient: crashes with FTL when Prometheus is unreachable during restart.
        # If Prometheus is now healthy, give OpenCost one extra restart cycle to recover.
        if [ "$_FAIL_COMPONENT" = "prometheus-opencost-exporter" ] && [ "$_FAIL_REASON" != "oom" ]; then
            _oc_logs=$(kubectl logs "$_FAIL_POD" -n onelens-agent --tail=10 2>/dev/null || true)
            if echo "$_oc_logs" | grep -qiE 'Failed to create Prometheus data source|connection refused.*prometheus'; then
                _prom_line=$(kubectl get pods -n onelens-agent --no-headers 2>/dev/null \
                    | awk -v p="$METRICS_COMPONENT" '$1 ~ p {print; exit}')
                _prom_ready_col=$(echo "$_prom_line" | awk '{print $2}')
                _prom_status_col=$(echo "$_prom_line" | awk '{print $3}')
                if [ "$_prom_status_col" = "Running" ] && echo "$_prom_ready_col" | grep -qE '^2/2$|^1/1$'; then
                    echo "OpenCost failing due to Prometheus dependency (transient). Prometheus is healthy — waiting for OpenCost to recover..."
                    sleep 30
                    if ! _detect_pod_failure; then
                        echo "OpenCost recovered after extended wait."
                        UPGRADE_FAILED=false
                        break
                    fi
                    echo "OpenCost still failing after extended wait: $_FAIL_DIAG"
                else
                    echo "OpenCost cannot start: Prometheus is not ready (${_prom_ready_col:-?} ${_prom_status_col:-unknown})."
                    echo "Root cause is Prometheus, not OpenCost. OpenCost will recover once Prometheus is healthy."
                fi
            fi
        fi
    else
        echo "Helm upgrade failed (exit $UPGRADE_EXIT)."
        if ! _detect_pod_failure; then
            echo "No specific pod failure detected. Pod status:"
            kubectl get pods -n onelens-agent --no-headers 2>/dev/null || true
            kubectl get events -n onelens-agent --sort-by='.lastTimestamp' --no-headers 2>/dev/null | tail -5 || true
            UPGRADE_FAILED=true
            break
        fi
        echo "Pod failure detected: $_FAIL_DIAG"
    fi

    # Only retry for OOM and CPU starvation failures
    if [ "$_FAIL_REASON" != "oom" ] && [ "$_FAIL_REASON" != "cpu_starved" ]; then
        echo "Failure is not resource-related (reason=$_FAIL_REASON). Not retrying."
        if [ -n "$_FAIL_POD" ]; then
            echo "--- Pod logs ---"
            kubectl logs "$_FAIL_POD" -n onelens-agent --previous --tail=20 2>/dev/null || \
                kubectl logs "$_FAIL_POD" -n onelens-agent --tail=20 2>/dev/null || true
            echo "--- Events ---"
            kubectl get events -n onelens-agent --field-selector "involvedObject.name=$_FAIL_POD" --no-headers 2>/dev/null | tail -5 || true
        fi
        UPGRADE_FAILED=true
        break
    fi

    # Check retry limit
    if [ "$_UPGRADE_RETRIES" -ge "$_MAX_UPGRADE_RETRIES" ]; then
        echo "${_FAIL_REASON}: exhausted $_MAX_UPGRADE_RETRIES retries. Component=$_FAIL_COMPONENT"
        echo "--- Final pod status ---"
        kubectl get pods -n onelens-agent --no-headers 2>/dev/null || true
        UPGRADE_FAILED=true
        break
    fi

    # A customer override is applied exactly as given; don't raise it
    _ovr_res=memory
    [ "$_FAIL_REASON" = "cpu_starved" ] && _ovr_res=cpu
    if _override_holds "$_FAIL_COMPONENT" "$_ovr_res"; then
        echo "$_FAIL_COMPONENT ${_FAIL_REASON}: its $_ovr_res is set by agentOverrides, so it is not raised. Raise it in agentOverrides if the pod keeps failing."
        UPGRADE_FAILED=true
        break
    fi

    # Bump the failing component's resource (CPU for starvation, memory for OOM)
    if [ "$_FAIL_REASON" = "cpu_starved" ]; then
        _bump_result=$(_bump_component_cpu "$_FAIL_COMPONENT")
        _resource_type="CPU"
    else
        _bump_result=$(_bump_component_memory "$_FAIL_COMPONENT")
        _resource_type="memory"
    fi
    _old_val=$(echo "$_bump_result" | awk '{print $1}')
    _new_val=$(echo "$_bump_result" | awk '{print $2}')
    _set_flags=$(echo "$_bump_result" | cut -d' ' -f3-)

    if [ "$_new_val" = "$_old_val" ]; then
        echo "$_FAIL_COMPONENT ${_FAIL_REASON}: at ${_resource_type} cap ($_old_val). Cannot bump further."
        UPGRADE_FAILED=true
        break
    fi

    _HELM_WAIT=$(helm_wait_seconds "$JOB_DEADLINE" "$(_job_elapsed)")
    if [ -z "$_HELM_WAIT" ]; then
        echo "$_FAIL_COMPONENT ${_FAIL_REASON}: no time left in this Job for another upgrade. The next run retries."
        UPGRADE_FAILED=true
        break
    fi
    [ "$_HELM_WAIT" -gt 180 ] && _HELM_WAIT=180

    _UPGRADE_RETRIES=$((_UPGRADE_RETRIES + 1))
    echo "${_FAIL_REASON} recovery (retry $_UPGRADE_RETRIES/$_MAX_UPGRADE_RETRIES): $_FAIL_COMPONENT ${_resource_type} $_old_val -> $_new_val"
    WAL_OOM_APPLIED=true

    RETRY_CMD="$HELM_CMD --timeout=${_HELM_WAIT}s $_set_flags"
    eval "$RETRY_CMD"
    UPGRADE_EXIT=$?
done

fi  # end SKIP_HELM_UPGRADE else block

# Clean up temp file
if [ -n "$CUSTOMER_VALUES_FILE" ] && [ -f "$CUSTOMER_VALUES_FILE" ]; then
    rm -f "$CUSTOMER_VALUES_FILE"
fi

# Wait for pods to stabilize after upgrade
echo "Waiting for pods to stabilize..."
STABLE=false
for i in 1 2 3 4 5 6; do
    sleep 10
    NOT_READY=$(kubectl get pods -n onelens-agent --no-headers 2>/dev/null \
        | grep -vE 'Completed|Error|Terminating' \
        | awk '{split($2,a,"/"); if (a[1] != a[2] || $3 != "Running") print}' || true)
    if [ -z "$NOT_READY" ]; then
        STABLE=true
        echo "All pods stable after $((i * 10))s"
        break
    fi
    echo "Check $i/6: some pods not ready yet..."
done
if [ "$STABLE" != "true" ]; then
    echo "WARNING: Pods did not fully stabilize within 60s"
fi

# If the upgrade retry loop flagged failure (e.g., OpenCost transient crash during
# Prometheus restart) but all pods recovered during the stabilization window above,
# reset the failure flag. OpenCost crashes with "connection refused" when Prometheus
# service IP is switching endpoints — this resolves in 30-60s, well within our 60s
# stabilization window. A genuine failure would still be non-Ready here.
if [ "$UPGRADE_FAILED" = "true" ] && [ "$STABLE" = "true" ]; then
    echo "Upgrade was flagged failed but all pods recovered. Resetting upgrade status."
    UPGRADE_FAILED=false
fi

# Report the customer overrides' outcome where the customer can read it:
#   kubectl -n onelens-agent get configmap onelens-agent-overrides-status -o yaml
# Written only when overrides exist, or existed (to show they were removed). Merge patch,
# so entrypoint.sh's requested_hash key is kept.
if [ "$OVERRIDES_DATA" != "{}" ] || kubectl get configmap onelens-agent-overrides-status -n onelens-agent >/dev/null 2>&1; then
    if [ "$SKIP_HELM_UPGRADE" = "true" ]; then
        _ovr_result="not applied: helm upgrade was skipped this run (resources were set with kubectl; images were not changed)"
    elif [ "$UPGRADE_FAILED" = "true" ]; then
        _ovr_result="helm upgrade failed; see patching logs"
    elif [ "$OVERRIDES_DATA" = "{}" ]; then
        _ovr_result="no overrides; OneLens manages all settings"
    else
        _ovr_result="applied"
    fi
    _ovr_ts=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
    _ovr_patch=$(jq -cn --arg a "$OVERRIDES_REPORT" --arg r "$OVERRIDES_REJECTED" --arg res "$_ovr_result" \
        --arg h "$OVERRIDES_HASH" --arg ts "$_ovr_ts" \
        '{data: {applied: $a, rejected: $r, result: $res, overrides_hash: $h, updated_at: $ts}}')
    kubectl patch configmap onelens-agent-overrides-status -n onelens-agent --type merge -p "$_ovr_patch" >/dev/null 2>&1 || \
        kubectl create configmap onelens-agent-overrides-status -n onelens-agent \
            --from-literal=applied="$OVERRIDES_REPORT" --from-literal=rejected="$OVERRIDES_REJECTED" \
            --from-literal=result="$_ovr_result" --from-literal=overrides_hash="$OVERRIDES_HASH" \
            --from-literal=updated_at="$_ovr_ts" >/dev/null 2>&1 || \
        echo "WARNING: could not write ConfigMap onelens-agent-overrides-status"
    echo "Customer overrides: $_ovr_result"
fi

# Deployer chart is NOT self-upgraded here. The deployer SA cannot grant itself
# broader RBAC permissions (Kubernetes escalation prevention), and patching.sh
# is fetched from the API every run so it's always the latest version regardless
# of the deployer image. The CronJob schedule and activeDeadlineSeconds are
# already patched via kubectl at the top of this script (Phase 3).
# If the deployer chart itself needs upgrading (e.g., new entrypoint.sh),
# it must be done by a cluster admin: helm upgrade onelensdeployer ...

# Get the chart version that was actually deployed
DEPLOYED_VERSION=$(helm list -n onelens-agent -o json 2>/dev/null | jq -r '.[0].chart' | sed 's/onelens-agent-//' || echo "unknown")

echo ""
echo "=== POST-PATCH ==="
echo "Chart: $DEPLOYED_VERSION | Tier: $TIER | Pods: $TOTAL_PODS | Labels: ${LABEL_MULTIPLIER}x"
echo "Retention: $PROMETHEUS_RETENTION | Size: $PROMETHEUS_RETENTION_SIZE | PVC: $PROMETHEUS_VOLUME_SIZE"
if [ "$WAL_OOM_APPLIED" = "true" ]; then
    echo "WAL OOM recovery: applied (Prometheus memory bumped 1.5x)"
fi
echo "Applied limits:"
echo "  prom: cpu=$PROMETHEUS_CPU_LIMIT mem=$PROMETHEUS_MEMORY_LIMIT"
echo "  ksm: cpu=$KSM_CPU_LIMIT mem=$KSM_MEMORY_LIMIT"
echo "  opencost: cpu=$OPENCOST_CPU_LIMIT mem=$OPENCOST_MEMORY_LIMIT"
echo "  agent: cpu=$ONELENS_CPU_LIMIT mem=$ONELENS_MEMORY_LIMIT"

# Pod health after upgrade (compact)
POST_NOT_HEALTHY=$(kubectl get pods -n onelens-agent --no-headers 2>/dev/null \
    | grep -vE 'Completed|Error|Terminating' \
    | awk '{split($2,a,"/"); if (a[1] != a[2] || $3 != "Running") print $1, $3}' || true)
if [ -n "$POST_NOT_HEALTHY" ]; then
    echo "WARNING: pods not ready after upgrade: $POST_NOT_HEALTHY"
else
    echo "All pods healthy"
fi

# ═══════════════════════════════════════════════════════════════════════════
# Agent CronJob Health Check — the data pipeline final mile
# ═══════════════════════════════════════════════════════════════════════════
# Without the agent CronJob sending data, Prometheus/KSM/OpenCost are useless.
# Check its health, diagnose failures, and fix what we can.

# diagnose_agent_pod_end "$pod" — what ended a failed agent pod, for pods killed from
# outside (exit 137 without OOMKilled, logs gone): the pod's own status reason/message
# (Evicted, node shutdown, ...), the DisruptionTarget condition the control plane sets when
# it evicts, preempts or garbage-collects a pod, and the node it ran on (still there or not,
# spot or on-demand, which pool). Prints nothing it can't read.
diagnose_agent_pod_end() {
    local pod="$1" pod_json node node_out
    pod_json=$(kubectl get pod "$pod" -n onelens-agent -o json 2>/dev/null) || return 0
    echo "$pod_json" | jq -r '
        "Pod status: phase=\(.status.phase // "-") reason=\(.status.reason // "-") message=\((.status.message // "-") | .[0:200])",
        (.status.conditions[]? | select(.type == "DisruptionTarget")
            | "DisruptionTarget: reason=\(.reason // "-") message=\((.message // "-") | .[0:200])")' 2>/dev/null || true
    # The pod's ephemeral-storage as admitted, next to the CronJob template's: when they differ,
    # something rewrote the pod at admission. Policy engines usually leave annotations naming
    # the policy (kyverno, gatekeeper).
    local pod_es tpl_es
    pod_es=$(echo "$pod_json" | jq -r --arg c "${AGENT_CONTAINER_NAME:-onelens-agent}" '
        ([.spec.containers[]? | select(.name == $c)][0].resources // {}) as $r
        | "\($r.requests["ephemeral-storage"] // "-")/\($r.limits["ephemeral-storage"] // "-")"' 2>/dev/null || true)
    tpl_es=$(kubectl get cronjob "${AGENT_CJ_NAME:-onelens-agent}" -n onelens-agent -o json 2>/dev/null | jq -r --arg c "${AGENT_CONTAINER_NAME:-onelens-agent}" '
        ([.spec.jobTemplate.spec.template.spec.containers[]? | select(.name == $c)][0].resources // {}) as $r
        | "\($r.requests["ephemeral-storage"] // "-")/\($r.limits["ephemeral-storage"] // "-")"' 2>/dev/null || true)
    if [ -n "$pod_es" ]; then
        echo "Ephemeral storage (request/limit): pod=$pod_es CronJob template=${tpl_es:--}"
        if [ -n "$tpl_es" ] && [ "${pod_es#*/}" != "${tpl_es#*/}" ] && [ "${pod_es#*/}" != "-" ] && [ "${tpl_es#*/}" != "-" ]; then
            echo "  The pod's limit differs from the template's: rewritten at admission (a mutating policy or webhook), or the pod predates the template"
        fi
    fi
    echo "$pod_json" | jq -r '.metadata.annotations // {} | to_entries[]
        | select(.key | test("kyverno|gatekeeper|mutat|policies"; "i"))
        | "Pod annotation: \(.key)=\(.value | tostring | .[0:200])"' 2>/dev/null || true
    node=$(echo "$pod_json" | jq -r '.spec.nodeName // empty' 2>/dev/null || true)
    [ -n "$node" ] || return 0
    if node_out=$(kubectl get node "$node" -o json 2>&1); then
        echo "$node_out" | jq -r --arg n "$node" '.metadata.labels // {} | . as $l |
            "Node: \($n) capacity=\($l["karpenter.sh/capacity-type"] // $l["eks.amazonaws.com/capacityType"] // (if $l["cloud.google.com/gke-spot"] == "true" or $l["cloud.google.com/gke-preemptible"] == "true" then "spot" else null end) // $l["kubernetes.azure.com/scalesetpriority"] // "unknown") pool=\($l["karpenter.sh/nodepool"] // $l["eks.amazonaws.com/nodegroup"] // $l["cloud.google.com/gke-nodepool"] // $l["agentpool"] // "-")"' 2>/dev/null || true
    elif echo "$node_out" | grep -qi 'notfound'; then
        echo "Node: $node (gone: the node was removed after the pod ran)"
    fi
    return 0
}

echo ""
echo "=== AGENT CRONJOB HEALTH ==="

AGENT_CJ_NAME="onelens-agent"
# Agent CronJob pods/jobs have numeric suffixes: onelens-agent-29564100-xxxxx
# Use this pattern to avoid matching deployment pods (onelens-agent-kube-state-metrics-*, etc.)
AGENT_POD_PATTERN="^${AGENT_CJ_NAME}-[0-9]"
AGENT_CJ_EXISTS=$(kubectl get cronjob "$AGENT_CJ_NAME" -n onelens-agent --no-headers 2>/dev/null || true)

if [ -n "$AGENT_CJ_EXISTS" ]; then
    # CronJob state
    AGENT_SUSPENDED=$(kubectl get cronjob "$AGENT_CJ_NAME" -n onelens-agent -o jsonpath='{.spec.suspend}' 2>/dev/null || echo "unknown")
    AGENT_LAST_SCHEDULE=$(kubectl get cronjob "$AGENT_CJ_NAME" -n onelens-agent -o jsonpath='{.status.lastScheduleTime}' 2>/dev/null || true)
    AGENT_BACKOFF=$(kubectl get cronjob "$AGENT_CJ_NAME" -n onelens-agent -o jsonpath='{.spec.jobTemplate.spec.backoffLimit}' 2>/dev/null || true)
    # Read actual container name from CronJob spec — NEVER via containers[0].name.
    # Sidecar injectors (Dynatrace, Istio) may insert at index 0; subsequent patches
    # use this name as the strategic-merge merge-key, so picking the sidecar would
    # silently target the wrong container. Try three resolution strategies in order.
    AGENT_CONTAINER_NAME=$(kubectl get cronjob "$AGENT_CJ_NAME" -n onelens-agent \
        -o jsonpath="{.spec.jobTemplate.spec.template.spec.containers[?(@.name==\"$AGENT_CJ_NAME\")].name}" 2>/dev/null || true)
    if [ -z "$AGENT_CONTAINER_NAME" ]; then
        AGENT_CONTAINER_NAME=$(kubectl get cronjob "$AGENT_CJ_NAME" -n onelens-agent \
            -o jsonpath='{.spec.jobTemplate.spec.template.spec.containers[*].name}' 2>/dev/null \
            | tr ' ' '\n' | grep 'onelens-agent' | head -1 || true)
    fi
    if [ -z "$AGENT_CONTAINER_NAME" ]; then
        AGENT_CONTAINER_NAME="$AGENT_CJ_NAME"
    fi

    echo "CronJob: schedule=$(kubectl get cronjob "$AGENT_CJ_NAME" -n onelens-agent -o jsonpath='{.spec.schedule}' 2>/dev/null) suspend=$AGENT_SUSPENDED lastSchedule=$AGENT_LAST_SCHEDULE backoffLimit=${AGENT_BACKOFF:-default} container=$AGENT_CONTAINER_NAME"

    # Fix: unsuspend if suspended
    if [ "$AGENT_SUSPENDED" = "true" ]; then
        echo "WARNING: Agent CronJob is suspended. Unsuspending..."
        kubectl patch cronjob "$AGENT_CJ_NAME" -n onelens-agent --type='merge' --field-manager='Helm' -p='{"spec":{"suspend":false}}' 2>/dev/null && \
            echo "Agent CronJob unsuspended" || echo "WARNING: Failed to unsuspend agent CronJob"
    fi

    # Fix: patch backoffLimit to 0 only if explicitly set to non-zero.
    # Don't patch if empty (not in spec) — avoids stealing field ownership from helm.
    if [ -n "$AGENT_BACKOFF" ] && [ "$AGENT_BACKOFF" != "0" ] 2>/dev/null; then
        echo "Patching agent CronJob backoffLimit from $AGENT_BACKOFF to 0..."
        kubectl patch cronjob "$AGENT_CJ_NAME" -n onelens-agent --type='merge' --field-manager='Helm' -p='{"spec":{"jobTemplate":{"spec":{"backoffLimit":0}}}}' 2>/dev/null && \
            echo "Agent CronJob backoffLimit patched" || echo "WARNING: Failed to patch agent backoffLimit"
    fi

    # Clean up stuck/orphaned agent Jobs that block concurrencyPolicy: Forbid.
    # With Forbid, the CronJob won't create a new Job while any previous Job is
    # "active". An active Job whose pod is stuck (Pending, ImagePullBackOff, etc.)
    # or whose pod was GC'd (orphaned Job) creates a permanent deadlock.
    # The old code (v2.1.67) only checked for pods in Pending/ContainerCreating —
    # missed ImagePullBackOff/Init states and orphaned Jobs entirely. This version
    # checks Jobs first (via .status.active), then inspects the pod state. It
    # deletes the JOB (not just the pod) to definitively clear the deadlock.
    # NEVER deletes a Job whose pod is Running — safe for 30-45 min agent runs.
    _active_agent_jobs=$(kubectl get jobs -n onelens-agent \
        -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.active}{"\n"}{end}' 2>/dev/null \
        | grep -E "^${AGENT_CJ_NAME}-[0-9]+ [1-9]" | awk '{print $1}' || true)
    for _stuck_job in $_active_agent_jobs; do
        _job_pod_line=$(kubectl get pods -n onelens-agent -l "job-name=$_stuck_job" --no-headers 2>/dev/null | head -1 || true)
        _pod_name=$(echo "$_job_pod_line" | awk '{print $1}')
        _pod_status=$(echo "$_job_pod_line" | awk '{print $3}')
        if [ -z "$_job_pod_line" ]; then
            echo "Orphaned agent Job $_stuck_job (no pod) — deleting to unblock CronJob"
            kubectl delete job "$_stuck_job" -n onelens-agent 2>/dev/null || true
        elif [ "$_pod_status" = "Running" ] || [ "$_pod_status" = "Completed" ]; then
            : # Pod is healthy or done — leave alone
        else
            # Pod is in a stuck state (Pending, ImagePullBackOff, Init:*, ErrImagePull, etc.)
            _pod_age_ts=$(kubectl get pod "$_pod_name" -n onelens-agent \
                -o jsonpath='{.metadata.creationTimestamp}' 2>/dev/null || true)
            _pod_age_secs=$(seconds_since "$_pod_age_ts" 2>/dev/null || echo "0")
            if [ "$_pod_age_secs" -gt 600 ] 2>/dev/null; then
                echo "Agent Job $_stuck_job stuck (pod=$_pod_name status=$_pod_status age=${_pod_age_secs}s) — deleting Job to unblock CronJob"
                kubectl delete job "$_stuck_job" -n onelens-agent 2>/dev/null || true
            else
                echo "WARNING: Agent Job $_stuck_job pod=$_pod_name status=$_pod_status age=${_pod_age_secs}s — waiting (< 10 min threshold)"
            fi
        fi
    done

    # Check recent agent Job pods (last 3 jobs)
    AGENT_JOBS=$(kubectl get jobs -n onelens-agent --no-headers 2>/dev/null \
        | grep -E "$AGENT_POD_PATTERN" | tail -3 || true)
    if [ -n "$AGENT_JOBS" ]; then
        echo "Recent agent jobs:"
        echo "$AGENT_JOBS" | awk '{printf "  %s %s\n", $1, $2}'

        # Find failed agent pods. ContainerStatusUnknown (the node went away under the pod) and
        # Evicted are failures too: without them the diagnosis below never ran for those pods.
        AGENT_FAILED_PODS=$(kubectl get pods -n onelens-agent --no-headers 2>/dev/null \
            | grep -E "$AGENT_POD_PATTERN" | grep -E 'Error|OOMKilled|CrashLoopBackOff|ContainerStatusUnknown|Evicted' | tail -3 || true)

        if [ -n "$AGENT_FAILED_PODS" ]; then
            echo "Failed agent pods:"
            echo "$AGENT_FAILED_PODS" | awk '{printf "  %s %s restarts=%s\n", $1, $3, $4}'

            # Diagnose the most recent failed pod
            AGENT_FAIL_POD=$(echo "$AGENT_FAILED_PODS" | tail -1 | awk '{print $1}')
            if [ -n "$AGENT_FAIL_POD" ]; then
                # Get termination reason and exit code via name-selector on
                # $AGENT_CONTAINER_NAME (resolved earlier with 3-stage fallback).
                # Reading containers[0] here would pick up a sidecar's status
                # on clusters with webhook injection.
                AGENT_TERM_REASON=$(kubectl get pod "$AGENT_FAIL_POD" -n onelens-agent \
                    -o jsonpath="{.status.containerStatuses[?(@.name==\"$AGENT_CONTAINER_NAME\")].state.terminated.reason}" 2>/dev/null || true)
                if [ -z "$AGENT_TERM_REASON" ]; then
                    AGENT_TERM_REASON=$(kubectl get pod "$AGENT_FAIL_POD" -n onelens-agent \
                        -o jsonpath="{.status.containerStatuses[?(@.name==\"$AGENT_CONTAINER_NAME\")].lastState.terminated.reason}" 2>/dev/null || true)
                fi
                AGENT_EXIT_CODE=$(kubectl get pod "$AGENT_FAIL_POD" -n onelens-agent \
                    -o jsonpath="{.status.containerStatuses[?(@.name==\"$AGENT_CONTAINER_NAME\")].state.terminated.exitCode}" 2>/dev/null || true)
                if [ -z "$AGENT_EXIT_CODE" ]; then
                    AGENT_EXIT_CODE=$(kubectl get pod "$AGENT_FAIL_POD" -n onelens-agent \
                        -o jsonpath="{.status.containerStatuses[?(@.name==\"$AGENT_CONTAINER_NAME\")].lastState.terminated.exitCode}" 2>/dev/null || true)
                fi
                # Read by container name — sidecar injection risk if we used containers[0].
                AGENT_MEM_LIMIT=$(kubectl get pod "$AGENT_FAIL_POD" -n onelens-agent \
                    -o jsonpath="{.spec.containers[?(@.name==\"$AGENT_CONTAINER_NAME\")].resources.limits.memory}" 2>/dev/null || true)

                echo "Diagnosis: pod=$AGENT_FAIL_POD reason=$AGENT_TERM_REASON exitCode=$AGENT_EXIT_CODE memLimit=$AGENT_MEM_LIMIT"
                diagnose_agent_pod_end "$AGENT_FAIL_POD"

                # Get events for the failed pod (FailedScheduling, ImagePull, eviction, etc.)
                AGENT_FAIL_EVENTS=$(kubectl get events -n onelens-agent --field-selector "involvedObject.name=$AGENT_FAIL_POD" --no-headers 2>/dev/null \
                    | grep -iE 'Failed|Error|OOM|Back|Evict|Kill|Preempt|Taint|Shutdown|NodeNotReady|Delet' | tail -5 || true)
                if [ -n "$AGENT_FAIL_EVENTS" ]; then
                    echo "--- Agent pod events ---"
                    echo "$AGENT_FAIL_EVENTS"
                    echo "--- end ---"
                fi

                # Get last log lines from the failed pod
                AGENT_FAIL_LOGS=$(kubectl logs "$AGENT_FAIL_POD" -n onelens-agent --tail=15 2>/dev/null || \
                    kubectl logs "$AGENT_FAIL_POD" -n onelens-agent --previous --tail=15 2>/dev/null || true)
                if [ -n "$AGENT_FAIL_LOGS" ]; then
                    echo "--- Agent pod logs (last 15 lines) ---"
                    echo "$AGENT_FAIL_LOGS"
                    echo "--- end ---"
                else
                    echo "WARNING: No logs available for agent pod $AGENT_FAIL_POD (pod may have been cleaned up)"
                fi

                # Fix: if cgroup CPU error, round CPU to next 100m via kubectl patch
                if [ "$AGENT_EXIT_CODE" = "128" ] && echo "$AGENT_FAIL_EVENTS" | grep -qiE 'cgroup.*cpu|cpu.*cgroup|cfs_quota' 2>/dev/null; then
                    # Read by container name — sidecar injection risk: if containers[0]
                    # is a sidecar with lower CPU, AGENT_NEW_CPU would be calculated from
                    # the sidecar's value and patch would downsize the agent's CPU.
                    AGENT_CPU_LIMIT=$(kubectl get pod "$AGENT_FAIL_POD" -n onelens-agent \
                        -o jsonpath="{.spec.containers[?(@.name==\"$AGENT_CONTAINER_NAME\")].resources.limits.cpu}" 2>/dev/null || true)
                    AGENT_CPU_MC=$(_cpu_to_millicores "${AGENT_CPU_LIMIT:-400m}")
                    if _override_holds onelens-agent cpu; then
                        echo "Agent cgroup CPU error, but agent CPU is set by agentOverrides; not changing it."
                    elif [ "$AGENT_CPU_MC" -ge "$_USAGE_CAP_CPU" ] 2>/dev/null; then
                        echo "Agent cgroup CPU error but already at cap (${AGENT_CPU_LIMIT}). Manual investigation needed."
                    else
                        # Round up to next 100m
                        AGENT_NEW_CPU=$(( ((AGENT_CPU_MC + 99) / 100) * 100 ))
                        if [ "$AGENT_NEW_CPU" -eq "$AGENT_CPU_MC" ]; then
                            AGENT_NEW_CPU=$((AGENT_CPU_MC + 100))
                        fi
                        # Cap at _USAGE_CAP_CPU
                        if [ "$AGENT_NEW_CPU" -gt "$_USAGE_CAP_CPU" ] 2>/dev/null; then
                            AGENT_NEW_CPU="$_USAGE_CAP_CPU"
                        fi
                        echo "Agent cgroup CPU error — patching CronJob CPU ${AGENT_CPU_LIMIT} -> ${AGENT_NEW_CPU}m"
                        # Read image by container name (not containers[0]) to avoid reading a
                        # sidecar image injected by Dynatrace/Istio. Strategic-merge patch uses
                        # name as merge key so it targets the right container, but a wrong image
                        # value would corrupt the CronJob (v2.1.65 sidecar bug — fixed v2.1.66).
                        AGENT_IMAGE=$(kubectl get cronjob "$AGENT_CJ_NAME" -n onelens-agent \
                            -o jsonpath="{.spec.jobTemplate.spec.template.spec.containers[?(@.name==\"$AGENT_CONTAINER_NAME\")].image}" 2>/dev/null || true)
                        if [ -z "$AGENT_IMAGE" ]; then
                            echo "WARNING: Skipping agent CronJob CPU patch — agent container image not found"
                        elif ! echo "$AGENT_IMAGE" | grep -q 'onelens-agent'; then
                            # Sanity guard: refuse if image doesn't look like an agent image
                            # (prevents re-applying a corrupted image from a prior bad patch).
                            echo "ERROR: Refusing to patch — agent image '$AGENT_IMAGE' does not look like an onelens-agent image."
                            echo "       Previous state: AGENT_CPU_LIMIT=${AGENT_CPU_LIMIT:-unset}"
                            echo "       May indicate CronJob corruption. Manual recovery required — contact support."
                        else
                            # MUST use --type='strategic' — see updater patch comment.
                            _agent_cpu_patch_err=$(kubectl patch cronjob "$AGENT_CJ_NAME" -n onelens-agent --type='strategic' --field-manager='Helm' -p="{
                              \"spec\":{\"jobTemplate\":{\"spec\":{\"template\":{\"spec\":{\"containers\":[{
                                \"name\":\"$AGENT_CONTAINER_NAME\",
                                \"image\":\"$AGENT_IMAGE\",
                                \"resources\":{\"requests\":{\"cpu\":\"${AGENT_NEW_CPU}m\"},\"limits\":{\"cpu\":\"${AGENT_NEW_CPU}m\"}}
                              }]}}}}}
                            }" 2>&1) && \
                                echo "Agent CronJob CPU patched to ${AGENT_NEW_CPU}m" || \
                                echo "WARNING: Failed to patch agent CronJob CPU: $_agent_cpu_patch_err"
                        fi
                    fi
                fi

                # Agent OOM memory: handled in pre-helm section via ONELENS_MEMORY_LIMIT bump.
                # kubectl patches to CronJobs get overwritten by the next helm upgrade (~5 min).
                # Bumping via helm --set is durable — _guard_memory preserves it on subsequent runs.
                # That bump fires only for a container OOMKilled at its limit. Exit 137 without
                # OOMKilled is a SIGKILL from outside (an eviction, or its node being removed),
                # and memory isn't raised for it, so it must not be reported as an OOM.
                if [ "$AGENT_TERM_REASON" = "OOMKilled" ]; then
                    if [ "$_AGENT_OOM_BUMPED" = "true" ]; then
                        echo "Agent OOM detected — memory already bumped in pre-helm section (${ONELENS_MEMORY_LIMIT})"
                    else
                        echo "Agent OOM detected — will be addressed on next patching run via helm upgrade"
                    fi
                elif echo "$AGENT_FAIL_LOGS" | grep -qiE 'out of memory|cannot allocate memory|MemoryError' 2>/dev/null; then
                    echo "Agent ran out of memory inside its process (see its logs) without being OOMKilled at its ${ONELENS_MEMORY_LIMIT} limit; memory is not raised for this"
                elif [ "$AGENT_EXIT_CODE" = "137" ]; then
                    echo "Agent killed from outside (exit 137, reason ${AGENT_TERM_REASON:-unknown}, not OOMKilled at its ${ONELENS_MEMORY_LIMIT} limit): likely evicted or its node was removed; memory not raised"
                fi
            fi
        else
            # Check if recent jobs all completed successfully
            AGENT_COMPLETED=$(echo "$AGENT_JOBS" | grep -c 'Complete' || true)
            AGENT_TOTAL=$(echo "$AGENT_JOBS" | wc -l | tr -d '[:space:]')
            echo "Agent jobs: $AGENT_COMPLETED/$AGENT_TOTAL completed successfully"

            # Check last completed pod for signs of empty/failed data export
            AGENT_LAST_POD=$(kubectl get pods -n onelens-agent --no-headers 2>/dev/null \
                | grep -E "$AGENT_POD_PATTERN" | grep 'Completed' | tail -1 | awk '{print $1}' || true)
            if [ -n "$AGENT_LAST_POD" ]; then
                AGENT_LAST_LOGS=$(kubectl logs "$AGENT_LAST_POD" -n onelens-agent --tail=5 2>/dev/null || true)
                if echo "$AGENT_LAST_LOGS" | grep -qiE 'failed|error|exception|0 processed' 2>/dev/null; then
                    echo "WARNING: Last completed agent pod may have issues:"
                    echo "$AGENT_LAST_LOGS"
                fi
            fi
        fi
    else
        echo "WARNING: No agent jobs found — CronJob may not be firing"
        # Check if CronJob has lastScheduleTime to distinguish "never fired" from "all cleaned up"
        if [ -z "$AGENT_LAST_SCHEDULE" ]; then
            echo "Agent CronJob has never been scheduled"
        else
            echo "Last scheduled: $AGENT_LAST_SCHEDULE — jobs may have been cleaned up by historyLimit"
        fi
    fi

    # Data staleness: check last successful agent pod completion
    AGENT_LAST_SUCCESS=$(kubectl get jobs -n onelens-agent --no-headers 2>/dev/null \
        | grep -E "$AGENT_POD_PATTERN" | grep 'Complete' | tail -1 | awk '{print $4}' || true)
    if [ -n "$AGENT_LAST_SUCCESS" ]; then
        echo "Last successful agent job: ${AGENT_LAST_SUCCESS} ago"
    else
        echo "WARNING: No completed agent jobs found — data pipeline may be down"
    fi

    # Trigger immediate agent run if data is stale and dependencies are healthy.
    # The agent CronJob runs hourly. If the last run failed, data is stale until
    # the next hourly trigger. Instead of waiting, create a one-off Job now.
    # Only trigger if:
    #   - Agent had failures (failed pods found) or no successful run recently
    #   - Prometheus and OpenCost are Running+Ready (agent needs both)
    #   - No agent Job is currently active (avoid duplicates)
    _should_trigger=false
    if [ -n "$AGENT_FAILED_PODS" ]; then
        _should_trigger=true
    elif [ -z "$AGENT_LAST_SUCCESS" ]; then
        _should_trigger=true
    else
        # Staleness check: if the last successful agent Job completed > 2 hours ago,
        # the agent is stale. The hourly CronJob should have produced a newer success
        # but didn't — likely silent failures (OOM, scheduling, ResourceQuota).
        # Trigger an immediate manual run to recover data freshness.
        _last_success_job=$(kubectl get jobs -n onelens-agent --no-headers 2>/dev/null \
            | grep -E "$AGENT_POD_PATTERN" | grep 'Complete' | tail -1 | awk '{print $1}' || true)
        if [ -n "$_last_success_job" ]; then
            _last_success_ts=$(kubectl get job "$_last_success_job" -n onelens-agent \
                -o jsonpath='{.status.completionTime}' 2>/dev/null || true)
            if [ -n "$_last_success_ts" ]; then
                _last_success_secs=$(seconds_since "$_last_success_ts" 2>/dev/null || echo "0")
                if [ "$_last_success_secs" -gt 7200 ] 2>/dev/null; then
                    _should_trigger=true
                    echo "Agent data stale (last success ${_last_success_secs}s ago > 2h threshold)"
                fi
            fi
        fi
    fi

    if [ "$_should_trigger" = "true" ]; then
        # Check if Prometheus and OpenCost are healthy
        _prom_ok=$(kubectl get pods -n onelens-agent --no-headers 2>/dev/null \
            | awk -v p="$METRICS_COMPONENT" '$1 ~ p {split($2,a,"/"); if(a[1]==a[2] && $3=="Running") print "yes"; exit}' || true)
        _oc_ok=$(kubectl get pods -n onelens-agent --no-headers 2>/dev/null \
            | awk '/opencost/{split($2,a,"/"); if(a[1]==a[2] && $3=="Running") print "yes"; exit}' || true)

        # Check no active agent Job running (includes scheduled and manually triggered jobs)
        _agent_active=$(kubectl get jobs -n onelens-agent --no-headers 2>/dev/null \
            | grep -E "^${AGENT_CJ_NAME}-" | grep -v 'Complete\|Failed' | head -1 || true)

        if [ "$_prom_ok" = "yes" ] && [ "$_oc_ok" = "yes" ] && [ -z "$_agent_active" ]; then
            # Clean up completed/failed manual jobs (not managed by CronJob historyLimit)
            kubectl delete jobs -n onelens-agent -l created-by=patching-manual-trigger 2>/dev/null || true

            echo "Triggering immediate agent run (last run failed/stale, dependencies healthy)..."
            _trigger_job="onelens-agent-manual-$(date +%s)"
            if kubectl create job "$_trigger_job" --from=cronjob/"$AGENT_CJ_NAME" -n onelens-agent 2>/dev/null; then
                kubectl label job "$_trigger_job" -n onelens-agent created-by=patching-manual-trigger 2>/dev/null || true
                echo "Agent job '$_trigger_job' created"
            else
                echo "WARNING: Failed to create manual agent job"
            fi
        elif [ -n "$_agent_active" ]; then
            echo "Agent job already active — skipping manual trigger"
        else
            echo "Skipping agent trigger — dependencies not ready (prom=$_prom_ok opencost=$_oc_ok)"
        fi
    fi
else
    echo "WARNING: Agent CronJob '$AGENT_CJ_NAME' not found"
fi

# Report final state via API — deployer version for fleet tracking, healthcheck status.
# For clusters already on v2.1.55+, patching_mode is managed via DB and should not be
# overwritten (e.g., customer may set a custom mode like "2AMUTC" for tracking).
# For older clusters (first time running v2.1.55+ patching.sh), set patching_mode to
# "healthcheck" so entrypoint.sh uses the lightweight healthcheck-first path.
echo "Reporting patching result..."
FINAL_DEPLOYER_VERSION="${DEPLOYER_VERSION:-unknown}"
current_timestamp=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
_deployed_minor=$(echo "$DEPLOYED_VERSION" | sed 's|^release/||; s/^v//; s/-.*//' | awk -F. '{print $3+0}' 2>/dev/null || echo "0")
if [ "$UPGRADE_FAILED" = "true" ]; then
    if [ "$_deployed_minor" -lt 55 ] 2>/dev/null || [ -z "$_deployed_minor" ]; then
        hc_payload=$(jq -n \
            --arg reg_id "$REGISTRATION_ID" \
            --arg token "$CLUSTER_TOKEN" \
            --arg dv "${FINAL_DEPLOYER_VERSION:-unknown}" \
            '{registration_id: $reg_id, cluster_token: $token, update_data: {patching_enabled: true, deployer_version: $dv, patching_mode: "healthcheck"}}')
    else
        hc_payload=$(jq -n \
            --arg reg_id "$REGISTRATION_ID" \
            --arg token "$CLUSTER_TOKEN" \
            --arg dv "${FINAL_DEPLOYER_VERSION:-unknown}" \
            '{registration_id: $reg_id, cluster_token: $token, update_data: {patching_enabled: true, deployer_version: $dv}}')
    fi
else
    if [ "$_deployed_minor" -lt 55 ] 2>/dev/null || [ -z "$_deployed_minor" ]; then
        hc_payload=$(jq -n \
            --arg reg_id "$REGISTRATION_ID" \
            --arg token "$CLUSTER_TOKEN" \
            --arg dv "${FINAL_DEPLOYER_VERSION:-unknown}" \
            --arg ts "$current_timestamp" \
            '{registration_id: $reg_id, cluster_token: $token, update_data: {patching_enabled: true, deployer_version: $dv, healthcheck_failures: 0, last_healthy_at: $ts, patching_mode: "healthcheck"}}')
    else
        hc_payload=$(jq -n \
            --arg reg_id "$REGISTRATION_ID" \
            --arg token "$CLUSTER_TOKEN" \
            --arg dv "${FINAL_DEPLOYER_VERSION:-unknown}" \
            --arg ts "$current_timestamp" \
            '{registration_id: $reg_id, cluster_token: $token, update_data: {patching_enabled: true, deployer_version: $dv, healthcheck_failures: 0, last_healthy_at: $ts}}')
    fi
fi
curl -s --max-time 10 --location --request PUT \
    "${API_BASE_URL:-https://api-in.onelens.cloud}/v1/kubernetes/cluster-version" \
    --header 'Content-Type: application/json' \
    --data "$hc_payload" >/dev/null 2>&1 && \
    echo "Patching result reported (deployer: ${FINAL_DEPLOYER_VERSION:-unknown})" || \
    echo "WARNING: Failed to report patching result (API call failed)"

echo ""
if [ "$UPGRADE_FAILED" = "true" ]; then
    echo "Patching incomplete (upgrade failed). Chart: $DEPLOYED_VERSION | Pods: $TOTAL_PODS | Tier: $TIER"
    echo "5-min schedule set. Next healthcheck will retry."
    exit 1
fi
echo "Patching complete. Chart: $DEPLOYED_VERSION | Pods: $TOTAL_PODS | Tier: $TIER"

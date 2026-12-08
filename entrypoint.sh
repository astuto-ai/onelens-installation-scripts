#!/bin/bash

# Credentials (REGISTRATION_ID, CLUSTER_TOKEN, API_BASE_URL, GCP_API_KEY) come from Secret
# onelens-agent-secrets. Deployer charts from 2.1.138 mount it read-only as files (CIS
# Kubernetes 5.4.1: secrets as files, not environment variables); older charts inject the
# same keys as env vars, which still work. A value read from a file is kept in an
# unexported shell variable, so curl, kubectl and helm don't get it in their environment.
ONELENS_SECRETS_DIR="${ONELENS_SECRETS_DIR:-/var/run/secrets/onelens}"
for _key in REGISTRATION_ID CLUSTER_TOKEN API_BASE_URL GCP_API_KEY; do
    [ -e "$ONELENS_SECRETS_DIR/$_key" ] || continue
    if ! _val=$(cat "$ONELENS_SECRETS_DIR/$_key" 2>/dev/null); then
        echo "WARNING: cannot read $ONELENS_SECRETS_DIR/$_key"
        continue
    fi
    unset "$_key"
    printf -v "$_key" '%s' "$_val"
done
unset _key _val

# Global API endpoint
# Driven by API_BASE_URL (from onelens-agent-secrets) so relocated/air-gapped installs
# reach the configured control plane, not the default infra.
API_ENDPOINT="${API_BASE_URL:-https://api-in.onelens.cloud}"

# Proxy Configuration
# If proxy env vars are set (injected by the deployer Helm chart), augment NO_PROXY
# with K8s internal addresses that must bypass the proxy.
# Guard: skip if already augmented (entrypoint.sh runs before install.sh/patching.sh).
if [ -n "${HTTP_PROXY:-}" ] || [ -n "${HTTPS_PROXY:-}" ] || [ -n "${NO_PROXY:-}" ]; then
    if [[ "${NO_PROXY:-}" != *".svc.cluster.local"* ]]; then
        echo "Proxy configuration detected."
        _K8S_NO_PROXY="localhost,127.0.0.1,.svc,.svc.cluster.local,${KUBERNETES_SERVICE_HOST:-},169.254.169.254,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16"
        if [ -n "${NO_PROXY:-}" ]; then
            export NO_PROXY="${NO_PROXY},${_K8S_NO_PROXY}"
        else
            export NO_PROXY="$_K8S_NO_PROXY"
        fi
        export no_proxy="$NO_PROXY"
    fi
    echo "  HTTP_PROXY=${HTTP_PROXY:-}"
    echo "  HTTPS_PROXY=${HTTPS_PROXY:-}"
    echo "  NO_PROXY=$NO_PROXY"
fi

# Function to update cluster version logs
update_cluster_logs() {
    local message="$1"
    # Truncate to 10000 chars to stay within DB column limits
    if [ ${#message} -gt 10000 ]; then
        message="[truncated]...${message: -9900}"
    fi
    # Use jq to safely escape the message for JSON (handles newlines, quotes, etc.)
    local payload
    payload=$(jq -n \
        --arg reg_id "$REGISTRATION_ID" \
        --arg token "$CLUSTER_TOKEN" \
        --arg logs "$message" \
        '{registration_id: $reg_id, cluster_token: $token, update_data: {logs: $logs}}')
    curl -s --location --request PUT "${API_ENDPOINT}/v1/kubernetes/cluster-version" \
        --header 'Content-Type: application/json' \
        --data "$payload" >/dev/null
}

# patching.sh is fetched from the git tag of the cluster's patching_version. Scripts from
# before 2.1.138 read credentials only from the environment, so when the credentials came
# from files, pass them to that one process. Newer scripts read the files themselves.
run_patching_script() {
    if grep -q 'ONELENS_SECRETS_DIR' "./$SCRIPT_NAME"; then
        ./"$SCRIPT_NAME"
    else
        REGISTRATION_ID="$REGISTRATION_ID" CLUSTER_TOKEN="$CLUSTER_TOKEN" \
            API_BASE_URL="${API_BASE_URL:-}" GCP_API_KEY="${GCP_API_KEY:-}" ./"$SCRIPT_NAME"
    fi
}

echo "deployment_type: $deployment_type"

# Check the deployment_type environment variables
if [ "$deployment_type" = "job" ]; then
  SCRIPT_NAME="install.sh"
  # For job deployment, use the script available in the image
  if [ -f "./$SCRIPT_NAME" ]; then
    echo "Using local $SCRIPT_NAME from image"
    chmod +x "./$SCRIPT_NAME"
    if  "./$SCRIPT_NAME"; then
      echo "Script executed successfully"
      exit 0
    else
      echo "Script execution failed"
      exit 1
    fi

  else
    echo "Error: Local $SCRIPT_NAME not found in image"
    exit 1
  fi
elif [ "$deployment_type" = "cronjob" ]; then
  SCRIPT_NAME="patching.sh"

  # If secret doesn't exist (install not completed), exit gracefully
  if [ -z "${REGISTRATION_ID:-}" ] || [ -z "${CLUSTER_TOKEN:-}" ]; then
      echo "Credentials not available — install has not completed yet."
      echo "The deployer job must finish successfully before the updater can run."
      exit 0
  fi

  # Check cluster version and patching status from API
  API_RESPONSE=$(curl -s --location --request POST "${API_ENDPOINT}/v1/kubernetes/cluster-version" \
    --header 'Content-Type: application/json' \
    --data '{
      "registration_id": "'"$REGISTRATION_ID"'",
      "cluster_token": "'"$CLUSTER_TOKEN"'"
    }')

  if [ $? -ne 0 ] || [ -z "$API_RESPONSE" ]; then
    echo "Error: Failed to reach cluster-version API"
    update_cluster_logs "Failed to fetch cluster version from API"
    exit 1
  fi

  patching_enabled=$(echo "$API_RESPONSE" | jq -r '.data.patching_enabled')
  current_version=$(echo "$API_RESPONSE" | jq -r '.data.current_version')
  patching_version=$(echo "$API_RESPONSE" | jq -r '.data.patching_version')
  patching_mode=$(echo "$API_RESPONSE" | jq -r '.data.patching_mode // empty')
  healthcheck_failures=$(echo "$API_RESPONSE" | jq -r '.data.healthcheck_failures // "0"')

  # Detect deployer chart version from CronJob image tag (helm not available in this image)
  DEPLOYER_VERSION=$(kubectl get cronjob onelensupdater -n onelens-agent \
      -o jsonpath='{.spec.jobTemplate.spec.template.spec.containers[?(@.name=="onelensupdater")].image}' \
      2>/dev/null | sed 's/.*://' | sed 's/^v//')
  DEPLOYER_VERSION="${DEPLOYER_VERSION:-unknown}"

  echo "Cluster version: $current_version, patching version: $patching_version, enabled: $patching_enabled, mode: ${patching_mode:-oneshot}, deployer: $DEPLOYER_VERSION"

  # ─── Mode routing ───────────────────────────────────────────────────
  # STRICT: only literal "healthcheck" activates new mode.
  # Any other value (null, empty, "oneshot", garbage) → current oneshot behavior.
  # This ensures safe backward compatibility before backend deploys the column.

  if [ "$patching_mode" = "healthcheck" ]; then
    # ═══════════════════════════════════════════════════════════════════
    # HEALTHCHECK MODE — lightweight local check, remediate only if needed
    # ═══════════════════════════════════════════════════════════════════
    echo "Running healthcheck..."

    # Wait briefly for K8s API and DNS to be ready (pod just started)
    sleep 5

    UNHEALTHY_REASONS=""

    # Check 1: All pods Running and Ready
    # Filter out terminal job/cronjob pods (Completed, Error) and DCGM exporter pods.
    # DCGM is a monitoring sidecar — its failures (PSA, image pull) should not
    # trigger full patching.sh remediation for core components.
    # Job pods that are still starting are skipped for their first 10 minutes: the
    # agent CronJob fires at :00 together with this one, and its pod is often still
    # ContainerCreating (image pull after a release or on a new node). A job pod stuck
    # longer, or failing (OOMKilled, ImagePullBackOff), still counts.
    # --show-labels appends LABELS as the last column, so AGE is $(NF-1).
    NOT_READY=$(kubectl get pods -n onelens-agent --no-headers --show-labels 2>/dev/null \
        | grep -vE 'Completed|Error|Terminating|nvidia-dcgm-exporter' \
        | awk '{
            split($2,a,"/"); if (a[1] == a[2] && $3 == "Running") next
            age = $(NF-1)
            young = (age ~ /^[0-9]+s$/ || (age ~ /^[0-9]+m([0-9]+s)?$/ && age + 0 < 10))
            if ($NF ~ /job-name=/ && $3 ~ /^(Pending|ContainerCreating|PodInitializing|Init:[0-9])/ && young) next
            print $1 " (" $3 ")"
        }' || true)
    if [ -n "$NOT_READY" ]; then
        UNHEALTHY_REASONS="${UNHEALTHY_REASONS}Pods not ready: ${NOT_READY}\n"
    fi

    # Check 2: Prometheus/VictoriaMetrics healthy
    PROM_SVC=$(kubectl get svc -n onelens-agent --no-headers 2>/dev/null \
        | awk '/prometheus-server/{print $1; exit}' || true)
    if [ -n "$PROM_SVC" ]; then
        _HEALTH_URL="${PROMETHEUS_HEALTH_CHECKER_URL:-http://${PROM_SVC}.onelens-agent.svc.cluster.local:80/-/healthy}"
        PROM_HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 "$_HEALTH_URL" 2>/dev/null || echo "000")
        if [ "$PROM_HTTP_CODE" != "200" ]; then
            UNHEALTHY_REASONS="${UNHEALTHY_REASONS}Prometheus unhealthy (HTTP ${PROM_HTTP_CODE})\n"
        fi
    else
        UNHEALTHY_REASONS="${UNHEALTHY_REASONS}Prometheus service not found\n"
    fi

    # Check 3: OpenCost healthy (older versions return "ok" body, newer return empty body with HTTP 200)
    OPENCOST_HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 "http://onelens-agent-prometheus-opencost-exporter.onelens-agent.svc.cluster.local:9003/healthz" 2>/dev/null || echo "000")
    if [ "$OPENCOST_HTTP_CODE" != "200" ]; then
        UNHEALTHY_REASONS="${UNHEALTHY_REASONS}OpenCost unhealthy (HTTP ${OPENCOST_HTTP_CODE})\n"
    fi

    # Check 4: Pushgateway healthy (returns "OK" body, not "healthy")
    PGW_HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 "http://onelens-agent-prometheus-pushgateway.onelens-agent.svc.cluster.local:9091/-/healthy" 2>/dev/null || echo "000")
    if [ "$PGW_HTTP_CODE" != "200" ]; then
        UNHEALTHY_REASONS="${UNHEALTHY_REASONS}Pushgateway unhealthy (HTTP ${PGW_HTTP_CODE})\n"
    fi

    # Check 5: Version match (normalize: strip leading v and release/ prefix)
    if [ -n "$patching_version" ] && [ "$patching_version" != "null" ]; then
        _norm_current=$(echo "$current_version" | sed 's|^release/||' | sed 's|^v||')
        _norm_patching=$(echo "$patching_version" | sed 's|^release/||' | sed 's|^v||')
        if [ "$_norm_current" != "$_norm_patching" ]; then
            UNHEALTHY_REASONS="${UNHEALTHY_REASONS}Version mismatch: current=$current_version target=$patching_version\n"
        fi
    fi

    # Check 6: customer overrides changed. The deployer chart renders agentOverrides into
    # ConfigMap onelens-agent-overrides and patching.sh applies it, but a healthy cluster
    # never runs patching.sh, so a change would wait for the next failure. Compare a hash
    # of the overrides with the one recorded when a run was last started for them
    # (requested_hash, written below just before patching.sh runs). Recording it before
    # the run means each change triggers one run: an override that can't be applied, or a
    # patching.sh too old to know overrides, doesn't re-trigger every 5 minutes. A read
    # error other than "not found" skips the check rather than guessing.
    _OVERRIDES_CHANGED=false
    _ovr_out=$(kubectl get configmap onelens-agent-overrides -n onelens-agent -o json 2>&1)
    if [ $? -eq 0 ]; then
        _ovr_data=$(echo "$_ovr_out" | jq -cS '.data // {}' 2>/dev/null || true)
    elif echo "$_ovr_out" | grep -q 'NotFound'; then
        _ovr_data='{}'
    else
        _ovr_data=""
    fi
    _ovr_prev_out=$(kubectl get configmap onelens-agent-overrides-status -n onelens-agent -o jsonpath='{.data.requested_hash}' 2>&1)
    if [ $? -eq 0 ]; then
        _ovr_prev="$_ovr_prev_out"
    elif echo "$_ovr_prev_out" | grep -q 'NotFound'; then
        _ovr_prev=""
    else
        _ovr_data=""
    fi
    if [ -n "$_ovr_data" ] && { [ "$_ovr_data" != "{}" ] || [ -n "$_ovr_prev" ]; }; then
        OVERRIDES_HASH=$(printf '%s' "$_ovr_data" | sha256sum | awk '{print $1}')
        if [ "$OVERRIDES_HASH" != "$_ovr_prev" ]; then
            UNHEALTHY_REASONS="${UNHEALTHY_REASONS}Overrides changed (onelens-agent-overrides)\n"
            _OVERRIDES_CHANGED=true
        fi
    fi

    # ─── Routing: healthy vs unhealthy ────────────────────────────────
    if [ -z "$UNHEALTHY_REASONS" ]; then
        # ALL HEALTHY — check if sizing evaluation is overdue before final verdict
        echo "All healthchecks passed"

        # Check if sizing evaluation is overdue (every 6 hours)
        # Feature-flagged: only runs when ENABLE_PERIODIC_SIZING=true
        if [ "${ENABLE_PERIODIC_SIZING:-}" = "true" ]; then
            # Prefer last_sizing_run (written every patching.sh run) so we don't
            # reset the 72h full-eval cycle. Fall back to last_full_evaluation for
            # clusters that predate the last_sizing_run field.
            _sizing_last_run=$(kubectl get configmap onelens-agent-sizing-state -n onelens-agent \
                -o jsonpath='{.data.last_sizing_run}' 2>/dev/null || true)
            if [ -z "$_sizing_last_run" ]; then
                _sizing_last_run=$(kubectl get configmap onelens-agent-sizing-state -n onelens-agent \
                    -o jsonpath='{.data.last_full_evaluation}' 2>/dev/null || true)
            fi
            if [ -n "$_sizing_last_run" ]; then
                # GNU date, then BSD date, then busybox date (the image is Alpine: busybox
                # -d rejects the trailing Z and has no -j, only -D)
                _sizing_epoch=$(date -u -d "$_sizing_last_run" +%s 2>/dev/null || \
                    date -u -jf "%Y-%m-%dT%H:%M:%SZ" "$_sizing_last_run" +%s 2>/dev/null || \
                    date -u -D "%Y-%m-%dT%H:%M:%SZ" -d "$_sizing_last_run" +%s 2>/dev/null || true)
                if ! [[ "$_sizing_epoch" =~ ^[0-9]+$ ]]; then
                    # Unparseable: skip the check. Treating it as epoch 0 made every run
                    # overdue and ran patching.sh (and a helm upgrade) every 5 minutes.
                    echo "WARNING: could not parse last sizing run '$_sizing_last_run', skipping the overdue check"
                else
                    _sizing_age_secs=$(( $(date -u +%s) - _sizing_epoch ))
                    _SIX_HOURS_IN_SEC=21600
                    _GRACE_PERIOD_IN_SEC=1800  # 30 minutes
                    if [ "$_sizing_age_secs" -ge $((_SIX_HOURS_IN_SEC + _GRACE_PERIOD_IN_SEC)) ]; then
                        echo "Sizing evaluation overdue (last run: $_sizing_last_run, ${_sizing_age_secs}s ago)"
                        UNHEALTHY_REASONS="Sizing evaluation overdue\n"
                    fi
                fi
            fi
        fi
    fi

    if [ -z "$UNHEALTHY_REASONS" ]; then
        # TRULY HEALTHY — send heartbeat and manage GPU lifecycle

        # PUT heartbeat every run — we're already POSTing every 5 min anyway,
        # so the extra write is negligible. Keeps last_healthy_at fresh for
        # stale-cluster detection (if last_healthy_at > 10 min old → cluster is dead).
        current_timestamp=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
        payload=$(jq -n \
            --arg reg_id "$REGISTRATION_ID" \
            --arg token "$CLUSTER_TOKEN" \
            --arg ts "$current_timestamp" \
            --arg dv "$DEPLOYER_VERSION" \
            '{registration_id: $reg_id, cluster_token: $token, update_data: {logs: "healthy", last_healthy_at: $ts, healthcheck_failures: 0, deployer_version: $dv}}')
        curl -s --max-time 10 --location --request PUT "${API_ENDPOINT}/v1/kubernetes/cluster-version" \
            --header 'Content-Type: application/json' \
            --data "$payload" >/dev/null 2>&1 || true

        # --- GPU: DCGM exporter lifecycle (only when gpu.enabled=true) ---
        # GPU monitoring is opt-in. Read gpu.enabled from Helm values to decide
        # whether to deploy/maintain DCGM or clean up a previously auto-deployed instance.
        # Non-fatal — failures don't affect healthcheck result.
        _gpu_enabled=$(helm get values onelens-agent -n onelens-agent -o json 2>/dev/null \
            | jq -r '.["onelens-agent"].gpu.enabled // "false"' 2>/dev/null || echo "false")
        if [ "$_gpu_enabled" = "true" ]; then
            _gpu_caps=$(kubectl get nodes --chunk-size=100 -o custom-columns='GPU:.status.capacity.nvidia\.com/gpu' --no-headers 2>/dev/null || true)
            _gpu_node_count=0
            if [ -n "$_gpu_caps" ]; then
                _gpu_node_count=$(echo "$_gpu_caps" | awk '$1 != "<none>" && $1+0 > 0 {c++} END {print c+0}')
            fi
            if [ "$_gpu_node_count" -gt 0 ]; then
                # Discover GPU node label for DaemonSet scheduling
                _gpu_label_key=""
                _gpu_node_name=$(kubectl get nodes --chunk-size=100 -o custom-columns='NAME:.metadata.name,GPU:.status.capacity.nvidia\.com/gpu' --no-headers 2>/dev/null | awk '$2 != "<none>" && $2+0 > 0 {print $1; exit}' || true)
                if [ -n "$_gpu_node_name" ]; then
                    _gpu_node_json=$(kubectl get node "$_gpu_node_name" -o json 2>/dev/null || true)
                    # Search for any label starting with nvidia.com/gpu (covers all NVIDIA conventions)
                    _gpu_label_key=$(echo "$_gpu_node_json" | jq -r '.metadata.labels | keys[] | select(startswith("nvidia.com/gpu"))' 2>/dev/null | head -1 || true)
                    # Fallback: cloud-specific labels
                    if [ -z "$_gpu_label_key" ]; then
                        for _label in "feature.node.kubernetes.io/pci-10de.present" "cloud.google.com/gke-accelerator"; do
                            _val=$(echo "$_gpu_node_json" | jq -r --arg l "$_label" '.metadata.labels[$l] // empty' 2>/dev/null || true)
                            if [ -n "$_val" ]; then
                                _gpu_label_key="$_label"
                                break
                            fi
                        done
                    fi
                fi

                # Check for customer-managed DCGM (standalone + GPU Operator labels)
                _dcgm_by_app=$(kubectl get pods --all-namespaces -l app=nvidia-dcgm-exporter --no-headers 2>/dev/null | grep -v "^onelens-agent " | wc -l | tr -d '[:space:]')
                _dcgm_by_operator=$(kubectl get pods --all-namespaces -l app.kubernetes.io/component=dcgm-exporter --no-headers 2>/dev/null | grep -v "^onelens-agent " | wc -l | tr -d '[:space:]')
                _dcgm_other=$(( _dcgm_by_app > _dcgm_by_operator ? _dcgm_by_app : _dcgm_by_operator ))
                if [ "$_dcgm_other" -eq 0 ] && [ -n "$_gpu_label_key" ]; then
                    # No customer DCGM + known label found — ensure ours exists
                    if ! kubectl get ds nvidia-dcgm-exporter -n onelens-agent --no-headers 2>/dev/null | grep -q .; then
                        _registry_url=$(kubectl get cm onelens-agent-env -n onelens-agent -o jsonpath='{.data.REGISTRY_URL}' 2>/dev/null || true)
                        _dcgm_image="nvcr.io/nvidia/k8s/dcgm-exporter:3.3.9-3.6.1-ubuntu22.04"
                        if [ -n "$_registry_url" ]; then
                            _dcgm_image="$_registry_url/dcgm-exporter:3.3.9-3.6.1-ubuntu22.04"
                        fi
                        echo "GPU: deploying DCGM exporter ($_gpu_node_count GPU nodes, label: $_gpu_label_key)"
                        kubectl apply -n onelens-agent -f - <<DCGM_EOF 2>&1 || echo "  WARNING: DCGM deploy failed (non-fatal)"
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
                  - key: $_gpu_label_key
                    operator: Exists
      tolerations:
        - operator: Exists
      containers:
        - name: dcgm-exporter
          image: $_dcgm_image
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
                    fi
                fi
            else
                # No GPU nodes — clean up our DCGM if it exists
                if kubectl get ds -n onelens-agent -l app=nvidia-dcgm-exporter,managed-by=onelens --no-headers 2>/dev/null | grep -q .; then
                    echo "GPU: cleaning up DCGM exporter (no GPU nodes)"
                    kubectl delete ds -n onelens-agent -l app=nvidia-dcgm-exporter,managed-by=onelens 2>/dev/null || true
                    kubectl delete svc -n onelens-agent -l app=nvidia-dcgm-exporter,managed-by=onelens 2>/dev/null || true
                fi
            fi
        else
            # GPU disabled — clean up any previously auto-deployed DCGM (from before this flag existed)
            if kubectl get ds -n onelens-agent -l app=nvidia-dcgm-exporter,managed-by=onelens --no-headers 2>/dev/null | grep -q .; then
                echo "GPU: cleaning up DCGM exporter (gpu.enabled is not true)"
                kubectl delete ds -n onelens-agent -l app=nvidia-dcgm-exporter,managed-by=onelens 2>/dev/null || true
                kubectl delete svc -n onelens-agent -l app=nvidia-dcgm-exporter,managed-by=onelens 2>/dev/null || true
            fi
        fi

        exit 0
    fi

    # UNHEALTHY — log reasons and proceed to fetch patching.sh for remediation
    echo "Healthcheck FAILED:"
    printf "  %b" "$UNHEALTHY_REASONS"
    echo "Triggering remediation..."

    # Fetch the patching script from API
    echo "Fetching patching script..."
    API_RESPONSE_SCRIPT=$(curl -s --location --request POST "${API_ENDPOINT}/v1/kubernetes/patching-script" \
      --header 'Content-Type: application/json' \
      --data '{
        "registration_id": "'"$REGISTRATION_ID"'",
        "cluster_token": "'"$CLUSTER_TOKEN"'"
      }')

    echo "$API_RESPONSE_SCRIPT" | jq -e -r '.data.script_content' > "./$SCRIPT_NAME" 2>/dev/null

    if [ $? -ne 0 ] || [ ! -s "./$SCRIPT_NAME" ]; then
      echo "Could not fetch patching script for version $patching_version"
      # Determine if the cluster is operationally healthy (only version mismatch)
      # or genuinely unhealthy (pods down, services failing)
      # A pending overrides change also leaves the cluster operationally healthy
      _non_version_reasons=$(printf "%b" "$UNHEALTHY_REASONS" | grep -v "Version mismatch" | grep -v "Overrides changed" || true)
      if [ -z "$_non_version_reasons" ]; then
          # Only version mismatch — pods and services are healthy
          echo "  Cluster is operationally healthy on $current_version. Version upgrade will retry on next run."
          current_timestamp=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
          payload=$(jq -n \
              --arg reg_id "$REGISTRATION_ID" \
              --arg token "$CLUSTER_TOKEN" \
              --arg ts "$current_timestamp" \
              --arg dv "$DEPLOYER_VERSION" \
              --arg logs "Script fetch failed for $patching_version (cluster healthy on $current_version)" \
              '{registration_id: $reg_id, cluster_token: $token, update_data: {logs: $logs, last_healthy_at: $ts, deployer_version: $dv}}')
          curl -s --max-time 10 --location --request PUT "${API_ENDPOINT}/v1/kubernetes/cluster-version" \
              --header 'Content-Type: application/json' \
              --data "$payload" >/dev/null 2>&1 || true
          exit 0
      else
          # Cluster has real health issues AND script fetch failed — cannot remediate
          echo "  Cluster has health issues that cannot be remediated (script fetch failed):"
          printf "  %b" "$UNHEALTHY_REASONS"
          UNHEALTHY_SUMMARY=$(printf "%b" "$UNHEALTHY_REASONS" | tr '\n' '; ')
          NEW_FAILURES=$(( ${healthcheck_failures:-0} + 1 ))
          FAIL_MSG="Script fetch failed for $patching_version AND cluster unhealthy: ${UNHEALTHY_SUMMARY}"
          payload=$(jq -n \
              --arg reg_id "$REGISTRATION_ID" \
              --arg token "$CLUSTER_TOKEN" \
              --arg logs "$FAIL_MSG" \
              --argjson hcf "$NEW_FAILURES" \
              '{registration_id: $reg_id, cluster_token: $token, update_data: {logs: $logs, healthcheck_failures: $hcf}}')
          curl -s --max-time 10 --location --request PUT "${API_ENDPOINT}/v1/kubernetes/cluster-version" \
              --header 'Content-Type: application/json' \
              --data "$payload" >/dev/null 2>&1 || true
          exit 1
      fi
    fi

    echo "Patching script downloaded, executing for remediation..."
    chmod +x "./$SCRIPT_NAME"

    # Record that a run was started for these overrides (see Check 6)
    if [ "$_OVERRIDES_CHANGED" = "true" ]; then
        kubectl patch configmap onelens-agent-overrides-status -n onelens-agent --type merge \
            -p "{\"data\":{\"requested_hash\":\"$OVERRIDES_HASH\"}}" >/dev/null 2>&1 || \
            kubectl create configmap onelens-agent-overrides-status -n onelens-agent \
                --from-literal=requested_hash="$OVERRIDES_HASH" >/dev/null 2>&1 || \
            echo "WARNING: could not record the overrides hash; the next run will apply them again"
    fi

    # Export patching_version so patching.sh can pin chart version (not latest)
    export PATCHING_VERSION="$patching_version"

    # Execute the patching script and capture output
    PATCH_LOG_FILE=$(mktemp)
    run_patching_script 2>&1 | tee "$PATCH_LOG_FILE"
    PATCH_EXIT=${PIPESTATUS[0]}
    PATCH_OUTPUT=$(cat "$PATCH_LOG_FILE")
    rm -f "$PATCH_LOG_FILE"

    # Truncate detailed logs to 10000 chars if needed
    if [ ${#PATCH_OUTPUT} -gt 10000 ]; then
        PATCH_OUTPUT="[truncated]...${PATCH_OUTPUT: -9900}"
    fi

    PATCH_SUMMARY=$(echo "$PATCH_OUTPUT" | grep '^Patching complete\.' | tail -1)
    UNHEALTHY_SUMMARY=$(printf "%b" "$UNHEALTHY_REASONS" | tr '\n' '; ')

    if [ "$PATCH_EXIT" -eq 0 ]; then
        current_timestamp=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
        SUMMARY_LOG="REMEDIATED: ${UNHEALTHY_SUMMARY} ${PATCH_SUMMARY:-Patching completed successfully}"
        # CRITICAL: healthcheck mode NEVER sets patching_enabled=false
        # Only update prev_version/current_version when there's an actual version change.
        # If current == patching, this is a re-remediation (pod crash, OOM, etc.) —
        # overwriting prev_version would lose the original pre-upgrade version.
        if [ "$current_version" != "$patching_version" ]; then
            payload=$(jq -n \
                --arg reg_id "$REGISTRATION_ID" \
                --arg token "$CLUSTER_TOKEN" \
                --arg logs "$SUMMARY_LOG" \
                --arg patching_logs "$PATCH_OUTPUT" \
                --arg prev "$current_version" \
                --arg curr "$patching_version" \
                --arg ts "$current_timestamp" \
                '{registration_id: $reg_id, cluster_token: $token, update_data: {logs: $logs, patching_logs: $patching_logs, prev_version: $prev, current_version: $curr, patch_status: "SUCCESS", last_patched: $ts, last_healthy_at: $ts, healthcheck_failures: 0}}')
        else
            payload=$(jq -n \
                --arg reg_id "$REGISTRATION_ID" \
                --arg token "$CLUSTER_TOKEN" \
                --arg logs "$SUMMARY_LOG" \
                --arg patching_logs "$PATCH_OUTPUT" \
                --arg ts "$current_timestamp" \
                '{registration_id: $reg_id, cluster_token: $token, update_data: {logs: $logs, patching_logs: $patching_logs, patch_status: "SUCCESS", last_patched: $ts, last_healthy_at: $ts, healthcheck_failures: 0}}')
        fi
        curl -s --location --request PUT "${API_ENDPOINT}/v1/kubernetes/cluster-version" \
            --header 'Content-Type: application/json' \
            --data "$payload" >/dev/null
        exit 0
    else
        FAIL_LOG="REMEDIATION FAILED (exit $PATCH_EXIT): ${UNHEALTHY_SUMMARY} ${PATCH_SUMMARY:-Patching failed}"
        # Increment healthcheck_failures for consecutive failure tracking
        NEW_FAILURES=$(( ${healthcheck_failures:-0} + 1 ))
        payload=$(jq -n \
            --arg reg_id "$REGISTRATION_ID" \
            --arg token "$CLUSTER_TOKEN" \
            --arg logs "$FAIL_LOG" \
            --arg patching_logs "$PATCH_OUTPUT" \
            --argjson hcf "$NEW_FAILURES" \
            '{registration_id: $reg_id, cluster_token: $token, update_data: {logs: $logs, patching_logs: $patching_logs, healthcheck_failures: $hcf}}')
        curl -s --location --request PUT "${API_ENDPOINT}/v1/kubernetes/cluster-version" \
            --header 'Content-Type: application/json' \
            --data "$payload" >/dev/null
        exit 1
    fi

  else
    # ═══════════════════════════════════════════════════════════════════
    # ONESHOT MODE — current behavior, 100% backwards compatible
    # ═══════════════════════════════════════════════════════════════════

    if [ "$patching_enabled" != "true" ]; then
      echo "Patching is disabled for this cluster"
      update_cluster_logs "Patching is disabled for this cluster"
      exit 0
    fi

    # Fetch the patching script from API
    echo "Fetching patching script..."
    API_RESPONSE_SCRIPT=$(curl -s --location --request POST "${API_ENDPOINT}/v1/kubernetes/patching-script" \
      --header 'Content-Type: application/json' \
      --data '{
        "registration_id": "'"$REGISTRATION_ID"'",
        "cluster_token": "'"$CLUSTER_TOKEN"'"
      }')

    echo "$API_RESPONSE_SCRIPT" | jq -e -r '.data.script_content' > "./$SCRIPT_NAME" 2>/dev/null

    if [ $? -ne 0 ] || [ ! -s "./$SCRIPT_NAME" ]; then
      echo "Error: Failed to fetch patching script for version $patching_version"
      update_cluster_logs "Script fetch failed for $patching_version"
      exit 1
    fi

    echo "Patching script downloaded, executing..."
    chmod +x "./$SCRIPT_NAME"

    # Export patching_version so patching.sh can pin chart version (not latest)
    export PATCHING_VERSION="$patching_version"

    # Execute the patching script and capture full output for diagnostics
    PATCH_LOG_FILE=$(mktemp)
    run_patching_script 2>&1 | tee "$PATCH_LOG_FILE"
    PATCH_EXIT=${PIPESTATUS[0]}
    PATCH_OUTPUT=$(cat "$PATCH_LOG_FILE")
    rm -f "$PATCH_LOG_FILE"

    # Truncate detailed logs to 10000 chars if needed
    if [ ${#PATCH_OUTPUT} -gt 10000 ]; then
        PATCH_OUTPUT="[truncated]...${PATCH_OUTPUT: -9900}"
    fi

    # Extract the summary line from patching output (last "Patching complete." line)
    PATCH_SUMMARY=$(echo "$PATCH_OUTPUT" | grep '^Patching complete\.' | tail -1)

    if [ "$PATCH_EXIT" -eq 0 ]; then
        # logs: high-level summary for quick view
        # patching_logs: full detailed output for debugging
        current_timestamp=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
        SUMMARY_LOG="SUCCESS: ${PATCH_SUMMARY:-Patching completed successfully}"
        # Only update prev_version/current_version when there's an actual version change
        if [ "$current_version" != "$patching_version" ]; then
            payload=$(jq -n \
                --arg reg_id "$REGISTRATION_ID" \
                --arg token "$CLUSTER_TOKEN" \
                --arg logs "$SUMMARY_LOG" \
                --arg patching_logs "$PATCH_OUTPUT" \
                --arg prev "$current_version" \
                --arg curr "$patching_version" \
                --arg ts "$current_timestamp" \
                '{registration_id: $reg_id, cluster_token: $token, update_data: {logs: $logs, patching_logs: $patching_logs, patching_enabled: false, prev_version: $prev, current_version: $curr, patch_status: "SUCCESS", last_patched: $ts}}')
        else
            payload=$(jq -n \
                --arg reg_id "$REGISTRATION_ID" \
                --arg token "$CLUSTER_TOKEN" \
                --arg logs "$SUMMARY_LOG" \
                --arg patching_logs "$PATCH_OUTPUT" \
                --arg ts "$current_timestamp" \
                '{registration_id: $reg_id, cluster_token: $token, update_data: {logs: $logs, patching_logs: $patching_logs, patching_enabled: false, patch_status: "SUCCESS", last_patched: $ts}}')
        fi
        curl -s --location --request PUT "${API_ENDPOINT}/v1/kubernetes/cluster-version" \
            --header 'Content-Type: application/json' \
            --data "$payload" >/dev/null
        exit 0
    else
        # logs: high-level failure message
        # patching_logs: full output for remote debugging
        FAIL_LOG="FAILED (exit $PATCH_EXIT): ${PATCH_SUMMARY:-Patching failed}"
        payload=$(jq -n \
            --arg reg_id "$REGISTRATION_ID" \
            --arg token "$CLUSTER_TOKEN" \
            --arg logs "$FAIL_LOG" \
            --arg patching_logs "$PATCH_OUTPUT" \
            '{registration_id: $reg_id, cluster_token: $token, update_data: {logs: $logs, patching_logs: $patching_logs}}')
        curl -s --location --request PUT "${API_ENDPOINT}/v1/kubernetes/cluster-version" \
            --header 'Content-Type: application/json' \
            --data "$payload" >/dev/null
        exit 1
    fi
  fi
else
  echo "Error: Unrecognized deployment_type: $deployment_type"
  echo "Valid values are 'job' or 'cronjob'"
  exit 1
fi

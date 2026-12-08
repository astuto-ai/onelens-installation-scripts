#!/bin/bash
# The updater reads onelens-agent-secrets from read-only files, not env vars (CIS
# Kubernetes 5.4.1). The deployer CronJob mounts the Secret at /var/run/secrets/onelens
# and has no secretKeyRef env. entrypoint.sh keeps file values out of its children's
# environment; patching.sh reads the files itself. Older deployer charts still inject env
# vars, and patching.sh from older tags reads only env, so both must keep working.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib/test-helpers.sh"
set_test_file "test-secret-files.sh"
ROOT=$(repo_root)
ENTRYPOINT="$ROOT/entrypoint.sh"
PATCHING="$ROOT/src/patching.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

###############################################################################
# Test 1: the deployer chart mounts the Secret and has no secretKeyRef
###############################################################################
if command -v helm >/dev/null 2>&1; then
    all=$(helm template onelensdeployer "$ROOT/charts/onelensdeployer" -n onelens-agent \
        --set job.env.REGISTRATION_TOKEN=t 2>&1)
    assert_eq "$(echo "$all" | grep -c 'secretKeyRef' || true)" "0" "no deployer template renders a secretKeyRef"
    cj=$(helm template onelensdeployer "$ROOT/charts/onelensdeployer" -n onelens-agent \
        --show-only templates/cronjob.yaml | python3 -I -c '
import sys, yaml, json
d = yaml.safe_load(sys.stdin)
p = d["spec"]["jobTemplate"]["spec"]["template"]["spec"]
c = [c for c in p["containers"] if c["name"] == "onelensupdater"][0]
print(json.dumps({"env": sorted(e["name"] for e in c.get("env", [])),
                  "mounts": c.get("volumeMounts"), "volumes": p.get("volumes")}, sort_keys=True))')
    env_names=$(echo "$cj" | jq -r '.env | join(",")')
    for k in REGISTRATION_ID CLUSTER_TOKEN API_BASE_URL GCP_API_KEY; do
        assert_eq "$(echo ",$env_names," | grep -c ",$k," || true)" "0" "updater has no $k env var"
    done
    assert_eq "$(echo "$cj" | jq -c '.volumes')" \
        '[{"name":"onelens-agent-secrets","secret":{"defaultMode":256,"optional":true,"secretName":"onelens-agent-secrets"}}]' \
        "Secret volume: optional (created by the install Job), mode 0400"
    assert_eq "$(echo "$cj" | jq -c '.mounts')" \
        '[{"mountPath":"/var/run/secrets/onelens","name":"onelens-agent-secrets","readOnly":true}]' \
        "...mounted read-only at /var/run/secrets/onelens"
else
    echo "  SKIP: helm not found, skipping chart render checks"
fi

###############################################################################
# Test 2: entrypoint.sh, end to end with stub curl and kubectl
###############################################################################
# Stub curl: logs its arguments and whether credentials were in its environment, and
# answers the API calls from files in $STUB. kubectl answers nothing.
STUB="$TMP/stub"
mkdir -p "$STUB/bin"
cat > "$STUB/bin/curl" <<'EOF'
#!/bin/bash
echo "$*" >> "$STUB/curl-args"
env | grep -E '^(REGISTRATION_ID|CLUSTER_TOKEN|API_BASE_URL|GCP_API_KEY)=' >> "$STUB/curl-env" || true
case " $* " in
    *" -w "*) echo "000" ;;
    *patching-script*) cat "$STUB/script-response" ;;
    *"request POST"*cluster-version*) cat "$STUB/cv-response" ;;
esac
EOF
printf '#!/bin/bash\nexit 0\n' > "$STUB/bin/kubectl"
cp "$STUB/bin/kubectl" "$STUB/bin/helm"
chmod +x "$STUB/bin/"*

# _run <mode: oneshot|healthcheck> <script: new|old> <secrets: files|none> [extra env...]
# Runs entrypoint.sh in the cronjob path; prints its exit code. The fake patching.sh
# writes its credential env vars to $STUB/patch-env.
_run() {
    local mode="$1" script="$2" secrets="$3"; shift 3
    rm -rf "$STUB/work" "$STUB/secrets" "$STUB/curl-args" "$STUB/curl-env" "$STUB/patch-env" "$STUB/out"
    mkdir -p "$STUB/work"
    if [ "$secrets" = "files" ]; then
        mkdir -p "$STUB/secrets"
        printf 'reg-file' > "$STUB/secrets/REGISTRATION_ID"
        printf 'tok-file' > "$STUB/secrets/CLUSTER_TOKEN"
        printf 'https://api.file' > "$STUB/secrets/API_BASE_URL"
        printf '' > "$STUB/secrets/GCP_API_KEY"
    fi
    jq -nc --arg m "$mode" '{data: {patching_enabled: true, current_version: "v2.1.138",
        patching_version: "v2.1.138", patching_mode: $m, healthcheck_failures: 0}}' > "$STUB/cv-response"
    local body
    body=$(printf '#!/bin/bash\n%s\nenv | grep -E "^(REGISTRATION_ID|CLUSTER_TOKEN|API_BASE_URL|GCP_API_KEY)=" | sort > "%s/patch-env" || true\necho "Patching complete. stub"\n' \
        "$([ "$script" = "new" ] && echo 'ONELENS_SECRETS_DIR="${ONELENS_SECRETS_DIR:-/var/run/secrets/onelens}"' || echo '# pre-2.1.138')" "$STUB")
    jq -nc --arg s "$body" '{data: {script_content: $s}}' > "$STUB/script-response"
    local rc=0
    (cd "$STUB/work" && env -i PATH="$STUB/bin:$PATH" HOME="$TMP" STUB="$STUB" \
        deployment_type=cronjob ONELENS_SECRETS_DIR="$STUB/secrets" "$@" \
        bash "$ENTRYPOINT" > "$STUB/out" 2>&1) || rc=$?
    echo "$rc"
}

# New deployer chart (files), new patching.sh: no credential in any child's environment
rc=$(_run oneshot new files)
assert_eq "$rc" "0" "files + new patching.sh: run succeeds"
assert_contains "$(cat "$STUB/curl-args")" "https://api.file/v1/kubernetes/cluster-version" "API_BASE_URL is read from its file"
assert_contains "$(cat "$STUB/curl-args")" '"cluster_token": "tok-file"' "CLUSTER_TOKEN is read from its file"
assert_contains "$(cat "$STUB/curl-args")" '"registration_id": "reg-file"' "REGISTRATION_ID is read from its file"
assert_eq "$(cat "$STUB/curl-env" 2>/dev/null)" "" "curl gets no credential in its environment"
assert_file_exists "$STUB/patch-env" "patching.sh ran"
assert_eq "$(cat "$STUB/patch-env")" "" "new patching.sh gets no credential in its environment (reads the files)"

# New deployer chart (files), patching.sh from an older tag: credentials passed to it only
rc=$(_run oneshot old files)
assert_eq "$rc" "0" "files + pre-2.1.138 patching.sh: run succeeds"
assert_eq "$(tr '\n' ' ' < "$STUB/patch-env")" \
    "API_BASE_URL=https://api.file CLUSTER_TOKEN=tok-file GCP_API_KEY= REGISTRATION_ID=reg-file " \
    "older patching.sh still gets the credentials (it reads only env)"
assert_eq "$(cat "$STUB/curl-env" 2>/dev/null)" "" "...but curl still doesn't"

# Healthcheck mode remediation uses the same hand-over
rc=$(_run healthcheck old files)
assert_contains "$(cat "$STUB/out")" "Healthcheck FAILED" "healthcheck path: stubbed cluster is unhealthy, remediation runs"
assert_eq "$(grep -c 'CLUSTER_TOKEN=tok-file' "$STUB/patch-env" || true)" "1" "healthcheck path: older patching.sh gets the credentials"
rc=$(_run healthcheck new files)
assert_eq "$(cat "$STUB/patch-env")" "" "healthcheck path: new patching.sh gets none in its environment"

# Older deployer chart (env vars) with the new image: unchanged behaviour
rc=$(_run oneshot new none REGISTRATION_ID=reg-env CLUSTER_TOKEN=tok-env API_BASE_URL=https://api.env)
assert_eq "$rc" "0" "env only (deployer chart before 2.1.138): run succeeds"
assert_contains "$(cat "$STUB/curl-args")" "https://api.env/v1/kubernetes/cluster-version" "...API_BASE_URL from env"
assert_contains "$(cat "$STUB/curl-args")" '"cluster_token": "tok-env"' "...CLUSTER_TOKEN from env"
assert_eq "$(grep -c 'CLUSTER_TOKEN=tok-env' "$STUB/patch-env" || true)" "1" "...patching.sh inherits env as before"

# Both present (not produced by our charts): the file wins and is not exported
rc=$(_run oneshot new files CLUSTER_TOKEN=tok-env)
assert_contains "$(cat "$STUB/curl-args")" '"cluster_token": "tok-file"' "file and env both set: file wins"
assert_eq "$(cat "$STUB/curl-env" 2>/dev/null)" "" "...and the env copy is no longer exported"

# Install not finished: Secret absent, the volume is an empty directory
mkdir -p "$STUB/secrets"
rc=$(_run oneshot new none)
assert_eq "$rc" "0" "no credentials yet: exits 0"
assert_contains "$(cat "$STUB/out")" "Credentials not available" "...with the existing message"
assert_eq "$(cat "$STUB/curl-args" 2>/dev/null)" "" "...and makes no API call"

###############################################################################
# Test 3: patching.sh bootstrap: env first, then the files; file values unexported
###############################################################################
boot=$(sed -n '/^ONELENS_SECRETS_DIR=/,/^GCP_API_KEY=/p' "$PATCHING")
assert_contains "$boot" '_secret_file' "patching.sh has the credential bootstrap block"
_boot() {
    env -i PATH="$PATH" ONELENS_SECRETS_DIR="$STUB/secrets" "$@" bash -c "$boot"'
        printf "%s|%s|%s|%s|" "$REGISTRATION_ID" "$CLUSTER_TOKEN" "$API_BASE_URL" "$GCP_API_KEY"
        env | grep -cE "^(REGISTRATION_ID|CLUSTER_TOKEN|API_BASE_URL|GCP_API_KEY)=" || true'
}
rm -rf "$STUB/secrets"; mkdir -p "$STUB/secrets"
printf 'reg-file' > "$STUB/secrets/REGISTRATION_ID"
printf 'tok-file' > "$STUB/secrets/CLUSTER_TOKEN"
printf 'https://api.file' > "$STUB/secrets/API_BASE_URL"
printf 'gcp-file' > "$STUB/secrets/GCP_API_KEY"
assert_eq "$(_boot)" "reg-file|tok-file|https://api.file|gcp-file|0" "files only: all four read, none exported"
assert_eq "$(_boot REGISTRATION_ID=reg-env CLUSTER_TOKEN=tok-env)" "reg-env|tok-env|https://api.file|gcp-file|2" \
    "env set (older deployer chart): env wins, as before"
rm -rf "$STUB/secrets"
assert_eq "$(_boot)" "||||0" "neither: empty, as before (helm get values fills them later)"
assert_eq "$(grep -c 'ONELENS_SECRETS_DIR' "$PATCHING" | awk '{print ($1 > 0)}')" "1" \
    "patching.sh carries the name entrypoint.sh looks for"

test_summary

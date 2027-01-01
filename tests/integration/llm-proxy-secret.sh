#!/usr/bin/env bash
set -euo pipefail
trap 'echo "Smoke assertion failed at line ${LINENO}" >&2' ERR

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
fixture="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "${fixture:?}"' EXIT
export STUB_LOG="${fixture}/calls"
export KUBECONFIG="${fixture}/kubeconfig"
cat > "${KUBECONFIG}" << 'JSON'
{"current-context":"smoke","contexts":[{"name":"smoke","context":{"cluster":"smoke","user":"smoke"}}],
"clusters":[{"name":"smoke","cluster":{"server":"https://cluster.example.com:6443"}}],"users":[{"name":"smoke"}]}
JSON
export PATH="${fixture}:${PATH}"
export DRY_RUN=true
export LLM_PROXY_USE_PLATFORM_REDIS=false
export LLM_PROXY_ENABLE_METRICS=false
export LLM_PROXY_MANAGEMENT_TOKEN=smoke-secret-sentinel
export LLM_PROXY_ENCRYPTION_KEY=smoke-key-sentinel
export NETCUP_KUBE_BIN="${PWD}/bin/netcup-kube"
echo 'KUBECONFIG=kubeconfig' > "${fixture}/target.env"
cat > "${fixture}/kubectl" << 'STUB'
#!/usr/bin/env bash
# The target resolver of `install` reads the selected file once.
[[ "$1 $2" != 'config view' ]] || exec cat "${@: -1}"
# In the path list of `install`, the last file is the selected kubeconfig.
printf '%s %s\n' "${KUBECONFIG##*:}" "$*" >> "${STUB_LOG}"
case "$*" in
  'config current-context') echo smoke ;;
  'get secret smoke-app --namespace smoke-ns --ignore-not-found=true -o json')
    # Return the static fake kubectl protocol response for this fixture.
    kubectl_response='{"apiVersion":"v1","kind":"Secret","metadata":{"name":"smoke-app","namespace":"smoke-ns","resourceVersion":"1"},"data":{"MANAGEMENT_TOKEN":"dA==","ENCRYPTION_KEY":"aw=="}}'
    printf '%s\n' "${kubectl_response}"
    ;;
  'get deployment '*) echo deployment.apps/smoke ;;
  'get statefulset '*) echo statefulset.apps/smoke ;;
  'create namespace '*) echo 'kind: Namespace' ;;
  'get crd servicemonitors.monitoring.coreos.com') [[ "${STUB_OPERATOR:-}" == true ]] ;;
  'get crd servicemonitors.monitoring.coreos.com -o name --ignore-not-found')
    [[ "${STUB_FAIL:-}" != read ]] || exit 1
    [[ "${STUB_OPERATOR:-}" != true ]] || echo customresourcedefinition.apiextensions.k8s.io/servicemonitors.monitoring.coreos.com
    ;;
  'delete --ignore-not-found=true servicemonitor '*) [[ "${STUB_OPERATOR:-}" == true && "${STUB_FAIL:-}" != delete ]] ;;
  '-n smoke-ns rollout status statefulset/llm-proxy-redis-'*) [[ "$*" != *"${STUB_NOT_READY:-none}"* ]] ;;
  'delete --ignore-not-found=true statefulset,service '*) ;;
  'apply -f -' | 'create -f -' | 'replace -f -')
    payload="$(cat)"
    [[ -z "${STUB_APPLIED:-}" ]] || printf '%s\n---\n' "${payload}" >> "${STUB_APPLIED}"
    if [[ "${payload}" == *'"kind":"Secret"'* ]]; then
      if [[ "${EXPECT_STORED_KEY:-false}" == true ]] && [[ "${payload}" != *'"ENCRYPTION_KEY":"aw=="'* ]]; then
        echo 'Stored field changed' >&2
        exit 1
      fi
      printf 'application-secret-write\n' >> "${STUB_LOG}"
    fi
    ;;
  *) exit 1 ;;
esac
STUB
cat > "${fixture}/helm" << 'STUB'
#!/usr/bin/env bash
printf 'helm %s\n' "$*" >> "${STUB_LOG}"
# No release exists yet, so the recipe does not skip an install step.
[[ "$1" != status || "${STUB_RELEASES:-}" == true ]]
STUB
chmod +x "${fixture}/kubectl" "${fixture}/helm"

for entry in g-way llm-proxy direct; do
  for form in true false 1 t T TRUE True ""; do
    : > "${STUB_LOG}"
    if [[ "${entry}" != direct ]]; then
      DRY_RUN="${form}" bin/netcup-kube install "${entry}" --env-file "${fixture}/target.env" \
        --namespace smoke-ns --secret-name smoke-app --db-driver sqlite --create-secret > "${fixture}/output" 2>&1
    else
      DRY_RUN="${form}" bash scripts/recipes/llm-proxy/install.sh \
        --namespace=smoke-ns --secret-name=smoke-app --db-driver=sqlite --create-secret=true > "${fixture}/output" 2>&1
    fi
    grep -q "^${fixture}/kubeconfig get secret smoke-app --namespace smoke-ns --ignore-not-found=true -o json$" "${STUB_LOG}"
    if [[ "${form}" == true ]]; then
      grep -q 'would reconcile application Secret' "${fixture}/output"
      if grep -Eq 'application-secret-write|apply|replace|helm' "${STUB_LOG}"; then
        echo 'Dry-run performed a write' >&2
        exit 1
      fi
    else
      grep -q 'Application Secret reconciled' "${fixture}/output"
      [[ "$(grep -c '^application-secret-write$' "${STUB_LOG}")" == 1 ]]
      grep -q '^helm upgrade --install llm-proxy ' "${STUB_LOG}"
    fi
    if grep -Eq 'smoke-(secret|key)-sentinel' "${STUB_LOG}" "${fixture}/output"; then
      echo 'Entry point leaked credentials' >&2
      exit 1
    fi
  done
done

# A dry run with the dedicated MySQL (the default driver), the dedicated Redis and the restart.
: > "${STUB_LOG}"
DRY_RUN=true bash scripts/recipes/llm-proxy/install.sh \
  --namespace smoke-ns --secret-name smoke-app --create-secret --enable-redis --restart > "${fixture}/output" 2>&1
for step in 'helm upgrade --install llm-proxy-mysql' 'k apply -f -' \
  'k -n smoke-ns rollout status statefulset/llm-proxy-redis-events' \
  'k -n smoke-ns rollout status statefulset/llm-proxy-redis-cache' 'helm upgrade --install llm-proxy' \
  'k rollout restart -n smoke-ns deployment.apps/smoke' 'k rollout restart -n smoke-ns statefulset.apps/smoke'; do
  grep -qF "[DRY_RUN] ${step} " "${fixture}/output"
done
# Only reads and the local list of Helm repositories are allowed.
if grep -Ev "^${fixture}/kubeconfig (get |config current-context$|create namespace smoke-ns --dry-run=client )|^helm (status|repo (list|add|update)) ?" "${STUB_LOG}"; then
  echo 'Dry-run with MySQL, Redis and restart made a writing call' >&2
  exit 1
fi

# The dedicated Redis servers.
fail() {
  echo "Dedicated Redis: $*" >&2
  exit 1
}
export STUB_APPLIED="${fixture}/applied"
redis_run() { # [<option>...]: ${STUB_LOG}, ${STUB_APPLIED} and ${fixture}/output hold this run.
  : > "${STUB_LOG}"
  : > "${STUB_APPLIED}"
  DRY_RUN=false LLM_PROXY_MANAGEMENT_TOKEN="" LLM_PROXY_ENCRYPTION_KEY="" bash scripts/recipes/llm-proxy/install.sh \
    --namespace smoke-ns --secret-name smoke-app --db-driver sqlite "$@" > "${fixture}/output" 2>&1
}
redis_ok() { # [<option>...]: a run that must pass
  redis_run "$@" || fail "the run with $* failed: $(cat "${fixture}/output")"
}
writes() { # the calls that can change the cluster
  grep -vE ' (get|config|create namespace) ' "${STUB_LOG}" |
    sed -e "s|^${fixture}/kubeconfig ||" -e 's/^\(helm upgrade --install [^ ]*\) .*/\1/'
}
server() { # <events|cache>: the objects of one server
  awk -v name="llm-proxy-redis-$1" 'BEGIN { RS = "---\n" } index($0, "\n  name: " name) { print }' "${STUB_APPLIED}"
}
objects() { awk '/^kind:/ { kind = $2 } /^  name:/ { print kind, $2 }' "${STUB_APPLIED}"; }
has() { # <events|cache> <literal lines>
  [[ "$(server "$1")" == *"$2"* ]] || fail "the server $1 lacks: $2"
}

STUB_OPERATOR=true redis_ok --enable-redis
cp "${STUB_APPLIED}" "${fixture}/first"
[[ "$(objects)" == 'Service llm-proxy-redis-events
StatefulSet llm-proxy-redis-events
ServiceMonitor llm-proxy-redis-events-metrics
Service llm-proxy-redis-cache
StatefulSet llm-proxy-redis-cache
ServiceMonitor llm-proxy-redis-cache-metrics' ]] || fail "unexpected objects: $(objects)"
# The gateway changes after both servers are ready. No other Helm call and no Bitnami repository exists in this run.
order='apply -f -
apply -f -
apply -f -
-n smoke-ns rollout status statefulset/llm-proxy-redis-events --timeout=300s
-n smoke-ns rollout status statefulset/llm-proxy-redis-cache --timeout=300s
helm upgrade --install llm-proxy'
[[ "$(writes)" == "${order}" ]] || fail "unexpected calls: $(writes)"
grep -q 'redis.external.addr=llm-proxy-redis-events.smoke-ns.svc.cluster.local:6379 ' "${STUB_LOG}"
grep -q 'env.REDIS_CACHE_URL=redis://llm-proxy-redis-cache.smoke-ns.svc.cluster.local:6379/0 ' "${STUB_LOG}"

# The objects of the chart 24.1.0 in both old releases. Their selectors read only labels of app.kubernetes.io.
for old in llm-proxy-redis-events llm-proxy-redis-cache; do
  for object in "NetworkPolicy ${old}" "ServiceMonitor ${old}" "PodDisruptionBudget ${old}-master" "ServiceAccount ${old}-master" \
    "ConfigMap ${old}-configuration" "ConfigMap ${old}-health" "ConfigMap ${old}-scripts" "Service ${old}-headless" \
    "Service ${old}-master" "Service ${old}-metrics" "StatefulSet ${old}-master"; do
    if objects | grep -qxF "${object}"; then fail "an old release owns ${object}"; fi
  done
done
if grep -v '^#' "${STUB_APPLIED}" | grep -qE 'app\.kubernetes\.io/|__|removed for'; then fail "a label of an old selector or a rest of the template stays"; fi

for name in events cache; do
  has "${name}" '          image: docker.io/library/redis:8.4
'
  has "${name}" '          imagePullPolicy: Always
'
  has "${name}" '            - --save
            - ""
'
  has "${name}" '            requests:
              cpu: "250m"
              memory: "256Mi"
            limits:
              cpu: "1000m"
              memory: "1Gi"
'
  has "${name}" '            requests:
              cpu: "50m"
              memory: "64Mi"
            limits:
              cpu: "150m"
              memory: "192Mi"
'
  has "${name}" "- {action: replace, targetLabel: job, replacement: llm-proxy-redis-${name}-metrics}"
  has "${name}" '      automountServiceAccountToken: false
'
  has "${name}" '        runAsNonRoot: true
        fsGroup: 1000
        seccompProfile:
          type: RuntimeDefault
'
  has "${name}" '            - --protected-mode
            - "no"
'
  # Without -e, a server that still loads its data counts as ready.
  has "${name}" '          readinessProbe:
            exec:
              command: [redis-cli, -e, ping]
'
  has "${name}" '            runAsUser: 999
'
  has "${name}" '            runAsUser: 59000
'
  # The Service finds the pod, and the ServiceMonitor finds the Service and its port for the metrics.
  has "${name}" "
  labels:
    app: llm-proxy-redis-${name}
  annotations:
    prometheus.io/scrape: \"true\"
    prometheus.io/port: \"9121\"
spec:
  selector:
    app: llm-proxy-redis-${name}
  ports:
    - {name: redis, port: 6379, targetPort: 6379}
    - {name: metrics, port: 9121, targetPort: 9121}
"
  has "${name}" "
  selector:
    matchLabels:
      app: llm-proxy-redis-${name}
  template:
    metadata:
      labels:
        app: llm-proxy-redis-${name}
"
  has "${name}" "
  selector:
    matchLabels:
      app: llm-proxy-redis-${name}
  endpoints:
    - port: metrics
"
  for line in 'allowPrivilegeEscalation: false' 'readOnlyRootFilesystem: true' 'drop: \[ALL\]' 'image: .*'; do
    [[ "$(server "${name}" | grep -c "^ *${line}\$")" == 2 ]] || fail "${name}: not both containers have ${line}"
  done
  if server "${name}" | grep -qi maxmemory; then fail "${name} has a memory limit of Redis"; fi
done
server events | grep -q 'image: docker.io/oliver006/redis_exporter:v[0-9.]*@sha256:'
has events '            - --appendonly
            - "yes"
'
# The claim is data-llm-proxy-redis-events-0.
has events '          volumeMounts:
            - {name: data, mountPath: /data}
'
has events '  volumeClaimTemplates:
    - metadata: {name: data}
      spec: {accessModes: [ReadWriteOnce], resources: {requests: {storage: "10Gi"}}}
'
has cache '            - --appendonly
            - "no"
'
if server cache | grep -qi volume; then fail "the cache has a volume"; fi

# The same objects in a second run, next to the old releases, and with the option that has no effect any more.
for old in false true; do
  for option in --enable-redis --force-redis-upgrade; do
    STUB_OPERATOR=true STUB_RELEASES="${old}" redis_ok --enable-redis "${option}"
    cmp "${fixture}/first" "${STUB_APPLIED}"
    [[ "$(writes)" == "${order}" ]] || fail "unexpected calls with ${option} and old releases ${old}: $(writes)"
    lines="$(grep -c 'force-redis-upgrade' "${fixture}/output" || true)"
    [[ "${lines}" == "$([[ "${option}" == --enable-redis ]] && echo 0 || echo 1)" ]] || fail "${option} prints ${lines} lines"
  done
done
redis_ok --force-redis-upgrade
[[ -z "$(objects)" ]] || fail "--force-redis-upgrade alone applies $(objects)"

# Without the Prometheus Operator, the annotations stay.
redis_ok --enable-redis
[[ "$(objects | grep -c .)" == 4 ]] || fail "unexpected objects without the operator: $(objects)"
[[ "$(server events | grep -A1 'prometheus.io/scrape: "true"' | grep -c 'prometheus.io/port: "9121"')" == 2 ]] || fail "the annotations are missing"

LLM_PROXY_REDIS_CPU_LIMIT=2 LLM_PROXY_REDIS_EXPORTER_MEMORY_REQUEST=0.5Gi redis_ok --enable-redis
[[ "$(grep -c '^              cpu: "2"$' "${STUB_APPLIED}")" == 2 && "$(grep -c '^              memory: "0.5Gi"$' "${STUB_APPLIED}")" == 2 ]] ||
  fail "the variables for the resources have no effect"

# A server that is not ready stops the run before the gateway.
for name in events cache; do
  if STUB_NOT_READY="redis-${name}" redis_run --enable-redis; then fail "the run goes on without the server ${name}"; fi
  grep -q "llm-proxy-redis-${name} is not ready, so the gateway was not changed" "${fixture}/output"
  if grep -q '^helm ' "${STUB_LOG}"; then fail "Helm ran without the server ${name}"; fi
done

# Values that break the manifests refuse before the first call.
refuses() { # <message> [<option>...]
  if redis_run --enable-redis "${@:2}"; then fail "accepted a wrong value: $1"; fi
  grep -qF -- "$1 must be " "${fixture}/output"
  [[ ! -s "${STUB_LOG}" ]] || fail "a call before the refusal of $1: $(cat "${STUB_LOG}")"
}
refuses --release --release 9-gateway
refuses --release --release "a234567890123456789012345678901234567890"
# In this macOS locale, [a-z] matches uppercase letters. A machine without the locale uses C.
LC_ALL=en_US.US-ASCII refuses --release --release Gateway
refuses --namespace --namespace 'smoke_ns'
for name in CPU_REQUEST CPU_LIMIT MEMORY_REQUEST MEMORY_LIMIT; do
  for prefix in LLM_PROXY_REDIS_ LLM_PROXY_REDIS_EXPORTER_; do
    for value in '1|2' '1"' -1 1gb; do
      export "${prefix}${name}=${value}"
      refuses "${prefix}${name}"
      unset "${prefix}${name}"
    done
  done
done

monitors='delete --ignore-not-found=true servicemonitor llm-proxy-redis-events-metrics llm-proxy-redis-cache-metrics -n smoke-ns
'
for operator in true false; do
  STUB_OPERATOR="${operator}" CONFIRM=true redis_ok --uninstall
  [[ "${operator}" == true ]] || monitors=""
  # The claim data-llm-proxy-redis-events-0 is in no call.
  [[ "$(writes)" == *"helm uninstall llm-proxy-redis-events --namespace smoke-ns
helm uninstall llm-proxy-redis-cache --namespace smoke-ns
${monitors}delete --ignore-not-found=true statefulset,service llm-proxy-redis-events llm-proxy-redis-cache -n smoke-ns" ]] || fail "unexpected uninstall: $(writes)"
  if grep -qiE 'pvc|persistentvolume' "${STUB_LOG}"; then fail "the uninstall touches a volume"; fi
done
if STUB_OPERATOR=true STUB_FAIL=delete CONFIRM=true redis_run --uninstall; then fail "the uninstall hides a failed delete of the ServiceMonitors"; fi
grep -q ' delete --ignore-not-found=true servicemonitor ' "${STUB_LOG}"
if STUB_OPERATOR=true STUB_FAIL=read CONFIRM=true redis_run --uninstall; then fail "the uninstall hides a failed read of the cluster"; fi
[[ -z "$(writes)" ]] || fail "a write after the failed read: $(writes)"
unset STUB_APPLIED

# Exercise file decoding through the real CLI before recipe environment forwarding.
for quote in "'" '"'; do
  printf 'KUBECONFIG=kubeconfig\nDRY_RUN=%strue%s\n' "${quote}" "${quote}" > "${fixture}/quoted.env"
  : > "${STUB_LOG}"
  DRY_RUN=false bin/netcup-kube install llm-proxy --env-file "${fixture}/quoted.env" \
    --namespace smoke-ns --secret-name smoke-app --db-driver sqlite --create-secret > "${fixture}/output" 2>&1
  grep -q 'would reconcile application Secret' "${fixture}/output"
  if grep -Eq 'application-secret-write|apply|replace|helm' "${STUB_LOG}"; then
    echo 'Quoted file dry-run performed a write' >&2
    exit 1
  fi

  cat > "${fixture}/quoted.env" << EOF
KUBECONFIG=kubeconfig
DRY_RUN=${quote}false${quote}
LLM_PROXY_ENCRYPTION_KEY=${quote}${quote}
EOF
  : > "${STUB_LOG}"
  EXPECT_STORED_KEY=true DRY_RUN=true bin/netcup-kube install llm-proxy --env-file "${fixture}/quoted.env" \
    --namespace smoke-ns --secret-name smoke-app --db-driver sqlite --create-secret > "${fixture}/output" 2>&1
  grep -q 'Application Secret reconciled' "${fixture}/output"
  [[ "$(grep -c '^application-secret-write$' "${STUB_LOG}")" == 1 ]]
done

# A missing kubeconfig stops the recipe with the copy command and without any tool call.
cat > "${fixture}/scp" << 'STUB'
#!/usr/bin/env bash
printf 'scp\n' >> "${STUB_LOG}"
STUB
chmod +x "${fixture}/scp"
hash -r
: > "${STUB_LOG}"
if DRY_RUN=false KUBECONFIG="${fixture}/missing.yaml" bash scripts/recipes/llm-proxy/install.sh \
  --namespace smoke-ns --secret-name smoke-app --db-driver sqlite --create-secret > "${fixture}/output" 2>&1; then
  echo 'Missing kubeconfig was accepted' >&2
  exit 1
fi
grep -q "Kubeconfig ${fixture}/missing.yaml not found. Copy it from the server (scp " "${fixture}/output"
[[ ! -s "${STUB_LOG}" && ! -e "${fixture}/missing.yaml" ]]

for form in true 1 t T TRUE True false; do
  : > "${STUB_LOG}"
  DRY_RUN=false LLM_PROXY_MANAGEMENT_TOKEN="" LLM_PROXY_ENCRYPTION_KEY="" LLM_PROXY_CREATE_SECRET="${form}" \
    bash scripts/recipes/llm-proxy/install.sh \
    --namespace smoke-ns --secret-name smoke-app --db-driver sqlite > "${fixture}/output" 2>&1
  if [[ "${form}" == true ]]; then
    [[ "$(grep -c '^application-secret-write$' "${STUB_LOG}")" == 1 ]]
    grep -q 'restartedAt=' "${STUB_LOG}"
  else
    if ! grep -q 'Application Secret validated' "${fixture}/output"; then
      echo "Nonliteral create mode was not validation-only: ${form}" >&2
      exit 1
    fi
    if grep -Eq 'application-secret-write|restartedAt=' "${STUB_LOG}"; then
      echo "Unauthorized create mode or rollout: ${form}" >&2
      exit 1
    fi
  fi
done

mkdir "${fixture}/helper-directory"
ln -s "${fixture}/helper-directory" "${fixture}/helper-link"
for helper in missing helper-directory helper-link; do
  : > "${STUB_LOG}"
  NETCUP_KUBE_BIN="${fixture}/${helper}" bash scripts/recipes/llm-proxy/install.sh --help > /dev/null
  if DRY_RUN=false NETCUP_KUBE_BIN="${fixture}/${helper}" bash scripts/recipes/llm-proxy/install.sh > "${fixture}/output" 2>&1; then
    echo "Unavailable helper was accepted: ${helper}" >&2
    exit 1
  fi
  grep -q 'Build bin/netcup-kube' "${fixture}/output"
  [[ ! -s "${STUB_LOG}" ]]
done
if CONFIRM=false bash scripts/recipes/llm-proxy/install.sh --uninstall > "${fixture}/output" 2>&1; then
  echo 'Uninstall bypassed confirmation' >&2
  exit 1
fi
grep -q 'CONFIRM=true' "${fixture}/output"
: > "${STUB_LOG}"
DRY_RUN=true CONFIRM=true bash scripts/recipes/llm-proxy/install.sh --uninstall > "${fixture}/output" 2>&1
grep -q '^\[DRY_RUN\] helm uninstall llm-proxy ' "${fixture}/output"
if [[ "$(cat "${STUB_LOG}")" != "${fixture}/kubeconfig config current-context
${fixture}/kubeconfig get crd servicemonitors.monitoring.coreos.com -o name --ignore-not-found" ]]; then
  echo 'Dry-run uninstall made another call than the two reads' >&2
  exit 1
fi
echo 'llm-proxy Secret entry-point smoke passed'

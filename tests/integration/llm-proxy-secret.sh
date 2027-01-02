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
export LLM_PROXY_ENABLE_METRICS=false
export LLM_PROXY_MANAGEMENT_TOKEN=smoke-secret-sentinel
export LLM_PROXY_ENCRYPTION_KEY=smoke-key-sentinel
export NETCUP_KUBE_BIN="${PWD}/bin/netcup-kube"
unset LLM_PROXY_DB_DRIVER LLM_PROXY_DATABASE_URL LLM_PROXY_API_CONFIG
echo 'KUBECONFIG=kubeconfig' > "${fixture}/target.env"
cat > "${fixture}/kubectl" << 'STUB'
#!/usr/bin/env bash
# The target resolver of `install` reads the selected file once.
[[ "$1 $2" != 'config view' ]] || exec cat "${@: -1}"
# In the path list of `install`, the last file is the selected kubeconfig.
printf '%s %s\n' "${KUBECONFIG##*:}" "$*" >> "${STUB_LOG}"
encoded() { printf %s "$1" | base64 | tr -d '\n'; }
# STUB_URL and STUB_URL_POSTGRES: the keys DATABASE_URL and DATABASE_URL_POSTGRES in the application Secret.
case "$*" in
  'config current-context') echo smoke ;;
  'get secret smoke-app --namespace smoke-ns --ignore-not-found=true -o json')
    # Return the fake kubectl protocol response for this fixture.
    kubectl_response='{"apiVersion":"v1","kind":"Secret","metadata":{"name":"smoke-app","namespace":"smoke-ns","resourceVersion":"1"},"data":{"MANAGEMENT_TOKEN":"dA==","ENCRYPTION_KEY":"aw=="'
    [[ -z "${STUB_URL:-}" ]] || kubectl_response+=",\"DATABASE_URL\":\"$(encoded "${STUB_URL}")\""
    [[ -z "${STUB_URL_POSTGRES:-}" ]] || kubectl_response+=",\"DATABASE_URL_POSTGRES\":\"$(encoded "${STUB_URL_POSTGRES}")\""
    printf '%s}}\n' "${kubectl_response}"
    ;;
  # STUB_POSTGRES: the server of the postgres recipe.
  'get service postgres -n platform -o name --ignore-not-found')
    [[ "${STUB_FAIL:-}" != service ]] || exit 1
    [[ -z "${STUB_POSTGRES:-}" || "${STUB_POSTGRES}" == secret-only ]] || echo service/postgres
    ;;
  'get secret postgres -n platform -o jsonpath={.data.password} --ignore-not-found')
    [[ "${STUB_FAIL:-}" != password ]] || exit 1
    [[ -z "${STUB_POSTGRES:-}" || "${STUB_POSTGRES}" == service-only ]] || printf %s "${STUB_PASSWORD:-smoke-pg-sentinel}" | base64
    ;;
  # Kubernetes omits the field when no pod is ready.
  'get statefulset postgres -n platform -o jsonpath={.status.readyReplicas} --ignore-not-found')
    [[ "${STUB_FAIL:-}" != ready ]] || exit 1
    printf %s "${STUB_READY-1}"
    ;;
  'get secret smoke-app -n smoke-ns -o jsonpath={.data.DATABASE_URL} --ignore-not-found')
    [[ "${STUB_FAIL:-}" != url ]] || exit 1
    encoded "${STUB_URL:-}"
    ;;
  'get secret smoke-app -n smoke-ns -o jsonpath={.data.DATABASE_URL_POSTGRES} --ignore-not-found')
    [[ "${STUB_FAIL:-}" != url-postgres ]] || exit 1
    encoded "${STUB_URL_POSTGRES:-}"
    ;;
  'get deployment '*) echo deployment.apps/smoke ;;
  'get statefulset '*) echo statefulset.apps/smoke ;;
  'create namespace '*) echo 'kind: Namespace' ;;
  # The provider file comes from stdin. STUB_CHANGE: this file changes just before the read.
  'create configmap llm-proxy-api-config -n smoke-ns --from-file=api_providers.yaml=/dev/stdin --dry-run=client -o yaml')
    [[ -z "${STUB_CHANGE:-}" ]] || echo '# changed' >> "${STUB_CHANGE}"
    printf 'kind: ConfigMap\ncontent: %s\n' "$(base64 | tr -d '\n')"
    ;;
  'delete --ignore-not-found=true configmap llm-proxy-api-config -n smoke-ns') ;;
  'get crd servicemonitors.monitoring.coreos.com') [[ "${STUB_OPERATOR:-}" == true ]] ;;
  'get crd servicemonitors.monitoring.coreos.com -o name --ignore-not-found')
    [[ "${STUB_FAIL:-}" != read ]] || exit 1
    [[ "${STUB_OPERATOR:-}" != true ]] || echo customresourcedefinition.apiextensions.k8s.io/servicemonitors.monitoring.coreos.com
    ;;
  'delete --ignore-not-found=true servicemonitor '*) [[ "${STUB_OPERATOR:-}" == true && "${STUB_FAIL:-}" != delete ]] ;;
  '-n smoke-ns rollout status statefulset/llm-proxy-redis-'*) [[ "$*" != *"${STUB_NOT_READY:-none}"* ]] ;;
  'delete --ignore-not-found=true statefulset,service '*) ;;
  'apply -f -' | 'apply --server-side --force-conflicts -f -' | 'create -f -' | 'replace -f -')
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
[[ "$1" != upgrade || "${STUB_FAIL:-}" != helm ]] || exit 1
# Without STUB_RELEASES, no release exists.
[[ "$1" != status || "${STUB_RELEASES:-}" == true ]]
STUB
chmod +x "${fixture}/kubectl" "${fixture}/helm"

# The old names of the recipe refuse before any tool call.
for old in g-way llm-proxy; do
  : > "${STUB_LOG}"
  if bin/netcup-kube install "${old}" --env-file "${fixture}/target.env" > "${fixture}/output" 2>&1; then
    echo "The old recipe name ${old} was accepted" >&2
    exit 1
  fi
  grep -q "unknown recipe: ${old}$" "${fixture}/output"
  [[ ! -s "${STUB_LOG}" ]]
done

for entry in gway direct; do
  for form in true false 1 t T TRUE True ""; do
    : > "${STUB_LOG}"
    if [[ "${entry}" != direct ]]; then
      DRY_RUN="${form}" bin/netcup-kube install "${entry}" --env-file "${fixture}/target.env" \
        --namespace smoke-ns --secret-name smoke-app --db-driver sqlite --create-secret > "${fixture}/output" 2>&1
    else
      DRY_RUN="${form}" bash scripts/recipes/gway/install.sh \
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

# A dry run with the server of the postgres recipe (the default driver), the dedicated Redis and the restart.
: > "${STUB_LOG}"
DRY_RUN=true STUB_POSTGRES=true bash scripts/recipes/gway/install.sh \
  --namespace smoke-ns --secret-name smoke-app --create-secret --enable-redis --restart > "${fixture}/output" 2>&1
for step in 'k apply -f -' \
  'k -n smoke-ns rollout status statefulset/llm-proxy-redis-events' \
  'k -n smoke-ns rollout status statefulset/llm-proxy-redis-cache' 'helm upgrade --install llm-proxy' \
  'k rollout restart -n smoke-ns deployment.apps/smoke' 'k rollout restart -n smoke-ns statefulset.apps/smoke'; do
  grep -qF "[DRY_RUN] ${step} " "${fixture}/output"
done
# Only reads are allowed.
if grep -Ev "^${fixture}/kubeconfig (get |config current-context$|create namespace smoke-ns --dry-run=client )" "${STUB_LOG}"; then
  echo 'Dry-run with PostgreSQL, Redis and restart made a writing call' >&2
  exit 1
fi

# The database of the gateway.
db_fail() {
  echo "Database: $*" >&2
  exit 1
}
db_run() { # [<option>...]: ${STUB_LOG}, ${STUB_APPLIED} and ${fixture}/output hold this run.
  : > "${STUB_LOG}"
  : > "${fixture}/applied"
  rc=0
  DRY_RUN=false STUB_APPLIED="${fixture}/applied" LLM_PROXY_MANAGEMENT_TOKEN="" LLM_PROXY_ENCRYPTION_KEY="" \
    bash scripts/recipes/gway/install.sh \
    --namespace smoke-ns --secret-name smoke-app "$@" > "${fixture}/output" 2>&1 || rc=$?
  if grep -q 'smoke-pg-sentinel\|url-sentinel' "${STUB_LOG}" "${fixture}/output"; then db_fail "the run with $* leaked a password"; fi
  if grep -qiE 'mysql-auth|bitnami|^helm (repo|.* llm-proxy-mysql )' "${STUB_LOG}"; then db_fail "the run with $* installs MySQL"; fi
}
written_url() { sed -n "s/.*\"$1\":\"\([^\"]*\)\".*/\1/p" "${fixture}/applied" | base64 -d; }
db_ok() { # <driver> <key of its URL> <URL that the run writes, or ""> [<option>...]
  db_run "${@:4}"
  [[ "${rc}" == 0 && "$(written_url "$2")" == "$3" ]] || db_fail "wrong run with ${*:4}: $(cat "${fixture}/output")"
  # A run for PostgreSQL never changes the URL of MySQL.
  [[ "$1" != postgres || -z "$3" || "$(written_url DATABASE_URL)" == "${STUB_URL:-}" ]] || db_fail "the run with ${*:4} changed DATABASE_URL"
  for setting in 'secrets.databaseUrl.existingSecret.name=smoke-app' "secrets.databaseUrl.existingSecret.key=$2" "env.DB_DRIVER=$1"; do
    grep -q "^helm upgrade --install llm-proxy .* ${setting} " "${STUB_LOG}" || db_fail "the Helm call with ${*:4} lacks ${setting}"
  done
}
db_refuses() { # <text> [<option>...]: refuses with the guide before the first write
  db_run "${@:2}"
  [[ "${rc}" == 1 ]] || db_fail "accepted ${*:2}"
  for text in "$1" 'Nothing was changed.' 'scripts/recipes/gway/README.md, section "Database"'; do
    grep -qF -- "${text}" "${fixture}/output" || db_fail "the refusal lacks '${text}': $(cat "${fixture}/output")"
  done
  if grep -vE "^${fixture}/kubeconfig (get|config current-context)" "${STUB_LOG}"; then db_fail "a write before the refusal of ${*:2}"; fi
}
built='postgres://app:smoke-pg-sentinel@postgres.platform.svc.cluster.local:5432/app?sslmode=disable' # secret-scan:allow invented test value
external='postgresql://u:url-sentinel@db.example.com/app'                                             # secret-scan:allow invented test value
mysql='u:url-sentinel@tcp(db.example.com:3306)/app?parseTime=true'
pg_key=DATABASE_URL_POSTGRES
STUB_POSTGRES=true db_ok postgres "${pg_key}" "${built}" --create-secret
# The URL holds the password in percent-encoding, byte by byte.
STUB_POSTGRES=true STUB_PASSWORD='smoke-pg-sentinel#/@%é._~' \
  db_ok postgres "${pg_key}" "${built/sentinel/sentinel%23%2F%40%25%C3%A9._~}" --create-secret
# A given URL wins over the server in the cluster.
LLM_PROXY_DATABASE_URL="${external}" db_ok postgres "${pg_key}" "${external}" --create-secret
if grep -qE 'get (service|secret|statefulset) postgres ' "${STUB_LOG}"; then db_fail "a given URL reads the server in the cluster"; fi
LLM_PROXY_DATABASE_URL="${mysql}" db_ok mysql DATABASE_URL "${mysql}" --create-secret --db-driver mysql
# The move from MySQL. When Helm fails, the old revision still finds its URL in DATABASE_URL.
STUB_POSTGRES=true STUB_URL="${mysql}" STUB_FAIL=helm db_run --create-secret
[[ "${rc}" == 1 && "$(written_url DATABASE_URL)" == "${mysql}" && "$(written_url "${pg_key}")" == "${built}" ]] ||
  db_fail "wrong keys after a failed Helm step: $(cat "${fixture}/output")"
grep -q '^helm upgrade ' "${STUB_LOG}" || db_fail "the run stopped before the Helm step"
# A second run completes the move, with and without --create-secret.
STUB_POSTGRES=true STUB_URL="${mysql}" STUB_URL_POSTGRES="${built}" db_ok postgres "${pg_key}" "${built}" --create-secret
STUB_URL="${mysql}" STUB_URL_POSTGRES="${built}" db_ok postgres "${pg_key}" ""
# The way back needs no --create-secret.
STUB_URL="${mysql}" STUB_URL_POSTGRES="${built}" db_ok mysql DATABASE_URL "" --db-driver mysql
# A rerun uses the stored URL. A Secret without the new key can hold the URL of PostgreSQL in DATABASE_URL.
for url in "${built}" "${external}"; do
  STUB_URL_POSTGRES="${url}" db_ok postgres "${pg_key}" ""
  STUB_URL="${url}" db_ok postgres DATABASE_URL ""
done
STUB_URL="${mysql}" db_ok mysql DATABASE_URL "" --db-driver MySQL

for server in "" service-only secret-only; do
  STUB_POSTGRES="${server}" db_refuses "netcup-kube install postgres" --create-secret
done
STUB_POSTGRES=true STUB_FAIL=service db_refuses 'Could not read the Service postgres' --create-secret
STUB_POSTGRES=true STUB_FAIL=password db_refuses 'Could not read the Secret postgres' --create-secret
STUB_POSTGRES=true STUB_FAIL=ready db_refuses 'Could not read the StatefulSet postgres' --create-secret
for ready in "" 0; do
  STUB_POSTGRES=true STUB_READY="${ready}" db_refuses 'The PostgreSQL server postgres in the namespace platform is not ready.' --create-secret
  grep -qF 'scripts/recipes/postgres/README.md, section "When the server is not ready"' "${fixture}/output"
done
wrong='is missing or belongs to another driver than'
for driver in postgres mysql; do
  db_refuses "${wrong} ${driver}" --db-driver "${driver}"
  grep -q -- --create-secret "${fixture}/output"
  STUB_FAIL=url db_refuses 'Could not read DATABASE_URL in the Secret smoke-app' --db-driver "${driver}"
done
# A failed read or a wrong URL in the key of PostgreSQL does not fall back to DATABASE_URL. MySQL never uses this key.
STUB_URL="${external}" STUB_FAIL=url-postgres db_refuses 'Could not read DATABASE_URL_POSTGRES in the Secret smoke-app'
STUB_URL="${external}" STUB_URL_POSTGRES="${mysql}" db_refuses "${wrong} postgres"
STUB_URL_POSTGRES="${mysql}" db_refuses "${wrong} mysql" --db-driver mysql
# A given URL needs --create-secret, also when the stored URL is valid.
unused='A database URL needs --create-secret.'
STUB_URL="${external}" LLM_PROXY_DATABASE_URL="${external}" db_refuses "${unused}"
STUB_URL="${external}" db_refuses "${unused}" --database-url "${external}"
STUB_URL="${mysql}" LLM_PROXY_DATABASE_URL="${mysql}" db_refuses "${unused}" --db-driver mysql
LLM_PROXY_DATABASE_URL="${external}" db_refuses "${unused}" --db-driver sqlite
STUB_URL="${mysql}" db_refuses "${wrong} postgres"
STUB_URL="${external}" db_refuses "${wrong} mysql" --db-driver mysql
LLM_PROXY_DATABASE_URL="${mysql}" db_refuses "${wrong} postgres" --create-secret
grep -qF 'If the given URL is correct, pass its driver with --db-driver.' "${fixture}/output" ||
  db_fail "the refusal of a given URL lacks --db-driver: $(cat "${fixture}/output")"
for url in "${built}" "${external}"; do LLM_PROXY_DATABASE_URL="${url}" db_refuses "${wrong} mysql" --create-secret --db-driver mysql; done
# With --create-secret, MySQL needs a given URL, also when the Secret has one.
STUB_URL="${mysql}" db_refuses "${wrong} mysql" --create-secret --db-driver mysql
grep -qF 'A run with --create-secret does not use the stored URL. Set LLM_PROXY_DATABASE_URL to a URL for the driver mysql.' "${fixture}/output" ||
  db_fail "the refusal with --create-secret lacks the remedy: $(cat "${fixture}/output")"
if grep -q 'To keep the stored URL' "${fixture}/output"; then db_fail "the refusal with --create-secret offers the stored URL"; fi
for option in --mysql-storage --force-mysql-upgrade --use-platform-postgres --use-platform-redis; do
  db_run "${option}"
  grep -q "Unknown argument: ${option}" "${fixture}/output" && [[ "${rc}" == 1 && ! -s "${STUB_LOG}" ]] || db_fail "accepted ${option}"
done

# The dedicated Redis servers.
fail() {
  echo "Dedicated Redis: $*" >&2
  exit 1
}
export STUB_APPLIED="${fixture}/applied"
redis_run() { # [<option>...]: ${STUB_LOG}, ${STUB_APPLIED} and ${fixture}/output hold this run.
  : > "${STUB_LOG}"
  : > "${STUB_APPLIED}"
  DRY_RUN=false LLM_PROXY_MANAGEMENT_TOKEN="" LLM_PROXY_ENCRYPTION_KEY="" bash scripts/recipes/gway/install.sh \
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

# The alert rules of the gateway need the option and the Prometheus Operator.
alerts=' --set metrics.prometheusRule.enabled=true --set-string metrics.prometheusRule.labels.release=kube-prometheus-stack '
for run in 'true --enable-metrics' 'false --enable-metrics' 'true'; do
  read -r operator option <<< "${run}"
  STUB_OPERATOR="${operator}" redis_ok ${option:+"${option}"}
  call="$(grep '^helm upgrade --install llm-proxy ' "${STUB_LOG}")"
  if [[ "${run}" == 'true --enable-metrics' ]]; then
    [[ "${call}" == *"${alerts}"* ]] || fail "the gateway lacks the alert rules: ${call}"
  elif [[ "${call}" == *metrics.prometheusRule* ]]; then
    fail "alert rules with the operator ${operator} and the option '${option}'"
  fi
done

# The provider file of the gateway. The comma and the equals sign in its name would break an argument of kubectl.
providers="${fixture}/providers,a=b.yaml"
printf 'apis:\n  openai:\n    allowed_endpoints: [/v1/file-sentinel]\n    param_whitelist: {}\n\n\n' > "${providers}"
helm_call() { grep '^helm upgrade --install llm-proxy ' "${STUB_LOG}"; }
provider_args() {
  printf ' --set-json volumes=[{"name":"tmp","emptyDir":{}},{"name":"data","emptyDir":{}},{"name":"logs","emptyDir":{}},{"name":"config","configMap":{"name":"llm-proxy-api-config"}},{"name":"certs","emptyDir":{}}]'
  # The annotation is the checksum of the written ConfigMap.
  printf ' --set-string podAnnotations.netcup-kube/api-config=%s' "$(grep -A1 '^kind: ConfigMap$' "${STUB_APPLIED}" | cksum)"
}
redis_ok
plain="$(helm_call)"
[[ "${plain}" != *volumes* && "${plain}" != *api-config* ]] || fail "a provider file without the option: ${plain}"
if grep -q configmap "${STUB_LOG}"; then fail "a ConfigMap without the option"; fi
with_file() { # [<option>...]: the exact file is in the ConfigMap before the Helm step, and Helm gets only the two values more
  redis_ok "$@"
  [[ "$(writes)" == 'apply -f -
create configmap llm-proxy-api-config -n smoke-ns --from-file=api_providers.yaml=/dev/stdin --dry-run=client -o yaml
apply --server-side --force-conflicts -f -
helm upgrade --install llm-proxy' ]] || fail "unexpected calls with a provider file: $(writes)"
  sed -n 's/^content: //p' "${STUB_APPLIED}" | base64 -d | cmp - "${providers}"
  [[ "$(helm_call)" == "${plain}$(provider_args)" ]] || fail "unexpected Helm call with a provider file: $(helm_call)"
  if grep -q file-sentinel "${STUB_LOG}" "${fixture}/output"; then fail "the run shows the provider file"; fi
}
LLM_PROXY_API_CONFIG="${fixture}/missing" with_file --api-config "${providers}"
before="$(helm_call)"
with_file "--api-config=${providers}"
[[ "$(helm_call)" == "${before}" ]] || fail "an unchanged provider file changes the annotation: $(helm_call)"
# When the file changes during a run, the annotation matches the written ConfigMap.
STUB_CHANGE="${providers}" with_file --api-config "${providers}"
changed="$(helm_call)"
[[ "${changed}" != "${before}" ]] || fail "a changed provider file keeps the annotation"
LLM_PROXY_API_CONFIG="${providers}" with_file
[[ "$(helm_call)" == "${changed}" ]] || fail "the next run with the same file changes the annotation: $(helm_call)"

: > "${STUB_LOG}"
DRY_RUN=true bash scripts/recipes/gway/install.sh --namespace smoke-ns --secret-name smoke-app --db-driver sqlite \
  --create-secret --api-config "${providers}" > "${fixture}/output" 2>&1
grep -q '^\[DRY_RUN\] k apply --server-side --force-conflicts -f - $' "${fixture}/output" || fail "the dry run does not show the ConfigMap"
if grep -qE ' (apply|replace) |^helm |secret-write' "${STUB_LOG}"; then fail "the dry run with a provider file writes"; fi

refuses_file() { # <file> <message>: refuses before the first call and without the content
  if redis_run --api-config "$1"; then fail "accepted the provider file $1"; fi
  grep -qF -- "$2" "${fixture}/output" || fail "the refusal of $1 lacks '$2': $(cat "${fixture}/output")"
  [[ ! -s "${STUB_LOG}" ]] || fail "a call before the refusal of $1: $(cat "${STUB_LOG}")"
  if grep -q file-sentinel "${fixture}/output"; then fail "the refusal shows the provider file"; fi
}
for file in "${fixture}/missing" "${fixture}"; do refuses_file "${file}" "is not a readable file"; done
for key in apis allowed_endpoints param_whitelist; do
  sed "s/${key}:/# &/" "${providers}" > "${fixture}/incomplete"
  refuses_file "${fixture}/incomplete" "has no line \"${key}:\""
done
# The uninstall does not need the file.
LLM_PROXY_API_CONFIG="${fixture}/missing" CONFIRM=true redis_ok --uninstall

monitors='delete --ignore-not-found=true servicemonitor llm-proxy-redis-events-metrics llm-proxy-redis-cache-metrics -n smoke-ns
'
for operator in true false; do
  STUB_OPERATOR="${operator}" CONFIRM=true redis_ok --uninstall
  [[ "${operator}" == true ]] || monitors=""
  # The claims data-llm-proxy-redis-events-0 and data-llm-proxy-mysql-0 and the server postgres are in no call.
  [[ "$(writes)" == "helm uninstall llm-proxy --namespace smoke-ns
helm uninstall llm-proxy-mysql --namespace smoke-ns
helm uninstall llm-proxy-redis --namespace smoke-ns
helm uninstall llm-proxy-redis-events --namespace smoke-ns
helm uninstall llm-proxy-redis-cache --namespace smoke-ns
${monitors}delete --ignore-not-found=true statefulset,service llm-proxy-redis-events llm-proxy-redis-cache -n smoke-ns
delete --ignore-not-found=true configmap llm-proxy-api-config -n smoke-ns" ]] || fail "unexpected uninstall: $(writes)"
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
  DRY_RUN=false bin/netcup-kube install gway --env-file "${fixture}/quoted.env" \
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
  EXPECT_STORED_KEY=true DRY_RUN=true bin/netcup-kube install gway --env-file "${fixture}/quoted.env" \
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
if DRY_RUN=false KUBECONFIG="${fixture}/missing.yaml" bash scripts/recipes/gway/install.sh \
  --namespace smoke-ns --secret-name smoke-app --db-driver sqlite --create-secret > "${fixture}/output" 2>&1; then
  echo 'Missing kubeconfig was accepted' >&2
  exit 1
fi
grep -q "Kubeconfig ${fixture}/missing.yaml not found. Copy it from the server (scp " "${fixture}/output"
[[ ! -s "${STUB_LOG}" && ! -e "${fixture}/missing.yaml" ]]

for form in true 1 t T TRUE True false; do
  : > "${STUB_LOG}"
  DRY_RUN=false LLM_PROXY_MANAGEMENT_TOKEN="" LLM_PROXY_ENCRYPTION_KEY="" LLM_PROXY_CREATE_SECRET="${form}" \
    bash scripts/recipes/gway/install.sh \
    --namespace smoke-ns --secret-name smoke-app --db-driver sqlite > "${fixture}/output" 2>&1
  if [[ "${form}" == true ]]; then
    [[ "$(grep -c '^application-secret-write$' "${STUB_LOG}")" == 1 ]]
    grep -q -- '--set-string podAnnotations.netcup-kube/restartedAt=20' "${STUB_LOG}"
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
  NETCUP_KUBE_BIN="${fixture}/${helper}" bash scripts/recipes/gway/install.sh --help > /dev/null
  if DRY_RUN=false NETCUP_KUBE_BIN="${fixture}/${helper}" bash scripts/recipes/gway/install.sh > "${fixture}/output" 2>&1; then
    echo "Unavailable helper was accepted: ${helper}" >&2
    exit 1
  fi
  grep -q 'Build bin/netcup-kube' "${fixture}/output"
  [[ ! -s "${STUB_LOG}" ]]
done
if CONFIRM=false bash scripts/recipes/gway/install.sh --uninstall > "${fixture}/output" 2>&1; then
  echo 'Uninstall bypassed confirmation' >&2
  exit 1
fi
grep -q 'CONFIRM=true' "${fixture}/output"
grep -q 'ConfigMap llm-proxy-api-config' "${fixture}/output"
: > "${STUB_LOG}"
DRY_RUN=true CONFIRM=true bash scripts/recipes/gway/install.sh --uninstall > "${fixture}/output" 2>&1
grep -q '^\[DRY_RUN\] helm uninstall llm-proxy ' "${fixture}/output"
if [[ "$(cat "${STUB_LOG}")" != "${fixture}/kubeconfig config current-context
${fixture}/kubeconfig get crd servicemonitors.monitoring.coreos.com -o name --ignore-not-found" ]]; then
  echo 'Dry-run uninstall made another call than the two reads' >&2
  exit 1
fi
echo 'llm-proxy Secret entry-point smoke passed'

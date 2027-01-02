#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="$(cd "${SCRIPT_DIR}/../.." && pwd)"

# shellcheck disable=SC1091
source "${SCRIPTS_DIR}/lib/common.sh"
# shellcheck disable=SC1091
RECIPE_HAS_DRY_RUN=true source "${SCRIPTS_DIR}/recipes/lib.sh"

usage() {
  cat << 'EOF'

Install gway on the cluster using the official OCI Helm chart from ghcr.io.

By default, uses the published OCI chart. For development/testing, you can use
a local chart directory or clone from a specific Git ref.

Usage:
  netcup-kube install gway [options]

Options:
  --namespace <name>         Namespace to install into (default: platform).
  --release <name>           Helm release name (default: llm-proxy).
  --secret-name <name>       Kubernetes Secret name to create/use (default: <release>-secrets).
  --create-secret            Create/Update the Kubernetes Secret from provided env/flags (default: false).
  --restart                  Restart gway workloads after install/upgrade (rollout restart) (default: false).
  --db-driver <name>         Database driver: sqlite|postgres|mysql (default: postgres).
                             With postgres and --create-secret, the recipe uses the server of 'netcup-kube install postgres'
                             in the namespace platform, or the server of --database-url. mysql is only for an
                             external server with --database-url. Without --create-secret, the stored URL is used.
                             The Secret holds the URL of postgres in DATABASE_URL_POSTGRES and the URL of mysql in DATABASE_URL.
                             Without DATABASE_URL_POSTGRES, postgres also reads DATABASE_URL.
  --chart-version <X.Y.Z>    One gway version for the OCI chart and the image tag
                             (default: CHART_VERSION_LLM_PROXY in scripts/recipes/recipes.conf).
                             With a local chart or a Git clone, it changes only the image tag.
                             A version up to 0.2.0 also needs --image-repo ghcr.io/mfittko/g-way.
  --use-oci                  Use OCI Helm chart from ghcr.io (default: true).
  --chart-dir <path>         Local path to the llm-proxy chart directory (disables OCI).
  --git-url <url>            Git URL to clone gway from (default: https://github.com/mfittko/gway.git).
  --git-ref <ref>            Git ref/branch to use when cloning (default: main).
  --image-repo <repo>        Override image.repository. A fork also needs --image-tag.
  --image-tag <tag>          Override only the image tag (default: the chart version).
  --management-token <tok>   MANAGEMENT_TOKEN value (WARNING: may leak via shell history).
  --database-url <url>       Database URL (WARNING: may leak via shell history).
  --enable-redis             Install two dedicated Redis servers for event bus + HTTP cache (AUTH disabled; insecure).
                             The first run after a Bitnami installation starts with empty servers. See the recipe README.
  --allow-insecure-redis-no-auth  The same as --enable-redis.
  --force-redis-upgrade      Accepted without effect, because each run with --enable-redis applies the Redis servers.
  --enable-metrics           Add a ServiceMonitor and the alert rules when the Prometheus Operator is present (default: false).
                             The metrics page is always on, because values.yaml enables it.
  --enable-dispatcher        Enable the gway dispatcher workload (file backend) (default: false).
  --enable-redis-dashboard   Enable the chart's Redis metrics Grafana dashboard ConfigMap (default: false).
  --host <a,b,c>             Enable Ingress for gway and serve it at each of these names (lowercase, without a port).
                             Only the paths /v1 and /health are public. Use a port-forward for /manage. See the recipe README.
  --admin-host <a,b,c>       Enable Ingress for gway admin UI and serve it at each of these names.
                             To change a name, first pass the new and the old name. See the recipe README.
  --api-config <file>        Complete provider file of gway. It replaces the built-in lists of the allowed paths and models for
                             all projects. Without it, the built-in lists apply. Guide: scripts/recipes/gway/README.md,
                             section "Change the allowed paths and models".
  --uninstall                Uninstall gway with its dedicated Redis servers, an old dedicated MySQL release
                             and the ConfigMap <release>-api-config. The volumes stay.
                             The server of 'netcup-kube install postgres' is not changed.
  -h, --help                 Show this help.

Environment:
  KUBECONFIG                 Kubeconfig to use. If not set, defaults to /etc/rancher/k3s/k3s.yaml (on the node).

                             When running locally via `bin/netcup-kube install ...`, the kubeconfig defaults to
                             ./config/k3s.yaml. A missing kubeconfig refuses. Copy it first:
                             scp <user>@<host>:/etc/rancher/k3s/k3s.yaml <file>
  CONFIRM=true               Required for non-interactive destructive actions.
  LLM_PROXY_CHART_VERSION    Alternative to --chart-version.
  LLM_PROXY_USE_OCI          true|false (default: true) - use OCI chart from ghcr.io.
  LLM_PROXY_CHART_DIR        Alternative to --chart-dir (disables OCI).
  LLM_PROXY_GIT_URL          Alternative to --git-url.
  LLM_PROXY_GIT_REF          Alternative to --git-ref.
  LLM_PROXY_MANAGEMENT_TOKEN Alternative to --management-token.
  LLM_PROXY_DATABASE_URL     Alternative to --database-url.
  LLM_PROXY_ENCRYPTION_KEY   Encryption key for secrets-at-rest (recommended: openssl rand -base64 32).
  LLM_PROXY_DB_DRIVER        Alternative to --db-driver.
  LLM_PROXY_CREATE_SECRET    true|false (default: false) - create/update the Secret (otherwise it must already exist).
  LLM_PROXY_ALLOW_INSECURE_REDIS_NO_AUTH true|false (default: false)
  LLM_PROXY_FORCE_REDIS_UPGRADE  Accepted without effect, like --force-redis-upgrade.
  LLM_PROXY_REDIS_<value>    CPU_REQUEST, CPU_LIMIT, MEMORY_REQUEST or MEMORY_LIMIT of each dedicated Redis server.
                             With EXPORTER_ in front of these names: the values of its metrics exporter.
  LLM_PROXY_ENABLE_METRICS   true|false (default: false) - like --enable-metrics. false omits both objects, and the metrics page stays on.
  LLM_PROXY_ENABLE_DISPATCHER true|false (default: false) - enable dispatcher workload.
  LLM_PROXY_ENABLE_REDIS_DASHBOARD true|false (default: false) - enable Redis metrics Grafana dashboard (chart-provided).
  LLM_PROXY_CPU_REQUEST      Optional CPU request override for gway workload (e.g. 50m).
  LLM_PROXY_CPU_LIMIT        Optional CPU limit override for gway workload (e.g. 500m).
  LLM_PROXY_MEMORY_REQUEST   Optional memory request override for gway workload (e.g. 128Mi).
  LLM_PROXY_MEMORY_LIMIT     Optional memory limit override for gway workload (e.g. 512Mi).
  LLM_PROXY_HOST             Alternative to --host.
  LLM_PROXY_ADMIN_HOST       Alternative to --admin-host.
  LLM_PROXY_API_CONFIG       Alternative to --api-config. Use an absolute path in an env file.

Notes:
  - Recommended: provide secrets via env vars or interactive prompts (not CLI flags).
  - The recipe refuses before the first change when the database URL is missing or belongs to another driver,
    when the server of 'netcup-kube install postgres' is needed and not ready, and when --database-url is given
    without --create-secret.
    Guide: scripts/recipes/gway/README.md, section "Database".
  - Temporary: this recipe currently forces image.pullPolicy=Always to ensure republished image tags are pulled.
    Once automated patch releases (immutable tags) are in place, we should revert to the chart default (IfNotPresent).
  - Redis (dedicated): installing dedicated Redis with AUTH disabled is insecure and must be explicitly enabled with
    --enable-redis (preferred) or --allow-insecure-redis-no-auth / LLM_PROXY_ALLOW_INSECURE_REDIS_NO_AUTH=true.
  - Prometheus: The metrics page and the service annotations are always on. --enable-metrics adds
    the ServiceMonitor and the alert rules.
  - --host and --admin-host do not change Caddy. The recipe prints one command to run next for all names:
    netcup-kube remote --config <deployment.env> run -- dns --type edge-http --add-domains <a,b,c>
    The dns command changes only the host list of Caddy. Read the printed notes first.
EOF
}

NAMESPACE="${NAMESPACE_PLATFORM}"
RELEASE="llm-proxy"
SECRET_NAME=""

CREATE_SECRET="${LLM_PROXY_CREATE_SECRET:-false}"

RESTART_AFTER_INSTALL="false"

USE_OCI="${LLM_PROXY_USE_OCI:-true}"
CHART_VERSION="${LLM_PROXY_CHART_VERSION:-}"
CHART_DIR="${LLM_PROXY_CHART_DIR:-}"
GIT_URL="${LLM_PROXY_GIT_URL:-https://github.com/mfittko/gway.git}"
GIT_REF="${LLM_PROXY_GIT_REF:-main}"

IMAGE_REPO=""
IMAGE_TAG=""

MANAGEMENT_TOKEN="${LLM_PROXY_MANAGEMENT_TOKEN:-}"
DATABASE_URL="${LLM_PROXY_DATABASE_URL:-}"
ENCRYPTION_KEY="${LLM_PROXY_ENCRYPTION_KEY:-}"
DB_DRIVER="${LLM_PROXY_DB_DRIVER:-postgres}"

ALLOW_INSECURE_REDIS_NO_AUTH="${LLM_PROXY_ALLOW_INSECURE_REDIS_NO_AUTH:-false}"
FORCE_REDIS_UPGRADE="${LLM_PROXY_FORCE_REDIS_UPGRADE:-false}"
ENABLE_METRICS="${LLM_PROXY_ENABLE_METRICS:-false}"
ENABLE_DISPATCHER="${LLM_PROXY_ENABLE_DISPATCHER:-false}"
ENABLE_REDIS_DASHBOARD="${LLM_PROXY_ENABLE_REDIS_DASHBOARD:-false}"
CPU_REQUEST="${LLM_PROXY_CPU_REQUEST:-}"
CPU_LIMIT="${LLM_PROXY_CPU_LIMIT:-}"
MEMORY_REQUEST="${LLM_PROXY_MEMORY_REQUEST:-}"
MEMORY_LIMIT="${LLM_PROXY_MEMORY_LIMIT:-}"

# Dedicated Redis sizing.
# Redis is used for Streams (event bus) and can also be used for HTTP caching; both are latency-sensitive.
DEFAULT_REDIS_CPU_REQUEST="${LLM_PROXY_REDIS_CPU_REQUEST:-250m}"
DEFAULT_REDIS_CPU_LIMIT="${LLM_PROXY_REDIS_CPU_LIMIT:-1000m}"
DEFAULT_REDIS_MEMORY_REQUEST="${LLM_PROXY_REDIS_MEMORY_REQUEST:-256Mi}"
DEFAULT_REDIS_MEMORY_LIMIT="${LLM_PROXY_REDIS_MEMORY_LIMIT:-1Gi}"
DEFAULT_REDIS_EXPORTER_CPU_REQUEST="${LLM_PROXY_REDIS_EXPORTER_CPU_REQUEST:-50m}"
DEFAULT_REDIS_EXPORTER_CPU_LIMIT="${LLM_PROXY_REDIS_EXPORTER_CPU_LIMIT:-150m}"
DEFAULT_REDIS_EXPORTER_MEMORY_REQUEST="${LLM_PROXY_REDIS_EXPORTER_MEMORY_REQUEST:-64Mi}"
DEFAULT_REDIS_EXPORTER_MEMORY_LIMIT="${LLM_PROXY_REDIS_EXPORTER_MEMORY_LIMIT:-192Mi}"

HOSTNAME_MAIN="${LLM_PROXY_HOST:-}"
HOSTNAME_ADMIN="${LLM_PROXY_ADMIN_HOST:-}"
API_CONFIG="${LLM_PROXY_API_CONFIG:-}"

UNINSTALL="false"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --namespace)
      shift
      NAMESPACE="${1:-}"
      ;;
    --namespace=*)
      NAMESPACE="${1#*=}"
      ;;
    --release)
      shift
      RELEASE="${1:-}"
      ;;
    --release=*)
      RELEASE="${1#*=}"
      ;;
    --secret-name)
      shift
      SECRET_NAME="${1:-}"
      ;;
    --secret-name=*)
      SECRET_NAME="${1#*=}"
      ;;
    --create-secret)
      CREATE_SECRET="true"
      ;;
    --create-secret=true | --create-secret=false)
      CREATE_SECRET="${1#*=}"
      ;;
    --restart)
      RESTART_AFTER_INSTALL="true"
      ;;
    --db-driver)
      shift
      DB_DRIVER="${1:-}"
      ;;
    --db-driver=*)
      DB_DRIVER="${1#*=}"
      ;;
    --chart-version)
      shift
      CHART_VERSION="${1:-}"
      ;;
    --chart-version=*)
      CHART_VERSION="${1#*=}"
      ;;
    --use-oci)
      USE_OCI="true"
      ;;
    --chart-dir)
      shift
      CHART_DIR="${1:-}"
      USE_OCI="false"
      ;;
    --chart-dir=*)
      CHART_DIR="${1#*=}"
      USE_OCI="false"
      ;;
    --git-url)
      shift
      GIT_URL="${1:-}"
      ;;
    --git-url=*)
      GIT_URL="${1#*=}"
      ;;
    --git-ref)
      shift
      GIT_REF="${1:-}"
      ;;
    --git-ref=*)
      GIT_REF="${1#*=}"
      ;;
    --image-repo)
      shift
      IMAGE_REPO="${1:-}"
      ;;
    --image-repo=*)
      IMAGE_REPO="${1#*=}"
      ;;
    --image-tag)
      shift
      IMAGE_TAG="${1:-}"
      ;;
    --image-tag=*)
      IMAGE_TAG="${1#*=}"
      ;;
    --management-token)
      shift
      MANAGEMENT_TOKEN="${1:-}"
      ;;
    --management-token=*)
      MANAGEMENT_TOKEN="${1#*=}"
      ;;
    --database-url)
      shift
      DATABASE_URL="${1:-}"
      ;;
    --database-url=*)
      DATABASE_URL="${1#*=}"
      ;;
    --enable-redis)
      ALLOW_INSECURE_REDIS_NO_AUTH="true"
      ;;
    --allow-insecure-redis-no-auth)
      ALLOW_INSECURE_REDIS_NO_AUTH="true"
      ;;
    --force-redis-upgrade)
      FORCE_REDIS_UPGRADE="true"
      ;;
    --enable-metrics)
      ENABLE_METRICS="true"
      ;;
    --enable-dispatcher)
      ENABLE_DISPATCHER="true"
      ;;
    --enable-redis-dashboard)
      ENABLE_REDIS_DASHBOARD="true"
      ;;
    --host)
      shift
      HOSTNAME_MAIN="${1:-}"
      ;;
    --host=*)
      HOSTNAME_MAIN="${1#*=}"
      ;;
    --admin-host)
      shift
      HOSTNAME_ADMIN="${1:-}"
      ;;
    --admin-host=*)
      HOSTNAME_ADMIN="${1#*=}"
      ;;
    --api-config)
      shift
      API_CONFIG="${1:-}"
      ;;
    --api-config=*)
      API_CONFIG="${1#*=}"
      ;;
    --uninstall)
      UNINSTALL="true"
      ;;
    -h | --help | help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      usage
      exit 1
      ;;
  esac
  shift || true
done

if [[ "${DRY_RUN:-false}" != "true" ]]; then
  DRY_RUN="false"
fi

if [[ "${CREATE_SECRET}" != "true" ]]; then
  CREATE_SECRET="false"
fi

[[ -n "${NAMESPACE}" ]] || die "Namespace is required"
[[ -n "${RELEASE}" ]] || die "Release name is required"

if [[ -z "${SECRET_NAME}" ]]; then
  SECRET_NAME="${RELEASE}-secrets"
fi

if [[ "${UNINSTALL}" != "true" ]]; then
  recipe_require_binary
fi
recipe_check_kubeconfig "${DRY_RUN}"
need_cmd helm
if [[ "${UNINSTALL}" != "true" ]]; then
  host_list_form="a comma-separated list of lowercase DNS names without a port, for example a.example.com,b.example.com"
  [[ -z "${HOSTNAME_MAIN}" ]] || require_form --host "${HOSTNAME_MAIN}" "^${DNS_NAME_RE}(,${DNS_NAME_RE})*\$" "${host_list_form}"
  [[ -z "${HOSTNAME_ADMIN}" ]] || require_form --admin-host "${HOSTNAME_ADMIN}" "^${DNS_NAME_RE}(,${DNS_NAME_RE})*\$" "${host_list_form}"
  CHART_VERSION="${CHART_VERSION:-${CHART_VERSION_LLM_PROXY}}"
  # Helm would also accept a range, and a range is no image tag.
  require_form --chart-version "${CHART_VERSION}" '^[0-9]+\.[0-9]+\.[0-9]+$' "one version of the form X.Y.Z, for example 0.3.0"
  # Without a tag, the chart uses its appVersion, for example v0.2.0. No image has a tag with a "v".
  IMAGE_TAG="${IMAGE_TAG:-${CHART_VERSION}}"
  DB_DRIVER="$(printf '%s' "${DB_DRIVER:-postgres}" | tr '[:upper:]' '[:lower:]')"
  case "${DB_DRIVER}" in
    sqlite | postgres | mysql) ;;
    *)
      die "Invalid --db-driver/LLM_PROXY_DB_DRIVER value: '${DB_DRIVER}' (expected sqlite|postgres|mysql)"
      ;;
  esac
  if [[ "${ALLOW_INSECURE_REDIS_NO_AUTH}" == "true" ]]; then
    # Kubernetes accepts at most 52 characters for the name of a StatefulSet with a pod.
    require_form --release "${RELEASE}" '^[a-z]([a-z0-9-]{0,37}[a-z0-9])?$' "a lowercase DNS label of at most 39 characters that starts with a letter, because --enable-redis adds a suffix"
    require_form --namespace "${NAMESPACE}" "^${DNS_LABEL_RE}\$" "a lowercase DNS label, for example platform"
    for name in CPU_REQUEST CPU_LIMIT MEMORY_REQUEST MEMORY_LIMIT \
      EXPORTER_CPU_REQUEST EXPORTER_CPU_LIMIT EXPORTER_MEMORY_REQUEST EXPORTER_MEMORY_LIMIT; do
      value="DEFAULT_REDIS_${name}"
      require_form "LLM_PROXY_REDIS_${name}" "${!value}" '^[0-9]+(\.[0-9]+)?(m|[kMGTPE]|[KMGTPE]i)?$' "a number with an optional Kubernetes suffix, for example 0.5, 250m or 256Mi"
    done
  fi
  if [[ -n "${API_CONFIG}" ]]; then
    [[ -f "${API_CONFIG}" && -r "${API_CONFIG}" ]] || die "--api-config: ${API_CONFIG} is not a readable file. Nothing was changed."
    # gway ignores an unknown key. Without param_whitelist, it allows every model.
    for name in apis allowed_endpoints param_whitelist; do
      grep -qE "^[[:space:]]*${name}:" < "${API_CONFIG}" ||
        die "--api-config: ${API_CONFIG} has no line \"${name}:\". Nothing was changed. Pass a complete provider file of gway."
    done
  fi
  [[ "${FORCE_REDIS_UPGRADE}" != "true" ]] ||
    log "--force-redis-upgrade has no effect any more, because each run with --enable-redis applies the Redis servers."
fi
kubectl="$(recipe_kubectl_command)"

if [[ "${UNINSTALL}" == "true" ]]; then
  recipe_confirm_or_die "Uninstall gway (Helm release '${RELEASE}'), its dedicated Redis servers, the ConfigMap ${RELEASE}-api-config and an old dedicated MySQL release from namespace ${NAMESPACE}"
  # Without the Prometheus Operator, the cluster does not know the kind ServiceMonitor, and kubectl fails for it.
  monitor_crd="$(read_object get crd servicemonitors.monitoring.coreos.com -o name)"
  log "Uninstalling gway from namespace: ${NAMESPACE}"
  run helm uninstall "${RELEASE}" --namespace "${NAMESPACE}" || true
  # Older recipe versions installed a dedicated MySQL with the Bitnami chart. Its claim stays.
  run helm uninstall "${RELEASE}-mysql" --namespace "${NAMESPACE}" || true
  # Backwards compat: older recipe versions installed a single '${RELEASE}-redis'.
  run helm uninstall "${RELEASE}-redis" --namespace "${NAMESPACE}" || true
  # Older recipe versions installed the servers for the events and the cache with the Bitnami chart.
  run helm uninstall "${RELEASE}-redis-events" --namespace "${NAMESPACE}" || true
  run helm uninstall "${RELEASE}-redis-cache" --namespace "${NAMESPACE}" || true
  [[ -z "${monitor_crd}" ]] || run recipe_kdelete servicemonitor "${RELEASE}-redis-events-metrics" "${RELEASE}-redis-cache-metrics" -n "${NAMESPACE}"
  # The claim of the events server stays.
  run recipe_kdelete statefulset,service "${RELEASE}-redis-events" "${RELEASE}-redis-cache" -n "${NAMESPACE}"
  run recipe_kdelete configmap "${RELEASE}-api-config" -n "${NAMESPACE}"
  exit 0
fi

PLATFORM_NS="${NAMESPACE_PLATFORM}"

# The database. All reads and refusals come before the first change.
refuse_database() {
  die "$1 Nothing was changed. $2 Guide: scripts/recipes/gway/README.md, section \"Database\"."
}
# url_encode <text>: percent-encodes each byte that is not unreserved in a URL.
url_encode() {
  local LC_ALL=C i char code out=""
  for ((i = 0; i < ${#1}; i++)); do
    char="${1:i:1}"
    if [[ "${char}" != [A-Za-z0-9._~-] ]]; then
      printf -v code '%d' "'${char}"
      # Some versions of bash give a negative number for a byte above 127.
      printf -v char '%%%02X' "$((code & 255))"
    fi
    out+="${char}"
  done
  printf '%s' "${out}"
}
[[ "${CREATE_SECRET}" == "true" || -z "${DATABASE_URL}" ]] ||
  refuse_database "A database URL needs --create-secret." \
    "To store this URL, pass --create-secret. To use the stored URL, leave out --database-url and LLM_PROXY_DATABASE_URL."
if [[ "${CREATE_SECRET}" == "true" && "${DB_DRIVER}" == "postgres" && -z "${DATABASE_URL}" ]]; then
  retry="Restore the cluster access, then rerun the recipe with --create-secret."
  pg_service="$(k get service postgres -n "${PLATFORM_NS}" -o name --ignore-not-found)" ||
    refuse_database "Could not read the Service postgres in the namespace ${PLATFORM_NS}." "${retry}"
  pg_password="$(k get secret postgres -n "${PLATFORM_NS}" -o 'jsonpath={.data.password}' --ignore-not-found | base64 -d)" ||
    refuse_database "Could not read the Secret postgres in the namespace ${PLATFORM_NS}." "${retry}"
  [[ -n "${pg_service}" && -n "${pg_password}" ]] ||
    refuse_database "The namespace ${PLATFORM_NS} has no PostgreSQL server with the Service and the Secret postgres." \
      "Run 'netcup-kube install postgres' first, or set LLM_PROXY_DATABASE_URL for another server."
  # A failed first start of the server leaves the Service and the Secret.
  pg_ready="$(k get statefulset postgres -n "${PLATFORM_NS}" -o 'jsonpath={.status.readyReplicas}' --ignore-not-found)" ||
    refuse_database "Could not read the StatefulSet postgres in the namespace ${PLATFORM_NS}." "${retry}"
  [[ "${pg_ready:-0}" != 0 ]] ||
    refuse_database "The PostgreSQL server postgres in the namespace ${PLATFORM_NS} is not ready." \
      "Repair it with scripts/recipes/postgres/README.md, section \"When the server is not ready\", then rerun the recipe with --create-secret."
  DATABASE_URL="postgres://app:$(url_encode "${pg_password}")@postgres.${PLATFORM_NS}.svc.cluster.local:5432/app?sslmode=disable"
  log "Using the PostgreSQL server postgres in the namespace ${PLATFORM_NS}"
fi
# PostgreSQL has its own key. When Helm fails during the move from MySQL, the old pods still find their URL in DATABASE_URL.
database_keys=(DATABASE_URL)
[[ "${DB_DRIVER}" != "postgres" ]] || database_keys=(DATABASE_URL_POSTGRES DATABASE_URL)
database_key="${database_keys[0]}"
if [[ "${DB_DRIVER}" != "sqlite" ]]; then
  gateway_url="${DATABASE_URL}"
  if [[ "${CREATE_SECRET}" != "true" ]]; then
    for database_key in "${database_keys[@]}"; do
      gateway_url="$(k get secret "${SECRET_NAME}" -n "${NAMESPACE}" -o "jsonpath={.data.${database_key}}" --ignore-not-found | base64 -d)" ||
        refuse_database "Could not read ${database_key} in the Secret ${SECRET_NAME}." \
          "Restore the cluster access, then rerun the recipe. To set a new URL, pass --create-secret."
      [[ -z "${gateway_url}" ]] || break
    done
  fi
  case "${DB_DRIVER}:${gateway_url}" in
    postgres:postgres://* | postgres:postgresql://*) ;;
    postgres:* | mysql: | mysql:postgres://* | mysql:postgresql://*)
      remedy="To keep the stored URL, pass its driver with --db-driver. To set a URL, pass --create-secret, for an external server with LLM_PROXY_DATABASE_URL."
      [[ "${CREATE_SECRET}" != "true" ]] ||
        remedy="A run with --create-secret does not use the stored URL. Set LLM_PROXY_DATABASE_URL to a URL for the driver ${DB_DRIVER}. If the given URL is correct, pass its driver with --db-driver."
      refuse_database "The database URL of the gateway is missing or belongs to another driver than ${DB_DRIVER}." "${remedy}"
      ;;
  esac
fi

log "Installing gway into namespace: ${NAMESPACE}"

log "Temporary measure: forcing image.pullPolicy=Always (until automated patch releases exist)"
recipe_ensure_namespace "${NAMESPACE}"

# Redis (safe-by-default).
# Dedicated Redis with AUTH disabled is insecure and must be explicitly enabled.
redis_events_addr=""
redis_cache_url=""
event_bus_backend="in-memory"

# apply_redis <name> <yes|no>: applies one server. With "yes", it keeps its data in an append-only file on a volume.
apply_redis() {
  local manifests
  manifests="$(
    sed \
      -e "/# removed for appendonly $2\$/d" \
      -e "s| # removed for appendonly no\$||" \
      -e "s|__NAME__|$1|" \
      -e "s|__APPENDONLY__|$2|" \
      -e "s|__NAMESPACE__|${NAMESPACE}|" \
      -e "s|__STORAGE__|${DEFAULT_STORAGE_REDIS}|" \
      -e "s|__IMAGE_REDIS__|${IMAGE_REDIS}|" \
      -e "s|__IMAGE_REDIS_EXPORTER__|${IMAGE_REDIS_EXPORTER}|" \
      -e "s|__CPU_REQUEST__|${DEFAULT_REDIS_CPU_REQUEST}|" \
      -e "s|__CPU_LIMIT__|${DEFAULT_REDIS_CPU_LIMIT}|" \
      -e "s|__MEMORY_REQUEST__|${DEFAULT_REDIS_MEMORY_REQUEST}|" \
      -e "s|__MEMORY_LIMIT__|${DEFAULT_REDIS_MEMORY_LIMIT}|" \
      -e "s|__EXPORTER_CPU_REQUEST__|${DEFAULT_REDIS_EXPORTER_CPU_REQUEST}|" \
      -e "s|__EXPORTER_CPU_LIMIT__|${DEFAULT_REDIS_EXPORTER_CPU_LIMIT}|" \
      -e "s|__EXPORTER_MEMORY_REQUEST__|${DEFAULT_REDIS_EXPORTER_MEMORY_REQUEST}|" \
      -e "s|__EXPORTER_MEMORY_LIMIT__|${DEFAULT_REDIS_EXPORTER_MEMORY_LIMIT}|" \
      "${SCRIPT_DIR}/redis.yaml"
  )"
  # Without the Prometheus Operator, the annotations of the Service and the pod are the way to the metrics.
  k get crd servicemonitors.monitoring.coreos.com > /dev/null 2>&1 ||
    manifests="${manifests%%$'\n---\n# install.sh removes everything'*}"
  run k apply -f - <<< "${manifests}"
}

if [[ "${ALLOW_INSECURE_REDIS_NO_AUTH}" != "true" ]]; then
  log "Using in-memory event bus and no Redis HTTP cache by default."
  log "To install dedicated Redis with AUTH disabled (insecure), re-run with: --enable-redis"
else
  log "Installing dedicated Redis (no AUTH, insecure) for gway into namespace: ${NAMESPACE}"
  apply_redis "${RELEASE}-redis-events" yes
  apply_redis "${RELEASE}-redis-cache" no
  # The gateway keeps its old address until both servers answer.
  for name in "${RELEASE}-redis-events" "${RELEASE}-redis-cache"; do
    run k -n "${NAMESPACE}" rollout status "statefulset/${name}" --timeout=300s ||
      die "${name} is not ready, so the gateway was not changed. Check the pod, then rerun the install:
  ${kubectl} -n ${NAMESPACE} describe pod ${name}-0
  ${kubectl} -n ${NAMESPACE} logs ${name}-0 -c redis
Kubernetes does not replace a pod that never became ready. After you fix the cause, delete it:
  ${kubectl} -n ${NAMESPACE} delete pod ${name}-0"
  done

  redis_events_addr="${RELEASE}-redis-events.${NAMESPACE}.svc.cluster.local:6379"
  event_bus_backend="redis-streams"
  redis_cache_url="redis://${RELEASE}-redis-cache.${NAMESPACE}.svc.cluster.local:6379/0"
  log "Using dedicated Redis events (${RELEASE}-redis-events) for Redis Streams event bus"
  log "Using dedicated Redis cache (${RELEASE}-redis-cache) for Redis HTTP cache"
fi

tmp_dir=""
cleanup() {
  if [[ -n "${tmp_dir}" && -d "${tmp_dir}" ]]; then
    rm -rf "${tmp_dir}" || true
  fi
}
trap cleanup EXIT

CHART_SOURCE=""
if [[ "${USE_OCI}" == "true" ]]; then
  if [[ -n "${CHART_DIR}" ]]; then
    log "Warning: --chart-dir provided but --use-oci is true; using local chart directory"
    USE_OCI="false"
  fi
fi

if [[ "${USE_OCI}" == "true" ]]; then
  CHART_SOURCE="oci://ghcr.io/mfittko/charts/llm-proxy"
  log "Using OCI Helm chart from: ${CHART_SOURCE}"
  log "Chart version: ${CHART_VERSION}"
else
  if [[ -z "${CHART_DIR}" ]]; then
    need_cmd git
    tmp_dir="$(mktemp -d)"
    log "Cloning llm-proxy chart from ${GIT_URL} (${GIT_REF})"
    git clone --depth 1 --branch "${GIT_REF}" "${GIT_URL}" "${tmp_dir}/llm-proxy" > /dev/null
    CHART_DIR="${tmp_dir}/llm-proxy/deploy/helm/llm-proxy"
  fi

  [[ -d "${CHART_DIR}" ]] || die "Chart directory not found: ${CHART_DIR}"
  [[ -f "${CHART_DIR}/Chart.yaml" ]] || die "Chart.yaml not found in: ${CHART_DIR}"

  # Local charts may declare optional dependencies (e.g., Bitnami postgresql).
  # Ensure dependencies are present so `helm upgrade --install` does not fail.
  if grep -q '^dependencies:' "${CHART_DIR}/Chart.yaml"; then
    log "Building Helm chart dependencies"
    helm dependency build "${CHART_DIR}" > /dev/null
  fi

  CHART_SOURCE="${CHART_DIR}"
  log "Using local Helm chart from: ${CHART_SOURCE}"
fi
log "Image tag: ${IMAGE_TAG}"

LLM_PROXY_MANAGEMENT_TOKEN="${MANAGEMENT_TOKEN}" \
  LLM_PROXY_ENCRYPTION_KEY="${ENCRYPTION_KEY}" \
  LLM_PROXY_DATABASE_URL="${DATABASE_URL}" \
  "${NETCUP_KUBE_BIN}" recipe-internal llm-proxy-secret \
  --namespace "${NAMESPACE}" --secret-name "${SECRET_NAME}" --database-url-key "${database_key}" \
  --create-secret="${CREATE_SECRET}" --dry-run="${DRY_RUN}"

if [[ "${CREATE_SECRET}" == "true" ]]; then
  # Secret environment variables are read at pod start; Helm waits for this rollout.
  POD_RESTART_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
fi

HELM_ARGS=(
  upgrade --install "${RELEASE}" "${CHART_SOURCE}"
  --namespace "${NAMESPACE}"
  --values "${SCRIPT_DIR}/values.yaml"
  --wait
  --timeout 5m
  --set "image.pullPolicy=Always"
  --set "podSecurityContext.runAsUser=100"
  --set "podSecurityContext.runAsGroup=101"
  --set secrets.create=false
  --set "secrets.managementToken.existingSecret.name=${SECRET_NAME}"
  --set "secrets.managementToken.existingSecret.key=MANAGEMENT_TOKEN"
  --set "secrets.encryptionKey.required=true"
  --set "secrets.encryptionKey.existingSecret.name=${SECRET_NAME}"
  --set "secrets.encryptionKey.existingSecret.key=ENCRYPTION_KEY"
  --set-string "env.REQUIRE_ENCRYPTION_KEY=true"
  --set-string "env.LLM_PROXY_EVENT_BUS=${event_bus_backend}"
  --set "admin.enabled=true"
)

if [[ -n "${POD_RESTART_AT:-}" ]]; then
  HELM_ARGS+=(
    # After a `kubectl rollout restart`, kubectl owns its key kubectl.kubernetes.io/restartedAt, and Helm fails with a conflict.
    --set-string "podAnnotations.netcup-kube/restartedAt=${POD_RESTART_AT}"
  )
fi

if [[ "${ENABLE_DISPATCHER}" == "true" ]]; then
  HELM_ARGS+=(
    --set "dispatcher.enabled=true"
    --set-string "dispatcher.service=file"
    --set "dispatcher.persistence.enabled=true"
  )
fi

if [[ "${USE_OCI}" == "true" ]]; then
  HELM_ARGS+=(--version "${CHART_VERSION}")
fi

if [[ "${DB_DRIVER}" != "sqlite" ]]; then
  HELM_ARGS+=(
    --set "secrets.databaseUrl.existingSecret.name=${SECRET_NAME}"
    --set "secrets.databaseUrl.existingSecret.key=${database_key}"
    --set-string "env.DB_DRIVER=${DB_DRIVER}"
  )
fi

if [[ -n "${redis_events_addr}" ]]; then
  HELM_ARGS+=(
    --set-string "redis.external.addr=${redis_events_addr}"
    --set "redis.external.db=0"
  )
fi

if [[ -n "${redis_cache_url}" ]]; then
  HELM_ARGS+=(
    --set-string "env.HTTP_CACHE_BACKEND=redis"
    --set-string "env.REDIS_CACHE_URL=${redis_cache_url}"
  )
fi

# Enable Prometheus metrics if requested
if [[ "${ENABLE_METRICS}" == "true" ]]; then
  HELM_ARGS+=(
    --set-string "env.ENABLE_METRICS=true"
    --set "metrics.enabled=true"
  )

  # Check if Prometheus Operator is available (kube-prometheus-stack)
  if k get crd servicemonitors.monitoring.coreos.com > /dev/null 2>&1; then
    log "Prometheus Operator detected; enabling the ServiceMonitor and the alert rules"
    HELM_ARGS+=(
      --set "metrics.serviceMonitor.enabled=true"
      --set-string "metrics.serviceMonitor.labels.release=kube-prometheus-stack"
      --set "metrics.prometheusRule.enabled=true"
      --set-string "metrics.prometheusRule.labels.release=kube-prometheus-stack"
    )
  else
    log "Prometheus Operator not detected; using service annotations for scraping"
  fi
fi

if [[ "${ENABLE_REDIS_DASHBOARD}" == "true" ]]; then
  HELM_ARGS+=(
    --set "metrics.redisDashboard.enabled=true"
  )
fi

if [[ -n "${IMAGE_REPO}" ]]; then
  HELM_ARGS+=(--set "image.repository=${IMAGE_REPO}")
fi

HELM_ARGS+=(--set "image.tag=${IMAGE_TAG}")

if [[ -n "${CPU_REQUEST}" ]]; then
  HELM_ARGS+=(--set-string "resources.requests.cpu=${CPU_REQUEST}")
fi

if [[ -n "${CPU_LIMIT}" ]]; then
  HELM_ARGS+=(--set-string "resources.limits.cpu=${CPU_LIMIT}")
fi

if [[ -n "${MEMORY_REQUEST}" ]]; then
  HELM_ARGS+=(--set-string "resources.requests.memory=${MEMORY_REQUEST}")
fi

if [[ -n "${MEMORY_LIMIT}" ]]; then
  HELM_ARGS+=(--set-string "resources.limits.memory=${MEMORY_LIMIT}")
fi

# add_ingress_hosts <chart key> <comma-separated names> <path>...
add_ingress_hosts() {
  [[ -n "$2" ]] || return 0
  local key="$1" i j names paths
  IFS=, read -ra names <<< "$2"
  paths=("${@:3}")
  HELM_ARGS+=(--set "${key}.enabled=true")
  for i in "${!names[@]}"; do
    HELM_ARGS+=(--set-string "${key}.hosts[${i}].host=${names[i]}")
    for j in "${!paths[@]}"; do
      HELM_ARGS+=(
        --set-string "${key}.hosts[${i}].paths[${j}].path=${paths[j]}"
        --set-string "${key}.hosts[${i}].paths[${j}].pathType=Prefix"
      )
    done
  done
}
# gway serves /metrics without a login and /manage on the same port, so its public names get no other path.
add_ingress_hosts ingress "${HOSTNAME_MAIN}" /v1 /health
add_ingress_hosts admin.ingress "${HOSTNAME_ADMIN}" /

if [[ -n "${API_CONFIG}" ]]; then
  log "Writing the provider file to the ConfigMap ${RELEASE}-api-config"
  # Stdin, because kubectl splits a path with a comma or an equals sign.
  manifest="$(k create configmap "${RELEASE}-api-config" -n "${NAMESPACE}" --from-file=api_providers.yaml=/dev/stdin --dry-run=client -o yaml < "${API_CONFIG}")"
  # gway reads the file only at its start, so a changed file must change the pods.
  # The checksum of the manifest matches the written ConfigMap, also when the file changes during the run.
  api_config_sum="$(cksum <<< "${manifest}")"
  # A failed client-side apply can print the patch with the content of the file.
  run k apply --server-side --force-conflicts -f - <<< "${manifest}"
  HELM_ARGS+=(
    # Helm replaces lists, so these are all default volumes of the chart. Only "config" differs.
    --set-json "volumes=[{\"name\":\"tmp\",\"emptyDir\":{}},{\"name\":\"data\",\"emptyDir\":{}},{\"name\":\"logs\",\"emptyDir\":{}},{\"name\":\"config\",\"configMap\":{\"name\":\"${RELEASE}-api-config\"}},{\"name\":\"certs\",\"emptyDir\":{}}]"
    --set-string "podAnnotations.netcup-kube/api-config=${api_config_sum}"
  )
fi

log "Installing/Upgrading gway via Helm"
run helm "${HELM_ARGS[@]}"

if [[ "${RESTART_AFTER_INSTALL}" == "true" ]]; then
  log "Restarting gway workloads (rollout restart)"
  # Restart all Deployments/StatefulSets created by this Helm release.
  # Using labels avoids hard-coding chart-specific resource names.
  while IFS= read -r res; do
    [[ -n "${res}" ]] || continue
    run k rollout restart -n "${NAMESPACE}" "${res}"
  done < <(k get deployment -n "${NAMESPACE}" -l "app.kubernetes.io/instance=${RELEASE}" -o name 2> /dev/null || true)

  while IFS= read -r res; do
    [[ -n "${res}" ]] || continue
    run k rollout restart -n "${NAMESPACE}" "${res}"
  done < <(k get statefulset -n "${NAMESPACE}" -l "app.kubernetes.io/instance=${RELEASE}" -o name 2> /dev/null || true)
fi

echo
log "gway installed successfully."
recipe_maybe_add_edge_http_domain "${HOSTNAME_MAIN}${HOSTNAME_MAIN:+${HOSTNAME_ADMIN:+,}}${HOSTNAME_ADMIN}"
echo
echo "Inspect resources:"
echo "  ${kubectl} get all -n ${NAMESPACE} -l app.kubernetes.io/instance=${RELEASE}"
echo
echo "Port-forward (default service name depends on chart fullname):"
echo "  ${kubectl} get svc -n ${NAMESPACE} | grep -i llm-proxy"
echo "  ${kubectl} port-forward -n ${NAMESPACE} svc/${RELEASE} 8080:8080  # or svc/${RELEASE}-llm-proxy"

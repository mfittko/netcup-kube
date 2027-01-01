#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="$(cd "${SCRIPT_DIR}/../.." && pwd)"
# shellcheck disable=SC1091
source "${SCRIPTS_DIR}/lib/common.sh"
# shellcheck disable=SC1091
source "${SCRIPTS_DIR}/recipes/lib.sh"

usage() {
  cat << EOF
Install one PostgreSQL server with the official image and a metrics exporter.

Usage:
  netcup-kube install postgres [--namespace platform] [--storage <size>] [--uninstall]

Options:
  --namespace <name>   Namespace to install into (default: ${NAMESPACE_PLATFORM}).
  --storage <size>     Size of the volume, only for the first installation (default: ${DEFAULT_STORAGE_POSTGRES}).
  --uninstall          Remove the server. The claim data-postgres-0 and the Secret postgres stay.
  -h, --help           Show this help.

Environment:
  KUBECONFIG           Kubeconfig to use. If not set, defaults to /etc/rancher/k3s/k3s.yaml (on the node).

Notes:
  - The server has the database app and its owner, the user app. All objects have the name postgres.
  - The Secret postgres holds the generated passwords: password (user app) and postgres-password (administrator).
    A rerun keeps them. Each run ends with a test login as the user app.
  - Every pod can reach the database port. Only the namespace ${NAMESPACE_MONITORING} can reach the metrics port 9187.
  - Guide: scripts/recipes/postgres/README.md
EOF
}

NAMESPACE="${NAMESPACE_PLATFORM}"
STORAGE="${DEFAULT_STORAGE_POSTGRES}"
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
    --storage)
      shift
      STORAGE="${1:-}"
      ;;
    --storage=*)
      STORAGE="${1#*=}"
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

require_form --namespace "${NAMESPACE}" "^${DNS_LABEL_RE}\$" "a lowercase DNS label, for example platform"
require_form --storage "${STORAGE}" '^[1-9][0-9]*(Mi|Gi|Ti)$' "a whole number with Mi, Gi or Ti, for example 20Gi"
kubectl="$(recipe_kubectl_command)"

if [[ "${UNINSTALL}" == "true" ]]; then
  recipe_confirm_or_die "Uninstall PostgreSQL from namespace ${NAMESPACE}"
fi

# All reads and refusals come before the first write.
# Without the Prometheus Operator, the cluster does not know the kind ServiceMonitor, and kubectl fails for it.
monitor_crd="$(read_object get crd servicemonitors.monitoring.coreos.com -o name)"

if [[ "${UNINSTALL}" == "true" ]]; then
  log "Uninstalling PostgreSQL from namespace: ${NAMESPACE}"
  [[ -z "${monitor_crd}" ]] || recipe_kdelete servicemonitor postgres -n "${NAMESPACE}"
  recipe_kdelete statefulset,service,configmap,networkpolicy postgres -n "${NAMESPACE}"
  log "PostgreSQL is removed. The claim data-postgres-0 and the Secret postgres stay, and a new installation uses them again."
  exit 0
fi

install_command="netcup-kube install postgres --namespace ${NAMESPACE}"
[[ -z "${NETCUP_KUBE_CONFIG_SOURCE:-}" ]] ||
  printf -v install_command '%s --env-file %q' "${install_command}" "${NETCUP_KUBE_CONFIG_SOURCE}"

secret="$(read_object -n "${NAMESPACE}" get secret postgres \
  -o 'jsonpath={.metadata.name} {.data.password} {.data.postgres-password}')"
if [[ -n "${secret}" ]]; then
  # With one empty value, admin_password stays empty, whichever key it is.
  read -r _ app_password admin_password <<< "${secret}"
  [[ -n "${admin_password}" ]] ||
    die "The Secret postgres in the namespace ${NAMESPACE} needs a value in each of its keys password and postgres-password. Nothing was changed. Restore the original values of both keys, then rerun the install."
  app_password="$(base64 -d <<< "${app_password}")"
else
  claim="$(read_object -n "${NAMESPACE}" get pvc data-postgres-0 -o name)"
  # The server sets the passwords only at the first start, so new ones would not fit the data.
  [[ -z "${claim}" ]] ||
    die "The claim data-postgres-0 exists without the Secret postgres in the namespace ${NAMESPACE}. Nothing was changed. Restore the Secret with its keys password and postgres-password. If you do not need the data, run these steps with the same target, then rerun the install. They delete all data of the server:
  1. ${install_command} --uninstall
  2. ${kubectl} -n ${NAMESPACE} delete pvc data-postgres-0"
  if ! app_password="$(openssl rand -hex 32)" || ! admin_password="$(openssl rand -hex 32)"; then
    die "Could not generate the passwords. Nothing was changed. Install openssl, then rerun the install."
  fi
fi

log "Installing PostgreSQL into namespace: ${NAMESPACE}"
recipe_ensure_namespace "${NAMESPACE}"
[[ -n "${secret}" ]] || write_secret create postgres password "${app_password}" postgres-password "${admin_password}"

manifests="$(
  sed \
    -e "s|__NAMESPACE__|${NAMESPACE}|" \
    -e "s|__NAMESPACE_MONITORING__|${NAMESPACE_MONITORING}|" \
    -e "s|__STORAGE__|${STORAGE}|" \
    -e "s|__IMAGE_POSTGRES__|${IMAGE_POSTGRES}|" \
    -e "s|__IMAGE_POSTGRES_EXPORTER__|${IMAGE_POSTGRES_EXPORTER}|" \
    "${SCRIPT_DIR}/postgres.yaml"
)"
[[ -n "${monitor_crd}" ]] || manifests="${manifests%%$'\n---\n# install.sh removes everything'*}"
k apply -f - <<< "${manifests}"

k -n "${NAMESPACE}" rollout status statefulset/postgres --timeout=300s ||
  die "PostgreSQL is not ready. Check the pod first:
  ${kubectl} -n ${NAMESPACE} describe pod postgres-0
  ${kubectl} -n ${NAMESPACE} logs postgres-0 -c postgres
If the server has worked before, keep the claim. After you fix the cause, delete the pod, because Kubernetes does not replace a pod that never became ready:
  ${kubectl} -n ${NAMESPACE} delete pod postgres-0
If this is the first installation, for example after an interrupted first start, run these steps with the same target. The second one deletes all data of the server:
  1. ${install_command} --uninstall
  2. ${kubectl} -n ${NAMESPACE} delete pvc data-postgres-0
  3. ${install_command} --storage ${STORAGE}"

# The readiness probe needs no password, because the image trusts 127.0.0.1. The address of the pod needs one.
# shellcheck disable=SC2016 # The shell in the container expands it.
printf '%s' "${app_password}" | k -n "${NAMESPACE}" exec -i postgres-0 -c postgres -- \
  sh -c 'PGPASSWORD="$(cat)" psql -w -h "$(hostname)" -U app -d app -c "select 1"' > /dev/null ||
  die "The login as the user app with the password in the Secret postgres failed. The server runs, and the output above names the cause. Keep the claim data-postgres-0. If the password does not fit the data, restore the original Secret, then rerun the install."

log "PostgreSQL is ready."
echo
echo "Connection details:"
echo "  Host:     postgres.${NAMESPACE}.svc.cluster.local"
echo "  Port:     5432"
echo "  Database: app"
echo "  User:     app"
echo
echo "To read the passwords:"
echo "  App user:   ${kubectl} get secret --namespace ${NAMESPACE} postgres -o jsonpath='{.data.password}' | base64 -d"
echo "  Admin user: ${kubectl} get secret --namespace ${NAMESPACE} postgres -o jsonpath='{.data.postgres-password}' | base64 -d"
echo
echo "To connect from your computer without a password:"
echo "  ${kubectl} port-forward -n ${NAMESPACE} svc/postgres 5432:5432"
echo "  psql -h 127.0.0.1 -U app -d app"

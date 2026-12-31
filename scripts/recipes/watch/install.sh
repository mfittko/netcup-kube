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
Install cluster-watch, which counts for Prometheus which workload talks to which target.

Usage:
  netcup-kube install watch [--namespace <name>]
  netcup-kube install watch --uninstall [--namespace <name>]

Options:
  --namespace <name>         Namespace to install into (default: cluster-watch). A cluster holds one copy.
  --uninstall                Remove cluster-watch and its key in the ConfigMap coredns-custom. The namespace stays.
  -h, --help                 Show this help.

Environment:
  KUBECONFIG                 Kubeconfig to use (default: /etc/rancher/k3s/k3s.yaml, on the node).
  CONFIRM=true               Confirms --uninstall without a TTY.

See scripts/recipes/watch/README.md for the metrics, the limits and the rights.
EOF
}

NAMESPACE="${NAMESPACE_WATCH}"
UNINSTALL="false"

while [[ $# -gt 0 ]]; do
  # Splits --option=value into two arguments.
  if [[ "$1" == --*=* ]]; then
    set -- "${1%%=*}" "${1#*=}" "${@:2}"
  fi
  case "$1" in
    --namespace)
      shift
      NAMESPACE="${1:-}"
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

require_form --namespace "${NAMESPACE}" '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$' "a lowercase DNS label, for example cluster-watch"
kubectl="$(recipe_kubectl_command)"

# patch_query_log <JSON value>: changes only the key of this recipe. K3s adds each *.override key to the CoreDNS server.
patch_query_log() {
  run k -n kube-system patch configmap coredns-custom --type merge -p "{\"data\":{\"cluster-watch.override\":$1}}"
}

if [[ "${UNINSTALL}" == "true" ]]; then
  recipe_confirm_or_die "Uninstall cluster-watch from namespace ${NAMESPACE} (the namespace stays)"
fi

# All reads come before the first write. Without Prometheus, the cluster does not know the kind PodMonitor.
monitor_crd="$(read_object get crd podmonitors.monitoring.coreos.com -o name)"
coredns="$(read_object -n kube-system get configmap coredns-custom -o name)"

if [[ "${UNINSTALL}" == "true" ]]; then
  [[ -z "${coredns}" ]] || patch_query_log null
  [[ -z "${monitor_crd}" ]] || run recipe_kdelete podmonitor/cluster-watch -n "${NAMESPACE}"
  run recipe_kdelete daemonset/cluster-watch-collector daemonset/cluster-watch-byte-counters \
    serviceaccount/cluster-watch -n "${NAMESPACE}"
  run recipe_kdelete rolebinding/cluster-watch role/cluster-watch -n kube-system
  run recipe_kdelete clusterrolebinding/cluster-watch clusterrole/cluster-watch
  exit_if_dry_run
  log "cluster-watch is uninstalled. The byte counters of the kernel stay on until a node restarts."
  echo "Delete the namespace too, if nothing else uses it:"
  echo "  ${kubectl} delete namespace ${NAMESPACE}"
  exit 0
fi

log "Installing cluster-watch into namespace: ${NAMESPACE}"
recipe_ensure_namespace "${NAMESPACE}"
manifests="$(
  sed \
    -e "s|__NAMESPACE__|${NAMESPACE}|" \
    -e "s|__IMAGE_CLUSTER_WATCH__|${IMAGE_CLUSTER_WATCH}|" \
    "${SCRIPT_DIR}/manifests.yaml"
)"
if [[ -z "${monitor_crd}" ]]; then
  log "The cluster does not know the kind PodMonitor, so Prometheus does not read the metrics. Install kube-prometheus-stack, then rerun this recipe."
  manifests="${manifests%%$'\n---\n# install.sh removes everything'*}"
fi
run k apply -f - <<< "${manifests}"
[[ -n "${coredns}" ]] || run k -n kube-system create configmap coredns-custom
patch_query_log '"log"'

log "Waiting for cluster-watch to be ready"
for name in byte-counters collector; do
  run k -n "${NAMESPACE}" rollout status "daemonset/cluster-watch-${name}" --timeout=300s ||
    die "cluster-watch-${name} is not ready. Check the pods, then rerun the install:
  ${kubectl} -n ${NAMESPACE} describe pod -l app=cluster-watch-${name}
  ${kubectl} -n ${NAMESPACE} logs -l app=cluster-watch-${name}"
done

exit_if_dry_run
log "cluster-watch is ready. CoreDNS starts the query log within a few minutes."

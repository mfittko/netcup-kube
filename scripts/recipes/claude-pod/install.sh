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
Install one pod with Claude Code Remote Control servers for one Claude login.

Usage:
  netcup-kube install claude-pod [--namespace <name>] [--node <name>] [--storage <size>]
  netcup-kube install claude-pod [--namespace <name>] --uninstall

Options:
  --namespace <name>   Namespace to install into (default: claude-pod). Use one namespace for each Claude login.
  --storage <size>     Size of a new PVC (default: 20Gi). An existing PVC keeps its size.
  --node <name>        Node for the pod (default: the scheduler chooses). The volume ties the pod to this node.
  --uninstall          Remove the workload. The PVC and the namespace stay.
  -h, --help           Show this help.

The options have no environment alternative, because one variable would steer two installs.

Environment:
  KUBECONFIG           Kubeconfig to use (default: /etc/rancher/k3s/k3s.yaml, on the node).
  CONFIRM=true         Confirms --uninstall without a TTY.

See scripts/recipes/claude-pod/README.md for the sign-in, repositories, update and limits.
EOF
}

NAMESPACE="${NAMESPACE_CLAUDE_POD}"
STORAGE="${DEFAULT_STORAGE_CLAUDE_POD}"
NODE=""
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
    --storage)
      shift
      STORAGE="${1:-}"
      ;;
    --node)
      shift
      NODE="${1:-}"
      # Only an absent option means "no node", an empty value is an error.
      require_form --node "${NODE}" '^[a-z0-9]([a-z0-9.-]{0,61}[a-z0-9])?$' "a lowercase node name, for example node-1"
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

require_form --namespace "${NAMESPACE}" '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$' "a lowercase DNS label, for example claude-pod"
require_form --storage "${STORAGE}" '^[1-9][0-9]*(Mi|Gi|Ti)$' "a whole number with Mi, Gi or Ti, for example 20Gi"
kubectl="$(recipe_kubectl_command)"

if [[ "${UNINSTALL}" == "true" ]]; then
  recipe_confirm_or_die "Uninstall claude-pod from namespace ${NAMESPACE} (the PVC and the namespace stay)"
  # Foreground deletion waits for the pod, so that the pod never runs without its NetworkPolicy.
  run recipe_kdelete --cascade=foreground deployment/claude-pod -n "${NAMESPACE}"
  run recipe_kdelete networkpolicy/claude-pod -n "${NAMESPACE}"
  exit_if_dry_run
  log "claude-pod is uninstalled. The PVC and the namespace stay, and a new install uses them again."
  echo "The next commands use the current context of your shell, so select the cluster of this install first."
  echo "Delete the logins, the checkouts and all other files of the pod (this cannot be undone):"
  echo "  kubectl -n ${NAMESPACE} delete pvc/claude-pod"
  echo "Delete the namespace too, if nothing else uses it:"
  echo "  kubectl delete namespace ${NAMESPACE}"
  exit 0
fi

# All reads and refusals come before the first write.
# The scheduler records the node in this annotation when it creates a node-bound volume.
pvc="$(read_object -n "${NAMESPACE}" get pvc claude-pod \
  -o 'jsonpath={.spec.resources.requests.storage} {.metadata.annotations.volume\.kubernetes\.io/selected-node}')"
read -r pvc_storage pvc_node <<< "${pvc}"
recipe_read_blocked_addresses "the policy could not block the API server"

node_edit='/__NODE__/d'
if [[ -n "${NODE}" ]]; then
  node="$(read_object get node "${NODE}" -o name)"
  [[ -n "${node}" ]] || die "Node ${NODE} does not exist. List the nodes with: ${kubectl} get nodes"
  [[ -z "${pvc_node}" || "${pvc_node}" == "${NODE}" ]] ||
    die "The PVC claude-pod is on node ${pvc_node}. Moving the pod to ${NODE} requires a data migration. Use --node ${pvc_node}."
  node_edit="s|__NODE__|${NODE}|"
fi

if [[ -n "${pvc_storage}" && "${pvc_storage}" != "${STORAGE}" ]]; then
  log "The existing PVC claude-pod keeps its size of ${pvc_storage}."
  STORAGE="${pvc_storage}"
fi

log "Installing claude-pod into namespace: ${NAMESPACE}"
recipe_ensure_namespace "${NAMESPACE}"
# shellcheck disable=SC2154 # recipe_read_blocked_addresses sets blocked_cidrs.
manifests="$(
  sed \
    -e "s|__NAMESPACE__|${NAMESPACE}|" \
    -e "s|__STORAGE__|${STORAGE}|" \
    -e "s|__IMAGE__|${IMAGE_CLAUDE_POD}|" \
    -e "s|__BLOCKED_CIDRS__|${blocked_cidrs}|" \
    -e "${node_edit}" \
    "${SCRIPT_DIR}/manifests.yaml"
)"
# The policy is the first document. It has its own call, because kubectl apply continues after an object fails.
run k apply -f - <<< "${manifests%%$'\n---\n'*}"
run k apply -f - <<< "${manifests#*$'\n---\n'}"

log "Waiting for the installation of Claude Code in the pod"
run k -n "${NAMESPACE}" rollout status deployment/claude-pod --timeout=600s ||
  die "claude-pod is not ready. The first start downloads Claude Code from the npm registry. Check the pod, then rerun the install:
  ${kubectl} -n ${NAMESPACE} describe pod -l app=claude-pod
  ${kubectl} -n ${NAMESPACE} logs deployment/claude-pod"

exit_if_dry_run
log "Claude Code is installed. The sign-in comes next, once for each volume."
cat << EOF

Open a terminal in the pod:
  ${kubectl} -n ${NAMESPACE} exec -it deployment/claude-pod -- bash
Then follow the steps in scripts/recipes/claude-pod/README.md: sign in and add a repository.
EOF

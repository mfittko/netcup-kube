#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="$(cd "${SCRIPT_DIR}/../.." && pwd)"
# shellcheck disable=SC1091
source "${SCRIPTS_DIR}/lib/common.sh"
# shellcheck disable=SC1091
source "${SCRIPTS_DIR}/recipes/lib.sh"

usage() {
  cat << 'EOF'
Install a Stalwart server for mail, calendars and contacts.

Usage:
  netcup-kube install stalwart --node <name> --host <fqdn> [--storage <size>] [--namespace <name>]
  netcup-kube install stalwart --uninstall

Options:
  --node <name>              Node for the pod (required). It needs its own public IPv4 address and the Caddy edge
                             proxy. The ports 25, 465 and 993 open on this node. The volume ties the pod to it.
  --host <fqdn>              Host name for mail and HTTPS (required). The install adds it to the edge proxy, which
                             overwrites the Caddyfile and restarts Caddy.
  --storage <size>           Size of a new PVC (default: 20Gi). An existing PVC keeps its size.
  --namespace <name>         Namespace to install into (default: stalwart).
  --uninstall                Remove the workload. The PVC, the Secret and the namespace stay.
  -h, --help                 Show this help.

Environment:
  KUBECONFIG                 Kubeconfig to use (default: /etc/rancher/k3s/k3s.yaml, on the node).
  STALWART_NODE, STALWART_HOST, STORAGE
                             Alternatives to --node, --host and --storage. The flags take precedence.
  CONFIRM=true               Confirms --uninstall without a TTY.

See scripts/recipes/stalwart/README.md for the prerequisites, first sign-in, mail setup, limits, backup and upgrade.
EOF
}

NAMESPACE="${NAMESPACE_STALWART}"
STORAGE="${STORAGE:-${DEFAULT_STORAGE_STALWART}}"
NODE="${STALWART_NODE:-}"
HOST="${STALWART_HOST:-}"
UNINSTALL="false"

# require_form <option> <value> <anchored pattern> <accepted form>: the values go into YAML and sed.
require_form() {
  local LC_ALL=C
  [[ "$2" =~ $3 ]] || die "$1 must be $4."
}
exit_if_dry_run() {
  if [[ "${DRY_RUN:-false}" == "true" ]]; then
    log "Dry run: nothing was changed."
    exit 0
  fi
}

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
      ;;
    --host)
      shift
      HOST="${1:-}"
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

require_form --namespace "${NAMESPACE}" '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$' "a lowercase DNS label, for example stalwart"

if [[ "${UNINSTALL}" == "true" ]]; then
  recipe_confirm_or_die "Uninstall Stalwart from namespace ${NAMESPACE} (the PVC, the Secret and the namespace stay)"
  run recipe_kdelete --cascade=foreground statefulset/stalwart -n "${NAMESPACE}"
  run recipe_kdelete ingress/stalwart service/stalwart configmap/stalwart -n "${NAMESPACE}"
  exit_if_dry_run
  log "Stalwart is uninstalled. The PVC and the Secret stay, and a new install uses them again."
  echo "The edge proxy still lists the host name."
  echo "Delete all mail, calendars, contacts and settings (this cannot be undone):"
  echo "  kubectl -n ${NAMESPACE} delete pvc/stalwart secret/stalwart-recovery"
  echo "Delete the namespace too, if nothing else uses it:"
  echo "  kubectl delete namespace ${NAMESPACE}"
  exit 0
fi

require_form --storage "${STORAGE}" '^[1-9][0-9]*(Mi|Gi|Ti)$' "a whole number with Mi, Gi or Ti, for example 20Gi"
require_form --node "${NODE}" '^[a-z0-9]([a-z0-9.-]{0,61}[a-z0-9])?$' "a lowercase node name, for example node-1"
require_form --host "${HOST}" '^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?$' "a lowercase host name with a domain, for example mail.example.com"

# read_object <kubectl args...>: empty output means "not found". Any other failure stops the install.
read_object() {
  k "$@" --ignore-not-found ||
    die "Could not read the cluster state. Nothing was changed. Restore the cluster access and rerun the install."
}

# All reads and refusals come before the first write.
recovery_secret="$(read_object -n "${NAMESPACE}" get secret stalwart-recovery -o name)"
# The scheduler records the node in this annotation when it creates a node-bound volume.
pvc="$(read_object -n "${NAMESPACE}" get pvc stalwart \
  -o 'jsonpath={.spec.resources.requests.storage} {.metadata.annotations.volume\.kubernetes\.io/selected-node}')"
read -r pvc_storage pvc_node <<< "${pvc}"
node="$(read_object get node "${NODE}" -o name)"
[[ -n "${node}" ]] || die "Node ${NODE} does not exist. List the nodes with: kubectl get nodes"
[[ -z "${pvc_node}" || "${pvc_node}" == "${NODE}" ]] ||
  die "The PVC stalwart is on node ${pvc_node}. Moving the pod to ${NODE} requires a data migration. Use --node ${pvc_node}."

if [[ -n "${pvc_storage}" && "${pvc_storage}" != "${STORAGE}" ]]; then
  log "The existing PVC stalwart keeps its size of ${pvc_storage}."
  STORAGE="${pvc_storage}"
fi

# A claim without the Secret means that the operator removed the recovery administrator.
create_secret="false"
if [[ -z "${recovery_secret}" && -z "${pvc}" ]]; then
  need_cmd openssl
  password="$(openssl rand -hex 32)"
  create_secret="true"
fi

log "Installing Stalwart into namespace: ${NAMESPACE}"
recipe_ensure_namespace "${NAMESPACE}"
if [[ "${create_secret}" == "true" ]]; then
  # The value travels on stdin. "kubectl apply" would copy it into an annotation.
  run k create -f - << EOF
apiVersion: v1
kind: Secret
metadata:
  name: stalwart-recovery
  namespace: "${NAMESPACE}"
data:
  STALWART_RECOVERY_ADMIN: $(printf 'admin:%s' "${password}" | base64 | tr -d '\n')
EOF
fi

manifests="$(
  sed \
    -e "s|__NAMESPACE__|${NAMESPACE}|" \
    -e "s|__STORAGE__|${STORAGE}|" \
    -e "s|__NODE__|${NODE}|" \
    -e "s|__HOST__|${HOST}|" \
    -e "s|__IMAGE_STALWART__|${IMAGE_STALWART}|" \
    "${SCRIPT_DIR}/manifests.yaml"
)"
run k apply -f - <<< "${manifests}"

log "Waiting for Stalwart to be ready"
run k -n "${NAMESPACE}" rollout status statefulset/stalwart --timeout=600s ||
  die "Stalwart is not ready. Another process can use port 25, 465 or 993 on the node. Check the pod, then rerun the install:
  kubectl -n ${NAMESPACE} describe pod stalwart-0
  kubectl -n ${NAMESPACE} logs statefulset/stalwart
Kubernetes does not replace a pod that never became ready. After you fix the cause, delete it:
  kubectl -n ${NAMESPACE} delete pod stalwart-0"

exit_if_dry_run
log "Stalwart is ready."
if [[ -n "${recovery_secret}" || "${create_secret}" == "true" ]]; then
  cat << EOF

The recovery administrator is active and has full access. Next steps:
  1. Follow "First sign-in" in scripts/recipes/stalwart/README.md and create a permanent administrator.
  2. Then remove the recovery administrator:
     kubectl -n ${NAMESPACE} delete secret/stalwart-recovery
     kubectl -n ${NAMESPACE} rollout restart statefulset/stalwart

EOF
fi

# Last, because this step can fail while Stalwart runs. It ignores DRY_RUN.
recipe_maybe_add_edge_http_domain "${HOST}"

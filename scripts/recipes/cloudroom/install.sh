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
Install a self-hosted Cloudroom Core with Claude Code. Access to Core is through Tailscale only.

Usage:
  netcup-kube install cloudroom [--ts-authkey-file <path>] [--node <name>] [--storage <size>] [--namespace <name>]
  netcup-kube install cloudroom --uninstall

Options:
  --namespace <name>         Namespace to install into (default: cloudroom).
  --storage <size>           Size of a new PVC (default: 20Gi). An existing PVC keeps its size.
  --node <name>              Node for the pod (default: the scheduler chooses). The volume ties the pod to this node.
  --ts-authkey-file <path>   File with the Tailscale auth key. Required on the first install, or set TS_AUTHKEY.
                             On a rerun, the key replaces the stored key.
  --uninstall                Remove the workload. The PVC, the Secrets and the namespace stay.
  -h, --help                 Show this help.

Environment:
  KUBECONFIG                 Kubeconfig to use (default: /etc/rancher/k3s/k3s.yaml, on the node).
  TS_AUTHKEY                 Tailscale auth key, alternative to --ts-authkey-file.
  STORAGE, CLOUDROOM_NODE    Alternatives to --storage and --node. The flags take precedence.
  CLOUDROOM_REMOTE_CONTROL_DIR
                             Folder in the pod for a Claude Code Remote Control server (default: no server).
  CONFIRM=true               Confirms --uninstall without a TTY.

See scripts/recipes/cloudroom/README.md for the prerequisites, limits, backup and upgrade.
EOF
}

NAMESPACE="${NAMESPACE_CLOUDROOM}"
STORAGE="${STORAGE:-${DEFAULT_STORAGE_CLOUDROOM}}"
NODE="${CLOUDROOM_NODE:-}"
REMOTE_CONTROL_DIR="${CLOUDROOM_REMOTE_CONTROL_DIR:-}"
AUTHKEY="$(printf '%s' "${TS_AUTHKEY:-}" | tr -d '[:space:]')"
AUTHKEY_FILE=""
UNINSTALL="false"

# require_form <option> <value> <anchored pattern> <accepted form>: the values go into YAML and sed.
require_form() {
  [[ "$2" =~ $3 ]] || die "$1 must be $4."
}
require_node_form() {
  require_form --node "${NODE}" '^[a-z0-9]([a-z0-9.-]{0,61}[a-z0-9])?$' "a lowercase node name, for example node-1"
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
      # Only an absent option means "no node", an empty value is an error.
      require_node_form
      ;;
    --ts-authkey-file)
      shift
      AUTHKEY_FILE="${1:-}"
      # The message omits the value, because it can be the key itself.
      [[ -f "${AUTHKEY_FILE}" && -r "${AUTHKEY_FILE}" ]] ||
        die "--ts-authkey-file must name a readable file that contains the Tailscale auth key."
      AUTHKEY="$(tr -d '[:space:]' < "${AUTHKEY_FILE}")"
      [[ -n "${AUTHKEY}" ]] || die "Tailscale auth key file is empty: ${AUTHKEY_FILE}"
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

require_form --namespace "${NAMESPACE}" '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$' "a lowercase DNS label, for example cloudroom"
require_form --storage "${STORAGE}" '^[1-9][0-9]*(Mi|Gi|Ti)$' "a whole number with Mi, Gi or Ti, for example 20Gi"
[[ -z "${NODE}" ]] || require_node_form
[[ -z "${REMOTE_CONTROL_DIR}" ]] ||
  require_form CLOUDROOM_REMOTE_CONTROL_DIR "${REMOTE_CONTROL_DIR}" '^/[A-Za-z0-9._/-]*$' \
    "an absolute path that contains only letters, digits, ., _, - and /, for example /code/my-project"

if [[ "${UNINSTALL}" == "true" ]]; then
  recipe_confirm_or_die "Uninstall Cloudroom from namespace ${NAMESPACE} (the PVC, the Secrets and the namespace stay)"
  # Foreground deletion waits for the pod, so that the pod never runs without its NetworkPolicy.
  run recipe_kdelete --cascade=foreground deployment/cloudroom -n "${NAMESPACE}"
  run recipe_kdelete networkpolicy/cloudroom configmap/cloudroom-serve -n "${NAMESPACE}"
  exit_if_dry_run
  log "Cloudroom is uninstalled. The PVC and the Secrets stay, and a new install uses them again."
  echo "Delete the history, the sign-ins, the token and the auth key (this cannot be undone):"
  echo "  kubectl -n ${NAMESPACE} delete pvc/cloudroom secret/cloudroom-token secret/cloudroom-tailscale"
  echo "Delete the namespace too, if nothing else uses it:"
  echo "  kubectl delete namespace ${NAMESPACE}"
  exit 0
fi

# read_object <kubectl args...>: empty output means "not found". Any other failure stops the install.
read_object() {
  k "$@" --ignore-not-found ||
    die "Could not read the cluster state. Nothing was changed. Restore the cluster access and rerun the install."
}

# write_secret <create|replace> <name> <key> <value>: the value travels on stdin. "kubectl apply" would copy it into
# an annotation.
write_secret() {
  run k "$1" -f - << EOF
apiVersion: v1
kind: Secret
metadata:
  name: $2
  namespace: "${NAMESPACE}"
data:
  $3: $(printf '%s' "$4" | base64 | tr -d '\n')
EOF
}

# All reads and refusals come before the first write.
token_secret="$(read_object -n "${NAMESPACE}" get secret cloudroom-token -o name)"
authkey_secret="$(read_object -n "${NAMESPACE}" get secret cloudroom-tailscale -o name)"
# The scheduler records the node in this annotation when it creates a node-bound volume.
pvc="$(read_object -n "${NAMESPACE}" get pvc cloudroom \
  -o 'jsonpath={.spec.resources.requests.storage} {.metadata.annotations.volume\.kubernetes\.io/selected-node}')"
read -r pvc_storage pvc_node <<< "${pvc}"
node_addresses="$(read_object get nodes \
  -o 'jsonpath={range .items[*].status.addresses[*]}{.type}={.address}{"\n"}{end}')"
# Only IPv4: the policy allows no IPv6 egress, and the values go into YAML and sed.
node_cidrs="$(sed -nE 's/^(InternalIP|ExternalIP)=(([0-9]{1,3}\.){3}[0-9]{1,3})$/\2\/32/p' <<< "${node_addresses}" | LC_ALL=C sort -u)"
[[ -n "${node_cidrs}" ]] ||
  die "No node has an IPv4 address, so the NetworkPolicy cannot block the nodes. Nothing was changed. Check the InternalIP and ExternalIP addresses with: kubectl get nodes -o wide. Then rerun the install."

[[ -n "${authkey_secret}" || -n "${AUTHKEY}" ]] ||
  die "The first install needs a Tailscale auth key. Set TS_AUTHKEY or pass --ts-authkey-file <path>."

node_edit='/__NODE__/d'
if [[ -n "${NODE}" ]]; then
  node="$(read_object get node "${NODE}" -o name)"
  [[ -n "${node}" ]] || die "Node ${NODE} does not exist. List the nodes with: kubectl get nodes"
  [[ -z "${pvc_node}" || "${pvc_node}" == "${NODE}" ]] ||
    die "The PVC cloudroom is on node ${pvc_node}. Moving the pod to ${NODE} requires a data migration. Use --node ${pvc_node}."
  node_edit="s|__NODE__|${NODE}|"
fi

if [[ -n "${pvc_storage}" && "${pvc_storage}" != "${STORAGE}" ]]; then
  log "The existing PVC cloudroom keeps its size of ${pvc_storage}."
  STORAGE="${pvc_storage}"
fi

if [[ -z "${token_secret}" ]]; then
  need_cmd openssl
  token="$(openssl rand -hex 32)"
fi

log "Installing Cloudroom into namespace: ${NAMESPACE}"
recipe_ensure_namespace "${NAMESPACE}"
[[ -n "${token_secret}" ]] || write_secret create cloudroom-token CLOUDROOM_TOKEN "${token}"
if [[ -n "${AUTHKEY}" ]]; then
  if [[ -n "${authkey_secret}" ]]; then
    write_secret replace cloudroom-tailscale TS_AUTHKEY "${AUTHKEY}"
  else
    write_secret create cloudroom-tailscale TS_AUTHKEY "${AUTHKEY}"
  fi
fi

# The path comes last, because it can contain the text of another placeholder.
manifests="$(
  sed \
    -e "s|__NAMESPACE__|${NAMESPACE}|" \
    -e "s|__STORAGE__|${STORAGE}|" \
    -e "s|__IMAGE_CLOUDROOM__|${IMAGE_CLOUDROOM}|" \
    -e "s|__IMAGE_TAILSCALE__|${IMAGE_TAILSCALE}|" \
    -e "s|__NODE_CIDRS__|${node_cidrs//$'\n'/, }|" \
    -e "${node_edit}" \
    -e "s|__REMOTE_CONTROL_DIR__|${REMOTE_CONTROL_DIR}|" \
    "${SCRIPT_DIR}/manifests.yaml"
)"
run k apply -f - <<< "${manifests}"

log "Waiting for Cloudroom to be ready"
run k -n "${NAMESPACE}" rollout status deployment/cloudroom --timeout=600s ||
  die "Cloudroom is not ready. A large history can take longer to load, and the Tailscale login can fail, for example with an expired auth key. Check the pod, then rerun the install:
  kubectl -n ${NAMESPACE} describe pod -l app=cloudroom
  kubectl -n ${NAMESPACE} logs deployment/cloudroom --all-containers"

exit_if_dry_run
log "Cloudroom is ready."
cat << EOF

Next steps:
  1. Get the tailnet URL:
     kubectl -n ${NAMESPACE} exec deployment/cloudroom -c tailscale -- tailscale --socket=/tmp/tailscaled.sock serve status
     If it shows no URL, turn on MagicDNS and HTTPS certificates for the tailnet. Read the sidecar log:
     kubectl -n ${NAMESPACE} logs deployment/cloudroom -c tailscale
  2. Sign in to Claude Code:
     kubectl -n ${NAMESPACE} exec -it deployment/cloudroom -c cloudroom -- claude auth login
  3. Read the token:
     kubectl -n ${NAMESPACE} get secret cloudroom-token -o jsonpath='{.data.CLOUDROOM_TOKEN}' | base64 -d
  4. In the Cloudroom desktop app, open Settings, Cloudroom account, Connect your own Core.
     Enter the tailnet URL and the token.
EOF

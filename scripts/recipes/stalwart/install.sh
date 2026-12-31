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
Install a Stalwart server for mail, calendars and contacts.

Usage:
  netcup-kube install stalwart --node <name> --backup-node <name> --host <fqdn> [--storage <size>] [--namespace <name>]
  netcup-kube install stalwart --uninstall

Options:
  --node <name>              Node for the pod (required). It needs its own public IPv4 address and the Caddy edge
                             proxy. The ports 25, 465 and 993 open on this node. The volume ties the pod to it.
  --backup-node <name>       Another node, which stores copies of the backups (required). It never runs the mail
                             server. The volume with the copies ties the setting to it.
  --host <fqdn>              Host name for mail and HTTPS (required). The install does not change Caddy. It prints the
                             command that adds the host.
  --storage <size>           Size of a new PVC (default: 20Gi). An existing PVC keeps its size.
  --namespace <name>         Namespace to install into (default: stalwart).
  --uninstall                Remove the workload. The PVCs, the Secret and the namespace stay.
  -h, --help                 Show this help.

Environment:
  KUBECONFIG                 Kubeconfig to use (default: /etc/rancher/k3s/k3s.yaml, on the node).
  STALWART_NODE, STALWART_BACKUP_NODE, STALWART_HOST, STORAGE
                             Alternatives to --node, --backup-node, --host and --storage. The flags take precedence.
  CONFIRM=true               Confirms --uninstall without a TTY.

See scripts/recipes/stalwart/README.md for the prerequisites, first sign-in, mail setup, limits, backup and upgrade.
EOF
}

NAMESPACE="${NAMESPACE_STALWART}"
STORAGE="${STORAGE:-${DEFAULT_STORAGE_STALWART}}"
NODE="${STALWART_NODE:-}"
BACKUP_NODE="${STALWART_BACKUP_NODE:-}"
HOST="${STALWART_HOST:-}"
UNINSTALL="false"

# Replaces require_form of recipes/lib.sh: in some locales, [a-z] also matches uppercase letters.
require_form() {
  local LC_ALL=C
  [[ "$2" =~ $3 ]] || die "$1 must be $4."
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
    --backup-node)
      shift
      BACKUP_NODE="${1:-}"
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
if [[ "${UNINSTALL}" != "true" ]]; then
  require_form --storage "${STORAGE}" '^[1-9][0-9]*(Mi|Gi|Ti)$' "a whole number with Mi, Gi or Ti, for example 20Gi"
  require_form --node "${NODE}" '^[a-z0-9]([a-z0-9.-]{0,61}[a-z0-9])?$' "a lowercase node name, for example node-1"
  require_form --backup-node "${BACKUP_NODE}" '^[a-z0-9]([a-z0-9.-]{0,61}[a-z0-9])?$' "a lowercase node name, for example node-2"
  [[ "${BACKUP_NODE}" != "${NODE}" ]] || die "--backup-node must differ from --node. A copy on the mail node is lost with it."
  require_form --host "${HOST}" '^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?$' "a lowercase host name with a domain, for example mail.example.com"
fi
kubectl="$(recipe_kubectl_command)"

# Without Prometheus, the cluster does not know the kind PrometheusRule, and kubectl fails for it.
read_rule_crd() { read_object get crd prometheusrules.monitoring.coreos.com -o name; }

if [[ "${UNINSTALL}" == "true" ]]; then
  recipe_confirm_or_die "Uninstall Stalwart from namespace ${NAMESPACE} (the PVCs, the Secret and the namespace stay)"
  rule_crd="$(read_rule_crd)"
  run recipe_kdelete --cascade=foreground statefulset/stalwart -n "${NAMESPACE}"
  run recipe_kdelete ingress/stalwart service/stalwart configmap/stalwart -n "${NAMESPACE}"
  [[ -z "${rule_crd}" ]] || run recipe_kdelete prometheusrule/stalwart-backup -n "${NAMESPACE}"
  run recipe_kdelete cronjob/stalwart-backup-copy deployment/stalwart-backup service/stalwart-backup \
    networkpolicy/stalwart-backup configmap/stalwart-backup -n "${NAMESPACE}"
  exit_if_dry_run
  log "Stalwart is uninstalled. The PVCs and the Secret stay, and a new install uses them again."
  cat << EOF
This recipe does not change Caddy. If the Caddyfile lists the host name, remove it there.
Delete all mail, calendars, contacts, settings and the backups on the mail node (this cannot be undone):
  ${kubectl} -n ${NAMESPACE} delete pvc/stalwart pvc/stalwart-backup secret/stalwart-recovery
The copies on the backup node are then the only backups. To delete them too:
  1. Delete the claim and its volume. The files stay on the node:
     volume="\$(${kubectl} -n ${NAMESPACE} get pvc stalwart-backup-copy -o jsonpath='{.spec.volumeName}')"
     ${kubectl} -n ${NAMESPACE} delete pvc/stalwart-backup-copy
     ${kubectl} delete pv "\${volume}"
  2. Delete the files on the backup node. Check the list first:
     sudo sh -c 'ls -d /var/lib/rancher/k3s/storage/*_${NAMESPACE}_stalwart-backup-copy'
     sudo sh -c 'rm -r /var/lib/rancher/k3s/storage/*_${NAMESPACE}_stalwart-backup-copy'
Delete the namespace too, if nothing else uses it:
  ${kubectl} delete namespace ${NAMESPACE}
Delete the storage class, if no other namespace has copies:
  ${kubectl} delete storageclass stalwart-backup-copy
EOF
  exit 0
fi

# All reads and refusals come before the first write.
recovery_secret="$(read_object -n "${NAMESPACE}" get secret stalwart-recovery -o name)"
# read_claim <name>: prints the size and the node. The scheduler records the node in this annotation when it creates a
# node-bound volume.
read_claim() {
  read_object -n "${NAMESPACE}" get pvc "$1" \
    -o 'jsonpath={.spec.resources.requests.storage} {.metadata.annotations.volume\.kubernetes\.io/selected-node}'
}
pvc="$(read_claim stalwart)"
read -r pvc_storage pvc_node <<< "${pvc}"
backup_pvc="$(read_claim stalwart-backup)"
read -r _ backup_pvc_node <<< "${backup_pvc}"
copy_pvc="$(read_claim stalwart-backup-copy)"
read -r _ copy_pvc_node <<< "${copy_pvc}"
rule_crd="$(read_rule_crd)"
for name in "${NODE}" "${BACKUP_NODE}"; do
  node="$(read_object get node "${name}" -o name)"
  [[ -n "${node}" ]] || die "Node ${name} does not exist. List the nodes with: ${kubectl} get nodes"
done
[[ -z "${pvc_node}" || "${pvc_node}" == "${NODE}" ]] ||
  die "The PVC stalwart is on node ${pvc_node}. Moving the pod to ${NODE} requires a data migration. Use --node ${pvc_node}."
[[ -z "${backup_pvc_node}" || "${backup_pvc_node}" == "${NODE}" ]] ||
  die "The PVC stalwart-backup is on node ${backup_pvc_node}. Use --node ${backup_pvc_node}, or read \"Rebuild after the loss of the mail node\" in scripts/recipes/stalwart/README.md."
[[ -z "${copy_pvc_node}" || "${copy_pvc_node}" == "${BACKUP_NODE}" ]] ||
  die "The PVC stalwart-backup-copy is on node ${copy_pvc_node}. Use --backup-node ${copy_pvc_node}, or read \"Change the backup node\" in scripts/recipes/stalwart/README.md."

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
[[ "${create_secret}" == "false" ]] || write_secret create stalwart-recovery STALWART_RECOVERY_ADMIN "admin:${password}"

manifests="$(
  sed \
    -e "s|__NAMESPACE__|${NAMESPACE}|" \
    -e "s|__STORAGE__|${STORAGE}|" \
    -e "s|__NODE__|${NODE}|" \
    -e "s|__BACKUP_NODE__|${BACKUP_NODE}|" \
    -e "s|__HOST__|${HOST}|" \
    -e "s|__IMAGE_STALWART__|${IMAGE_STALWART}|" \
    -e "s|__IMAGE_RCLONE__|${IMAGE_RCLONE}|" \
    "${SCRIPT_DIR}/manifests.yaml" "${SCRIPT_DIR}/backup.yaml"
)"
[[ -n "${rule_crd}" ]] || manifests="${manifests%%$'\n---\n# install.sh removes everything'*}"
backup_scripts="$(k -n "${NAMESPACE}" create configmap stalwart-backup --from-file="${SCRIPTS_DIR}/recipes/backup-lib" --dry-run=client -o yaml)"
run k apply -f - <<< "${backup_scripts}"
run k apply -f - <<< "${manifests}"

log "Waiting for Stalwart to be ready"
run k -n "${NAMESPACE}" rollout status statefulset/stalwart --timeout=600s ||
  die "Stalwart is not ready. Another process can use port 25, 465 or 993 on the node. Check the pod, then rerun the install:
  ${kubectl} -n ${NAMESPACE} describe pod stalwart-0
  ${kubectl} -n ${NAMESPACE} logs statefulset/stalwart
Kubernetes does not replace a pod that never became ready. After you fix the cause, delete it:
  ${kubectl} -n ${NAMESPACE} delete pod stalwart-0"
run k -n "${NAMESPACE}" rollout status deployment/stalwart-backup --timeout=300s ||
  die "The mail server is ready, but the backup server is not. Check its pod, then rerun the install:
  ${kubectl} -n ${NAMESPACE} describe pod -l app=stalwart-backup"

exit_if_dry_run
log "Stalwart is ready."
if [[ -n "${recovery_secret}" || "${create_secret}" == "true" ]]; then
  cat << EOF

The recovery administrator is active and has full access. Next steps:
  1. Follow "First sign-in" in scripts/recipes/stalwart/README.md and create a permanent administrator.
  2. Then remove the recovery administrator:
     ${kubectl} -n ${NAMESPACE} delete secret/stalwart-recovery
     ${kubectl} -n ${NAMESPACE} rollout restart statefulset/stalwart

EOF
fi

# Prints the Caddy command. It ignores DRY_RUN, so it must stay after exit_if_dry_run.
recipe_maybe_add_edge_http_domain "${HOST}"

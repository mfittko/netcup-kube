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
Copy the K3s snapshots, the server token and the settings of K3s and Caddy to a second node, encrypted.

Usage:
  netcup-kube install cluster-backup --node <name> --backup-node <name> --recipient-cert <file>
  netcup-kube install cluster-backup --uninstall

Options:
  --node <name>              The K3s server node (required). It also needs the directory /etc/caddy.
  --backup-node <name>       Another node, which stores the copies (required).
  --recipient-cert <file>    PEM file with the certificate that encrypts the archives (required). The private key must
                             not be in this file. It stays outside the cluster, and no copy can be restored without it.
  --uninstall                Remove the jobs. The archives, the copies and the namespace stay.
  -h, --help                 Show this help.

Environment:
  KUBECONFIG                 Kubeconfig to use (default: /etc/rancher/k3s/k3s.yaml, on the node).
  CONFIRM=true               Confirms --uninstall without a TTY.

See scripts/recipes/cluster-backup/README.md for the key pair, the checks and the limits.
EOF
}

# manifests.yaml has the same name.
NAMESPACE="cluster-backup"
NODE=""
BACKUP_NODE=""
RECIPIENT_CERT=""
UNINSTALL="false"

while [[ $# -gt 0 ]]; do
  # Splits --option=value into two arguments.
  if [[ "$1" == --*=* ]]; then
    set -- "${1%%=*}" "${1#*=}" "${@:2}"
  fi
  case "$1" in
    --node)
      shift
      NODE="${1:-}"
      ;;
    --backup-node)
      shift
      BACKUP_NODE="${1:-}"
      ;;
    --recipient-cert)
      shift
      RECIPIENT_CERT="${1:-}"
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

# In some locales, [a-z] also matches uppercase letters.
export LC_ALL=C
if [[ "${UNINSTALL}" != "true" ]]; then
  require_form --node "${NODE}" '^[a-z0-9]([a-z0-9.-]{0,61}[a-z0-9])?$' "a lowercase node name, for example node-1"
  require_form --backup-node "${BACKUP_NODE}" '^[a-z0-9]([a-z0-9.-]{0,61}[a-z0-9])?$' "a lowercase node name, for example node-2"
  [[ "${BACKUP_NODE}" != "${NODE}" ]] || die "--backup-node must differ from --node. A copy on the server node is lost with it."

  need_cmd openssl
  [[ -f "${RECIPIENT_CERT}" && -r "${RECIPIENT_CERT}" ]] || die "--recipient-cert must name a readable file with a certificate."
  if grep -aq 'PRIVATE KEY' "${RECIPIENT_CERT}"; then
    die "The file ${RECIPIENT_CERT} contains a private key. It must stay outside the cluster. Pass a file that has only the certificate."
  fi
  # Only this output goes into the cluster. The format is fixed, because openssl also reads key stores.
  certificate="$(openssl x509 -inform PEM -in "${RECIPIENT_CERT}")" ||
    die "The file ${RECIPIENT_CERT} has no certificate in the PEM format."
  # openssl uses only the first certificate of a file, so the owner of another key could not open the archives.
  [[ "$(grep -ac '^-----BEGIN CERTIFICATE-----' "${RECIPIENT_CERT}")" == 1 ]] ||
    die "The file ${RECIPIENT_CERT} must have exactly one certificate."
  # The trial finds keys that cannot encrypt, for example Ed25519.
  { openssl verify -partial_chain -trusted "${RECIPIENT_CERT}" "${RECIPIENT_CERT}" &&
    openssl cms -encrypt -aes-256-gcm -outform DER "${RECIPIENT_CERT}" <<< test; } > /dev/null ||
    die "The certificate in ${RECIPIENT_CERT} cannot be used. It must be valid today and have an RSA key, and this computer needs OpenSSL 3 or newer."
fi
kubectl="$(recipe_kubectl_command)"

# Without Prometheus, the cluster does not know the kind PrometheusRule, and kubectl fails for it.
read_rule_crd() { read_object get crd prometheusrules.monitoring.coreos.com -o name; }

if [[ "${UNINSTALL}" == "true" ]]; then
  recipe_confirm_or_die "Uninstall the cluster backup from namespace ${NAMESPACE} (the archives, the copies and the namespace stay)"
  rule_crd="$(read_rule_crd)"
  [[ -z "${rule_crd}" ]] || run recipe_kdelete prometheusrule/cluster-backup -n "${NAMESPACE}"
  # The policies go last, so that a running job keeps them.
  run recipe_kdelete --cascade=foreground cronjob/cluster-backup-pack cronjob/cluster-backup-copy \
    deployment/cluster-backup -n "${NAMESPACE}"
  run recipe_kdelete service/cluster-backup configmap/cluster-backup networkpolicy/cluster-backup \
    networkpolicy/cluster-backup-pack -n "${NAMESPACE}"
  exit_if_dry_run
  log "The cluster backup is uninstalled. The archives and the copies stay, and a new install uses them again."
  cat << EOF
Delete the archives on the server node (this cannot be undone):
  ${kubectl} -n ${NAMESPACE} delete pvc/cluster-backup
The copies on the backup node are then the only backups. To delete them too:
  1. Delete the claim and its volume. The files stay on the node:
     volume="\$(${kubectl} -n ${NAMESPACE} get pvc cluster-backup-copy -o jsonpath='{.spec.volumeName}')"
     ${kubectl} -n ${NAMESPACE} delete pvc/cluster-backup-copy
     ${kubectl} delete pv "\${volume}"
  2. Delete the files on the backup node. Check the list first:
     sudo sh -c 'ls -d /var/lib/rancher/k3s/storage/*_${NAMESPACE}_cluster-backup-copy'
     sudo sh -c 'rm -r /var/lib/rancher/k3s/storage/*_${NAMESPACE}_cluster-backup-copy'
Then delete the namespace and the storage class:
  ${kubectl} delete namespace ${NAMESPACE}
  ${kubectl} delete storageclass cluster-backup-copy
EOF
  exit 0
fi

# All reads and refusals come before the first write.
# check_node <option> <node> <claim>: the node exists, and an existing claim is on it. The scheduler records the node in
# this annotation when it creates a node-bound volume.
check_node() {
  local node claim_node
  node="$(read_object get node "$2" -o name)"
  [[ -n "${node}" ]] || die "Node $2 does not exist. List the nodes with: ${kubectl} get nodes"
  claim_node="$(read_object -n "${NAMESPACE}" get pvc "$3" -o 'jsonpath={.metadata.annotations.volume\.kubernetes\.io/selected-node}')"
  [[ -z "${claim_node}" || "${claim_node}" == "$2" ]] ||
    die "The PVC $3 is on node ${claim_node}. Use $1 ${claim_node}. To use another node, run --uninstall and delete the claim with the commands that it prints."
}
check_node --node "${NODE}" cluster-backup
check_node --backup-node "${BACKUP_NODE}" cluster-backup-copy
rule_crd="$(read_rule_crd)"

log "Installing the cluster backup into namespace: ${NAMESPACE}"
recipe_ensure_namespace "${NAMESPACE}"
manifests="$(
  sed \
    -e "s|__NODE__|${NODE}|" \
    -e "s|__BACKUP_NODE__|${BACKUP_NODE}|" \
    -e "s|__IMAGE_BUILDPACK_DEPS__|${IMAGE_BUILDPACK_DEPS}|" \
    -e "s|__IMAGE_RCLONE__|${IMAGE_RCLONE}|" \
    "${SCRIPT_DIR}/manifests.yaml"
)"
[[ -n "${rule_crd}" ]] || manifests="${manifests%%$'\n---\n# install.sh removes everything'*}"
scripts="$(k -n "${NAMESPACE}" create configmap cluster-backup --from-file="${SCRIPTS_DIR}/recipes/backup-lib" \
  --from-file="${SCRIPT_DIR}/pack.sh" --from-literal=recipient.pem="${certificate}" --dry-run=client -o yaml)"
run k apply -f - <<< "${scripts}"
run k apply -f - <<< "${manifests}"

log "Waiting for the backup server to be ready"
run k -n "${NAMESPACE}" rollout status deployment/cluster-backup --timeout=300s ||
  die "The backup server is not ready. Check its pod, then rerun the install:
  ${kubectl} -n ${NAMESPACE} describe pod -l app=cluster-backup"

exit_if_dry_run
log "The cluster backup is installed. No archive exists before the first run of the jobs."
echo "Follow \"Check the first backup\" in scripts/recipes/cluster-backup/README.md."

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
Install or update a copy of Market Signals. Access is through Tailscale only.

Usage:
  netcup-kube install market-signals [--version <commit>] [--ts-authkey-file <path>] [--node <name>] [--namespace <name>]
  netcup-kube install market-signals --uninstall [--namespace <name>]

Options:
  --version <commit>         Full commit of the base files and the image (default: MARKET_SIGNALS_VERSION in recipes.conf).
                             Required when a database exists without a deployment, for example after --uninstall.
  --namespace <name>         Namespace to install into, and the machine name in the tailnet (default: market-signals).
  --node <name>              Node for the pod of the copy (default: the scheduler chooses). Repeat it on each run.
  --ts-authkey-file <path>   File with the Tailscale auth key. Required on the first install, or set TS_AUTHKEY.
                             On a rerun, the key replaces the stored key.
  --uninstall                Remove the workload. The PVCs, the Secrets and the namespace stay.
  -h, --help                 Show this help.

Environment:
  KUBECONFIG                 Kubeconfig to use (default: /etc/rancher/k3s/k3s.yaml, on the node).
  TS_AUTHKEY                 Tailscale auth key, alternative to --ts-authkey-file.
  CONFIRM=true               Confirms --uninstall without a TTY.

See scripts/recipes/market-signals/README.md for the prerequisites, the update, the way back and the removal.
EOF
}

NAMESPACE="${NAMESPACE_MARKET_SIGNALS}"
VERSION=""
NODE=""
AUTHKEY="$(printf '%s' "${TS_AUTHKEY:-}" | tr -d '[:space:]')"
AUTHKEY_FILE=""
UNINSTALL="false"
REPO="mfittko/market-signals"
COMMIT_PATTERN='^[0-9a-f]{40}$'

while [[ $# -gt 0 ]]; do
  # Splits --option=value into two arguments.
  if [[ "$1" == --*=* ]]; then
    set -- "${1%%=*}" "${1#*=}" "${@:2}"
  fi
  case "$1" in
    --namespace)
      shift
      NAMESPACE="${1:-}"
      require_form --namespace "${NAMESPACE}" '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$' "a lowercase DNS label, for example market-signals"
      ;;
    --version)
      shift
      VERSION="${1:-}"
      require_form --version "${VERSION}" "${COMMIT_PATTERN}" "a full commit of 40 lowercase hexadecimal characters"
      ;;
    --node)
      shift
      NODE="${1:-}"
      require_form --node "${NODE}" '^[a-z0-9]([a-z0-9.-]{0,61}[a-z0-9])?$' "a lowercase node name, for example node-1"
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

wanted="${VERSION:-${MARKET_SIGNALS_VERSION}}"
way_back='"Way back" in scripts/recipes/market-signals/README.md'

kubectl="$(recipe_kubectl_command)"
if [[ "${UNINSTALL}" == "true" ]]; then
  install_command="netcup-kube install market-signals --namespace ${NAMESPACE}"
  [[ -z "${NETCUP_KUBE_CONFIG_SOURCE:-}" ]] ||
    printf -v install_command '%s --env-file %q' "${install_command}" "${NETCUP_KUBE_CONFIG_SOURCE}"
  recipe_confirm_or_die "Uninstall Market Signals from namespace ${NAMESPACE} (the PVCs, the Secrets and the namespace stay)"
else
  for cmd in git curl openssl; do
    command -v "${cmd}" > /dev/null || die "${cmd} is missing. Nothing was changed. Install ${cmd}, then run the install again."
  done
fi

# The name tells a deployment with an unknown version from a missing deployment.
deployment="$(read_object -n "${NAMESPACE}" get deployment market-signals \
  -o 'jsonpath={.metadata.name} {.spec.template.spec.containers[?(@.name=="api")].image}')"
running="${deployment##*:}"
[[ "${running}" =~ ${COMMIT_PATTERN} ]] || running="unknown"

if [[ "${UNINSTALL}" == "true" ]]; then
  # Before the first deletion, because a rerun after an interruption cannot read the version any more.
  log "Deployed version: ${running}"
  # Foreground deletion waits for the pod, so that the pod never runs without its NetworkPolicy.
  run recipe_kdelete --cascade=foreground deployment/market-signals -n "${NAMESPACE}"
  run recipe_kdelete deployment/market-signals-tailscale service/market-signals networkpolicy/market-signals -n "${NAMESPACE}"
  run recipe_kdelete configmap -l app.kubernetes.io/managed-by=netcup-kube -n "${NAMESPACE}"
  exit_if_dry_run
  log "Market Signals is uninstalled. The PVCs and the Secrets stay, and a new install uses them again."
  [[ "${running}" != "unknown" ]] || running="<commit>"
  echo "Install the same version again:"
  echo "  ${install_command} --version ${running}"
  echo "Delete the database, the backups, the login and the Tailscale state (this cannot be undone):"
  echo "  ${kubectl} -n ${NAMESPACE} delete pvc/market-signals-db pvc/market-signals-backup pvc/market-signals-tailscale secret/market-signals secret/market-signals-tailscale"
  echo "Delete the namespace too, if nothing else uses it:"
  echo "  ${kubectl} delete namespace ${NAMESPACE}"
  exit 0
fi

# All reads and refusals come before the first write.
login_secret="$(read_object -n "${NAMESPACE}" get secret market-signals -o name)"
authkey_secret="$(read_object -n "${NAMESPACE}" get secret market-signals-tailscale -o name)"
# The scheduler records the node in this annotation when it creates a node-bound volume.
db="$(read_object -n "${NAMESPACE}" get pvc market-signals-db \
  -o 'jsonpath={.metadata.name} {.metadata.annotations.volume\.kubernetes\.io/selected-node}')"
read -r _ db_node <<< "${db}"

[[ -n "${authkey_secret}" || -n "${AUTHKEY}" ]] ||
  die "The first install needs a Tailscale auth key. Set TS_AUTHKEY or pass --ts-authkey-file <path>."

if [[ -n "${db}" && -z "${deployment}" ]]; then
  [[ -n "${VERSION}" ]] ||
    die "The database market-signals-db exists, but no deployment. The version of the database is unknown. Nothing was changed.
Run the install with --version <commit>. Use the version that the uninstall printed, or the version that made the restored backup. After a first install that stopped early, use the version of that install (the default is ${wanted})."
  log "The database exists without a deployment. This run does not check the order of the versions and makes no backup."
fi

node_edit='/__NODE__/d'
if [[ -n "${NODE}" ]]; then
  node="$(read_object get node "${NODE}" -o name)"
  [[ -n "${node}" ]] || die "Node ${NODE} does not exist. List the nodes with: ${kubectl} get nodes"
  [[ -z "${db_node}" || "${db_node}" == "${NODE}" ]] ||
    die "The PVC market-signals-db is on node ${db_node}. Moving the pod to ${NODE} requires a data migration. Use --node ${db_node}."
  node_edit="s|__NODE__|${NODE}|"
fi

# These would send git to another repository. A repository that is not public must fail without a prompt.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
export GIT_TERMINAL_PROMPT=0
source_dir="$(mktemp -d)"
trap 'command rm -rf "${source_dir}"' EXIT
log "Loading the base files of version ${wanted}"
# The commits without their files are enough for the check of the order. A shallow fetch would break it.
{
  git init -q "${source_dir}" &&
    git -C "${source_dir}" fetch -q --filter=tree:0 "https://github.com/${REPO}" "${wanted}" &&
    git -C "${source_dir}" checkout -q "${wanted}" -- platform/deploy/base
} || die "The base files of version ${wanted} did not load. Nothing was changed. Check the commit and the access to GitHub, then run the install again."

image_exists() {
  local token
  token="$(curl -fsS --max-time 30 "https://ghcr.io/token?service=ghcr.io&scope=repository:${REPO}:pull" |
    sed -nE 's/.*"token":"([^"]+)".*/\1/p')" &&
    curl -fsS --max-time 30 --head -o /dev/null -H "Authorization: Bearer ${token}" \
      -H "Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.v2+json, application/vnd.oci.image.manifest.v1+json" \
      "https://ghcr.io/v2/${REPO}/manifests/${wanted}"
}
image_exists ||
  die "The image ghcr.io/${REPO}:${wanted} does not exist, or the registry gave no answer. Nothing was changed. Wait until the CI run of this commit has published the image, or choose another version. Then run the install again."

previous=""
if [[ -n "${deployment}" && "${running}" != "${wanted}" ]]; then
  previous="${running}"
  if [[ "${running}" == "unknown" ]] || ! git -C "${source_dir}" merge-base --is-ancestor "${running}" "${wanted}"; then
    die "Version ${wanted} does not follow the running version (${running}). Nothing was changed. An older api can damage a newer database. Check the version. For a planned way back, follow ${way_back}."
  fi
  log "Making a backup before the update from ${running} to ${wanted}"
  run k -n "${NAMESPACE}" exec deployment/market-signals -c backup -- /app/platform/scripts/backup.sh /backup ||
    die "The backup before the update failed. Nothing was changed. Repair the copy, then run the install again.
When the copy cannot run, first copy the needed backup to another place: https://github.com/${REPO}/blob/main/platform/deploy/README.md#copy-the-backups-to-another-place
Then run the install with --uninstall, and after it with --version ${wanted}. This makes no backup before the change, and the first backup of the new version deletes backups that are older than seven days."
fi

log "Installing Market Signals ${wanted} into namespace: ${NAMESPACE}"
recipe_ensure_namespace "${NAMESPACE}"
if [[ -z "${login_secret}" ]]; then
  login="owner:$(openssl rand -hex 16)"
  worker_token="$(openssl rand -hex 32)"
  ingest_token="$(openssl rand -hex 32)"
  operator_token="$(openssl rand -hex 32)"
  write_secret create market-signals MS_LOGIN "${login}" MS_WORKER_TOKEN "${worker_token}" \
    MS_INGEST_TOKEN "${ingest_token}" MS_OPERATOR_TOKEN "${operator_token}"
fi
if [[ -n "${AUTHKEY}" ]]; then
  if [[ -n "${authkey_secret}" ]]; then
    write_secret replace market-signals-tailscale TS_AUTHKEY "${AUTHKEY}"
  else
    write_secret create market-signals-tailscale TS_AUTHKEY "${AUTHKEY}"
  fi
fi

host="host-name-of-the-tailscale-pod"
render() {
  sed \
    -e "s|__NAMESPACE__|${NAMESPACE}|" \
    -e "s|__IMAGE_TAILSCALE__|${IMAGE_TAILSCALE}|" \
    -e "s|__VERSION__|${wanted}|" \
    -e "s|__HOST__|${host}|" \
    -e "${node_edit}" \
    "${SCRIPT_DIR}/$1"
}
tailscale_manifests="$(render tailscale.yaml)"
run k apply -f - <<< "${tailscale_manifests}"
if [[ -n "${AUTHKEY}" && -n "${authkey_secret}" ]]; then
  # A pod that failed with the old key reads the new one only after a restart.
  run k -n "${NAMESPACE}" rollout restart deployment/market-signals-tailscale
fi

log "Waiting for Tailscale to be ready"
run k -n "${NAMESPACE}" rollout status deployment/market-signals-tailscale --timeout=300s ||
  die "Tailscale is not ready. An existing copy keeps running. Read the log, then run the install again with a new auth key:
  ${kubectl} -n ${NAMESPACE} logs deployment/market-signals-tailscale"

if [[ "${DRY_RUN:-false}" != "true" ]]; then
  serve="$(k -n "${NAMESPACE}" exec deployment/market-signals-tailscale -- \
    tailscale --socket=/tmp/tailscaled.sock serve status --json)" ||
    die "Could not read the host name from the Tailscale pod. The copy was not changed. Run the install again."
  host="$(sed -nE 's/^.*"([a-z0-9-]+(\.[a-z0-9-]+)+):443".*$/\1/p' <<< "${serve}")"
  [[ -n "${host}" ]] ||
    die "Tailscale serves no HTTPS address. The copy was not changed. Turn on MagicDNS and HTTPS certificates for the tailnet, then run the install again."
fi

render kustomization.yaml > "${source_dir}/kustomization.yaml"
copy_manifests="$(k kustomize "${source_dir}")"
run k apply -f - <<< "${copy_manifests}"

log "Waiting for Market Signals to be ready"
if ! run k -n "${NAMESPACE}" rollout status deployment/market-signals --timeout=600s; then
  recovery="Repair the cause, then run the install again with --version ${wanted}.
If an earlier run updated the copy to this version, follow ${way_back}."
  if [[ -n "${previous}" ]]; then
    recovery="The previous version is ${previous}. The output above names the folder of the backup.
When the new image never started, the database is unchanged: run the install with --uninstall, and after it with --version ${previous}.
When the new api started, follow ${way_back}."
  fi
  die "Market Signals ${wanted} is not ready. Read the events of the pod and the logs:
  ${kubectl} -n ${NAMESPACE} describe pod -l app=market-signals
  ${kubectl} -n ${NAMESPACE} logs deployment/market-signals -c api
  ${kubectl} -n ${NAMESPACE} logs deployment/market-signals -c backup
${recovery}"
fi

exit_if_dry_run
log "Market Signals is ready."
app_command=""
# The app command accepts one kubeconfig file. For a path list, ${kubectl} starts with KUBECONFIG=<list>.
[[ "${kubectl}" == KUBECONFIG=* ]] || app_command="
On macOS, this command copies the login to the clipboard instead:
  netcup-kube app secret market-signals login${kubectl#kubectl} --namespace ${NAMESPACE}"
cat << EOF

Open https://${host} from a device in the tailnet.
Read the login (<name>:<password>):
  ${kubectl} -n ${NAMESPACE} get secret market-signals -o jsonpath='{.data.MS_LOGIN}' | base64 -d${app_command}
EOF

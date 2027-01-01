#!/usr/bin/env bash
set -euo pipefail

# Shared helpers for recipe installers.
#
# Expectations:
# - Recipes already source `scripts/lib/common.sh` (for log/die/is_tty/prompt/k).
# - Recipes set SCRIPTS_DIR to the repo's scripts/ directory and SCRIPT_DIR to their own folder.
# - A recipe whose dry run writes nothing to the cluster, for install and uninstall, loads this file with
#   RECIPE_HAS_DRY_RUN=true source "${SCRIPTS_DIR}/recipes/lib.sh"

if [[ "${DRY_RUN:-false}" == "true" && "${RECIPE_HAS_DRY_RUN:-}" != "true" ]]; then
  # $1 is the first argument of the recipe. At a later place, --help can be the value of an option.
  case "${1:-}" in
    -h | --help | help) ;;
    *) die "The recipe $(basename "${SCRIPT_DIR}") has no preview, so it refuses --dry-run and DRY_RUN=true. Nothing was changed. To see the options, pass --help as the first option. A run without --dry-run changes the cluster." ;;
  esac
fi

# The default of k() in common.sh, exported so that helm uses the same cluster as kubectl.
export KUBECONFIG="${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}"
# These would send helm to another cluster or namespace than kubectl.
unset "${!HELM_KUBE@}" HELM_NAMESPACE

recipe_require_binary() {
  NETCUP_KUBE_BIN="${NETCUP_KUBE_BIN:-${SCRIPTS_DIR}/../bin/netcup-kube}"
  [[ -f "${NETCUP_KUBE_BIN}" && -x "${NETCUP_KUBE_BIN}" ]] || die "Build bin/netcup-kube before running this recipe directly."
}

recipe_confirm_or_die() {
  local msg="$1"
  if is_tty; then
    local ok
    ok="$(prompt "${msg} (type 'yes' to continue)" "no")"
    [[ "${ok}" == "yes" ]] || die "Aborted."
    return 0
  fi
  [[ "${CONFIRM:-false}" == "true" ]] || die "Non-interactive run requires CONFIRM=true. Refusing: ${msg}"
}

# require_form <option> <value> <anchored pattern> <accepted form>: the values go into YAML and sed.
require_form() {
  local LC_ALL=C # In some locales, [a-z] also matches uppercase letters.
  [[ "$2" =~ $3 ]] || die "$1 must be $4."
}

exit_if_dry_run() {
  if [[ "${DRY_RUN:-false}" == "true" ]]; then
    log "Dry run: nothing was changed."
    exit 0
  fi
}

# write_secret <create|replace> <name> <key> <value> [<key> <value>...]: writes to ${NAMESPACE}. The values travel on
# stdin. "kubectl apply" would copy them into an annotation.
write_secret() {
  local action="$1" name="$2" data=""
  shift 2
  while [[ $# -gt 0 ]]; do
    data+=$'\n'"  $1: $(printf '%s' "$2" | base64 | tr -d '\n')"
    shift 2
  done
  run k "${action}" -f - << EOF
apiVersion: v1
kind: Secret
metadata:
  name: ${name}
  namespace: "${NAMESPACE}"
data:${data}
EOF
}

recipe_ensure_namespace() {
  local ns="$1"
  [[ -n "${ns}" ]] || die "Namespace is required"
  log "Ensuring namespace exists"
  local manifest
  manifest="$(k create namespace "${ns}" --dry-run=client -o yaml)"
  run k apply -f - <<< "${manifest}"
}

recipe_maybe_add_edge_http_domain() {
  # Print the command that adds a host to Caddy. This function never runs it.
  local host="$1"
  [[ -n "${host}" ]] || return 0
  local bin config="<deployment.env>" remote="true"
  printf -v bin '%q' "${NETCUP_KUBE_BIN:-${SCRIPTS_DIR}/../bin/netcup-kube}"
  printf -v host '%q' "${host}"
  # `install` sets the absolute path of the selected or default env file. Without --env-file, it is
  # empty when KUBECONFIG or NETCUP_KUBE_CONTEXT is set in the environment, or when no default env
  # file exists. A script that is started directly knows no env file either.
  [[ -z "${NETCUP_KUBE_CONFIG_SOURCE:-}" ]] || printf -v config '%q' "${NETCUP_KUBE_CONFIG_SOURCE}"
  if [[ -z "${NETCUP_KUBE_ENV_FILE:-}" && -f "/etc/caddy/Caddyfile" ]]; then
    remote="false"
  fi

  log "NOTE: This recipe does not change Caddy. If Caddy does not serve $1 yet, run:"
  if [[ "${remote}" == "true" ]]; then
    echo "    ${bin} remote --config ${config} run -- dns --type edge-http --add-domains ${host}"
  else
    echo "    sudo ${bin} dns --type edge-http --add-domains ${host}"
  fi
  echo "  - The command changes only the host list of the first site in the Caddyfile and reloads Caddy."
  echo "  - No step is needed when a wildcard certificate already covers the host. The command refuses in that mode."
  if [[ "${remote}" == "true" ]]; then
    echo "  - Update the checkout on the server first ('remote --config ${config} git --branch main --pull', then 'remote --config ${config} build'). An older checkout"
    echo "    rewrites the whole Caddyfile, and the ACME address, sign-ins and sites added by hand are lost."
    echo "  - Without a TTY, add '--no-tty --env-file <file with CONFIRM=true>' after 'run'."
  fi
}

recipe_kdelete() {
  # Delete k8s resources idempotently.
  # Usage: recipe_kdelete <args...>
  k delete --ignore-not-found=true "$@"
}

# read_object <kubectl args...>: empty output means "not found". Any other failure stops the install.
read_object() {
  k "$@" --ignore-not-found ||
    die "Could not read the cluster state. Nothing was changed. Restore the cluster access and rerun the install."
}

# recipe_kubectl_command: prints the start of a kubectl command that reaches the cluster of this run from any shell.
# An installer calls it once before the first cluster write, because a failed read of the context stops the run.
recipe_kubectl_command() {
  # Only `netcup-kube install` sets the source. It puts a file that is private to this run first.
  local config="${KUBECONFIG}" files="" file rest kubectl context
  [[ -z "${NETCUP_KUBE_CONFIG_SOURCE+set}" ]] || config="${KUBECONFIG##*:}"
  # Absolute paths, because the operator can run the printed commands from another directory.
  rest="${config}:"
  while [[ -n "${rest}" ]]; do
    file="${rest%%:*}" rest="${rest#*:}"
    [[ -z "${file}" || "${file}" == /* ]] || file="${PWD}/${file}"
    files+=":${file}"
  done
  printf -v kubectl 'kubectl --kubeconfig %q' "${files#:}"
  [[ "${config}" != *:* ]] || printf -v kubectl 'KUBECONFIG=%q kubectl' "${files#:}"
  context="$(k config current-context)" ||
    die "Could not read the current context of ${config}. Nothing was changed. Set one with: ${kubectl} config use-context <context>. Then rerun the recipe."
  printf '%s --context %q' "${kubectl}" "${context}"
}

# recipe_read_blocked_addresses <consequence of an unknown API address>: reads the addresses for a NetworkPolicy.
# It sets blocked_cidrs (nodes and API server, for "except: [...]") and api_egress (YAML rules that allow the API server).
# The refusals print ${kubectl}, so set it with recipe_kubectl_command before the call.
# Call it as a plain command before the first write. In "$(...)" or a condition, errexit would not stop a failed read.
# shellcheck disable=SC2034 # The recipes use both results.
recipe_read_blocked_addresses() {
  local ipv4 nodes node addresses cidrs api_re api_service api_slices target to ports address port
  # Only IPv4: the policies allow no IPv6 egress.
  ipv4='([0-9]{1,3}\.){3}[0-9]{1,3}'
  nodes="$(read_object get nodes \
    -o 'jsonpath={range .items[*]}{.metadata.name}{range .status.addresses[*]} {.type}={.address}{end}{"\n"}{end}')"
  [[ -n "${nodes}" ]] || die "The cluster reports no nodes, so the policies cannot block them. Nothing was changed. Check: ${kubectl} get nodes -o wide"
  blocked_cidrs=""
  while read -r node addresses; do
    cidrs="$(tr ' ' '\n' <<< "${addresses}" | sed -nE "s/^(InternalIP|ExternalIP)=(${ipv4})\$/\2\/32/p")"
    [[ -n "${cidrs}" ]] || die "Node ${node} has no IPv4 address, so the policies cannot block it. Nothing was changed. Check its InternalIP and ExternalIP with: ${kubectl} get nodes -o wide. Then rerun the install."
    blocked_cidrs+="${cidrs}"$'\n'
  done <<< "${nodes}"

  # One line per target: "<address> <address>...|<port> <port>...".
  api_re="^${ipv4}( ${ipv4})*\|[0-9]+( [0-9]+)*\$"
  api_service="$(read_object -n default get service kubernetes -o 'jsonpath={.spec.clusterIP}|{.spec.ports[*].port}')"
  [[ "${api_service}" =~ ${api_re} ]] ||
    die "The kubernetes service has no IPv4 address or no port, so $1. Nothing was changed. Check: ${kubectl} -n default get service kubernetes"
  api_slices="$(read_object -n default get endpointslices -l kubernetes.io/service-name=kubernetes \
    -o 'jsonpath={range .items[?(@.addressType=="IPv4")]}{.endpoints[*].addresses[*]}|{.ports[*].port}{"\n"}{end}')"
  api_egress=""
  while read -r target; do
    [[ "${target}" =~ ${api_re} ]] ||
      die "The kubernetes service has no IPv4 endpoint or no endpoint port, so $1. Nothing was changed. Check: ${kubectl} -n default get endpointslices -l kubernetes.io/service-name=kubernetes"
    to="" ports=""
    for address in ${target%|*}; do
      to+=", {ipBlock: {cidr: ${address}/32}}"
      # An API server can have a public address that no node reports.
      blocked_cidrs+="${address}/32"$'\n'
    done
    for port in ${target#*|}; do ports+=", {protocol: TCP, port: ${port}}"; done
    api_egress+=$'\n'"    - {to: [${to#, }], ports: [${ports#, }]}"
  done <<< "${api_service}"$'\n'"${api_slices}"
  blocked_cidrs="$(LC_ALL=C sort -u <<< "${blocked_cidrs%$'\n'}")"
  blocked_cidrs="${blocked_cidrs//$'\n'/, }"
}

recipe_helm_repo_add() {
  # Add a Helm repository if it doesn't already exist, then update.
  # Usage: recipe_helm_repo_add <name> <url> [--force-update]
  local repo_name="$1"
  local repo_url="$2"
  local force_update="${3:-}"

  [[ -n "${repo_name}" ]] || die "Helm repo name is required"
  [[ -n "${repo_url}" ]] || die "Helm repo URL is required"

  log "Adding Helm repository: ${repo_name}"
  # Use word boundary to ensure exact repo name match
  if ! helm repo list 2> /dev/null | grep -q "^${repo_name}[[:space:]]"; then
    if [[ "${force_update}" == "--force-update" ]]; then
      helm repo add "${repo_name}" "${repo_url}" --force-update
    else
      helm repo add "${repo_name}" "${repo_url}"
    fi
  fi
  helm repo update "${repo_name}"
}

recipe_check_kubeconfig() {
  # Refuse a missing kubeconfig. In a path list, the last file holds the sign-in data.
  local kubeconfig="${KUBECONFIG##*:}"
  [[ -f "${kubeconfig}" ]] || die "Kubeconfig ${kubeconfig} not found. Copy it from the server (scp <user>@<host>:/etc/rancher/k3s/k3s.yaml <file>), then set KUBECONFIG=<file>."
}

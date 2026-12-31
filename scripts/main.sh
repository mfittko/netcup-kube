#!/usr/bin/env bash
set -euo pipefail

# Load libs
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib/common.sh"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/modules/system.sh"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/modules/nat.sh"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/modules/k3s.sh"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/modules/caddy.sh"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/modules/ufw.sh"

# =========================
# Defaults / tunables
# =========================
MODE="${MODE:-bootstrap}" # bootstrap|join
CHANNEL="${CHANNEL:-stable}"
K3S_VERSION="${K3S_VERSION:-}"

FLANNEL_BACKEND="${FLANNEL_BACKEND:-vxlan}"
SERVICE_CIDR="${SERVICE_CIDR:-10.43.0.0/16}"
CLUSTER_CIDR="${CLUSTER_CIDR:-10.42.0.0/16}"
TLS_SANS_EXTRA="${TLS_SANS_EXTRA:-}"

SERVER_URL="${SERVER_URL:-}"
TOKEN="${TOKEN:-}"
TOKEN_FILE="${TOKEN_FILE:-}"
# kubeconfig permissions:
# - By default, when running via sudo, make kubeconfig group-readable by the sudo user's primary group
#   so non-root kubectl works (still not world-readable).
# - When running directly as root (no sudo user), default to 0600.
infer_kubeconfig_group() {
  [[ -n "${SUDO_USER:-}" ]] || return 0
  id -gn "${SUDO_USER}" 2> /dev/null || true
}
KUBECONFIG_GROUP="${KUBECONFIG_GROUP:-$(infer_kubeconfig_group)}"
if [[ -z "${KUBECONFIG_MODE:-}" ]]; then
  if [[ -n "${KUBECONFIG_GROUP}" ]]; then
    KUBECONFIG_MODE="0640"
  else
    KUBECONFIG_MODE="0600"
  fi
fi

HTTP_PROXY="${HTTP_PROXY:-}"
HTTPS_PROXY="${HTTPS_PROXY:-}"
NO_PROXY_EXTRA="${NO_PROXY_EXTRA:-}"

FORCE_REINSTALL="${FORCE_REINSTALL:-false}"
INSTALLER_PATH="${INSTALLER_PATH:-/tmp/install-k3s.sh}"

PRIVATE_IFACE="${PRIVATE_IFACE:-}"
PRIVATE_CIDR="${PRIVATE_CIDR:-}"
NODE_IP="${NODE_IP:-}"
NODE_EXTERNAL_IP="${NODE_EXTERNAL_IP:-}"

ENABLE_VLAN_NAT="${ENABLE_VLAN_NAT:-false}"
PUBLIC_IFACE="${PUBLIC_IFACE:-}"
PERSIST_NAT_SERVICE="${PERSIST_NAT_SERVICE:-true}"

ENABLE_UFW="${ENABLE_UFW:-}"
ADMIN_SRC_CIDR="${ADMIN_SRC_CIDR:-}"

EDGE_PROXY="${EDGE_PROXY:-}"
EDGE_UPSTREAM="${EDGE_UPSTREAM:-}"
BASE_DOMAIN="${BASE_DOMAIN:-}"
ACME_EMAIL="${ACME_EMAIL:-}"

CADDY_CERT_MODE="${CADDY_CERT_MODE:-dns01_wildcard}"
NETCUP_CUSTOMER_NUMBER="${NETCUP_CUSTOMER_NUMBER:-}"
NETCUP_DNS_API_KEY="${NETCUP_DNS_API_KEY:-}"
NETCUP_DNS_API_PASSWORD="${NETCUP_DNS_API_PASSWORD:-}"
NETCUP_ENVFILE="${NETCUP_ENVFILE:-/etc/caddy/netcup.env}"

TRAEFIK_NODEPORT_HTTP="${TRAEFIK_NODEPORT_HTTP:-30080}"
TRAEFIK_NODEPORT_HTTPS="${TRAEFIK_NODEPORT_HTTPS:-30443}"

DRY_RUN="${DRY_RUN:-false}"
DRY_RUN_WRITE_FILES="${DRY_RUN_WRITE_FILES:-false}"

# =========================
# Input resolution / prompting
# =========================
resolve_inputs() {
  log "Resolving inputs (TTY prompts for missing values)"

  [[ -n "${NODE_IP}" ]] || NODE_IP="$(prompt "Node IP to advertise" "$(infer_node_ip)")"
  [[ -n "${NODE_IP}" ]] || die "NODE_IP could not be determined"

  if [[ -z "${PRIVATE_IFACE}" && -z "${NODE_EXTERNAL_IP}" ]]; then
    NODE_EXTERNAL_IP="${NODE_IP}"
  fi

  # Join nodes should not, by default, configure an edge proxy. If the user wants
  # to configure Caddy on a join node they can set EDGE_PROXY=caddy explicitly.
  if [[ -z "${EDGE_PROXY}" ]]; then
    if [[ "${MODE}" == "join" ]]; then
      EDGE_PROXY="none"
    else
      EDGE_PROXY="$(is_tty && prompt "Configure host TLS reverse proxy now? (none/caddy)" "caddy" || echo "none")"
    fi
  fi
  [[ "${EDGE_PROXY}" == "none" || "${EDGE_PROXY}" == "caddy" ]] || die "EDGE_PROXY must be none|caddy"

  if [[ -z "${ENABLE_UFW}" ]]; then
    ENABLE_UFW="$(is_tty && prompt "Enable UFW firewall with safe defaults (recommended)?" "true" || echo "false")"
  fi
  ENABLE_UFW="$(bool_norm "${ENABLE_UFW}")"
  if [[ "${ENABLE_UFW}" == "true" ]]; then
    [[ -n "${ADMIN_SRC_CIDR}" ]] || ADMIN_SRC_CIDR="$(prompt "Admin source CIDR allowed to access k3s API (6443). Empty = keep 6443 closed publicly" "$(infer_admin_src_cidr)")"
    validate_cidr_loose "${ADMIN_SRC_CIDR}" || die "ADMIN_SRC_CIDR looks invalid: ${ADMIN_SRC_CIDR}"
  fi

  # Optional: vLAN egress NAT for vLAN-only nodes (opt-in)
  ENABLE_VLAN_NAT="$(bool_norm "${ENABLE_VLAN_NAT:-false}")"
  if [[ "${ENABLE_VLAN_NAT}" == "true" ]]; then
    [[ -n "${PRIVATE_CIDR}" ]] || PRIVATE_CIDR="$(prompt "Private vLAN CIDR for NAT (e.g. 10.10.0.0/24)" "")"
    [[ -n "${PRIVATE_CIDR}" ]] || die "PRIVATE_CIDR required when ENABLE_VLAN_NAT=true"
    validate_cidr_loose "${PRIVATE_CIDR}" || die "PRIVATE_CIDR looks invalid: ${PRIVATE_CIDR}"
    [[ -n "${PUBLIC_IFACE}" ]] || PUBLIC_IFACE="$(prompt "Public interface for NAT (e.g. eth0)" "$(infer_default_iface)")"
    [[ -n "${PUBLIC_IFACE}" ]] || die "PUBLIC_IFACE required when ENABLE_VLAN_NAT=true"
  fi

  if [[ "${EDGE_PROXY}" == "caddy" ]]; then
    [[ -n "${EDGE_UPSTREAM}" ]] || EDGE_UPSTREAM="$(prompt "Edge upstream (Caddy forwards HTTP to this)" "http://127.0.0.1:${TRAEFIK_NODEPORT_HTTP}")"

    [[ -n "${CADDY_CERT_MODE}" ]] || CADDY_CERT_MODE="$(prompt "Caddy certificate mode (dns01_wildcard/http01)" "dns01_wildcard")"
    [[ "${CADDY_CERT_MODE}" == "dns01_wildcard" || "${CADDY_CERT_MODE}" == "http01" ]] || die "Bad CADDY_CERT_MODE"

    if [[ "${CADDY_CERT_MODE}" == "dns01_wildcard" ]]; then
      [[ -n "${BASE_DOMAIN}" ]] || BASE_DOMAIN="$(prompt "Base domain (e.g. example.com)" "")"
      [[ -n "${BASE_DOMAIN}" ]] || die "BASE_DOMAIN required for EDGE_PROXY=caddy with dns01_wildcard"
    else
      # http01 mode: prompt for explicit hosts if not provided
      [[ -n "${CADDY_HTTP01_HOSTS:-}" ]] || CADDY_HTTP01_HOSTS="$(prompt "HTTP-01 hostnames (space-separated)" "")"
      [[ -n "${CADDY_HTTP01_HOSTS}" ]] || die "CADDY_CERT_MODE=http01 requires CADDY_HTTP01_HOSTS"
      # BASE_DOMAIN is optional for http01 (can serve unrelated domains)
    fi

    [[ -n "${ACME_EMAIL}" ]] || ACME_EMAIL="$(prompt "ACME email (recommended)" "")"
  fi
}

warn_dashboard_removed() {
  [[ "$(bool_norm "${DASH_ENABLE:-}")" == "true" ]] || return 0
  log "WARN: DASH_ENABLE has no effect, because netcup-kube no longer installs the Kubernetes Dashboard. An installed dashboard stays in the cluster, and a new Caddyfile has no password for it. Removal steps: docs/cli-contract.md, section 'Remove an installed Kubernetes Dashboard'."
}

# =========================
# Commands
# =========================
cmd_bootstrap() {
  require_root
  if [[ "${MODE}" == "join" ]]; then
    k3s_refuse_server_unit_on_join
  fi
  warn_dashboard_removed

  log "Installing base packages"
  system_pkg_install

  log "Ensuring time sync"
  system_ensure_ntp

  log "Disabling swap"
  system_disable_swap

  log "Kernel / sysctl prep"
  system_kernel_prep

  log "Selecting nftables iptables backend (if available)"
  system_ensure_nftables_backend

  resolve_inputs

  if [[ "${ENABLE_UFW}" == "true" ]]; then
    log "Enabling UFW"
    ufw_enable_safe_defaults
  fi

  if [[ "${MODE}" == "bootstrap" ]]; then
    log "Configuring NAT gateway (optional)"
    nat_configure
  fi

  if [[ "${MODE}" == "bootstrap" ]]; then
    log "Writing Traefik NodePort HelmChartConfig manifest (persistent)"
    traefik_write_nodeport_manifest
  fi

  log "Writing k3s config (MODE=${MODE})"
  k3s_write_config "${NODE_IP}"

  log "Configuring proxy for k3s (if set)"
  k3s_maybe_configure_proxy

  if k3s_maybe_skip_install; then
    log "k3s already installed; skipping installer"
  else
    log "Downloading k3s installer"
    k3s_download_installer
    log "Running k3s installer"
    k3s_install
  fi

  k3s_post_install_checks
  if [[ "${MODE}" == "bootstrap" ]]; then
    traefik_wait_ready
  fi

  if [[ "${EDGE_PROXY}" == "caddy" ]]; then
    caddy_setup
  fi

  if [[ "${ENABLE_UFW}" == "true" ]]; then
    log "Applying UFW rules"
    ufw_apply_rules
  fi

  echo
  echo "Done."
  echo "k3s:"
  echo "  node-ip: ${NODE_IP}"
  [[ -n "${NODE_EXTERNAL_IP}" ]] && echo "  node-external-ip: ${NODE_EXTERNAL_IP}"
  if [[ -n "${KUBECONFIG_GROUP:-}" ]]; then
    echo "  kubeconfig: $(kcfg) (mode ${KUBECONFIG_MODE}, group ${KUBECONFIG_GROUP})"
  else
    echo "  kubeconfig: $(kcfg) (mode ${KUBECONFIG_MODE})"
  fi
  if [[ "${KUBECONFIG_MODE}" == "0600" ]]; then
    echo "  note: run kubectl via sudo, or set KUBECONFIG_MODE=0640 and KUBECONFIG_GROUP=<your-group> before bootstrap to use kubectl as non-root"
  fi
  echo
  echo "traefik:"
  echo "  service: NodePort ${TRAEFIK_NODEPORT_HTTP}/${TRAEFIK_NODEPORT_HTTPS} (persistent via HelmChartConfig)"
  echo
  if [[ "${EDGE_PROXY}" == "caddy" ]]; then
    echo "edge (Caddy):"
    echo "  listening: 80/443"
    echo "  domains: ${BASE_DOMAIN},*.${BASE_DOMAIN}"
    echo "  upstream: ${EDGE_UPSTREAM}"
    echo "  cert mode: ${CADDY_CERT_MODE}"
    [[ "${CADDY_CERT_MODE}" == "dns01_wildcard" ]] && echo "  netcup env: ${NETCUP_ENVFILE} (0600)"
  fi
  echo
  echo "Join token (on this server):"
  echo "  sudo cat /var/lib/rancher/k3s/server/node-token"
}

confirm_dangerous_or_die() {
  local msg="$1"
  local ok="${2:-false}"
  if [[ "${DRY_RUN:-false}" == "true" ]]; then
    log "[DRY_RUN] Skipping confirmation: ${msg}"
    return 0
  fi
  if is_tty; then
    ok="$(prompt "${msg} (type 'yes' to continue)" "no")"
    [[ "${ok}" == "yes" ]] || die "Aborted."
    return 0
  fi
  [[ "${CONFIRM:-false}" == "true" ]] || die "Non-interactive run requires CONFIRM=true. Refusing: ${msg}"
}

cmd_dns() {
  require_root
  MODE="bootstrap"

  local type="wildcard"
  local domains=""
  local add_domains # unset without --add-domains
  local plan_hosts=""
  local base_domain_arg=""
  local do_show="false"
  local show_format="human" # human|csv

  while [[ $# -gt 0 ]]; do
    case "$1" in
      -h | --help | help)
        cat << EOF
Usage: $(basename "$0") dns
       $(basename "$0") dns --type wildcard
       $(basename "$0") dns --type edge-http --domains "kube.example.com,demo.example.com"
       $(basename "$0") dns --type edge-http --add-domains "new.example.com"
       $(basename "$0") dns --show --type edge-http --format csv

Configure edge TLS via Caddy using either:
- DNS-01 wildcard (default) via Netcup DNS API (apex + wildcard), or
- HTTP-01 for explicit hostnames.

Options:
  --type <wildcard|edge-http>   Certificate mode (default: wildcard)
  --domains "<a,b,c>"           Required when --type edge-http (comma-separated hostnames; '|' also accepted)
  --add-domains "<a,b,c>"       Add names to the host list of the first site and reload Caddy (only for --type edge-http;
                                '|' also accepted; not with --domains or --base-domain)
  --base-domain <domain>        Base domain (required for wildcard; optional for edge-http)
  --show                       Print the currently configured domains from /etc/caddy/Caddyfile and exit
  --format <human|csv>          Output format for --show (default: human)

Notes:
  - This overwrites /etc/caddy/Caddyfile and restarts Caddy. --add-domains changes only the host list, keeps the
    previous file as Caddyfile.bak and reloads Caddy.
  - wildcard requires Netcup DNS API credentials (NETCUP_CUSTOMER_NUMBER / NETCUP_DNS_API_KEY / NETCUP_DNS_API_PASSWORD).
  - Use CONFIRM=true for non-interactive runs.
EOF
        return 0
        ;;
      --type)
        shift
        type="${1:-}"
        ;;
      --type=*)
        type="${1#*=}"
        ;;
      --domains)
        shift
        domains="${1:-}"
        ;;
      --domains=*)
        domains="${1#*=}"
        ;;
      --add-domains)
        shift
        add_domains="${1:-}"
        ;;
      --add-domains=*)
        add_domains="${1#*=}"
        ;;
      --base-domain)
        shift
        base_domain_arg="${1:-}"
        ;;
      --base-domain=*)
        base_domain_arg="${1#*=}"
        ;;
      --dash-host | --dash-host=*)
        die "--dash-host is no longer supported, because netcup-kube no longer installs the Kubernetes Dashboard. Name the host in --domains."
        ;;
      --show)
        do_show="true"
        ;;
      --format)
        shift
        show_format="${1:-}"
        ;;
      --format=*)
        show_format="${1#*=}"
        ;;
      *)
        die "Unknown argument for dns: $1"
        ;;
    esac
    shift || true
  done

  # Helper function to parse Caddyfile site label
  parse_caddyfile_site_label() {
    awk '
      BEGIN { in_global=0 }
      /^[[:space:]]*$/ { next }
      /^[[:space:]]*\{/ { in_global=1; next }
      in_global && /^[[:space:]]*\}/ { in_global=0; next }
      in_global { next }
      /\{$/ {
        sub(/[[:space:]]*\{$/, "", $0)
        print $0
        exit
      }
    ' /etc/caddy/Caddyfile
  }

  if [[ "${do_show}" == "true" ]]; then
    [[ "${show_format}" == "human" || "${show_format}" == "csv" ]] || die "--format must be human or csv"
    [[ -f "/etc/caddy/Caddyfile" ]] || die "Caddyfile not found at /etc/caddy/Caddyfile"

    local site_label
    site_label="$(parse_caddyfile_site_label)"
    [[ -n "${site_label}" ]] || die "Could not parse Caddyfile site label"

    # Auto-detect current mode from Caddyfile (ignore --type parameter for --show)
    local is_wildcard="false"
    if grep -q "dns netcup" /etc/caddy/Caddyfile 2> /dev/null; then
      is_wildcard="true"
    fi

    if [[ "${is_wildcard}" == "true" ]]; then
      # DNS-01 wildcard mode
      local base
      base="$(sed -e 's/,.*$//' -e 's/[[:space:]]//g' <<< "${site_label}")"
      [[ -n "${base}" ]] || die "Could not parse base domain from site label"
      if [[ "${show_format}" == "csv" ]]; then
        echo "${base}"
      else
        echo "cert_mode=dns01_wildcard"
        echo "base_domain=${base}"
      fi
    else
      # HTTP-01 mode
      local csv
      csv="$(sed -e 's/[[:space:]]*,[[:space:]]*/,/g' -e 's/[[:space:]]\+//g' <<< "${site_label}")"
      if [[ "${show_format}" == "csv" ]]; then
        echo "${csv}"
      else
        echo "cert_mode=http01"
        echo "domains=${csv}"
      fi
    fi
    return 0
  fi

  # An empty value refuses too. Else it would start a rewrite of the whole file.
  if [[ -n "${add_domains+set}" ]]; then
    [[ "${type}" == "edge-http" ]] || die "--add-domains is only supported with --type edge-http"
    [[ -z "${domains}" ]] || die "Cannot use both --domains and --add-domains (use one or the other)"
    [[ -z "${base_domain_arg}" ]] || die "--add-domains changes only the host list and does not accept --base-domain"
    caddy_add_domains "${add_domains}"
    return 0
  fi

  EDGE_PROXY="caddy"
  [[ -n "${base_domain_arg}" ]] && BASE_DOMAIN="${base_domain_arg}"
  case "${type}" in
    "" | wildcard)
      CADDY_CERT_MODE="dns01_wildcard"
      unset CADDY_HTTP01_HOSTS || true
      ;;
    edge-http)
      [[ -n "${domains}" ]] || die "--domains is required for --type edge-http (format: a,b,c)"
      CADDY_CERT_MODE="http01"
      plan_hosts="${domains}"
      plan_hosts="${plan_hosts//,/ }"
      plan_hosts="${plan_hosts//|/ }"
      CADDY_HTTP01_HOSTS="${plan_hosts}"
      ;;
    *)
      die "Unknown --type for dns: ${type} (use wildcard or edge-http)"
      ;;
  esac

  cat << EOF
Will configure edge TLS via Caddy:
  - cert mode: ${CADDY_CERT_MODE}
EOF
  if [[ "${CADDY_CERT_MODE}" == "http01" ]]; then
    echo "  - hosts: ${CADDY_HTTP01_HOSTS}"
  else
    echo "  - hosts: wildcard for BASE_DOMAIN (apex + *)"
    [[ -n "${BASE_DOMAIN:-}" ]] && echo "  - base domain: ${BASE_DOMAIN}"
  fi
  echo
  warn_dashboard_removed

  confirm_dangerous_or_die "This will overwrite /etc/caddy/Caddyfile and restart Caddy"

  [[ -n "${NODE_IP}" ]] || NODE_IP="$(infer_node_ip)"
  [[ -n "${EDGE_UPSTREAM}" ]] || EDGE_UPSTREAM="http://127.0.0.1:${TRAEFIK_NODEPORT_HTTP}"
  if [[ "${CADDY_CERT_MODE}" == "dns01_wildcard" ]]; then
    [[ -n "${BASE_DOMAIN}" ]] || BASE_DOMAIN="$(prompt "Base domain (e.g. example.com)" "")"
    [[ -n "${BASE_DOMAIN}" ]] || die "BASE_DOMAIN required"
  fi

  caddy_setup
}

cmd_pair() {
  require_root

  local allow_from=""
  local server_url="${SERVER_URL:-}"
  local self_bin
  self_bin="$(basename "$0")"

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --allow-from)
        shift
        allow_from="${1:-}"
        [[ -n "${allow_from}" ]] || die "--allow-from requires an argument (IP/CIDR)"
        ;;
      --server-url)
        shift
        server_url="${1:-}"
        [[ -n "${server_url}" ]] || die "--server-url requires an argument"
        ;;
      -h | --help)
        cat << EOF
Usage: $(basename "$0") pair [--server-url URL] [--allow-from IP/CIDR]

Print a copy/paste join command for a worker node (and optionally open UFW 6443 on the
management node for the provided source IP/CIDR).

Examples:
  sudo $(basename "$0") pair
  sudo $(basename "$0") pair --server-url https://152.53.136.34:6443
  sudo $(basename "$0") pair --allow-from 159.195.64.217
EOF
        return 0
        ;;
      *)
        die "Unknown argument for pair: $1"
        ;;
    esac
    shift
  done

  [[ -n "${server_url}" ]] || server_url="https://$(infer_node_ip):6443"

  local token
  token="$(tr -d ' \n\r\t' < /var/lib/rancher/k3s/server/node-token)"
  [[ -n "${token}" ]] || die "Could not read join token from /var/lib/rancher/k3s/server/node-token"

  if [[ -n "${allow_from}" ]]; then
    confirm_dangerous_or_die "Open k3s API (6443/tcp) in UFW from ${allow_from}"
    run ufw allow from "${allow_from}" to any port 6443 proto tcp
    run ufw reload
  fi

  cat << EOF
Join pairing info
-----------------
SERVER_URL=${server_url}

On the WORKER node, run:

  sudo env SERVER_URL="${server_url}" TOKEN="${token}" ENABLE_UFW=false EDGE_PROXY=none \\
    ${self_bin} join

Notes:
- If ${self_bin} is not in PATH on the worker, use the full path (example: ~/netcup-kube/bin/netcup-kube join).
- If your worker uses a different route to reach the management node (vLAN/VPN vs public),
  pass --server-url accordingly.
- If 6443 is firewalled, rerun this command with: --allow-from <worker-ip-or-cidr>
EOF
}

usage() {
  cat << EOF
Usage: $(basename "$0") <command>

Commands:
  bootstrap        Install and configure k3s + Traefik NodePort + optional Caddy
  join             Same as bootstrap but MODE=join (set SERVER_URL and TOKEN/TOKEN_FILE)
  dns              Configure edge TLS via Caddy (default DNS-01 wildcard; or --type edge-http)
  pair             Print a copy/paste join command (and optional UFW allow rule) for a worker node
  help             Show this help

Examples:
  sudo $(basename "$0") bootstrap
  MODE=join SERVER_URL=https://x.x.x.x:6443 TOKEN=... sudo $(basename "$0") join
  # Edge TLS via DNS-01 wildcard (Netcup DNS API)
  BASE_DOMAIN=example.com sudo $(basename "$0") dns
  # Edge TLS via HTTP-01 for explicit hostnames
  BASE_DOMAIN=example.com sudo $(basename "$0") dns --type edge-http --domains "kube.example.com|demo.example.com"
EOF
}

main() {
  local cmd="${1:-bootstrap}"
  case "$cmd" in
    bootstrap)
      MODE="${MODE:-bootstrap}"
      cmd_bootstrap
      ;;
    join)
      MODE="join"
      cmd_bootstrap
      ;;
    dns)
      shift || true
      cmd_dns "$@"
      ;;
    pair)
      shift || true
      cmd_pair "$@"
      ;;
    help | -h | --help)
      usage
      ;;
    *)
      usage
      exit 1
      ;;
  esac
}

main "$@"

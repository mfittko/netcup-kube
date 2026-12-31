#!/usr/bin/env bash
# The Kubernetes Dashboard is gone: an old setting gives one warning, `dns --dash-host` refuses, and the Caddyfile for
# the other settings is the same as before. It runs in dry-run mode with stubs for helm and kubectl.
set -Eeuo pipefail
trap 'echo "dashboard-removed assertion failed at line ${LINENO}" >&2' ERR

# The test writes to /etc/caddy, and bootstrap writes to /etc.
if [[ ! -f /.dockerenv || -e /etc/caddy || -e /usr/local/bin/caddy ]]; then
  echo "Error: this test runs only in a container without Caddy (make test)" >&2
  exit 1
fi

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
fixture="$(mktemp -d)"
trap 'rm -rf "${fixture:?}" /etc/caddy' EXIT
export STUB_LOG="${fixture}/calls"
export PATH="${fixture}:${PATH}"
caddyfile=/etc/caddy/Caddyfile
password_file="${fixture}/dashboard.basicauth"
echo 'admin:stub-hash' > "${password_file}"
: > "${STUB_LOG}"
for tool in helm kubectl; do
  # shellcheck disable=SC2016 # The stub expands the variables.
  printf '#!/usr/bin/env bash\necho "%s $*" >> "${STUB_LOG}"\n' "${tool}" > "${fixture}/${tool}"
  chmod +x "${fixture}/${tool}"
done

export DRY_RUN=true DRY_RUN_WRITE_FILES=true ENABLE_UFW=false EDGE_PROXY=none NODE_IP=192.0.2.10
export NETCUP_CUSTOMER_NUMBER=1 NETCUP_DNS_API_KEY=stub NETCUP_DNS_API_PASSWORD=stub
unset DASH_ENABLE

# The expected files are recorded from a run of the last version with the dashboard, with DASH_ENABLE=false.
cat > "${fixture}/http01" << 'EOF'


kube.example.com, app.example.com {



  handle {
    reverse_proxy http://127.0.0.1:30080
  }
}
EOF
cat > "${fixture}/wildcard" << 'EOF'
{
  email ops@example.com
}

example.com, *.example.com {

  tls {
    dns netcup {
      customer_number {$NETCUP_CUSTOMER_NUMBER}
      api_key {$NETCUP_API_KEY}
      api_password {$NETCUP_API_PASSWORD}
    }
    resolvers root-dns.netcup.net second-dns.netcup.net third-dns.netcup.net
    propagation_timeout 10m
    propagation_delay 5s
  }



  handle {
    reverse_proxy http://127.0.0.1:30080
  }
}
EOF

# netcup <settings and arguments...>: runs netcup-kube with the settings before the command name.
netcup() {
  local -a settings=()
  while [[ "$1" == *=* ]]; do
    settings+=("$1")
    shift
  done
  env "${settings[@]}" ./bin/netcup-kube --env-file /dev/null "$@" > "${fixture}/output" 2>&1
}

# warnings: the number of warnings in the last output.
warnings() { grep -c 'WARN: DASH_ENABLE has no effect' "${fixture}/output" || true; }

# writes <file or none> <settings and arguments...>: compares the Caddyfile. The old settings change nothing.
writes() {
  local want="$1" enable
  shift
  for enable in false Yes; do
    rm -rf /etc/caddy
    netcup DASH_ENABLE="${enable}" DASH_HOST=dash.example.com DASH_SUBDOMAIN=dash DASH_BASICAUTH=true \
      DASH_AUTH_HASH=stub-hash DASH_AUTH_FILE="${password_file}" DASH_AUTH_REGEN=true "$@"
    if [[ "${want}" == none ]]; then
      [[ ! -e "${caddyfile}" ]]
    else
      # The command substitution of the script removes the last newline.
      cmp <(printf '%s' "$(cat "${fixture}/${want}")") "${caddyfile}"
    fi
    if [[ "${enable}" == false ]]; then
      [[ "$(warnings)" == 0 ]]
    else
      [[ "$(warnings)" == 1 ]]
      # The warning comes before the first step.
      sed '/\[DRY_RUN\]/q' "${fixture}/output" | grep -q 'WARN: DASH_ENABLE'
      grep -q "stays in the cluster, and a new Caddyfile has no password for it.*'Remove an installed Kubernetes Dashboard'" "${fixture}/output"
    fi
    if grep -E 'kubernetes-dashboard|dash\.example\.com|\[DRY_RUN\] helm' "${fixture}/output"; then return 1; fi
    [[ ! -s "${STUB_LOG}" && "$(cat "${password_file}")" == 'admin:stub-hash' ]]
  done
}

http01=(CADDY_CERT_MODE=http01 'CADDY_HTTP01_HOSTS=kube.example.com app.example.com')
writes wildcard ACME_EMAIL=ops@example.com dns --base-domain example.com
writes wildcard EDGE_PROXY=caddy ACME_EMAIL=ops@example.com BASE_DOMAIN=example.com bootstrap
writes none bootstrap
writes none SERVER_URL=https://192.0.2.1:6443 TOKEN=stub join
writes http01 EDGE_PROXY=caddy "${http01[@]}" bootstrap
writes http01 dns --type edge-http --domains 'kube.example.com,app.example.com'
grep -q 'Remove an installed Kubernetes Dashboard' docs/cli-contract.md

# These forms of `dns` write no new Caddyfile and print no warning.
netcup DASH_ENABLE=true dns --show --format csv
[[ "$(cat "${fixture}/output")" == 'kube.example.com,app.example.com' ]]
netcup DASH_ENABLE=true dns --type edge-http --add-domains new.example.com
[[ "$(warnings)" == 0 ]]
DASH_ENABLE=true ./bin/netcup-kube dns --help > "${fixture}/output" 2>&1
if grep -i dash "${fixture}/output"; then exit 1; fi

# snapshot: content, mode, owner, inode and times. The times of the directory show temporary files too.
snapshot() {
  stat -c '%n %a %u:%g %i %y %z' /etc/caddy /etc/caddy/*
  sha256sum /etc/caddy/*
}

# refuses <text> <arguments...>: ends with the message before any change, without the dry run.
refuses() {
  local text="$1" before
  shift
  before="$(snapshot)"
  if netcup DRY_RUN=false CONFIRM=true DASH_ENABLE=true DASH_HOST=dash.example.com BASE_DOMAIN=example.com "$@"; then
    echo "Error: accepted $*" >&2
    return 1
  fi
  if ! grep -qF -- "${text}" "${fixture}/output"; then
    echo "Error: refusal of $* lacks '${text}': $(cat "${fixture}/output")" >&2
    return 1
  fi
  [[ "$(snapshot)" == "${before}" && ! -s "${STUB_LOG}" ]]
}

refuses '--domains is required for --type edge-http' dns --type edge-http
for option in --dash-host --dash-host=dash.example.com; do
  refuses 'Name the host in --domains' dns "${option}" dash.example.com
  refuses 'Name the host in --domains' dns --type edge-http --domains app.example.com "${option}"
  refuses 'Name the host in --domains' dns --type edge-http --add-domains new.example.com "${option}"
done
refuses 'unknown recipe: dashboard' install dashboard

# Bootstrap derives no host from DASH_HOST or BASE_DOMAIN.
before="$(snapshot)"
if netcup EDGE_PROXY=caddy CADDY_CERT_MODE=http01 BASE_DOMAIN=example.com DASH_HOST=dash.example.com bootstrap; then exit 1; fi
grep -q 'CADDY_CERT_MODE=http01 requires CADDY_HTTP01_HOSTS' "${fixture}/output"
[[ "$(snapshot)" == "${before}" ]]

echo "  ✓ the dashboard is gone, and the Caddyfile for the other settings is unchanged"

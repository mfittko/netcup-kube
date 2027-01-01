#!/usr/bin/env bash
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

# Install dependencies, but allow ca-certificates to fail due to Docker limitation
apt-get update -y
if ! apt-get install -y --no-install-recommends \
  ca-certificates curl iproute2 iptables kmod util-linux procps gnupg lsb-release sed tar coreutils jq nftables; then
  echo "Warning: Some packages may have failed to install (ca-certificates issue in Docker)" >&2
  # Verify critical packages are available
  for cmd in curl ip iptables jq; do
    if ! command -v "$cmd" &> /dev/null; then
      echo "Error: Critical command '$cmd' not found" >&2
      exit 1
    fi
  done
fi

cd /workspace

export DRY_RUN=true
export DRY_RUN_WRITE_FILES=true
export ENABLE_UFW=false
export EDGE_PROXY=none

echo "==== Testing helper scripts ===="
# Local helper sanity: ensure ssh command works
./bin/netcup-kube ssh --help > /dev/null
echo "  ✓ netcup-kube ssh --help"

# Recipe installer sanity check
./bin/netcup-kube install --help > /dev/null
echo "  ✓ netcup-kube install --help"
bash tests/integration/llm-proxy-secret.sh
bash tests/integration/postgres.sh
bash tests/integration/recipe-kubeconfig.sh
bash tests/integration/recipe-dry-run.sh
bash tests/integration/printed-kubectl.sh
bash tests/integration/caddy-add-domains.sh
bash tests/integration/dashboard-removed.sh

# metoro --client-service is interpolated into OTTL/YAML; unsafe values must be refused
# before any kubectl/helm call (the guard runs right after argument parsing).
for bad in 'a"b' $'a\nb' 'a b' '--uninstall' '-h' '--namespace'; do
  # Match the guard's own message: a later kubectl/helm failure must not count as a pass.
  out="$(DRY_RUN=false METORO_BEARER_TOKEN=dummy bash scripts/recipes/metoro/install.sh --client-service "$bad" 2>&1 || true)"
  if [[ "$out" != *"Invalid --client-service"* ]]; then
    echo "Error: metoro recipe accepted unsafe --client-service value" >&2
    exit 1
  fi
done
# Safe values pass the guard; without a token the run stops at the token check, before any call.
for good in 'my-svc' 'svc.v1:8080'; do
  out="$(DRY_RUN=false METORO_BEARER_TOKEN="" bash scripts/recipes/metoro/install.sh --client-service "$good" 2>&1 || true)"
  if [[ "$out" != *"Metoro token is required"* ]]; then
    echo "Error: metoro recipe refused safe --client-service value $good" >&2
    exit 1
  fi
done
# An empty value (flag last, or --client-service=) is refused before the token check and any call.
for empty in '--client-service' '--client-service='; do
  out="$(DRY_RUN=false bash scripts/recipes/metoro/install.sh "$empty" 2>&1 || true)"
  if [[ "$out" != *"--client-service requires a value"* ]]; then
    echo "Error: metoro recipe accepted empty value for $empty" >&2
    exit 1
  fi
done
echo "  ✓ metoro --client-service validation"

# metoro render with stub helm/kubectl (no cluster): token on stdin only, default traces [batch].
stub_dir="$(mktemp -d)"
trap 'rm -rf "${stub_dir:?}"' EXIT
cat > "${stub_dir}/helm" << 'STUB'
#!/usr/bin/env bash
echo "$*" >> "${STUB_LOG}/helm.argv"
for a in "$@"; do [[ "$a" == "-" ]] && cat >> "${STUB_LOG}/helm.stdin"; done
exit 0
STUB
cat > "${stub_dir}/kubectl" << 'STUB'
#!/usr/bin/env bash
echo "$*" >> "${STUB_LOG}/kubectl.argv"
[[ "$*" == *"-f -"* ]] && cat >> "${STUB_LOG}/kubectl.stdin"
exit 0
STUB
chmod +x "${stub_dir}/helm" "${stub_dir}/kubectl"
sentinel="smoke-token-sentinel-$$"
DRY_RUN=false STUB_LOG="${stub_dir}" PATH="${stub_dir}:${PATH}" METORO_BEARER_TOKEN="${sentinel}" \
  bash scripts/recipes/metoro/install.sh > /dev/null 2>&1
if grep -q "${sentinel}" "${stub_dir}/helm.argv"; then
  echo "Error: metoro token appears in helm argv" >&2
  exit 1
fi
if ! grep -q "${sentinel}" "${stub_dir}/helm.stdin"; then
  echo "Error: metoro token missing from helm stdin values" >&2
  exit 1
fi
if ! grep -q "processors: \[batch\]$" <(grep -A2 "traces:" "${stub_dir}/kubectl.stdin"); then
  echo "Error: metoro default trace pipeline is not [batch]" >&2
  exit 1
fi
DRY_RUN=false STUB_LOG="${stub_dir}" PATH="${stub_dir}:${PATH}" METORO_BEARER_TOKEN="${sentinel}" \
  bash scripts/recipes/metoro/install.sh --client-service /k8s/openclaw/openclaw > /dev/null 2>&1
rm -rf "${stub_dir:?}"
echo "  ✓ metoro render (token on stdin, default traces [batch])"

# gha-runners input validation, ownership guard and token handling (stub helm/kubectl, DRY_RUN).
# Its FAIL lines go to stdout, so the output stays visible.
bash scripts/recipes/gha-runners/test.sh

# market-signals access boundary, secret handling, updates, recovery and refusals (stub kubectl, git and curl).
bash scripts/recipes/market-signals/test.sh

# cloudroom manifests, secret handling, recovery and refusals (stub kubectl).
bash scripts/recipes/cloudroom/test.sh

# claude-pod manifests, startup probe, separate installs and refusals (stub kubectl).
bash scripts/recipes/claude-pod/test.sh

# stalwart manifests, secret handling, printed Caddy command, refusals and backup scripts (stub kubectl, rclone and netcup-kube).
bash scripts/recipes/stalwart/test.sh

# cluster-backup manifests, refusals and uninstall (stub kubectl). CI runs the parts that need Docker in its own step.
bash scripts/recipes/cluster-backup/test.sh

# kube-prometheus-stack alert email: values, secret handling, refusals and the printed test command (stub kubectl and helm).
bash scripts/recipes/kube-prometheus-stack/test.sh

# watch manifests, rights, CoreDNS key, uninstall and refusals (stub kubectl).
bash scripts/recipes/watch/test.sh

# cloudroom image pins: version selection, refusals and the pull request (stub gh, git, curl and docker).
bash tests/integration/cloudroom-pins.sh
bash tests/integration/dependency-pins.sh

echo "==== Testing command help ===="
# netcup-kube subcommand help should not require interactivity.
./bin/netcup-kube dns --help > /dev/null
./bin/netcup-kube dns --type edge-http --help > /dev/null

echo "==== Testing validation command ===="
# Test validation command with text output
./bin/netcup-kube validate
echo "✓ Validation passed (text output)"

# Test validation command with JSON output
output=$(./bin/netcup-kube validate --output json)
if ! echo "$output" | jq -e '.valid == true' > /dev/null; then
  echo "Error: Expected valid=true in JSON output, got: $output" >&2
  exit 1
fi
echo "✓ Validation passed (JSON output)"

# Test validation with invalid IP
output=$(NODE_IP=999.999.999.999 ./bin/netcup-kube validate --output json 2>&1 || true)
if echo "$output" | jq -e '.valid == false' > /dev/null; then
  echo "✓ Validation correctly caught invalid IP"
else
  echo "Error: Validation should have caught invalid IP" >&2
  echo "Output: $output" >&2
  exit 1
fi

# Test validation with invalid IP in JSON mode - detailed check
if echo "$output" | jq -e '.valid == false and .errors[0].field == "NODE_IP"' > /dev/null; then
  echo "✓ Validation correctly reported invalid IP in JSON"
else
  echo "Error: Expected validation error in JSON, got: $output" >&2
  exit 1
fi

# Test join mode validation (missing required fields)
output=$(MODE=join ./bin/netcup-kube validate 2>&1 || true)
if echo "$output" | grep -q "SERVER_URL"; then
  echo "✓ Validation correctly requires SERVER_URL for join mode"
else
  echo "Error: Validation should have required SERVER_URL for join mode" >&2
  echo "Output: $output" >&2
  exit 1
fi

# Test VLAN NAT validation (missing required fields)
output=$(ENABLE_VLAN_NAT=true ./bin/netcup-kube validate 2>&1 || true)
if echo "$output" | grep -q "PRIVATE_CIDR"; then
  echo "✓ Validation correctly requires PRIVATE_CIDR when ENABLE_VLAN_NAT=true"
else
  echo "Error: Validation should have required PRIVATE_CIDR" >&2
  echo "Output: $output" >&2
  exit 1
fi

echo "==== Testing bootstrap path ===="
# Bootstrap path
./bin/netcup-kube bootstrap

echo "==== Testing join path ===="
# Join path (requires dummy server/token but DRY_RUN avoids real calls)
MODE=join SERVER_URL=https://1.2.3.4:6443 TOKEN=dummytoken ./bin/netcup-kube join

echo "==== Testing join refusal on a host with a k3s server unit ===="
# A stub systemctl for k3s: is-enabled prints STUB_UNIT_FILE_STATE and exits 0 for the states
# systemd reports that way (static included); is-active succeeds when STUB_ACTIVE=true.
# --env-file /dev/null keeps a local config/netcup-kube.env from changing DRY_RUN or PATH.
systemctl_dir="$(mktemp -d)"
cat > "${systemctl_dir}/systemctl" << 'STUB'
#!/usr/bin/env bash
[[ "${@: -1}" == "k3s" ]] || exit 1
state="${STUB_UNIT_FILE_STATE:-disabled}"
case "$1" in
  is-enabled) echo "$state" && [[ "$state" =~ ^(enabled|enabled-runtime|static)$ ]] ;;
  is-active) [[ "${STUB_ACTIVE:-false}" == "true" ]] ;;
  *) exit 1 ;;
esac
STUB
chmod +x "${systemctl_dir}/systemctl"
for stub in STUB_UNIT_FILE_STATE=enabled STUB_UNIT_FILE_STATE=enabled-runtime STUB_ACTIVE=true; do
  if output=$(env "${stub}" PATH="${systemctl_dir}:${PATH}" \
    MODE=join SERVER_URL=https://1.2.3.4:6443 TOKEN=dummytoken ./bin/netcup-kube join --env-file /dev/null 2>&1); then
    echo "Error: join should refuse when k3s.service has ${stub}" >&2
    exit 1
  fi
  if [[ "$output" != *"systemctl disable --now k3s"* || "$output" == *"[DRY_RUN]"* ]]; then
    echo "Error: join refusal (${stub}) lacks the cleanup command or ran a step first" >&2
    echo "Output: $output" >&2
    exit 1
  fi
  echo "  ✓ join refuses when k3s.service has ${stub}"
done
for state in disabled static; do
  STUB_UNIT_FILE_STATE="${state}" PATH="${systemctl_dir}:${PATH}" \
    MODE=join SERVER_URL=https://1.2.3.4:6443 TOKEN=dummytoken ./bin/netcup-kube join --env-file /dev/null > /dev/null
  echo "  ✓ join passes when k3s.service is ${state} and inactive"
done
STUB_UNIT_FILE_STATE=enabled PATH="${systemctl_dir}:${PATH}" ./bin/netcup-kube bootstrap --env-file /dev/null > /dev/null
echo "  ✓ bootstrap runs when k3s.service is enabled"
rm -rf "${systemctl_dir:?}"

echo ""
echo "==== All smoke tests passed! ===="

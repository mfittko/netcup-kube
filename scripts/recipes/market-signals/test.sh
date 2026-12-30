#!/usr/bin/env bash
# Offline checks of the market-signals recipe. Stubs of kubectl, git and curl keep the cluster state in files.
# Nothing reaches a cluster. tests/integration/smoke.sh runs it in CI.
# With REAL_BASE=true, it only checks the values against the real base files. This loads them from GitHub with the real
# git and renders them with the real "kubectl kustomize". All other calls stay stubs.
# Usage: [REAL_BASE=true] scripts/recipes/market-signals/test.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL="${SCRIPT_DIR}/install.sh"
PIN="$(sed -n 's/^MARKET_SIGNALS_VERSION=//p' "${SCRIPT_DIR}/../recipes.conf")"
OLD=1111111111111111111111111111111111111111
NEW=2222222222222222222222222222222222222222
TMP="$(mktemp -d)"
trap 'command rm -f -r "${TMP}"' EXIT

REAL_GIT="" REAL_KUBECTL=""
if [[ "${REAL_BASE:-false}" == "true" ]]; then
  REAL_GIT="$(command -v git)"
  REAL_KUBECTL="$(command -v kubectl)"
fi
export REAL_GIT REAL_KUBECTL

mkdir -p "${TMP}/bin"
# Each object is one file: ${STATE}/<kind>-<name>. A claim holds its node, a deployment its image. Every call goes to
# ${CALLS}. Every write, backup and wait goes to ${WRITES}.
# STUB_FAIL makes the calls fail that contain this text. STUB_FAIL_WRITE does the same for one object.
# STUB_NAMESPACE is the only namespace that is accepted. STUB_ANCESTOR is the exit code of the ancestor check.
# STUB_HOST is the host name that Tailscale reports. STUB_KUBECONFIG is the only KUBECONFIG that is accepted.
cat > "${TMP}/bin/kubectl" << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
name="${0##*/}"
printf '%s\n' "${name} $*" >> "${CALLS}"
if [[ -n "${STUB_FAIL:-}" && "${name} $*" == *"${STUB_FAIL}"* ]]; then
  echo "stub: failure" >&2
  exit 1
fi
if [[ "${name}" == git ]]; then
  if [[ -n "${REAL_GIT}" ]]; then exec "${REAL_GIT}" "$@"; fi
  case "$*" in
    "init -q "*) ;;
    "-C "*" fetch -q --filter=tree:0 https://github.com/mfittko/market-signals "*) ;;
    "-C "*" checkout -q "*" -- platform/deploy/base") mkdir -p "$2/platform/deploy/base" ;;
    "-C "*" merge-base --is-ancestor "*) exit "${STUB_ANCESTOR:-0}" ;;
    *) exit 1 ;;
  esac
  exit 0
fi
if [[ "${name}" == curl ]]; then
  case "$*" in
    *"https://ghcr.io/token?"*) echo '{"token":"anonymous"}' ;;
    *"Bearer anonymous"*"https://ghcr.io/v2/mfittko/market-signals/manifests/"*) ;;
    *) exit 1 ;;
  esac
  exit 0
fi
[[ "${KUBECONFIG}" == "${STUB_KUBECONFIG:-${STATE%/state}/kubeconfig}" ]] || exit 1
ns=""
if [[ "$1" == -n ]]; then
  ns="$2"
  shift 2
fi
case "$*" in
  "config "* | "get node "* | "create "* | "kustomize "* | "apply "* | "replace "* | "delete "*) ;;
  *) [[ "${ns}" == "${STUB_NAMESPACE:-market-signals}" ]] ;;
esac
case "$*" in
  "config current-context") echo "my context" ;;
  "create namespace "*" --dry-run=client -o yaml") printf 'kind: Namespace\nmetadata:\n  name: %s\n' "$3" ;;
  "get secret "*" -o name --ignore-not-found" | "get node "*" -o name --ignore-not-found")
    if [[ -e "${STATE}/$2-$3" ]]; then echo "$2/$3"; fi
    ;;
  "get pvc "*" -o jsonpath={.metadata.name} "*" --ignore-not-found" | "get deployment "*" -o jsonpath={.metadata.name} "*" --ignore-not-found")
    if [[ -e "${STATE}/$2-$3" ]]; then echo "$3 $(cat "${STATE}/$2-$3")"; fi
    ;;
  "kustomize "*)
    [[ -d "$2/platform/deploy/base" ]]
    cp "$2/kustomization.yaml" "${STATE}/kustomization"
    if [[ -n "${REAL_KUBECTL}" ]]; then
      "${REAL_KUBECTL}" "$@" | tee "${STATE}/copy"
    else
      printf 'kind: %s\nmetadata:\n  name: market-signals%s\n---\n' ConfigMap -hash PersistentVolumeClaim -db \
        PersistentVolumeClaim -backup Deployment "" Service ""
      sed -n 's/^    newTag: "\(.*\)"$/# image: ghcr.io\/mfittko\/market-signals:\1/p' "$2/kustomization.yaml"
    fi
    ;;
  "create -f -" | "replace -f -" | "apply -f -")
    cat > "${STATE}/stdin"
    for object in $(awk '/^kind: /{kind=$2} /^  name: /{print tolower(kind) "-" $2}' "${STATE}/stdin"); do
      if [[ "${object}" == "${STUB_FAIL_WRITE:-}" ]]; then exit 1; fi
      echo "$1 ${object}" >> "${WRITES}"
      case "$1 ${object}" in
        "create secret-"*)
          [[ ! -e "${STATE}/${object}" ]]
          cp "${STATE}/stdin" "${STATE}/${object}"
          ;;
        "replace secret-"*) cp "${STATE}/stdin" "${STATE}/${object}" ;;
        "apply persistentvolumeclaim-"*)
          claim="${STATE}/pvc-${object#*-}"
          [[ -e "${claim}" ]] || echo "${STUB_SCHEDULED_NODE:-}" > "${claim}"
          ;;
        "apply deployment-market-signals") sed -n 's/.*image: //p' "${STATE}/stdin" | head -n 1 > "${STATE}/${object}" ;;
        "apply deployment-market-signals-tailscale") cp "${STATE}/stdin" "${STATE}/tailscale" ;;
      esac
    done
    ;;
  "exec deployment/market-signals -c backup -- /app/platform/scripts/backup.sh /backup")
    echo "backup" >> "${WRITES}"
    echo "backup written to /backup/20260102-030405 (1M)"
    ;;
  "exec deployment/market-signals-tailscale -- tailscale --socket=/tmp/tailscaled.sock serve status --json")
    host="${STUB_HOST-market-signals.example.ts.net}"
    if [[ -z "${host}" ]]; then
      echo "{}"
    else
      printf '{\n  "TCP": {\n    "443": {\n      "HTTPS": true\n    }\n  },\n  "Web": {\n    "%s:443": {\n      "Handlers": {}\n    }\n  }\n}\n' "${host}"
    fi
    ;;
  "rollout status deployment/"*" --timeout="*) echo "wait $3" >> "${WRITES}" ;;
  "rollout restart deployment/"*) echo "restart $3" >> "${WRITES}" ;;
  "delete --ignore-not-found=true "*)
    echo "$*" >> "${WRITES}"
    if [[ "$*" == *" deployment/market-signals "* ]]; then command rm -f "${STATE}/deployment-market-signals"; fi
    if [[ "$2 $3" == "--ignore-not-found=true configmap" && "$4" == -l ]]; then
      for object in "${STATE}"/configmap-*; do
        if grep -Fq "${5/=/: }" "${object}"; then command rm -f "${object}"; fi
      done
    fi
    ;;
  *)
    echo "stub: unexpected call: $*" >&2
    exit 1
    ;;
esac
EOF
chmod +x "${TMP}/bin/kubectl"
cp "${TMP}/bin/kubectl" "${TMP}/bin/git"
cp "${TMP}/bin/kubectl" "${TMP}/bin/curl"
: > "${TMP}/kubeconfig"

AUTHKEY="tskey-auth-canary1-fixture"
AUTHKEY2="tskey-auth-canary2-fixture"
export PATH="${TMP}/bin:${PATH}" KUBECONFIG="${TMP}/kubeconfig"
export STATE="${TMP}/state" CALLS="${TMP}/calls" WRITES="${TMP}/writes"
unset DRY_RUN CONFIRM TS_AUTHKEY STUB_FAIL STUB_FAIL_WRITE STUB_NAMESPACE STUB_SCHEDULED_NODE STUB_ANCESTOR STUB_HOST \
  STUB_KUBECONFIG NETCUP_KUBE_CONFIG_SOURCE

# Without a controlling terminal, the uninstall cannot wait for input. macOS has no setsid.
if command -v setsid > /dev/null; then
  NOTTY=(setsid -w)
else
  NOTTY=(perl -MPOSIX -e 'POSIX::setsid() >= 0 or die "setsid: $!\n"; exec @ARGV or die "exec: $!\n"' --)
fi

fails=0
OUT=""
fail() {
  echo "FAIL: $*"
  echo "${OUT}" | tail -n 3
  fails=$((fails + 1))
}
b64() { printf '%s' "$1" | base64 | tr -d '\n'; }
# stored <key>: the clear value in the Secret of the copy.
stored() { sed -n "s/^  $1: //p" "${STATE}/secret-market-signals" | base64 -d; }

# reset: an empty cluster with two nodes.
reset() {
  command rm -f -r "${STATE}"
  mkdir -p "${STATE}"
  : > "${STATE}/node-node-a"
  : > "${STATE}/node-node-b"
}
# check_no_secret <label> <text>: the secrets must be absent in clear and in base64.
check_no_secret() {
  local key value secrets=("${AUTHKEY}" "${AUTHKEY2}")
  if [[ -e "${STATE}/secret-market-signals" ]]; then
    for key in MS_LOGIN MS_WORKER_TOKEN MS_INGEST_TOKEN MS_OPERATOR_TOKEN; do secrets+=("$(stored "${key}")"); done
    secrets+=("$(stored MS_LOGIN | cut -d : -f 2)")
  fi
  for value in "${secrets[@]}"; do
    if [[ "$2" == *"${value}"* || "$2" == *"$(b64 "${value}")"* ]]; then fail "a secret appears in $1"; fi
  done
}
# expect <0|1> <expected output substring or ""> -- <install.sh args...>
expect() {
  local want_rc="$1" want_text="$2" rc=0
  shift 3
  : > "${WRITES}"
  : > "${CALLS}"
  OUT="$("${NOTTY[@]}" "${INSTALL}" "$@" < /dev/null 2>&1)" || rc=$?
  if [[ "${rc}" != "${want_rc}" || "${OUT}" != *"${want_text}"* ]]; then
    fail "(rc=${rc}, want ${want_rc} '${want_text}'): $*"
  fi
  check_no_secret "the output" "${OUT}"
  check_no_secret "the arguments" "$(cat "${CALLS}")"
}
# refuse <expected output substring> -- <install.sh args...>: the run fails before any write, backup or wait.
refuse() {
  expect 1 "$@"
  if [[ -s "${WRITES}" ]]; then fail "wrote before the refusal: $(cat "${WRITES}")"; fi
}
expect_writes() {
  if [[ "$(cat "${WRITES}")" != "$1" ]]; then fail "expected the writes '$1', got '$(cat "${WRITES}")'"; fi
}
out_has() {
  local text
  for text in "$@"; do [[ "${OUT}" == *"${text}"* ]] || fail "the output lacks: ${text}"; done
}
# file_has <file in the state> <line part>...
file_has() {
  local file="$1" text
  shift
  for text in "$@"; do grep -Fq -- "${text}" "${STATE}/${file}" || fail "${file} lacks: ${text}"; done
}
namespace_write="apply namespace-market-signals"
tailscale_writes="apply configmap-market-signals-serve
apply networkpolicy-market-signals
apply persistentvolumeclaim-market-signals-tailscale
apply deployment-market-signals-tailscale"
tailscale_ready="${tailscale_writes}
wait deployment/market-signals-tailscale"
copy_writes="apply configmap-market-signals-hash
apply persistentvolumeclaim-market-signals-db
apply persistentvolumeclaim-market-signals-backup
apply deployment-market-signals
apply service-market-signals
wait deployment/market-signals"
rerun_writes="${namespace_write}
${tailscale_ready}
${copy_writes}"
finish() {
  if ((fails > 0)); then
    echo "${fails} check(s) failed"
    exit 1
  fi
  echo "market-signals: all checks passed$1"
  exit 0
}

reset
if [[ "${REAL_BASE:-false}" == "true" ]]; then
  # An inherited GIT_DIR must not lead to another repository.
  GIT_DIR="${TMP}/other" STUB_NAMESPACE=signals-2 TS_AUTHKEY="${AUTHKEY}" expect 0 "is ready" -- --namespace signals-2 --node node-a
  file_has copy "MS_ALLOWED_ORIGINS: market-signals.example.ts.net,127.0.0.1:3100" "TZ: Europe/Berlin" \
    "app.kubernetes.io/managed-by: netcup-kube"
  [[ "$(sed -n 's/^kind: //p' "${STATE}/copy" | sort | tr '\n' ' ')" == "ConfigMap Deployment PersistentVolumeClaim PersistentVolumeClaim Service " ]] ||
    fail "unexpected kinds"
  [[ "$(grep -c '^  namespace: signals-2$' "${STATE}/copy")" == 5 ]] || fail "an object is not in the namespace"
  [[ "$(sed -n 's/^ *\(- \)\{0,1\}image: //p' "${STATE}/copy" | sort | uniq -c | xargs)" == "4 ghcr.io/mfittko/market-signals:${PIN}" ]] ||
    fail "unexpected images"
  [[ "$(awk '/^      (containers|initContainers):$/{on=1; next} /^      [a-zA-Z]/{on=0} on && /^        name: /{print $2}' "${STATE}/copy" | xargs)" == "api worker console backup" ]] ||
    fail "unexpected containers in the pod of the copy"
  [[ "$(grep -A 3 'matchFields:' "${STATE}/copy" | xargs)" == "- matchFields: - key: metadata.name operator: In values:" ]] || fail "no node selection"
  [[ "$(grep -A 4 'matchFields:' "${STATE}/copy" | tail -n 1 | xargs)" == "- node-a" ]] || fail "the wrong node"
  [[ "$(grep -c '^  progressDeadlineSeconds: 3600$' "${STATE}/copy")" == 1 ]] || fail "the copy lacks the progress deadline"
  # The parts of the base files that the recipe uses by name.
  file_has copy "app: market-signals" "claimName: market-signals-db" "type: Recreate" "port: 3000"
  finish " with the real base files"
fi

expect 0 "Usage:" -- --help
expect 1 "Unknown argument: --host" -- --host example.test
[[ "${PIN}" =~ ^[0-9a-f]{40}$ ]] || fail "the pin is not a full commit"

# Option values. An unsafe value refuses before any call.
export TS_AUTHKEY="${AUTHKEY}"
for option in "--namespace|a lowercase DNS label" "--version|a full commit of 40" "--node|a lowercase node name"; do
  for value in $'x"\ny' "a b" "-x" "" main "${PIN:0:12}" "${PIN}0" "$(tr a-f A-F <<< "${PIN}")"; do
    # Some of the values are a valid name.
    if [[ "${option}" != --version* && "${value}" =~ ^[0-9a-z]+$ ]]; then continue; fi
    refuse "${option%%|*} must be ${option#*|}" -- "${option%%|*}" "${value}"
    [[ ! -s "${CALLS}" ]] || fail "a call before the refusal of ${option%%|*}"
  done
done
unset TS_AUTHKEY
refuse "Set TS_AUTHKEY or pass --ts-authkey-file" --
# An operator can pass the key by mistake. "expect" checks that the message does not repeat it.
refuse "--ts-authkey-file must name a readable file" -- --ts-authkey-file "${AUTHKEY}"
: > "${TMP}/empty"
refuse "Tailscale auth key file is empty" -- --ts-authkey-file "${TMP}/empty"

# First install, with the pin and with --version.
# expect_version <commit>: the base files, the image check and the image tag use this commit.
expect_version() {
  local call
  for call in "fetch -q --filter=tree:0 https://github.com/mfittko/market-signals $1" "checkout -q $1 -- platform/deploy/base" \
    "https://ghcr.io/v2/mfittko/market-signals/manifests/$1"; do
    [[ "$(grep -Fc -- "${call}" "${CALLS}")" == 1 ]] || fail "not one call: ${call}"
  done
  file_has kustomization "newTag: \"$1\""
}
deadline_patch='"path": "/spec/progressDeadlineSeconds", "value": 3600'
printf '%s\n' "${AUTHKEY}" > "${TMP}/authkey"
for version in "${NEW}" "${PIN}"; do
  reset
  args=(--ts-authkey-file "${TMP}/authkey")
  if [[ "${version}" != "${PIN}" ]]; then args+=("--version=${version}"); fi
  expect 0 "Market Signals is ready" -- "${args[@]}"
  expect_writes "${namespace_write}
create secret-market-signals
create secret-market-signals-tailscale
${tailscale_ready}
${copy_writes}"
  expect_version "${version}"
done
target="--kubeconfig ${TMP}/kubeconfig --context my\\ context"
out_has "https://market-signals.example.ts.net" \
  "  kubectl ${target} -n market-signals get secret market-signals -o jsonpath='{.data.MS_LOGIN}' | base64 -d" \
  "  netcup-kube app secret market-signals login ${target} --namespace market-signals"
file_has kustomization "- MS_ALLOWED_ORIGINS=market-signals.example.ts.net,127.0.0.1:3100" "- TZ=Europe/Berlin" \
  'namespace: "market-signals"' "options: {labels: {app.kubernetes.io/managed-by: netcup-kube}}" "${deadline_patch}"
if grep -q 'matchFields\|__[A-Z]' "${STATE}/kustomization" "${STATE}/tailscale"; then fail "a node selection without --node, or an open placeholder"; fi
file_has secret-market-signals-tailscale "  TS_AUTHKEY: $(b64 "${AUTHKEY}")"
[[ "$(stored MS_LOGIN)" =~ ^owner:[0-9a-f]{32}$ ]] || fail "unexpected form of the login"
[[ "$(for key in WORKER INGEST OPERATOR; do stored "MS_${key}_TOKEN" && echo; done | sort -u | grep -Ecx '[0-9a-f]{64}')" == 3 ]] ||
  fail "the tokens are not three different values"

# Access boundary.
[[ "$(sed -n 's/^kind: //p' "${STATE}/tailscale" | xargs)" == "ConfigMap NetworkPolicy PersistentVolumeClaim Deployment" ]] ||
  fail "unexpected kinds, for example an Ingress"
# shellcheck disable=SC2016 # Tailscale replaces the variable.
[[ "$(awk '/^---$/{on=0} /^  serve.json/{on=1; next} on' "${STATE}/tailscale" | tr -d ' \n')" == '{"TCP":{"443":{"HTTPS":true}},"Web":{"${TS_CERT_DOMAIN}:443":{"Handlers":{"/":{"Proxy":"http://market-signals:3000"}}}}}' ]] ||
  fail "unexpected serve config"
[[ "$(awk '/^kind: NetworkPolicy$/{on=1} /^---$/{on=0} on' "${STATE}/tailscale")" == 'kind: NetworkPolicy
metadata:
  name: market-signals
  namespace: "market-signals"
spec:
  podSelector:
    matchLabels:
      app: market-signals
  policyTypes: [Ingress]
  ingress:
    - from:
        - podSelector:
            matchLabels:
              app: market-signals-tailscale
      ports:
        - {protocol: TCP, port: 3000}' ]] || fail "unexpected network policy"
deployment="$(awk '/^kind: Deployment$/{on=1} on' "${STATE}/tailscale")"
[[ "$(sed -n 's/^        - name: //p' <<< "${deployment}" | xargs)" == "tailscale state serve authkey" ]] || fail "unexpected containers or volumes"
[[ "$(grep -c '^        app: market-signals-tailscale$' <<< "${deployment}")" == 1 ]] || fail "the pod lacks the label of the network policy"
if grep -Eiq '127\.0\.0|localhost|SOCKS|HTTP_PROXY|METRICS|DEBUG|EXTRA_ARGS|DEST_IP|funnel|privileged:|hostNetwork|add:' <<< "${deployment}"; then
  fail "a listener on loopback or a forbidden setting"
fi
[[ "${deployment}" == *$'\n  progressDeadlineSeconds: 3600\n'* ]] || fail "the Tailscale deployment lacks the progress deadline"
# setting <name> <value line>: one environment variable of the Tailscale container.
setting() { [[ "${deployment}" == *"- name: $1"$'\n'"              value: $2"$'\n'* ]] || fail "$1 is not $2"; }
# shellcheck disable=SC2016 # Kubernetes replaces the variable.
setting TS_LOCAL_ADDR_PORT '"$(POD_IP):9002"'
setting TS_AUTHKEY file:/etc/market-signals-auth/TS_AUTHKEY
setting TS_AUTH_ONCE '"true"'
setting TS_USERSPACE '"true"'
setting TS_KUBE_SECRET '""'
setting TS_HOSTNAME '"market-signals"'
for text in "fieldPath: status.podIP" "automountServiceAccountToken: false" "runAsNonRoot: true" "allowPrivilegeEscalation: false" 'drop: ["ALL"]'; do
  [[ "${deployment}" == *"${text}"* ]] || fail "the Tailscale pod lacks: ${text}"
done

# A rerun keeps the login and makes no backup for the same version.
login="$(cat "${STATE}/secret-market-signals")"
STUB_HOST=market-signals-1.example.ts.net expect 0 "https://market-signals-1.example.ts.net" --
expect_writes "${rerun_writes}"
file_has kustomization "- MS_ALLOWED_ORIGINS=market-signals-1.example.ts.net,127.0.0.1:3100"
TS_AUTHKEY=" ${AUTHKEY2}"$'\n' expect 0 "" --
expect_writes "${namespace_write}
replace secret-market-signals-tailscale
${tailscale_writes}
restart deployment/market-signals-tailscale
wait deployment/market-signals-tailscale
${copy_writes}"
file_has secret-market-signals-tailscale "  TS_AUTHKEY: $(b64 "${AUTHKEY2}")"

# The app command accepts one kubeconfig file, so a path list prints only the kubectl command.
list="${TMP}/first:${TMP}/kubeconfig"
KUBECONFIG="${list}" STUB_KUBECONFIG="${list}" \
  expect 0 "  KUBECONFIG=${list} kubectl --context my\\ context -n market-signals get secret market-signals " --
[[ "${OUT}" != *"app secret"* ]] || fail "an app command for a path list"

# Tailscale gives no address: the copy does not change.
for failure in "|Turn on MagicDNS and HTTPS certificates" "serve status|Run the install again" \
  "status deployment/market-signals-tailscale|with a new auth key"; do
  STUB_HOST="" STUB_FAIL="${failure%%|*}" expect 1 "${failure#*|}" --
  if grep -q 'deployment-market-signals$\|-hash$' "${WRITES}"; then fail "the copy changed after: ${failure}"; fi
done

# A failed read never leads to a new secret.
for read in "get secret market-signals " "get secret market-signals-tailscale" "get pvc market-signals-db" \
  "get deployment market-signals" "get node node-a"; do
  STUB_FAIL="${read}" TS_AUTHKEY="${AUTHKEY}" refuse "Restore the cluster access and rerun" -- --node node-a
done
[[ "$(cat "${STATE}/secret-market-signals")" == "${login}" ]] || fail "a rerun changed the login or a token"

# Update.
# set_running <image tag>
set_running() { echo "ghcr.io/mfittko/market-signals:$1" > "${STATE}/deployment-market-signals"; }
set_running "${OLD}"
expect 0 "backup written to /backup/20260102-030405" -- --version "${NEW}"
expect_writes "backup
${rerun_writes}"
expect_version "${NEW}"
grep -Fq -- "merge-base --is-ancestor ${OLD} ${NEW}" "${CALLS}" || fail "the ancestor check has the wrong commits"
# Refusals before the first change: <running tag>|<exit code of the ancestor check>|<failing call>|<recovery>.
for case in \
  "${OLD}|1||follow \"Way back\"" "${OLD}|128||follow \"Way back\"" "latest|0||follow \"Way back\"" \
  "${OLD}|0|backup.sh|Repair the copy, then run the install again" \
  "${OLD}|0| fetch |Check the commit and the access to GitHub" "${OLD}|0| checkout |Check the commit and the access to GitHub" \
  "${OLD}|0|/manifests/|Wait until the CI run of this commit has published the image" \
  "${OLD}|0|ghcr.io/token|Wait until the CI run of this commit has published the image"; do
  IFS='|' read -r tag ancestor failure recovery <<< "${case}"
  set_running "${tag}"
  STUB_ANCESTOR="${ancestor}" STUB_FAIL="${failure}" refuse "${recovery}" -- --version "${NEW}"
  out_has "Nothing was changed"
  if [[ "${failure}" == backup.sh ]]; then
    out_has "--uninstall, and after it with --version ${NEW}" "older than seven days" "#copy-the-backups-to-another-place"
  fi
done
# An older checkout has an older pin. The refusal also applies without --version.
set_running "${NEW}"
STUB_ANCESTOR=1 refuse "Version ${PIN} does not follow the running version (${NEW})" --
# The copy does not get ready after an update.
set_running "${OLD}"
STUB_FAIL="status deployment/market-signals " expect 1 "backup written to /backup/20260102-030405" -- --version "${NEW}"
out_has "The previous version is ${OLD}" "after it with --version ${OLD}" "\"Way back\"" "logs deployment/market-signals -c api" \
  "logs deployment/market-signals -c backup"
# A rerun with the same version does not know the previous one, but it still names the way out.
STUB_FAIL="status deployment/market-signals " expect 1 "If an earlier run updated the copy to this version, follow \"Way back\"" -- --version "${NEW}"
expect_writes "${rerun_writes%$'\n'*}"
if [[ "${OUT}" == *"previous version"* ]]; then fail "a rerun names a previous version"; fi

# A missing command stops the run before the first call.
mkdir "${TMP}/tools"
for cmd in env bash dirname date tr cat sed tail base64 cut openssl setsid perl; do
  if path="$(command -v "${cmd}")"; then ln -s "${path}" "${TMP}/tools/${cmd}"; fi
done
ln -s "${TMP}/bin/kubectl" "${TMP}/bin/curl" "${TMP}/tools/"
PATH="${TMP}/tools" refuse "git is missing. Nothing was changed. Install git" --

# An interrupted first install completes with the same command and keeps the login: <failing write>|<rerun needs --version>.
export TS_AUTHKEY="${AUTHKEY}"
for case in "secret-market-signals-tailscale|" "configmap-market-signals-hash|" "deployment-market-signals|yes"; do
  reset
  STUB_FAIL_WRITE="${case%%|*}" expect 1 "" --
  login="$(cat "${STATE}/secret-market-signals")"
  args=()
  if [[ -n "${case#*|}" ]]; then
    refuse "After a first install that stopped early, use the version of that install (the default is ${PIN})" --
    args=(--version "${PIN}")
  fi
  expect 0 "Market Signals is ready" -- ${args[@]+"${args[@]}"}
  [[ "$(cat "${STATE}/secret-market-signals")" == "${login}" ]] || fail "the rerun changed the login: ${case}"
done
reset
STUB_FAIL="status deployment/market-signals " expect 1 "describe pod -l app=market-signals" --
out_has "run the install again with --version ${PIN}"
if [[ "${OUT}" == *"previous version"* ]]; then fail "a first install names a previous version"; fi

# A dry run writes nothing. It generates secrets, which must not appear.
# expect_dry_run <install.sh args...>
expect_dry_run() {
  DRY_RUN=true CONFIRM=true expect 0 "Dry run: nothing was changed" -- "$@"
  expect_writes ""
  out_has "[DRY_RUN]"
  if grep -Eq 'owner:|b3duZXI6|[0-9a-f]{64}|MS_[A-Z]*(TOKEN|LOGIN):' <<< "${OUT}$(cat "${CALLS}")"; then fail "the dry run prints a secret"; fi
}
reset
expect_dry_run
set_running "${OLD}"
expect_dry_run --version "${NEW}"
out_has "backup.sh /backup"
DRY_RUN=true STUB_ANCESTOR=1 refuse "does not follow the running version" -- --version "${NEW}"
expect_dry_run --uninstall

# Node selection.
reset
refuse "Node node-c does not exist" -- --node node-c
STUB_SCHEDULED_NODE=node-b STUB_NAMESPACE=signals-2 expect 0 "" -- --node=node-b --namespace=signals-2
out_has "  netcup-kube app secret market-signals login ${target} --namespace signals-2"
file_has kustomization '"key": "metadata.name", "operator": "In", "values": ["node-b"]' 'namespace: "signals-2"' "${deadline_patch}"
[[ "$(grep -c '^  namespace: "signals-2"$' "${STATE}/tailscale")" == 4 ]] || fail "a Tailscale part is not in the namespace"
file_has tailscale 'value: "signals-2"'
STUB_NAMESPACE=signals-2 refuse "Use --node node-b" -- --node node-a --namespace signals-2

# Uninstall, then a new install on the kept database.
reset
expect 0 "" --
login="$(cat "${STATE}/secret-market-signals")"
refuse "requires CONFIRM=true" -- --uninstall
# Two generated config maps with the label of the kustomization, the serve config, and one of another owner.
grep 'options: {labels:' "${STATE}/kustomization" | tee "${STATE}/configmap-market-signals-h1" > "${STATE}/configmap-market-signals-h2"
awk '/^---$/{exit} 1' "${STATE}/tailscale" > "${STATE}/configmap-market-signals-serve"
echo "labels: {}" > "${STATE}/configmap-other"
# Without the context, the printed commands could reach another cluster. The refusal comes before every other call.
STUB_FAIL="config current-context" CONFIRM=true refuse "Could not read the current context of ${TMP}/kubeconfig. Nothing was changed." -- --uninstall
[[ "$(cat "${CALLS}")" == "kubectl config current-context" ]] || fail "a call other than the context read before the refusal"
CONFIRM=true expect 0 "Deployed version: ${PIN}" -- --uninstall
[[ "$(echo "${STATE}"/configmap-*)" == "${STATE}/configmap-other" ]] || fail "the uninstall deletes the wrong config maps"
expect_writes "delete --ignore-not-found=true --cascade=foreground deployment/market-signals -n market-signals
delete --ignore-not-found=true deployment/market-signals-tailscale service/market-signals networkpolicy/market-signals -n market-signals
delete --ignore-not-found=true configmap -l app.kubernetes.io/managed-by=netcup-kube -n market-signals"
out_has "netcup-kube install market-signals --namespace market-signals --version ${PIN}" \
  "  kubectl --kubeconfig ${TMP}/kubeconfig --context my\\ context -n market-signals delete pvc/market-signals-db pvc/market-signals-backup pvc/market-signals-tailscale secret/market-signals secret/market-signals-tailscale" \
  "  kubectl --kubeconfig ${TMP}/kubeconfig --context my\\ context delete namespace market-signals"
# "netcup-kube install" sets the env file, and puts a kubeconfig first that is gone after the run.
list="${TMP}/private.json:${TMP}/a b/kubeconfig"
NETCUP_KUBE_CONFIG_SOURCE="${TMP}/a b/a.env" KUBECONFIG="${list}" STUB_KUBECONFIG="${list}" CONFIRM=true \
  expect 0 "netcup-kube install market-signals --namespace market-signals --env-file ${TMP}/a\\ b/a.env --version <commit>" -- --uninstall
out_has "  kubectl --kubeconfig ${TMP}/a\\ b/kubeconfig --context my\\ context -n market-signals delete pvc/market-signals-db" \
  "  kubectl --kubeconfig ${TMP}/a\\ b/kubeconfig --context my\\ context delete namespace market-signals"
[[ "${OUT}" != *"private.json"* ]] || fail "the uninstall prints the private kubeconfig"
unset TS_AUTHKEY
refuse "Use the version that the uninstall printed, or the version that made the restored backup" --
expect 0 "makes no backup" -- --version "${OLD}"
expect_writes "${rerun_writes}"
[[ "$(cat "${STATE}/secret-market-signals")" == "${login}" ]] || fail "the new install changed the login"

finish ""

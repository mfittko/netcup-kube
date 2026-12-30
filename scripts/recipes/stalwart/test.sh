#!/usr/bin/env bash
# Offline checks of the stalwart recipe with a stub kubectl that keeps the cluster state in files.
# The recipe prints a command of bin/netcup-kube and must not run it, because it changes a real server. This test
# therefore runs a temporary copy of scripts/ next to a stub that records calls. main.sh is a stub too, because the
# real binary runs it. tests/integration/smoke.sh runs this test in CI.
# Usage: scripts/recipes/stalwart/test.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP="$(mktemp -d)"
trap 'command rm -f -r "${TMP}"' EXIT

mkdir -p "${TMP}/bin" "${TMP}/repo/bin"
cp -R "${SCRIPT_DIR}/../.." "${TMP}/repo/scripts"
INSTALL="${TMP}/repo/scripts/recipes/stalwart/install.sh"

cat > "${TMP}/repo/bin/netcup-kube" << 'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${EDGE}"
EOF
cp "${TMP}/repo/bin/netcup-kube" "${TMP}/repo/scripts/main.sh"
# The recipe needs none of these commands.
for tool in ssh scp curl helm k3s; do
  # shellcheck disable=SC2016
  printf '#!/usr/bin/env bash\necho "%s $*" >> "${ESCAPES}"\nexit 1\n' "${tool}" > "${TMP}/bin/${tool}"
done

# Each object is one file: ${STATE}/<kind>-<name>. Every call goes to ${CALLS}, every write to ${WRITES}.
# STUB_FAIL makes the calls fail that contain this text.
# STUB_NAMESPACE is the only namespace that the namespaced reads accept (default: stalwart).
cat > "${TMP}/bin/kubectl" << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "${CALLS}"
[[ "${KUBECONFIG}" == "${STATE%/state}/kubeconfig" ]] || exit 1
if [[ -n "${STUB_FAIL:-}" && "$*" == *"${STUB_FAIL}"* ]]; then
  echo "stub: connection refused" >&2
  exit 1
fi
ns=""
if [[ "$1" == -n ]]; then
  ns="$2"
  shift 2
fi
case "$*" in
  "get secret "* | "get pvc "* | "rollout status "*)
    if [[ "${ns}" != "${STUB_NAMESPACE:-stalwart}" ]]; then
      echo "stub: wrong namespace '${ns}': $*" >&2
      exit 1
    fi
    ;;
esac
case "$*" in
  "create namespace "*" --dry-run=client -o yaml")
    printf 'kind: Namespace\nmetadata:\n  name: %s\n' "$3"
    ;;
  "get secret "*" -o name --ignore-not-found" | "get node "*" -o name --ignore-not-found")
    if [[ -e "${STATE}/$2-$3" ]]; then echo "$2/$3"; fi
    ;;
  "get pvc "*" -o jsonpath="*" --ignore-not-found")
    if [[ -e "${STATE}/pvc-$3" ]]; then cat "${STATE}/pvc-$3"; fi
    ;;
  "create -f -" | "apply -f -")
    cat > "${STATE}/stdin"
    objects="$(awk '/^kind: /{kind=$2} /^  name: /{print tolower(kind) "-" $2}' "${STATE}/stdin")"
    for object in ${objects}; do
      echo "$1 ${object}" >> "${WRITES}"
      case "$1 ${object}" in
        "create secret-"*)
          [[ ! -e "${STATE}/${object}" ]]
          cp "${STATE}/stdin" "${STATE}/${object}"
          ;;
        "apply persistentvolumeclaim-"*)
          size="$(sed -n 's/^ *storage: "\(.*\)"$/\1/p' "${STATE}/stdin")"
          claim="${STATE}/pvc-${object#*-}"
          if [[ -e "${claim}" ]]; then
            read -r current _ < "${claim}"
            # Kubernetes refuses to shrink a claim.
            [[ "${size}" == "${current}" ]]
          else
            echo "${size} ${STUB_SCHEDULED_NODE:-}" > "${claim}"
          fi
          ;;
        "apply statefulset-"*) cp "${STATE}/stdin" "${STATE}/manifests" ;;
      esac
    done
    ;;
  "rollout status statefulset/stalwart --timeout="*) ;;
  "delete --ignore-not-found=true "*) echo "$*" >> "${WRITES}" ;;
  *)
    echo "stub: unexpected call in namespace '${ns}': $*" >&2
    exit 1
    ;;
esac
EOF
chmod +x "${TMP}/bin/"* "${TMP}/repo/bin/netcup-kube" "${TMP}/repo/scripts/main.sh"
: > "${TMP}/kubeconfig"

export PATH="${TMP}/bin:${PATH}" KUBECONFIG="${TMP}/kubeconfig"
export STATE="${TMP}/state" CALLS="${TMP}/calls" WRITES="${TMP}/writes" EDGE="${TMP}/edge" ESCAPES="${TMP}/escapes"
unset DRY_RUN CONFIRM STORAGE STALWART_NODE STALWART_HOST STUB_FAIL STUB_NAMESPACE STUB_SCHEDULED_NODE
unset NETCUP_KUBE_BIN NETCUP_KUBE_CONFIG_SOURCE NETCUP_KUBE_ENV_FILE
: > "${ESCAPES}"
: > "${EDGE}"

# is_tty also accepts an openable /dev/tty, so on a terminal the uninstall confirmation would wait for input. Run
# install.sh in a new session, which has no controlling terminal: setsid on Linux, POSIX::setsid via perl elsewhere.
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
# reset: an empty cluster with two nodes.
reset() {
  command rm -f -r "${STATE}"
  mkdir -p "${STATE}"
  : > "${STATE}/node-node-a"
  : > "${STATE}/node-node-b"
}
# stored_credential: the base64 value in the Secret.
stored_credential() { sed -n 's/^  STALWART_RECOVERY_ADMIN: //p' "${STATE}/secret-stalwart-recovery"; }
# expect <0|1> <expected output substring or ""> -- <install.sh args...>; ${CALLS} and ${WRITES} hold this run.
expect() {
  local want_rc="$1" want_text="$2" rc=0 credential secret
  shift 3
  : > "${CALLS}"
  : > "${WRITES}"
  OUT="$("${NOTTY[@]}" "${INSTALL}" "$@" < /dev/null 2>&1)" || rc=$?
  if [[ "${rc}" != "${want_rc}" || "${OUT}" != *"${want_text}"* ]]; then
    fail "(rc=${rc}, want ${want_rc} '${want_text}'): $*"
  fi
  if [[ -s "${STATE}/secret-stalwart-recovery" ]]; then
    credential="$(stored_credential | base64 -d)"
    for secret in "$(stored_credential)" "${credential#admin:}"; do
      if [[ "${OUT}$(cat "${CALLS}")" == *"${secret}"* ]]; then fail "the password is in the output or in an argument"; fi
    done
  fi
}
# refuse <expected output substring> -- <install.sh args...>: the run fails before any cluster write.
refuse() {
  expect 1 "$@"
  if [[ -s "${WRITES}" ]]; then fail "wrote before the refusal: $(cat "${WRITES}")"; fi
  expect_edge ""
}
# refuse_early: like refuse, and without any kubectl call.
refuse_early() {
  refuse "$@"
  if [[ -s "${CALLS}" ]]; then fail "a cluster call before the refusal: $*"; fi
}
expect_writes() {
  if [[ "$(cat "${WRITES}")" != "$1" ]]; then fail "expected the writes '$1', got '$(cat "${WRITES}")'"; fi
}
# expect_edge <host or "">: this run prints the Caddy command once with the host, or not at all.
expect_edge() {
  local commands
  commands="$(grep -e '--add-domains' <<< "${OUT}" || true)"
  if [[ -z "$1" ]]; then
    [[ -z "${commands}" ]] || fail "unexpected Caddy command: ${commands}"
  else
    [[ "${commands}" == *"/bin/netcup-kube "*"dns --type edge-http --add-domains $1" && "${commands}" != *$'\n'* ]] ||
      fail "the output does not have the Caddy command with the host $1 once: ${commands}"
  fi
}
# manifest_has <text>: one or more complete lines, apart from the indentation of the first line.
manifest_has() {
  if [[ "$(cat "${STATE}/manifests")"$'\n' != *" $1"$'\n'* ]]; then fail "the manifests lack: $1"; fi
}
manifest_has_node() {
  manifest_has "affinity: {nodeAffinity: {requiredDuringSchedulingIgnoredDuringExecution: {nodeSelectorTerms: [{matchFields: [{key: metadata.name, operator: In, values: [\"$1\"]}]}]}}}"
}
args=(--node node-a --host mail.example.com)
workload="apply configmap-stalwart
apply persistentvolumeclaim-stalwart
apply service-stalwart
apply statefulset-stalwart
apply ingress-stalwart"

reset
expect 0 "Usage:" -- --help
expect 1 "Unknown argument: --admin-host" -- --admin-host mail.example.com

# Option values. A missing or malformed value refuses before any cluster call.
refuse_early "--node must be a lowercase node name" -- --host mail.example.com
refuse_early "--host must be a lowercase host name" -- --node node-a
for value in $'x"\ny' "a b" "-x" "Node" "*.example.com" ""; do
  refuse_early "--node must be a lowercase node name" -- --host mail.example.com --node "${value}"
  refuse_early "--host must be a lowercase host name" -- --node node-a --host "${value}"
  refuse_early "--storage must be a whole number with Mi, Gi or Ti" -- "${args[@]}" --storage "${value}"
  refuse_early "--namespace must be a lowercase DNS label" -- "${args[@]}" --namespace "${value}"
done
for value in localhost mail..example.com mail.example.com. https://mail.example.com 192.0.2.1 mail-.example.com mail.müller.example; do
  refuse_early "--host must be a lowercase host name" -- --node node-a --host "${value}"
done
# In this macOS locale, [a-z] matches uppercase letters. A machine without the locale uses C.
LC_ALL=en_US.US-ASCII refuse_early "--node must be" -- --host mail.example.com --node nodeB
LC_ALL=en_US.US-ASCII refuse_early "--host must be" -- --node node-a --host mail.eXample.com
for value in 0Gi 20G 1.5Gi; do refuse_early "--storage must be" -- "${args[@]}" --storage "${value}"; done
STALWART_NODE="a b" refuse_early "--node must be" -- --host mail.example.com
STALWART_HOST="a b" refuse_early "--host must be" -- --node node-a
STORAGE=big refuse_early "--storage must be" -- "${args[@]}"

# The cluster state can refuse too, before any write.
refuse "Node node-c does not exist" -- --node node-c --host mail.example.com
for read in "get secret stalwart-recovery" "get pvc stalwart" "get node node-a"; do
  STUB_FAIL="${read}" refuse "Restore the cluster access and rerun" -- "${args[@]}"
done

# First install.
STUB_SCHEDULED_NODE=node-a expect 0 "Stalwart is ready" -- "${args[@]}"
expect_writes "apply namespace-stalwart
create secret-stalwart-recovery
${workload}"
expect_edge mail.example.com
stored_credential | base64 -d | grep -Eqx 'admin:[0-9a-f]{64}' || fail "the credential is not admin and 64 hexadecimal characters"
[[ "${OUT}" == *"kubectl -n stalwart delete secret/stalwart-recovery"* ]] || fail "the output lacks the command that removes the recovery administrator"

# Workload.
# shellcheck disable=SC1091
image="$(source "${SCRIPT_DIR}/../recipes.conf" && echo "${IMAGE_STALWART}")"
[[ "${image}" =~ ^docker\.io/stalwartlabs/stalwart:v[0-9]+\.[0-9]+\.[0-9]+@sha256:[0-9a-f]{64}$ ]] || fail "the image has no version and digest: ${image}"
[[ "$(sed -n 's/^kind: //p' "${STATE}/manifests" | tr '\n' ' ')" == "ConfigMap PersistentVolumeClaim Service StatefulSet Ingress " ]] || fail "unexpected kinds"
for setting in \
  "replicas: 1" \
  "image: \"${image}\"" \
  'storage: "20Gi"' \
  'claimName: stalwart' \
  '{name: data, mountPath: /var/lib/stalwart}' \
  '{name: config, mountPath: /etc/stalwart, readOnly: true}' \
  $'config.json: |\n    {"@type": "RocksDb", "path": "/var/lib/stalwart"}' \
  "automountServiceAccountToken: false" \
  "runAsNonRoot: true" \
  "runAsUser: 2000" \
  "runAsGroup: 2000" \
  "fsGroup: 2000" \
  "allowPrivilegeEscalation: false" \
  $'capabilities:\n              drop: ["ALL"]\n              add: ["NET_BIND_SERVICE"]' \
  "requests: {memory: 1Gi}" \
  "limits: {memory: 3Gi}" \
  $'name: STALWART_PUBLIC_URL\n              value: "https://mail.example.com"' \
  $'name: STALWART_RECOVERY_MODE\n              value: "0"' \
  $'name: stalwart-recovery\n                  key: STALWART_RECOVERY_ADMIN\n                  optional: true' \
  $'ports:\n    - {port: 8080, targetPort: 8080}' \
  $'host: "mail.example.com"\n      http:\n        paths:\n          - path: /\n            pathType: Prefix\n            backend: {service: {name: stalwart, port: {number: 8080}}}'; do
  manifest_has "${setting}"
done
manifest_has_node node-a
[[ "$(grep -o 'hostPort: [0-9]*' "${STATE}/manifests" | tr '\n' ' ')" == "hostPort: 25 hostPort: 465 hostPort: 993 " ]] || fail "unexpected host ports"
if grep -Eiq 'privileged:|hostNetwork|hostPath|hostPID|NodePort|LoadBalancer|__' "${STATE}/manifests"; then fail "a forbidden setting or an open placeholder"; fi

# Reruns keep the Secret and the claim. The operator deletes the Secret after the first sign-in, and it must not return.
credential="$(stored_credential)"
expect 0 "The existing PVC stalwart keeps its size of 20Gi" -- "${args[@]}" --storage 40Gi
expect_writes "apply namespace-stalwart
${workload}"
manifest_has 'storage: "20Gi"'
[[ "$(stored_credential)" == "${credential}" ]] || fail "a rerun changed the credential"
# An interrupted first install and a deleted claim both leave a Secret without a claim.
command rm -f "${STATE}/pvc-stalwart"
STUB_SCHEDULED_NODE=node-a expect 0 "Stalwart is ready" -- "${args[@]}"
expect_writes "apply namespace-stalwart
${workload}"
[[ "$(stored_credential)" == "${credential}" ]] || fail "a rerun without a claim changed the credential"
command rm -f "${STATE}/secret-stalwart-recovery"
expect 0 "Stalwart is ready" -- "${args[@]}"
expect_writes "apply namespace-stalwart
${workload}"
[[ ! -e "${STATE}/secret-stalwart-recovery" ]] || fail "a rerun with a claim created the Secret again"
if [[ "${OUT}" == *"stalwart-recovery"* ]]; then fail "the output names a recovery administrator that does not exist"; fi

# Node of the claim.
refuse "The PVC stalwart is on node node-a" -- --node node-b --host mail.example.com

# Environment and namespace. The flags take precedence.
reset
STUB_NAMESPACE=mail-2 STORAGE=30Gi STALWART_NODE=node-a STALWART_HOST=other.example.com \
  expect 0 "" -- --namespace=mail-2 --node=node-b --host=mail.example.com
manifest_has 'namespace: "mail-2"'
manifest_has 'storage: "30Gi"'
manifest_has_node node-b
expect_edge mail.example.com
reset
STALWART_NODE=node-a STALWART_HOST=other.example.com expect 0 "" --
manifest_has_node node-a
expect_edge other.example.com

# A pod that does not start.
STUB_FAIL="rollout status" expect 1 "logs statefulset/stalwart" -- "${args[@]}"
expect_edge ""

# A dry run reads the cluster and changes nothing.
# expect_dry_run <install.sh args...>
expect_dry_run() {
  DRY_RUN=true CONFIRM=true expect 0 "Dry run: nothing was changed" -- "$@"
  expect_writes ""
  expect_edge ""
  [[ "${OUT}" == *"[DRY_RUN]"* ]] || fail "the dry run shows no commands"
  if grep -Eq '[0-9a-f]{64}|STALWART_RECOVERY_ADMIN:|is ready|is uninstalled' <<< "${OUT//${image}/}"; then fail "the dry run prints a password or a result"; fi
}
reset
expect_dry_run "${args[@]}"
expect_dry_run --uninstall

# Uninstall needs no node and no host.
STUB_SCHEDULED_NODE=node-a expect 0 "" -- "${args[@]}"
refuse "requires CONFIRM=true" -- --uninstall
CONFIRM=true expect 0 "The PVC and the Secret stay" -- --uninstall
expect_writes "delete --ignore-not-found=true --cascade=foreground statefulset/stalwart -n stalwart
delete --ignore-not-found=true ingress/stalwart service/stalwart configmap/stalwart -n stalwart"
expect_edge ""
[[ "${OUT}" == *"kubectl -n stalwart delete pvc/stalwart secret/stalwart-recovery"* ]] || fail "the output lacks the command that deletes the data"
[[ "${OUT}" == *"kubectl delete namespace stalwart"* ]] || fail "the output lacks the command that deletes the namespace"

[[ ! -s "${EDGE}" ]] || fail "the recipe ran netcup-kube: $(cat "${EDGE}")"
[[ ! -s "${ESCAPES}" ]] || fail "a call that can leave the machine: $(cat "${ESCAPES}")"

if ((fails > 0)); then
  echo "${fails} check(s) failed"
  exit 1
fi
echo "stalwart: all checks passed"

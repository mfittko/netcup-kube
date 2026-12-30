#!/usr/bin/env bash
# Offline checks of the watch recipe with a stub kubectl that keeps the cluster state in files. It needs jq.
# Nothing reaches a cluster. tests/integration/smoke.sh runs it in CI.
# Usage: scripts/recipes/watch/test.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL="${SCRIPT_DIR}/install.sh"
TMP="$(mktemp -d)"
trap 'command rm -f -r "${TMP}"' EXIT

mkdir -p "${TMP}/bin"
# ${STATE}/coredns-custom holds the data of the ConfigMap as JSON. ${STATE}/crd exists when the cluster knows the kind
# PodMonitor. Every call goes to ${CALLS}, every write to ${WRITES}. STUB_FAIL makes the calls fail that contain it.
cat > "${TMP}/bin/kubectl" << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "${CALLS}"
if [[ -n "${STUB_FAIL:-}" && "$*" == *"${STUB_FAIL}"* ]]; then
  echo "stub: connection refused" >&2
  exit 1
fi
case "$*" in
  "config current-context") echo "my context" ;;
  "create namespace "*" --dry-run=client -o yaml") printf 'kind: Namespace\nmetadata:\n  name: %s\n' "$3" ;;
  "get crd podmonitors.monitoring.coreos.com -o name --ignore-not-found")
    if [[ -e "${STATE}/crd" ]]; then echo "customresourcedefinition/podmonitors"; fi
    ;;
  "-n kube-system get configmap coredns-custom -o name --ignore-not-found")
    if [[ -e "${STATE}/coredns-custom" ]]; then echo "configmap/coredns-custom"; fi
    ;;
  "-n kube-system create configmap coredns-custom")
    [[ ! -e "${STATE}/coredns-custom" ]]
    echo "create coredns-custom" >> "${WRITES}"
    echo '{}' > "${STATE}/coredns-custom"
    ;;
  "-n kube-system patch configmap coredns-custom --type merge -p "*)
    echo "patch coredns-custom" >> "${WRITES}"
    # The operator "*" merges objects. A merge patch removes the keys with the value null.
    data="$(jq -c --argjson patch "$9" '. * $patch.data | with_entries(select(.value != null))' "${STATE}/coredns-custom")"
    echo "${data}" > "${STATE}/coredns-custom"
    ;;
  "apply -f -")
    cat > "${STATE}/stdin"
    awk '/^kind: /{kind=$2} /^  name: / && kind {print "apply " tolower(kind) "/" $2; kind=""}' "${STATE}/stdin" >> "${WRITES}"
    if grep -q '^kind: DaemonSet$' "${STATE}/stdin"; then cp "${STATE}/stdin" "${STATE}/manifests"; fi
    if grep -q '^kind: PodMonitor$' "${STATE}/stdin"; then [[ -e "${STATE}/crd" ]]; fi
    ;;
  "-n "*" rollout status daemonset/cluster-watch-"*" --timeout="*) ;;
  "delete --ignore-not-found=true "*)
    echo "$*" >> "${WRITES}"
    if [[ "$*" == *podmonitor* ]]; then [[ -e "${STATE}/crd" ]]; fi
    ;;
  *)
    echo "stub: unexpected call: $*" >&2
    exit 1
    ;;
esac
EOF
chmod +x "${TMP}/bin/kubectl"
: > "${TMP}/kubeconfig"

export PATH="${TMP}/bin:${PATH}" KUBECONFIG="${TMP}/kubeconfig"
export STATE="${TMP}/state" CALLS="${TMP}/calls" WRITES="${TMP}/writes"
unset DRY_RUN CONFIRM STUB_FAIL NETCUP_KUBE_CONFIG_SOURCE
target="--kubeconfig ${TMP}/kubeconfig --context my\\ context"

# is_tty also accepts an openable /dev/tty, so on a terminal the uninstall confirmation would wait for input. A new
# session has no controlling terminal: setsid on Linux, POSIX::setsid via perl elsewhere.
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
# reset: a cluster with Prometheus and with a ConfigMap of the operator.
reset() {
  command rm -f -r "${STATE}"
  mkdir -p "${STATE}"
  : > "${STATE}/crd"
  echo '{"own.server":"example.org {}","own.override":"cache 60"}' > "${STATE}/coredns-custom"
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
}
expect_writes() {
  if [[ "$(cat "${WRITES}")" != "$1" ]]; then fail "expected the writes '$1', got '$(cat "${WRITES}")'"; fi
}
expect_coredns() {
  if [[ "$(cat "${STATE}/coredns-custom")" != "$1" ]]; then fail "unexpected coredns-custom: $(cat "${STATE}/coredns-custom")"; fi
}
workload="apply serviceaccount/cluster-watch
apply clusterrole/cluster-watch
apply clusterrolebinding/cluster-watch
apply role/cluster-watch
apply rolebinding/cluster-watch
apply daemonset/cluster-watch-collector
apply daemonset/cluster-watch-byte-counters"

expect 0 "Usage:" -- --help
expect 1 "Unknown argument: --host" -- --host example.test
for value in $'x"\ny' "a b" "-x" ""; do
  expect 1 "--namespace must be a lowercase DNS label" -- --namespace "${value}"
  [[ ! -s "${CALLS}" ]] || fail "a cluster call before the refusal"
done

# Install and rerun. The other keys of the ConfigMap stay.
reset
for _ in 1 2; do
  expect 0 "cluster-watch is ready" --
  expect_writes "apply namespace/cluster-watch
${workload}
apply podmonitor/cluster-watch
patch coredns-custom"
  expect_coredns '{"own.server":"example.org {}","own.override":"cache 60","cluster-watch.override":"log"}'
done

# Rights. This is the whole list, so a new rule or a wider verb fails.
manifests="${STATE}/manifests"
rules="ClusterRole apiGroups: [\"\"]
ClusterRole resources: [pods]
ClusterRole verbs: [list]
Role apiGroups: [\"\"]
Role resources: [pods/log]
Role verbs: [get]"
[[ "$(awk '/^kind: /{kind=$2; rules=0} /^rules:$/{rules=1; next} /^[^ ]/{rules=0} rules{sub(/^[ -]*/, ""); print kind " " $0}' "${manifests}")" == "${rules}" ]] ||
  fail "unexpected rights"
[[ "$(grep -c '^  namespace: kube-system$' "${manifests}")" == 2 ]] || fail "the Role and its binding are not in kube-system"

# Pods. document <name>: the DaemonSet with this name.
document() { awk -v name="$1" '/^---$/{if (found) printf "%s", text; text=""; found=0} {text=text $0 "\n"} $0 == "  name: " name && /name/ {found=1} END{if (found) printf "%s", text}' "${manifests}" | grep -v '^ *#'; }
collector="$(document cluster-watch-collector)"
counters="$(document cluster-watch-byte-counters)"
for pod in "${collector}" "${counters}"; do
  [[ "$(grep -c '^        - name: .*' <<< "${pod}")" == 2 ]] || fail "not one container and one volume"
  for setting in "runAsUser: 0" "allowPrivilegeEscalation: false" "readOnlyRootFilesystem: true" 'drop: ["ALL"]' "type: RuntimeDefault" "- operator: Exists"; do
    grep -Fq -- "${setting}" <<< "${pod}" || fail "a pod lacks: ${setting}"
  done
  [[ "$(grep -c 'hostPath:' <<< "${pod}")" == 1 && "$(grep -c 'type: File$' <<< "${pod}")" == 1 ]] || fail "not one file of the node"
done
if grep -Eiq 'add:|privileged:|hostPID|hostIPC|hostPort|procMount|Unconfined|__' "${manifests}"; then fail "a forbidden setting or an open placeholder"; fi
grep -Fqx "            path: /proc/1/net/nf_conntrack" <<< "${collector}" || fail "the collector does not mount the table of the node"
grep -Fqx "            - {name: table, mountPath: /host/nf_conntrack, readOnly: true}" <<< "${collector}" || fail "the table is not read-only"
grep -Fqx "          args: [collector, /host/nf_conntrack]" <<< "${collector}" || fail "the collector does not read the mounted table"
grep -Fqx "        - name: collector" <<< "${collector}" || fail "the container is not named collector"
grep -Fq "limits: {memory: 64Mi}" <<< "${collector}" || fail "the collector has no memory limit of 64 MB"
grep -Fqx "              value: 48MiB" <<< "${collector}" || fail "GOMEMLIMIT is not below the memory limit"
if grep -q hostNetwork <<< "${collector}"; then fail "the collector uses the host network"; fi
grep -Fqx "      hostNetwork: true" <<< "${counters}" || fail "the byte counters pod does not use the host network"
grep -Fqx "      automountServiceAccountToken: false" <<< "${counters}" || fail "the byte counters pod has a token"
grep -Fqx "            path: /proc/sys/net/netfilter/nf_conntrack_acct" <<< "${counters}" || fail "the byte counters pod does not mount the setting"
grep -Fqx "          args: [byte-counters, /host/nf_conntrack_acct]" <<< "${counters}" || fail "the byte counters pod does not write the mounted setting"
if grep -Eq 'ports:|serviceAccountName' <<< "${counters}"; then fail "the byte counters pod has a port or a service account"; fi
grep -Fqx "    release: kube-prometheus-stack" "${manifests}" || fail "Prometheus does not select the PodMonitor"

# Uninstall keeps the other keys and the ConfigMap.
expect 1 "requires CONFIRM=true" -- --uninstall
expect_writes ""
CONFIRM=true expect 0 "  kubectl ${target} delete namespace cluster-watch" -- --uninstall
rest="delete --ignore-not-found=true daemonset/cluster-watch-collector daemonset/cluster-watch-byte-counters serviceaccount/cluster-watch -n cluster-watch
delete --ignore-not-found=true rolebinding/cluster-watch role/cluster-watch -n kube-system
delete --ignore-not-found=true clusterrolebinding/cluster-watch clusterrole/cluster-watch"
expect_writes "patch coredns-custom
delete --ignore-not-found=true podmonitor/cluster-watch -n cluster-watch
${rest}"
expect_coredns '{"own.server":"example.org {}","own.override":"cache 60"}'

# Without the kind PodMonitor and without the ConfigMap.
reset
command rm -f "${STATE}/crd" "${STATE}/coredns-custom"
CONFIRM=true expect 0 "is uninstalled" -- --uninstall
expect_writes "${rest}"
expect 0 "Install kube-prometheus-stack, then rerun" -- --namespace=watch-2
expect_writes "apply namespace/watch-2
${workload}
create coredns-custom
patch coredns-custom"
expect_coredns '{"cluster-watch.override":"log"}'
[[ "$(grep -c 'namespace: "watch-2"$' "${STATE}/manifests")" == 5 ]] || fail "the manifests do not use the namespace"

# A failed read stops the run before the first write.
reset
for read in "get crd" "get configmap"; do
  STUB_FAIL="${read}" expect 1 "Restore the cluster access and rerun" --
  expect_writes ""
  STUB_FAIL="${read}" CONFIRM=true expect 1 "Restore the cluster access and rerun" -- --uninstall
  expect_writes ""
done
for name in collector byte-counters; do
  STUB_FAIL="rollout status daemonset/cluster-watch-${name}" expect 1 "  kubectl ${target} -n cluster-watch logs -l app=cluster-watch-${name}" --
done

# A dry run reads the cluster and writes nothing.
reset
command rm -f "${STATE}/coredns-custom"
for option in "" --uninstall; do
  DRY_RUN=true CONFIRM=true expect 0 "Dry run: nothing was changed" -- ${option:+"${option}"}
  expect_writes ""
  [[ "${OUT}" == *"[DRY_RUN]"* && "${OUT}" != *"is ready"* && "${OUT}" != *"is uninstalled"* ]] || fail "unexpected dry run"
done

if ((fails > 0)); then
  echo "${fails} check(s) failed"
  exit 1
fi
echo "watch: all checks passed"

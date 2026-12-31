#!/usr/bin/env bash
# Offline checks of the claude-pod recipe with a stub kubectl that keeps the sent objects in files.
# Nothing reaches a cluster. tests/integration/smoke.sh runs it in CI.
# Usage: scripts/recipes/claude-pod/test.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP="$(mktemp -d)"
trap 'command rm -f -r "${TMP}"' EXIT

mkdir -p "${TMP}/bin" "${TMP}/probe" "${TMP}/state"
# Each sent object is one file: ${STATE}/<namespace>.<kind>.<name>. Every write goes to ${WRITES}, every call to ${CALLS}.
# STUB_FAIL makes the calls fail that contain this text.
# STUB_REJECT rejects the objects of this kind. As with kubectl, the other objects of the same call are still written.
cat > "${TMP}/bin/kubectl" << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "${CALLS}"
if [[ -n "${STUB_FAIL:-}" && "$*" == *"${STUB_FAIL}"* ]]; then exit 1; fi
ns=""
if [[ "$1" == -n ]]; then
  ns="$2"
  shift 2
fi
# The answers have the shape that kubectl prints for exactly these queries.
case "${ns}|$*" in
  "|config current-context") echo "my context" ;;
  "|create namespace "*" --dry-run=client -o yaml") printf 'kind: Namespace\nmetadata:\n  name: %s\n' "$3" ;;
  '|get nodes -o jsonpath={range .items[*]}{.metadata.name}{range .status.addresses[*]} {.type}={.address}{end}{"\n"}{end} --ignore-not-found') printf '%s' "${STUB_NODES}" ;;
  '|get node node-'[ab]' -o name --ignore-not-found') echo "node/$3" ;;
  '|get node '*' -o name --ignore-not-found') ;;
  'default|get service kubernetes -o jsonpath={.spec.clusterIP}|{.spec.ports[*].port} --ignore-not-found') printf '%s' "${STUB_SERVICE}" ;;
  'default|get endpointslices -l kubernetes.io/service-name=kubernetes -o jsonpath={range .items[?(@.addressType=="IPv4")]}{.endpoints[*].addresses[*]}|{.ports[*].port}{"\n"}{end} --ignore-not-found') printf '%s' "${STUB_SLICES}" ;;
  *'|get pvc claude-pod -o jsonpath={.spec.resources.requests.storage} {.metadata.annotations.volume\.kubernetes\.io/selected-node} --ignore-not-found')
    claim="${STATE}/${ns}.PersistentVolumeClaim.claude-pod"
    if [[ -e "${claim}" ]]; then echo "$(sed -n 's/^ *storage: "\(.*\)"$/\1/p' "${claim}") node-a"; fi
    ;;
  "|apply -f -")
    awk -v state="${STATE}" -v reject="${STUB_REJECT:-}" '
      function save() {
        if (kind == reject) {
          print "stub: rejected " kind > "/dev/stderr"
          rc = 1
        } else {
          file = state "/" (ns ? ns : "cluster") "." kind "." name
          printf "%s", text > file
          print "apply " kind " " name
        }
        text = kind = name = ns = ""
      }
      /^---$/ {save(); next}
      /^kind: / {kind = $2}
      /^  name: / {name = $2}
      /^  namespace: / {ns = $2; gsub(/"/, "", ns)}
      {text = text $0 "\n"}
      END {save(); exit rc}' >> "${WRITES}"
    ;;
  *"|rollout status deployment/claude-pod --timeout=600s") ;;
  "|delete --ignore-not-found=true "*) echo "$*" >> "${WRITES}" ;;
  *)
    echo "stub: unexpected call: ${ns}|$*" >&2
    exit 1
    ;;
esac
EOF
chmod +x "${TMP}/bin/kubectl"

export PATH="${TMP}/bin:${PATH}" KUBECONFIG="${TMP}/kubeconfig"
export STATE="${TMP}/state" CALLS="${TMP}/calls" WRITES="${TMP}/writes"
export STUB_NODES=$'node-a InternalIP=192.0.2.10 ExternalIP=203.0.113.10 Hostname=192.0.2.99\nnode-b InternalIP=192.0.2.11 InternalIP=2001:db8::11\n'
export STUB_SERVICE='10.43.0.1|443' STUB_SLICES=$'192.0.2.10 198.51.100.12|6443\n'
unset DRY_RUN CONFIRM STUB_FAIL STUB_REJECT NETCUP_KUBE_CONFIG_SOURCE
# The start of each command that the install prints. It names the cluster of the run.
kubectl="kubectl --kubeconfig ${TMP}/kubeconfig --context my\\ context"

# is_tty also accepts an openable /dev/tty, so the installer runs in a new session without a terminal.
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
# expect <0|1> <expected output substring or ""> -- <install.sh args...>
expect() {
  local want_rc="$1" want_text="$2" rc=0
  shift 3
  : > "${WRITES}"
  : > "${CALLS}"
  OUT="$("${NOTTY[@]}" "${SCRIPT_DIR}/install.sh" "$@" < /dev/null 2>&1)" || rc=$?
  if [[ "${rc}" != "${want_rc}" || "${OUT}" != *"${want_text}"* ]]; then
    fail "(rc=${rc}, want ${want_rc} '${want_text}'): $*"
  fi
}
expect_writes() {
  if [[ "$(cat "${WRITES}")" != "$1" ]]; then fail "expected the writes '$1', got '$(cat "${WRITES}")'"; fi
}
# refuse <expected output substring> -- <install.sh args...>: the run fails before any cluster write.
refuse() {
  expect 1 "$@"
  expect_writes ""
}
# sent <namespace>: all objects of this namespace.
sent() { cat "${STATE}/$1."*; }
installed="apply Namespace claude-pod
apply NetworkPolicy claude-pod
apply PersistentVolumeClaim claude-pod
apply Deployment claude-pod"

# Refusals. A wrong value stops before any cluster call.
expect 0 "Usage:" -- --help
for option in "--namespace|a lowercase DNS label" "--storage|a whole number with Mi, Gi or Ti" "--node|a lowercase node name"; do
  for value in $'x"\ny' "a b" "-x" ""; do
    refuse "${option%%|*} must be ${option#*|}" -- "${option%%|*}" "${value}"
    [[ ! -s "${CALLS}" ]] || fail "a cluster call before the refusal of ${option%%|*}"
  done
done
refuse "Unknown argument: --host" -- --host example.test
refuse "Node node-c does not exist. List the nodes with: ${kubectl} get nodes" -- --node node-c
# Without the context, the printed commands could reach another cluster.
for args in "" --uninstall; do
  # shellcheck disable=SC2086 # The empty case passes no argument.
  CONFIRM=true STUB_FAIL="config current-context" refuse "Could not read the current context of ${TMP}/kubeconfig. Nothing was changed." -- ${args}
  [[ "$(cat "${CALLS}")" == "config current-context" ]] || fail "a cluster call after the failed read of the context: ${args}"
done
for read in "get nodes" "get service" "get endpointslices" "get pvc" "get node node-a"; do
  STUB_FAIL="${read}" refuse "Could not read the cluster state. Nothing was changed." -- --node node-a
done
STUB_NODES="" refuse "The cluster reports no nodes, so the policies cannot block them. Nothing was changed. Check: ${kubectl} get nodes -o wide" --
STUB_NODES+=$'node-x InternalIP=2001:db8::9\n' refuse "Node node-x has no IPv4 address, so the policies cannot block it. Nothing was changed. Check its InternalIP and ExternalIP with: ${kubectl} get nodes -o wide" --
STUB_SERVICE="None|443" refuse "so the policy could not block the API server. Nothing was changed. Check: ${kubectl} -n default get service kubernetes" --
STUB_SLICES="" refuse "so the policy could not block the API server. Nothing was changed. Check: ${kubectl} -n default get endpointslices" --

# A dry run reads the cluster and writes nothing.
for args in "" --uninstall; do
  # shellcheck disable=SC2086 # The empty case passes no argument.
  DRY_RUN=true CONFIRM=true expect 0 "Dry run: nothing was changed" -- ${args}
  expect_writes ""
  [[ "${OUT}" == *"[DRY_RUN]"* && "${OUT}" != *"is installed"* && "${OUT}" != *"is uninstalled"* ]] || fail "wrong dry run output: ${args}"
done

# First install. The environment does not steer the options.
STORAGE=99Gi NAMESPACE=other NODE=node-c expect 0 "Claude Code is installed. The sign-in comes next" --
expect_writes "${installed}"
policy="$(sed -n '/^spec:$/,$p' "${STATE}/claude-pod.NetworkPolicy.claude-pod")"
[[ "$(grep -v '^ *#' <<< "${policy}")" == 'spec:
  podSelector:
    matchLabels: {app: claude-pod}
  policyTypes: [Ingress, Egress]
  egress:
    - to:
        - namespaceSelector:
            matchLabels: {kubernetes.io/metadata.name: kube-system}
          podSelector:
            matchLabels: {k8s-app: kube-dns}
      ports:
        - {protocol: UDP, port: 53}
        - {protocol: TCP, port: 53}
    - to:
        - ipBlock:
            cidr: 0.0.0.0/0
            except: [10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16, 100.64.0.0/10, 10.43.0.1/32, 192.0.2.10/32, 192.0.2.11/32, 198.51.100.12/32, 203.0.113.10/32]' ]] || fail "unexpected NetworkPolicy"
deployment="$(cat "${STATE}/claude-pod.Deployment.claude-pod")"
image="$(sed -n 's/^IMAGE_CLAUDE_POD=//p' "${SCRIPT_DIR}/../recipes.conf")"
[[ "${image}" =~ :sha-[0-9a-f]+@sha256:[0-9a-f]{64}$ ]] || fail "the image is not pinned: ${image}"
# Each key has exactly one value, so that no container overrides a setting of the pod.
while IFS= read -r setting; do
  key="${setting%%: *}"
  [[ "$(grep -cE "(^|[ {])${key}: " <<< "${deployment}")" == 1 && "${deployment}"$'\n' == *" ${setting}"$'\n'* ]] ||
    fail "not exactly once in the Deployment: ${setting}"
done << EOF
replicas: 1
progressDeadlineSeconds: 3900
matchLabels: {app: claude-pod}
labels: {app: claude-pod}
automountServiceAccountToken: false
terminationGracePeriodSeconds: 60
securityContext: {runAsNonRoot: true, runAsUser: 1000, runAsGroup: 1000, seccompProfile: {type: RuntimeDefault}}
image: "${image}"
requests: {cpu: 500m, memory: 1Gi, ephemeral-storage: 1Gi}
limits: {cpu: "2", memory: 4Gi, ephemeral-storage: 10Gi}
periodSeconds: 10
timeoutSeconds: 10
failureThreshold: 360
persistentVolumeClaim: {claimName: claude-pod}
emptyDir: {}
EOF
# The container adds nothing to its own security context, which would override the one of the pod.
for block in $'strategy:\n    type: Recreate\n' \
  $'          securityContext:\n            allowPrivilegeEscalation: false\n            capabilities: {drop: ["ALL"]}\n          #' \
  $'volumeMounts:\n            - {name: home, mountPath: /home/node}\n            - {name: tmp, mountPath: /tmp}\n      volumes:\n        - name: home\n          persistentVolumeClaim:' \
  $'- name: tmp\n          emptyDir:'; do
  [[ "${deployment}" == *"${block}"* ]] || fail "missing in the Deployment: ${block}"
done
if grep -Eq '^ {10}(command|args):|shareProcessNamespace|livenessProbe|readinessProbe|subPath|add:|privileged:|host[A-Z]|affinity|__' <<< "${deployment}"; then
  fail "a forbidden setting or an open placeholder"
fi

# The startup probe runs with stubs only: PATH holds no other program.
probe="$(awk 'on && !/^                  /{exit} on{print substr($0, 19)} /^                - \|$/{on=1}' <<< "${deployment}")"
[[ "${deployment}" == *$'startupProbe:\n            exec:\n              command:\n                - sh\n                - -c\n                - |\n'* ]] || fail "unexpected startup probe"
# shellcheck disable=SC2016 # The stub expands its own arguments.
printf '#!/bin/sh\ncase "$2" in *\\"/opt/claude-code/package.json\\"*@anthropic-ai/claude-code*) echo 2.1.0 ;; *) exit 1 ;; esac\n' > "${TMP}/probe/node"
chmod +x "${TMP}/probe/node"
# probe_ends <0|1> <case>
probe_ends() {
  local rc=0
  PATH="${TMP}/probe" /bin/sh -c "${probe}" > /dev/null 2>&1 || rc=1
  [[ "${rc}" == "$1" ]] || fail "the startup probe ends with ${rc}: $2"
}
probe_ends 1 "claude is missing"
for case in "0 2.1.0" "1 2.1.1"; do
  # shellcheck disable=SC2016 # As above.
  printf '#!/bin/sh\n[ "$1" = --version ] && echo "%s (Claude Code)"\n' "${case#* }" > "${TMP}/probe/claude"
  chmod +x "${TMP}/probe/claude"
  probe_ends "${case% *}" "claude has version ${case#* }"
done

# A rerun sends identical objects. A second namespace gets the same objects and leaves the first one alone.
first="$(sent claude-pod)"
expect 0 "" --
[[ "$(sent claude-pod)" == "${first}" ]] || fail "a rerun sends other objects"
expect 0 "  ${kubectl} -n second exec -it deployment/claude-pod -- bash" -- --namespace=second
expect_writes "${installed/Namespace claude-pod/Namespace second}"
[[ "$(sent claude-pod)" == "${first}" ]] || fail "the second install changes the first one"
[[ "$(sent second)" == "${first//namespace: \"claude-pod\"/namespace: \"second\"}" ]] || fail "the second install differs in more than the namespace"

# Storage and node. The existing claim is on node-a and keeps its size.
expect 0 "keeps its size of 20Gi" -- --storage 40Gi --node node-a
[[ "$(sent claude-pod)" == *'{key: metadata.name, operator: In, values: ["node-a"]}'*'storage: "20Gi"'* ]] || fail "wrong size or node"
refuse "requires a data migration" -- --node=node-b
expect 0 "" -- --namespace third --storage=500Mi --node=node-b
[[ "$(sent third)" == *'values: ["node-b"]'*'storage: "500Mi"'* ]] || fail "--storage or --node is ignored"

# A rejected policy ends the install before the claim and the Deployment, so that no pod runs without it.
STUB_REJECT=NetworkPolicy expect 1 "stub: rejected NetworkPolicy" -- --namespace fourth
expect_writes "apply Namespace fourth"

# A failed rollout is an error with the commands for the diagnosis.
STUB_FAIL="rollout status" expect 1 "  ${kubectl} -n claude-pod logs deployment/claude-pod" --
[[ "${OUT}" == *"  ${kubectl} -n claude-pod describe pod -l app=claude-pod"* && "${OUT}" != *"is installed"* ]] || fail "wrong output of a failed rollout"

# Uninstall. The policy stays while the pod can still run.
refuse "requires CONFIRM=true" -- --uninstall
export CONFIRM=true
delete="delete --ignore-not-found=true"
STUB_FAIL="deployment/claude-pod" refuse "" -- --uninstall
expect 0 "claude-pod is uninstalled. The PVC and the namespace stay" -- --uninstall --namespace second
expect_writes "${delete} --cascade=foreground deployment/claude-pod -n second
${delete} networkpolicy/claude-pod -n second"
[[ "${OUT}" == *"  ${kubectl} -n second delete pvc/claude-pod"*"  ${kubectl} delete namespace second"* && "${OUT}" != *"current context of your shell"* ]] || fail "wrong output of the uninstall"

if ((fails > 0)); then
  echo "${fails} check(s) failed"
  exit 1
fi
echo "claude-pod: all checks passed"

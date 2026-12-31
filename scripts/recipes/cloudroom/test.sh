#!/usr/bin/env bash
# Offline checks of the cloudroom recipe with a stub kubectl that keeps the cluster state in files.
# Nothing reaches a cluster. tests/integration/smoke.sh runs it in CI.
# Usage: scripts/recipes/cloudroom/test.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL="${SCRIPT_DIR}/install.sh"
TMP="$(mktemp -d)"
trap 'command rm -f -r "${TMP}"' EXIT

mkdir -p "${TMP}/bin"
# Each object is one file: ${STATE}/<kind>-<name>. Every call goes to ${CALLS}, every write to ${WRITES}.
# STUB_FAIL makes the calls fail that contain this text. STUB_FAIL_WRITE does the same for one object.
# STUB_NAMESPACE is the only namespace that the namespaced reads accept (default: cloudroom).
# STUB_KUBECONFIG is the only KUBECONFIG that is accepted.
cat > "${TMP}/bin/kubectl" << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "${CALLS}"
[[ "${KUBECONFIG}" == "${STUB_KUBECONFIG:-${STATE%/state}/kubeconfig}" ]] || exit 1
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
    if [[ "${ns}" != "${STUB_NAMESPACE:-cloudroom}" ]]; then
      echo "stub: wrong namespace '${ns}': $*" >&2
      exit 1
    fi
    ;;
esac
case "$*" in
  "config current-context") echo "my context" ;;
  "create namespace "*" --dry-run=client -o yaml")
    printf 'kind: Namespace\nmetadata:\n  name: %s\n' "$3"
    ;;
  "get secret "*" -o name --ignore-not-found" | "get node "*" -o name --ignore-not-found")
    if [[ -e "${STATE}/$2-$3" ]]; then echo "$2/$3"; fi
    ;;
  'get nodes -o jsonpath={range .items[*].status.addresses[*]}{.type}={.address}{"\n"}{end} --ignore-not-found')
    cat "${STATE}"/node-*
    ;;
  "get pvc "*" -o jsonpath="*" --ignore-not-found")
    if [[ -e "${STATE}/pvc-$3" ]]; then cat "${STATE}/pvc-$3"; fi
    ;;
  "create -f -" | "replace -f -" | "apply -f -")
    cat > "${STATE}/stdin"
    objects="$(awk '/^kind: /{kind=$2} /^  name: /{print tolower(kind) "-" $2}' "${STATE}/stdin")"
    for object in ${objects}; do
      if [[ "${object}" == "${STUB_FAIL_WRITE:-}" ]]; then exit 1; fi
      echo "$1 ${object}" >> "${WRITES}"
      case "$1 ${object}" in
        "create secret-"*)
          [[ ! -e "${STATE}/${object}" ]]
          cp "${STATE}/stdin" "${STATE}/${object}"
          ;;
        "replace secret-"*)
          [[ -e "${STATE}/${object}" ]]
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
        "apply deployment-"*) cp "${STATE}/stdin" "${STATE}/manifests" ;;
      esac
    done
    ;;
  "rollout status deployment/cloudroom --timeout="*) ;;
  "delete --ignore-not-found=true "*) echo "$*" >> "${WRITES}" ;;
  *)
    echo "stub: unexpected call in namespace '${ns}': $*" >&2
    exit 1
    ;;
esac
EOF
chmod +x "${TMP}/bin/kubectl"
: > "${TMP}/kubeconfig"

AUTHKEY="tskey-auth-canary1-fixture"
AUTHKEY2="tskey-auth-canary2-fixture"
export PATH="${TMP}/bin:${PATH}" KUBECONFIG="${TMP}/kubeconfig"
export STATE="${TMP}/state" CALLS="${TMP}/calls" WRITES="${TMP}/writes"
unset DRY_RUN CONFIRM STORAGE CLOUDROOM_NODE CLOUDROOM_REMOTE_CONTROL_DIR TS_AUTHKEY STUB_FAIL STUB_FAIL_WRITE \
  STUB_NAMESPACE STUB_SCHEDULED_NODE STUB_KUBECONFIG NETCUP_KUBE_CONFIG_SOURCE
# The options of each printed command, which name the cluster of the run.
target="--kubeconfig ${TMP}/kubeconfig --context my\\ context"
: > "${CALLS}"

# is_tty also accepts an openable /dev/tty, so on a terminal the uninstall
# confirmation would wait for input. Run install.sh in a new session, which has
# no controlling terminal: setsid on Linux, POSIX::setsid via perl elsewhere.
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
# stored_token: the base64 value in the token Secret.
stored_token() { sed -n 's/^  CLOUDROOM_TOKEN: //p' "${STATE}/secret-cloudroom-token"; }

# reset: an empty cluster with two nodes. A node file holds the addresses of the node as <type>=<address>. The policy
# must skip hostnames, also one that looks like an address, and IPv6 addresses. It lists a repeated address once.
reset() {
  command rm -f -r "${STATE}"
  mkdir -p "${STATE}"
  printf '%s\n' Hostname=node-a InternalIP=198.51.100.10 ExternalIP=203.0.113.10 > "${STATE}/node-node-a"
  printf '%s\n' Hostname=192.0.2.99 InternalIP=192.0.2.20 InternalIP=2001:db8::20 ExternalIP=192.0.2.20 > "${STATE}/node-node-b"
}
# check_no_secret <label> <text>: the secrets must be absent in clear and in base64.
check_no_secret() {
  local secret secrets=("${AUTHKEY}" "$(b64 "${AUTHKEY}")" "${AUTHKEY2}" "$(b64 "${AUTHKEY2}")")
  if [[ -e "${STATE}/secret-cloudroom-token" ]]; then
    secrets+=("$(stored_token)" "$(stored_token | base64 -d)")
  fi
  for secret in "${secrets[@]}"; do
    if [[ "$2" == *"${secret}"* ]]; then fail "a secret appears in $1"; fi
  done
}
# expect <0|1> <expected output substring or ""> -- <install.sh args...>; the writes of this run are in ${WRITES}.
expect() {
  local want_rc="$1" want_text="$2" rc=0
  shift 3
  : > "${WRITES}"
  OUT="$("${NOTTY[@]}" "${INSTALL}" "$@" < /dev/null 2>&1)" || rc=$?
  if [[ "${rc}" != "${want_rc}" || "${OUT}" != *"${want_text}"* ]]; then
    fail "(rc=${rc}, want ${want_rc} '${want_text}'): $*"
  fi
  check_no_secret "the output" "${OUT}"
  check_no_secret "the kubectl arguments" "$(cat "${CALLS}")"
}
# refuse <expected output substring> -- <install.sh args...>: the run fails before any cluster write.
refuse() {
  expect 1 "$@"
  if [[ -s "${WRITES}" ]]; then fail "wrote before the refusal: $(cat "${WRITES}")"; fi
}
expect_writes() {
  if [[ "$(cat "${WRITES}")" != "$1" ]]; then fail "expected the writes '$1', got '$(cat "${WRITES}")'"; fi
}
manifest_has() {
  if ! grep -Fq -- "$1" "${STATE}/manifests"; then fail "the manifests lack: $1"; fi
}
# The match is on the node name that the installer checks. The hostname label can differ.
manifest_has_node() {
  manifest_has "requiredDuringSchedulingIgnoredDuringExecution: {nodeSelectorTerms: [{matchFields: [{key: metadata.name, operator: In, values: [\"$1\"]}]}]}"
}
workload="apply configmap-cloudroom-serve
apply networkpolicy-cloudroom
apply persistentvolumeclaim-cloudroom
apply deployment-cloudroom"

expect 0 "Usage:" -- --help
expect 1 "Unknown argument: --host" -- --host example.test

# First install: a missing key refuses, a supplied key installs.
reset
refuse "Set TS_AUTHKEY or pass --ts-authkey-file" --
printf '%s\n' "${AUTHKEY}" > "${TMP}/authkey"
: > "${TMP}/empty"
TS_AUTHKEY=$' \n' refuse "Set TS_AUTHKEY or pass --ts-authkey-file" --
# An operator can pass the key by mistake. "expect" checks that the message does not repeat it.
refuse "--ts-authkey-file must name a readable file" -- --ts-authkey-file "${AUTHKEY}"
refuse "Tailscale auth key file is empty" -- --ts-authkey-file "${TMP}/empty"
expect 0 "Cloudroom is ready" -- --ts-authkey-file "${TMP}/authkey"
expect_writes "apply namespace-cloudroom
create secret-cloudroom-token
create secret-cloudroom-tailscale
${workload}"
[[ "${OUT}" == *"  kubectl ${target} -n cloudroom get secret cloudroom-token -o jsonpath="* ]] || fail "the output lacks the command that reads the token"
[[ "${OUT}" == *"  netcup-kube app secret cloudroom token ${target} --namespace cloudroom"$'\n'* ]] || fail "the output lacks the app command that copies the token"
[[ "${OUT}" == *"  kubectl ${target} -n cloudroom logs deployment/cloudroom -c tailscale"* ]] || fail "the output lacks the sidecar log command"
grep -Fqx "  TS_AUTHKEY: $(b64 "${AUTHKEY}")" "${STATE}/secret-cloudroom-tailscale" || fail "the auth key is not stored"
stored_token | base64 -d | grep -Eqx '[0-9a-f]{64}' || fail "the token is not 64 hexadecimal characters"
if grep -Eq 'nodeSelector|affinity:' "${STATE}/manifests"; then fail "a node selection without --node"; fi

# Pod security: pod-level settings apply to every container, so no container may override them.
container() { awk -v name="$1" '/^      [a-zA-Z]/{on=0} /^        - name: /{on=($3==name)} on' "${STATE}/manifests"; }
[[ "$(sed -n 's/^        - name: //p' "${STATE}/manifests" | tr '\n' ' ')" == "volume cloudroom tailscale data run serve authkey " ]] ||
  fail "unexpected containers or volumes"
for setting in "automountServiceAccountToken: false" "runAsNonRoot: true" "runAsUser: 1000" "runAsGroup: 1000" "type: RuntimeDefault"; do
  manifest_has "${setting}"
  [[ "$(grep -c "${setting%%:*}:" "${STATE}/manifests")" == 1 || "${setting}" == type:* ]] || fail "${setting%%:*} is overridden"
done
[[ "$(grep -c seccompProfile "${STATE}/manifests")" == 1 ]] || fail "seccompProfile is overridden"
for name in volume cloudroom tailscale; do
  for setting in "allowPrivilegeEscalation: false" 'drop: ["ALL"]' "requests: {cpu: " "limits: {cpu: "; do
    container "${name}" | grep -Fq "${setting}" || fail "container ${name} lacks: ${setting}"
  done
done
if grep -Eiq 'add:|privileged:|hostNetwork|hostPath|hostPID|funnel|__' "${STATE}/manifests"; then fail "a forbidden setting or an open placeholder"; fi
[[ "$(sed -n 's/^kind: //p' "${STATE}/manifests" | tr '\n' ' ')" == "ConfigMap NetworkPolicy PersistentVolumeClaim Deployment " ]] ||
  fail "unexpected kinds, for example a Service or an Ingress"

# Access boundary.
core="$(container cloudroom)"
sidecar="$(container tailscale)"
[[ "${core}" == *$'name: CLOUDROOM_LISTEN\n              value: "127.0.0.1:9840"'* ]] || fail "Core does not listen on loopback"
[[ "${core}" == *$'name: CLOUDROOM_REMOTE_CONTROL_DIR\n              value: ""\n'* ]] || fail "Remote Control is not off by default"
if grep -Eiq 'ts_|tailscale|/data' <<< "${core}"; then fail "Core has Tailscale settings or state"; fi
[[ "$(grep -c 'name: data' <<< "${core}")" == "$(grep -c 'subPath: ' <<< "${core}")" ]] || fail "Core mounts the whole volume"
# The image passes TS_AUTHKEY to a process as an argument, so the value must be a path.
[[ "${sidecar}" == *$'name: TS_AUTHKEY\n              value: file:/etc/cloudroom-auth/TS_AUTHKEY\n'* ]] || fail "TS_AUTHKEY is not a file reference"
[[ "${sidecar}" == *"{name: authkey, mountPath: /etc/cloudroom-auth, readOnly: true}"* ]] || fail "the sidecar does not mount the auth key"
[[ "$(grep -c 'name: authkey' "${STATE}/manifests")" == 2 ]] || fail "another container mounts the auth key"
[[ "$(grep cloudroom-tailscale "${STATE}/manifests")" == "            secretName: cloudroom-tailscale" ]] || fail "unexpected references to the auth key Secret"
[[ "${sidecar}" == *$'name: TS_ENABLE_HEALTH_CHECK\n              value: "true"'* ]] || fail "the sidecar health check is off"
[[ "${sidecar}" == *$'name: TS_LOCAL_ADDR_PORT\n              value: "127.0.0.1:9002"'* ]] || fail "the sidecar health check does not listen on loopback"
[[ "$(grep -A 3 'readinessProbe:' <<< "${sidecar}")" == *'"http://127.0.0.1:9002/readyz"'* ]] || fail "the sidecar has no readiness probe"
[[ "${sidecar}" == *$'name: TS_KUBE_SECRET\n              value: ""'* ]] || fail "TS_KUBE_SECRET is not an empty string"
[[ "${sidecar}" == *$'name: TS_AUTH_ONCE\n              value: "true"'* ]] || fail "TS_AUTH_ONCE is not true"
if grep -Fq "CLOUDROOM_TOKEN" <<< "${sidecar}"; then fail "the sidecar has the token"; fi
manifest_has '"Proxy": "http://127.0.0.1:9840"'
manifest_has "policyTypes: [Ingress, Egress]"
if grep -q 'ingress:' "${STATE}/manifests"; then fail "the NetworkPolicy allows ingress"; fi
egress="    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports:
        - {protocol: UDP, port: 53}
        - {protocol: TCP, port: 53}
    - to:
        - ipBlock:
            cidr: 0.0.0.0/0
            except: [10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16, 100.64.0.0/10, 192.0.2.20/32, 198.51.100.10/32, 203.0.113.10/32]"
[[ "$(awk '/^---$/{on=0} on; /^  egress:$/{on=1}' "${STATE}/manifests")" == "${egress}" ]] || fail "unexpected egress rules"
# The probe reads the token inside its own process.
probe="$(grep -A 12 'readinessProbe:' <<< "${core}")"
[[ "${probe}" == *'os.environ["CLOUDROOM_TOKEN"]'* && "${probe}" != *'$'* ]] || fail "the probe command expands the token"
if grep -q livenessProbe "${STATE}/manifests"; then fail "a liveness probe"; fi

# Start commands. Agents can write to the home, so its content must not block the pod.
# script <container>: the shell script in the command of this container.
script() { container "$1" | awk 'on==1 && !/^              /{on=2} on==1{print substr($0, 15)} !on && /^            - \|$/{on=1}'; }
init="$(script volume)"
# run_init <case>: runs the init script on the volume ${TMP}/<case>.
run_init() {
  mkdir -p "${TMP}/$1/home"
  OUT="$(sh -c "${init/\/data/${TMP}/$1}" 2>&1)" || fail "the init container fails with .claude as: $1"
}
run_init absent
run_init absent
for directory in code home/.claude history cache tmp tailscale; do
  [[ -d "${TMP}/absent/${directory}" ]] || fail "the init container does not create ${directory}"
done
mkdir -p "${TMP}/link/home" "${TMP}/file/home"
ln -s missing "${TMP}/link/home/.claude"
echo keep > "${TMP}/file/home/.claude"
run_init link
run_init file
[[ "$(readlink "${TMP}/link/home/.claude")" == missing ]] || fail "the init container replaced a link"
[[ "$(cat "${TMP}/file/home/.claude")" == keep ]] || fail "the init container replaced a file"

mkdir -p "${TMP}/core-bin"
# One skill fails after a part of its output.
cat > "${TMP}/core-bin/room-cli" << 'EOF'
#!/bin/sh
echo "skill $1"
[ "$1" != --mac-skill ]
EOF
cat > "${TMP}/core-bin/cloudroom" << 'EOF'
#!/bin/sh
echo "Core started with ${CLOUDROOM_TOKEN-no token}, $(command -v claude)"
EOF
# The Remote Control server fails at once. The second sleep stops the calling loop, so that the test finishes.
cat > "${TMP}/core-bin/claude" << 'EOF'
#!/bin/sh
echo "$0 in $PWD: $* (${CLOUDROOM_TOKEN-no token}, input '$(cat)')" >> "${SERVER_LOG}"
exit 1
EOF
cat > "${TMP}/core-bin/sleep" << 'EOF'
#!/bin/sh
echo "sleep $*" >> "${SERVER_LOG}"
[ "$(grep -c '^sleep' "${SERVER_LOG}")" -lt 2 ] || kill "$PPID"
EOF
chmod +x "${TMP}/core-bin/"*
export SERVER_LOG="${TMP}/server-log"
# run_core <case>: runs the start script of Core with the home and history of ${TMP}/<case>. The output of the
# background loop can come after the output of Core.
run_core() {
  : > "${SERVER_LOG}"
  OUT="$(HOME="${TMP}/$1/home" CLOUDROOM_STATE_DIR="${TMP}/$1/history" PATH="${TMP}/core-bin:${PATH}" \
    CLOUDROOM_TOKEN=token sh -c "$(script cloudroom)" 2>&1 <<< inherited)" || fail "the start script fails: $1"
  [[ "${OUT}" == *"Core started with token, ${TMP}/core-bin/claude"* ]] || fail "Core does not start with its token and PATH: $1"
}
expect_server_log() {
  if [[ "$(cat "${SERVER_LOG}")" != "$1" ]]; then fail "expected the server log '$1', got '$(cat "${SERVER_LOG}")'"; fi
}
skills="${TMP}/absent/home/.claude/skills"
mkdir -p "${skills}/room-cli" "${skills}/cloud-mac"
echo keep | tee "${skills}/room-cli/SKILL.md" "${TMP}/link-target" > "${skills}/cloud-mac/SKILL.md"
# A link in place of the temporary file. A FIFO needs the same removal, but would hang this test on a regression.
ln -s "${TMP}/link-target" "${skills}/cloud-mac/SKILL.md.new"
run_core absent
[[ "$(cat "${TMP}/link-target")" == keep ]] || fail "the start script wrote through a link"
[[ "$(cat "${TMP}/absent/history/previews/setup.json")" == '{"host":null,"socket":"/run/cloudroom/preview.sock","agent_uid":1000,"tunnel":true}' ]] ||
  fail "unexpected preview setup"
[[ "$(cat "${TMP}/absent/home/.agents/skills/room-cli/SKILL.md")" == "skill --room-cli-skill" ]] || fail "a skill is missing"
[[ "$(cat "${skills}/room-cli/SKILL.md")" == keep ]] || fail "an existing skill was replaced"
[[ "$(cat "${skills}/cloud-mac/SKILL.md")" == "skill --mac-skill-stub" ]] || fail "cloud-mac was not replaced"
[[ "${OUT}" == *"could not write ${skills}/user-computer/SKILL.md"* ]] || fail "no warning for the failed skill"
[[ ! -e "${skills}/user-computer/SKILL.md" ]] || fail "a truncated skill is in place"
for name in link file; do
  # A file in place of the state directory makes the preview step fail too.
  rmdir "${TMP}/${name}/history"
  : > "${TMP}/${name}/history"
  run_core "${name}"
  [[ "${OUT}" == *"could not write ${TMP}/${name}/history/previews/setup.json"*"could not write ${TMP}/${name}/home/.claude/"* ]] ||
    fail "no warnings for the unusable paths: ${name}"
done

# Remote Control. The server starts again after each exit, and no failure stops Core.
CLOUDROOM_REMOTE_CONTROL_DIR="" run_core absent
expect_server_log ""
folder="${TMP}/absent/code"
home_bin="${TMP}/absent/home/.local/bin"
# The server uses the claude of the image, or the version in the home if that exists.
for bin in "${TMP}/core-bin" "${home_bin}"; do
  if [[ "${bin}" == "${home_bin}" ]]; then
    mkdir -p "${home_bin}"
    cp "${TMP}/core-bin/claude" "${home_bin}/claude"
  fi
  server="${bin}/claude in ${folder}: remote-control --name cloudroom --capacity 3 (no token, input '')"
  CLOUDROOM_REMOTE_CONTROL_DIR="${folder}" run_core absent
  expect_server_log "${server}
sleep 30
${server}
sleep 30"
  [[ "${OUT}" == *"The next start is in 30 seconds"* ]] || fail "the log does not name the next start"
done
CLOUDROOM_REMOTE_CONTROL_DIR="${TMP}/missing" run_core absent
expect_server_log "sleep 30
sleep 30"
[[ "${OUT}" == *"${TMP}/missing"* ]] || fail "the log does not name the missing folder"

# Reruns keep the token, the key and the claim.
token="$(stored_token)"
expect 0 "Cloudroom is ready" -- --storage 40Gi
expect_writes "apply namespace-cloudroom
${workload}"
manifest_has 'storage: "20Gi"'
[[ "${OUT}" == *"keeps its size of 20Gi"* ]] || fail "the output does not name the kept size"
TS_AUTHKEY=" ${AUTHKEY2}"$'\n' expect 0 "" --
expect_writes "apply namespace-cloudroom
replace secret-cloudroom-tailscale
${workload}"
grep -Fqx "  TS_AUTHKEY: $(b64 "${AUTHKEY2}")" "${STATE}/secret-cloudroom-tailscale" || fail "the auth key is not replaced"
[[ "$(stored_token)" == "${token}" ]] || fail "a rerun changed the token"
# The app command accepts one kubeconfig file, so a path list prints only the kubectl command.
list="${TMP}/first:${TMP}/kubeconfig"
KUBECONFIG="${list}" STUB_KUBECONFIG="${list}" expect 0 "  KUBECONFIG=${list} kubectl --context my\\ context -n cloudroom get secret cloudroom-token" --
[[ "${OUT}" != *"app secret"* ]] || fail "an app command for a path list"

# A failed read never leads to a new token.
for read in "get secret cloudroom-token" "get secret cloudroom-tailscale" "get pvc cloudroom" "get nodes"; do
  STUB_FAIL="${read}" TS_AUTHKEY="${AUTHKEY}" refuse "Restore the cluster access and rerun" --
done
STUB_FAIL="get node node-a" TS_AUTHKEY="${AUTHKEY}" refuse "Restore the cluster access and rerun" -- --node node-a

# Without a node address, the policy would leave the nodes reachable.
reset
printf '%s\n' Hostname=node-a InternalIP=2001:db8::10 > "${STATE}/node-node-a"
: > "${STATE}/node-node-b"
TS_AUTHKEY="${AUTHKEY}" refuse "No node has an IPv4 address" --

# An interrupted install completes on a rerun and keeps the token.
reset
STUB_FAIL_WRITE=secret-cloudroom-tailscale TS_AUTHKEY="${AUTHKEY}" expect 1 "" --
token="$(stored_token)"
TS_AUTHKEY="${AUTHKEY}" expect 0 "Cloudroom is ready" --
expect_writes "apply namespace-cloudroom
create secret-cloudroom-tailscale
${workload}"
[[ "$(stored_token)" == "${token}" ]] || fail "the rerun after an interruption changed the token"
STUB_FAIL="rollout status" expect 1 "logs deployment/cloudroom" --

# A dry run reads the cluster and writes nothing. It generates a token, which must not appear.
# expect_dry_run <install.sh args...>
expect_dry_run() {
  DRY_RUN=true CONFIRM=true TS_AUTHKEY="${AUTHKEY}" expect 0 "Dry run: nothing was changed" -- "$@"
  expect_writes ""
  [[ "${OUT}" == *"[DRY_RUN]"* ]] || fail "the dry run shows no commands"
  if [[ "${OUT}" == *"is ready"* || "${OUT}" == *"is uninstalled"* ]]; then fail "the dry run reports a result"; fi
  if grep -Eq '[0-9a-f]{64}|CLOUDROOM_TOKEN:' <<< "${OUT}"; then fail "the dry run prints a token"; fi
}
reset
expect_dry_run
expect_dry_run --uninstall

# Option values. An unsafe value refuses before any cluster call.
reset
export TS_AUTHKEY="${AUTHKEY}"
for option in "--namespace|a lowercase DNS label" "--storage|a whole number with Mi, Gi or Ti" "--node|a lowercase node name"; do
  for value in $'x"\ny' "a b" "-x" ""; do
    : > "${CALLS}"
    refuse "${option%%|*} must be ${option#*|}" -- "${option%%|*}" "${value}"
    [[ ! -s "${CALLS}" ]] || fail "a cluster call before the refusal of ${option%%|*}"
  done
done
: > "${CALLS}"
CLOUDROOM_NODE=$'x"\ny' refuse "--node must be a lowercase node name" --
[[ ! -s "${CALLS}" ]] || fail "a cluster call before the refusal of CLOUDROOM_NODE"
for value in code/my-project $'/code/x"\ny'; do
  : > "${CALLS}"
  CLOUDROOM_REMOTE_CONTROL_DIR="${value}" refuse "CLOUDROOM_REMOTE_CONTROL_DIR must be an absolute path that contains only letters, digits, ., _, - and /" --
  [[ ! -s "${CALLS}" ]] || fail "a cluster call before the refusal of CLOUDROOM_REMOTE_CONTROL_DIR"
done
# The path can contain the text of a placeholder.
CLOUDROOM_REMOTE_CONTROL_DIR=/code/My-project_1.0/__NODE__ expect 0 "" --
manifest_has 'value: "/code/My-project_1.0/__NODE__"'
reset
refuse "--node must be" -- --node
STUB_NAMESPACE=rooms-2 expect 0 "" -- --namespace=rooms-2 --storage=500Mi --node=node-a
[[ "${OUT}" == *"  netcup-kube app secret cloudroom token ${target} --namespace rooms-2"$'\n'* ]] || fail "the app command does not name the namespace of the run"
manifest_has 'namespace: "rooms-2"'
manifest_has 'storage: "500Mi"'
manifest_has_node node-a
reset
STORAGE=30Gi expect 0 "" --
manifest_has 'storage: "30Gi"'

# Node selection.
reset
refuse "Node node-c does not exist" -- --node node-c
CLOUDROOM_NODE=node-a STUB_SCHEDULED_NODE=node-b expect 0 "" -- --node node-b
manifest_has_node node-b
CLOUDROOM_NODE=node-b expect 0 "" --
manifest_has_node node-b
CLOUDROOM_NODE=node-a refuse "requires a data migration" --

# Uninstall.
refuse "requires CONFIRM=true" -- --uninstall
CONFIRM=true expect 0 "  kubectl ${target} -n cloudroom delete pvc/cloudroom secret/cloudroom-token secret/cloudroom-tailscale" -- --uninstall
expect_writes "delete --ignore-not-found=true --cascade=foreground deployment/cloudroom -n cloudroom
delete --ignore-not-found=true networkpolicy/cloudroom configmap/cloudroom-serve -n cloudroom"
[[ "${OUT}" == *"Cloudroom is uninstalled. The PVC and the Secrets stay"* ]] || fail "the output lacks the uninstall result"
[[ "${OUT}" == *"  kubectl ${target} delete namespace cloudroom"* ]] || fail "the output lacks the command that deletes the namespace"
unset TS_AUTHKEY
expect 0 "Cloudroom is ready" --

# The backup script of the README. A failed step must not reach the copy, and must keep the earlier archive.
mkdir -p "${TMP}/backup-bin" "${TMP}/backup"
cat > "${TMP}/backup-bin/kubectl" << 'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${CALLS}"
case "$*" in
  *" apply -f -") cat > /dev/null ;;
  *" exec "*) if [[ "${STUB_FAIL:-}" == truncate ]]; then echo partial; else echo history | gzip; fi ;;
esac
[[ -z "${STUB_FAIL:-}" || "$*" != *"${STUB_FAIL}"* ]]
EOF
chmod +x "${TMP}/backup-bin/kubectl"
awk '/^## /{on=($2=="Backup")} on && /^```$/{exit} on && code; on && /^```bash$/{code=1}' "${SCRIPT_DIR}/README.md" > "${TMP}/backup.sh"
# run_backup <0|1>: runs the script in ${TMP}/backup, which holds an earlier archive.
run_backup() {
  local rc=0
  : > "${CALLS}"
  echo earlier > "${TMP}/backup/cloudroom-history.tgz"
  OUT="$(cd "${TMP}/backup" && PATH="${TMP}/backup-bin:${PATH}" bash "${TMP}/backup.sh" 2>&1)" || rc=1
  [[ "${rc}" == "$1" ]] || fail "the backup script ends with ${rc}, want $1 (failure: ${STUB_FAIL:-none})"
  [[ "$(ls "${TMP}/backup")" == cloudroom-history.tgz ]] || fail "the backup script leaves a temporary file"
  grep -Fq "delete pod cloudroom-backup" "${CALLS}" || fail "the backup script leaves its pod"
}
run_backup 0
[[ "$(gzip -dc < "${TMP}/backup/cloudroom-history.tgz")" == history ]] || fail "the backup script does not replace the archive"
[[ "$(tail -n 2 "${CALLS}")" == *"--replicas=1"* ]] || fail "the backup script does not start Core"
for failure in "--replicas=0" "wait --for=delete" " exec " truncate; do
  STUB_FAIL="${failure}" run_backup 1
  [[ "$(cat "${TMP}/backup/cloudroom-history.tgz")" == earlier ]] || fail "a failed backup destroys the earlier archive: ${failure}"
  if grep -Fq -- "--replicas=1" "${CALLS}"; then fail "the backup script continues after: ${failure}"; fi
  if [[ "${failure}" == -* || "${failure}" == wait* ]] && grep -Fq " exec " "${CALLS}"; then fail "a copy while Core can run: ${failure}"; fi
done

if ((fails > 0)); then
  echo "${fails} check(s) failed"
  exit 1
fi
echo "cloudroom: all checks passed"

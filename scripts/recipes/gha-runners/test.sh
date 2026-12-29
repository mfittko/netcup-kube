#!/usr/bin/env bash
# Offline input/chart checks and real-binary lifecycle wiring smoke.
# State-policy cases live in internal/recipes/gharunners/lifecycle_test.go.
# Stub helm/kubectl on PATH, with DRY_RUN except where the sent YAML is checked:
# nothing reaches a cluster. tests/integration/smoke.sh runs it in CI.
# Usage: scripts/recipes/gha-runners/test.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL="${SCRIPT_DIR}/install.sh"
TMP="$(mktemp -d)"
trap 'command rm -f -r "${TMP}"' EXIT
export NETCUP_KUBE_BIN="${NETCUP_KUBE_BIN:-${SCRIPT_DIR}/../../../bin/netcup-kube}"
# Some checks run from another directory.
[[ "${NETCUP_KUBE_BIN}" == /* ]] || NETCUP_KUBE_BIN="${PWD}/${NETCUP_KUBE_BIN}"
[[ -x "${NETCUP_KUBE_BIN}" ]] || {
  echo "Build bin/netcup-kube before running these checks" >&2
  exit 1
}

mkdir -p "${TMP}/bin"
# These external-command fakes exercise the actual hidden command, never a helper stub.
cat > "${TMP}/bin/helm" << 'EOF'
#!/usr/bin/env bash
[[ "${KUBECONFIG}" == "${STUB_KUBECONFIG:-${CALLS%/calls}/kubeconfig}" ]] || exit 1
printf 'helm fixture-kubeconfig %s\n' "$*" >> "${CALLS}"
if [[ "$1" == upgrade ]]; then cat >> "${STUB_STDIN_LOG:-/dev/null}"; fi
case "$1 ${2:-}" in
  "get values")
    if [[ "$3" == other ]]; then
      [[ "${HELM_DRIVER}" == configmap ]] || exit 1
      echo '{"githubConfigUrl":"https://github.com/o/other"}'
      exit 0
    fi
    [[ "$3" == app ]] || exit 1
    cat << STUB_JSON
{"githubConfigUrl":"https://github.com/o/app","runnerScaleSetName":"app","githubConfigSecret":"gha-app-github"}
STUB_JSON
    ;;
  *) exit 0 ;;
esac
EOF
cat > "${TMP}/bin/kubectl" << 'EOF'
#!/usr/bin/env bash
[[ "${KUBECONFIG}" == "${STUB_KUBECONFIG:-${CALLS%/calls}/kubeconfig}" ]] || exit 1
printf 'kubectl fixture-kubeconfig %s\n' "$*" >> "${CALLS}"
if [[ "$*" == "config current-context" ]]; then
  # Like kubectl, an unset context is an error.
  [[ -n "${STUB_CONTEXT}" ]] || { echo "error: current-context is not set" >&2 && exit 1; }
  echo "${STUB_CONTEXT}"
fi
if [[ "${STUB_READ_FAILURE:-false}" == true && "$1" == get ]]; then
  echo "fixture-canary" >&2
  exit 1
fi
if [[ "$1 ${2:-}" == "get secrets" || "$1 ${2:-}" == "get secrets,configmaps" ]]; then
  if [[ "${STUB_OTHER:-false}" == true ]]; then
    echo '{"items":[{"kind":"ConfigMap","metadata":{"name":"sh.helm.release.v1.other.v1","namespace":"arc-runners","labels":{"name":"other","owner":"helm"}}}]}'
  elif [[ "${STUB_INSTALLED:-false}" == true ]]; then
    cat << 'STUB_JSON'
{"items":[{"kind":"Secret","metadata":{"name":"sh.helm.release.v1.app.v1","namespace":"arc-runners","labels":{"name":"app","owner":"helm","status":"unknown"}}}]}
STUB_JSON
  else
    printf '{"items":[]}'
  fi
fi
if [[ "$1" == apply ]]; then cat >> "${STUB_STDIN_LOG:-/dev/null}"; fi
# The answers have the shape that kubectl prints for exactly these jsonpath queries.
if [[ "$*" == *jsonpath=* ]]; then
  if [[ -n "${STUB_FAIL:-}" && "$*" == *"${STUB_FAIL}"* ]]; then exit 1; fi
  case "$*" in
    'get nodes -o jsonpath={range .items[*]}{.metadata.name}{range .status.addresses[*]} {.type}={.address}{end}{"\n"}{end} --ignore-not-found') printf '%s' "${STUB_NODES}" ;;
    '-n default get service kubernetes -o jsonpath={.spec.clusterIP}|{.spec.ports[*].port} --ignore-not-found') printf '%s' "${STUB_SERVICE}" ;;
    '-n default get endpointslices -l kubernetes.io/service-name=kubernetes -o jsonpath={range .items[?(@.addressType=="IPv4")]}{.endpoints[*].addresses[*]}|{.ports[*].port}{"\n"}{end} --ignore-not-found') printf '%s' "${STUB_SLICES}" ;;
    *)
      echo "unexpected query: $*" >&2
      exit 1
      ;;
  esac
fi
exit 0
EOF
chmod +x "${TMP}/bin/helm" "${TMP}/bin/kubectl"
: > "${TMP}/kubeconfig"
mkdir "${TMP}/live"
: > "${TMP}/live/kubeconfig"
: > "${TMP}/empty-token"

# Most cases pass a token; it must never appear in the output.
SENTINEL="fixture-canary"
export PATH="${TMP}/bin:${PATH}" DRY_RUN=true KUBECONFIG="${TMP}/kubeconfig" GITHUB_PAT="${SENTINEL}" CALLS="${TMP}/calls" HELM_DRIVER=""
unset STUB_INSTALLED STUB_OTHER STUB_READ_FAILURE STUB_STDIN_LOG STUB_FAIL STUB_KUBECONFIG NETCUP_KUBE_CONFIG_SOURCE
export STUB_CONTEXT="fixture-context"
export STUB_NODES=$'node-a InternalIP=192.0.2.10 ExternalIP=203.0.113.10 Hostname=node-a\nnode-b InternalIP=192.0.2.11 InternalIP=2001:db8::11 ExternalIP=192.0.2.11 Hostname=192.0.2.99\n'
export STUB_SERVICE='10.43.0.1|443' STUB_SLICES=$'192.0.2.10 192.0.2.11|6443\n192.0.2.12|7443 8443\n'
# Inherited Helm target overrides would make install.sh refuse before any stub runs.
for name in $(compgen -e); do
  if [[ "${name}" == HELM_KUBE* ]]; then unset "${name}"; fi
done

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
# expect <0|1> <expected output substring or ""> -- <install.sh args...>
# A refused run (rc 1) must stop before any mutation, so it prints no DRY_RUN line.
expect() {
  local want_rc="$1" want_text="$2" rc=0
  shift 3
  OUT="$("${NOTTY[@]}" "${INSTALL}" "$@" < /dev/null 2>&1)" || rc=$?
  if [[ "${rc}" != "${want_rc}" || "${OUT}" != *"${want_text}"* ]]; then
    fail "(rc=${rc}, want ${want_rc} '${want_text}'): $*"
  elif [[ "${rc}" == 1 && "${OUT}" == *"[DRY_RUN]"* ]]; then
    fail "mutated before refusing: $*"
  elif [[ "${OUT}" == *"${SENTINEL}"* ]]; then
    fail "token printed: $*"
  fi
}

# Resource quantities (each flag is checked; the forms run through --cpu-request).
for q in 1 500m 2 2Gi 2560Mi 1.5 512M 1k; do
  expect 0 "" -- --repo o/app --cpu-request "${q}"
done
for q in "" 2GB '4Gi"' abc -1 512K; do
  expect 1 "--cpu-request must be a Kubernetes quantity" -- --repo o/app "--cpu-request=${q}"
done
for flag in --cpu-limit --memory-request --memory-limit; do
  expect 1 "${flag} must be a Kubernetes quantity" -- --repo o/app "${flag}=abc"
done

# Runner counts.
for n in 0 1 2 10; do
  expect 0 "" -- --repo o/app "--max-runners=${n}" --min-runners=0
done
for n in 08 00 "" -1 1.5; do
  expect 1 "must be whole numbers without leading zeros" -- --repo o/app "--max-runners=${n}"
done

# Repository.
for r in mfittko/verkaufswerkstatt a/b o-1/r_2.x; do
  expect 0 "runner scale set x for ${r}" -- --repo "${r}" --name x
done
expect 1 "--repo <owner/name> is required" -- --repo= --name x
for r in ../x ./x o/.. o/. noslash a/b/c; do
  expect 1 "invalid --repo (expected owner/name): ${r}" -- --repo "${r}" --name x
done

# Scale set name: the default is the repo name; at most 45 characters (chart limit).
name45="$(printf 'a%.0s' {1..45})"
expect 0 "runner scale set verkaufswerkstatt for" -- --repo mfittko/verkaufswerkstatt
expect 0 "runner scale set ${name45} for" -- --repo o/app --name "${name45}"
expect 1 "--name must be at most 45 characters" -- --repo o/app --name "${name45}a"
expect 1 "--name must be at most 45 characters" -- --repo o/app --name "${name45}aaaaaa"
expect 1 "--name must be at most 45 characters" -- --repo o/app --name "${name45}aaaaaaa"
expect 1 "--name must be a DNS label" -- --repo o/MyRepo
# A name YAML reads as a non-string is refused, from --repo or from --name.
for n in 123 0 0x1f 0o17 0b101 1e3 1e-3 2024-01-02 y yes n no true false on off null; do
  expect 1 "--name '${n}' reads as a YAML number" -- --repo "o/${n}"
  expect 1 "pass an explicit --name" -- --repo o/app --name "${n}"
done
for n in app1 1a 123-runners yes-runner nullx 0x 1e 2024-01; do
  expect 0 "runner scale set ${n} for" -- --repo o/app --name "${n}"
done
expect 0 "runner scale set runners-123 for" -- --repo o/123 --name runners-123
long_digits="$(printf '1%.0s' {1..45})"
expect 1 "for example --name runners-${long_digits:0:37})" -- --repo "o/${long_digits}"
exponent_name="$(printf '1%.0s' {1..35})e-12345678"
expect 1 "for example --name runners-${exponent_name:0:36})" -- --repo "o/${exponent_name}"
expect 0 "runner scale set runners-${exponent_name:0:36} for" -- --repo o/app --name "runners-${exponent_name:0:36}"

# Image reference (the default IMAGE_GHA_RUNNER is the first accepted form).
for img in ghcr.io/mfittko/ci-runner:pw1.64.1-node26.10.0-pnpm10.28.2 ghcr.io/x/runner@sha256:0123abcd registry.local:5000/a/b:tag; do
  expect 0 "Pre-pulling ${img} on every node" -- --repo o/app --image "${img}"
done
expect 0 "Pre-pulling ghcr.io/mfittko/ci-runner:" -- --repo o/app
for img in "" --uninstall -h "ghcr.io/x/runner:v2 #old" "a b" $'a\nb' "{x}" "a: b" "ghcr.io/x/runner:"; do
  expect 1 "--image must be an image reference" -- --repo o/app --image "${img}"
done
for img in "" "a b" "x:"; do
  expect 1 "--prepull-image must be an image reference" -- --repo o/app --prepull-image "${img}"
done

# Container mode.
STUB_OTHER=true expect 1 "--name other (o/other)" -- --repo o/app --container-mode kubernetes
STUB_OTHER=true expect 0 "helm upgrade --install app" -- --repo o/app --container-mode runner
for m in "" docker Kubernetes; do
  expect 1 "--container-mode must be runner or kubernetes" -- --repo o/app --container-mode "${m}"
  expect 1 "--container-mode must be runner or kubernetes" -- --repo o/app "--container-mode=${m}"
done
expect 0 "(kubernetes mode, min 1, max 2)" -- --repo o/app --container-mode kubernetes
expect 0 "(runner mode, min 1, max 2)" -- --repo o/app --container-mode runner
expect 0 "(runner mode, min 1, max 2)" -- --repo o/app
[[ "${OUT}" == *"recipe_kdelete configmap gha-app-hook"* ]] || fail "dry-run does not preview the job pod template removal"

# Without DRY_RUN the stubs log their stdin, so the sent YAML is checked. These runs
# mutate, so they use their own CALLS file: the dry-run check at the end reads the other one.
sent() {
  : > "${TMP}/live/calls"
  : > "${TMP}/live/stdin"
  DRY_RUN=false CALLS="${TMP}/live/calls" KUBECONFIG="${TMP}/live/kubeconfig" STUB_STDIN_LOG="${TMP}/live/stdin" expect 0 "installed" -- "$@"
  SENT="$(cat "${TMP}/live/stdin")"
  LIVE_CALLS="$(cat "${TMP}/live/calls")"
  [[ "${LIVE_CALLS}${SENT}" != *"${SENTINEL}"* ]] || fail "token in argv or in applied YAML: $*"
  if grep -E 'image: ' <<< "${SENT}" | grep -Evq 'image: "[^"]+"$'; then fail "image value not quoted: $*"; fi
}
hook_delete="delete --ignore-not-found=true configmap gha-app-hook -n arc-runners"
sent --repo o/app --container-mode kubernetes --image r:1 --prepull-image j:1 --prepull-image r:1 --prepull-image j:2 --prepull-image j:1 --cpu-request 3 --cpu-limit 4 --memory-request 5Mi --memory-limit 5Gi
[[ "${SENT}" == *$'name: pull-0\n          image: "r:1"'*$'name: pull-1\n          image: "j:1"'*$'name: pull-2\n          image: "j:2"'* ]] || fail "pre-pull images missing or out of order"
[[ "${SENT}" != *"pull-3"* ]] || fail "duplicate pre-pull image not dropped"
# Contiguous lines bind the sizing to the $job container of job.yaml, not the runner container.
job_tpl=$'        - name: $job\n          resources:\n            requests: {cpu: "3", memory: "5Mi"}\n            limits: {cpu: "4", memory: "5Gi"}'
[[ "${SENT}" == *"name: gha-app-hook"*"job.yaml: |"*"${job_tpl}"* ]] || fail "job pod template missing or not sized"
[[ "${SENT}" == *"type: kubernetes"*"accessModes: [ReadWriteOnce]"*"storage: 10Gi"*"requiredDuringSchedulingIgnoredDuringExecution"*"topologyKey: kubernetes.io/hostname"*"actions.github.com/scale-set-name: app"*$'name: runner\n        image: "r:1"'*"ACTIONS_RUNNER_CONTAINER_HOOK_TEMPLATE"*"ACTIONS_RUNNER_REQUIRE_JOB_CONTAINER, value: \"false\""*"cpu: 100m, memory: 256Mi"*"limits: {memory: 1Gi}"*"configMap: {name: gha-app-hook}"* ]] || fail "kubernetes mode values incomplete"
[[ "${LIVE_CALLS}" != *"${hook_delete}"* ]] || fail "kubernetes mode deletes its job pod template"
# The --flag=value forms.
sent --repo o/app --container-mode=kubernetes --image r:1 --prepull-image=j:1
[[ "${SENT}" == *$'name: pull-1\n          image: "j:1"'*"type: kubernetes"* ]] || fail "--container-mode= or --prepull-image= form ignored"
sent --repo o/app --container-mode=runner --image r:1
[[ "${SENT}" == *$'name: pull-0\n          image: "r:1"'*$'name: runner\n        image: "r:1"'* && "${SENT}" != *"pull-1"* ]] || fail "runner mode images wrong"
[[ "${SENT}" != *"containerMode"* && "${SENT}" != *"gha-app-hook"* && "${SENT}" == *'memory: "4Gi"'* ]] || fail "runner mode values wrong"
[[ "${LIVE_CALLS}" == *"helm fixture-kubeconfig upgrade --install app "*"${hook_delete}"* ]] || fail "runner mode does not delete a leftover job pod template after the upgrade"
# References that YAML would read as a number or boolean stay strings.
for m in runner kubernetes; do
  sent --repo o/app --container-mode "${m}" --image 123 --prepull-image true
  [[ "${SENT}" == *$'name: pull-0\n          image: "123"'*$'name: pull-1\n          image: "true"'*$'name: runner\n        image: "123"'* ]] || fail "${m} mode does not keep a YAML-typed image reference as a string"
done

# Private egress block. With the option, exactly the reads, the label and the policies are added.
# The except list holds the node and API addresses. 192.0.2.10 and .11 are both and appear once.
policies='apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: gha-runners
  namespace: arc-runners
spec:
  podSelector: {}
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
            except: [10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16, 100.64.0.0/10, 10.43.0.1/32, 192.0.2.10/32, 192.0.2.11/32, 192.0.2.12/32, 203.0.113.10/32]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: gha-runners-api
  namespace: arc-runners
spec:
  podSelector:
    matchLabels: {actions-ephemeral-runner: "True"}
  policyTypes: [Egress]
  egress:
    - {to: [{ipBlock: {cidr: 10.43.0.1/32}}], ports: [{protocol: TCP, port: 443}]}
    - {to: [{ipBlock: {cidr: 192.0.2.10/32}}, {ipBlock: {cidr: 192.0.2.11/32}}], ports: [{protocol: TCP, port: 6443}]}
    - {to: [{ipBlock: {cidr: 192.0.2.12/32}}], ports: [{protocol: TCP, port: 7443}, {protocol: TCP, port: 8443}]}
'
call="kubectl fixture-kubeconfig"
created="${call} create -f -"$'\n'
label_and_apply="${call} label namespace arc-runners --overwrite pod-security.kubernetes.io/enforce=baseline
${call} apply -f -
"
for m in runner kubernetes; do
  sent --repo o/app --container-mode "${m}" --block-private-egress
  with_calls="${LIVE_CALLS}" with_sent="${SENT}"
  # This run without the option is also the rerun that leaves the policies and the label alone.
  sent --repo o/app --container-mode "${m}"
  if grep -Eq 'jsonpath| label |networkpolic' <<< "${LIVE_CALLS}" || [[ "${SENT}" == *NetworkPolicy* ]]; then fail "${m} mode without the option reads addresses or touches the policies"; fi
  reads="$(head -n 3 <<< "${with_calls}")"
  [[ "${reads}" == *" get nodes "*" get service kubernetes "*" get endpointslices "* ]] || fail "${m} mode does not read all addresses first"
  [[ "${with_calls}" == "${reads}"$'\n'"${LIVE_CALLS%%"${created}"*}${created}${label_and_apply}${LIVE_CALLS#*"${created}"}" ]] || fail "${m} mode: the option changes other calls or the order"
  prepull="apiVersion: apps/v1"
  [[ "${with_sent}" == "${SENT%%"${prepull}"*}${policies}${prepull}${SENT#*"${prepull}"}" ]] || fail "${m} mode: the option sends wrong policies or changes other YAML"
done
# A rerun follows changed addresses.
STUB_NODES=$'node-a InternalIP=198.51.100.7\n' STUB_SERVICE='10.96.0.1|8443' STUB_SLICES=$'198.51.100.7|9443\n' sent --repo o/app --block-private-egress
[[ "${SENT}" == *"100.64.0.0/10, 10.96.0.1/32, 198.51.100.7/32]"*"cidr: 10.96.0.1/32}}], ports: [{protocol: TCP, port: 8443}"*"cidr: 198.51.100.7/32}}], ports: [{protocol: TCP, port: 9443}"* && "${SENT}" != *"192.0.2."* && "${SENT}" != *"10.43.0.1"* ]] || fail "rerun does not update the addresses"
# Every refusal comes before the first write.
refuse_block() {
  : > "${TMP}/live/calls"
  DRY_RUN=false CALLS="${TMP}/live/calls" KUBECONFIG="${TMP}/live/kubeconfig" expect 1 "$1" -- --repo o/app --block-private-egress
  if grep -Evq ' get (nodes|service|endpointslices) ' "${TMP}/live/calls"; then fail "a call other than the address reads before refusing: $1"; fi
}
for read in "get nodes" "get service" "get endpointslices"; do
  STUB_FAIL="${read}" refuse_block "Could not read the cluster state. Nothing was changed."
done
STUB_NODES="" refuse_block "The cluster reports no nodes"
for bad in "" " Hostname=192.0.2.9" " InternalIP=2001:db8::9 Hostname=node-x" " InternalIP=192.0.2.9.example"; do
  STUB_NODES=$'node-a InternalIP=192.0.2.10\nnode-x'"${bad}"$'\nnode-z InternalIP=192.0.2.12\n' refuse_block "Node node-x has no IPv4 address"
done
for service in "" "|" "|443" "10.43.0.1|" "None|443" "2001:db8::1|443"; do
  STUB_SERVICE="${service}" refuse_block "The kubernetes service has no IPv4 address or no port"
done
for slices in "" $'|\n' $'|6443\n' $'192.0.2.10|\n' $'192.0.2.10|6443\n192.0.2.11|\n'; do
  STUB_SLICES="${slices}" refuse_block "The kubernetes service has no IPv4 endpoint or no endpoint port"
done
# A dry run reads and previews; the check at the end proves that it writes nothing.
expect 0 "[DRY_RUN] k label namespace arc-runners --overwrite pod-security.kubernetes.io/enforce=baseline" -- --repo o/app --block-private-egress
grep -Fq "kubectl fixture-kubeconfig get nodes " "${CALLS}" || fail "dry-run skips the address reads"
# An uninstall keeps the policies and the label, reads no addresses and prints the removal commands.
# uninstall_prints <KUBECONFIG> <context> <expected command start>
uninstall_prints() {
  : > "${TMP}/live/calls"
  DRY_RUN=false CONFIRM=true CALLS="${TMP}/live/calls" KUBECONFIG="$1" STUB_KUBECONFIG="$1" STUB_CONTEXT="$2" expect 0 "  $3 -n arc-runners delete networkpolicy gha-runners gha-runners-api --ignore-not-found
  $3 label namespace arc-runners pod-security.kubernetes.io/enforce-" -- --repo o/app --uninstall
  grep -Fq " delete " "${TMP}/live/calls" || fail "uninstall deleted nothing"
  if grep -Eq 'jsonpath| label |networkpolic' "${TMP}/live/calls"; then fail "uninstall reads addresses or touches the policies"; fi
}
uninstall_prints "${TMP}/live/kubeconfig" fixture-context "kubectl --kubeconfig ${TMP}/live/kubeconfig --context fixture-context"
# `netcup-kube install` puts a private file first, which is gone after the run. It always sets the source.
NETCUP_KUBE_CONFIG_SOURCE="" uninstall_prints "${TMP}/private.json:${TMP}/live/kubeconfig" fixture-context "kubectl --kubeconfig ${TMP}/live/kubeconfig --context fixture-context"
[[ "${OUT}" != *"private.json"* ]] || fail "uninstall prints the private kubeconfig"
mkdir "${TMP}/a b"
: > "${TMP}/a b/kubeconfig"
uninstall_prints "${TMP}/a b/kubeconfig" "my context" "kubectl --kubeconfig ${TMP}/a\\ b/kubeconfig --context my\\ context"
# In a direct run, the first file of a list wins, so the commands need the whole list.
uninstall_prints "${TMP}/a b/kubeconfig:${TMP}/live/kubeconfig" "my context" "KUBECONFIG=${TMP}/a\\ b/kubeconfig:${TMP}/live/kubeconfig kubectl --context my\\ context"
# The commands also work from another directory. An empty list entry stays empty, as kubectl skips it.
cd "${TMP}"
uninstall_prints live/kubeconfig fixture-context "kubectl --kubeconfig ${TMP}/live/kubeconfig --context fixture-context"
uninstall_prints ":a b/kubeconfig::${TMP}/kubeconfig:live/kubeconfig" fixture-context "KUBECONFIG=:${TMP}/a\\ b/kubeconfig::${TMP}/kubeconfig:${TMP}/live/kubeconfig kubectl --context fixture-context"
cd "${OLDPWD}"
# An unset context refuses before the confirmation, and the context read is the only call.
# uninstall_refuses <KUBECONFIG> <expected command start>
uninstall_refuses() {
  : > "${TMP}/live/calls"
  DRY_RUN=false CONFIRM=false CALLS="${TMP}/live/calls" KUBECONFIG="$1" STUB_KUBECONFIG="$1" STUB_CONTEXT="" expect 1 "Could not read the current context of $1. Nothing was changed. Set one with: $2 config use-context <context>. Then rerun the uninstall." -- --repo o/app --uninstall
  [[ "$(cat "${TMP}/live/calls")" == "${call} config current-context" ]] || fail "a call other than the context read before refusing"
}
uninstall_refuses "${TMP}/a b/kubeconfig" "kubectl --kubeconfig ${TMP}/a\\ b/kubeconfig"
uninstall_refuses "${TMP}/a b/kubeconfig:${TMP}/live/kubeconfig" "KUBECONFIG=${TMP}/a\\ b/kubeconfig:${TMP}/live/kubeconfig kubectl"
# The default needs a file in /etc, so this proves the selected path through the refusal. With the
# file present, the stub refuses the context read, and that refusal names the path too.
unset KUBECONFIG
expect 1 "/etc/rancher/k3s/k3s.yaml" -- --repo o/app --uninstall
export KUBECONFIG="${TMP}/kubeconfig"

# Token file.
expect 1 "Token file is empty" -- --repo o/app --token-file "${TMP}/empty-token"
expect 1 "--token-file requires a path" -- --repo o/app --token-file

# Install order: every node holds the image before the scale set is installed.
expect 0 "helm upgrade --install app" -- --repo o/app
[[ "${OUT}" == *"rollout status"*"helm upgrade --install app"* ]] || fail "rollout status does not precede the scale set install"

# Real binary bridge: confirmation, propagated failure, live dry-run guards and targets.
expect 1 "Unknown argument" -- --repo o/app --namespace other
expect 1 "Unknown argument" -- --repo o/app --host example.test
CONFIRM=false expect 1 "requires CONFIRM=true" -- --repo o/app --uninstall
CONFIRM=true expect 0 "secret gha-app-github" -- --repo=o/app --uninstall
[[ "${OUT}" == *"daemonset gha-app-prepull"*"configmap gha-app-hook"*"secret gha-app-github"* ]] || fail "uninstall cleanup incomplete or out of order"
STUB_INSTALLED=true CONFIRM=true expect 0 "helm uninstall app" -- --repo o/app --uninstall
STUB_READ_FAILURE=true CONFIRM=true expect 1 "could not list runner release" -- --repo o/app --uninstall
NETCUP_KUBE_BIN="${TMP}/missing" expect 0 "Usage:" -- --help
# The help wraps its lines, so compare with whitespace collapsed.
help_text="$(tr -s ' \n' ' ' <<< "${OUT}")"
for text in \
  "service account can read every Secret in arc-runners and execute commands in other runner pods" \
  "If any scale set uses kubernetes mode, all scale sets in arc-runners must belong to one repository" \
  "Installs check Helm releases in both Secrets and ConfigMaps"; do
  [[ "${help_text}" == *"${text}"* ]] || fail "--help does not state the trust boundary of kubernetes mode: ${text}"
done
NETCUP_KUBE_BIN="${TMP}/missing" expect 1 "Build bin/netcup-kube" -- --repo o/app
grep -Fq "kubectl fixture-kubeconfig get secrets,configmaps --namespace arc-runners --selector owner=helm -o json" "${CALLS}" || fail "missing live Helm storage guard in dry-run"
grep -Fq "kubectl fixture-kubeconfig get autoscalingrunnerset app --namespace arc-runners --ignore-not-found=true -o json" "${CALLS}" || fail "missing exact live RunnerSet target"
if grep -Eq ' (apply|create|replace|delete|label|uninstall|upgrade) ' "${CALLS}"; then fail "dry-run mutated"; fi
if grep -Fq "${SENTINEL}" "${CALLS}"; then fail "token in argv"; fi

if ((fails > 0)); then
  echo "${fails} check(s) failed"
  exit 1
fi
echo "gha-runners: all checks passed"

#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="$(cd "${SCRIPT_DIR}/../.." && pwd)"
# shellcheck disable=SC1091
source "${SCRIPTS_DIR}/lib/common.sh"
# shellcheck disable=SC1091
source "${SCRIPTS_DIR}/recipes/lib.sh"

usage() {
  cat << 'EOF'
Install self-hosted GitHub Actions runners for one repository, using the
Actions Runner Controller (ARC) in runner scale set mode.

Usage:
  netcup-kube install gha-runners --repo <owner/name> [options]
  netcup-kube install gha-runners --repo <owner/name> --uninstall

Options:
  --repo <owner/name>       GitHub repository the runners serve (required).
  --name <name>             Scale set name, which is also the runs-on label (default: the repo name).
                            Must be a lowercase DNS label (letters, digits, '-') of at most
                            45 characters. A name that YAML reads as a number, boolean, null
                            or date (for example 123, true, no) is refused.
                            A repo whose name does not fit needs an explicit --name.
  --image <repo:tag>        Runner image (default: IMAGE_GHA_RUNNER from recipes.conf).
  --container-mode <mode>   runner (default): jobs run in the runner pod, on --image.
                            kubernetes: a job with `container: <image>` runs in its own pod
                            on that image. A job without it runs in the small runner pod, which
                            suits only light jobs (for example a step that picks the image tag).
                            In kubernetes mode the runner's service account can read every
                            Secret in arc-runners and execute commands in other runner pods.
                            If any scale set uses kubernetes mode, all scale sets in arc-runners
                            must belong to one repository.
                            Use the same HELM_DRIVER storage backend for every install.
                            Switching backends hides earlier releases from this check.
  --prepull-image <ref>     Extra image to pre-pull on every node (repeatable). Use it for
                            the job images of the kubernetes mode.
  --min-runners <n>         Idle runners kept ready (default: 1).
  --max-runners <n>         Concurrent runners (default: 2).
  --cpu-request <q>         CPU request per job (default: 1).
  --cpu-limit <q>           CPU limit per job (default: 2).
  --memory-request <q>      Memory request per job (default: 3584Mi).
  --memory-limit <q>        Memory limit per job (default: 4Gi).
                            In runner mode they size the runner pod. In kubernetes mode they
                            size the job pod, and the runner pod gets a small fixed size.
  --block-private-egress    Block private networks, the nodes, the API server addresses and all
                            ingress for every pod in arc-runners, also for the scale sets of
                            other repositories. Other public IPv4 addresses and the cluster DNS
                            stay reachable. Only runner pods reach the Kubernetes API. Pods on
                            the host network, privileged pods and host path volumes are refused.
                            Rerun with this option after a node or API address changes. A rerun
                            without it keeps the block.
                            Limits and removal: docs/cli-contract.md.
  --token-file <path>       File with a GitHub token for ARC (see Credentials).
  --uninstall               Remove this repo's scale set, its secret, its job pod template and its
                            image pre-pull.
                            The shared controller and the block of --block-private-egress stay.
                            The output shows the commands that remove the block.
  -h, --help                Show this help.

Credentials:
  ARC needs a fine-grained personal access token for the repository with
  "Administration: Read and write" (repository runners). Pass it with
  --token-file or the GITHUB_PAT environment variable. It is stored only in a
  Kubernetes Secret and never printed. On a later run without a token, the
  existing Secret is reused when the scale set release exists or the Secret
  was written for the same --repo.

Environment:
  KUBECONFIG          Kubeconfig to use. If not set, defaults to /etc/rancher/k3s/k3s.yaml (on the node).
  GITHUB_PAT          GitHub token (alternative to --token-file).

Notes:
  - The controller runs in namespace arc-systems, the runners in arc-runners.
    The namespaces are fixed: the common --namespace and --host options are not accepted.
  - Two repos with the same name under different owners need distinct --name values.
  - Runners are ephemeral. In runner mode each job gets a fresh pod from the runner image.
    In kubernetes mode a job with `container: <image>` runs in its own pod on that image.
  - A DaemonSet pre-pulls the runner image and every --prepull-image on every node. A job
    image that is not passed with --prepull-image is pulled when the job starts.
  - In a workflow, use: runs-on: <name>
  - Kubernetes mode keeps one runner per node, because the job pod must run on its
    runner's node (the work volume is ReadWriteOnce). The work volume is a 10Gi
    ephemeral claim on the default StorageClass.
EOF
}

REPO=""
NAME=""
IMAGE="${IMAGE_GHA_RUNNER}"
MIN_RUNNERS="1"
MAX_RUNNERS="2"
CPU_REQUEST="1"
CPU_LIMIT="2"
MEMORY_REQUEST="3584Mi"
MEMORY_LIMIT="4Gi"
TOKEN_FILE=""
TOKEN_FILE_GIVEN="false"
UNINSTALL="false"
BLOCK_PRIVATE_EGRESS="false"
CONTAINER_MODE="runner"
PREPULL_IMAGES=()
CONTROLLER_NS="${NAMESPACE_ARC_SYSTEMS}"
RUNNER_NS="${NAMESPACE_ARC_RUNNERS}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo)
      shift
      REPO="${1:-}"
      ;;
    --repo=*) REPO="${1#*=}" ;;
    --name)
      shift
      NAME="${1:-}"
      ;;
    --name=*) NAME="${1#*=}" ;;
    --image)
      shift
      IMAGE="${1:-}"
      ;;
    --image=*) IMAGE="${1#*=}" ;;
    --container-mode)
      shift
      CONTAINER_MODE="${1:-}"
      ;;
    --container-mode=*) CONTAINER_MODE="${1#*=}" ;;
    --prepull-image)
      shift
      PREPULL_IMAGES+=("${1:-}")
      ;;
    --prepull-image=*) PREPULL_IMAGES+=("${1#*=}") ;;
    --min-runners)
      shift
      MIN_RUNNERS="${1:-}"
      ;;
    --min-runners=*) MIN_RUNNERS="${1#*=}" ;;
    --max-runners)
      shift
      MAX_RUNNERS="${1:-}"
      ;;
    --max-runners=*) MAX_RUNNERS="${1#*=}" ;;
    --cpu-request)
      shift
      CPU_REQUEST="${1:-}"
      ;;
    --cpu-request=*) CPU_REQUEST="${1#*=}" ;;
    --cpu-limit)
      shift
      CPU_LIMIT="${1:-}"
      ;;
    --cpu-limit=*) CPU_LIMIT="${1#*=}" ;;
    --memory-request)
      shift
      MEMORY_REQUEST="${1:-}"
      ;;
    --memory-request=*) MEMORY_REQUEST="${1#*=}" ;;
    --memory-limit)
      shift
      MEMORY_LIMIT="${1:-}"
      ;;
    --memory-limit=*) MEMORY_LIMIT="${1#*=}" ;;
    --token-file)
      shift
      TOKEN_FILE="${1:-}"
      TOKEN_FILE_GIVEN="true"
      ;;
    --token-file=*)
      TOKEN_FILE="${1#*=}"
      TOKEN_FILE_GIVEN="true"
      ;;
    --block-private-egress) BLOCK_PRIVATE_EGRESS="true" ;;
    --uninstall) UNINSTALL="true" ;;
    -h | --help | help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      usage
      exit 1
      ;;
  esac
  shift || true
done

[[ -n "${REPO}" ]] || die "--repo <owner/name> is required"
REPO_OWNER="${REPO%%/*}"
REPO_NAME="${REPO#*/}"
if ! [[ "${REPO}" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] ||
  [[ "${REPO_OWNER}" == "." || "${REPO_OWNER}" == ".." || "${REPO_NAME}" == "." || "${REPO_NAME}" == ".." ]]; then
  die "invalid --repo (expected owner/name): ${REPO}"
fi
NAME="${NAME:-${REPO_NAME}}"
[[ "${NAME}" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || die "--name must be a DNS label (lowercase letters, digits, '-'): ${NAME}"
# The gha-runner-scale-set chart caps runnerScaleSetName at 45 characters; this also
# keeps the pre-pull label value gha-<name>-prepull within the 63-character label limit.
((${#NAME} <= 45)) || die "--name must be at most 45 characters: ${NAME}"
# The chart renders runnerScaleSetName unquoted, so a name that YAML reads as a
# number, boolean, null or date would reach the scale set as a non-string.
YAML_TYPED_RE='^([0-9]+|0x[0-9a-f]+|0o[0-7]+|0b[01]+|[0-9]+e-?[0-9]+|[0-9]{4}-[0-9]{1,2}-[0-9]{1,2}|y|yes|n|no|true|false|on|off|null)$'
if [[ "${NAME}" =~ ${YAML_TYPED_RE} ]]; then
  suggested_name="${NAME:0:37}"
  suggested_name="${suggested_name%-}"
  die "--name '${NAME}' reads as a YAML number, boolean, null or date; pass an explicit --name that YAML reads as a string (for example --name runners-${suggested_name})"
fi
[[ "${CONTAINER_MODE}" == "runner" || "${CONTAINER_MODE}" == "kubernetes" ]] ||
  die "--container-mode must be runner or kubernetes: '${CONTAINER_MODE}'"
# Images go into double-quoted YAML strings, so allow only reference characters.
IMAGE_RE='^[A-Za-z0-9][A-Za-z0-9._/:@-]*$'
check_image() {
  [[ "$2" =~ ${IMAGE_RE} && "$2" != *: ]] || die "$1 must be an image reference (for example registry/repo:tag or repo@sha256:...): '$2'"
}
check_image --image "${IMAGE}"
for ref in ${PREPULL_IMAGES[@]+"${PREPULL_IMAGES[@]}"}; do
  check_image --prepull-image "${ref}"
done
COUNT_RE='^(0|[1-9][0-9]*)$'
[[ "${MIN_RUNNERS}" =~ ${COUNT_RE} && "${MAX_RUNNERS}" =~ ${COUNT_RE} ]] || die "--min-runners and --max-runners must be whole numbers without leading zeros"
((MIN_RUNNERS <= MAX_RUNNERS)) || die "--min-runners must not exceed --max-runners"
# Kubernetes quantity: the values go into quoted YAML, so reject anything else.
QUANTITY_RE='^[0-9]+(\.[0-9]+)?(m|k|[KMGTPE]i|[MGTPE])?$'
check_quantity() {
  [[ "$2" =~ ${QUANTITY_RE} ]] || die "$1 must be a Kubernetes quantity (for example 500m, 2, 2Gi): '$2'"
}
check_quantity --cpu-request "${CPU_REQUEST}"
check_quantity --cpu-limit "${CPU_LIMIT}"
check_quantity --memory-request "${MEMORY_REQUEST}"
check_quantity --memory-limit "${MEMORY_LIMIT}"

recipe_require_binary
recipe_check_kubeconfig
need_cmd helm

SECRET="gha-${NAME}-github"
PREPULL="gha-${NAME}-prepull"
HOOK_CM="gha-${NAME}-hook"

# Go owns the complete live-state guard and credential lifecycle, including dry-run reads.
# Uninstall confirms first; Go runs the ownership and provenance reads after confirmation
# and mutates nothing when it refuses.
operation_args=(--repo "${REPO}" --name "${NAME}" --namespace "${RUNNER_NS}" --controller-namespace "${CONTROLLER_NS}")
[[ "${DRY_RUN:-false}" != "true" ]] || operation_args+=(--dry-run)
if [[ "${UNINSTALL}" == "true" ]]; then
  # Only `netcup-kube install` sets the source. It puts a file that is private to this run first.
  config="${KUBECONFIG}"
  [[ -z "${NETCUP_KUBE_CONFIG_SOURCE+set}" ]] || config="${KUBECONFIG##*:}"
  # Absolute paths, because the operator can run the printed commands from another directory.
  files="" rest="${config}:"
  while [[ -n "${rest}" ]]; do
    file="${rest%%:*}" rest="${rest#*:}"
    [[ -z "${file}" || "${file}" == /* ]] || file="${PWD}/${file}"
    files+=":${file}"
  done
  printf -v kubectl 'kubectl --kubeconfig %q' "${files#:}"
  [[ "${config}" != *:* ]] || printf -v kubectl 'KUBECONFIG=%q kubectl' "${files#:}"
  context="$(k config current-context)" ||
    die "Could not read the current context of ${config}. Nothing was changed. Set one with: ${kubectl} config use-context <context>. Then rerun the uninstall."
  printf -v kubectl '%s --context %q' "${kubectl}" "${context}"
  recipe_confirm_or_die "Uninstall runner scale set '${NAME}' (repo ${REPO}) from namespace ${RUNNER_NS}"
  "${NETCUP_KUBE_BIN}" recipe-internal gha-runners-uninstall "${operation_args[@]}" --confirmed
  echo "If --block-private-egress was used, its policies and label stay, because other scale sets can use ${RUNNER_NS}."
  echo "Remove them for all scale sets with:"
  echo "  ${kubectl} -n ${RUNNER_NS} delete networkpolicy gha-runners gha-runners-api --ignore-not-found"
  echo "  ${kubectl} label namespace ${RUNNER_NS} pod-security.kubernetes.io/enforce-"
  exit 0
fi

if [[ "${BLOCK_PRIVATE_EGRESS}" == "true" ]]; then
  # These reads and refusals come before the first write. Only IPv4: the policies allow no IPv6 egress.
  ipv4='([0-9]{1,3}\.){3}[0-9]{1,3}'
  nodes="$(read_object get nodes \
    -o 'jsonpath={range .items[*]}{.metadata.name}{range .status.addresses[*]} {.type}={.address}{end}{"\n"}{end}')"
  [[ -n "${nodes}" ]] || die "The cluster reports no nodes, so the policies cannot block them. Nothing was changed. Check: kubectl get nodes -o wide"
  blocked_cidrs=""
  while read -r node addresses; do
    cidrs="$(tr ' ' '\n' <<< "${addresses}" | sed -nE "s/^(InternalIP|ExternalIP)=(${ipv4})\$/\2\/32/p")"
    [[ -n "${cidrs}" ]] || die "Node ${node} has no IPv4 address, so the policies cannot block it. Nothing was changed. Check its InternalIP and ExternalIP with: kubectl get nodes -o wide. Then rerun the install."
    blocked_cidrs+="${cidrs}"$'\n'
  done <<< "${nodes}"

  # One line per target: "<address> <address>...|<port> <port>...".
  api_re="^${ipv4}( ${ipv4})*\|[0-9]+( [0-9]+)*\$"
  api_service="$(read_object -n default get service kubernetes -o 'jsonpath={.spec.clusterIP}|{.spec.ports[*].port}')"
  [[ "${api_service}" =~ ${api_re} ]] ||
    die "The kubernetes service has no IPv4 address or no port, so the runner pods could not reach the API server. Nothing was changed. Check: kubectl -n default get service kubernetes"
  api_slices="$(read_object -n default get endpointslices -l kubernetes.io/service-name=kubernetes \
    -o 'jsonpath={range .items[?(@.addressType=="IPv4")]}{.endpoints[*].addresses[*]}|{.ports[*].port}{"\n"}{end}')"
  api_egress=""
  while read -r target; do
    [[ "${target}" =~ ${api_re} ]] ||
      die "The kubernetes service has no IPv4 endpoint or no endpoint port, so the runner pods could not reach the API server. Nothing was changed. Check: kubectl -n default get endpointslices -l kubernetes.io/service-name=kubernetes"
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
fi

if [[ "${TOKEN_FILE_GIVEN}" == "true" ]]; then
  operation_args+=(--token-file "${TOKEN_FILE}")
fi
"${NETCUP_KUBE_BIN}" recipe-internal gha-runners-credentials "${operation_args[@]}" --container-mode "${CONTAINER_MODE}"

if [[ "${BLOCK_PRIVATE_EGRESS}" == "true" ]]; then
  log "Blocking private egress and all ingress for every pod in ${RUNNER_NS}"
  # A pod on the host network is outside every NetworkPolicy, and baseline refuses it.
  run k label namespace "${RUNNER_NS}" --overwrite pod-security.kubernetes.io/enforce=baseline
  # gha-runners selects all pods, because job pods carry no scale set label.
  run k apply -f - << EOF
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: gha-runners
  namespace: ${RUNNER_NS}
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
            except: [10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16, 100.64.0.0/10, ${blocked_cidrs}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: gha-runners-api
  namespace: ${RUNNER_NS}
spec:
  podSelector:
    matchLabels: {actions-ephemeral-runner: "True"}
  policyTypes: [Egress]
  egress:${api_egress}
EOF
fi

log "Installing/Upgrading the ARC controller in namespace ${CONTROLLER_NS}"
run helm upgrade --install arc \
  oci://ghcr.io/actions/actions-runner-controller-charts/gha-runner-scale-set-controller \
  --namespace "${CONTROLLER_NS}" \
  --version "${CHART_VERSION_ARC}" \
  --wait \
  --timeout 5m

ALL_IMAGES=("${IMAGE}")
for ref in ${PREPULL_IMAGES[@]+"${PREPULL_IMAGES[@]}"}; do
  [[ " ${ALL_IMAGES[*]} " == *" ${ref} "* ]] || ALL_IMAGES+=("${ref}")
done
PULL_CONTAINERS=""
for i in "${!ALL_IMAGES[@]}"; do
  PULL_CONTAINERS+="        - name: pull-${i}
          image: \"${ALL_IMAGES[i]}\"
          imagePullPolicy: IfNotPresent
          command: [\"true\"]
          resources: {requests: {cpu: 1m, memory: 8Mi}}
"
done

log "Pre-pulling ${ALL_IMAGES[*]} on every node"
run k apply -f - << EOF
apiVersion: apps/v1
kind: DaemonSet
metadata:
  name: ${PREPULL}
  namespace: ${RUNNER_NS}
spec:
  selector:
    matchLabels: {app: ${PREPULL}}
  template:
    metadata:
      labels: {app: ${PREPULL}}
    spec:
      initContainers:
${PULL_CONTAINERS}      containers:
        - name: pause
          image: "registry.k8s.io/pause:3.10"
          resources: {requests: {cpu: 1m, memory: 8Mi}, limits: {memory: 16Mi}}
EOF

# A pod turns ready only after its init containers pulled the images, so the
# scale set is installed only once every node holds them.
log "Waiting for the image pull on every node"
run k -n "${RUNNER_NS}" rollout status "daemonset/${PREPULL}" --timeout=15m

if [[ "${CONTAINER_MODE}" == "kubernetes" ]]; then
  # The container hook merges this template into each job pod ($job is the job container).
  log "Writing the job pod template to ConfigMap ${RUNNER_NS}/${HOOK_CM}"
  run k apply -f - << EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: ${HOOK_CM}
  namespace: ${RUNNER_NS}
data:
  job.yaml: |
    spec:
      containers:
        - name: \$job
          resources:
            requests: {cpu: "${CPU_REQUEST}", memory: "${MEMORY_REQUEST}"}
            limits: {cpu: "${CPU_LIMIT}", memory: "${MEMORY_LIMIT}"}
EOF
  # The scheduler does not see the job pod, which lands on the runner's node,
  # so at most one runner per node keeps room for its job.
  MODE_VALUES="containerMode:
  type: kubernetes
  kubernetesModeWorkVolumeClaim:
    accessModes: [ReadWriteOnce]
    resources: {requests: {storage: 10Gi}}
template:
  spec:
    affinity:
      podAntiAffinity:
        requiredDuringSchedulingIgnoredDuringExecution:
          - topologyKey: kubernetes.io/hostname
            labelSelector:
              matchLabels: {actions.github.com/scale-set-name: ${NAME}}
    containers:
      - name: runner
        image: \"${IMAGE}\"
        imagePullPolicy: IfNotPresent
        command: [\"/home/runner/run.sh\"]
        env:
          - {name: ACTIONS_RUNNER_CONTAINER_HOOK_TEMPLATE, value: /home/runner/hook/job.yaml}
          # Light jobs (tag lookup, aggregate checks) may run in the runner pod itself.
          - {name: ACTIONS_RUNNER_REQUIRE_JOB_CONTAINER, value: \"false\"}
        volumeMounts:
          - {name: hook-template, mountPath: /home/runner/hook, readOnly: true}
        resources:
          requests: {cpu: 100m, memory: 256Mi}
          limits: {memory: 1Gi}
    volumes:
      - name: hook-template
        configMap: {name: ${HOOK_CM}}"
else
  MODE_VALUES="template:
  spec:
    containers:
      - name: runner
        image: \"${IMAGE}\"
        imagePullPolicy: IfNotPresent
        command: [\"/home/runner/run.sh\"]
        resources:
          requests: {cpu: \"${CPU_REQUEST}\", memory: \"${MEMORY_REQUEST}\"}
          limits: {cpu: \"${CPU_LIMIT}\", memory: \"${MEMORY_LIMIT}\"}"
fi

log "Installing/Upgrading runner scale set ${NAME} for ${REPO} (${CONTAINER_MODE} mode, min ${MIN_RUNNERS}, max ${MAX_RUNNERS})"
run helm upgrade --install "${NAME}" \
  oci://ghcr.io/actions/actions-runner-controller-charts/gha-runner-scale-set \
  --namespace "${RUNNER_NS}" \
  --version "${CHART_VERSION_ARC}" \
  --wait \
  --timeout 5m \
  --values - << EOF
githubConfigUrl: https://github.com/${REPO}
githubConfigSecret: ${SECRET}
runnerScaleSetName: ${NAME}
minRunners: ${MIN_RUNNERS}
maxRunners: ${MAX_RUNNERS}
controllerServiceAccount:
  namespace: ${CONTROLLER_NS}
  name: arc-gha-rs-controller
${MODE_VALUES}
EOF
[[ "${CONTAINER_MODE}" == "kubernetes" ]] || run recipe_kdelete configmap "${HOOK_CM}" -n "${RUNNER_NS}"

log "Runner scale set ${NAME} installed."
echo
echo "Use it in a workflow of ${REPO}:"
echo "  runs-on: ${NAME}"
[[ "${CONTAINER_MODE}" == "kubernetes" ]] && echo "  container: <image>   (on every job that needs more than the runner pod)"
echo
echo "Check the listener and runners:"
echo "  kubectl get pods -n ${CONTROLLER_NS}"
echo "  kubectl get pods -n ${RUNNER_NS}"

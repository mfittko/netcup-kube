#!/usr/bin/env bash
# Offline checks of the stalwart recipe with a stub kubectl that keeps the cluster state in files, and of the backup
# scripts with a stub rclone that serves a local directory.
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
# STUB_SCHEDULED_NODE and STUB_COPY_NODE are the nodes of new claims, on the mail node and on the backup node.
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
  "get secret "* | "get pvc "* | "rollout status "* | "create configmap "*)
    if [[ "${ns}" != "${STUB_NAMESPACE:-stalwart}" ]]; then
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
  "create configmap stalwart-backup --from-file="*" --dry-run=client -o yaml")
    directory="${4#--from-file=}"
    [[ "$(ls "${directory}" | tr '\n' ' ')" == "lib.sh pull.sh " ]]
    printf 'kind: ConfigMap\nmetadata:\n  name: %s\n' "$3"
    ;;
  "get secret "*" -o name --ignore-not-found" | "get node "*" -o name --ignore-not-found" | "get crd "*" -o name --ignore-not-found")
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
          size="$(awk -F '[ "]+' -v name="${object#*-}" '/^  name: /{current=$3} /^ *storage: / && current == name {print $3}' "${STATE}/stdin")"
          claim="${STATE}/pvc-${object#*-}"
          node="${STUB_SCHEDULED_NODE:-}"
          [[ "${object}" != *-copy ]] || node="${STUB_COPY_NODE:-}"
          if [[ -e "${claim}" ]]; then
            read -r current _ < "${claim}"
            # Kubernetes refuses to shrink a claim.
            [[ "${size}" == "${current}" ]]
          else
            echo "${size} ${node}" > "${claim}"
          fi
          ;;
        "apply statefulset-"*)
          sed '/^# Backup on a second node/,$d' "${STATE}/stdin" > "${STATE}/manifests"
          sed -n '/^# Backup on a second node/,$p' "${STATE}/stdin" > "${STATE}/backup"
          ;;
        "apply prometheusrule-"*) [[ -e "${STATE}/crd-prometheusrules.monitoring.coreos.com" ]] ;;
      esac
    done
    ;;
  "rollout status statefulset/stalwart --timeout="* | "rollout status deployment/stalwart-backup --timeout="*) ;;
  "delete --ignore-not-found=true "*)
    if [[ "$*" == *prometheusrule* && ! -e "${STATE}/crd-prometheusrules.monitoring.coreos.com" ]]; then
      echo "stub: the server doesn't have a resource type prometheusrule" >&2
      exit 1
    fi
    echo "$*" >> "${WRITES}"
    ;;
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
unset DRY_RUN CONFIRM STORAGE STALWART_NODE STALWART_BACKUP_NODE STALWART_HOST
unset STUB_FAIL STUB_NAMESPACE STUB_SCHEDULED_NODE STUB_COPY_NODE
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
# reset: an empty cluster with three nodes and with Prometheus.
reset() {
  command rm -f -r "${STATE}"
  mkdir -p "${STATE}"
  : > "${STATE}/node-node-a"
  : > "${STATE}/node-node-b"
  : > "${STATE}/node-node-d"
  : > "${STATE}/crd-prometheusrules.monitoring.coreos.com"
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
# backup_has <count> <text>: this number of lines in the backup part, apart from the indentation.
backup_has() {
  local count
  count="$(sed 's/^[ -]*//' "${STATE}/backup" | grep -Fxc -e "$2" || true)"
  [[ "${count}" == "$1" ]] || fail "the backup part has ${count} times instead of $1: $2"
}
args=(--node node-a --backup-node node-b --host mail.example.com)
workload="apply configmap-stalwart-backup
apply configmap-stalwart
apply persistentvolumeclaim-stalwart
apply service-stalwart
apply statefulset-stalwart
apply ingress-stalwart
apply persistentvolumeclaim-stalwart-backup
apply storageclass-stalwart-backup-copy
apply persistentvolumeclaim-stalwart-backup-copy
apply deployment-stalwart-backup
apply service-stalwart-backup
apply networkpolicy-stalwart-backup
apply cronjob-stalwart-backup-copy"
alert="apply prometheusrule-stalwart-backup"

reset
expect 0 "Usage:" -- --help
expect 1 "Unknown argument: --admin-host" -- --admin-host mail.example.com

# Option values. A missing or malformed value refuses before any cluster call.
refuse_early "--node must be a lowercase node name" -- --backup-node node-b --host mail.example.com
refuse_early "--backup-node must be a lowercase node name" -- --node node-a --host mail.example.com
refuse_early "--host must be a lowercase host name" -- --node node-a --backup-node node-b
for value in $'x"\ny' "a b" "-x" "Node" "*.example.com" ""; do
  refuse_early "--node must be a lowercase node name" -- "${args[@]}" --node "${value}"
  refuse_early "--backup-node must be a lowercase node name" -- "${args[@]}" --backup-node "${value}"
  refuse_early "--host must be a lowercase host name" -- "${args[@]}" --host "${value}"
  refuse_early "--storage must be a whole number with Mi, Gi or Ti" -- "${args[@]}" --storage "${value}"
  refuse_early "--namespace must be a lowercase DNS label" -- "${args[@]}" --namespace "${value}"
done
for value in localhost mail..example.com mail.example.com. https://mail.example.com 192.0.2.1 mail-.example.com mail.müller.example; do
  refuse_early "--host must be a lowercase host name" -- "${args[@]}" --host "${value}"
done
# In this macOS locale, [a-z] matches uppercase letters. A machine without the locale uses C.
LC_ALL=en_US.US-ASCII refuse_early "--node must be" -- "${args[@]}" --node nodeB
LC_ALL=en_US.US-ASCII refuse_early "--backup-node must be" -- "${args[@]}" --backup-node nodeB
LC_ALL=en_US.US-ASCII refuse_early "--host must be" -- "${args[@]}" --host mail.eXample.com
for value in 0Gi 20G 1.5Gi; do refuse_early "--storage must be" -- "${args[@]}" --storage "${value}"; done
STALWART_NODE="a b" refuse_early "--node must be" -- --backup-node node-b --host mail.example.com
STALWART_BACKUP_NODE="a b" refuse_early "--backup-node must be" -- --node node-a --host mail.example.com
STALWART_HOST="a b" refuse_early "--host must be" -- --node node-a --backup-node node-b
STORAGE=big refuse_early "--storage must be" -- "${args[@]}"
refuse_early "--backup-node must differ from --node" -- "${args[@]}" --backup-node node-a

# The cluster state can refuse too, before any write.
refuse "Node node-c does not exist" -- "${args[@]}" --node node-c
refuse "Node node-c does not exist" -- "${args[@]}" --backup-node node-c
for read in "get secret stalwart-recovery" "get pvc stalwart -o" "get pvc stalwart-backup -o" "get pvc stalwart-backup-copy -o" \
  "get node node-a" "get node node-b" "get crd prometheusrules"; do
  STUB_FAIL="${read}" refuse "Restore the cluster access and rerun" -- "${args[@]}"
done

# First install.
STUB_SCHEDULED_NODE=node-a STUB_COPY_NODE=node-b expect 0 "Stalwart is ready" -- "${args[@]}"
expect_writes "apply namespace-stalwart
create secret-stalwart-recovery
${workload}
${alert}"
expect_edge mail.example.com
stored_credential | base64 -d | grep -Eqx 'admin:[0-9a-f]{64}' || fail "the credential is not admin and 64 hexadecimal characters"
kubectl="kubectl --kubeconfig ${TMP}/kubeconfig --context my\\ context"
[[ "${OUT}" == *"  ${kubectl} -n stalwart delete secret/stalwart-recovery"$'\n'"     ${kubectl} -n stalwart rollout restart statefulset/stalwart"* ]] ||
  fail "the output lacks the commands that remove the recovery administrator"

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
  '{name: backup, mountPath: /var/backups/stalwart}' \
  $'name: backup\n          persistentVolumeClaim:\n            claimName: stalwart-backup' \
  $'config.json: |\n    {"@type": "RocksDb", "path": "/var/lib/stalwart"}' \
  "automountServiceAccountToken: false" \
  "runAsNonRoot: true" \
  "runAsUser: 2000" \
  "runAsGroup: 2000" \
  "fsGroup: 2000" \
  "allowPrivilegeEscalation: false" \
  $'capabilities:\n              drop: ["ALL"]\n              add: ["NET_BIND_SERVICE"]' \
  "requests: {memory: 512Mi}" \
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
if grep -Eiq 'privileged:|hostNetwork|hostPath|hostPID|NodePort|LoadBalancer|__' "${STATE}/manifests" "${STATE}/backup"; then fail "a forbidden setting or an open placeholder"; fi

# Backup. The server and the prune run on the mail node, and only the copy job runs on the backup node.
# shellcheck disable=SC1091
rclone="$(source "${SCRIPT_DIR}/../recipes.conf" && echo "${IMAGE_RCLONE}")"
[[ "${rclone}" =~ ^docker\.io/rclone/rclone:[0-9]+\.[0-9]+\.[0-9]+@sha256:[0-9a-f]{64}$ ]] || fail "the rclone image has no version and digest: ${rclone}"
backup_nodes="$(sed -En -e 's/^kind: (Deployment|CronJob)$/\1/p' -e 's/^ *affinity: .*key: metadata\.name, operator: In, values: \["(.*)"\].*/\1/p' "${STATE}/backup" | tr '\n' ' ')"
[[ "${backup_nodes}" == "Deployment node-a CronJob node-b " ]] || fail "wrong backup nodes: ${backup_nodes}"
script_volumes="$(sed 's/^[ -]*//' "${STATE}/backup" | tr '\n' ' ' | grep -Eo 'kind: (Deployment|CronJob)|name: scripts configMap: name: [^ ]+' | tr '\n' ' ')"
[[ "${script_volumes}" == "kind: Deployment name: scripts configMap: name: stalwart-backup kind: CronJob name: scripts configMap: name: stalwart-backup " ]] ||
  fail "wrong scripts volumes: ${script_volumes}"
backup_has 3 "image: \"${rclone}\""
backup_has 3 'securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}'
backup_has 2 "securityContext: {runAsNonRoot: true, runAsUser: 2000, runAsGroup: 2000, fsGroup: 2000, seccompProfile: {type: RuntimeDefault}}"
backup_has 2 "automountServiceAccountToken: false"
for setting in \
  "provisioner: rancher.io/local-path" \
  "reclaimPolicy: Retain" \
  "volumeBindingMode: WaitForFirstConsumer" \
  "storageClassName: stalwart-backup-copy" \
  'args: [serve, webdav, /backup, --addr, ":8080", --read-only, --dir-cache-time, 0s]' \
  "{name: backup, mountPath: /backup, readOnly: true}" \
  "sh -euc '. /scripts/lib.sh; prune /backup 2' || echo \"The deletion of old backups FAILED\"" \
  "policyTypes: [Ingress]" \
  "{protocol: TCP, port: 8080}" \
  'schedule: "30 4,10,16,22 * * *"' \
  "timeZone: Etc/UTC" \
  "concurrencyPolicy: Forbid" \
  "activeDeadlineSeconds: 18000" \
  'command: [sh, /scripts/pull.sh, "src:", /copies]' \
  '{name: RCLONE_CONFIG_SRC_URL, value: "http://stalwart-backup:8080"}' \
  "{name: copies, mountPath: /copies}" \
  "claimName: stalwart-backup" \
  "claimName: stalwart-backup-copy" \
  "release: kube-prometheus-stack" \
  ') > 36 * 3600' \
  'kube_cronjob_status_last_successful_time{namespace="stalwart", cronjob="stalwart-backup-copy"}' \
  'kube_cronjob_created{namespace="stalwart", cronjob="stalwart-backup-copy"}'; do
  backup_has 1 "${setting}"
done
[[ "$(cat "${STATE}/backup")" == *$'  podSelector:\n    matchLabels:\n      app: stalwart-backup\n  policyTypes: [Ingress]\n  ingress:\n    - from:\n        - podSelector:\n            matchLabels:\n              app: stalwart-backup-copy\n      ports:\n'* ]] ||
  fail "the NetworkPolicy does not allow only the copy job"

# Reruns keep the Secret and the claim. The operator deletes the Secret after the first sign-in, and it must not return.
credential="$(stored_credential)"
expect 0 "The existing PVC stalwart keeps its size of 20Gi" -- "${args[@]}" --storage 40Gi
expect_writes "apply namespace-stalwart
${workload}
${alert}"
manifest_has 'storage: "20Gi"'
[[ "$(stored_credential)" == "${credential}" ]] || fail "a rerun changed the credential"
# An interrupted first install and a deleted claim both leave a Secret without a claim.
command rm -f "${STATE}/pvc-stalwart"
STUB_SCHEDULED_NODE=node-a expect 0 "Stalwart is ready" -- "${args[@]}"
expect_writes "apply namespace-stalwart
${workload}
${alert}"
[[ "$(stored_credential)" == "${credential}" ]] || fail "a rerun without a claim changed the credential"
# Without the CRD, the rest of the backup is still installed.
command rm -f "${STATE}/secret-stalwart-recovery" "${STATE}/crd-prometheusrules.monitoring.coreos.com"
expect 0 "Stalwart is ready" -- "${args[@]}"
expect_writes "apply namespace-stalwart
${workload}"
[[ ! -e "${STATE}/secret-stalwart-recovery" ]] || fail "a rerun with a claim created the Secret again"
if [[ "${OUT}" == *"stalwart-recovery"* ]]; then fail "the output names a recovery administrator that does not exist"; fi

# Nodes of the claims.
refuse "The PVC stalwart is on node node-a" -- "${args[@]}" --node node-d
refuse "The PVC stalwart-backup-copy is on node node-b" -- "${args[@]}" --backup-node node-d
command rm -f "${STATE}/pvc-stalwart"
refuse "The PVC stalwart-backup is on node node-a" -- "${args[@]}" --node node-d

# Environment and namespace. The flags take precedence.
reset
STUB_NAMESPACE=mail-2 STORAGE=30Gi STALWART_NODE=node-a STALWART_BACKUP_NODE=node-b STALWART_HOST=other.example.com \
  expect 0 "" -- --namespace=mail-2 --node=node-b --backup-node=node-d --host=mail.example.com
manifest_has 'namespace: "mail-2"'
manifest_has 'storage: "30Gi"'
manifest_has_node node-b
grep -q 'values: \["node-d"\]' "${STATE}/backup" || fail "--backup-node does not take precedence"
backup_has 1 'kube_cronjob_created{namespace="mail-2", cronjob="stalwart-backup-copy"}'
expect_edge mail.example.com
reset
STALWART_NODE=node-a STALWART_BACKUP_NODE=node-b STALWART_HOST=other.example.com expect 0 "" --
manifest_has_node node-a
grep -q 'values: \["node-b"\]' "${STATE}/backup" || fail "STALWART_BACKUP_NODE has no effect"
expect_edge other.example.com

# A pod that does not start.
STUB_FAIL="rollout status statefulset" expect 1 "logs statefulset/stalwart" -- "${args[@]}"
expect_edge ""
STUB_FAIL="rollout status deployment" expect 1 "describe pod -l app=stalwart-backup" -- "${args[@]}"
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
CONFIRM=true STUB_FAIL="get crd" refuse "Restore the cluster access and rerun" -- --uninstall
# Without the context, the printed commands could reach another cluster.
CONFIRM=true STUB_FAIL="config current-context" refuse "Could not read the current context of ${TMP}/kubeconfig. Nothing was changed." -- --uninstall
server_deletions="delete --ignore-not-found=true --cascade=foreground statefulset/stalwart -n stalwart
delete --ignore-not-found=true ingress/stalwart service/stalwart configmap/stalwart -n stalwart"
backup_deletions="delete --ignore-not-found=true cronjob/stalwart-backup-copy deployment/stalwart-backup service/stalwart-backup networkpolicy/stalwart-backup configmap/stalwart-backup -n stalwart"
CONFIRM=true expect 0 "The PVCs and the Secret stay" -- --uninstall
expect_writes "${server_deletions}
delete --ignore-not-found=true prometheusrule/stalwart-backup -n stalwart
${backup_deletions}"
expect_edge ""
for text in \
  "  ${kubectl} -n stalwart delete pvc/stalwart pvc/stalwart-backup secret/stalwart-recovery" \
  "volume=\"\$(${kubectl} -n stalwart get pvc stalwart-backup-copy -o jsonpath='{.spec.volumeName}')\"" \
  "  ${kubectl} -n stalwart delete pvc/stalwart-backup-copy" \
  "  ${kubectl} delete pv \"\${volume}\"" \
  "sudo sh -c 'rm -r /var/lib/rancher/k3s/storage/*_stalwart_stalwart-backup-copy'" \
  "  ${kubectl} delete namespace stalwart" \
  "  ${kubectl} delete storageclass stalwart-backup-copy"; do
  [[ "${OUT}" == *"${text}"* ]] || fail "the uninstall output lacks: ${text}"
done
command rm -f "${STATE}/crd-prometheusrules.monitoring.coreos.com"
CONFIRM=true expect 0 "Stalwart is uninstalled" -- --uninstall
expect_writes "${server_deletions}
${backup_deletions}"

# Backup scripts. The clock, the free space, the lock and rclone are stubs, so the results do not depend on the machine.
SCRIPTS="${TMP}/repo/scripts/recipes/backup-lib"
SOURCE="${TMP}/source"
COPIES="${TMP}/copies"
export SOURCE COPIES NOW=1798632000 STUB_FREE_KB=99999999
# STUB_FAIL makes the calls fail that contain this text.
cat > "${TMP}/bin/date" << 'EOF'
#!/usr/bin/env bash
[[ -z "${STUB_FAIL:-}" || "$*" != *"${STUB_FAIL}"* ]] || exit 1
if [[ "$*" == "+%s" ]]; then
  echo "${NOW}"
elif [[ "$1 $2 $3" == "-u -d @"* && $# == 4 ]]; then
  perl -MPOSIX -e 'print strftime($ARGV[0], gmtime($ARGV[1])), "\n"' "${4#+}" "${3#@}"
else
  echo "stub: unexpected call: date $*" >&2
  exit 1
fi
EOF
cat > "${TMP}/bin/df" << 'EOF'
#!/usr/bin/env bash
[[ "$*" == "-Pk ${COPIES}" ]] || exit 1
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/x 1 1 %s 1%% /\n' "${STUB_FREE_KB}"
EOF
# shellcheck disable=SC2016
printf '#!/usr/bin/env bash\necho sync >> "${CALLS}"\n' > "${TMP}/bin/sync"
# STUB_RM_FAIL makes the deletion of a folder fail that has this name.
cat > "${TMP}/bin/rm" << 'EOF'
#!/usr/bin/env bash
if [[ "$1" == -rf && -n "${STUB_RM_FAIL:-}" && "$2" == *"/${STUB_RM_FAIL}" ]]; then exit 1; fi
exec /bin/rm "$@"
EOF
# macOS has no flock command.
if ! command -v flock > /dev/null; then
  cat > "${TMP}/bin/flock" << 'EOF'
#!/usr/bin/env bash
exec perl -MFcntl=:flock -e 'open(my $lock, "+<&=", $ARGV[0]) or die "$!\n"; flock($lock, LOCK_EX) or die "$!\n"' "$1"
EOF
fi
# STUB_FAIL makes the calls fail that contain this text. STUB_CORRUPT and STUB_VANISH name a backup: its copy gets a
# wrong byte, or both sides lose the manifest during the copy.
cat > "${TMP}/bin/rclone" << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'rclone %s\n' "$*" >> "${CALLS}"
[[ -z "${STUB_FAIL:-}" || "$*" != *"${STUB_FAIL}"* ]] || exit 1
path="$(sed -n 's/.*src:\([^ ]*\).*/\1/p' <<< "$*")"
case "$*" in
  "lsf --dirs-only src:") cd "${SOURCE}" && for folder in */; do echo "${folder}"; done ;;
  "lsf src:"*" --include /manifest.json") if [[ -e "${SOURCE}/${path}/manifest.json" ]]; then echo manifest.json; fi ;;
  "cat src:"*"/manifest.json") cat "${SOURCE}/${path}" ;;
  "size --json src:"*) echo '{"count":2,"bytes":1000000000,"sizeless":0}' ;;
  "copy src:"*)
    perl -MFcntl=:flock -e 'open(my $lock, "+<", $ARGV[0]) or die; exit(flock($lock, LOCK_EX | LOCK_NB) ? 1 : 0)' "${COPIES}/.lock" ||
      { echo "stub: a copy without the lock" >&2; exit 1; }
    mkdir -p "$3"
    cp -R "${SOURCE}/${path}/." "$3"
    [[ "${STUB_CORRUPT:-}" != "${path}" ]] || echo x >> "$3/data/0"
    [[ "${STUB_VANISH:-}" != "${path}" ]] || rm -f "$3/manifest.json" "${SOURCE}/${path}/manifest.json"
    ;;
  "check --download src:"*) diff -r "${SOURCE}/${path}" "$4" ;;
  *)
    echo "stub: unexpected call: rclone $*" >&2
    exit 1
    ;;
esac
EOF
chmod +x "${TMP}/bin/"*
unset STUB_RM_FAIL STUB_CORRUPT STUB_VANISH

manifest='{"version":1,"key":{"id":1,"cipher":"aes256Gcm","fingerprint":"0a1b2c"},"files":[]}'
# name <age in hours>: the name of a backup.
name() { date -u -d "@$((NOW - $1 * 3600))" +backup-%Y%m%dT%H%M%SZ; }
# add <directory> <folder name> [<manifest>]: without a manifest, the backup is not complete.
add() {
  mkdir -p "$1/$2/data"
  echo "data of $2" > "$1/$2/data/0"
  if [[ $# == 3 ]]; then printf '%s' "$3" > "$1/$2/manifest.json"; fi
}
empty_backups() {
  command rm -f -r "${SOURCE}" "${COPIES}"
  mkdir -p "${SOURCE}" "${COPIES}"
}
# expect_folders <directory> <folder name...>: exactly these folders. A leftover of an unfinished copy is allowed.
expect_folders() {
  local directory="$1" have want
  shift
  have="$(cd "${directory}" && for folder in */; do echo "${folder%/}"; done | sort)"
  want="$(printf '%s\n' "$@" | sort)"
  [[ "${have}" == "${want:-*}" ]] || fail "expected the folders '${want}' in ${directory##*/}, got '${have}'"
}
# pull <0|1> <expected output substring> [<maximum age in hours>]
pull() {
  local rc=0
  : > "${CALLS}"
  OUT="$(sh "${SCRIPTS}/pull.sh" src: "${COPIES}" "${@:3}" 2>&1)" || rc=$?
  [[ "${rc}" == "$1" && "${OUT}" == *"$2"* ]] || fail "pull (rc=${rc}, want $1 '$2')"
}

# Only complete backups with the exact name form are copied, the newest first.
empty_backups
new="$(name 9)" old="$(name 29)" running="$(name 1)"
add "${SOURCE}" "${old}" "${manifest}"
add "${SOURCE}" "${new}" $'{\n  "key": {\n    "id": 1,\n    "fingerprint": "0A1b"\n  }\n}\n'
add "${SOURCE}" "${running}"
for folder in other backup-manual "${new}-2" "x${new}"; do add "${SOURCE}" "${folder}" "${manifest}"; done
# A copy that was interrupted must not leave files in the next one.
add "${COPIES}" .partial
echo x > "${COPIES}/.partial/leftover"
pull 0 "OK: the newest copy is ${new}"
expect_folders "${COPIES}" "${old}" "${new}"
for folder in "${old}" "${new}"; do
  diff -r "${SOURCE}/${folder}" "${COPIES}/${folder}" > /dev/null || fail "the copy ${folder} differs from its source"
done
[[ "$(grep -E '^(rclone copy|sync)' "${CALLS}")" == "rclone copy src:${new} ${COPIES}/.partial
sync
rclone copy src:${old} ${COPIES}/.partial
sync" ]] || fail "unexpected copies: $(cat "${CALLS}")"
[[ "${OUT}" == *"${running}: skipped, not complete"* ]] || fail "the running backup is not reported"
pull 0 "OK"
if grep -q "copy" "${CALLS}"; then fail "a rerun copied a backup again"; fi

# One bad backup fails the job, gets no final name and does not stop the others. The other backup is newer than 30 hours,
# so only the bad one can fail the job.
# expect_bad <output>: the newest backup is the bad one.
expect_bad() {
  pull 1 "$1"
  expect_folders "${COPIES}" "${old}"
  [[ "${OUT}" == *"${new}: FAILED"* ]] || fail "the output does not name the failed backup"
}
bad_backup() {
  empty_backups
  add "${SOURCE}" "${old}" "${manifest}"
  add "${SOURCE}" "${new}" "${1:-${manifest}}"
}
for value in '{"key":null}' '{"files":[]}' '{"key":{"id":1,"fingerprint":""}}' '{"key":null,"files":[{"fingerprint":"0a"}]}'; do
  bad_backup "${value}"
  expect_bad "${new}: refused, not encrypted"
  if grep -q "copy src:${new}" "${CALLS}"; then fail "an unencrypted backup went over the network"; fi
done
for call in "lsf src:${new}" "cat src:${new}" "size --json src:${new}" "copy src:${new}" "check --download src:${new}"; do
  bad_backup
  STUB_FAIL="${call}" expect_bad ""
  if [[ "${OUT}" == *"skipped"* || "${OUT}" == *"refused"* ]]; then fail "a failed read looks like a bad backup: ${call}"; fi
done
bad_backup
STUB_CORRUPT="${new}" expect_bad ""
bad_backup
STUB_VANISH="${new}" expect_bad "${new}: the manifest is missing after the copy"
bad_backup
mkdir "${COPIES}/${new}"
pull 1 "${new}: the copy exists without a manifest"
expect_folders "${COPIES}" "${old}" "${new}"
[[ -z "$(ls -A "${COPIES}/${new}")" ]] || fail "the job wrote into an existing folder"
# Each backup has 1000000000 bytes: 20507812.5 KiB leave 20 GB free.
bad_backup
STUB_FREE_KB=20507813 pull 0 "OK"
bad_backup
STUB_FREE_KB=20507812 pull 1 "${new}: refused, the copy would leave less than 20 GB free"
expect_folders "${COPIES}"

# Retention on the backup node: the newest 14 complete copies. The incomplete folder between them stays.
empty_backups
kept=()
for day in {1..13}; do kept+=("$(name $((day * 24 + 9)))"); done
for folder in "${kept[@]}" "$(name $((14 * 24 + 9)))"; do add "${COPIES}" "${folder}" "${manifest}"; done
between="$(name 40)"
add "${COPIES}" "${between}"
add "${COPIES}" "$(name $((15 * 24)))"
mkdir "${COPIES}/keep-me"
add "${SOURCE}" "${new}" "${manifest}"
pull 0 "OK"
expect_folders "${COPIES}" "${new}" "${kept[@]}" "${between}" keep-me

# When new backups stop or the mail node does not answer, the job fails and deletes nothing.
command rm -f -r "${SOURCE:?}/${new}"
NOW=$((NOW + 21 * 3600)) pull 0 "OK"
NOW=$((NOW + 21 * 3600 + 1)) pull 1 "the newest copy is older than 30 hours: ${new}"
# The third argument replaces the 30 hours.
NOW=$((NOW + 5 * 3600)) pull 0 "OK" 14
NOW=$((NOW + 5 * 3600 + 1)) pull 1 "the newest copy is older than 14 hours: ${new}" 14
expect_folders "${COPIES}" "${new}" "${kept[@]}" "${between}" keep-me
STUB_FAIL="lsf --dirs-only" pull 1 ""
expect_folders "${COPIES}" "${new}" "${kept[@]}" "${between}" keep-me
# A copy from the future fails the job and displaces no real copy, although a new copy arrives. Without it, the next run
# deletes old copies again.
future="$(name -1)"
add "${COPIES}" "${future}" "${manifest}"
add "${SOURCE}" "${running}" "${manifest}"
pull 1 "the newest copy is in the future: ${future}"
expect_folders "${COPIES}" "${future}" "${running}" "${new}" "${kept[@]}" "${between}" keep-me
command rm -f -r "${COPIES:?}/${future}"
pull 0 "OK: the newest copy is ${running}"
expect_folders "${COPIES}" "${running}" "${new}" "${kept[@]:0:12}" "${between}" keep-me
# The fourth argument replaces the 14 copies.
empty_backups
kept=()
for run in {0..27}; do kept+=("$(name $((run * 6 + 2)))"); done
for folder in "${kept[@]}" "$(name $((28 * 6 + 2)))"; do add "${COPIES}" "${folder}" "${manifest}"; done
pull 0 "OK" 14 28
expect_folders "${COPIES}" "${kept[@]}"
pull 0 "OK" 14
expect_folders "${COPIES}" "${kept[@]:0:14}"
empty_backups
pull 1 "no copy"

# A backup from the future is not copied and fails the job. The others are copied. The current second is not the future.
add "${SOURCE}" "${new}" "${manifest}"
add "${SOURCE}" "$(name 0)" "${manifest}"
NOW=$((NOW - 1)) pull 1 "$(name 0): refused, the name is in the future"
expect_folders "${COPIES}" "${new}"
if grep -q "src:$(name 0)" "${CALLS}"; then fail "the job read a backup from the future"; fi
pull 0 "OK: the newest copy is $(name 0)"

# Retention on the mail node: the newest 2 complete backups, and everything that is newer than the older one.
# prune_source <0|1>: runs the script as the Deployment does.
prune_source() {
  local rc=0
  # shellcheck disable=SC2016
  OUT="$(sh -euc '. "$1/lib.sh"; prune "$2" 2' sh "${SCRIPTS}" "${SOURCE}" 2>&1)" || rc=$?
  [[ "${rc}" == "$1" ]] || fail "prune (rc=${rc}, want $1)"
}
empty_backups
prune_source 0
second="$(name 57)" third="$(name 81)" fourth="$(name 105)"
add "${SOURCE}" "${old}" "${manifest}"
add "${SOURCE}" "${third}"
prune_source 0
expect_folders "${SOURCE}" "${old}" "${third}"
add "${SOURCE}" "${third}" "${manifest}"
add "${SOURCE}" "${fourth}" "${manifest}"
add "${SOURCE}" "$(name 129)"
add "${SOURCE}" "${second}"
add "${SOURCE}" "${running}"
add "${SOURCE}" backup-20200101 "${manifest}"
prune_source 0
expect_folders "${SOURCE}" "${old}" "${second}" "${third}" "${running}" backup-20200101
# An interrupted deletion leaves no folder that looks complete, and the next folder is still deleted.
add "${SOURCE}" "${fourth}" "${manifest}"
add "${SOURCE}" "$(name 100)" "${manifest}"
STUB_RM_FAIL="${fourth}" prune_source 1
expect_folders "${SOURCE}" "${old}" "${second}" "${third}" "${running}" "${fourth}" backup-20200101
[[ ! -e "${SOURCE}/${fourth}/manifest.json" ]] || fail "the manifest is not deleted first"
# Backups from the future take the place of no real backup, and they stay.
empty_backups
futures=("$(name -1)" "$(name -25)")
for folder in "${futures[@]}" "${new}" "${old}"; do add "${SOURCE}" "${folder}" "${manifest}"; done
prune_source 0
expect_folders "${SOURCE}" "${futures[@]}" "${new}" "${old}"
# A third real backup makes the oldest one superfluous, but without the time nothing is deleted. The current second is
# not the future.
add "${SOURCE}" "$(name 0)" "${manifest}"
for call in "+%s" "-u -d @"; do
  STUB_FAIL="${call}" prune_source 1
  [[ "${OUT}" == *"the current time cannot be read"* ]] || fail "the output does not name the failed time read"
  expect_folders "${SOURCE}" "${futures[@]}" "$(name 0)" "${new}" "${old}"
done
prune_source 0
expect_folders "${SOURCE}" "${futures[@]}" "$(name 0)" "${new}"
# When the time of the future names has passed, they count again as the newest 2.
NOW=$((NOW + 26 * 3600)) prune_source 0
expect_folders "${SOURCE}" "${futures[@]}"

[[ ! -s "${EDGE}" ]] || fail "the recipe ran netcup-kube: $(cat "${EDGE}")"
[[ ! -s "${ESCAPES}" ]] || fail "a call that can leave the machine: $(cat "${ESCAPES}")"

if ((fails > 0)); then
  echo "${fails} check(s) failed"
  exit 1
fi
echo "stalwart: all checks passed"

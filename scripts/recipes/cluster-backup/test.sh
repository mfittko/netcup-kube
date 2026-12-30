#!/usr/bin/env bash
# Checks of the cluster-backup recipe with a stub kubectl that keeps the cluster state in files. It uses only invented
# files, and key pairs that it creates and deletes.
# With PROMETHEUS_IMAGE (an image with promtool), it also runs the scripts of the jobs and the alert in their real images.
# This part needs Docker. tests/integration/smoke.sh runs the first part in CI, and ci.yml runs both.
# Usage: [PROMETHEUS_IMAGE=<image>] scripts/recipes/cluster-backup/test.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL="${SCRIPT_DIR}/install.sh"
TMP="$(mktemp -d)"
VOLUME=""
trap 'command rm -f -r "${TMP}"; [[ -z "${VOLUME}" ]] || { docker rm -f "${VOLUME}"; docker volume rm -f "${VOLUME}"; } > /dev/null 2>&1' EXIT
mkdir "${TMP}/bin" "${TMP}/ca"

# The recipe needs none of these commands.
for tool in ssh scp curl helm k3s; do
  # shellcheck disable=SC2016
  printf '#!/usr/bin/env bash\necho "%s $*" >> "${ESCAPES}"\nexit 1\n' "${tool}" > "${TMP}/bin/${tool}"
done
# Each object is one file: ${STATE}/<kind>-<name>. Every call goes to ${CALLS}, every write to ${WRITES}. The files of the
# ConfigMap go to ${STATE}/scripts. STUB_FAIL makes the calls fail that contain this text.
cat > "${TMP}/bin/kubectl" << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "${CALLS}"
[[ "${KUBECONFIG}" == "${STATE%/state}/kubeconfig" ]] || exit 1
if [[ -n "${STUB_FAIL:-}" && "$*" == *"${STUB_FAIL}"* ]]; then
  echo "stub: connection refused" >&2
  exit 1
fi
if [[ "$1" == -n ]]; then
  [[ "$2" == cluster-backup ]]
  shift 2
fi
case "$*" in
  "config current-context") echo "my context" ;;
  "create namespace cluster-backup --dry-run=client -o yaml") printf 'kind: Namespace\nmetadata:\n  name: cluster-backup\n' ;;
  "create configmap cluster-backup --from-"*" --dry-run=client -o yaml")
    command rm -f -r "${STATE}/scripts"
    mkdir "${STATE}/scripts"
    for argument in "$@"; do
      case "${argument}" in
        --from-file=*) if [[ -d "${argument#*=}" ]]; then cp "${argument#*=}"/* "${STATE}/scripts"; else cp "${argument#*=}" "${STATE}/scripts"; fi ;;
        --from-literal=recipient.pem=*) printf '%s' "${argument#--from-literal=recipient.pem=}" > "${STATE}/scripts/recipient.pem" ;;
      esac
    done
    printf 'kind: ConfigMap\nmetadata:\n  name: cluster-backup\n'
    ;;
  "get node "*" -o name --ignore-not-found" | "get crd "*" -o name --ignore-not-found")
    if [[ -e "${STATE}/$2-$3" ]]; then echo "$2/$3"; fi
    ;;
  "get pvc "*" -o jsonpath="*"selected-node} --ignore-not-found") if [[ -e "${STATE}/pvc-$3" ]]; then cat "${STATE}/pvc-$3"; fi ;;
  "apply -f -")
    cat > "${STATE}/stdin"
    awk '/^kind: /{kind=$2} /^  name: /{print "apply " tolower(kind) "-" $2}' "${STATE}/stdin" >> "${WRITES}"
    if grep -q '^kind: CronJob' "${STATE}/stdin"; then cp "${STATE}/stdin" "${STATE}/manifests"; fi
    ;;
  "rollout status deployment/cluster-backup --timeout="*) ;;
  "delete --ignore-not-found=true "*) echo "$*" >> "${WRITES}" ;;
  *)
    echo "stub: unexpected call: $*" >&2
    exit 1
    ;;
esac
EOF
chmod +x "${TMP}/bin/"*
: > "${TMP}/kubeconfig"
REAL_PATH="${PATH}"
export PATH="${TMP}/bin:${PATH}" KUBECONFIG="${TMP}/kubeconfig"
export STATE="${TMP}/state" CALLS="${TMP}/calls" WRITES="${TMP}/writes" ESCAPES="${TMP}/escapes"
unset DRY_RUN CONFIRM STUB_FAIL NETCUP_KUBE_CONFIG_SOURCE
: > "${ESCAPES}"

# is_tty also accepts an openable /dev/tty, so on a terminal the uninstall confirmation would wait for input. A new
# session has no controlling terminal. macOS has no setsid.
if command -v setsid > /dev/null; then
  NOTTY=(setsid -w)
else
  NOTTY=(perl -MPOSIX -e 'POSIX::setsid() >= 0 or die "setsid: $!\n"; exec @ARGV or die "exec: $!\n"' --)
fi

fails=0
OUT=""
fail() {
  echo "FAIL: $*"
  echo "${OUT}" | tail -n 5
  fails=$((fails + 1))
}
# reset: an empty cluster with three nodes and with Prometheus.
reset() {
  command rm -f -r "${STATE}"
  mkdir "${STATE}"
  : > "${STATE}/node-node-a"
  : > "${STATE}/node-node-b"
  : > "${STATE}/node-node-d"
  : > "${STATE}/crd-prometheusrules.monitoring.coreos.com"
}
# expect <0|1> <expected output substring or ""> -- <install.sh args...>; ${CALLS} and ${WRITES} hold this run.
expect() {
  local want_rc="$1" want_text="$2" rc=0
  shift 3
  : > "${CALLS}"
  : > "${WRITES}"
  OUT="$("${NOTTY[@]}" "${INSTALL}" "$@" < /dev/null 2>&1)" || rc=$?
  [[ "${rc}" == "${want_rc}" && "${OUT}" == *"${want_text}"* ]] || fail "(rc=${rc}, want ${want_rc} '${want_text}'): $*"
}
expect_writes() { [[ "$(cat "${WRITES}")" == "$1" ]] || fail "expected the writes '$1', got '$(cat "${WRITES}")'"; }
# refuse <expected output substring> -- <install.sh args...>: the run fails before any cluster write.
refuse() {
  expect 1 "$@"
  expect_writes ""
}
# refuse_early: like refuse, and without any kubectl call.
refuse_early() {
  refuse "$@"
  [[ ! -s "${CALLS}" ]] || fail "a cluster call before the refusal: $*"
}

# key_pair <name> <algorithm>: creates <name>.key and <name>.pem.
key_pair() {
  openssl req -x509 -newkey "$2" -noenc -days 2 -subj /CN=test -keyout "${TMP}/$1.key" -out "${TMP}/$1.pem" 2> /dev/null
}
key_pair good rsa:2048
key_pair ed25519 ed25519
cat "${TMP}/good.pem" "${TMP}/good.key" > "${TMP}/both.pem"
cat "${TMP}/good.pem" "${TMP}/good.pem" > "${TMP}/two.pem"
echo text > "${TMP}/text.pem"
openssl x509 -in "${TMP}/good.pem" -outform DER -out "${TMP}/good.der"
# "openssl req" cannot create an expired certificate.
(
  cd "${TMP}/ca"
  printf '[ca]\ndefault_ca=d\n[d]\ndatabase=index\nserial=serial\nnew_certs_dir=.\ndefault_md=sha256\npolicy=p\n[p]\ncommonName=supplied\n' > ca.cnf
  : > index
  echo 01 > serial
  openssl req -new -key "${TMP}/good.key" -subj /CN=test -out request
  openssl ca -config ca.cnf -selfsign -batch -notext -keyfile "${TMP}/good.key" -in request \
    -startdate 20200101000000Z -enddate 20200102000000Z -out "${TMP}/expired.pem" 2> /dev/null
)

args=(--node node-a --backup-node node-b --recipient-cert "${TMP}/good.pem")
reset
expect 0 "Usage:" -- --help
expect 1 "Unknown argument: --namespace" -- --namespace other

# Option values and the certificate.
refuse_early "--node must be a lowercase node name" -- "${args[@]:2}"
refuse_early "--backup-node must be a lowercase node name" -- --node node-a --recipient-cert "${TMP}/good.pem"
refuse_early "--recipient-cert must name a readable file" -- "${args[@]:0:4}"
for value in $'x"\ny' "a b" "-x" "Node" ""; do
  refuse_early "--node must be a lowercase node name" -- "${args[@]}" --node "${value}"
  refuse_early "--backup-node must be a lowercase node name" -- "${args[@]}" --backup-node "${value}"
done
# In this macOS locale, [a-z] matches uppercase letters. A machine without the locale uses C.
LC_ALL=en_US.US-ASCII refuse_early "--node must be" -- "${args[@]}" --node nodeA
refuse_early "--backup-node must differ from --node" -- "${args[@]}" --backup-node node-a
refuse_early "--recipient-cert must name a readable file" -- "${args[@]}" --recipient-cert "${TMP}/missing.pem"
for name in good.key both.pem; do
  refuse_early "contains a private key" -- "${args[@]}" --recipient-cert "${TMP}/${name}"
done
for name in text.pem good.der; do
  refuse_early "has no certificate in the PEM format" -- "${args[@]}" --recipient-cert "${TMP}/${name}"
done
refuse_early "must have exactly one certificate" -- "${args[@]}" --recipient-cert "${TMP}/two.pem"
for name in expired.pem ed25519.pem; do
  refuse_early "cannot be used" -- "${args[@]}" --recipient-cert "${TMP}/${name}"
done

# The cluster state can refuse too, before any write.
refuse "Node node-c does not exist" -- "${args[@]}" --node node-c
refuse "Node node-c does not exist" -- "${args[@]}" --backup-node node-c
for read in "config current-context" "get node node-a" "get node node-b" "get pvc cluster-backup -o" "get pvc cluster-backup-copy" \
  "get crd prometheusrules"; do
  STUB_FAIL="${read}" refuse "Nothing was changed" -- "${args[@]}"
done
echo node-a > "${STATE}/pvc-cluster-backup"
echo node-b > "${STATE}/pvc-cluster-backup-copy"
refuse "The PVC cluster-backup is on node node-a. Use --node node-a" -- "${args[@]}" --node node-d
refuse "The PVC cluster-backup-copy is on node node-b. Use --backup-node node-b" -- "${args[@]}" --backup-node node-d

# Install, also with existing claims.
workload="apply namespace-cluster-backup
apply configmap-cluster-backup
apply persistentvolumeclaim-cluster-backup
apply storageclass-cluster-backup-copy
apply persistentvolumeclaim-cluster-backup-copy
apply cronjob-cluster-backup-pack
apply networkpolicy-cluster-backup-pack
apply deployment-cluster-backup
apply service-cluster-backup
apply networkpolicy-cluster-backup
apply cronjob-cluster-backup-copy"
expect 0 "The cluster backup is installed" -- "${args[@]}"
expect_writes "${workload}
apply prometheusrule-cluster-backup"
[[ "$(cd "${STATE}/scripts" && echo *)" == "lib.sh pack.sh pull.sh recipient.pem" ]] || fail "wrong files in the ConfigMap"
[[ "$(cat "${STATE}/scripts/recipient.pem")" == "$(cat "${TMP}/good.pem")" ]] || fail "the certificate in the cluster differs from the file"
# Without the CRD, the rest is still installed.
command rm -f "${STATE}/crd-prometheusrules.monitoring.coreos.com"
expect 0 "The cluster backup is installed" -- "${args[@]}"
expect_writes "${workload}"
STUB_FAIL="rollout status" expect 1 "describe pod -l app=cluster-backup" -- "${args[@]}"
reset
expect 0 "The cluster backup is installed" -- "${args[@]}"
if grep -q '__' "${STATE}/manifests"; then fail "an open placeholder"; fi

# object <kind> <name>: prints one object without comments and indentation.
object() {
  awk -v RS='\n---\n' -v kind="kind: $1\n" -v name="\n  name: $2\n" 'index($0 "\n", kind) && index($0 "\n", name)' "${STATE}/manifests" |
    sed -e '/^ *#/d' -e 's/^[ -]*//'
}
# has <kind> <name> <line...>: the object has each line once.
has() {
  local text line
  text="$(object "$1" "$2")"
  for line in "${@:3}"; do
    [[ "$(grep -Fxc -e "${line}" <<< "${text}" || true)" == 1 ]] || fail "$1 $2 does not have once: ${line}"
  done
}
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/../recipes.conf"
[[ "${IMAGE_BUILDPACK_DEPS}" =~ ^docker\.io/library/buildpack-deps:trixie-curl@sha256:[0-9a-f]{64}$ ]] || fail "the image has no digest: ${IMAGE_BUILDPACK_DEPS}"
locked='securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}'

# The pack job has no network, no API token, no additional rights and only the four host paths, all read-only.
on_node() { echo "affinity: {nodeAffinity: {requiredDuringSchedulingIgnoredDuringExecution: {nodeSelectorTerms: [{matchFields: [{key: metadata.name, operator: In, values: [\"$1\"]}]}]}}}"; }
has CronJob cluster-backup-pack "$(on_node node-a)" 'schedule: "0 1,7,13,19 * * *"' "timeZone: Etc/UTC" "concurrencyPolicy: Forbid" \
  "app: cluster-backup-pack" "automountServiceAccountToken: false" "${locked}" "image: \"${IMAGE_BUILDPACK_DEPS}\"" \
  "securityContext: {runAsUser: 0, runAsGroup: 0, seccompProfile: {type: RuntimeDefault}}" \
  "command: [bash, /scripts/pack.sh, /host, /scripts/recipient.pem, /backup]"
pack_volumes="$(object CronJob cluster-backup-pack | sed -n '/^volumeMounts:/,$p')"
[[ "${pack_volumes}" == "volumeMounts:
{name: snapshots, mountPath: /host/var/lib/rancher/k3s/server/db/snapshots, readOnly: true}
{name: token, mountPath: /host/var/lib/rancher/k3s/server/token, readOnly: true}
{name: k3s, mountPath: /host/etc/rancher/k3s, readOnly: true}
{name: caddy, mountPath: /host/etc/caddy, readOnly: true}
{name: backup, mountPath: /backup}
{name: scripts, mountPath: /scripts, readOnly: true}
volumes:
{name: snapshots, hostPath: {path: /var/lib/rancher/k3s/server/db/snapshots, type: Directory}}
{name: token, hostPath: {path: /var/lib/rancher/k3s/server/token, type: File}}
{name: k3s, hostPath: {path: /etc/rancher/k3s, type: Directory}}
{name: caddy, hostPath: {path: /etc/caddy, type: Directory}}
{name: backup, persistentVolumeClaim: {claimName: cluster-backup}}
{name: scripts, configMap: {name: cluster-backup}}" ]] || fail "wrong volumes of the pack job: ${pack_volumes}"
[[ "$(object NetworkPolicy cluster-backup-pack | sed -n '/^spec:/,$p')" == "spec:
podSelector:
matchLabels:
app: cluster-backup-pack
policyTypes: [Ingress, Egress]" ]] || fail "the pack job has a network connection"
if grep -Eq 'privileged:|hostNetwork|hostPID|hostIPC|hostPort|add:|serviceAccountName|NodePort|LoadBalancer' "${STATE}/manifests"; then fail "a forbidden setting"; fi
[[ "$(grep -c hostPath: "${STATE}/manifests")" == 4 ]] || fail "another workload has a host path"

# The server and the copy job.
has Deployment cluster-backup "$(on_node node-a)" "automountServiceAccountToken: false" "${locked}" "image: \"${IMAGE_RCLONE}\"" \
  'args: [serve, webdav, /backup, --addr, ":8080", --read-only, --dir-cache-time, 0s]' "{name: backup, mountPath: /backup, readOnly: true}" \
  "{name: backup, persistentVolumeClaim: {claimName: cluster-backup}}"
[[ "$(object NetworkPolicy cluster-backup | sed -n '/^spec:/,$p')" == "spec:
podSelector:
matchLabels:
app: cluster-backup
policyTypes: [Ingress]
ingress:
from:
podSelector:
matchLabels:
app: cluster-backup-copy
ports:
{protocol: TCP, port: 8080}" ]] || fail "the server does not accept only the copy job"
has CronJob cluster-backup-copy "$(on_node node-b)" 'schedule: "30 1,7,13,19 * * *"' "timeZone: Etc/UTC" "concurrencyPolicy: Forbid" \
  "app: cluster-backup-copy" "automountServiceAccountToken: false" "${locked}" "image: \"${IMAGE_RCLONE}\"" \
  'command: [sh, /scripts/pull.sh, "src:", /copies, "14", "28"]' '{name: RCLONE_CONFIG_SRC_URL, value: "http://cluster-backup:8080"}' \
  "{name: copies, persistentVolumeClaim: {claimName: cluster-backup-copy}}"
has StorageClass cluster-backup-copy "reclaimPolicy: Retain"
has PersistentVolumeClaim cluster-backup-copy "storageClassName: cluster-backup-copy"
has PrometheusRule cluster-backup "release: kube-prometheus-stack"

# A dry run reads the cluster and changes nothing.
DRY_RUN=true expect 0 "Dry run: nothing was changed" -- "${args[@]}"
expect_writes ""
DRY_RUN=true CONFIRM=true expect 0 "Dry run: nothing was changed" -- --uninstall
expect_writes ""

# Uninstall needs no other option. It keeps the archives and prints the commands that delete them.
refuse "requires CONFIRM=true" -- --uninstall
CONFIRM=true STUB_FAIL="get crd" refuse "Nothing was changed" -- --uninstall
deletions="delete --ignore-not-found=true --cascade=foreground cronjob/cluster-backup-pack cronjob/cluster-backup-copy deployment/cluster-backup -n cluster-backup
delete --ignore-not-found=true service/cluster-backup configmap/cluster-backup networkpolicy/cluster-backup networkpolicy/cluster-backup-pack -n cluster-backup"
CONFIRM=true expect 0 "The archives and the copies stay" -- --uninstall
expect_writes "delete --ignore-not-found=true prometheusrule/cluster-backup -n cluster-backup
${deletions}"
kubectl="kubectl --kubeconfig ${TMP}/kubeconfig --context my\\ context"
for text in \
  "  ${kubectl} -n cluster-backup delete pvc/cluster-backup"$'\n' \
  "volume=\"\$(${kubectl} -n cluster-backup get pvc cluster-backup-copy -o jsonpath='{.spec.volumeName}')\"" \
  "  ${kubectl} -n cluster-backup delete pvc/cluster-backup-copy" \
  "  ${kubectl} delete pv \"\${volume}\"" \
  "sudo sh -c 'rm -r /var/lib/rancher/k3s/storage/*_cluster-backup_cluster-backup-copy'" \
  "  ${kubectl} delete namespace cluster-backup" \
  "  ${kubectl} delete storageclass cluster-backup-copy"; do
  [[ "${OUT}" == *"${text}"* ]] || fail "the uninstall output lacks: ${text}"
done
command rm -f "${STATE}/crd-prometheusrules.monitoring.coreos.com"
CONFIRM=true expect 0 "" -- --uninstall
expect_writes "${deletions}"
[[ ! -s "${ESCAPES}" ]] || fail "a call that can leave the machine: $(cat "${ESCAPES}")"

finish() {
  if ((fails > 0)); then
    echo "${fails} check(s) failed"
    exit 1
  fi
  echo "cluster-backup: all checks passed$1"
  exit 0
}
[[ -n "${PROMETHEUS_IMAGE:-}" ]] || finish " (without the real images)"

# The scripts of the jobs run in their images on a volume, with the rights of the pods. The files get there with
# "docker cp", because not every Docker host can mount the temporary directory.
export PATH="${REAL_PATH}"
# The helper containers have the name of the volume, so that the trap finds them.
VOLUME="cluster-backup-test-$$"
docker volume create "${VOLUME}" > /dev/null
now="$(date +%s)"
snapshots=/data/host/var/lib/rancher/k3s/server/db/snapshots
token=/data/host/var/lib/rancher/k3s/server/token
newest="etcd-snapshot-node-1-$((now - 3600))"
older="etcd-snapshot-node-1-$((now - 25200))"

mkdir -p "${TMP}/data/host/var/lib/rancher/k3s/server/db/snapshots" "${TMP}/data/host/etc/rancher/k3s" "${TMP}/data/host/etc/caddy/sites" \
  "${TMP}/data/stub" "${TMP}/data/backup" "${TMP}/data/copies"
(
  cd "${TMP}/data/host"
  { yes "invented snapshot" || true; } | head -c 2000000 > "var/lib/rancher/k3s/server/db/snapshots/${newest}"
  echo "older snapshot" > "var/lib/rancher/k3s/server/db/snapshots/${older}"
  echo "unfinished snapshot" > "var/lib/rancher/k3s/server/db/snapshots/etcd-snapshot-node-1-$((now - 60)).part"
  : > "var/lib/rancher/k3s/server/db/snapshots/etcd-snapshot-node-1-$((now - 50))"
  echo "other file" > var/lib/rancher/k3s/server/db/snapshots/notes
  echo "invented-token" > var/lib/rancher/k3s/server/token
  echo "invented: settings" > etc/rancher/k3s/config.yaml
  echo "invented.example {}" > etc/caddy/Caddyfile
  echo "INVENTED=password" > etc/caddy/netcup.env
  echo "import" > etc/caddy/sites/one
)
chmod -R go-rwx "${TMP}/data/host"
cp -R "${STATE}/scripts" "${TMP}/data/scripts"
cp "${TMP}/ed25519.pem" "${TMP}/data/ed25519.pem"
# The free space of the machine must not decide the result.
printf '#!/bin/sh\necho Filesystem\necho "/dev/x 1 1 99999999 1%% /"\n' > "${TMP}/data/stub/df"
chmod +x "${TMP}/data/stub/df"
chmod 777 "${TMP}/data/backup" "${TMP}/data/copies"
docker create --name "${VOLUME}" -v "${VOLUME}:/data" "${IMAGE_BUILDPACK_DEPS}" > /dev/null
docker cp -q "${TMP}/data/." "${VOLUME}:/data"
docker rm "${VOLUME}" > /dev/null

# box <script>: changes or reads the volume.
box() { docker run --rm --network none -v "${VOLUME}:/data" "${IMAGE_BUILDPACK_DEPS}" bash -euc "$1"; }
# The pack job runs as root without the right to read the files of other users.
box "chown -R 0:0 /data"
backup_name() { box "date -u -d @$1 +backup-%Y%m%dT%H%M%SZ"; }
# pack <0|1> <expected output substring> [<backup directory> [<certificate> [<docker option...>]]]: afterwards, the output
# lists the backup directory.
pack() {
  local rc=0
  # shellcheck disable=SC2016
  OUT="$(docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges -v "${VOLUME}:/data" "${@:5}" \
    "${IMAGE_BUILDPACK_DEPS}" bash -c 'rc=0; bash /data/scripts/pack.sh /data/host "$2" "$1" || rc=$?; echo "FILES: $(cd "$1" && ls -d */* 2> /dev/null | tr "\n" " ")"; exit "${rc}"' \
    bash "${3:-/data/backup}" "${4:-/data/scripts/recipient.pem}" 2>&1)" || rc=$?
  [[ "${rc}" == "$1" && "${OUT}" == *"$2"* ]] || fail "pack (rc=${rc}, want $1 '$2')"
}
# pack_fails: like pack, and no folder with a file stays.
pack_fails() {
  pack 1 "$@"
  [[ "${OUT}" == *"FILES: " ]] || fail "a failed job left files"
}
newest_name="$(backup_name "$((now - 3600))")"
older_name="$(backup_name "$((now - 25200))")"

# Every stage fails the job.
box "mv ${snapshots} /data/kept && mkdir ${snapshots} && cp /data/kept/*.part ${snapshots}"
pack_fails "no finished snapshot"
box "rm -r ${snapshots} && mv /data/kept ${snapshots}"
box "mv ${token} /data/token"
pack_fails "the server token /var/lib/rancher/k3s/server/token is missing or empty"
box ": > ${token}"
pack_fails "the server token /var/lib/rancher/k3s/server/token is missing or empty"
box "mv /data/token ${token}"
box "mv /data/host/etc/caddy /data/caddy"
pack_fails "the archive is not complete"
box "mv /data/caddy /data/host/etc/caddy && chown 1000 /data/host/etc/caddy/netcup.env"
pack_fails "the archive is not complete"
box "chown 0 /data/host/etc/caddy/netcup.env"
pack_fails "the archive is not complete" /data/backup /data/ed25519.pem
pack_fails "" /data/backup /data/missing.pem

# The name of the folder is the time of the newest finished snapshot. The files of an interrupted job do not stay.
box "mkdir /data/backup/${newest_name} && touch /data/backup/${newest_name}/leftover"
pack 0 "OK: ${newest_name} holds the snapshot ${newest}"
[[ "${OUT}" == *"FILES: ${newest_name}/cluster.tar.cms ${newest_name}/manifest.json " ]] || fail "wrong files after the job"
docker create --name "${VOLUME}" -v "${VOLUME}:/data" "${IMAGE_BUILDPACK_DEPS}" > /dev/null
docker cp -q "${VOLUME}:/data/backup/${newest_name}" "${TMP}/archive"
docker rm "${VOLUME}" > /dev/null
archive="${TMP}/archive/cluster.tar.cms"
fingerprint="$(openssl x509 -in "${TMP}/good.pem" -noout -fingerprint -sha256 | sed 's/.*=//; s/://g')"
checksum="$(openssl dgst -sha256 -r "${archive}")"
[[ "$(cat "${TMP}/archive/manifest.json")" == '{"key":{"fingerprint":"'"${fingerprint}"'"},"snapshot":{"name":"'"${newest}"'","time":'"$((now - 3600))"'},"archive":{"name":"cluster.tar.cms","sha256":"'"${checksum%% *}"'"}}' ]] ||
  fail "wrong manifest: $(cat "${TMP}/archive/manifest.json")"

# The private key opens the archive. It has the newest finished snapshot, the token and both directories.
mkdir "${TMP}/restored"
openssl cms -decrypt -binary -inform DER -in "${archive}" -inkey "${TMP}/good.key" -out "${TMP}/cluster.tar" || fail "the private key does not open the archive"
tar -xf "${TMP}/cluster.tar" -C "${TMP}/restored" || fail "the archive is no tar file"
(cd "${TMP}/data/host/var/lib/rancher/k3s/server/db/snapshots" && find . -type f ! -name "${newest}" -exec rm {} +)
OUT="$(diff -r "${TMP}/data/host" "${TMP}/restored")" || fail "the restored files differ"
# Nothing in the cluster opens the archive or shows its content.
for key in "${STATE}/scripts/recipient.pem" "${TMP}/data/host/var/lib/rancher/k3s/server/token"; do
  if openssl cms -decrypt -binary -inform DER -in "${archive}" -inkey "${key}" -out /dev/null 2> /dev/null; then fail "${key##*/} opens the archive"; fi
done
if grep -aqi invented "${archive}"; then fail "the archive has readable content"; fi
if grep -rq 'PRIVATE KEY' "${STATE}"; then fail "a private key is in the cluster"; fi

# A full disk fails the job, also when only the end of the archive or only the manifest does not fit. The disk has whole
# pages of 4096 bytes.
size="$(($(wc -c < "${archive}")))"
pages="$(((size + 4095) / 4096))"
pack_fails "the archive is not complete" /small /data/scripts/recipient.pem --tmpfs /small:size=1048576
pack_fails "the archive is not complete" /small /data/scripts/recipient.pem --tmpfs "/small:size=$(((pages - 1) * 4096))"
pack_fails "No space left on device" /small /data/scripts/recipient.pem --tmpfs "/small:size=$((pages * 4096))"
pack 0 "OK" /small /data/scripts/recipient.pem --tmpfs "/small:size=$(((pages + 1) * 4096))"

# Without a newer snapshot, the job changes nothing. The server node keeps 2 archives.
box "touch -d @1 /data/backup/${newest_name}/cluster.tar.cms"
pack 0 "OK: ${newest_name} exists already"
[[ "$(box "stat -c %Y /data/backup/${newest_name}/cluster.tar.cms")" == 1 ]] || fail "the job wrote the archive again"
box "rm -r /data/backup/${newest_name}; mv ${snapshots}/${newest} /data/newest"
pack 0 "OK: ${older_name} holds the snapshot ${older}"
box "mv /data/newest ${snapshots}/${newest}"
pack 0 "OK: ${newest_name}"
latest="etcd-snapshot-node-1-$((now - 30))"
latest_name="$(backup_name "$((now - 30))")"
box "echo latest > ${snapshots}/${latest}"
pack 0 "OK: ${latest_name}"
[[ "${OUT}" == *"FILES: ${newest_name}/cluster.tar.cms ${newest_name}/manifest.json ${latest_name}/cluster.tar.cms ${latest_name}/manifest.json " ]] ||
  fail "the server node does not keep the newest 2 archives"

# The copy job with the arguments and the user of its manifest. rclone reads the directory without the network.
copy_args="$(object CronJob cluster-backup-copy | sed -n 's/^command: \[sh, \/scripts\/pull.sh, "src:", \/copies, "\([0-9]*\)", "\([0-9]*\)"\]$/\1 \2/p')"
# pull <0|1> <expected output substring>
pull() {
  local rc=0
  # shellcheck disable=SC2086
  OUT="$(docker run --rm --network none --cap-drop ALL --user 2000:2000 -v "${VOLUME}:/data" -e HOME=/tmp \
    -e PATH=/data/stub:/usr/local/bin:/usr/bin:/bin --entrypoint sh "${IMAGE_RCLONE}" \
    /data/scripts/pull.sh :local:/data/backup/ /data/copies ${copy_args} 2>&1)" || rc=$?
  [[ "${rc}" == "$1" && "${OUT}" == *"$2"* ]] || fail "pull (rc=${rc}, want $1 '$2')"
}
# old_copies <age in hours of each copy...>: only these copies exist.
old_copies() {
  box "rm -rf /data/copies/backup-*
    for age in $*; do
      folder=/data/copies/\$(date -u -d @\$((${now} - age * 3600)) +backup-%Y%m%dT%H%M%SZ)
      mkdir \"\${folder}\"
      echo '{}' > \"\${folder}/manifest.json\"
    done
    chown -R 2000 /data/copies"
}
old_copies {10..37}
pull 0 "OK: the newest copy is ${latest_name}"
want="$({
  echo "${newest_name}"
  echo "${latest_name}"
  box "for age in {10..35}; do date -u -d @\$((${now} - age * 3600)) +backup-%Y%m%dT%H%M%SZ; done"
} | sort)"
[[ "$(box "cd /data/copies && ls -d backup-*")" == "${want}" ]] || fail "the backup node does not keep the newest 28 archives"
box "diff -r /data/backup/${latest_name} /data/copies/${latest_name}" || fail "the copy differs"
box "rm -r /data/backup/backup-*"
old_copies 13
pull 0 "OK"
old_copies 15
pull 1 "the newest copy is older than 14 hours"

# The alert fires 14 hours after the creation of the job when none succeeded, or after the last success.
mkdir "${TMP}/rules"
awk '/^kind: PrometheusRule/{rule=1} rule && spec{sub(/^  /, ""); print} rule && /^spec:/{spec=1}' "${STATE}/manifests" > "${TMP}/rules/rules.yaml"
job='namespace="cluster-backup", cronjob="cluster-backup-copy"'
# alert_at <time> <0|1>: whether the alert fires.
alert_at() {
  printf '      - expr: ALERTS\n        eval_time: %s\n' "$1"
  [[ "$2" == 0 ]] || printf "        exp_samples: [{labels: 'ALERTS{alertname=\"ClusterBackupCopyMissing\", alertstate=\"firing\", severity=\"critical\", %s}', value: 1}]\n" "${job}"
}
{
  printf 'rule_files: [rules.yaml]\nevaluation_interval: 1m\ntests:\n'
  printf "  - interval: 1m\n    input_series:\n      - {series: 'kube_cronjob_created{%s}', values: '0x1000'}\n    promql_expr_test:\n" "${job}"
  alert_at 14h 0
  alert_at 14h1m 1
  printf "  - interval: 1m\n    input_series:\n      - {series: 'kube_cronjob_created{%s}', values: '0x1000'}\n" "${job}"
  printf "      - {series: 'kube_cronjob_status_last_successful_time{%s}', values: '_x59 3600x1000'}\n    promql_expr_test:\n" "${job}"
  alert_at 15h 0
  alert_at 15h1m 1
} > "${TMP}/rules/tests.yaml"
docker create --name "${VOLUME}" --network none --entrypoint promtool "${PROMETHEUS_IMAGE}" test rules /tmp/rules/tests.yaml > /dev/null
docker cp -q "${TMP}/rules" "${VOLUME}:/tmp/rules"
OUT="$(docker start -a "${VOLUME}" 2>&1)" || fail "promtool test rules"

finish ""

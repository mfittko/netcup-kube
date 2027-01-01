#!/usr/bin/env bash
# The postgres recipe: objects, passwords, reruns, recovery, refusals and uninstall.
# Stubs of kubectl, helm and openssl: nothing reaches a cluster.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
fixture="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "${fixture:?}"' EXIT
fail() {
  echo "Error: postgres: $*" >&2
  exit 1
}

mkdir "${fixture}/bin"
export CALLS="${fixture}/calls" APPLIED="${fixture}/applied" KUBECONFIG="${fixture}/kubeconfig" PATH="${fixture}/bin:${PATH}"
export DRY_RUN=false CONFIRM=true
unset NETCUP_KUBE_CONFIG_SOURCE
: > "${KUBECONFIG}"
# STUB_SECRET, STUB_CLAIM and STUB_OPERATOR say what the cluster has. STUB_FAIL is a part of the call that fails.
# STUB_APP and STUB_ADMIN are the encoded passwords of the Secret (default: 9000...0 and 8000...0).
cat > "${fixture}/bin/kubectl" << 'STUB'
#!/usr/bin/env bash
printf 'kubectl %s\n' "$*" >> "${CALLS}"
if [[ -n "${STUB_FAIL:-}" && "$*" == *"${STUB_FAIL}"* ]]; then exit 1; fi
encoded() { printf '%d%063d' "$1" 0 | base64 | tr -d '\n'; }
case "$*" in
  'config current-context') echo smoke ;;
  '-n db get secret postgres -o jsonpath={.metadata.name} {.data.password} {.data.postgres-password} --ignore-not-found')
    [[ "${STUB_SECRET:-}" != true ]] || printf 'postgres %s %s' "${STUB_APP-$(encoded 9)}" "${STUB_ADMIN-$(encoded 8)}"
    ;;
  '-n db exec -i postgres-0 -c postgres -- sh -c '*) cat > "${CALLS}.login" ;;
  '-n db get pvc data-postgres-0 -o name --ignore-not-found') [[ "${STUB_CLAIM:-}" != true ]] || echo persistentvolumeclaim/data-postgres-0 ;;
  'get crd servicemonitors.monitoring.coreos.com -o name --ignore-not-found') [[ "${STUB_OPERATOR:-}" != true ]] || echo crd/servicemonitors ;;
  'create namespace db --dry-run=client -o yaml') echo 'kind: Namespace' ;;
  'apply -f -' | 'create -f -')
    cat >> "${APPLIED}"
    echo '---' >> "${APPLIED}"
    ;;
  '-n db rollout status statefulset/postgres --timeout=300s') ;;
  'delete --ignore-not-found=true '*) ;;
  *) exit 1 ;;
esac
STUB
cat > "${fixture}/bin/helm" << 'STUB'
#!/usr/bin/env bash
printf 'helm %s\n' "$*" >> "${CALLS}"
STUB
# Each call gives another password: 1000...0, 2000...0.
cat > "${fixture}/bin/openssl" << 'STUB'
#!/usr/bin/env bash
[[ "$*" == 'rand -hex 32' && "${STUB_FAIL:-}" != openssl ]] || exit 1
echo >> "${CALLS}.openssl"
printf '%d%063d\n' "$(wc -l < "${CALLS}.openssl")" 0
STUB
chmod +x "${fixture}/bin/"*

# Without a controlling terminal, a run cannot wait for input. macOS has no setsid.
if command -v setsid > /dev/null; then
  NOTTY=(setsid -w)
else
  NOTTY=(perl -MPOSIX -e 'POSIX::setsid() >= 0 or die "setsid: $!\n"; exec @ARGV or die "exec: $!\n"' --)
fi
# recipe [<option>...]: ${out}, ${rc}, ${CALLS} and ${APPLIED} hold this run.
recipe() {
  : > "${CALLS}"
  : > "${APPLIED}"
  rm -f "${CALLS}.openssl" "${CALLS}.login"
  rc=0
  out="$("${NOTTY[@]}" bash scripts/recipes/postgres/install.sh --namespace db "$@" < /dev/null 2>&1)" || rc=$?
  # MDAw is the encoded form of 000.
  if grep -qE '[0-9]0{20}|(MDAw){5}' <<< "${out}$(cat "${CALLS}")"; then fail "a password is in the output or in the arguments"; fi
  if grep -q '^helm ' "${CALLS}"; then fail "a call of Helm: $(cat "${CALLS}")"; fi
}
ok() {
  recipe "$@"
  [[ "${rc}" == 0 ]] || fail "the run with $* failed: ${out}"
}
writes() { grep -vE '^kubectl (.* )?(get|config|create namespace|rollout|exec) ' "${CALLS}" || true; }
# logged_in <first digit>: the run tested the login with this password, after the server was ready.
logged_in() {
  # shellcheck disable=SC2016 # The shell in the container expands it.
  [[ "$(tail -n 2 "${CALLS}")" == 'kubectl -n db rollout status statefulset/postgres --timeout=300s
kubectl -n db exec -i postgres-0 -c postgres -- sh -c PGPASSWORD="$(cat)" psql -w -h "$(hostname)" -U app -d app -c "select 1"' ]] ||
    fail "no login test at the end: $(cat "${CALLS}")"
  [[ "$(cat "${CALLS}.login")" == "$(printf '%d%063d' "$1" 0)" ]] || fail "the login test used another password than ${1}000...0"
}
# refuses <text> [<option>...]: the run fails with this text and without a write.
refuses() {
  recipe "${@:2}"
  [[ "${rc}" == 1 && "${out}" == *"$1"* ]] || fail "no refusal with '$1' (exit ${rc}): ${out}"
  [[ -z "$(writes)" ]] || fail "a write before the refusal '$1': $(writes)"
}
objects() { awk '/^kind:/ { kind = $2 } /^  name:/ { print kind, $2 }' "${APPLIED}"; }
has() { [[ "$(cat "${APPLIED}")" == *"$1"* ]] || fail "the manifests lack: $1"; }

# A first installation.
STUB_OPERATOR=true ok
[[ "$(objects)" == 'Secret postgres
Service postgres
ConfigMap postgres
NetworkPolicy postgres
StatefulSet postgres
ServiceMonitor postgres' ]] || fail "unexpected objects: $(objects)"
[[ "$(writes)" == 'kubectl apply -f -
kubectl create -f -
kubectl apply -f -' ]] || fail "unexpected calls: $(cat "${CALLS}")"
logged_in 1
has "  password: $(printf '1%063d' 0 | base64 | tr -d '\n')
  postgres-password: $(printf '2%063d' 0 | base64 | tr -d '\n')
"
if grep -qE '__|itnami' "${APPLIED}"; then fail "a rest of the template or a mention of Bitnami"; fi
has '
          image: docker.io/library/postgres:18
'
grep -q '^          image: docker.io/prometheuscommunity/postgres-exporter:v[0-9.]*@sha256:' "${APPLIED}" || fail "the exporter is not pinned"
has '          imagePullPolicy: Always
'
has '      securityContext:
        runAsNonRoot: true
        runAsUser: 999
        runAsGroup: 999
        fsGroup: 999
'
for line in 'allowPrivilegeEscalation: false' 'readOnlyRootFilesystem: true' 'drop: \[ALL\]'; do
  [[ "$(grep -c "^ *${line}\$" "${APPLIED}")" == 2 ]] || fail "not both containers have ${line}"
done
has '          volumeMounts:
            - {name: data, mountPath: /var/lib/postgresql}
            - {name: tmp, mountPath: /tmp}
            - {name: run, mountPath: /var/run/postgresql}
            - {name: init, mountPath: /docker-entrypoint-initdb.d}
'
has '    - metadata: {name: data}
      spec: {accessModes: [ReadWriteOnce], resources: {requests: {storage: "20Gi"}}}
'
has 'command: [psql, -h, 127.0.0.1, -U, app, -d, app, -c, select 1]'
has "
    \\getenv password APP_PASSWORD
    CREATE ROLE app LOGIN PASSWORD :'password';
    CREATE DATABASE app OWNER app;
"
has '
          env:
            - name: POSTGRES_PASSWORD
              valueFrom: {secretKeyRef: {name: postgres, key: postgres-password}}
            - name: APP_PASSWORD
              valueFrom: {secretKeyRef: {name: postgres, key: password}}
'
has '
            - name: DATA_SOURCE_NAME
              value: postgresql://postgres@127.0.0.1:5432/postgres?sslmode=disable
'
# The Service finds the pod, and the ServiceMonitor finds the Service by its label.
has '
  labels:
    app: postgres
spec:
  selector:
    app: postgres
  ports:
    - {name: postgres, port: 5432, targetPort: 5432}
    - {name: metrics, port: 9187, targetPort: 9187}
'
has '
  selector:
    matchLabels:
      app: postgres
  endpoints:
    - port: metrics
'
# Every pod reaches the database, and only the monitoring reaches the exporter.
has '
kind: NetworkPolicy
metadata:
  name: postgres
  namespace: "db"
spec:
  podSelector:
    matchLabels:
      app: postgres
  policyTypes: [Ingress]
  ingress:
    - ports:
        - {protocol: TCP, port: 5432}
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: "monitoring"
      ports:
        - {protocol: TCP, port: 9187}
---
'
[[ "${out}" == *'postgres.db.svc.cluster.local'* ]] || fail "the output does not name the server: ${out}"
sed '1,/^kind: Secret$/d' "${APPLIED}" | sed '1,/^---$/d' > "${fixture}/first"

# A rerun applies the same objects and writes no Secret.
STUB_OPERATOR=true STUB_SECRET=true STUB_CLAIM=true ok
[[ "$(writes)" == 'kubectl apply -f -
kubectl apply -f -' && ! -e "${CALLS}.openssl" ]] || fail "unexpected calls of a rerun: $(writes)"
sed '1,/^---$/d' "${APPLIED}" | cmp "${fixture}/first" -
logged_in 9

# After --uninstall and the delete of the claim, the kept passwords stay.
STUB_SECRET=true ok
[[ "$(objects)" == 'Service postgres
ConfigMap postgres
NetworkPolicy postgres
StatefulSet postgres' ]] || fail "unexpected objects without the operator: $(objects)"
ok --storage=5Gi
has 'requests: {storage: "5Gi"}'

# A server that is not ready.
kubectl="kubectl --kubeconfig ${KUBECONFIG} --context smoke"
install='netcup-kube install postgres --namespace db'
prints() { [[ "${out}" == *"$1"* ]] || fail "the output lacks '$1': ${out}"; }
STUB_FAIL='rollout status' recipe
[[ "${rc}" == 1 && "${out}" != *'Connection'* ]] || fail "the run passes without a ready server: ${out}"
for text in 'deletes all data' "${kubectl} -n db logs postgres-0 -c postgres" "${kubectl} -n db delete pod postgres-0" "
  1. ${install} --uninstall
  2. ${kubectl} -n db delete pvc data-postgres-0
  3. ${install} --storage 20Gi"; do
  prints "${text}"
done
# With --env-file, the printed recipe commands select the same target.
NETCUP_KUBE_CONFIG_SOURCE='/a b/target.env' STUB_FAIL='rollout status' recipe --storage 5Gi
prints "
  1. ${install} --env-file /a\\ b/target.env --uninstall
  2. ${kubectl} -n db delete pvc data-postgres-0
  3. ${install} --env-file /a\\ b/target.env --storage 5Gi"

# A Secret that does not fit the data: the server is ready, but the login fails.
STUB_SECRET=true STUB_CLAIM=true STUB_FAIL='exec -i' recipe
[[ "${rc}" == 1 && "${out}" != *'Connection details'* ]] || fail "the run passes without a login: ${out}"
prints 'The login as the user app with the password in the Secret postgres failed.'
prints 'Keep the claim data-postgres-0'

# Refusals before the first change.
STUB_CLAIM=true refuses 'The claim data-postgres-0 exists without the Secret postgres'
prints "
  1. ${install} --uninstall
  2. ${kubectl} -n db delete pvc data-postgres-0"
prints 'delete all data'
NETCUP_KUBE_CONFIG_SOURCE='/a b/target.env' STUB_CLAIM=true refuses "1. ${install} --env-file /a\\ b/target.env --uninstall"
incomplete='The Secret postgres in the namespace db needs a value in each of its keys password and postgres-password. Nothing was changed.'
# A missing key and an empty value give the same output of kubectl.
STUB_SECRET=true STUB_APP='' refuses "${incomplete}"
STUB_SECRET=true STUB_ADMIN='' refuses "${incomplete}"
STUB_SECRET=true STUB_APP='' STUB_ADMIN='' STUB_CLAIM=true refuses "${incomplete}"
for read in 'get secret' 'get pvc' 'get crd'; do
  STUB_FAIL="${read}" refuses 'Could not read the cluster state. Nothing was changed.'
done
STUB_FAIL=openssl refuses 'Could not generate the passwords. Nothing was changed.'
STUB_FAIL='config current-context' refuses 'Could not read the current context'
refuses 'Unknown argument: --password' --password x
for storage in '' 20 '20Gi"' '1|2'; do refuses '--storage must be ' --storage "${storage}"; done
refuses '--namespace must be ' --namespace 'a_b'

# --uninstall keeps the claim and the Secret.
STUB_OPERATOR=true ok --uninstall
[[ "$(writes)" == 'kubectl delete --ignore-not-found=true servicemonitor postgres -n db
kubectl delete --ignore-not-found=true statefulset,service,configmap,networkpolicy postgres -n db' ]] || fail "unexpected uninstall: $(writes)"
ok --uninstall
[[ "$(writes)" == 'kubectl delete --ignore-not-found=true statefulset,service,configmap,networkpolicy postgres -n db' ]] || fail "unexpected uninstall: $(writes)"
STUB_FAIL='get crd' refuses 'Could not read the cluster state. Nothing was changed.' --uninstall
STUB_FAIL=statefulset recipe --uninstall
[[ "${rc}" == 1 && "${out}" != *'The claim'* ]] || fail "the uninstall hides a failed delete: ${out}"
echo "  ✓ postgres recipe"

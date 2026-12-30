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
Install kube-prometheus-stack on the cluster using Helm (Grafana + Prometheus + Alertmanager).

Usage:
  netcup-kube install kube-prometheus-stack [--namespace monitoring] [--host grafana.example.com] [--password <pass>] [--uninstall]

Options:
  --namespace <name>   Namespace to install into (default: monitoring).
  --host <fqdn>        Create a Traefik Ingress for Grafana (entrypoint: web).
  --password <pass>    Grafana admin password of a new installation (default: the chart generates one).
                       Refused when the Grafana Secret exists, because Grafana would keep the old password.
  --uninstall          Uninstall kube-prometheus-stack (Helm release 'kube-prometheus-stack' in the namespace).
  -h, --help           Show this help.

Environment:
  KUBECONFIG           Kubeconfig to use. If not set, defaults to /etc/rancher/k3s/k3s.yaml (on the node).
  ALERT_SMTP_HOST, ALERT_SMTP_PORT, ALERT_SMTP_FROM, ALERT_SMTP_TO, ALERT_SMTP_USER, ALERT_SMTP_PASSWORD_SECRET
                       Mail server, addresses, user and name of the Secret with the password for alerts by email.
                       Set all or none. Without them, alerts send no email, and a rerun removes an earlier email setup.

Notes:
  - This installs kube-prometheus-stack from the prometheus-community Helm chart.
  - Includes: Grafana (dashboards), Prometheus (metrics), Alertmanager (alerts)
  - Pre-configured with dashboards for Kubernetes monitoring
  - A rerun updates an existing installation and keeps its data and its login.
    Read scripts/recipes/kube-prometheus-stack/README.md before an update.
  - The recipe stops before any change when the installed chart is newer than the pinned one,
    when a Helm operation is pending, and when it cannot read the release.
  - --host does not change Caddy. The recipe prints the command to run next:
    netcup-kube remote --config <deployment.env> run -- dns --type edge-http --add-domains <fqdn>
    The dns command changes only the host list of Caddy. Read the printed notes first.
EOF
}

NAMESPACE="monitoring"
HOST=""
PASSWORD=""
UNINSTALL="false"
MAIL="false"

# Sets MAIL. The values go into YAML and into the Go templates of Alertmanager, so no form allows a quote or a brace.
check_mail_settings() {
  # In some locales, [a-z] also matches uppercase letters.
  local LC_ALL=C name missing=""
  for name in ALERT_SMTP_HOST ALERT_SMTP_PORT ALERT_SMTP_FROM ALERT_SMTP_TO ALERT_SMTP_USER ALERT_SMTP_PASSWORD_SECRET; do
    if [[ -n "${!name:-}" ]]; then MAIL="true"; else missing+=" ${name}"; fi
  done
  [[ "${MAIL}" == "true" ]] || return 0
  [[ -z "${missing}" ]] ||
    die "The mail settings for alerts are incomplete. Nothing was changed. Set these missing variables, or remove all ALERT_SMTP_* variables:${missing}"
  local address='^[A-Za-z0-9_%+-]+(\.[A-Za-z0-9_%+-]+)*@([A-Za-z0-9-]+\.)+[A-Za-z0-9-]+$'
  require_form ALERT_SMTP_HOST "${ALERT_SMTP_HOST}" '^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?$' "a lowercase host name with a domain, for example mail.example.com"
  [[ "${ALERT_SMTP_PORT}" =~ ^[1-9][0-9]{0,4}$ && "${ALERT_SMTP_PORT}" -le 65535 ]] ||
    die "ALERT_SMTP_PORT must be a port number from 1 to 65535, for example 465."
  require_form ALERT_SMTP_FROM "${ALERT_SMTP_FROM}" "${address}" "one plain address, for example alerts@example.com"
  require_form ALERT_SMTP_TO "${ALERT_SMTP_TO}" "${address}" "one plain address, for example ops@example.com"
  require_form ALERT_SMTP_USER "${ALERT_SMTP_USER}" '^[A-Za-z0-9._%+@-]+$' "a user name of letters, digits and the characters . _ % + @ -"
  require_form ALERT_SMTP_PASSWORD_SECRET "${ALERT_SMTP_PASSWORD_SECRET}" '^[a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])?$' "the name of a Secret, for example alert-mail"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --namespace)
      shift
      NAMESPACE="${1:-}"
      ;;
    --namespace=*)
      NAMESPACE="${1#*=}"
      ;;
    --host)
      shift
      HOST="${1:-}"
      ;;
    --host=*)
      HOST="${1#*=}"
      ;;
    --password)
      shift
      PASSWORD="${1:-}"
      ;;
    --password=*)
      PASSWORD="${1#*=}"
      ;;
    --uninstall)
      UNINSTALL="true"
      ;;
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

[[ -n "${NAMESPACE}" ]] || die "Namespace is required"
[[ "${UNINSTALL}" == "true" || "${PASSWORD}" != *[[:cntrl:]]* ]] || die "--password must not contain control characters."
[[ "${UNINSTALL}" == "true" ]] || check_mail_settings
kubectl="$(recipe_kubectl_command)"

if [[ "${UNINSTALL}" == "true" ]]; then
  recipe_confirm_or_die "Uninstall kube-prometheus-stack (Helm release 'kube-prometheus-stack') from namespace ${NAMESPACE}"
  log "Uninstalling kube-prometheus-stack from namespace: ${NAMESPACE}"
  helm uninstall kube-prometheus-stack --namespace "${NAMESPACE}" || true
  recipe_kdelete ingress grafana -n "${NAMESPACE}"
  echo
  log "Uninstall requested. Note: PVCs may remain depending on storage class/reclaim policy."
  exit 0
fi

log "Installing kube-prometheus-stack into namespace: ${NAMESPACE}"

unreadable="Could not read a usable state of the Helm release kube-prometheus-stack in namespace ${NAMESPACE}. Nothing was changed. Check it with: helm history kube-prometheus-stack --namespace ${NAMESPACE}"
release="$(helm list -n "${NAMESPACE}" --filter '^kube-prometheus-stack$' --deployed --failed --pending --uninstalling -o yaml)" || die "${unreadable}"
if [[ "${release}" != "[]" ]]; then
  installed="$(sed -n 's/^[- ] chart: kube-prometheus-stack-//p' <<< "${release}")"
  status="$(sed -n 's/^[- ] status: //p' <<< "${release}")"
  [[ "${installed}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "${unreadable}"
  case "${status}" in
    deployed | failed) ;;
    pending-*)
      die "The Helm release kube-prometheus-stack is in the state ${status}. Nothing was changed. Make sure that no other Helm run is active. Choose the last deployed revision of 'helm history kube-prometheus-stack --namespace ${NAMESPACE}' and run: helm rollback kube-prometheus-stack <revision> --namespace ${NAMESPACE}. After an interrupted first installation, run the recipe with --uninstall instead. After an interrupted update, read \"Way back\" in ${SCRIPT_DIR}/README.md first."
      ;;
    *) die "${unreadable}" ;;
  esac
  newest="$(printf '%s\n' "${installed}" "${CHART_VERSION_KUBE_PROMETHEUS_STACK}" | sort -V | tail -n 1)"
  [[ "${newest}" == "${CHART_VERSION_KUBE_PROMETHEUS_STACK}" ]] ||
    die "The installed chart ${installed} is newer than the chart ${CHART_VERSION_KUBE_PROMETHEUS_STACK} of this recipe. Nothing was changed. Update your checkout of netcup-kube."
fi

chart_values=""
if [[ -n "${PASSWORD}" ]]; then
  secret="$(read_object get secret kube-prometheus-stack-grafana -n "${NAMESPACE}" -o name)"
  [[ -z "${secret}" ]] ||
    die "--password works only for a new installation, because Grafana keeps the login in its database. Nothing was changed. To keep the existing password, rerun without --password. To change it, first change the password in Grafana, then update the Secret kube-prometheus-stack-grafana. The commands are in ${SCRIPT_DIR}/README.md."
  # Single-quoted YAML scalar with doubled quotes. Bash 3.2 would keep the backslashes of \'\' in the replacement.
  quote="'"
  chart_values="grafana: {adminPassword: '${PASSWORD//${quote}/${quote}${quote}}'}"
fi

if [[ "${MAIL}" == "true" ]]; then
  # The template prints only a marker, so this script never holds the password.
  mail_secret="$(read_object get secret "${ALERT_SMTP_PASSWORD_SECRET}" -n "${NAMESPACE}" -o 'go-template={{if .data.password}}ok{{else}}no-key{{end}}')"
  if [[ "${mail_secret}" != "ok" ]]; then
    problem="The Secret ${ALERT_SMTP_PASSWORD_SECRET} does not exist in namespace ${NAMESPACE}."
    [[ -z "${mail_secret}" ]] || problem="The Secret ${ALERT_SMTP_PASSWORD_SECRET} in namespace ${NAMESPACE} has no value in the key password."
    die "${problem} Nothing was changed. Store the password of the mail user with these commands, then rerun the recipe. Run the read line alone and enter the password, which stays hidden. Then run the other lines. If you paste all lines together, some shells take the second line as the password.
  read -rs ALERT_PASSWORD
  printf '%s' \"\${ALERT_PASSWORD}\" | ${kubectl} create secret generic ${ALERT_SMTP_PASSWORD_SECRET} -n ${NAMESPACE} --from-file=password=/dev/stdin --dry-run=client -o yaml | ${kubectl} apply -n ${NAMESPACE} --server-side -f -
  unset ALERT_PASSWORD
If the namespace does not exist, create it first: ${kubectl} create namespace ${NAMESPACE}"
  fi
  # The default HTML of Alertmanager links to its internal address, which spam filters reject. An empty html field sends
  # only this text. The indentation belongs to the YAML block below.
  mail_text='              {{ range .Alerts }}{{ .Status | toUpper }}: {{ .Labels.alertname }}
              {{ with .Labels.severity }}Severity: {{ . }}
              {{ end }}{{ with .Labels.namespace }}Namespace: {{ . }}
              {{ end }}{{ range (.Labels.Remove (stringSlice "alertname" "severity" "namespace" "prometheus")).SortedPairs }}{{ .Name }}: {{ .Value }}
              {{ end }}{{ with .Annotations.summary }}Summary: {{ . }}
              {{ end }}{{ with .Annotations.description }}Description: {{ . }}
              {{ end }}Started: {{ .StartsAt.UTC.Format "2006-01-02 15:04 UTC" }}
              {{ if eq .Status "resolved" }}Ended: {{ .EndsAt.UTC.Format "2006-01-02 15:04 UTC" }}
              {{ end }}
              {{ end }}'
  # repeat_interval of the warnings: Alertmanager compares it with the time after the last delivery, so 24h would skip
  # every second day. All other alerts keep the root route of the chart, which goes to the receiver 'null'.
  # The two overcommit alerts are normal on a small cluster with CI runners, so they send no email.
  chart_values+="
alertmanager:
  alertmanagerSpec:
    secrets: ['${ALERT_SMTP_PASSWORD_SECRET}']
  config:
    global:
      smtp_smarthost: '${ALERT_SMTP_HOST}:${ALERT_SMTP_PORT}'
      smtp_from: '${ALERT_SMTP_FROM}'
      smtp_auth_username: '${ALERT_SMTP_USER}'
      smtp_auth_password_file: '/etc/alertmanager/secrets/${ALERT_SMTP_PASSWORD_SECRET}/password'
      smtp_require_tls: true
    route:
      routes:
        - matchers: ['severity = critical']
          receiver: critical-email
          group_by: [alertname, namespace]
          group_wait: 0s
          repeat_interval: 12h
        - matchers: ['alertname =~ \"KubeCPUOvercommit|KubeMemoryOvercommit\"']
          receiver: 'null'
        - matchers: ['severity = warning']
          receiver: warning-email
          group_by: [severity]
          group_wait: 5m
          group_interval: 24h
          repeat_interval: 23h
    receivers:
      - name: 'null'
      - name: critical-email
        email_configs:
          - to: '${ALERT_SMTP_TO}'
            send_resolved: true
            html: ''
            text: &alert_text |
${mail_text}
      - name: warning-email
        email_configs: [{to: '${ALERT_SMTP_TO}', send_resolved: false, html: '', text: *alert_text}]"
fi

# Ensure namespace exists
recipe_ensure_namespace "${NAMESPACE}"

# Add prometheus-community Helm repo
log "Adding prometheus-community Helm repository"
recipe_helm_repo_add "prometheus-community" "https://prometheus-community.github.io/helm-charts"

# Helm does not update the CRDs of a chart. It also does not wait for CRDs that exist already.
log "Applying the CRDs of the chart ${CHART_VERSION_KUBE_PROMETHEUS_STACK}"
crds="$(helm show crds prometheus-community/kube-prometheus-stack --version "${CHART_VERSION_KUBE_PROMETHEUS_STACK}")" ||
  die "Could not load the CRDs of the chart. The installation was not changed. Rerun the recipe."
k apply --server-side --force-conflicts -f - <<< "${crds}" ||
  die "Could not apply the CRDs. The chart was not changed. Rerun the recipe."
k wait --for=condition=Established --timeout=1m -f - <<< "${crds}" ||
  die "The CRDs are not ready. The chart was not changed. Rerun the recipe."

# Install/Upgrade kube-prometheus-stack. A password travels on stdin, because other users can read arguments with ps.
log "Installing/Upgrading kube-prometheus-stack via Helm (this may take a few minutes)"
helm upgrade --install kube-prometheus-stack prometheus-community/kube-prometheus-stack \
  --namespace "${NAMESPACE}" \
  --version "${CHART_VERSION_KUBE_PROMETHEUS_STACK}" \
  --values "${SCRIPT_DIR}/values.yaml" \
  --values - \
  --wait \
  --timeout 10m <<< "${chart_values}"

log "kube-prometheus-stack installed successfully!"
echo

if [[ -n "${HOST}" ]]; then
  log "Creating/Updating Traefik ingress for Grafana at ${HOST}"
  k apply -f - << EOF
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: grafana
  namespace: ${NAMESPACE}
spec:
  rules:
  - host: ${HOST}
    http:
      paths:
      - path: /
        pathType: Prefix
        backend:
          service:
            name: kube-prometheus-stack-grafana
            port:
              number: 80
EOF

  recipe_maybe_add_edge_http_domain "${HOST}"
fi

echo
echo "Grafana UI:"
if [[ -n "${HOST}" ]]; then
  echo "  URL:      https://${HOST}/"
else
  echo "  Port-forward: ${kubectl} port-forward -n ${NAMESPACE} svc/kube-prometheus-stack-grafana 3000:80"
  echo "  Then open: http://localhost:3000"
fi
echo "  Username: admin"
echo
echo "To retrieve the Grafana admin password:"
echo "  ${kubectl} get secret -n ${NAMESPACE} kube-prometheus-stack-grafana -o jsonpath='{.data.admin-password}' | base64 -d && echo"
echo
echo "IMPORTANT: Store the password securely. Avoid displaying it in logs or screenshots."
echo
echo "Prometheus UI:"
echo "  Port-forward: ${kubectl} port-forward -n ${NAMESPACE} svc/kube-prometheus-stack-prometheus 9090:9090"
echo "  Then open: http://localhost:9090"
echo
echo "Alertmanager UI:"
echo "  Port-forward: ${kubectl} port-forward -n ${NAMESPACE} svc/kube-prometheus-stack-alertmanager 9093:9093"
echo "  Then open: http://localhost:9093"
echo
if [[ "${MAIL}" == "true" ]]; then
  echo "Alert email: wait until Alertmanager is ready:"
  echo "  ${kubectl} rollout status -n ${NAMESPACE} statefulset/alertmanager-kube-prometheus-stack-alertmanager"
  echo "After a change of existing mail settings, also wait about two minutes, because Alertmanager loads them without a restart."
  echo "Then check the delivery. This adds a critical test alert, which sends an email now and another one after it ends in about 5 minutes:"
  echo "  ${kubectl} exec -n ${NAMESPACE} alertmanager-kube-prometheus-stack-alertmanager-0 -c alertmanager -- amtool --alertmanager.url=http://localhost:9093 alert add alertname=NetcupKubeTest severity=critical"
else
  log "Alerts send no email. To change that, set the ALERT_SMTP_* variables. Read \"Alert email\" in ${SCRIPT_DIR}/README.md."
fi
echo
echo "Pre-configured Grafana dashboards:"
echo "  - Kubernetes / Compute Resources / Cluster"
echo "  - Kubernetes / Compute Resources / Namespace (Pods)"
echo "  - Node Exporter / Nodes"
echo "  - And many more in the 'Dashboards' menu!"
echo
echo "Importing community dashboards..."
IMPORT_SCRIPT="${SCRIPT_DIR}/import-dashboards.sh"
if [[ -x "${IMPORT_SCRIPT}" ]]; then
  # Always use the port-forward: Caddy may not serve ${HOST} yet.
  if ! "${IMPORT_SCRIPT}" --namespace "${NAMESPACE}"; then
    echo ""
    echo "⚠ WARNING: Dashboard import encountered errors, but kube-prometheus-stack is installed."
    echo "  You can retry dashboard import later with:"
    echo "    ${IMPORT_SCRIPT} --namespace ${NAMESPACE}"
  fi
else
  log "⚠ Dashboard import script not found at ${IMPORT_SCRIPT}"
fi

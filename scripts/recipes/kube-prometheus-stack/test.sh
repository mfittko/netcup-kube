#!/usr/bin/env bash
# Offline checks of the alert email of the kube-prometheus-stack recipe with stubs of kubectl and helm. Nothing reaches
# a cluster or a mail server. tests/integration/smoke.sh runs it in CI.
# With REAL_CHART=true, it also loads the pinned chart from its Helm repository and renders it with the real helm.
# It then tests the routes and renders the text of the emails with amtool from the Alertmanager image of the chart, which needs Docker.
# Usage: [REAL_CHART=true] scripts/recipes/kube-prometheus-stack/test.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL="${SCRIPT_DIR}/install.sh"
TMP="$(mktemp -d)"
trap 'command rm -f -r "${TMP}"' EXIT
REAL_HELM=""
[[ "${REAL_CHART:-false}" != "true" ]] || REAL_HELM="$(command -v helm)"

mkdir "${TMP}/bin"
# MAIL_SECRET is the state of the Secret alert-mail: ok, no-key or empty for a missing one. Every call goes to ${CALLS}.
# A read of the Secret in another form than the check of the recipe shows the password.
cat > "${TMP}/bin/kubectl" << 'EOF'
#!/usr/bin/env bash
printf 'kubectl %s\n' "$*" >> "${CALLS}"
if [[ -n "${STUB_FAIL:-}" && "$*" == *"${STUB_FAIL}"* ]]; then
  echo "stub: connection refused" >&2
  exit 1
fi
case "$*" in
  "config current-context") echo "my context" ;;
  "get secret alert-mail -n monitoring -o go-template={{if .data.password}}ok{{else}}no-key{{end}} --ignore-not-found")
    printf '%s' "${MAIL_SECRET}"
    ;;
  *"secret alert-mail"*) echo "${MARKER}" ;;
  *" create secret generic alert-mail -n monitoring --from-file=password=/dev/stdin --dry-run=client -o yaml") cat ;;
  *" apply -n monitoring --server-side -f -") cat > "${TMP}/applied" ;;
  *"admin-password"*) echo "dA==" ;;
  "port-forward "*) exit 1 ;;
esac
EOF
cat > "${TMP}/bin/helm" << 'EOF'
#!/usr/bin/env bash
printf 'helm %s\n' "$*" >> "${CALLS}"
case "$*" in
  "list "*) echo "[]" ;;
  "upgrade "*) cat > "${TMP}/values" ;;
esac
EOF
chmod +x "${TMP}/bin/"*
: > "${TMP}/kubeconfig"

export TMP PATH="${TMP}/bin:${PATH}" KUBECONFIG="${TMP}/kubeconfig" CALLS="${TMP}/calls" MARKER="marker-password-$$"
unset DRY_RUN STUB_FAIL NETCUP_KUBE_CONFIG_SOURCE
unset ALERT_SMTP_HOST ALERT_SMTP_PORT ALERT_SMTP_FROM ALERT_SMTP_TO ALERT_SMTP_USER ALERT_SMTP_PASSWORD_SECRET
KUBECTL="kubectl --kubeconfig ${KUBECONFIG} --context my\\ context"
MAIL=(ALERT_SMTP_HOST=mail.example.com ALERT_SMTP_PORT=465 ALERT_SMTP_FROM=alerts@example.com
  ALERT_SMTP_TO=ops@example.com ALERT_SMTP_USER=alerts ALERT_SMTP_PASSWORD_SECRET=alert-mail)

fail() {
  echo "FAIL: $*" >&2
  exit 1
}
# install [<variable>=<value>...] [-- <option>...]: ${out}, ${rc}, ${CALLS} and ${TMP}/values hold this run.
install() {
  local vars=(MAIL_SECRET=ok)
  while [[ $# -gt 0 && "$1" != -- ]]; do
    vars+=("$1")
    shift
  done
  [[ $# -eq 0 ]] || shift
  : > "${CALLS}"
  command rm -f "${TMP}/values"
  rc=0
  out="$(env "${vars[@]}" "${BASH}" "${INSTALL}" "$@" < /dev/null 2>&1)" || rc=$?
  [[ "${out}$(cat "${CALLS}" "${TMP}/values" 2> /dev/null)" != *"${MARKER}"* ]] || fail "the password is in the output, a call or the values"
}
# refuses <text> <variable>...: only reads are allowed before the refusal.
refuses() {
  local want="$1"
  shift
  install "$@"
  [[ "${rc}" == 1 && "${out}" == *"${want}"* ]] || fail "$*: want the refusal '${want}' (exit ${rc}): ${out}"
  ! grep -qvE '^(kubectl (config current-context|get )|helm list )' "${CALLS}" || fail "$*: a change before the refusal: $(cat "${CALLS}")"
}

# Without mail settings: no values, no test command and a note.
install
[[ "${rc}" == 0 && "${out}" == *"Alerts send no email."* && "${out}" != *amtool* ]] || fail "without settings (exit ${rc}): ${out}"
[[ -f "${TMP}/values" ]] || fail "helm did not run without settings"
[[ "$(cat "${TMP}/values")" == "" ]] || fail "values without settings: $(cat "${TMP}/values")"
! grep -q alert-mail "${CALLS}" || fail "a read of the mail Secret without settings"

# With all settings, next to a Grafana password.
cat > "${TMP}/want" << 'EOF'
grafana: {adminPassword: 'x'}
alertmanager:
  alertmanagerSpec:
    secrets: ['alert-mail']
  config:
    global:
      smtp_smarthost: 'mail.example.com:465'
      smtp_from: 'alerts@example.com'
      smtp_auth_username: 'alerts'
      smtp_auth_password_file: '/etc/alertmanager/secrets/alert-mail/password'
      smtp_require_tls: true
    route:
      routes:
        - matchers: ['severity = critical']
          receiver: critical-email
          group_by: [alertname, namespace]
          group_wait: 0s
          repeat_interval: 12h
        - matchers: ['alertname =~ "KubeCPUOvercommit|KubeMemoryOvercommit"']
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
          - to: 'ops@example.com'
            send_resolved: true
            html: ''
            text: &alert_text |
              {{ range .Alerts }}{{ .Status | toUpper }}: {{ .Labels.alertname }}
              {{ with .Labels.severity }}Severity: {{ . }}
              {{ end }}{{ with .Labels.namespace }}Namespace: {{ . }}
              {{ end }}{{ range (.Labels.Remove (stringSlice "alertname" "severity" "namespace" "prometheus")).SortedPairs }}{{ .Name }}: {{ .Value }}
              {{ end }}{{ with .Annotations.summary }}Summary: {{ . }}
              {{ end }}{{ with .Annotations.description }}Description: {{ . }}
              {{ end }}Started: {{ .StartsAt.UTC.Format "2006-01-02 15:04 UTC" }}
              {{ if eq .Status "resolved" }}Ended: {{ .EndsAt.UTC.Format "2006-01-02 15:04 UTC" }}
              {{ end }}
              {{ end }}
      - name: warning-email
        email_configs: [{to: 'ops@example.com', send_resolved: false, html: '', text: *alert_text}]
EOF
install "${MAIL[@]}" -- --password x
[[ "${rc}" == 0 && "${out}" != *"Alerts send no email."* ]] || fail "with settings (exit ${rc}): ${out}"
diff "${TMP}/want" "${TMP}/values" || fail "wrong values with settings"
[[ "${out}" == *"  ${KUBECTL} rollout status -n monitoring statefulset/alertmanager-kube-prometheus-stack-alertmanager"$'\n'* ]] ||
  fail "no command that waits for Alertmanager: ${out}"
[[ "${out}" == *"  ${KUBECTL} exec -n monitoring alertmanager-kube-prometheus-stack-alertmanager-0 -c alertmanager -- amtool --alertmanager.url=http://localhost:9093 alert add alertname=NetcupKubeTest severity=critical"$'\n'* ]] ||
  fail "no test command: ${out}"
[[ "$(grep -c amtool <<< "${out}")" == 1 ]] || fail "more than one test command: ${out}"
! grep -q amtool "${CALLS}" || fail "the recipe sent the test alert itself"

if [[ -n "${REAL_HELM}" ]]; then
  version="$(sed -n 's/^CHART_VERSION_KUBE_PROMETHEUS_STACK=//p' "${SCRIPT_DIR}/../recipes.conf")"
  "${REAL_HELM}" pull kube-prometheus-stack --repo https://prometheus-community.github.io/helm-charts --version "${version}" -d "${TMP}"
  render() { "${REAL_HELM}" template kube-prometheus-stack "${TMP}/kube-prometheus-stack-${version}.tgz" -n monitoring "$@"; }
  # This pattern finds every rule, scrape target and dashboard of the three components in the default chart.
  k3s='controller-?manager|kube-?proxy|(kube-?|system-)scheduler'
  render > "${TMP}/default.yaml"
  grep -iE "${k3s}" "${TMP}/default.yaml" > "${TMP}/k3s"
  render --values "${SCRIPT_DIR}/values.yaml" --values "${TMP}/values" > "${TMP}/chart.yaml"
  for name in 'alert: KubeControllerManagerDown' 'alert: KubeProxyDown' 'alert: KubeSchedulerDown' \
    'name: kube-prometheus-stack-kube-controller-manager' 'name: kube-prometheus-stack-kube-proxy' 'name: kube-prometheus-stack-kube-scheduler'; do
    grep -q "${name}\$" "${TMP}/k3s" || fail "the default chart has no '${name}', so this test checks nothing"
  done
  ! grep -iE "${k3s}" "${TMP}/chart.yaml" || fail "the chart still has objects of the K3s components"
  for name in KubeCPUOvercommit KubeMemoryOvercommit; do
    grep -q "alert: ${name}\$" "${TMP}/chart.yaml" || fail "the chart lost the alert ${name}"
  done
  config="$(sed -n 's/^  alertmanager.yaml: "\(.*\)"$/\1/p' "${TMP}/chart.yaml" | base64 -d)"
  for text in 'resolve_timeout: 5m' 'name: "null"' 'name: critical-email' 'name: warning-email' 'to: ops@example.com' \
    'receiver: critical-email' 'receiver: warning-email' 'smtp_smarthost: mail.example.com:465' 'group_interval: 24h' 'repeat_interval: 23h'; do
    grep -qF "${text}" <<< "${config}" || fail "the Alertmanager configuration has no '${text}': ${config}"
  done
  # The route for all other severities.
  grep -qx '  receiver: "null"' <<< "${config}" || fail "wrong root route: ${config}"
  grep -A1 '^  secrets:$' "${TMP}/chart.yaml" | grep -q -- '- alert-mail$' || fail "Alertmanager does not mount the Secret"

  image="$(sed -n 's/^  image: "\{0,1\}\([^" ]*\/alertmanager:[^" ]*\).*/\1/p' "${TMP}/chart.yaml")"
  [[ -n "${image}" ]] || fail "the chart names no Alertmanager image"
  amtool() { docker run --rm -i --network none --entrypoint amtool "${image}" "$@"; }
  amtool check-config <<< "${config}" > "${TMP}/check" 2>&1 || fail "amtool refuses the configuration: $(cat "${TMP}/check")"
  # routes_to <receiver> <label>...: the alert reaches only this receiver.
  routes_to() {
    amtool config routes test --config.file=/dev/stdin --verify.receivers="$1" "${@:2}" <<< "${config}" > "${TMP}/route" 2>&1 ||
      fail "the alert ${*:2} does not reach $1: $(cat "${TMP}/route")"
  }
  routes_to null alertname=KubeCPUOvercommit severity=warning
  routes_to null alertname=KubeMemoryOvercommit severity=warning
  routes_to warning-email alertname=KubePodCrashLooping severity=warning
  routes_to critical-email alertname=KubeAPIDown severity=critical
  [[ "$(grep -c '^  - html: ""$' <<< "${config}")" == 2 ]] || fail "not both receivers have an empty html field: ${config}"
  # text_of <number of the email receiver>: its template without the YAML indentation.
  text_of() {
    awk -v n="$1" '/^    text: \|$/ {i++; on = 1; next} !/^      / {on = 0} on && i == n {print substr($0, 7)}' <<< "${config}"
  }
  # The substitution cuts the last line break of the template, so a real email has one more at its end.
  text="$(text_of 1)"
  [[ "${text}" == *"{{ range .Alerts }}"* && "${text}" == "$(text_of 2)" ]] || fail "not both receivers have the template: ${config}"
  # renders <case> <alerts>: compares the full text with stdin.
  renders() {
    cat > "${TMP}/want"
    printf '{"status": "firing", "externalURL": "http://external.example.com", "alerts": [%s]}' "$2" |
      amtool template render --template.glob=/none --template.data=/dev/stdin --template.text="${text}" > "${TMP}/text" || fail "amtool cannot render: $1"
    ! grep -F '://' "${TMP}/text" || fail "a link in the text: $1"
    diff "${TMP}/want" "${TMP}/text" || fail "wrong text: $1"
  }
  links='"generatorURL": "http://generator.example.com"'
  one='{"status": "firing", "labels": {"alertname": "PodDown", "severity": "critical", "namespace": "shop", "pod": "web-0", "container": "web", "prometheus": "monitoring/main"},
    "annotations": {"summary": "The pod is down.", "description": "The pod web-0 does not answer.", "runbook_url": "http://runbook.example.com"},
    "startsAt": "2026-01-02T01:04:05+02:00", "endsAt": "0001-01-01T00:00:00Z", '"${links}"'}'
  solved='{"status": "resolved", "labels": {"alertname": "DiskFull", "severity": "critical"},
    "annotations": {"summary": "The disk is full."}, "startsAt": "2026-01-02T03:04:05Z", "endsAt": "2026-01-02T01:05:00-03:00", '"${links}"'}'
  no_summary='{"status": "firing", "labels": {"alertname": "NoSummary"},
    "annotations": {"runbook_url": "http://runbook.example.com"}, "startsAt": "2026-01-02T03:04:05Z", "endsAt": "0001-01-01T00:00:00Z", '"${links}"'}'
  special='{"status": "firing", "labels": {"alertname": "A\"b'"'"'c", "severity": "warning", "path": "{{ .Status }}\nnext"},
    "annotations": {"summary": "say \"hi\" }} {{ template \"no\" }}", "description": "line 1\nline 2 <b> & '"'x'"'"}, "startsAt": "2026-01-02T03:04:05Z", "endsAt": "0001-01-01T00:00:00Z", '"${links}"'}'
  renders "one alert" "${one}" << 'EOF'
FIRING: PodDown
Severity: critical
Namespace: shop
container: web
pod: web-0
Summary: The pod is down.
Description: The pod web-0 does not answer.
Started: 2026-01-01 23:04 UTC

EOF
  renders "several alerts" "${one}, ${solved}, ${no_summary}, ${special}" << 'EOF'
FIRING: PodDown
Severity: critical
Namespace: shop
container: web
pod: web-0
Summary: The pod is down.
Description: The pod web-0 does not answer.
Started: 2026-01-01 23:04 UTC

RESOLVED: DiskFull
Severity: critical
Summary: The disk is full.
Started: 2026-01-02 03:04 UTC
Ended: 2026-01-02 04:05 UTC

FIRING: NoSummary
Started: 2026-01-02 03:04 UTC

FIRING: A"b'c
Severity: warning
path: {{ .Status }}
next
Summary: say "hi" }} {{ template "no" }}
Description: line 1
line 2 <b> & 'x'
Started: 2026-01-02 03:04 UTC

EOF
fi

# Incomplete and malformed settings refuse before any call.
for setting in "${MAIL[@]}"; do
  name="${setting%%=*}"
  refuses "or remove all ALERT_SMTP_* variables: ${name}" "${MAIL[@]}" "${name}="
  [[ ! -s "${CALLS}" ]] || fail "a call before the check of ${name}"
done
refuses "variables: ALERT_SMTP_PORT ALERT_SMTP_FROM ALERT_SMTP_TO ALERT_SMTP_USER ALERT_SMTP_PASSWORD_SECRET" ALERT_SMTP_HOST=mail.example.com
malformed() {
  local name="$1" value
  shift
  for value in "$@"; do
    refuses "${name} must be " "${MAIL[@]}" "${name}=${value}"
    [[ ! -s "${CALLS}" ]] || fail "a call before the check of ${name}=${value}"
  done
}
malformed ALERT_SMTP_HOST mail Mail.example.com mail.example.com:465 "mail.example.com'"
malformed ALERT_SMTP_PORT 0 65536 smtp -1 ' 465'
for name in ALERT_SMTP_FROM ALERT_SMTP_TO; do
  malformed "${name}" ops @example.com ops@example "o'ps@example.com" 'o{{ps@example.com' 'Ops <ops@example.com>' \
    a@example.com,b@example.com $'ops@example.com\nx'
done
malformed ALERT_SMTP_USER "a'b" 'a}b' 'a b' $'a\nb'
malformed ALERT_SMTP_PASSWORD_SECRET Alert a/b ../a b-
install "${MAIL[@]}" ALERT_SMTP_PORT=587 ALERT_SMTP_USER=alerts+k3s@example.com
[[ "${rc}" == 0 ]] || fail "valid settings are refused: ${out}"

# The refusals for the Secret print commands that work and keep the password out of the arguments.
refuses "The Secret alert-mail does not exist in namespace monitoring." "${MAIL[@]}" MAIL_SECRET=
refuses "The Secret alert-mail in namespace monitoring has no value in the key password." "${MAIL[@]}" MAIL_SECRET=no-key
commands="$(sed -n 's/^  //p' <<< "${out}")"
[[ "${commands}" == *"| ${KUBECTL} create "*"| ${KUBECTL} apply "* ]] || fail "the commands do not name the cluster: ${commands}"
: > "${CALLS}"
"${BASH}" -c "${commands}" <<< "${MARKER}" || fail "the printed commands fail: ${commands}"
[[ "$(cat "${TMP}/applied")" == "${MARKER}" ]] || fail "the printed commands do not store the password"
! grep -qF "${MARKER}" "${CALLS}" || fail "the printed commands have the password in an argument"
refuses "Could not read the cluster state. Nothing was changed." "${MAIL[@]}" STUB_FAIL="get secret alert-mail"

# An uninstall ignores the settings. It stops at the read of the context, because the confirmation could wait for input.
refuses "Could not read the current context" ALERT_SMTP_HOST=mail STUB_FAIL="config current-context" -- --uninstall

echo "  ✓ kube-prometheus-stack alert email"

#!/usr/bin/env bash
# A recipe that is started directly without KUBECONFIG uses one kubeconfig for kubectl and helm.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
fixture="$(mktemp -d)"
trap 'rm -rf "${fixture:?}"' EXIT
cat > "${fixture}/kubectl" << 'STUB'
#!/usr/bin/env bash
echo "${0##*/} ${KUBECONFIG-<unset>}$(env | grep -E '^HELM_(KUBE|NAMESPACE)')" >> "${STUB_LOG}"
if [[ "${0##*/} $*" == kubectl*' -f -' ]]; then cat > /dev/null; fi
if [[ "${0##*/} $1" == 'helm list' ]]; then echo '[]'; fi
STUB
cp "${fixture}/kubectl" "${fixture}/helm"
chmod +x "${fixture}/kubectl" "${fixture}/helm"

unset "${!ALERT_SMTP_@}"
# The stub ends the port-forward at once, so the recipe prints an error and a warning and skips the dashboards.
env -u KUBECONFIG DRY_RUN=false STUB_LOG="${fixture}/calls" PATH="${fixture}:${PATH}" \
  HELM_KUBEAPISERVER=https://a.example:6443 HELM_KUBECONTEXT=a HELM_NAMESPACE=a \
  bash scripts/recipes/kube-prometheus-stack/install.sh > /dev/null
calls="$(sort -u "${fixture}/calls")"
if [[ "${calls}" != $'helm /etc/rancher/k3s/k3s.yaml\nkubectl /etc/rancher/k3s/k3s.yaml' ]]; then
  echo "Error: direct recipe used different kubeconfigs: ${calls}" >&2
  exit 1
fi
echo "  ✓ direct recipe uses one kubeconfig for kubectl and helm"

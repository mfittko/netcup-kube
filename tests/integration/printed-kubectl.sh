#!/usr/bin/env bash
# Every kubectl command that a recipe installer prints reaches the cluster of that run. An uninstall stops before the
# first cluster write when it cannot read the context. Stubs of kubectl and helm: nothing reaches a cluster.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
fixture="$(mktemp -d)"
trap 'rm -rf "${fixture:?}"' EXIT
fail() {
  echo "Error: $*" >&2
  exit 1
}

# The search also finds ${kubectl} without a space before the next word, for example ${kubectl}get.
# The excluded messages report the port-forward that import-dashboards.sh runs itself.
plain="$(grep -nE '^[[:space:]]*([^#[:space:]].*)?kubectl([[:space:]]+[^>[:space:]]|\}[^[:space:]"])' \
  scripts/recipes/*/install.sh scripts/recipes/kube-prometheus-stack/import-dashboards.sh |
  grep -vE 'die "kubectl port-forward (ended|reported)' || true)"
[[ -z "${plain}" ]] || fail "wrong printed commands (use recipe_kubectl_command and a space after it):"$'\n'"${plain}"

export CALLS="${fixture}/calls" KUBECONFIG="${fixture}/kubeconfig" PATH="${fixture}:${PATH}"
export NETCUP_KUBE_BIN="${fixture}/netcup-kube" DRY_RUN=false CONFIRM=true
unset NAMESPACE NETCUP_KUBE_CONFIG_SOURCE
: > "${KUBECONFIG}"
cat > "${fixture}/kubectl" << 'STUB'
#!/usr/bin/env bash
printf '%s %s\n' "${0##*/}" "$*" >> "${CALLS}"
[[ "$*" == "config current-context" ]] || exit 0
# Like kubectl, an unset context is an error.
[[ -n "${STUB_CONTEXT}" ]] && echo "${STUB_CONTEXT}"
STUB
chmod +x "${fixture}/kubectl"
cp "${fixture}/kubectl" "${fixture}/helm"
cp "${fixture}/kubectl" "${fixture}/netcup-kube"

# Without a controlling terminal, a run cannot wait for input. macOS has no setsid.
if command -v setsid > /dev/null; then
  NOTTY=(setsid -w)
else
  NOTTY=(perl -MPOSIX -e 'POSIX::setsid() >= 0 or die "setsid: $!\n"; exec @ARGV or die "exec: $!\n"' --)
fi
# install <recipe> [<option>...]: ${out}, ${rc} and ${CALLS} hold this run.
install() {
  local script="scripts/recipes/$1/install.sh"
  shift
  : > "${CALLS}"
  rc=0
  out="$("${NOTTY[@]}" bash "${script}" "$@" < /dev/null 2>&1)" || rc=$?
}
uninstall() { install "$@" --uninstall; }

# shellcheck disable=SC2016
printers="$(grep -lF '${kubectl}' scripts/recipes/*/install.sh)" || fail "found no recipe that prints a kubectl command"
export STUB_CONTEXT=""
for script in ${printers}; do
  recipe="$(basename "$(dirname "${script}")")"
  args=()
  if [[ "${recipe}" == gha-runners ]]; then args=(--repo o/app); fi
  uninstall "${recipe}" ${args[@]+"${args[@]}"}
  [[ "${rc}" == 1 && "${out}" == *"Could not read the current context of ${KUBECONFIG}. Nothing was changed."* ]] ||
    fail "${recipe}: the uninstall does not stop without a context (exit ${rc}): ${out}"
  [[ "$(cat "${CALLS}")" == "kubectl config current-context" ]] ||
    fail "${recipe}: calls other than the read of the context: $(cat "${CALLS}")"
done

# An invalid option refuses before the read of the context.
install gway --db-driver foo
[[ "${rc}" == 1 && "${out}" == *"Invalid --db-driver/LLM_PROXY_DB_DRIVER value: 'foo'"* && ! -s "${CALLS}" ]] ||
  fail "gway: --db-driver is not refused first (exit ${rc}): ${out}"

STUB_CONTEXT="my context"
kubectl="kubectl --kubeconfig ${KUBECONFIG} --context my\\ context"
uninstall watch --namespace watch-2
[[ "${rc}" == 0 && "${out}" == *"Delete the namespace too, if nothing else uses it:"$'\n'"  ${kubectl} delete namespace watch-2"* ]] ||
  fail "watch: wrong command that deletes the namespace: ${out}"
echo "  ✓ printed kubectl commands name the cluster of the run"

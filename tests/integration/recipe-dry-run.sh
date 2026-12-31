#!/usr/bin/env bash
# A recipe that does not declare a preview refuses a dry run before the first call of kubectl or helm.
# Stubs of kubectl and helm: nothing reaches a cluster.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
fixture="$(mktemp -d)"
trap 'rm -rf "${fixture:?}"' EXIT
fail() {
  echo "Error: $*" >&2
  exit 1
}

mkdir "${fixture}/bin"
export CALLS="${fixture}/calls" KUBECONFIG="${fixture}/kubeconfig" PATH="${fixture}/bin:${PATH}"
# The inherited declaration must have no effect.
export DRY_RUN=true CONFIRM=true RECIPE_HAS_DRY_RUN=true
: > "${KUBECONFIG}"
cat > "${fixture}/bin/kubectl" << 'STUB'
#!/usr/bin/env bash
echo "${0##*/} $*" >> "${CALLS}"
exit 1
STUB
chmod +x "${fixture}/bin/kubectl"
cp "${fixture}/bin/kubectl" "${fixture}/bin/helm"

# recipe <install.sh> [<option>...]: ${out}, ${rc} and ${CALLS} hold this run.
recipe() {
  : > "${CALLS}"
  rc=0
  out="$(bash "$@" < /dev/null 2>&1)" || rc=$?
}
refuses() {
  local name
  name="$(basename "$(dirname "$1")")"
  recipe "$@"
  [[ "${rc}" != 0 && "${out}" == *"The recipe ${name} has no preview"*"Nothing was changed."*"--help"*"without --dry-run"* && ! -s "${CALLS}" ]] ||
    fail "$*: no refusal before the first call (exit ${rc}): ${out} calls: $(cat "${CALLS}")"
}

scripts="$(grep -L '^RECIPE_HAS_DRY_RUN=true source ' scripts/recipes/*/install.sh || true)"
[[ -n "${scripts}" ]] || fail "found no recipe without a preview"
for script in ${scripts}; do
  refuses "${script}"
  refuses "${script}" --uninstall
  for option in --help -h; do
    recipe "${script}" "${option}"
    [[ "${rc}" == 0 && "${out}" == *"Usage:"* && ! -s "${CALLS}" ]] || fail "${script} ${option}: no help (exit ${rc}): ${out}"
  done
  # Here --help is the namespace, so the recipe would run.
  refuses "${script}" --namespace --help
done

# A new recipe that forgets the declaration.
new="${fixture}/scripts/recipes/new/install.sh"
mkdir -p "${new%/*}"
cp -R scripts/lib "${fixture}/scripts/lib"
cp scripts/recipes/lib.sh scripts/recipes/recipes.conf "${fixture}/scripts/recipes/"
cat > "${new}" << 'RECIPE'
#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="$(cd "${SCRIPT_DIR}/../.." && pwd)"
source "${SCRIPTS_DIR}/lib/common.sh"
source "${SCRIPTS_DIR}/recipes/lib.sh"
k apply -f manifests.yaml
RECIPE
refuses "${new}"
refuses "${new}" --uninstall
# Without a dry run, the same recipe reaches the cluster.
DRY_RUN=false recipe "${new}"
[[ "$(cat "${CALLS}")" == "kubectl apply -f manifests.yaml" ]] || fail "a run without a dry run is refused (exit ${rc}): ${out}"
echo "  ✓ recipes without a preview refuse a dry run"

#!/usr/bin/env bash
set -euo pipefail
trap 'echo "Smoke assertion failed at line ${LINENO}" >&2' ERR

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
fixture="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "${fixture:?}"' EXIT
export STUB_LOG="${fixture}/calls"
export KUBECONFIG="${fixture}/kubeconfig"
cat > "${KUBECONFIG}" << 'JSON'
{"current-context":"smoke","contexts":[{"name":"smoke","context":{"cluster":"smoke","user":"smoke"}}],
"clusters":[{"name":"smoke","cluster":{"server":"https://cluster.example.com:6443"}}],"users":[{"name":"smoke"}]}
JSON
export PATH="${fixture}:${PATH}"
export DRY_RUN=true
export LLM_PROXY_USE_PLATFORM_REDIS=false
export LLM_PROXY_ENABLE_METRICS=false
export LLM_PROXY_MANAGEMENT_TOKEN=smoke-secret-sentinel
export LLM_PROXY_ENCRYPTION_KEY=smoke-key-sentinel
export NETCUP_KUBE_BIN="${PWD}/bin/netcup-kube"
echo 'KUBECONFIG=kubeconfig' > "${fixture}/target.env"
cat > "${fixture}/kubectl" << 'STUB'
#!/usr/bin/env bash
# The target resolver of `install` reads the selected file once.
[[ "$1 $2" != 'config view' ]] || exec cat "${@: -1}"
# In the path list of `install`, the last file is the selected kubeconfig.
printf '%s %s\n' "${KUBECONFIG##*:}" "$*" >> "${STUB_LOG}"
case "$*" in
  'config current-context') echo smoke ;;
  'get secret smoke-app --namespace smoke-ns --ignore-not-found=true -o json')
    # Return the static fake kubectl protocol response for this fixture.
    kubectl_response='{"apiVersion":"v1","kind":"Secret","metadata":{"name":"smoke-app","namespace":"smoke-ns","resourceVersion":"1"},"data":{"MANAGEMENT_TOKEN":"dA==","ENCRYPTION_KEY":"aw=="}}'
    printf '%s\n' "${kubectl_response}"
    ;;
  'get deployment '*) echo deployment.apps/smoke ;;
  'get statefulset '*) echo statefulset.apps/smoke ;;
  'create namespace '*) echo 'kind: Namespace' ;;
  'apply -f -' | 'create -f -' | 'replace -f -')
    payload="$(cat)"
    if [[ "${payload}" == *'"kind":"Secret"'* ]]; then
      if [[ "${EXPECT_STORED_KEY:-false}" == true ]] && [[ "${payload}" != *'"ENCRYPTION_KEY":"aw=="'* ]]; then
        echo 'Stored field changed' >&2
        exit 1
      fi
      printf 'application-secret-write\n' >> "${STUB_LOG}"
    fi
    ;;
  *) exit 1 ;;
esac
STUB
cat > "${fixture}/helm" << 'STUB'
#!/usr/bin/env bash
printf 'helm %s\n' "$*" >> "${STUB_LOG}"
# No release exists yet, so the recipe does not skip an install step.
[[ "$1" != status ]]
STUB
chmod +x "${fixture}/kubectl" "${fixture}/helm"

for entry in g-way llm-proxy direct; do
  for form in true false 1 t T TRUE True ""; do
    : > "${STUB_LOG}"
    if [[ "${entry}" != direct ]]; then
      DRY_RUN="${form}" bin/netcup-kube install "${entry}" --env-file "${fixture}/target.env" \
        --namespace smoke-ns --secret-name smoke-app --db-driver sqlite --create-secret > "${fixture}/output" 2>&1
    else
      DRY_RUN="${form}" bash scripts/recipes/llm-proxy/install.sh \
        --namespace=smoke-ns --secret-name=smoke-app --db-driver=sqlite --create-secret=true > "${fixture}/output" 2>&1
    fi
    grep -q "^${fixture}/kubeconfig get secret smoke-app --namespace smoke-ns --ignore-not-found=true -o json$" "${STUB_LOG}"
    if [[ "${form}" == true ]]; then
      grep -q 'would reconcile application Secret' "${fixture}/output"
      if grep -Eq 'application-secret-write|apply|replace|helm' "${STUB_LOG}"; then
        echo 'Dry-run performed a write' >&2
        exit 1
      fi
    else
      grep -q 'Application Secret reconciled' "${fixture}/output"
      [[ "$(grep -c '^application-secret-write$' "${STUB_LOG}")" == 1 ]]
      grep -q '^helm upgrade --install llm-proxy ' "${STUB_LOG}"
    fi
    if grep -Eq 'smoke-(secret|key)-sentinel' "${STUB_LOG}" "${fixture}/output"; then
      echo 'Entry point leaked credentials' >&2
      exit 1
    fi
  done
done

# A dry run with the dedicated MySQL (the default driver), the dedicated Redis and the restart.
: > "${STUB_LOG}"
DRY_RUN=true bash scripts/recipes/llm-proxy/install.sh \
  --namespace smoke-ns --secret-name smoke-app --create-secret --enable-redis --restart > "${fixture}/output" 2>&1
for step in 'helm upgrade --install llm-proxy-mysql' 'helm upgrade --install llm-proxy-redis-events' \
  'helm upgrade --install llm-proxy-redis-cache' 'helm upgrade --install llm-proxy' \
  'k rollout restart -n smoke-ns deployment.apps/smoke' 'k rollout restart -n smoke-ns statefulset.apps/smoke'; do
  grep -qF "[DRY_RUN] ${step} " "${fixture}/output"
done
# Only reads and the local list of Helm repositories are allowed.
if grep -Ev "^${fixture}/kubeconfig (get |config current-context$|create namespace smoke-ns --dry-run=client )|^helm (status|repo (list|add|update)) ?" "${STUB_LOG}"; then
  echo 'Dry-run with MySQL, Redis and restart made a writing call' >&2
  exit 1
fi

# Exercise file decoding through the real CLI before recipe environment forwarding.
for quote in "'" '"'; do
  printf 'KUBECONFIG=kubeconfig\nDRY_RUN=%strue%s\n' "${quote}" "${quote}" > "${fixture}/quoted.env"
  : > "${STUB_LOG}"
  DRY_RUN=false bin/netcup-kube install llm-proxy --env-file "${fixture}/quoted.env" \
    --namespace smoke-ns --secret-name smoke-app --db-driver sqlite --create-secret > "${fixture}/output" 2>&1
  grep -q 'would reconcile application Secret' "${fixture}/output"
  if grep -Eq 'application-secret-write|apply|replace|helm' "${STUB_LOG}"; then
    echo 'Quoted file dry-run performed a write' >&2
    exit 1
  fi

  cat > "${fixture}/quoted.env" << EOF
KUBECONFIG=kubeconfig
DRY_RUN=${quote}false${quote}
LLM_PROXY_ENCRYPTION_KEY=${quote}${quote}
EOF
  : > "${STUB_LOG}"
  EXPECT_STORED_KEY=true DRY_RUN=true bin/netcup-kube install llm-proxy --env-file "${fixture}/quoted.env" \
    --namespace smoke-ns --secret-name smoke-app --db-driver sqlite --create-secret > "${fixture}/output" 2>&1
  grep -q 'Application Secret reconciled' "${fixture}/output"
  [[ "$(grep -c '^application-secret-write$' "${STUB_LOG}")" == 1 ]]
done

# A missing kubeconfig stops the recipe with the copy command and without any tool call.
cat > "${fixture}/scp" << 'STUB'
#!/usr/bin/env bash
printf 'scp\n' >> "${STUB_LOG}"
STUB
chmod +x "${fixture}/scp"
hash -r
: > "${STUB_LOG}"
if DRY_RUN=false KUBECONFIG="${fixture}/missing.yaml" bash scripts/recipes/llm-proxy/install.sh \
  --namespace smoke-ns --secret-name smoke-app --db-driver sqlite --create-secret > "${fixture}/output" 2>&1; then
  echo 'Missing kubeconfig was accepted' >&2
  exit 1
fi
grep -q "Kubeconfig ${fixture}/missing.yaml not found. Copy it from the server (scp " "${fixture}/output"
[[ ! -s "${STUB_LOG}" && ! -e "${fixture}/missing.yaml" ]]

for form in true 1 t T TRUE True false; do
  : > "${STUB_LOG}"
  DRY_RUN=false LLM_PROXY_MANAGEMENT_TOKEN="" LLM_PROXY_ENCRYPTION_KEY="" LLM_PROXY_CREATE_SECRET="${form}" \
    bash scripts/recipes/llm-proxy/install.sh \
    --namespace smoke-ns --secret-name smoke-app --db-driver sqlite > "${fixture}/output" 2>&1
  if [[ "${form}" == true ]]; then
    [[ "$(grep -c '^application-secret-write$' "${STUB_LOG}")" == 1 ]]
    grep -q 'restartedAt=' "${STUB_LOG}"
  else
    if ! grep -q 'Application Secret validated' "${fixture}/output"; then
      echo "Nonliteral create mode was not validation-only: ${form}" >&2
      exit 1
    fi
    if grep -Eq 'application-secret-write|restartedAt=' "${STUB_LOG}"; then
      echo "Unauthorized create mode or rollout: ${form}" >&2
      exit 1
    fi
  fi
done

mkdir "${fixture}/helper-directory"
ln -s "${fixture}/helper-directory" "${fixture}/helper-link"
for helper in missing helper-directory helper-link; do
  : > "${STUB_LOG}"
  NETCUP_KUBE_BIN="${fixture}/${helper}" bash scripts/recipes/llm-proxy/install.sh --help > /dev/null
  if DRY_RUN=false NETCUP_KUBE_BIN="${fixture}/${helper}" bash scripts/recipes/llm-proxy/install.sh > "${fixture}/output" 2>&1; then
    echo "Unavailable helper was accepted: ${helper}" >&2
    exit 1
  fi
  grep -q 'Build bin/netcup-kube' "${fixture}/output"
  [[ ! -s "${STUB_LOG}" ]]
done
if CONFIRM=false bash scripts/recipes/llm-proxy/install.sh --uninstall > "${fixture}/output" 2>&1; then
  echo 'Uninstall bypassed confirmation' >&2
  exit 1
fi
grep -q 'CONFIRM=true' "${fixture}/output"
: > "${STUB_LOG}"
DRY_RUN=true CONFIRM=true bash scripts/recipes/llm-proxy/install.sh --uninstall > "${fixture}/output" 2>&1
grep -q '^\[DRY_RUN\] helm uninstall llm-proxy ' "${fixture}/output"
if [[ "$(cat "${STUB_LOG}")" != "${fixture}/kubeconfig config current-context" ]]; then
  echo 'Dry-run uninstall made another call than the read of the context' >&2
  exit 1
fi
echo 'llm-proxy Secret entry-point smoke passed'

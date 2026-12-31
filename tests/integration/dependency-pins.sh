#!/usr/bin/env bash
# Each version in recipes.conf names its source or the reason why Renovate skips it, and each action of another
# repository is pinned to a commit. Both functions print the wrong lines.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

unsourced() {
  awk '!/^[[:space:]]*(#|$)/ && !/^(NAMESPACE|DEFAULT_STORAGE)_/ &&
    prev !~ /^# (renovate: datasource=[^ ]+ depName=[^ ]+( registryUrl=[^ ]+)?( extractVersion=[^ ]+)?$|not covered: [^ ]+)/ { print FNR ": " $0 }
    { prev = $0 }' "$1"
}
unpinned() {
  grep -nE '^[[:space:]-]*uses:' "$@" |
    grep -vE 'uses: (\./|[^@ ]+@[0-9a-f]{40} # v[0-9]+\.[0-9]+\.[0-9]+$)' || true
}
check() { # <expected output> <actual output> <message>
  [[ "$2" == "$1" ]] || {
    printf 'Error: %s\n%s\n' "$3" "$2" >&2
    exit 1
  }
}

# The checks find a wrong line.
check '3: B=1' "$(unsourced <(printf '# not covered: own project\nA=1\nB=1\nNAMESPACE_C=c\n'))" "the source check is broken"
check '2: A=1' "$(unsourced <(printf '# Upgrade: README.md\nA=1\n'))" "the source check accepts another comment"
check '2: A=1' "$(unsourced <(printf '# renovate: datasource=docker depName=a/b versioning=semver\nA=1\n'))" \
  "the source check accepts an extra field"
check '1:  - uses: a/b@v4' "$(unpinned <(printf '  - uses: a/b@v4\n    uses: ./c.yml\n'))" "the pin check is broken"

if [[ ! -s scripts/recipes/recipes.conf ]] || ! compgen -G '.github/workflows/*.y*ml' > /dev/null; then
  echo "Error: scripts/recipes/recipes.conf is missing or empty, or .github/workflows has no workflow" >&2
  exit 1
fi
check '' "$(unsourced scripts/recipes/recipes.conf)" \
  "recipes.conf: put '# renovate: ...' or '# not covered: <reason>' directly above (docs/dependency-updates.md):"
check '' "$(unpinned .github/workflows/*.y*ml)" "pin these actions to a commit with '# vX.Y.Z' behind it:"
echo "  ✓ sources of the pinned versions and commits of the actions"

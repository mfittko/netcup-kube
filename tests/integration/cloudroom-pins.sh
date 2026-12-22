#!/usr/bin/env bash
# Offline checks of scripts/update-cloudroom-pins.sh with stubs for gh, git, curl and docker.
# Nothing reaches the network or a repository. tests/integration/smoke.sh runs it in CI.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TMP="$(mktemp -d)"
trap 'command rm -f -r "${TMP}"' EXIT

export DATA="${TMP}/data" REPO="${TMP}/repo" CALLS="${TMP}/calls"
SCRIPT="${REPO}/scripts/update-cloudroom-pins.sh"
DOCKERFILE="${REPO}/Dockerfile.cloudroom"
mkdir -p "${TMP}/bin" "${REPO}/scripts"
command cp -f "${ROOT}/scripts/update-cloudroom-pins.sh" "${SCRIPT}"

# Every call goes to ${CALLS}. STUB_FAIL makes the calls fail that contain this text.
stub() {
  {
    cat << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
call="${0##*/} $*"
echo "${call}" >> "${CALLS}"
if [[ -n "${STUB_FAIL:-}" && "${call}" == *"${STUB_FAIL}"* ]]; then
  echo "stub: failed" >&2
  exit 1
fi
EOF
    cat
  } > "${TMP}/bin/$1"
  chmod +x "${TMP}/bin/$1"
}
stub gh << 'EOF'
raw="api -H Accept: application/vnd.github.raw repos"
case "$*" in
  "api --paginate repos/davidondrej/cloudroom/releases?per_page=100") cat "${DATA}/core.json" ;;
  "api --paginate repos/cli/cli/releases?per_page=100") cat "${DATA}/gh.json" ;;
  "${raw}/davidondrej/cloudroom/contents/core/install/update.py?ref=core-v"*) cat "${DATA}/update.py-${call##*core-v}" ;;
  "${raw}/mfittko/dev-loops/contents/package.json?ref=main") cat "${DATA}/package.json" ;;
  "pr list --head chore/update-cloudroom --base main --state open --json number,isCrossRepository") cat "${DATA}/prs" ;;
  "pr create --draft --base main --head chore/update-cloudroom --title "*" --body-file -")
    [[ -e "${DATA}/branch" ]]
    cat > "${DATA}/body"
    echo '[{"number": 8, "isCrossRepository": true}, {"number": 7, "isCrossRepository": false}]' > "${DATA}/prs"
    ;;
  "pr edit 7 --title "*" --body-file -") cat > "${DATA}/body" ;;
  *) echo "stub: unexpected call: gh $*" >&2 && exit 1 ;;
esac
EOF
# The remote branch is the file ${DATA}/branch. Only a forced push of a new commit replaces it.
stub git << 'EOF'
case "$*" in
  "show HEAD:Dockerfile.cloudroom") cat "${DATA}/head" ;;
  "switch -C chore/update-cloudroom") ;;
  *" commit "*" -- Dockerfile.cloudroom") command cp -f "${REPO}/Dockerfile.cloudroom" "${DATA}/commit" ;;
  "push --force origin HEAD:refs/heads/chore/update-cloudroom") command mv -f "${DATA}/commit" "${DATA}/branch" ;;
  *) echo "stub: unexpected call: git $*" >&2 && exit 1 ;;
esac
EOF
stub curl << 'EOF'
cat "${DATA}/files/${call##*/download/}"
EOF
stub docker << 'EOF'
[[ "$*" == "buildx imagetools inspect --format {{json .}} node:24-trixie-slim" ]]
cat "${DATA}/node.json"
EOF
export PATH="${TMP}/bin:${PATH}"

fails=0
OUT=""
fail() {
  echo "FAIL: $*"
  echo "${OUT}" | tail -n 3
  fails=$((fails + 1))
}
# expect <0|1> <expected output substring> <command>
expect() {
  local rc=0
  : > "${CALLS}"
  OUT="$("${SCRIPT}" "$3" 2>&1)" || rc=$?
  [[ "${rc}" == "$1" && "${OUT}" == *"$2"* ]] || fail "$3 (rc=${rc}, want $1 '$2')"
}
sha() { sha256sum | cut -d ' ' -f 1; }
repeat() { printf "$1%.0s" {1..64}; }

# dockerfile <core> <amd64 sha> <arm64 sha> <gh> <amd64 sha> <arm64 sha> <claude> <bun> <node> <digest>:
# the real Dockerfile with these pins, so that the test also finds a changed format.
dockerfile() {
  sed -E "s/^(ARG CORE_VERSION=).*/\1$1/; s/^(ARG GH_VERSION=).*/\1$4/
    s/(amd64\) .*core_sha256=)[0-9a-f]+( gh_sha256=)[0-9a-f]+/\1$2\2$5/
    s/(arm64\) .*core_sha256=)[0-9a-f]+( gh_sha256=)[0-9a-f]+/\1$3\2$6/
    s/^(ARG CLAUDE_CODE_VERSION=).*/\1$7/; s/^(ARG BUN_VERSION=).*/\1$8/
    s/^# Node.js .*/# Node.js $9/; s/^(ARG NODE_IMAGE=node:24-trixie-slim@sha256:).*/\1${10}/" "${ROOT}/Dockerfile.cloudroom"
}
# release <tag> <age in days> <prerelease> <file>...: one release. The content of each file is its own path.
release() {
  local tag="$1" age="$2" prerelease="$3" file
  shift 3
  mkdir -p "${DATA}/files/${tag}"
  for file in "$@"; do
    echo "${tag}/${file}" > "${DATA}/files/${tag}/${file}"
    jq -n --arg name "${file}" --arg digest "sha256:$(sha < "${DATA}/files/${tag}/${file}")" '{$name, $digest}'
  done | jq -s --arg tag "${tag}" --argjson age "${age}" --argjson prerelease "${prerelease}" \
    '{tag_name: $tag, draft: false, $prerelease, published_at: (now - $age * 86400 | todate), assets: .}'
}
core_release() { release "core-v$1" "$2" false "cloudroom-core-$1-linux-"{x86_64,aarch64}.tar.gz; }
gh_release() { release "v$1" "$2" "$3" "gh_$1_linux_"{amd64,arm64}.tar.gz; }
file_sha() { sha < "${DATA}/files/$1"; }
# change <file> <jq filter>: changes recorded data.
change() {
  jq "$2" "${DATA}/$1" > "${DATA}/changed"
  command mv -f "${DATA}/changed" "${DATA}/$1"
}

old=(0.1.99 "$(repeat 1)" "$(repeat 2)" 2.100.0 "$(repeat 3)" "$(repeat 4)" 2.1.200 1.4.1 24.1.0 "$(repeat 5)")
# reset: the old pins, and upstream data with a new version of each program.
reset() {
  command rm -f -r "${DATA}"
  mkdir -p "${DATA}"
  dockerfile "${old[@]}" | tee "${DATA}/head" > "${DOCKERFILE}"
  # The release list has the order of the publish dates. 0.1.100 is higher than 0.1.99, and 2.99.1 is a late backport.
  {
    core_release 0.1.101 6
    release gui-v999 8 false
    core_release 0.1.100 8
    core_release 0.1.99 9
  } | jq -s . > "${DATA}/core.json"
  {
    gh_release 2.103.0 6 false
    gh_release 2.102.0 8 true
    gh_release 2.99.1 8 false
    gh_release 2.101.0 9 false
    gh_release 2.100.0 30 false
  } | jq -s . > "${DATA}/gh.json"
  printf "import os\nCLAUDE_CODE = '2.1.200'  # tested\n" > "${DATA}/update.py-0.1.99"
  printf "import os\nCLAUDE_CODE = '2.1.201'  # tested\nrun(CLAUDE_CODE)\n" > "${DATA}/update.py-0.1.100"
  echo '{"packageManager": "bun@1.3.9"}' > "${DATA}/package.json"
  jq -n --arg digest "sha256:$(repeat 6)" \
    '{manifest: {$digest}, image: {"linux/amd64": {config: {Env: ["PATH=/bin", "NODE_VERSION=24.2.0"]}}}}' > "${DATA}/node.json"
  echo '[]' > "${DATA}/prs"
}
expect_dockerfile() {
  local difference
  difference="$(diff <(dockerfile "$@") "${DOCKERFILE}")" || fail "unexpected Dockerfile: ${difference}"
}

# Selection: skips releases that are too young, the gh prerelease and the backport. bun follows dev-loops downwards.
reset
core_file=core-v0.1.100/cloudroom-core-0.1.100-linux
gh_file=v2.101.0/gh_2.101.0_linux
new=(0.1.100 "$(file_sha "${core_file}-x86_64.tar.gz")" "$(file_sha "${core_file}-aarch64.tar.gz")")
new+=(2.101.0 "$(file_sha "${gh_file}_amd64.tar.gz")" "$(file_sha "${gh_file}_arm64.tar.gz")")
new+=(2.1.201 1.3.9 24.2.0 "$(repeat 6)")
expect 0 "" update
expect_dockerfile "${new[@]}"

# No eligible higher version: the pins stay, and Claude Code comes from the pinned Core. A lower one is ignored.
reset
current=(0.1.101 "$(repeat 1)" "$(repeat 2)" 2.103.0 "$(repeat 3)" "$(repeat 4)" 2.1.200 1.3.9 24.2.0 "$(repeat 6)")
dockerfile "${current[@]}" | tee "${DATA}/head" > "${DOCKERFILE}"
echo "CLAUDE_CODE = '2.1.199'" > "${DATA}/update.py-0.1.101"
expect 0 "" update
expect_dockerfile "${current[@]}"
if grep -q '^curl' "${CALLS}"; then fail "a download without a new version"; fi
expect 0 "No new version" propose
[[ "$(cat "${CALLS}")" == "git show HEAD:Dockerfile.cloudroom" ]] || fail "a branch or pull request command without a new version"
echo '[]' | tee "${DATA}/core.json" > "${DATA}/gh.json"
expect 0 "" update
expect_dockerfile "${current[@]}"

# refuse <cause> <recovery>: the update fails and keeps the Dockerfile. Then the upstream data is reset.
refuse() {
  expect 1 "$1" update
  [[ "${OUT}" == *"Dockerfile.cloudroom is unchanged. $2"* ]] || fail "no recovery '$2' for: $1"
  cmp -s "${DATA}/head" "${DOCKERFILE}" || fail "changed the Dockerfile after: $1"
  reset
}
reset
for file in "${core_file}-"{x86_64,aarch64}.tar.gz "${gh_file}_"{amd64,arm64}.tar.gz; do
  name="${file#*/}"
  data=gh.json
  if [[ "${file}" == core-* ]]; then data=core.json; fi
  echo changed > "${DATA}/files/${file}"
  refuse "The SHA-256 of ${name} differs" "Do not use this release"
  command rm -f "${DATA}/files/${file}"
  refuse "The download of ${name} failed" "Run the update again"
  change "${data}" "del(.[].assets[] | select(.name == \"${name}\"))"
  refuse "has no file ${name}" "Run the update again"
  change "${data}" "(.[].assets[] | select(.name == \"${name}\") | .digest) = null"
  refuse "digest of ${name} has the unexpected value null" "Check the source"
done
change core.json '.[2].tag_name = "core-v0.1.100;id"'
refuse "Core version has the unexpected value" "Check the source"
change gh.json '.[3].tag_name = "v2.101.0/x"'
refuse "gh version has the unexpected value" "Check the source"
for value in "CLAUDE_CODE = '2.1.201 && id'" "CLAUDE_CODE = load()"; do
  echo "${value}" > "${DATA}/update.py-0.1.100"
  refuse "Claude Code version has the unexpected value" "Check the source"
done
for value in 'npm@1.3.9' 'bun@1.3' 'bun@1.3.9\nRUN id' '1.3.9'; do
  echo "{\"packageManager\": \"${value}\"}" > "${DATA}/package.json"
  refuse "packageManager value of dev-loops has the unexpected value" "Check the source"
done
# Data that jq cannot read.
echo '{"packageManager": ' > "${DATA}/package.json"
refuse "Cannot parse package.json of mfittko/dev-loops" "Run the update again"
change core.json '.[2].assets = 1'
refuse "Cannot parse the files of release core-v0.1.100" "Run the update again"
echo '{"manifest": ' > "${DATA}/node.json"
refuse "Cannot parse the digest of node:24-trixie-slim" "Run the update again"
change node.json '.image["linux/amd64"].config.Env = [1]'
refuse "Cannot parse the Node.js version of node:24-trixie-slim" "Run the update again"
# The release filter already rejects bad tags, so only a failure of jq itself reaches the version selection.
jq="$(command -v jq)"
stub jq <<< "exec '${jq}' \"\$@\""
STUB_FAIL="ltrimstr(\$prefix)" refuse "Cannot select the version of Core" "Run the update again"
command rm -f "${TMP}/bin/jq"
change node.json '.manifest.digest = "sha256:6"'
refuse "digest of node:24-trixie-slim has the unexpected value" "Check the source"
change node.json '.image["linux/amd64"].config.Env = ["NODE_VERSION=24\nRUN id"]'
refuse "Node.js version has the unexpected value" "Check the source"
change node.json 'del(.image)'
refuse "Node.js version has the unexpected value" "Check the source"
for call in repos/davidondrej/cloudroom/releases repos/cli/cli/releases update.py package.json imagetools; do
  STUB_FAIL="${call}" refuse "Cannot read" "Run the update again"
done
# A checksum with a changed name in the Dockerfile: the version must not rise without its checksum.
for name in core gh; do
  for arch in amd64 arm64; do
    sed -E "s/(${arch}\) .*${name}_)sha256=/\1checksum=/" "${DATA}/head" > "${DOCKERFILE}"
    command cp -f "${DOCKERFILE}" "${DATA}/head"
    refuse "Cannot replace ${name}_sha256 for ${arch}" "Adapt this script"
  done
done

# Pull request. A failed run leaves the branch without a pull request, and the next run creates it.
# A later run replaces the branch and updates the pull request. A pull request from a fork is never updated.
reset
expect 0 "" update
STUB_FAIL="pr create" expect 1 "stub: failed" propose
[[ -e "${DATA}/branch" ]] || fail "the failed run did not push the branch"
echo '[{"number": 8, "isCrossRepository": true}]' > "${DATA}/prs"
expect 0 "" propose
grep -q '^gh pr create --draft' "${CALLS}" || fail "the next run did not create the pull request"
if grep -q '^gh pr edit' "${CALLS}"; then fail "updated the pull request of a fork"; fi
body="$(cat "${DATA}/body")"
for text in "| Core | 0.1.99 | 0.1.100 | [Compare](https://github.com/davidondrej/cloudroom/compare/core-v0.1.99...core-v0.1.100) |" \
  "| \`gh\` | 2.100.0 | 2.101.0 | [Compare](https://github.com/cli/cli/compare/v2.100.0...v2.101.0) |" \
  "| Claude Code | 2.1.200 | 2.1.201 |" "| \`bun\` | 1.4.1 | 1.3.9 |" "| Node.js | 24.1.0 | 24.2.0 |" \
  "| Base image | \`node:24-trixie-slim@sha256:$(repeat 5)\` | \`node:24-trixie-slim@sha256:$(repeat 6)\` |" \
  "Approve workflows to run" "summary of the \`cloudroom-image\` job" \
  "Mark this pull request as ready for review" "The next run overwrites all commits on this branch"; do
  [[ "${body}" == *"${text}"* ]] || fail "the pull request lacks: ${text}"
done

echo '{"packageManager": "bun@1.4.2"}' > "${DATA}/package.json"
expect 0 "" update
expect 0 "" propose
cmp -s "${DOCKERFILE}" "${DATA}/branch" || fail "a later run did not replace the branch"
grep -q '^gh pr edit 7 ' "${CALLS}" || fail "a later run did not update the pull request"
if grep -q '^gh pr create' "${CALLS}"; then fail "a later run created a second pull request"; fi
[[ "$(cat "${DATA}/body")" == *"| \`bun\` | 1.4.1 | 1.4.2 |"* ]] || fail "the updated pull request has old versions"

expect 1 "Usage:" publish

if ((fails > 0)); then
  echo "${fails} check(s) failed"
  exit 1
fi
echo "cloudroom pins: all checks passed"

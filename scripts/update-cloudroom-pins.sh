#!/usr/bin/env bash
# Updates the pinned versions in Dockerfile.cloudroom. .github/workflows/update-cloudroom.yml runs both commands.
# All upstream data is untrusted: each value must match a pattern, and no downloaded file is extracted or run.
# Usage: scripts/update-cloudroom-pins.sh update|propose
#   update   changes the pins in Dockerfile.cloudroom.
#   propose  replaces the update branch, and creates or updates one draft pull request.
set -euo pipefail
export LC_ALL=C

cd "$(dirname "${BASH_SOURCE[0]}")/.."

dockerfile=Dockerfile.cloudroom
branch=chore/update-cloudroom
core_repo=davidondrej/cloudroom
gh_repo=cli/cli
version_pattern='^[0-9]+\.[0-9]+\.[0-9]+$'
digest_pattern='^sha256:[0-9a-f]{64}$'
retry="Run the update again later. If the error stays, change the pins manually."

# die <cause> <recovery>
die() {
  echo "Error: $1. ${dockerfile} is unchanged. $2" >&2
  exit 1
}

# require <label> <value> <pattern>; %q keeps an untrusted value on one line of the log.
require() {
  [[ "$2" =~ $3 ]] ||
    die "The $1 has the unexpected value $(printf '%q' "$2")" "Check the source. If its format changed, adapt this script."
}

# pin <name> <Dockerfile content>
pin() { sed -n "s/^ARG $1=//p" <<< "$2"; }
node_version() { sed -n 's/^# Node\.js //p' <<< "$1"; }

# "content" holds the new Dockerfile. "update" writes it only after all checks passed.
replace() { content="$(sed -E "$1" <<< "${content}")"; }

higher() { [[ "$1" != "$2" && "$(printf '%s\n' "$1" "$2" | sort -V | tail -n 1)" == "$1" ]]; }

# checksum <releases> <repo> <tag> <file>: the SHA-256 of the download, if it is equal to the one of the release API.
checksum() {
  local expected actual
  expected="$(jq -r --arg tag "$3" --arg file "$4" \
    '.[] | select(.tag_name == $tag).assets[] | select(.name == $file).digest' <<< "$1")" ||
    die "Cannot parse the files of release $3 of $2" "${retry}"
  [[ -n "${expected}" ]] || die "Release $3 of $2 has no file $4" "${retry}"
  require "digest of $4" "${expected}" "${digest_pattern}"
  actual="$(curl -fsSL --retry 3 "https://github.com/$2/releases/download/$3/$4" | sha256sum)" ||
    die "The download of $4 failed" "${retry}"
  [[ "sha256:${actual%% *}" == "${expected}" ]] ||
    die "The SHA-256 of $4 differs from the digest of the release" "Do not use this release before you know the cause."
  echo "${actual%% *}"
}

# update_release <label> <pin prefix> <repo> <tag prefix> <amd64 file> <arm64 file>; "@" in a file name is the version.
# Selects the highest stable version that is at least 7 days old.
update_release() {
  local label="$1" name="$2" repo="$3" prefix="$4" releases version arch file sha
  releases="$(gh api --paginate "repos/${repo}/releases?per_page=100" | jq -s --arg prefix "${prefix}" \
    'add | map(select((.draft or .prerelease | not) and (.tag_name | startswith($prefix))
      and (.published_at | fromdateiso8601) <= now - 7 * 86400))')" || die "Cannot read the releases of ${repo}" "${retry}"
  version="$(jq -r --arg prefix "${prefix}" '.[].tag_name | ltrimstr($prefix)' <<< "${releases}" | sort -V | tail -n 1)" ||
    die "Cannot select the version of ${label}" "${retry}"
  [[ -n "${version}" ]] || return 0
  require "${label} version" "${version}" "${version_pattern}"
  higher "${version}" "$(pin "${name}_VERSION" "${content}")" || return 0
  for arch in amd64 arm64; do
    file="$5"
    if [[ "${arch}" == arm64 ]]; then file="$6"; fi
    sha="$(checksum "${releases}" "${repo}" "${prefix}${version}" "${file//@/${version}}")"
    replace "s/(${arch}\\) .*${label,,}_sha256=)[0-9a-f]{64}/\\1${sha}/"
    [[ "${content}" == *"${label,,}_sha256=${sha}"* ]] ||
      die "Cannot replace ${label,,}_sha256 for ${arch}" "Adapt this script to the format of ${dockerfile}."
  done
  replace "s/^(ARG ${name}_VERSION=).*/\\1${version}/"
}

# raw_file <repo> <path> <ref>
raw_file() {
  gh api -H "Accept: application/vnd.github.raw" "repos/$1/contents/$2?ref=$3" || die "Cannot read $2 of $1" "${retry}"
}

update() {
  local core source version image inspect digest
  content="$(< "${dockerfile}")"

  update_release Core CORE "${core_repo}" core-v cloudroom-core-@-linux-{x86_64,aarch64}.tar.gz
  update_release gh GH "${gh_repo}" v gh_@_linux_{amd64,arm64}.tar.gz

  core="$(pin CORE_VERSION "${content}")"
  source="$(raw_file "${core_repo}" core/install/update.py "core-v${core}")"
  version="$(sed -nE "s/^CLAUDE_CODE = '([^']*)'.*/\1/p" <<< "${source}")"
  require "Claude Code version" "${version}" "${version_pattern}"
  if higher "${version}" "$(pin CLAUDE_CODE_VERSION "${content}")"; then
    replace "s/^(ARG CLAUDE_CODE_VERSION=).*/\\1${version}/"
  fi

  source="$(raw_file mfittko/dev-loops package.json main)"
  version="$(jq -r .packageManager <<< "${source}")" || die "Cannot parse package.json of mfittko/dev-loops" "${retry}"
  require "packageManager value of dev-loops" "${version}" "${version_pattern/^/^bun@}"
  replace "s/^(ARG BUN_VERSION=).*/\\1${version#bun@}/"

  image="$(pin NODE_IMAGE "${content}")"
  image="${image%@*}"
  inspect="$(docker buildx imagetools inspect --format '{{json .}}' "${image}")" || die "Cannot read ${image}" "${retry}"
  digest="$(jq -r .manifest.digest <<< "${inspect}")" || die "Cannot parse the digest of ${image}" "${retry}"
  require "digest of ${image}" "${digest}" "${digest_pattern}"
  version="$(jq -r '.image["linux/amd64"].config.Env[]? | select(startswith("NODE_VERSION=")) | ltrimstr("NODE_VERSION=")' <<< "${inspect}")" ||
    die "Cannot parse the Node.js version of ${image}" "${retry}"
  require "Node.js version" "${version}" "${version_pattern}"
  replace "s|^(ARG NODE_IMAGE=).*|\\1${image}@${digest}|; s/^(# Node\\.js ).*/\\1${version}/"

  printf '%s\n' "${content}" > "${dockerfile}"
}

# row <label> <old> <new> [<repo> <tag prefix>]
row() {
  local link=""
  if [[ $# == 5 ]]; then link="[Compare](https://github.com/$4/compare/$5$2...$5$3)"; fi
  echo "| $1 | $2 | $3 | ${link} |"
}

# pull_request_body <old Dockerfile> <new Dockerfile>
pull_request_body() {
  cat << EOF
This pull request updates the pinned versions in \`${dockerfile}\`.

| Component | Old | New | Upstream changes |
|---|---|---|---|
$(row Core "$(pin CORE_VERSION "$1")" "$(pin CORE_VERSION "$2")" "${core_repo}" core-v)
$(row "Claude Code" "$(pin CLAUDE_CODE_VERSION "$1")" "$(pin CLAUDE_CODE_VERSION "$2")")
$(row "\`gh\`" "$(pin GH_VERSION "$1")" "$(pin GH_VERSION "$2")" "${gh_repo}" v)
$(row "\`bun\`" "$(pin BUN_VERSION "$1")" "$(pin BUN_VERSION "$2")")
$(row Node.js "$(node_version "$1")" "$(node_version "$2")")
$(row "Base image" "\`$(pin NODE_IMAGE "$1")\`" "\`$(pin NODE_IMAGE "$2")\`")

1. Review the upstream changes. The checksums prove only that the files match the release page.
2. Select "Approve workflows to run". CI waits for this approval.
3. Read the number of high and critical findings in the summary of the \`cloudroom-image\` job. Findings do not fail the job.
4. Mark this pull request as ready for review, because GitHub does not merge a draft. Then merge it, and continue with the "Upgrade" section of \`scripts/recipes/cloudroom/README.md\`.

The next run overwrites all commits on this branch.
EOF
}

propose() {
  local old new body number title="chore(cloudroom): update the image pins"
  old="$(git show "HEAD:${dockerfile}")"
  new="$(< "${dockerfile}")"
  if [[ "${old}" == "${new}" ]]; then
    echo "No new version. No pull request is necessary."
    return
  fi
  body="$(pull_request_body "${old}" "${new}")"

  git switch -C "${branch}"
  git -c user.name="github-actions[bot]" -c user.email="41898282+github-actions[bot]@users.noreply.github.com" \
    commit -m "${title}" -- "${dockerfile}"
  git push --force origin "HEAD:refs/heads/${branch}"

  # "--head" also matches a branch of the same name in a fork.
  number="$(gh pr list --head "${branch}" --base main --state open --json number,isCrossRepository |
    jq -r 'map(select(.isCrossRepository | not))[0].number // empty')"
  if [[ -n "${number}" ]]; then
    gh pr edit "${number}" --title "${title}" --body-file - <<< "${body}"
  else
    gh pr create --draft --base main --head "${branch}" --title "${title}" --body-file - <<< "${body}"
  fi
}

case "${1:-}" in
  update | propose) "$1" ;;
  *)
    echo "Usage: $0 update|propose" >&2
    exit 1
    ;;
esac

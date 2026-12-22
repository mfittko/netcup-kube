#!/usr/bin/env bash
# Builds Dockerfile.cloudroom and runs it with the restricted settings that the cluster workload uses.
# Set DOCKER_DEFAULT_PLATFORM to test another platform than the one of the Docker host.
# Set KEEP_IMAGE to a tag that keeps the image after a passed test, for example for a scan.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."

name="cloudroom-image-test-$$"
image="${name}:local"

cleanup() {
  docker rm -f "${name}" > /dev/null 2>&1 || true
  docker volume rm "${name}-data" "${name}-run" > /dev/null 2>&1 || true
  docker rmi "${image}" > /dev/null 2>&1 || true
}
trap cleanup EXIT

die() {
  echo "Error: $*" >&2
  exit 1
}

pin() {
  local value
  value="$(sed -n "s/^ARG $1=//p" Dockerfile.cloudroom)"
  [[ -n "${value}" ]] || die "Dockerfile.cloudroom has no ARG $1"
  printf '%s' "${value}"
}

# expect_build_failure <expected message> <docker build option>...; reads the Dockerfile from stdin.
expect_build_failure() {
  local out expected="$1"
  shift
  if out="$(docker build --progress=plain "$@" -f - . 2>&1)"; then
    die "the build with '$*' passed, expected: ${expected}"
  fi
  [[ "${out}" == *"${expected}"* ]] || die "the build with '$*' failed without '${expected}': ${out}"
}

core_version="$(pin CORE_VERSION)"
gh_version="$(pin GH_VERSION)"
claude_version="$(pin CLAUDE_CODE_VERSION)"
bun_version="$(pin BUN_VERSION)"

echo "==== Refused builds ===="
for arch in amd64 arm64; do
  for download in core gh; do
    # Replaces the pinned SHA-256 of this download and architecture only.
    sed -E "s/^( *${arch}\) .*${download}_sha256=)[0-9a-f]{64}/\1$(printf '0%.0s' {1..64})/" Dockerfile.cloudroom |
      expect_build_failure "/tmp/${download}.tar.gz: FAILED" --platform "linux/${arch}" --target download
    echo "  ✓ ${arch}: a wrong SHA-256 of ${download} fails the build"
  done
done
expect_build_failure "Unsupported architecture: s390x" --platform linux/s390x --target download < Dockerfile.cloudroom
echo "  ✓ an unknown architecture fails the build"
expect_build_failure "Unsupported harness: unknown" --build-arg HARNESS=unknown < Dockerfile.cloudroom
echo "  ✓ an unknown harness fails the build"

echo "==== Image ===="
docker build -t "${image}" -f Dockerfile.cloudroom .
echo "  ✓ built $(docker image inspect -f '{{.Os}}/{{.Architecture}}' "${image}")"

# Core requires all of these paths on one filesystem, so they are subpaths of one volume.
mounts=()
for mount in code:/code home:/home/cloudroom-agent history:/var/lib/cloudroom/history \
  cache:/var/cache/cloudroom-agent tmp:/tmp; do
  mounts+=(--mount "type=volume,src=${name}-data,dst=${mount#*:},volume-subpath=${mount%%:*},volume-nocopy")
done

docker run --rm --user 0 --entrypoint sh \
  -v "${name}-data:/data" -v "${name}-run:/run/cloudroom" "${image}" -c '
    mkdir -p /data/code /data/home/.claude /data/history /data/cache /data/tmp
    chown -R 1000:1000 /data/* /run/cloudroom'

CLOUDROOM_TOKEN="$(openssl rand -hex 32)"
export CLOUDROOM_TOKEN

start_core() {
  docker run -d --name "${name}" --cap-drop ALL --security-opt no-new-privileges \
    "${mounts[@]}" -v "${name}-run:/run/cloudroom" \
    -e CLOUDROOM_TOKEN -e CLOUDROOM_LISTEN=127.0.0.1:9840 -e CLOUDROOM_LOCAL_HISTORY=1 \
    -e CLOUDROOM_STORE=self-hosted -e CLOUDROOM_HARNESS=claude-code "${image}" > /dev/null
}

# Waits until Core is ready, then checks the status with the token and without it.
# A new Core waits up to 60 seconds for the lock of the previous one.
check_ready() {
  local codes
  codes="$(
    docker exec -i "${name}" python3 - << 'PY'
import os
import time
import urllib.error
import urllib.request


def status(headers):
    request = urllib.request.Request("http://127.0.0.1:9840/v1/ready", headers=headers)
    try:
        return urllib.request.urlopen(request, timeout=5).status
    except urllib.error.HTTPError as error:
        return error.code
    except OSError:
        return 0


token = {"Authorization": "Bearer " + os.environ["CLOUDROOM_TOKEN"]}
deadline = time.monotonic() + 120
while (ready := status(token)) != 200 and time.monotonic() < deadline:
    time.sleep(1)
print(ready, status({}))
PY
  )" || codes="no answer"
  if [[ "${codes}" != "200 401" ]]; then
    docker logs "${name}" >&2 || true
    die "/v1/ready with and without the token: expected '200 401', got '${codes}'"
  fi
}

start_core
check_ready
echo "  ✓ /v1/ready returns 200 with the token and 401 without it"

account="$(docker exec "${name}" sh -c 'echo "$(id -un) $(id -u) $(id -g)"')"
[[ "${account}" == "cloudroom-agent 1000 1000" ]] || die "unexpected account: ${account}"
echo "  ✓ Core runs as ${account}"

actual="$(docker exec "${name}" /usr/local/bin/claude --version)"
[[ "${actual}" == "${claude_version} (Claude Code)" ]] || die "Claude Code: expected ${claude_version}, got ${actual}"
echo "  ✓ Claude Code ${claude_version} matches the pin"

# Agents call these commands by name, so the check resolves them through PATH.
for command in room-cli cloudroom; do
  actual="$(docker exec "${name}" "${command}" --version)" || die "${command} --version failed"
  [[ "${actual}" == "cloudroom ${core_version} ("*")" ]] || die "${command}: expected ${core_version}, got ${actual}"
done
echo "  ✓ room-cli and cloudroom are on PATH and report Core ${core_version}"

actual="$(docker exec "${name}" gh --version)" || die "gh --version failed"
[[ "${actual}" == "gh version ${gh_version} "* ]] || die "gh: expected ${gh_version}, got ${actual}"
actual="$(docker exec "${name}" bun --version)" || die "bun --version failed"
[[ "${actual}" == "${bun_version}" ]] || die "bun: expected ${bun_version}, got ${actual}"
echo "  ✓ gh ${gh_version} and bun ${bun_version} are on PATH and match the pins"

for command in lsof unzip zip; do
  docker exec "${name}" sh -c 'command -v "$1"' sh "${command}" > /dev/null || die "${command} is not on PATH"
done
echo "  ✓ lsof, unzip and zip are on PATH"

# Core prints this message only after it has started curl. The command fails, because no preview service runs here.
actual="$(docker exec "${name}" room-cli preview status 3000 2>&1)" || true
[[ "${actual}" == *"Preview service unavailable"* ]] || die "room-cli preview status: ${actual}"
echo "  ✓ Core can start curl for web previews"

docker rm -f "${name}" > /dev/null
start_core
check_ready
echo "  ✓ a replaced container becomes ready on the same volume"

if [[ -n "${KEEP_IMAGE:-}" ]]; then docker tag "${image}" "${KEEP_IMAGE}"; fi

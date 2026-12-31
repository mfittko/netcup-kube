#!/usr/bin/env bash
# Packs the newest finished K3s snapshot, the server token and the settings of K3s and Caddy into one encrypted archive.
# A CronJob runs it on the server node. Plain data exists only in the pipe, never on a disk.
# Usage: pack.sh <directory with the host paths> <certificate of the recipient> <backup directory>
set -euo pipefail
# shellcheck disable=SC1091
. "$(dirname "$0")/lib.sh"
host="$1"
certificate="$2"
target="$3"
snapshots="var/lib/rancher/k3s/server/db/snapshots"
token="var/lib/rancher/k3s/server/token"
# The server of the archives runs as another user.
umask 022

fail() {
  echo "FAILED: $*"
  exit 1
}

# A job that was started by hand can overlap a scheduled one. The second one waits.
exec 9> "${target}/.lock"
flock 9

# The name of a snapshot ends with its start time in seconds. An unfinished one has the suffix .part.
newest="$(
  for file in "${host}/${snapshots}"/*; do
    if [[ -f "${file}" && -s "${file}" && "${file##*/}" =~ ^[A-Za-z0-9._-]+-([0-9]{10})$ ]]; then
      echo "${BASH_REMATCH[1]} ${file##*/}"
    fi
  done | sort | tail -n 1
)"
[[ -n "${newest}" ]] || fail "no finished snapshot in /${snapshots}"
time="${newest%% *}"
snapshot="${newest#* }"
[[ -s "${host}/${token}" ]] || fail "the server token /${token} is missing or empty"
fingerprint="$(openssl x509 -in "${certificate}" -noout -fingerprint -sha256 | sed 's/.*=//; s/://g')"

name="$(utc_name "${time}")"
folder="${target}/${name}"
if [[ -f "${folder}/manifest.json" ]]; then
  echo "OK: ${name} exists already, there is no newer snapshot"
  exit 0
fi
# An interrupted job can leave a folder without a manifest.
rm -rf "${folder}"
trap 'rm -rf "${folder}"' EXIT
mkdir "${folder}"
# Without "-stream", openssl reports success although the end of the archive did not fit on the disk.
tar -C "${host}" -cf - "${snapshots}/${snapshot}" "${token}" etc/rancher/k3s etc/caddy |
  openssl cms -encrypt -binary -stream -aes-256-gcm -outform DER -out "${folder}/cluster.tar.cms" "${certificate}" ||
  fail "the archive is not complete"
checksum="$(sha256sum "${folder}/cluster.tar.cms")"
printf '{"key":{"fingerprint":"%s"},"snapshot":{"name":"%s","time":%s},"archive":{"name":"cluster.tar.cms","sha256":"%s"}}\n' \
  "${fingerprint}" "${snapshot}" "${time}" "${checksum%% *}" > "${folder}/manifest.tmp"
# The files must be on the disk before the final name of the manifest is.
sync "${folder}/cluster.tar.cms" "${folder}/manifest.tmp"
mv "${folder}/manifest.tmp" "${folder}/manifest.json"
trap - EXIT
echo "OK: ${name} holds the snapshot ${snapshot}"
prune "${target}" 2

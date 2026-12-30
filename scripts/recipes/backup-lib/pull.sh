#!/bin/sh
# Copies new backups from the source node, deletes old copies and fails when the newest copy is too old or in the future.
# A CronJob runs it on the backup node.
# Usage: pull.sh <rclone remote with colon> <copy directory> [<maximum age of the newest copy in hours, default 30>
#   [<number of copies to keep, default 14>]]
set -eu
# shellcheck disable=SC1091
. "$(dirname "$0")/lib.sh"
remote="$1"
copies="$2"
max_hours="${3:-30}"
keep="${4:-14}"
partial="${copies}/.partial"

# encrypted: reads a manifest. The network between the nodes is not encrypted, so a backup without a key must not pass.
encrypted() { tr -d ' \t\r\n' | grep -Eq '"key":\{[^{}]*"fingerprint":"[0-9a-fA-F]+"'; }

# later <name> <name>: the first one is later. An empty name is the earliest.
later() { [ "$1" != "$2" ] && [ "$(printf '%s\n' "$1" "$2" | sort | tail -n 1)" = "$1" ]; }

# copy <name>: the folder gets its final name last, so a copy with a final name and a manifest is complete.
# "set -e" has no effect in here, because the caller handles the failure.
copy() {
  ! later "$1" "${now_name}" || {
    echo "$1: refused, the name is in the future. Check the clocks of both nodes."
    return 1
  }
  [ ! -f "${copies}/$1/manifest.json" ] || return 0
  # "mv" would move the new copy into this folder.
  [ ! -e "${copies}/$1" ] || {
    echo "$1: the copy exists without a manifest. Delete it by hand."
    return 1
  }
  found="$(rclone lsf "${remote}$1" --include /manifest.json)" || return 1
  [ -n "${found}" ] || {
    echo "$1: skipped, not complete"
    return 0
  }
  manifest="$(rclone cat "${remote}$1/manifest.json")" || return 1
  printf '%s' "${manifest}" | encrypted || {
    echo "$1: refused, not encrypted"
    return 1
  }

  rm -rf "${partial}" || return 1
  size="$(rclone size --json "${remote}$1" | sed -n 's/.*"bytes":\([0-9]*\).*/\1/p')"
  free="$(df -Pk "${copies}" | awk 'NR == 2 { print $4 }')"
  [ -n "${size}" ] && [ -n "${free}" ] || return 1
  [ $((free * 1024 - size)) -ge 20000000000 ] || {
    echo "$1: refused, the copy would leave less than 20 GB free on this node"
    return 1
  }

  rclone copy "${remote}$1" "${partial}" || return 1
  rclone check --download "${remote}$1" "${partial}" || return 1
  # The source node can delete the backup during the copy. Both sides can then agree on a folder without a manifest.
  encrypted < "${partial}/manifest.json" || {
    echo "$1: the manifest is missing after the copy"
    return 1
  }
  # The files must be on the disk before the final name is.
  sync || return 1
  mv "${partial}" "${copies}/$1" || return 1
  echo "$1: copied"
}

# A job that was started by hand can overlap a scheduled one. The second one waits.
exec 9> "${copies}/.lock"
flock 9

failed=0
names="$(rclone lsf --dirs-only "${remote}")"
# After the listing, so that a backup that starts during it is not in the future.
now="$(date +%s)"
now_name="$(utc_name "${now}")"
# Newest first: it matters most when time or space runs out.
for backup in $(echo "${names}" | tr -d / | only_backups | sort -r); do
  copy "${backup}" || {
    echo "${backup}: FAILED"
    failed=1
  }
done

newest="$(backups "${copies}" | complete "${copies}" | tail -n 1)"
if later "${newest}" "${now_name}"; then
  # One of the clocks is wrong, so this run deletes nothing.
  echo "FAILED: the newest copy is in the future: ${newest}. Check the clocks of both nodes."
  failed=1
else
  prune "${copies}" "${keep}" || failed=1
fi
limit="$(utc_name "$((now - max_hours * 3600))")"
if later "${limit}" "${newest}"; then
  echo "FAILED: the newest copy is older than ${max_hours} hours: ${newest:-no copy}"
  failed=1
fi
[ "${failed}" -eq 0 ] || exit 1
echo "OK: the newest copy is ${newest}"

#!/bin/sh
# Shared by both nodes. Stalwart names a backup after its start time in UTC and writes manifest.json last.

# only_backups: keeps the lines with the exact name form, oldest first.
only_backups() { grep -Ex 'backup-[0-9]{8}T[0-9]{6}Z' | sort; }

# backups <directory>: the names of all backups, complete or not, oldest first.
backups() {
  for folder in "$1"/backup-*/; do basename "${folder}"; done | only_backups
}

# complete <directory>: reads names and prints those of complete backups.
complete() {
  while read -r name; do
    [ ! -f "$1/${name}/manifest.json" ] || echo "${name}"
  done
}

# utc_name <time in seconds>: the name of a backup that started at this time.
utc_name() { date -u -d "@$1" +backup-%Y%m%dT%H%M%SZ; }

# prune <directory> <count>: keeps the newest <count> complete backups and everything that is newer than the oldest of
# them, for example a running backup. With fewer complete backups, it deletes nothing. Names later than the current time
# are neither counted nor deleted, so a wrong clock never makes them take the place of a real backup.
prune() {
  { prune_now="$(date +%s)" && prune_now="$(utc_name "${prune_now}")"; } || {
    echo "Nothing is deleted, the current time cannot be read"
    return 1
  }
  # One listing for both steps: the oldest kept backup is always in the list, so the loop always stops at it.
  all="$(backups "$1" | awk -v now="${prune_now}" '$0 <= now')"
  kept="$(echo "${all}" | complete "$1" | tail -n "$2")"
  [ "$(echo "${kept}" | grep -c .)" -eq "$2" ] || return 0
  oldest="$(echo "${kept}" | head -n 1)"
  prune_failed=0
  for name in ${all}; do
    [ "${name}" != "${oldest}" ] || break
    echo "${name}: deleting, older than the newest $2 complete backups"
    # The manifest goes first, so an interrupted deletion never leaves a folder that looks complete.
    { rm -f "$1/${name}/manifest.json" && rm -rf "${1:?}/${name}"; } || prune_failed=1
  done
  return "${prune_failed}"
}

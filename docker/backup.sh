#!/usr/bin/env bash
#
# Backs up a site: its database, plugins, private files, and public files.
# Each run makes a new snapshot directory in <backup dir>, named for when it
# started, and prints its path:
#
#   <backup dir>/20261217-140501/db.sql
#   <backup dir>/20261217-140501/plugins/
#   <backup dir>/20261217-140501/private-files/
#   <backup dir>/20261217-140501/public-files/
#
# The files are huge, so a snapshot hard-links every file that hasn't changed
# since the snapshot before it (rsync's --link-dest). Each one only takes up
# the space of what changed, but it's still a complete copy: deleting older
# snapshots doesn't affect it. (The first one is a full copy, though, so make
# sure there's room.)
#
# A run builds its snapshot as <name>.partial, and only renames it when it's
# done. So a failed run's snapshot is never mistaken for a good one: it's never
# hard-linked against, or counted (or deleted) by --keep. It's left for you to
# look at, and delete.
#
# Run it from the checkout as the podman user. The database must be running,
# but the rest of the site doesn't have to be stopped: the dump is a
# consistent snapshot of the database. Files can change during the copy,
# though, so stop the site when the backup has to match exactly, e.g., before
# an upgrade (upgrade.sh handles that).
#
# Like the volumes' files, the snapshots' files belong to subuids. Delete an
# old snapshot with `podman unshare rm -rf <backup dir>/<snapshot>`.
set -euo pipefail

usage() {
  echo "Usage: $0 [--no-files] [--keep <count>] <backup dir>"
  echo
  echo "--no-files skips the private and public files, e.g., for a test"
  echo "upgrade, which doesn't need them."
  echo
  echo "--keep deletes all but the newest <count> snapshots (counting the new"
  echo "one) once the new one is done."
  exit 1
}

files=1
keep=
while [[ ${1:-} == --* ]]; do
  case $1 in
    --no-files)
      files=0
      shift
      ;;
    --keep)
      if [[ ! ${2:-} =~ ^[1-9][0-9]*$ ]]; then
        usage
      fi
      keep=$2
      shift 2
      ;;
    *) usage ;;
  esac
done
if [[ $# -ne 1 ]]; then
  usage
fi

source ./docker/common.sh

# Private: the database has password hashes and personal information
umask 077

# rsync needs an absolute --link-dest, or it's relative to the destination
root=$(realpath -m "$1")
mkdir -p "$root"
snap=$root/$(date +%Y%m%d-%H%M%S)
work=$snap.partial
mkdir "$work"

# Matches finished snapshots' names, and nothing else
snapshot_glob='[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]'

vols=(plugins)
if [[ $files == 1 ]]; then
  vols+=(private-files public-files)
fi

# Fail now if a volume doesn't exist, not after a long database dump
for vol in "${vols[@]}"; do
  volume "$vol" >/dev/null
done

if ! running_services | grep -qx db; then
  echo "The database must be running. Start it with \"podman compose up -d db\"." >&2
  exit 1
fi
wait_for_db

# mariadb-dump's last line says "Dump completed" when it finishes
echo "Dumping the database to $work/db.sql" >&2
db_sh 'mariadb-dump --single-transaction -u"$MYSQL_USER" -p"$MYSQL_PASSWORD" "$MYSQL_DATABASE"' \
  </dev/null >"$work/db.sql"
if [[ $(tail -n1 "$work/db.sql") != *"Dump completed"* ]]; then
  echo "The dump didn't finish: see $work/db.sql" >&2
  exit 1
fi

# Prints the newest copy of a volume in a finished snapshot, if there is one
previous() {
  local dir found=
  for dir in "$root"/$snapshot_glob/"$1"; do
    if [[ -d $dir ]]; then
      found=$dir
    fi
  done
  echo "$found"
}

for vol in "${vols[@]}"; do
  opts=()
  prev=$(previous "$vol")
  if [[ -n $prev ]]; then
    opts+=(--link-dest="$prev")
  fi

  # temp holds uploads in progress, which are no use in a restore
  if [[ $vol == private-files ]]; then
    opts+=(--exclude=/temp/)
  fi

  ./docker/volsync.sh "${opts[@]}" "vol:$(volume "$vol")" "$work/$vol"
done

# -T: if $snap somehow exists, fail rather than move the new one inside it
mv -T "$work" "$snap"
echo "Backed up to $snap" >&2

# Snapshots sort oldest first by name. This never deletes the new one, even if
# the clock went backwards and it sorts first.
if [[ -n $keep ]]; then
  snaps=()
  for dir in "$root"/$snapshot_glob; do
    if [[ -d $dir && $dir != "$snap" ]]; then
      snaps+=("$dir")
    fi
  done
  for ((i = 0; i < ${#snaps[@]} - (keep - 1); i++)); do
    echo "Deleting old snapshot ${snaps[i]}" >&2
    podman unshare rm -rf -- "${snaps[i]}"
  done
fi

echo "$snap"

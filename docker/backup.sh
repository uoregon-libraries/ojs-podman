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
  echo "Usage: $0 [--no-files] <backup dir>"
  echo
  echo "--no-files skips the private and public files, e.g., for a test"
  echo "upgrade, which doesn't need them."
  exit 1
}

files=1
if [[ ${1:-} == --no-files ]]; then
  files=0
  shift
fi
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
mkdir "$snap"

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

# A failed dump stays in db.sql.partial, so it can't be mistaken for a good
# one. mariadb-dump's last line says "Dump completed" when it finishes.
echo "Dumping the database to $snap/db.sql" >&2
db_sh 'mariadb-dump --single-transaction -u"$MYSQL_USER" -p"$MYSQL_PASSWORD" "$MYSQL_DATABASE"' \
  </dev/null >"$snap/db.sql.partial"
if [[ $(tail -n1 "$snap/db.sql.partial") != *"Dump completed"* ]]; then
  echo "The dump didn't finish: see $snap/db.sql.partial" >&2
  exit 1
fi
mv "$snap/db.sql.partial" "$snap/db.sql"

# Prints the newest copy of a volume in an earlier snapshot, if there is one.
# The pattern skips anything that isn't a snapshot.
previous() {
  local dir found=
  for dir in "$root"/[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]/"$1"; do
    if [[ $dir != "$snap"/* && -d $dir ]]; then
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

  ./docker/volsync.sh "${opts[@]}" "vol:$(volume "$vol")" "$snap/$vol"
done

echo "Backed up to $snap" >&2
echo "$snap"

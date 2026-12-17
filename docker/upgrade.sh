#!/usr/bin/env bash
#
# Upgrades a site to new OJS images, in two steps, with a review in between:
#
# - prepare: backs up the site (see backup.sh), and lists the plugins to put
#   back after the upgrade, in the backup's restore.txt
# - apply: resets the plugins and cache volumes to the new image's files, puts
#   back the plugins in restore.txt, and runs OJS's upgrade
#
# rollback undoes an upgrade (or a failed one) with prepare's backup.
#
# Run it from the checkout as the podman user, with the site stopped. It never
# starts or stops the site, since that differs between servers (systemd) and
# local dev. See "Upgrading a site" in README.md for the whole process.
set -euo pipefail

usage() {
  echo "Usage: $0 prepare [--no-files] <backup dir> <old image>"
  echo "       $0 apply <snapshot>"
  echo "       $0 rollback <snapshot>"
  echo
  echo "prepare: <old image> is the web image the site ran before the upgrade:"
  echo "  a release tag (e.g., v3.5.0.6-1.0.0) or a full image reference."
  echo "  The new image is the one .env's IMAGE_TAG chooses, so set that, and"
  echo "  pull (or build) the new images first. --no-files skips backing up"
  echo "  the private and public files: see backup.sh."
  echo
  echo "apply and rollback: <snapshot> is the backup prepare made, as it"
  echo "  printed at the end."
  exit 1
}

if [[ $# -lt 1 ]]; then
  usage
fi
cmd=$1
shift

source ./docker/common.sh

# The web image .env chooses
new_image() {
  echo "$web_image:$(setting IMAGE_TAG)"
}

# Empties the given volumes (e.g., plugins), and copies the image's copy of
# that directory (under /var/www/html) into each. This doesn't remove and
# recreate the volumes, which can leave the old files in place: see "Volume
# files" in README.md.
reset_volumes() {
  local image=$1 mounts=() dir
  shift
  for dir in "$@"; do
    mounts+=(-v "$(volume "$dir"):/vols/$dir")
  done

  echo "Resetting $* to $image's files" >&2
  podman run --rm --entrypoint sh "${mounts[@]}" "$image" -ec '
    for dir in "$@"; do
      find /vols/$dir -mindepth 1 -delete
      cp -a /var/www/html/$dir/. /vols/$dir/
    done' sh "$@"
}

# Starts the database (and only that) for the steps that need it
start_db() {
  podman compose up -d db >/dev/null
  wait_for_db
}

# Stops everything, and makes sure it stopped: rollback empties the database's
# volume next. `podman compose down` complains about every service that has no
# container, so its output only matters if something is still running.
stop_all() {
  local out
  out=$(podman compose down 2>&1) || true
  if [[ -n $(running_services) ]]; then
    echo "$out" >&2
    echo "These services are still running after \"podman compose down\":" >&2
    running_services | sed 's/^/  /' >&2
    exit 1
  fi
}

# Runs one of OJS's PHP tools in a new web container, as Apache's user (see
# the worker's CMD in the Dockerfile)
ojs_tool() {
  podman compose run --rm -T web \
    setpriv --reuid=www-data --regid=www-data --init-groups php "$@" </dev/null
}

# Fails unless the snapshot is one that prepare made
require_snapshot() {
  local file
  for file in db.sql plugins old-image new-image restore.txt; do
    if [[ ! -e $1/$file ]]; then
      echo "$1 has no $file. Is it a snapshot that prepare made?" >&2
      exit 1
    fi
  done
}

prepare() {
  local no_files=()
  if [[ ${1:-} == --no-files ]]; then
    no_files=(--no-files)
    shift
  fi
  if [[ $# -ne 2 ]]; then
    usage
  fi
  local root=$1 old=$2 new
  new=$(new_image)

  # A bare tag is a release of our web image
  if [[ $old != */* && $old != *:* ]]; then
    old=$web_image:$old
  fi
  if [[ $old == "$new" ]]; then
    echo "The old image is the same as .env's ($new). Set IMAGE_TAG to the" >&2
    echo "new release's tag first." >&2
    exit 1
  fi

  require_stopped

  if ! podman image exists "$new"; then
    echo "$new isn't here yet: pull it (or build it, locally) first" >&2
    exit 1
  fi
  # Rollback needs it, and might be run when the registry isn't reachable
  if ! podman image exists "$old"; then
    podman pull "$old"
  fi

  start_db

  # Jobs queued by the old code might not run on the new code
  local jobs
  jobs=$(db_sh 'mariadb -N -u"$MYSQL_USER" -p"$MYSQL_PASSWORD" "$MYSQL_DATABASE" -e "SELECT COUNT(*) FROM jobs"' </dev/null)
  if [[ $jobs != 0 ]]; then
    echo "There are still $jobs jobs in the queue. Start the site, wait for the" >&2
    echo "worker to finish them, then stop it again. To check on them:" >&2
    echo "  podman compose exec -u www-data web php lib/pkp/tools/jobs.php total" >&2
    exit 1
  fi

  local snap
  snap=$(./docker/backup.sh "${no_files[@]}" "$root")
  echo "$old" >"$snap/old-image"
  echo "$new" >"$snap/new-image"

  # The backup's files belong to subuids, so plugin-diff needs podman unshare
  echo
  echo "Finding the plugins to put back after the upgrade:"
  podman unshare ./docker/plugin-diff.sh --upgrade "$snap/plugins" "image:$old" "image:$new" \
    >"$snap/restore.txt"

  cat <<EOF
apply will put these plugins back:

$(sed 's/^/  /' "$snap/restore.txt" | grep . || echo "  (none)")

Check the list, and read any notes above it, before going on:

- The list assumes the plugins volume's core plugins came from $old. If
  they came from an older image, core plugins dropped since then are listed
  too: remove them from the list.
- For a bigger upgrade than a build upgrade, remove any plugins you'll
  reinstall from the gallery instead. See "Plugins" in README.md.

The list is in $snap/restore.txt. When it's right, upgrade:

  ./docker/upgrade.sh apply $snap

The database is still running. To stop instead: podman compose down
EOF
}

apply() {
  if [[ $# -ne 1 ]]; then
    usage
  fi
  local snap old new
  snap=$(realpath "$1")
  require_snapshot "$snap"
  old=$(<"$snap/old-image")
  new=$(<"$snap/new-image")
  if [[ $(new_image) != "$new" ]]; then
    echo "IMAGE_TAG has changed since prepare: .env chooses $(new_image), but" >&2
    echo "prepare was for $new. Change it back, or run prepare again." >&2
    exit 1
  fi

  require_stopped

  reset_volumes "$new" plugins cache
  echo "Putting back the plugins in $snap/restore.txt" >&2
  ./docker/volsync.sh --files-from="$snap/restore.txt" "$snap/plugins" "vol:$(volume plugins)"

  start_db

  # Stops if the database's version isn't older than the code's, e.g., if
  # IMAGE_TAG still chooses the old images
  echo "Checking versions:"
  if ! ojs_tool tools/upgrade.php check | tee "$snap/check.txt" ||
    ! grep -q "Database version is older than code version" "$snap/check.txt"; then
    echo "OJS's version check failed, or there's nothing to upgrade: see above." >&2
    echo "The database hasn't been upgraded. To put back the old plugins and" >&2
    echo "cache:" >&2
    echo "  ./docker/upgrade.sh rollback $snap" >&2
    exit 1
  fi

  echo "Upgrading, which can take a while. The output is saved to $snap/upgrade.log."
  if ! ojs_tool tools/upgrade.php upgrade 2>&1 | tee "$snap/upgrade.log"; then
    echo >&2
    echo "The upgrade failed: see $snap/upgrade.log. To undo it:" >&2
    echo "  ./docker/upgrade.sh rollback $snap" >&2
    exit 1
  fi

  stop_all

  cat <<EOF

Upgraded. Start the site and test it: see "Upgrading a site" in README.md.
Keep $snap until you're sure the upgrade worked. To undo it:

  ./docker/upgrade.sh rollback $snap
EOF
}

rollback() {
  if [[ $# -ne 1 ]]; then
    usage
  fi
  local snap old
  snap=$(realpath "$1")
  require_snapshot "$snap"
  old=$(<"$snap/old-image")

  require_stopped

  local db_vol plugins_vol
  db_vol=$(volume db)
  plugins_vol=$(volume plugins)

  echo "This replaces $project's database with $snap/db.sql, its plugins with"
  echo "the backup's, and its cache with $old's."
  read -rp "Roll back? [y/N] " answer
  if [[ ${answer,,} != y* ]]; then
    exit 1
  fi

  # MariaDB only loads a dump into an empty database: loading it over the
  # upgraded one leaves behind tables the upgrade added, which can trip up the
  # next upgrade
  stop_all
  echo "Emptying the database" >&2
  podman run --rm --entrypoint find -v "$db_vol:/vol" "$old" /vol -mindepth 1 -delete
  start_db
  echo "Loading $snap/db.sql, which can take a while" >&2
  db_sh 'mariadb -u"$MYSQL_USER" -p"$MYSQL_PASSWORD" "$MYSQL_DATABASE"' <"$snap/db.sql"
  stop_all

  reset_volumes "$old" cache
  ./docker/volsync.sh --delete "$snap/plugins" "vol:$plugins_vol"

  cat <<EOF

Rolled back the database, plugins, and cache. Before starting the site, put
the checkout back on the release it ran before, and IMAGE_TAG back to its
images ($old).
EOF
}

case $cmd in
  prepare) prepare "$@" ;;
  apply) apply "$@" ;;
  rollback) rollback "$@" ;;
  *) usage ;;
esac

# Shared by the scripts that work on a site's data (backup.sh, upgrade.sh,
# mirror-from-prod.sh), which source it from the checkout's root (they refuse
# to run anywhere else). It finds the checkout's compose project, and starts,
# stops, and runs things in its containers.

if [[ ! -f compose.yml || ! -f .env ]]; then
  echo "Run this from the checkout: the directory with compose.yml and .env" >&2
  exit 1
fi

# Keeps `podman compose` from announcing podman-compose before every command
export PODMAN_COMPOSE_WARNING_LOGS=false

# Our web image, without a tag. ojs.compose.yml has the same name.
web_image=ghcr.io/uoregon-libraries/ojs-web

# Prints a setting the way compose reads it: the shell's value wins over
# .env's. Only for plain values like the project name, since this doesn't fill
# in other vars the way compose does.
setting() {
  local val
  val=$(sed -n "s/^$1=//p" .env | tail -n1)
  val=${val%\"}
  val=${val#\"}
  echo "${!1:-$val}"
}

# Every volume's name starts with the project's, so guessing it wrong would
# mean backing up (or resetting!) some other project's volumes
project=$(setting COMPOSE_PROJECT_NAME)
if [[ -z $project ]]; then
  echo "COMPOSE_PROJECT_NAME must be set in .env" >&2
  exit 1
fi

# Prints the volume name for one of the project's volumes (e.g., "plugins"),
# or fails if it doesn't exist
volume() {
  local vol=${project}_$1
  if ! podman volume exists "$vol"; then
    echo "There's no volume named $vol. Is COMPOSE_PROJECT_NAME right?" >&2
    return 1
  fi
  echo "$vol"
}

# Prints the project's services that have a running container, one per line
running_services() {
  podman ps --filter "label=com.docker.compose.project=$project" \
    --format '{{index .Labels "com.docker.compose.service"}}' | sort -u
}

# Fails unless the site is stopped. The database can be running: it doesn't
# change unless the site's services change it.
require_stopped() {
  local running
  running=$(running_services | grep -vx db || true)
  if [[ -n $running ]]; then
    echo "These services are running, but the site must be stopped first:" >&2
    echo "$running" | sed 's/^/  /' >&2
    echo "Stop it with \"podman compose down\" (or systemctl, on prod)." >&2
    exit 1
  fi
}

# Runs a shell command in the db container, where the MYSQL_* vars are set.
# Pass the command in single quotes so those vars are filled in there.
db_sh() {
  podman compose exec -T db sh -c "$1"
}

# Waits until the database accepts connections. A new database volume gets
# set up by a temporary server that only listens on a socket, so this
# connects over TCP to be sure that's done.
wait_for_db() {
  local i
  for ((i = 0; i < 90; i++)); do
    if db_sh 'mariadb --protocol=tcp -h127.0.0.1 -u"$MYSQL_USER" -p"$MYSQL_PASSWORD" "$MYSQL_DATABASE" -e "SELECT 1"' \
      </dev/null >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  echo "The database wasn't ready after 3 minutes. Check its log (db.log)." >&2
  return 1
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

# Stops everything, and makes sure it stopped, e.g., before emptying the
# database's volume. `podman compose down` complains about every service that
# has no container, so its output only matters if something is still running.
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

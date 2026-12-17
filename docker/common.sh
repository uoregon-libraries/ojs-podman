# Shared by backup.sh and upgrade.sh, which source it from the checkout's root
# (they refuse to run anywhere else). It finds the checkout's compose project,
# and runs things in its database.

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
    echo "Stop it with systemctl (servers) or \"podman compose down\" (local)." >&2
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

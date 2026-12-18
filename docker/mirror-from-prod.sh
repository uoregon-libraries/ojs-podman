#!/usr/bin/env bash
#
# Replaces this checkout's site data with a copy of prod's, for staging: the
# database, plugins, private files, and public files. Prod has to be a compose
# project on the same host, run by the same podman user (e.g., journals-prod),
# with its database running. This checkout's site has to be stopped.
#
# - The database comes straight from prod's, as one consistent dump, minus the
#   sessions' rows: a prod session mustn't log anybody in here (see "Sessions
#   and cookies" in README.md). It drops prod's queued jobs too, since prod
#   runs them, and upgrade.sh needs an empty queue.
# - The files are copied after the database, so they include every file it
#   refers to. They skip temp files and usage stats archives.
# - The cache is reset to this checkout's web image, since it holds copies of
#   the old database's settings.
#
# Prod's data has real people's email addresses, so this refuses to run unless
# .env's OJS_SMTP_SERVER is smtpdebug. Prod never uses smtpdebug, so that also
# keeps this from running in prod's checkout.
set -euo pipefail

usage() {
  echo "Usage: $0 <prod's compose project>"
  echo
  echo "Example, from staging's checkout: $0 journals-prod"
  exit 1
}

if [[ $# -ne 1 || $1 == -* ]]; then
  usage
fi
src=$1

source ./docker/common.sh

die() {
  printf '%s\n' "$@" >&2
  exit 1
}

if [[ $src == "$project" ]]; then
  die "$src is this checkout's own project. Run this from staging's checkout."
fi

smtp=$(setting OJS_SMTP_SERVER)
if [[ $smtp != smtpdebug ]]; then
  die "OJS_SMTP_SERVER is \"$smtp\" in .env, not \"smtpdebug\". With prod's data," \
    "$project would email prod's users. Is this staging's checkout?"
fi

require_stopped

image=$web_image:$(setting IMAGE_TAG)
if ! podman image exists "$image"; then
  die "$image isn't here yet: pull it first"
fi

src_db=$(podman ps --filter "label=com.docker.compose.project=$src" \
  --filter "label=com.docker.compose.service=db" --format '{{.Names}}')
if [[ -z $src_db ]]; then
  die "$src's database isn't running. Is $src prod's compose project?"
fi
if [[ $src_db == *$'\n'* ]]; then
  die "$src has more than one database container running:" "$src_db"
fi

for vol in db cache plugins private-files public-files; do
  volume "$vol" >/dev/null
done
for vol in plugins private-files public-files; do
  if ! podman volume exists "${src}_$vol"; then
    die "There's no volume named ${src}_$vol. Is $src prod's compose project?"
  fi
done

cat <<EOF
This replaces $project's database, plugins, private files, and public
files with copies of $src's, and resets its cache to the web image's files
($image).
EOF
read -rp "Mirror $src into $project? [y/N] " answer
if [[ ${answer,,} != y* ]]; then
  exit 1
fi

stop_all
echo "Emptying $project's database" >&2
podman run --rm --entrypoint find -v "$(volume db):/vol" "$image" /vol -mindepth 1 -delete
start_db

echo "Copying $src's database, which can take a while" >&2
if ! podman exec "$src_db" sh -c 'mariadb-dump --single-transaction \
    -u"$MYSQL_USER" -p"$MYSQL_PASSWORD" \
    --ignore-table-data="$MYSQL_DATABASE.sessions" "$MYSQL_DATABASE"' |
  db_sh 'mariadb -u"$MYSQL_USER" -p"$MYSQL_PASSWORD" "$MYSQL_DATABASE"'; then
  die "Copying the database failed: see above. $project's database is" \
    "incomplete, so run this again before starting the site."
fi

queued=$(db_sh 'mariadb -N -u"$MYSQL_USER" -p"$MYSQL_PASSWORD" "$MYSQL_DATABASE" \
  -e "SELECT COUNT(*) FROM jobs; DELETE FROM jobs"' </dev/null)
if [[ $queued != 0 ]]; then
  echo "Dropped $queued queued jobs that came with the database (prod runs them)" >&2
fi
stop_all

reset_volumes "$image" cache

sync_vol() {
  local vol=$1
  shift
  ./docker/volsync.sh --delete --info=progress2 "$@" "vol:${src}_$vol" "vol:$(volume "$vol")"
}
sync_vol private-files --exclude=temp/ --exclude=usageStats/archive/
sync_vol public-files
sync_vol plugins

cat <<EOF

Mirrored $src into $project. Start the site with "podman compose up -d", or
upgrade it: see "Staging" under "Upgrading" in README.md.
EOF

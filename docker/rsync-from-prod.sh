#!/usr/bin/env bash
#
# Copies prod's file volumes into <destination>, one folder per volume. The
# copies belong to you, not prod's users: rsync runs as you and doesn't copy
# owners or groups, so there's no sudo and no chown afterward.
set -eu

source ./docker/mirror-vars.sh
dest="${1:-}"

if [ -z "$dest" ]; then
  echo "Usage: $0 <destination>"
  exit 1
fi

if [ ! -d "$dest" ]; then
  echo "Error: '$dest' isn't a directory. Create it first if that's really where"
  echo "your mirror should go."
  exit 1
fi >&2

for syncdir in public-files private-files plugins; do
  SECONDS=0
  rsync -az --no-owner --no-group --delete --stats --exclude="temp/" --progress \
    --rsh="ssh $dev@$pod_host sudo -u $podman_user /usr/local/bin/podman-rsync.sh $pod_subdir" \
    ":/mnt/$syncdir/" "$dest/$syncdir/"
  echo "Synced $syncdir in ${SECONDS}s"
done

echo
echo "Sync complete. If '$dest' is your compose mount point, execute 'fixperms.sh'"
echo "in a running web container or the app won't run correctly."

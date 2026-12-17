# OJS Podman

(Technically podman or docker compose work)

This project builds a docker image for OJS, downloading a stable version of
their production-ready app, and providing configuration for running in
production or locally.

## Architecture / Overview

The docker image definition (`Dockerfile`) is set up to give us as much
consistency as possible across environments. No local code is copied into the
image other than "wrapper" stuff like Apache overrides, entrypoint script, etc.
GitHub builds the images, and servers pull them (see [Images](#images)).

OJS's config is built into the image too: on startup, the entrypoint renders
our base config into OJS's code directory, filling in values from the
environment (see [Config](#config)).

Requests pass through a few services before reaching OJS:

- **proxy** (Caddy) is the reverse-proxy in front of the whole stack
- **tps** ([Turnstile Proxy Server][tps]) blocks some form submissions until
  people pass a Cloudflare Turnstile challenge
- **web** is Apache + PHP running OJS
  - Never expose this directly: bots can then skip TPS entirely

[tps]: <https://github.com/uoregon-libraries/turnstile-proxy-server>

Two more services run the same image as web, for OJS's background work:

- **worker** runs queued jobs
- **scheduler** runs OJS's scheduled tasks every minute, so the host doesn't
  need a cron job for them (and shouldn't have one, or tasks run twice)

Note: rootless podman hides who connects to a published port, so Caddy trusts
every request's X-Forwarded-For header. Make sure only your front proxy can
reach that port, or clients can claim any IP address. If Caddy *can* see the
front proxy's address (e.g., under rootful podman), list it in `.env`'s
`EXTRA_TRUSTED_PROXIES`.

## Setup

### `.env`

You must have a `.env` file: copy `.env.example` and edit it. It holds the
settings that change per environment (URLs, passwords, TPS keys, etc.), which
compose fills into the compose files.

- Don't put environment vars in compose overrides. Overrides are for
  structural stuff like published ports and volumes.
- After changing `.env`, run `up -d`, not `restart`: env changes only apply
  when compose recreates a container.
- Vars exported in your shell override `.env`, so don't export any of them.

### Compose

We've set up our compose files to reflect the complexity of needing to combine
services with overrides on a per-service basis, relying heavily on the compose
spec's "include" directive. This approach makes it easier to set up systems
that rely on the same base services, but have small tweaks per environment.

**Major caveat, though**: it turns out some versions (maybe all) of
podman-compose do *not* support the "include" directive! If using podman,
you'll want to either set up the compose files manually, or use `docker compose
config --no-interpolate --no-normalize --no-path-resolution -f ...` to have a
flat compose setup generated for you.

To use compose, you must set up a compose.yml *and* any overrides you want for
a given environment. We provide a [compose.yml example][2], which is just a
very simple setup for combining the OJS, DB, and proxy service definitions.
There's also an [example compose override][3] for structural changes per
environment (ports, dependencies, volumes) if you want to have a base
`compose.yml` that defines a core setup you reuse across environments.

We strongly recommend familiarizing yourself not only with the [compose
spec][1], but also with the details of [using multiple compose files][4].
Understanding `include` and `extend`, how overrides work, what merging does,
etc. can be critical to making your project work well across environments.

[1]: <https://docs.docker.com/reference/compose-file/>
[2]: <compose-example.yml>
[3]: <compose.override-example.yml>
[4]: <https://docs.docker.com/compose/how-tos/multiple-compose-files/>

### Config

The OJS base config is modified to have fake-env-var substitution
(`docker/config/config.base.inc.php`), which is "rendered" on container startup
so that all configuration can be done in a more cloud-friendly way. Not all
settings are env vars, we're altering the file as needed. One big downside is
that upgrades require carefully reviewing the difference between configuration
files.

General overview:

- Settings that change per environment (URLs, allowed hosts, database, secrets,
  mail server, OAI repository ID, session cookie name) are filled in from
  `.env` (see [Placeholders](#placeholders)). Most of the URL-related ones are
  built from `PUBLIC_SCHEME`, `PUBLIC_HOST`, and `PUBLIC_PORT_SUFFIX`.
- Settings the stack requires are already set: `files_dir` is
  `/var/local/ojs-files`, `restful_urls` and `trust_x_forwarded_for` are On,
  mail goes out over SMTP, and `job_runner` and `task_runner` are Off, since
  the "worker" and "scheduler" services do that work
- Settings that are the same in every environment are hard-coded for UO, e.g.,
  `time_zone` and `enable_beacon`

#### Placeholders

OJS doesn't read environment variables, so the entrypoint fakes it: when the
container starts, any `${VAR}` in the config file is replaced with the value
of the `VAR` environment variable. For example, from the base config:

```ini
installed = ${OJS_INSTALLED}
base_url = "${PUBLIC_URL}"
allowed_hosts = '${OJS_ALLOWED_HOSTS}'
password = "${MYSQL_PASSWORD}"
smtp_port = ${OJS_SMTP_PORT}
```

Notes (mostly just for devs):

- The vars come from `.env`, but only the ones `ojs.compose.yml` passes to
  the container: the `MYSQL_` vars, and some `PUBLIC_` and `OJS_` ones. To add
  one, add it there, to `.env.example`, and to the base config.
- The exception is `HTTPS`, which the entrypoint sets to "on" or "off" from
  `PUBLIC_SCHEME`. It also passes that to OJS, along with the public port,
  since OJS can't tell either one from behind our proxies.
- Put text in quotes. Leave on/off settings and numbers unquoted: OJS reads a
  quoted "Off" as text, which counts as *on*.
- If the config uses a var that's blank or unset, the container won't start,
  and its log says what's missing.

OJS reads a rendered copy of the config, which is read-only and only made at
startup. So **after editing the base config, rebuild and run `up -d`** (for
servers, GitHub does the rebuild: see [Images](#images)), and after editing
`.env`, run `up -d`.

#### New site

1. In `.env`, leave `OJS_INSTALLED` at "Off", and generate the secrets (see
   `.env.example`).
2. Start the stack and visit the site to get OJS's web installer.
3. Fill in the installer's form:
   - The "directory for uploads" must be `/var/local/ojs-files`
   - The database settings must match the `MYSQL_` vars in `.env`. For dev
     that's "db" for the host, and "ojs" for the username, password, and
     database name.
   - The time zone must match the base config's `time_zone` (for us,
     America/Los_Angeles). See below for why.
4. When the install is done, OJS says it couldn't write the config, and shows
   what it would have written. That's expected: OJS's copy of the config is
   read-only, and the base config already gets those settings from `.env`.
   (Ignore the app key it shows, too: OJS uses `OJS_APP_KEY`.)
5. Set `OJS_INSTALLED=On` in `.env`, and run `up -d`.

Since the installer can't write the config, its OAI repository ID field
doesn't do anything: OJS uses `OJS_OAI_REPOSITORY_ID`.

The time zone field doesn't reach the config either, but the installer still
uses it for every date it writes. OJS stores dates in local time, so if the
installer's time zone differs from the base config's, those dates are off by
the difference. The worst case is the admin's role: if the installer's time
zone is ahead of the config's (e.g., the installer's default, UTC, is 7-8
hours ahead of Pacific time), the role starts in the future, and the admin
has no "Administration" link until it does. To fix that after the fact, shift
the role's start back by the difference, e.g., for UTC vs. Pacific standard
time:

```bash
podman compose exec db sh -c 'mariadb -u"$MYSQL_USER" -p"$MYSQL_PASSWORD" "$MYSQL_DATABASE" -e "UPDATE user_user_groups SET date_start = date_start - INTERVAL 8 HOUR"'
```

#### Existing site

For a site whose database is already set up (e.g., a migration from another
server):

- Set `OJS_INSTALLED=On`
- Copy the old config's `app_key`, `salt`, and `api_key_secret` into `.env`. If
  it doesn't have an app key (older OJS versions don't), generate one (see
  `.env.example`).
- Set `OJS_OAI_REPOSITORY_ID` to the old config's `repository_id`, which must
  never change on a live site
- Convert anything else the old site customized into `.env` variables if it
  differs between sites. Diff the old config against the base config to find
  those settings. If there are settings that aren't being rendered in our base
  configuration, you will need to make a code change.

### Container logs

Each service writes its stdout/stderr to its own file in `CONTAINER_LOG_DIR`
(`web.log`, `proxy.log`, etc.), so logs survive restarts and `down`.
Production needs logrotate set up to avoid filling the disk. See
[docs/container-logs.md](docs/container-logs.md).

### TPS

POSTs to OJS's "user" and "login" pages (registration, login, password resets,
and subscription purchases) have to get past a Cloudflare Turnstile challenge
(via [TPS][tps]). Nothing else is challenged for now: OJS has a lot of AJAX
requests, which would silently fail, which can sometimes cause hard-to-debug
problems. See `docker/config/Caddyfile` for details.

TPS requires some `.env` vars to run:

- `TURNSTILE_SITE_KEY` and `TURNSTILE_SECRET_KEY`: these come from a Turnstile
  widget in Cloudflare's dashboard. For dev, Cloudflare's test keys work fine.
- `JWT_SIGNING_KEY`: signs the TPS cookie, must be long and random in
  production. A bot that figures it out can skip TPS.

### Running under systemd

On servers, the stack runs as a rootless podman *user* unit belonging to the
podman user. That user needs lingering (`sudo loginctl enable-linger <user>`)
so the unit starts at boot without anybody logging in.

`systemd/ojs@.service` is a template unit, which keeps host paths out of the
repo: the instance name is the checkout's path, escaped, and the unit uses that
as its working directory. `/path/to/ojs/prod` becomes
`ojs@path-to-ojs-prod.service`, so prod and dev can run side by side from one
unit file.

Install it as the podman user, from the checkout:

```bash
mkdir -p ~/.config/systemd/user
cp systemd/ojs@.service ~/.config/systemd/user/
systemctl --user daemon-reload
systemctl --user enable --now "ojs@$(systemd-escape --path "$PWD").service"

# Day to day (tab completion fills in the instance name)
systemctl --user status ojs@path-to-ojs-prod
journalctl --user -u ojs@path-to-ojs-prod
```

Notes:

- Copy the unit; don't `systemctl link` it. Linked units outside systemd's own
  directories can run afoul of SELinux, and `disable` deletes the link. After
  changing the unit in the repo, copy it again and `daemon-reload`.
- `systemctl --user` needs the user's session bus. `ssh` in as the user, don't
  `sudo` to switch users. It gets messy.
- The unit runs `podman compose up` with no service names, so it starts
  everything `compose.yml` includes. Choose services there, not in the unit.
- The unit never builds images: it pulls any that are missing (see
  [Images](#images)).
- Stopping the unit runs `podman compose down`, which removes the containers
  (not volumes). Container logs survive since they're in `CONTAINER_LOG_DIR`.

### Volume files

Don't count on a volume's files being in podman's volume directory
(`~/.local/share/containers/storage/volumes`), or wherever `podman volume
inspect` says its `Mountpoint` is. A volume with `driver_opts` (a bind to a
`device` directory, as in `compose.override-example.yml`) keeps its files in
the device directory. Its mountpoint only shows them inside `podman unshare`,
and only while a container is using the volume. Anywhere else it's an empty
directory: reading it finds nothing, and files written there never reach a
container.

So when a task needs a volume's files:

- Copy them with `docker/volsync.sh`, which runs rsync (inside `podman
  unshare`) on the directory that really holds a volume's files. Name a volume
  as `vol:<name>`:
  ```bash
  ./docker/volsync.sh vol:ojs-prod_plugins /path/to/backup/plugins
  ```
- To start a volume over, empty it from a container that mounts it (e.g., the
  dev db volume in [Mirror prod to staging](#mirror-prod-to-staging-dev)).
  Don't remove and recreate it: `podman volume rm` doesn't delete a device
  directory's files, so the "new" volume still has them, and podman won't copy
  an image's files into a volume that isn't empty.

## Backups

`docker/backup.sh` backs up a site's database, plugins, private files, and
public files. Run it as the podman user, from the checkout, while the database
is running. The rest of the site can keep running: the database dump is a
consistent snapshot, though files can change while they're copied.

```bash
./docker/backup.sh /path/to/backups
```

Each run makes a new snapshot directory named for when it started (e.g.,
`/path/to/backups/20261217-140501`), with `db.sql` and a directory per volume.
The files are huge, so a snapshot hard-links every file that hasn't changed
since the snapshot before it, and only takes up the space of the database dump
and what changed. Each snapshot is still a complete copy: deleting older ones
doesn't affect it. The first one is a full copy, though, so make sure there's
room.

- `--no-files` skips the private and public files
- `--keep <count>` deletes all but the newest `<count>` snapshots, counting the
  new one, once it's done. Don't keep upgrade snapshots (see [Upgrading a
  site](#upgrading-a-site)) in the same directory as scheduled backups that use
  `--keep`, or they'll be deleted with the rest.
- A run that fails leaves its snapshot as `<snapshot>.partial`, which `--keep`
  and later runs ignore. Delete it once you've seen what went wrong.
- Like the volumes' files, the snapshots' files belong to subuids (see [Volume
  files](#volume-files)), so delete one yourself with `podman unshare rm -rf
  /path/to/backups/<snapshot>`
- The cache isn't backed up, since OJS rebuilds it
- `.env` isn't backed up either, but a restored site needs the same secrets
  (see `.env.example`), so keep a copy somewhere safe
- To restore, stop the site, load `db.sql` into an empty database, and copy
  the volumes back with `volsync.sh --delete`. `docker/upgrade.sh rollback`
  does this for the database and plugins (see [Upgrading a
  site](#upgrading-a-site)).

## Images

GitHub builds our images (`.github/workflows/build-images.yml`) and pushes them
to its container registry, so servers pull them instead of building: a build
on prod competes with live traffic for CPU and memory. Each service has its own
image: `ghcr.io/uoregon-libraries/ojs-web`, and likewise `ojs-worker`,
`ojs-scheduler`, `ojs-proxy`, `ojs-tps`, and `ojs-smtpdebug`.

GitHub builds every release tag (see [Tagging in git](#tagging-in-git)), and
main whenever a change touches an image (the Dockerfiles or `docker/`). It
also builds pull requests that touch an image, without pushing, to catch broken
builds. Nothing is cached between builds, so each one gets the latest base
images (PHP, Caddy, etc.) and OS packages.

Each build pushes two tags:

- The git tag or branch it came from, e.g., `v3.5.0.6-1.1.0` or `main`.
  Rebuilding moves this tag to the new images.
- The same, plus when it was built (UTC), e.g.,
  `v3.5.0.6-1.1.0-20261119-1530`. These never move, so they're how you roll
  back a rebuild.

`IMAGE_TAG` in `.env` chooses which tag to run. On servers, use the release tag
that's checked out.

Servers pull without logging in, so the packages must be public. (Nothing in
the images is secret: secrets come from `.env`.) So far, new packages have come
out public on their own, but if one doesn't, change its visibility in its
package settings.

### Rebuilding without a code change

When a base image gets a fix (e.g., a PHP security release), rebuild the
release the servers run: in GitHub, go to Actions, "Build images", "Run
workflow". Leave "Use workflow from" on main, since older tags don't have the
workflow, and enter the release tag. Or with GitHub's CLI:

```bash
gh workflow run build-images.yml -f ref=v3.5.0.6-1.1.0
```

The run's summary lists the tags it pushed. Then deploy the new images.

### Deploying new images

After a rebuild, or after changing `IMAGE_TAG`, pull the images and restart the
stack. As the podman user, from the checkout:

```bash
podman compose pull web worker scheduler proxy tps
systemctl --user restart "ojs@$(systemd-escape --path "$PWD")"
```

Name the services (plus `smtpdebug` where the stack has it): a plain `pull`
also pulls the database image, and a MariaDB upgrade shouldn't slip in with a
PHP fix.

To roll back a rebuild, set `IMAGE_TAG` to the previous build's dated tag
(each package's page in GitHub lists them), and deploy that. Once a fixed
build is out, set it back to the release tag: a dated tag never moves, so a
server that runs one never gets rebuilds.

### Local builds

The compose files keep their `build` sections for working on the images
locally. `podman compose build` builds images under the same names GitHub
uses, and `up` runs whatever is local. But `up` pulls an image that isn't
local instead of building it, and `pull` replaces your builds with GitHub's.
So build before your first `up`, and after changing anything that goes into an
image.

## Mirror prod to staging ("dev")

*Our "dev" site isn't really dev, but we named it that, so we're stuck with it.*

Mirroring data from production to dev is easiest done on the container host via
rsync and SQL exports.

```bash
# (ssh into the server as the podman user, and cd to the dev checkout)

# Mirror raw files (see "Volume files" above for why this uses volsync.sh)
./docker/volsync.sh -vP --delete --exclude=usageStats/archive/ --exclude=temp/ vol:ojs-prod_private-files vol:ojs-dev_private-files
./docker/volsync.sh -vP --delete vol:ojs-prod_public-files vol:ojs-dev_public-files

# Read "Mirroring plugins" below before using this to test an upgrade
./docker/volsync.sh -vP --delete vol:ojs-prod_plugins vol:ojs-dev_plugins
```

The SQL dump is slightly more annoying; you *could* rsync, but that's not
recommended: you have to shut down prod to avoid copying files that are in use,
and if there's any version difference in prod's MariaDB and dev's, you'll run
into problems and have to do a DB dump anyway.

*(This can also be a risk with the rsync commands above, but a half-written PDF
only messes up displaying, while a half-written MariaDB table means the
database won't start up.)*

```bash
# (as the podman user, *not* inside the rootless namespace)

# We export the structure separately from the data. I don't remember why, but
# it was important!
#
# The data skips the sessions table (see below)
export devpath=/path/to/ojs/dev
/usr/local/bin/podman-mysqldump.sh ojs-prod web -hdb -d ojs > $devpath/exports/db/001-struct.sql
/usr/local/bin/podman-mysqldump.sh ojs-prod web -hdb -t --ignore-table=ojs.sessions ojs > $devpath/exports/db/002-data.sql
```

Then:

- Stop dev and empty its db volume, since MariaDB only imports into an empty
  database. Don't `podman volume rm` it (see [Volume files](#volume-files)).
  ```bash
  podman run --rm --entrypoint find -v ojs-dev_db:/vol docker.io/mariadb:12 /vol -mindepth 1 -delete
  ```
- Configure dev's compose stack to mount the SQL in
- Start the DB container, wait for the import to complete, and shut it down
- Remove the SQL override
- Start the stack via systemd (see [Running under systemd](#running-under-systemd))

### Sessions and cookies

For us, dev is a subdomain of prod, and OJS scopes its session cookie to the
whole domain, so browsers send prod's session cookie to dev as well:

- Dev and prod need different `OJS_SESSION_COOKIE_NAME` values. Otherwise the
  browser sends two session cookies, OJS reads prod's, and logins on dev
  silently fail: the login works, and the next page sends you back to the
  login form. It defaults to the compose project name, which already differs,
  and prod sets it to "OJSSID".
- Prod's sessions mustn't reach dev's database, or a prod session cookie logs
  you in on dev too. That's why the data dump skips the sessions table. If dev
  ends up with prod's sessions anyway (e.g., from an older dump), empty the
  table:

  ```bash
  podman compose exec db sh -c 'mariadb -u"$MYSQL_USER" -p"$MYSQL_PASSWORD" "$MYSQL_DATABASE" -e "TRUNCATE sessions"'
  ```

### Mirroring plugins

Mirror the plugins volume too, so dev gets prod's non-core plugins. To test an
upgrade on dev, follow [Upgrading a site](#upgrading-a-site), which resets the
volume to the new image's plugins. Don't just start the new image on the
mirrored volume: it would keep prod's copies of the *old* core plugins, since
OJS keeps core and non-core plugins in the same directory.

## Development

*("Development" in this case means running OJS locally, not doing work on the
OJS project itself.)*

### Mirroring production locally

Two scripts copy prod's data over ssh. They rely on the server-side setup from
our "podman-rsync-proxy" project, and read the server's details from
`docker/mirror-vars.sh`, which isn't in git: see what the scripts use (your ssh
username, the server, prod's compose project, etc.), and set those in it.

- `./docker/mirror.sh` dumps prod's database into `exports/db/001-struct.sql`
  and `exports/db/002-data.sql`. It skips prod's sessions (see [Sessions and
  cookies](#sessions-and-cookies)).
- `./docker/rsync-from-prod.sh /path/to/mirror` copies prod's public files,
  private files, and plugins into `/path/to/mirror/public-files`, etc.

Production's files are *huge*, so be prepared for a slow mirror the first time.
If you keep the mirror long-term, though, later ones are faster since they use
rsync.

Don't just set up your compose stack to use all the mirrored volumes directly!
The public and private files are probably fine to use, but mirrored plugins
need special handling in an upgrade (see [Testing an upgrade
locally](#testing-an-upgrade-locally)).

### Setting up admins

Multiple scripts are in this repo to help automate tasks, both in production
and local development. For development you will probably need to change a
password and give somebody admin for testing things out. It's easy!

```bash
# This probably needs to be adjusted for your environment
export DSN="ojs:ojs@tcp(127.0.0.1:3306)/ojs"
make
./bin/create-admin jechols@uoregon.edu
./bin/change-password -email jechols@uoregon.edu -password adm
```

### Permissions

Permissions are a pain in OJS in dev, because you're destroying and rebuilding
volumes regularly, or needing to mirror production volumes which require
changing permissions locally, which in turn may break your in-container
permissions.

The fix: after you do anything that breaks container-level privileges,
*including rebuilding volumes*, run `docker compose exec web fixperms.sh` while
the stack is up. This can take a minute or two, but it should get all
permissions set correctly.

Run OJS's PHP tools as www-data, e.g., `docker compose exec -u www-data web
bash`. Otherwise, any files they create (e.g., in `cache/opcache`) are root's,
and Apache can't write to them until `fixperms.sh` runs again.

### Tagging in git

Tags are now going to be in the format of `v<ojs version>-<release>`, e.g.,
`v3.5.0.1-1.0.0`. Despite being really awkward, this seems like the easiest way
to make it clear what we've pushed up in terms of OJS. This is almost certainly
worth revisiting because it's a pretty awful strategy, but we need *something*.

Pushing a tag has GitHub build its images, tagged with the same name (see
[Images](#images)).

### Email debugging

If you want to be able to debug emails, you can use the included smtpdebug
service definition (`smtpdebug.compose.yml`) in your compose stack. Along with
the compose override example's `depends_on` configuration, this would create a
service that the worker and web service both are able to use by name. Point
`.env`'s `OJS_SMTP_SERVER` at `smtpdebug` on port 25 (the `.env.example`
defaults), and then watch the logs from the smtpdebug container. This allows
you to run a dev or staging instance and see what emails would have been sent,
for instance.

Captured emails can also be browsed at `/smtp-debug-logs/`, e.g.,
`http://localhost:8080/smtp-debug-logs/`.

## Upgrading

Upgrading has two parts: updating this repo for the new OJS version, then
upgrading each site's data. Before either, read the entire [PKP OJS upgrade
guide][ojs-upgrade] and the release notes: *even build upgrades* often need
database upgrades, plugin changes, etc.

[ojs-upgrade]: <https://docs.pkp.sfu.ca/dev/upgrade-guide/en/>

### Updating the repo

This can be done in a local development instance with no risk to production or
our dev-slash-staging environment.

- Config: Look at what changed between the old and new OJS config templates,
  and carry those changes into `docker/config/config.base.inc.php`.
  `docker/config-diff.sh` handles both (it pulls the templates from PKP's
  GitHub tags):
  ```bash
  # Show what upstream changed
  ./docker/config-diff.sh 3.5.0-3 3.5.0-6

  # Merge upstream's changes into our base config, then review with "git diff"
  ./docker/config-diff.sh --merge 3.5.0-3 3.5.0-6
  ```
  - If the merge reports conflicts, resolve the markers it leaves, keeping our
    `${...}` placeholders where settings need `.env` overrides
  - Determine if new settings need to be exposed via `.env`. If so, modify
    config, modify `.env.example`, and make sure the settings are applied in
    `ojs.compose.yml`'s `x-ojs-env` section.
  - Make sure the above "Config" section is still valid.
- Image:
  - Check the PHP version with what the new OJS requires, and update
    `PHP_VERSION` in the Dockerfile if it's changed.
  - Update `OJS_VERSION` in the Dockerfile.
- Release: once it's merged, tag it (see [Tagging in git](#tagging-in-git)).
  GitHub then builds the images that upgrading a site needs.

### Testing an upgrade locally

Before staging, try the upgrade on a local copy of prod. It takes a few
minutes, and shows whether the upgrade itself works (OJS's upgrade tool,
plugins, themes) before it costs anybody else's time. It can't replace
staging, though: devs can see that the upgrade worked, but journal staff are
the ones who know whether OJS still works for them.

It follows the same [steps](#steps) as a server, except:

- It loads prod's data into your local stack, rather than mirroring it on the
  server
- You build the new images rather than pulling them, so `IMAGE_TAG` stays
  `dev`
- You start and stop the stack with `podman compose`, not systemd
- It skips the private and public files, which the upgrade doesn't touch

You'll need:

- A local stack (see [Setup](#setup)) whose `compose.override.yml` mounts
  `./exports/db` into the db service, as `compose.override-example.yml` shows.
  When the database volume is empty, MariaDB loads every `.sql` file in that
  directory, in name order, so keep only prod's dump there.
- `OJS_SMTP_SERVER` in `.env` left on `smtpdebug`: prod's data has real
  people's email addresses, and OJS sends them reminders on its own schedule
- Prod's database and plugins (see [Mirroring production
  locally](#mirroring-production-locally)):
  ```bash
  ./docker/mirror.sh
  ./docker/rsync-from-prod.sh /path/to/mirror
  ```

Then, from the checkout:

1. Check out the new version, stop the stack, and build the new images:
   ```bash
   podman compose down
   podman compose build
   ```
2. Load prod's data: empty the database volume, so MariaDB loads
   `exports/db` the next time it starts, and replace the plugins with prod's.
   Use your compose project's name in place of `journals`:
   ```bash
   podman run --rm --entrypoint find -v journals_db:/vol docker.io/mariadb:12 /vol -mindepth 1 -delete
   ./docker/volsync.sh --delete /path/to/mirror/plugins vol:journals_plugins
   ```
3. Back up, and list the plugins to put back, passing the release tag prod
   runs:
   ```bash
   ./docker/upgrade.sh prepare --no-files ./backups v3.5.0.6-1.0.0
   ```
   Starting the database loads prod's dump first, so this can take a minute or
   two (and the first time, pulling prod's images can take much longer). Check
   the plugin list it prints, as in the server [steps](#steps).
4. Upgrade, with the snapshot `prepare` printed:
   ```bash
   ./docker/upgrade.sh apply backups/<snapshot>
   ```
5. Start the stack and try the site at <http://localhost:8080>. To log in, give
   your prod account a local password (see [Setting up
   admins](#setting-up-admins)).
   ```bash
   podman compose up -d
   ```

To try again (e.g., after fixing something), stop the stack and roll back,
which puts back prod's database and plugins from the snapshot. Then go back to
step 4. Ignore what rollback says about the checkout and `IMAGE_TAG`: that's for
servers.

```bash
podman compose down
./docker/upgrade.sh rollback backups/<snapshot>
```

### Upgrading a site

Upgrade staging first, on a fresh mirror of prod (see [Mirror prod to
staging](#mirror-prod-to-staging-dev)), so journal staff can test it. Only
upgrade prod when the staging upgrade is good.

#### Plugins

OJS keeps gallery and uploaded plugins in the same directory as its core
plugins, so this is annoying. Then podman only copies an image's files into a
volume the first time a container mounts it, and only if it's empty (which is
good, but important to know), so a new image never updates the core plugins in
an existing volume.

When doing a build upgrade, we can generally reinstall plugins in place: back
up the volume, reset it to the new image's plugins, copy the non-core plugins
back in, and only then run OJS's upgrade tool. The upgrade only installs (and
records versions for) the plugins it finds on disk. PKP's guide has us
reinstall after the upgrade, but then the site is broken in the interim.

For a bigger upgrade, we either have to check each plugin (via [PKP's XML
plugin list][pkp-plugin-xml]) or else just follow the PKP guide and let the
site break briefly.

[pkp-plugin-xml]: <https://pkp.sfu.ca/ojs/xml/plugins.xml>

#### Steps

Run everything as the podman user, from the checkout (e.g.,
`/srv/journals/app`). `docker/upgrade.sh` does the error-prone parts in two
steps, `prepare` and `apply`, so you can check its plugin list in between. It
never starts or stops the site, so it works the same on servers and locally.

1. Wait for the job queue to be empty. (`prepare` checks too, but by then the
   site is stopped, so it's quicker to check now.)
   ```bash
   podman compose exec -u www-data web php lib/pkp/tools/jobs.php total
   ```
2. Stop the stack, then update the checkout to the new version, since the next
   steps use its scripts. (GitHub must have built its images already: see
   [Updating the repo](#updating-the-repo).)
   ```bash
   systemctl --user stop "ojs@$(systemd-escape --path "$PWD")"
   ```
3. Switch to the new release's images: set `IMAGE_TAG` in `.env` to the new
   release tag, and pull them. (Locally, build them instead: see [Local
   builds](#local-builds).)
   ```bash
   podman compose pull web worker scheduler proxy tps
   ```
4. Back up the site, and list the plugins to put back. Pass the release tag the
   site ran before the upgrade (or a full image name):
   ```bash
   ./docker/upgrade.sh prepare /path/to/backups v3.5.0.6-1.0.0
   ```
   It starts the database, backs up the site with `backup.sh` (see
   [Backups](#backups)), and lists the non-core plugins in the snapshot's
   `restore.txt`. Read the notes it prints about plugins the new version adds
   to or drops from core, and check the list by eye:
   - It assumes the volume's core plugins came from the old image. If they came
     from an older one (e.g., an earlier upgrade didn't reset the volume), any
     core plugins dropped since then show up as non-core: delete them from the
     list.
   - For a bigger upgrade, delete any plugins you'll reinstall through the
     gallery instead (see [Plugins](#plugins))

   `--no-files` (before the backup directory) skips backing up the private and
   public files, e.g., for a local test upgrade. PKP's guide says to back them
   up, so don't skip them on prod.

   Releases from before GitHub built our images (`v3.5.0.6-1.0.0` and older)
   aren't in the registry. Build the old release first (see [Rebuilding without
   a code change](#rebuilding-without-a-code-change)), or pass the image the
   server built for itself, e.g., `localhost/ojs-prod_web:latest` (see `podman
   images`).
5. Upgrade, with the snapshot `prepare` printed:
   ```bash
   ./docker/upgrade.sh apply /path/to/backups/<snapshot>
   ```
   It resets the plugins and cache volumes to the new image's files, and puts
   back the plugins in `restore.txt`. (It empties the volumes rather than
   removing and recreating them, which can leave the old files in place: see
   [Volume files](#volume-files).) Then it runs OJS's upgrade tool, but only if
   `check` says the database is older than the code. The upgrade's output is
   saved to the snapshot's `upgrade.log`.
6. Start the stack:
   ```bash
   systemctl --user start "ojs@$(systemd-escape --path "$PWD")"
   ```
7. Test the site with the checklist in PKP's guide ("Test the Upgrade"), and
   make sure every journal's theme loads, since most of prod's themes come
   from the gallery. To see which gallery plugins have newer releases for the
   new version (they can be upgraded from the gallery as usual):
   ```bash
   podman compose exec -u www-data web php lib/pkp/tools/plugins.php list | grep installedVersionOlder
   ```

Keep the snapshot until you're sure the upgrade worked. To roll back, stop the
stack, and from the new release's checkout (an older one may not have the
script):

```bash
./docker/upgrade.sh rollback /path/to/backups/<snapshot>
```

After asking first, it loads the snapshot's `db.sql` into an *empty*
database: loading it over the upgraded one would leave behind the tables the
upgrade added, which can trip up the next upgrade. It also resets the cache to
the old image's files, and puts back the whole plugins backup. Then check out
the previous release, set `IMAGE_TAG` back to its tag, and start the stack.
(A release from before `IMAGE_TAG` builds its own images instead.)

## Custom OJS Work

We don't yet have a setup for doing actual OJS dev: right now the "dev" compose
example is more for running a test of the app locally and figuring out things
like settings in a safe environment.

To do development, you could clone an OJS fork and mount that into a running
container at `/var/www/html`. But be aware that will result in a really weird
local filesystem, and you'll have to do some manual work to get things up and
running. The config file will need to be rendered from the base config (or
recreated by OJS), and the public and cache directories, which are currently
volumes, will be a bit of a mess with how docker and podman manage a volume
that's mounted in as a subdirectory of another volume (your OJS code would be
the parent directory).

Ideas:

- Go back to the approach of a wholly separate prod and dev compose file,
  instead of trying to have a shared base. The prod config would define volumes
  for data we need to be able to preserve across container startups, while in
  dev there would be a single volume for everything in `/var/www/html`.
- Look into compose providers for podman that allow the `!reset` directive so
  volumes could be reset if needed, allowing dev to be volume-free if we truly
  want that, while keeping the setup more flexible.
- Provide an override example for dev which simply changes the volume targets.
  e.g., "public-files" could be `/var/local/foo` instead of
  `/var/www/html/public`, making it effectively unused.
- Don't mount the base dir at all: mount in directories that are relevant for
  editing code one at a time (e.g., `templates`, `js`, ...). Tedious, but keeps
  things consistent with how we do most compose projects. Big downside would be
  not remembering to mount something you're editing, and wondering why changes
  aren't reflected.

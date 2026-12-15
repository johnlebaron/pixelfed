> [!NOTE]
> This is a personal fork of Pixelfed, used to run https://pixelfed.lebaron.cloud.
> The original project is **https://github.com/pixelfed/pixelfed**. See there for
> the upstream README, documentation and releases.

# Pixelfed (lebaron fork)

The `lebaron` branch is an upstream Pixelfed release with a small number of
local commits on top. This file documents those commits, how to move them onto
a newer upstream version, and how to back up and restore the server.

- **Base:** upstream tag `v0.15.2`
- **Branch:** `lebaron` (`origin` = this fork, `upstream` = pixelfed/pixelfed)
- **List the local commits:** `git log --oneline v0.15.2..lebaron`

## Changes from upstream

### 1. Fully private instance in restricted mode

Commit: *Harden restricted mode into a fully private instance*

With `RESTRICTED_INSTANCE=true`, upstream only gates the `web` routes. The
Mastodon-compatible API (public timelines, account lookups, search) remains
readable by anonymous clients. This change makes the instance fully private:
nothing is reachable without logging in except what is needed to sign up, log
in and let mobile apps connect.

| File | Change |
|------|--------|
| `app/Http/Middleware/RestrictedAccess.php` | Accepts a web session or an API (Passport) token. Rewritten allowlist (below). API/JSON requests get a JSON `401`; web requests redirect to `/login`. |
| `bootstrap/app.php` | Adds the `restricted` middleware to the `api` group. |
| `config/instance.php` | Adds `instance.restricted.allowed_paths`, read from `RESTRICTED_INSTANCE_ALLOWED_PATHS`. |
| `tests/Unit/Middleware/RestrictedAccessTest.php` | Tests for group registration, allowed and blocked paths. |

**Paths that stay public:** login (including 2FA and login email
verification), logout, password reset, curated signup (`auth/sign_up`), app
email verification, Mastodon remote auth and OIDC, parental-control and admin
invites, `oauth/token`, `oauth/authorize`, `api/v1/apps`, `api/v1/instance`,
`api/v2/instance`, `api/v2.1/config`, nodeinfo, `.well-known/*`, `api/v1.1/auth/*`, `api/auth/*`,
the health check, and the terms and privacy pages. `/register` is public only
when `OPEN_REGISTRATION=true`, as in upstream. The upstream `loginAs*` entry
was removed.

**Federation** (inbox, outbox, actor delivery) is blocked on purpose.

To make extra paths public without editing code, set a comma-separated list
in `.env` using `Request::is()` patterns:

```
RESTRICTED_INSTANCE_ALLOWED_PATHS=".well-known/*,api/v1/instance/peers"
```

### 2. Local deployment overrides

Commit: *Add local deployment overrides*

`docker-compose.override.yml` is merged automatically by `docker compose`.
Upstream's `docker-compose.yml` is left untouched so it never conflicts.

- **MySQL 8 instead of 9:** MySQL 9 rejects `md5()` in a generated column
  created by the Pulse migration. Data lives in `./mysql-8-data`.
- **Media on a separate mount:** `/mnt/pixelfed-storage` is mounted as
  `/var/www/html/storage` for the `pixelfed`, `horizon` and `scheduler`
  services, replacing upstream's `./storage` mount.
- `mysql-8-data/` is added to `.gitignore` and `.dockerignore`.

### 3. `media:rotate` command

Commit: *add mediarotate*

`app/Console/Commands/Media/MediaRotate.php` rotates already-uploaded local
photos that were saved sideways.

```bash
docker compose exec pixelfed php artisan media:rotate https://pixelfed.lebaron.cloud/p/alice/123456789 90
docker compose exec pixelfed php artisan media:rotate 123456789:270      # post id, all photos
docker compose exec pixelfed php artisan media:rotate --file=list.txt   # one "<ref> [degrees] [photos]" per line
docker compose exec pixelfed php artisan media:rotate --dry-run media:987654321
```

- A reference is a post URL, post id, image URL or `media:<id>`. An optional
  third column picks photos within a post, e.g. `2,3`.
- Degrees are clockwise and always relative to the original upload. The
  original is kept in `storage/app/rotate-backups/<media id>/`, so re-running
  with another angle does not lose more quality, and `0` restores it.
- Only local storage is supported.

**Upgrade warning:** this command uses `App\Util\Media\Image`, which upstream
removed after v0.15.2 (commit `1b3b3ef94`, image pipeline refactor). Before
moving past v0.15.2 it must be ported to `App\Services\Media\ImageProcessor`
and `ProcessImage::dispatch($media, ImageProcessor::MODE_THUMBNAIL)`, or
dropped. Upstream now auto-orients new uploads, so the command is only needed
for photos that were already stored sideways.

### 4. Backup script

`backup-pixelfed.sh` makes a full backup of the install directory and the
media mount in a single tar. See [Backup](#backup).

## Updating from upstream

The local commits are rebased onto each new upstream version, so they always
sit as a short list on top of it.

```bash
# 1. Back up the server first (see Backup) and mark the current state
git tag pre-upgrade-$(git describe --tags --abbrev=0)

# 2. Fetch upstream and pick the target (a release tag, or a pinned dev commit)
git fetch upstream --tags
git tag --sort=-v:refname | head        # newest releases
NEW=v0.15.3                             # example
OLD=v0.15.2                             # the base the local commits sit on now

# 3. Move the local commits onto the new version
git rebase --onto "$NEW" "$OLD" lebaron
```

**Conflicts in `README.md`:** upstream edits its README, and this file
replaces it, so expect a conflict here. During a rebase, "theirs" is the local
commit being replayed. Keep this file with:

```bash
git checkout --theirs README.md && git add README.md && git rebase --continue
```

**After rebasing, check before deploying:**

1. **New public routes:** compare the routes against the allowlist in
   `RestrictedAccess.php`:
   `git diff "$OLD" "$NEW" -- routes/web.php routes/api.php`.
   Add any new login or signup route, or it will redirect to `/login`.
2. **Tests:** `php artisan test tests/Unit/Middleware/RestrictedAccessTest.php`
3. **`media:rotate`:** confirm the classes it uses still exist.
4. **MySQL 9:** keep the override until upstream fixes the Pulse `md5()`
   column.
5. **Upstream release notes:** for manual steps, such as feed rebuilds or
   Docker base image changes.
6. Update the **Base** line at the top of this file.

**Deploy:**

```bash
docker compose build --pull     # --pull picks up patched PHP base images
docker compose up -d            # migrations run automatically on start
docker compose exec pixelfed php -v
git push --force-with-lease origin lebaron
```

**Roll back the code:** `git checkout pre-upgrade-<version>`. Database
migrations are one-way, so a rollback also needs a restore from backup.

## Backup

`backup-pixelfed.sh` creates one archive that can rebuild the whole server.
Run it on the server, as root, before every upgrade:

```bash
sudo ./backup-pixelfed.sh -d /path/to/pixelfed --leave-stopped /path/to/backups/
```

| Option | Meaning |
|--------|---------|
| `OUTPUT` | A directory (a timestamped name is generated), or a file ending in `.tar`, `.tar.gz`, `.tgz` or `.tar.zst`. Must not be inside either backed-up folder. |
| `-d`, `--app-dir` | Pixelfed install directory. Default: the current directory. |
| `-m`, `--media-dir` | Media mount. Default: `/mnt/pixelfed-storage`. |
| `--leave-stopped` | Keep the site down after the backup, so nothing is written before the upgrade. Without it, the stack restarts. |

**The archive contains:**

- **The install directory:** code, `.env`, compose files, `mysql-*-data`,
  `redis-data`, `storage/`, `bootstrap/cache`.
- **The media mount.**
- **`pixelfed-backup-meta/`:**
  - a `mysqldump` of the Pixelfed database
  - the PHP and MySQL versions
  - the resolved compose config
  - the git commit
  - mount and fstab details
  - `RESTORE.md`

**How it works:**

1. It refuses to run if the media share is not mounted or is empty, if `.env`
   is missing, or if there is not enough free space.
2. It dumps the database while the site is still running.
3. It stops the stack, so the raw MySQL and Redis files are consistent, and
   writes the archive.
4. It reads the archive back to verify it, then writes a `.sha256` file.
5. It sets permissions to `600`, because the archive contains secrets.
6. On any failure it deletes the partial archive and restarts the site.

Copy the archive off the server after it finishes.

## Restore

Run as root. `BACKUP` is the archive path.

```bash
# Optional: check the archive and read the instructions stored with it
sha256sum -c BACKUP.sha256
tar -xOf BACKUP pixelfed-backup-meta/RESTORE.md
tar -xOf BACKUP pixelfed-backup-meta/manifest.txt
```

1. **Mount the media share** at `/mnt/pixelfed-storage`. The archive's
   `fstab-media.txt` and `media-mount.txt` show how it was mounted. Files on
   the share that are newer than the backup are left in place; empty the
   share first for an exact restore.
2. **Stop the stack and move the install directory aside.** Keep the old
   copy until the restore is confirmed.
   ```bash
   cd /path/to/pixelfed && docker compose down
   mv /path/to/pixelfed /path/to/pixelfed.before-restore
   ```
3. **Extract.** Paths are stored relative to `/`, so this restores in place
   with the original ownership.
   ```bash
   tar -xpf BACKUP --numeric-owner -C / --exclude=pixelfed-backup-meta
   ```
4. **Rebuild and start.** `--pull` gets a patched PHP base image instead of
   the one the backup was taken with.
   ```bash
   cd /path/to/pixelfed && docker compose build --pull && docker compose up -d
   ```

### Restoring the database from the SQL dump

Use this when the raw data directory can't be used, for example when the
MySQL major version changed. MySQL cannot open 9.x data files with 8.x.

```bash
tar -xpf BACKUP -C /tmp pixelfed-backup-meta/database.sql.gz
cd /path/to/pixelfed
# Point the db volume at an EMPTY data directory, then:
docker compose up -d db
# Wait until `docker compose ps db` reports healthy, then:
gzip -dc /tmp/pixelfed-backup-meta/database.sql.gz \
  | docker compose exec -T db sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" exec mysql -uroot'
docker compose up -d
```

## License

Pixelfed is open-sourced software licensed under the AGPL license. See
[LICENSE](LICENSE).

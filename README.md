# restic-docker-dropbox
Restic → Dropbox backups for Docker containers running on home server

## What gets backed up

- Every named volume: `/var/lib/docker/volumes`
- Every bind-mounted host folder used by any container (auto-detected)
- Every docker-compose project folder, so your `compose.yml` and `.env` files are included (auto-detected)
- Database dumps taken right before each run, for any container running
  Postgres, MariaDB/MySQL or MongoDB. These give a consistent copy even while the
  container keeps running.
- Anything you add to `EXTRA_PATHS` in `/etc/restic/restic.env`

Retention is 7 daily, 4 weekly, 6 monthly and 1 yearly snapshot. Every Sunday,
5% of the stored data is read back and verified.

## 1. Copy the kit to the server and install

```bash
scp -r restic-docker-backup user@192.168.1.135:~
ssh user@192.168.1.135
cd ~/restic-docker-backup && chmod +x *.sh && sudo ./install.sh
```

The installer adds current upstream `restic` and `rclone` builds (Ubuntu's are too old),
copies the script, config and systemd units into place, and generates a random repo
password at `/etc/restic/password`.

**Copy that password into your password manager now.** If the server dies, you
need it to restore. Without it, the backups can't be read.

```bash
sudo cat /etc/restic/password
```

## 2. Connect rclone to Dropbox (headless OAuth)

Dropbox sign-in needs a browser, and the server doesn't have one. Do the sign-in on your
Windows PC and paste the token into the server:

1. On Windows, download rclone from https://rclone.org/downloads/ and unzip it.
2. On the server, run:
   ```bash
   sudo rclone config --config /etc/restic/rclone.conf
   ```
   - `n` (new remote) → name: **dropbox**
   - Storage: **dropbox**
   - `client_id` / `client_secret`: leave blank. You can also enter your own app key
     (see Tips).
   - Edit advanced config? `n`
   - Use web browser to automatically authenticate? **`n`**
3. rclone then prints a command. Run it on Windows:
   ```
   rclone.exe authorize "dropbox"
   ```
   Approve access in the browser. Copy the token JSON it prints back into the
   server prompt, then confirm with `y` and quit with `q`.
4. Test it:
   ```bash
   sudo rclone --config /etc/restic/rclone.conf lsd dropbox:
   ```

Do a separate `authorize` for each server rather than copying `rclone.conf`
between them. That way each server refreshes its own token independently.

## 3. Create the repository

```bash
sudo bash -c 'set -a; . /etc/restic/restic.env; restic init'
```

## 4. Review, then run the first backup

```bash
sudo /usr/local/sbin/docker-backup.sh --list-paths   # check what will be included
sudo nano /etc/restic/restic.env                     # adjust if needed
sudo systemctl start docker-backup.service           # first full upload (can take a while)
journalctl -fu docker-backup                         # watch progress
```

## 5. Turn on the nightly schedule

```bash
sudo systemctl enable --now docker-backup.timer
systemctl list-timers docker-backup.timer
```

The backup runs nightly between 03:00 and 03:45. The random offset keeps the two
servers from uploading at the same time.

## Everyday commands

Load the environment once per shell:

```bash
sudo -i
set -a; . /etc/restic/restic.env; set +a
```

| Task | Command |
|---|---|
| List snapshots | `restic snapshots` |
| See what's in one | `restic ls latest` |
| Repo size / stats | `restic stats --mode raw-data` |
| Browse like a drive | `mkdir /mnt/restic && restic mount /mnt/restic` |
| Restore one volume | `restic restore latest --target /tmp/restore --include /var/lib/docker/volumes/myapp_data` |
| Restore everything | `restic restore latest --target /` (stop containers first) |
| Clear a stale lock | `restic unlock` |

### Restoring a database dump

```bash
restic restore latest --target /tmp/restore --include /var/backups/docker-db-dumps
# Postgres
gunzip -c /tmp/restore/var/backups/docker-db-dumps/<container>.postgres.sql.gz \
  | docker exec -i <container> psql -U postgres
# MariaDB / MySQL
gunzip -c /tmp/restore/var/backups/docker-db-dumps/<container>.mysql.sql.gz \
  | docker exec -i <container> sh -c 'mariadb -uroot -p"$MARIADB_ROOT_PASSWORD"'
# MongoDB
docker exec -i <container> mongorestore --archive --gzip < /tmp/restore/var/backups/docker-db-dumps/<container>.mongo.archive.gz
```

### Restoring onto a new server

Install the kit, put the saved password into `/etc/restic/password`, and run the
rclone authorize step. Skip `restic init`. Set `RESTIC_REPOSITORY` to the old server's
folder, then restore `latest` and run `docker compose up -d` in each restored project folder.

## Tips

- **Test a restore** once, soon. A backup you haven't restored from isn't proven yet.
- **Alerts:** create a free check at healthchecks.io and put its URL in
  `HEALTHCHECK_URL`. You'll get an email if a run fails or doesn't happen.
- **Dropbox rate limits:** rclone's shared app key can get throttled. To avoid
  that, create your own app at https://www.dropbox.com/developers/apps (Scoped access →
  Full Dropbox, enable `files.content.read/write` and `files.metadata.read/write`) and
  enter its key and secret during `rclone config`.
- **Fully consistent volumes:** set `STOP_CONTAINERS=true`. This stops containers for the
  few minutes the file copy takes, then starts them again, even if the backup fails.
  Use `STOP_EXCLUDE` to keep things like DNS or VPN containers running.
- **Database credentials:** dumps read the container's own `POSTGRES_USER`,
  `MARIADB_ROOT_PASSWORD`/`MYSQL_ROOT_PASSWORD` and `MONGO_INITDB_ROOT_*` variables.
  If a container doesn't set them, the dump logs a warning. The raw volume is still
  backed up.

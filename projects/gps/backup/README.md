# GPS database backup and local sync

This backs up **only the GPS PostgreSQL database**, including PostGIS data.
It does not back up Redis, Docker volumes, application uploads, cluster-wide
roles, or environment files. A daily backup is a snapshot, not continuous
replication or point-in-time recovery. Keep the existing secrets separately.

## Where to make changes

| File | Purpose |
| --- | --- |
| `gps-db.sh` | Commands: backup, retry-upload, list, status, restore, sync, lifecycle |
| `lib.sh` | Small shared helpers: config, locking, PostgreSQL, R2 and validation |
| `setup.sh` | Sets up the daily schedule on the VPS or installs the Bash alias with `--bash-alias` |
| `server.env.example` | Server settings, schedule, limits and R2 credentials |
| `client.env.example` | Laptop settings, read-only credentials and local DB |
| `docker-compose.local.yml` | Optional isolated PostGIS database on the laptop |
| `tests/` | Integration tests with real PostGIS/age and fake R2/SSH |

Change settings in the private configuration files, not in the scripts.
The parser accepts literal `KEY=value`, optionally surrounded by quotes.
Use absolute paths. It does **not** execute shell code, expand `$HOME`/`~`,
or support inline comments. Blank lines and lines beginning with `#` are allowed.

## Environment file locations and values

| Machine | Private file | Copy from |
| --- | --- | --- |
| VPS (user `admin`) | `/home/admin/secrets/gps-backup.env` | `server.env.example` |
| Laptop | `~/.config/gps-backup/client.env` | `client.env.example` |
| Laptop only | `~/.config/gps-backup/identity.txt` | Generate with `age-keygen`, not an env file |

Keep all three private files at mode `600`. The VPS config is read directly;
do not copy it to `backend/.env` or combine it with `gps-backend.env`.

| Setting | What to put there |
| --- | --- |
| `R2_ENDPOINT` | Bucket's HTTPS S3 endpoint from Cloudflare R2, normally `https://ACCOUNT_ID.r2.cloudflarestorage.com`; copy the jurisdiction-specific endpoint when applicable |
| `R2_BUCKET` | Exact name of the private bucket you created; `gps-database-backups` is a suggested name, not a bucket created by this repo |
| `R2_PREFIX` | `gps/postgres`; keep the same value on both machines |
| `R2_ACCESS_KEY_ID` / `R2_SECRET_ACCESS_KEY` | R2 S3 access key pair; server uses bucket object read/write, laptop uses a separate bucket read-only pair |
| `AGE_RECIPIENT` | Server only: public output of `age-keygen -y /path/to/identity.txt` |
| `AGE_IDENTITY_FILE` | Laptop only: absolute path to the private key file, for example `/home/amjad/.config/gps-backup/identity.txt` |
| `GPS_POSTGRES_CONTAINER` | `gps-postgres`; no duplicate production DB password is needed in this file |
| `BACKUP_CALENDAR` | `"*-*-* 03:00:00 Asia/Damascus"` for daily 03:00 Damascus time; rerun setup after changing it |
| `RETENTION_DAYS` | `14`; used by the lifecycle command, not automatically applied by editing an env file |
| `SSH_TARGET` | Your verified SSH alias from `~/.ssh/config`, e.g. `gps-vps`, with user `admin` |
| `REMOTE_BACKUP_SCRIPT` | Actual absolute VPS path to `projects/gps/backup/gps-db.sh`; the example assumes the repo is `/home/admin/my-vps-iac` |
| `LOCAL_DOCKER_SOCKET` | `/var/run/docker.sock` for the standard local Docker daemon |
| `LOCAL_POSTGRES_CONTAINER` | `gps-db-local`, matching the local Compose service's container name |
| `LOCAL_POSTGIS_IMAGE` | PostGIS image matching the production PG major and PostGIS version; pin a verified digest/version |
| `LOCAL_POSTGRES_PORT` | `15435`, published only on localhost |
| `LOCAL_POSTGRES_PASSWORD` | A new random password for the local DB, not the production DB password |

The examples omit advanced settings. Add any of these to override its default:

| Optional setting | Default | Meaning |
| --- | --- | --- |
| `COMPRESSION_LEVEL` | `3` | pg_dump compression, range 0–9 |
| `DUMP_TIMEOUT_SECONDS` | `3600` | Maximum dump runtime on the VPS |
| `TRANSFER_TIMEOUT_SECONDS` | `1800` | Maximum duration of each R2 command |
| `RESTORE_TIMEOUT_SECONDS` | `7200` | Maximum local pg_restore runtime |
| `LOCK_WAIT_SECONDS` | `600` | Maximum wait for a deployment/backup/client lock |
| `MIN_FREE_MB` | `1024` | Free-space reserve beyond working files |
| `MAX_PENDING_MB` | `5120` | VPS pending encrypted backup storage allowance |
| `PENDING_RETENTION_DAYS` | `3` | Age at which the next backup removes failed local uploads |
| `STALE_AFTER_HOURS` | `26` | Age after which `status` fails |

R2 credentials control access to stored files. The age key pair controls
encryption/decryption. They are separate: an R2 download credential alone cannot
decrypt a backup. Keep an independent secure copy of the age private key.

## How it works

1. The VPS takes the same file lock as `run_gps.sh deploy` and `rollback`.
2. `pg_dump` runs inside `gps-postgres`, with custom-format compression level 3.
3. Its output flows into `age`; only encrypted data is written to the VPS disk.
4. The encrypted file uploads to R2 Standard. Its size and SHA-256 metadata
   are checked with `HeadObject`.
5. A small JSON manifest is uploaded **last**, marking the backup complete.
6. The laptop downloads the manifest and encrypted file, checks SHA-256 and
   completes authenticated decryption before running any restore SQL.

Objects use these names:

```text
gps/postgres/20261206T000000Z-a1b2c3d4e5f60708.dump.age
gps/postgres/20261206T000000Z-a1b2c3d4e5f60708.json
```

The manifest stores the checksum, encrypted size, snapshot timestamp, PostgreSQL
major version and PostGIS extension version. It contains no rows or credentials.
The size check on upload is not an independent full readback; actual download
verification plus a successful restore is the recovery check.

## 1. Prepare R2 and encryption keys

Create a **private, dedicated R2 bucket** with Standard storage. Do not enable
public access. Create separate credentials:

- VPS: object read/write on this bucket only.
- Laptop: object read only on this bucket only.
- Provisioning: a separate administrative AWS CLI profile for lifecycle changes.
  Keep this credential off the VPS's daily configuration.

The runtime write credential is not an immutable/offline backup guarantee: a
compromised writer can damage remote objects. The encryption key protects data
confidentiality; it does not prevent deletion.

On a Linux laptop (or WSL with Docker available), install the small CLI dependencies:

```bash
sudo bash install/backup.sh
mkdir -p ~/.config/gps-backup
chmod 700 ~/.config/gps-backup
age-keygen -o ~/.config/gps-backup/identity.txt
chmod 600 ~/.config/gps-backup/identity.txt
age-keygen -y ~/.config/gps-backup/identity.txt
```

Save a separate secure recovery copy of `identity.txt`. Put **only its public
recipient** into the server config. Losing the private key makes these backups
unrecoverable. Keep old private keys until backups encrypted to them expire.
The key format must be supported by `age` on both machines.

## 2. Configure the VPS

Copy `server.env.example` to `/home/admin/secrets/gps-backup.env`, fill in the
R2 endpoint, bucket, object credentials and public encryption recipient, then:

```bash
sudo chown admin:admin /home/admin/secrets/gps-backup.env
sudo chmod 600 /home/admin/secrets/gps-backup.env
sudo bash install/backup.sh
sudo -u admin bash projects/gps/backup/gps-db.sh check-config
```

For a different deployment user, scripts resolve that user's home through
`getent`, following the repository's `SUDO_USER`/`admin` convention. Run server
backup commands as the Docker-capable user, **not root**. `setup.sh` needs root
only for package and systemd installation.

## 3. Configure the laptop

```bash
cp projects/gps/backup/client.env.example ~/.config/gps-backup/client.env
chmod 600 ~/.config/gps-backup/client.env
```

Edit the file: use the same endpoint/bucket/prefix, read-only R2 credentials,
the absolute private-key path, the correct remote repository path, and a random
local database password. `SSH_TARGET` should be an existing SSH host alias
with key authentication and a verified host key, for example `gps-vps`.
Set its user to `admin`; keep port and identity options in `~/.ssh/config`.

Start the optional local database, using an image whose PostgreSQL major and
PostGIS extension version match production:

```bash
docker --host unix:///var/run/docker.sock compose \
  --env-file "$HOME/.config/gps-backup/client.env" \
  -f projects/gps/backup/docker-compose.local.yml up -d --wait
```

The port is `127.0.0.1:15435`, the user is `gps_local`, and the default container
name is `gps-db-local`. This Compose project is never started by VPS provisioning.
Pin `LOCAL_POSTGIS_IMAGE` to a matching version/digest once verified; the current
production `17-master` tag is mutable, so the tag alone is not a compatibility
guarantee. Restore checks actual PostgreSQL/PostGIS versions and stops on mismatch.

An existing local container can be used if it has the label
`cloud.amjad.gps.restore-target=local-only`. The CLI always uses an explicit local
Unix Docker socket, ignores the selected remote Docker context, rejects the
production container name, and requires a **new** database name prefixed with
`gps_restore_`. The label is an explicit operator opt-in, not authentication.

## 4. Set retention in R2

Preview the policy locally (no R2 write):

```bash
bash projects/gps/backup/gps-db.sh lifecycle
```

Configure the administrative profile once with `aws configure --profile r2-admin`,
then apply the policy when authorized:

```bash
bash projects/gps/backup/gps-db.sh lifecycle --apply --admin-profile r2-admin
```

The script merges its two named rules with existing rules, preserving unrelated
ones. An error reading the existing policy aborts the update. Use a dedicated
bucket/prefix; review pre-existing rules for overlapping prefixes and do not run
concurrent lifecycle writers (the S3 policy update replaces the full rule set).

`RETENTION_DAYS=14` expires both archives and manifests. A second rule aborts
incomplete multipart uploads after one day. R2 normally deletes expired objects
within another 24 hours; this is not an exact local deletion schedule. It continues
expiring old backups even if the VPS stops making new ones. Check `status` for
staleness. To change retention, edit the configuration used by this command and
run it again; editing the server env alone does not change the cloud policy.

## 5. Verify recovery, then enable the daily timer

Create the first backup on the VPS:

```bash
bash projects/gps/backup/gps-db.sh backup
```

On the laptop, restore and verify application data:

```bash
bash projects/gps/backup/gps-db.sh restore --latest
```

Restore prints the new database name. It never switches the application to that
database automatically and never deletes an existing database. It restores without
production owners/grants, inside a transaction. On failure it tries to remove
only the new database created by that invocation. Check for an empty leftover DB
after a hard kill or Docker outage; the previous local DB remains untouched.

Point the **development** application at the printed database after validation.
Use local credentials; disable real device commands, notifications, messaging
integrations and scheduled jobs before running the application against copied
production data. Table data is not anonymized by this tool.

After the recovery check and authorization to enable production scheduling:

```bash
sudo bash projects/gps/backup/setup.sh
systemctl list-timers gps-db-backup.timer
journalctl -u gps-db-backup.service --since today
```

Default: daily at **03:00 Asia/Damascus**. `Persistent=true` catches up after
downtime, so activating an existing timer can immediately start a missed backup.
Change `BACKUP_CALENDAR` and rerun setup to update the schedule. Setup is idempotent
and does not touch Nginx, UFW, PostgreSQL settings or running application services.
The configured repository must remain at its installed path and be readable by
the service user. The service uses the same scripts as SSH/manual invocations.

On a **fresh VPS**, `init.sh` automatically installs the timer after GPS deployment
when `gps-backup.env` is present. `GPS_BACKUP_ENABLED=true` requires that file;
`false` skips setup (it does not disable a previously installed timer). Cloud
bucket/key/lifecycle setup is a separate one-time step. Do not rerun `init.sh`
just to add backups on an existing VPS: it resets UFW. Use `setup.sh` directly.

## Daily commands

### Bash shortcut

From the repository root on either machine, install the `gps-db` alias for that
checkout and load it into the current Bash session. Run this as your regular
user on the laptop and as `admin` on the VPS.

```bash
bash projects/gps/backup/setup.sh --bash-alias
source ~/.bash_aliases
```

When `~/.bashrc` sources `~/.bash_aliases`, new terminals load it automatically.
The alias accepts the same arguments as `gps-db.sh` and works from any directory.

On the laptop:

```bash
# New production backup, then restore that exact backup locally
gps-db sync --fresh

# Existing backups, oldest completion first
gps-db list
gps-db restore --backup BACKUP_ID
gps-db restore --latest

# Optional explicit NEW local database name
gps-db restore --latest --database gps_restore_debug

# Returns nonzero if no successful backup exists or it is older than 26 hours
gps-db status

# Use a different private config file (option comes before the command)
gps-db --config /absolute/path/client.env list
```

`sync --fresh` uses SSH only to run `backup` and retrieve the exact ID. Downloads
come directly from R2. `restore`, `list` and `status` work even when the VPS is down.
SSH never disables host key verification. An interrupted SSH session can still
leave a completed remote backup; use `list` before creating another one.

On the VPS:

```bash
gps-db backup
gps-db retry-upload --backup BACKUP_ID
gps-db --config /home/admin/secrets/gps-backup.env status
```

## Limits, logs and failures

- Server state: `/home/admin/backups/gps/r2/`. Client state:
  `~/.local/state/gps-backup/` (or `$XDG_STATE_HOME/gps-backup`).
- Each run logs command, phase, ID, exit code and duration to `operations.log`.
  Logs rotate at 5 MiB, keeping one previous file; the daily job also uses journald.
  Credentials and table rows are not logged. PostgreSQL restore diagnostics go to
  a separate private `last-restore-error.log`, which can contain data from an error.
- Failed uploads keep encrypted files under `r2/pending/`. The next backup expires
  files older than `PENDING_RETENTION_DAYS=3`. Partial dumps are never published.
- `MAX_PENDING_MB=5120` bounds pending encrypted storage; a new dump is capped by
  the remaining allowance. Free space must cover that allowance **plus**
  `MIN_FREE_MB=1024`. A full quota stops new backups instead of silently deleting
  recent failures. Successful uploads remove their local encrypted files.
- `DUMP_TIMEOUT_SECONDS=3600` runs inside PostgreSQL's container; lock waits are
  bounded too. Transfers have timeouts and up to three SDK attempts. A quota,
  timeout, dump or encryption failure propagates through `pipefail`.
- Local restore needs space for both the encrypted file and decrypted compressed
  dump, **plus the restored database in Docker storage**. Database storage size is
  not predictable from compression; a restore disk-full error aborts the SQL
  transaction. Temporary plaintext is removed on normal exit/error/signals;
  after SIGKILL/power loss, inspect and remove abandoned private `work.*` folders.
- `status` checks the newest manifest timestamp, not a full restore. Connect its
  exit code to your monitoring if external notifications are wanted. No messages
  or third-party notification service are configured by these scripts.
- The pre-deployment PostgreSQL dump reuses `gps_pg_dump` but remains a separate
  local, unencrypted deployment artifact with the existing Redis snapshot. It
  does not depend on R2 or the encryption key. R2 retention does not delete these
  legacy deployment backups or `latest-rollback.env`. The deployment rollback
  still restores an image, not the database.

Full dumps add database I/O and CPU load. Compression is moderate, dumps are not
parallel, and the shared lock avoids overlapping deployments. systemd's `Nice`
and I/O settings affect host-side work; they do not impose new limits on the
PostgreSQL process launched inside Docker.

R2 Standard currently includes 10 GB-month storage, 1 million Class A and
10 million Class B operations per month, with free direct egress. A 500 MB backup
retained for 14 days is roughly 7 GB before manual copies, expiration delay and
other account usage. Measure actual archive sizes; the script never shortens
retention or deletes backups just to stay within the free tier.

References: [R2 pricing](https://developers.cloudflare.com/r2/pricing/),
[lifecycle rules](https://developers.cloudflare.com/r2/buckets/object-lifecycles/),
[PostgreSQL pg_dump](https://www.postgresql.org/docs/17/app-pgdump.html).

## Tests

```bash
for script in projects/gps/backup/*.sh install/backup.sh; do
  bash -n "$script" || exit 1
done
shellcheck -x projects/gps/backup/*.sh install/backup.sh
python3 projects/gps/backup/tests/test_backup.py
```

The integration suite creates two uniquely named local PostGIS containers with
no network and no published ports, and removes only those containers/volumes
afterward. It requires a cached `postgis/postgis:17-master` image (override with
`GPS_TEST_POSTGIS_IMAGE`). It exercises real dump/compression/encryption/restore,
geometry and sequence preservation, existing-DB protection, corruption, wrong
keys, upload/SQL/dump failures, lock contention, compatibility, stale status and
retention merging. R2 and SSH are fakes: a real bucket upload/download and verified
SSH connection remain rollout checks, not something these local tests prove.

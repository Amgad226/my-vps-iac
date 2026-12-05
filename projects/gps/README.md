# GPS production operations

## Database backups and laptop sync

See [backup/README.md](backup/README.md) for daily encrypted PostgreSQL backups
to R2 and one-command production-to-local sync. The backup CLI and deployment
runner share the PostgreSQL dump function and an operation lock, preventing a
scheduled dump from overlapping deployment migrations. The daily system is
configured separately from the local pre-deployment PostgreSQL/Redis snapshots.

```bash
# Laptop: create a production snapshot and restore it into a new local database
bash projects/gps/backup/gps-db.sh sync --fresh

# Laptop: restore an existing snapshot without contacting the VPS
bash projects/gps/backup/gps-db.sh restore --latest
```

The GPS backend runs one responsibility per container. GitLab builds and pushes
`registry.gitlab.com/amgad226/gps-backend/backend:main`; production deployment is
started manually over SSH. GitLab never receives VPS credentials.

## Commands

Run from the IaC repository root on the VPS:

```bash
bash ./projects/gps/run_gps.sh status
bash ./projects/gps/run_gps.sh deploy
bash ./projects/gps/run_gps.sh logs
bash ./projects/gps/run_gps.sh logs telemetry-worker notification-worker
bash ./projects/gps/run_gps.sh rollback
```

`deploy` performs preflight validation, installs the env files from
`/home/admin/secrets`, creates a PostgreSQL dump and Redis snapshot under
`/home/admin/backups/gps`, tags the currently running backend image locally for
rollback, pulls `backend:main`, runs the one-shot bootstrap migration, starts the
split services, and waits for health checks. A backend failure triggers an
automatic rollback.

The application roles start and become healthy before the `gps-edge` Nginx
container is force-recreated. This is intentional: Nginx resolves Docker service
names at startup, so recreating the edge prevents it from retaining an old API
container IP after an image update. The final end-to-end `/health` probe retries
for up to two minutes and prints the edge logs if it still fails.

The first deployment can roll back to the legacy monolith through
`docker-compose.legacy.yml`. Later deployments roll back to the preceding split
image. The rollback image is local and must not be pruned until the release is
accepted.

## MQTT retirement

The deployment removes the obsolete `gps-mqtt-broker` container after the split
backend is healthy. After the release has been monitored and MQTT data is no
longer needed, remove its persistent volumes explicitly:

```bash
bash ./projects/gps/run_gps.sh cleanup-mqtt
```

This command is destructive and removes `backend_emqx_data` and
`backend_emqx_log`.

## First pull with the portfolio SQLite file

Older checkouts tracked `projects/portfolio/database.sqlite`. The production
copy contains runtime data and must be backed up before pulling the commit that
removes it from Git. Do not reset or overwrite the server copy. After the backup,
move the runtime file aside, pull with `--ff-only`, then restore the file at the
same path; it is now ignored by Git.

## Network exposure

- `127.0.0.1:3100` — host Nginx to `gps-edge` only.
- `0.0.0.0:5220` — public raw tracker TCP gateway.
- `127.0.0.1:5435` — PostgreSQL administration.
- `127.0.0.1:6381` — Redis administration.

Port `3100` must not have a public UFW rule. The deploy script removes the old
rule when passwordless sudo is available.

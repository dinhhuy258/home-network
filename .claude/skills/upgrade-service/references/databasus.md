# Databasus

Built from a release tag inside the container by `/root/build-databasus.sh <TAG>` (copy: `scripts/databasus-build.sh`), which replaces `/opt/databasus` with the new build. There is no package to install.

## Environment facts

| Item | Value |
|---|---|
| Guest | Incus container `databasus` on the Oracle host `incus` (Debian 13, arm64), unit `databasus`, port 4005 |
| Install | `/opt/databasus` (binary with the SQL migrations embedded, `ui/build/`, PostgreSQL client bundle under `assets/tools/arm/`); build source left in `/opt/databasus-src` |
| Config | `/etc/databasus.env` (mode 600): `ENV_MODE`, `DATABASUS_URL`, `DATABASE_DSN`, `APP_VERSION`, `DATABASUS_INSTALLATION`, `IS_DISABLE_ANONYMOUS_TELEMETRY`. Data in `/databasus-data`. `DATABASUS_INSTALLATION` must be `docker`: without it the binary starts in Desktop mode and exits with `cannot determine Desktop profile directory` |
| Database | PostgreSQL, DB `databasus` owned by role `databasus` on the Incus container `postgres` (`10.250.0.16`), same host. `DATABASE_DSN` is key=value form; read the host only with `grep -oE 'host=[^ ]+' /etc/databasus.env`, never a wider pattern |
| Omitted on purpose | The verification agent, the MySQL, MariaDB and MongoDB client tools and the embedded PostgreSQL server of the upstream image. Only PostgreSQL sources are backed up here. Databasus refuses to start when a client tool is missing, so the build script limits its startup check to the PostgreSQL tools |
| Storages | Synology (NAS type) only. Databasus refuses to start when a Google Drive or rclone storage exists |

Migrations run at every service start, so a rollback needs the DB dump, not only the snapshot.

## Check

```bash
incus exec databasus -- grep '^APP_VERSION=' /etc/databasus.env
```

`APP_VERSION` is the installed tag; `/api/v1/system/version` only echoes it and falls back to a hard-coded constant when unset. Locally:

```bash
gh release list -R databasus/databasus -L 5
gh release view <TAG> -R databasus/databasus --json body -q .body
gh api 'repos/databasus/databasus/contents/Dockerfile?ref=<TAG>' -H "Accept: application/vnd.github.raw" | grep -nE '^FROM|^ENV|go build|apt-get install|tools/'
```

The script takes the Go version from `go.mod`, so that pin follows upstream on its own. Anything else new in the Dockerfile since the installed tag (an `ENV` line, a runtime library in `apt-get install`, a tool directory under `assets/tools`, a build stage the backend needs, a Node major other than 24) means updating the script and its copy in `scripts/` before the build. A new `ENV` line belongs in `/etc/databasus.env`. The script stops if upstream changes the client tool list in `backend/internal/engines/bundles/requirements.go`; match the override in the script to the new file. Read the release notes for new required env vars and Postgres requirements.

## Rollback point

```bash
incus snapshot create databasus pre_databasus_<TAG>
incus exec postgres -- df -h /var/lib/postgresql
incus exec postgres -- su - postgres -c "pg_dump -Fc databasus -f /var/lib/postgresql/databasus-pre-<TAG>.dump && ls -lh /var/lib/postgresql/databasus-pre-<TAG>.dump"
```

The database is on the same Incus host; skip the `/etc/pve/lxc` lookup from the flow.

## Upgrade

### Resources

Record `limits.cpu` and `limits.memory` (normally `1` and `1GiB`), then:

```bash
incus config set databasus limits.memory=3GiB
incus config unset databasus limits.cpu
```

The build peaks at 2.8 GB and fails under 3 GiB.

### Build

If `scripts/databasus-build.sh` was changed in Check, push it to `/root/build-databasus.sh` in the container first. Then:

```bash
incus exec databasus -- systemctl reset-failed databasus-build 2>/dev/null
incus exec databasus -- systemd-run --unit=databasus-build -E HOME=/root \
  -p StandardOutput=truncate:/root/databasus-build.log -p StandardError=append:/root/databasus-build.log \
  /bin/bash /root/build-databasus.sh <TAG>
```

Poll every 60 s; about 13 minutes on 2 cores, longer when a new Go or Node version has to be downloaded. The service keeps running the old binary during the build. Confirm:

```bash
incus exec databasus -- grep -E '^Built Databasus|error' /root/databasus-build.log | tail -5
```

Expect `Built Databasus <TAG>` as the last line.

### Restart and verify

```bash
incus exec databasus -- sed -i 's/^APP_VERSION=.*/APP_VERSION=<TAG>/' /etc/databasus.env
incus exec databasus -- bash -c 'systemctl restart databasus && sleep 10 && systemctl is-active databasus && systemctl show databasus -p NRestarts && curl -s http://127.0.0.1:4005/api/v1/system/version && echo && curl -s -o /dev/null -w "ui %{http_code}\n" http://127.0.0.1:4005/ && journalctl -u databasus -n 40 --no-pager | cut -c1-200'
```

Expect `active`, `NRestarts=0`, the new tag, `ui 200`, `client tools verified` for every PostgreSQL version and `database migrations completed successfully`. Then `curl -sI https://backup.dinhhuy258.dev | head -1` from the Mac must return 200, and a manual backup of a small source such as `linkding` in the web UI must end as COMPLETED.

`databasus backup dump failed` with `server version mismatch` comes from the backup Databasus makes of its own database: it always uses `pg_dump` 17, and the Incus `postgres` server is newer. It does not affect the backups of the sources.

The PG version shown for a source is a saved value. It is refreshed when a backup of that source starts.

## Clean up

```bash
incus config set databasus limits.cpu=1 limits.memory=1GiB
incus exec databasus -- bash -c 'rm -rf /opt/databasus-src /root/databasus-build.log /root/.cache/go-build /root/.local/share/pnpm/store; df -h / | tail -1'
```

Keep `/root/go` (module cache), `/usr/local/go`, `/usr/local/node` and `/databasus-data`. No trim: the pool is a btrfs loop file.

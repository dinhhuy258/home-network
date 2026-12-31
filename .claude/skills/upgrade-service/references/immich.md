# Immich

Two parts on two machines: the server in a Proxmox LXC, and machine learning (ML) on a separate Oracle VM. Upgrade the server first, then ML to the same tag.

## Environment facts

| Item | Value |
|---|---|
| Server | Proxmox LXC `immich`, unit `immich-web` |
| ML | Oracle VM, unit `immich-ml` |
| Database | PostgreSQL with **pgvector**, not VectorChord. Host and name are in `DB_HOSTNAME` and `DB_DATABASE_NAME` of `/opt/immich/.env`; read them with `pct exec <ID> -- grep -e ^DB_HOSTNAME= -e ^DB_DATABASE_NAME= /opt/immich/.env` |

## Check

```bash
pct exec <ID> -- jq -r .version /opt/immich/app/package.json
pct exec <ID> -- cat /root/.immich_base_image
```

On the ML VM (see "Upgrade ML" for the pane), `grep -m1 '^version' /opt/immich-ml/machine-learning/pyproject.toml` prints the ML version. Stop only when both the server and ML are on the target release; if only ML lags, upgrade ML alone.

`scripts/immich-upgrade.sh` mirrors `update_script`, `fetch_prebuilt_libs` and `install_prebuilt_libs` of upstream community-scripts `ct/immich.sh`. Its header records the upstream commit it was last matched to. Locally, read the pinned release and Node major, then list upstream changes since that commit:

```bash
curl -fsSL https://raw.githubusercontent.com/community-scripts/ProxmoxVE/main/ct/immich.sh -o <scratch>/ct-immich.sh
grep -oE '(RELEASE="v|NODE_VERSION=")[^"]+' <scratch>/ct-immich.sh
gh api 'repos/community-scripts/ProxmoxVE/commits?path=ct/immich.sh&per_page=10' -q '.[] | "\(.sha[0:10]) \(.commit.committer.date[0:10]) \(.commit.message | split("\n")[0])"'
gh release list -R immich-app/immich -L 5
```

If commits newer than the recorded one exist, diff the upstream file between the recorded commit and `main`, and carry the changes over to `scripts/immich-upgrade.sh`: new build steps, a changed plugin path, new packages or changed mise settings. Then update the sync line in the script header.

Release notes to check for every version in between:
- removed env vars, in both the server and the ML `.env`
- the minimum Postgres version and pgvector support
- the minimum Python version of ML (`requires-python` in `machine-learning/pyproject.toml`)

## Upgrade

### Resources

```bash
pct set <ID> --memory 8192
```

Offer it before every build: the server build compiles a Rust addon. The clean-up sets the memory back to the recorded value once it is done.

### Copy the script into <ID>

Run locally from the repository root:

```bash
f=immich-upgrade.sh
tmux-relay send -w <win> -t <pane-id> "rm -f /tmp/$f.b64" </dev/null >/dev/null
base64 < .claude/skills/upgrade-service/scripts/$f | tr -d '\n' | fold -w 2000 |
  while read -r chunk || [[ -n $chunk ]]; do
    tmux-relay send -w <win> -t <pane-id> "printf %s '$chunk' >> /tmp/$f.b64" </dev/null >/dev/null
  done
md5 -r .claude/skills/upgrade-service/scripts/$f
```

Then on the host, decode, push into <ID>, remove the host copies and verify:

```bash
f=immich-upgrade.sh; base64 -d /tmp/$f.b64 > /tmp/$f && pct push <ID> /tmp/$f /root/$f --perms 0755 && rm -f /tmp/$f /tmp/$f.b64
pct exec <ID> -- bash -c 'md5sum /root/immich-upgrade.sh; bash -n /root/immich-upgrade.sh && echo syntax-ok'
```

The checksum in <ID> must match the local one.

### Prefetch (optional)

Downloads from overseas can be very slow on pve1. When they are, download the files on the Mac and put them in `/opt/immich-prefetch` in <ID> before the build. The script uses each file that is there and downloads the rest; the comment above `PREFETCH_DIR` in the script lists the accepted names.

### Build

```bash
pct exec <ID> -- systemd-run --unit=immich-upgrade -E HOME=/root \
  -E RELEASE=<TAG> -E NODE_MAJOR=<NODE_VERSION in ct/immich.sh> \
  -p StandardOutput=truncate:/root/immich-upgrade.log -p StandardError=append:/root/immich-upgrade.log \
  /root/immich-upgrade.sh
```

Poll every 90 s. Then:

```bash
pct exec <ID> -- bash -c 'grep -E "^=== " /root/immich-upgrade.log; tail -n 30 /root/immich-upgrade.log'
```

`immich-web` is down for ~8 min. The script downloads the images, the source, the Rust toolchain and the crates before it stops the service.

`UPGRADE TO <TAG> COMPLETE` in the log means success. A `FAILED (exit N) at line L` line means the script stopped; it also says whether `immich-web` is down. Fix the cause and re-run the same unit with the same RELEASE. The script skips images already recorded in `/root/.immich_base_image` and `/root/.immich_restic`, and regenerates `start.sh` if the wiped `app/` lost it. Delete a marker file to install its image again.

### Verify the server

```bash
pct exec <ID> -- bash -c 'systemctl is-active immich-web; curl -s http://127.0.0.1:2283/api/server/version; grep -E "migrations|listening|plugin|Machine learning" /var/log/immich/web.log | tail'
```

Expect all of:
- `Finished running migrations`
- `Immich Server is listening ... [<TAG>]`. The `[::1]` in that line is cosmetic; `ss -ltnp` shows `*:2283`.
- `Loaded plugin: immich-plugin-core@...`
- `Machine learning server became healthy (...)`

`permission denied to vacuum "pg_authid"` (and other `pg_*` catalogs) warnings are harmless: the Immich DB user is not a superuser.

Decode a few HEIC photos too. The health checks above pass even when a library behind `libheif` is too old, and then `immich-web` crashes with exit code 127 on every HEIC photo:

```bash
pct exec <ID> -- bash -c 'find /opt/immich/upload/upload /opt/immich/upload/library -iname "*.heic" -size +100k | head -n 3 | while read -r f; do /usr/local/bin/vips thumbnail "$f" /tmp/heic-test.jpg 300 && echo heic-ok; done; rm -f /tmp/heic-test.jpg; systemctl show immich-web -p NRestarts'
```

Expect three `heic-ok` lines and `NRestarts=0`. A `symbol lookup error` names the library to update.

### Upgrade ML (same tag, second pane)

Ask the user whether a pane SSH'd into the Oracle ML VM is ready. Once they confirm, invoke the `ssh-shell` skill again to select that pane. Run `systemctl cat immich-ml` there first; if the unit is missing, stop and tell the user. Commands there use `sudo`.

```bash
rm -rf /tmp/machine-learning && curl -fsSL https://github.com/immich-app/immich/archive/refs/tags/<TAG>.tar.gz | tar -xz -C /tmp --strip-components=1 immich-<VER>/machine-learning
sudo systemctl stop immich-ml
cd /opt/immich-ml/machine-learning && sudo rm -rf ann immich_ml scripts && sudo cp -a /tmp/machine-learning/. . && sudo chown -R immich:immich .
sudo -u immich env HOME=/opt/immich-ml VIRTUAL_ENV=/opt/immich-ml/machine-learning/ml-venv UV_HTTP_TIMEOUT=300 \
  /usr/local/bin/uv sync --extra cpu --no-dev --upgrade-package watchfiles --active --link-mode copy -n -p python3.13 --managed-python
sudo systemctl start immich-ml
```

`<VER>` is the tag without the leading `v`. `ml-venv` and `ml_start.sh` survive the copy. On the first start, ML prepares every preloaded model before it answers, which takes ~5 min. ML listens only on its Tailscale address. Wait for `pong`, then read the log:

```bash
curl -s http://$(tailscale ip -4):3003/ping; sudo tail -n 15 /var/log/immich-ml/ml.log
```

- Check the ML `.env` against the release notes. v3 removed `MACHINE_LEARNING_PRELOAD__CLIP` and `__FACIAL_RECOGNITION`; they are now `__CLIP__TEXTUAL`/`__CLIP__VISUAL` and `__FACIAL_RECOGNITION__DETECTION`/`__RECOGNITION`.
- Expect `Application startup complete`, then `Machine learning server became healthy` in the log of the Immich server.

## Clean up

```bash
pct exec <ID> -- rm -rf /opt/staging /root/immich-upgrade.sh /root/immich-upgrade.log /root/.local/share/pnpm/store /root/.cache /tmp/node-compile-cache /opt/immich-prefetch /root/.rust /root/.rustup /root/.cargo
pct fstrim <ID>
```

The Rust toolchain is only needed during the build; the script installs it again when it is missing.

On the Proxmox host, remove any copy leftovers with `rm -f /tmp/immich-*.sh /tmp/immich-*.sh.b64`. The copy loop removes them on success, but not when a push fails midway.

On the ML VM: `rm -rf /tmp/machine-learning`.

Keep in <ID>:
- `/root/.immich_base_image` and `/root/.immich_restic`: the installed image references.
- `/opt/binaryen-*` and the mise tools: the plugin build needs them.

## Notes

- Do not run upstream `ct/immich.sh` inside <ID>. It expects a `~/.immich` marker and an `immich-ml` unit, and it would try to install VectorChord into a non-existent local Postgres.

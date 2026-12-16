# Vaultwarden

## Environment facts

| Item | Value |
|---|---|
| Guest | Proxmox LXC `vaultwarden`, unit `vaultwarden` |
| Database | PostgreSQL. Host and name are in `DATABASE_URL` of `/opt/vaultwarden/.env`; read them with `pct exec <ID> -- sed -nE 's#.*@([^/]+)/([^?]+).*#host=\1 db=\2#p' /opt/vaultwarden/.env`, which masks the password |
| Rust | rustup in `/root/.cargo/bin`, not on PATH for `pct exec` |

## Check

```bash
pct exec <ID> -- /opt/vaultwarden/bin/vaultwarden --version
pct exec <ID> -- cat /opt/vaultwarden/web-vault/version.json
```

Stop only when both the binary and the web-vault are on the latest release; if only the web-vault lags, skip the build and install the web-vault alone.

Locally:

```bash
gh release list -R dani-garcia/vaultwarden -L 3
gh release list -R dani-garcia/bw_web_builds -L 3
gh api 'repos/dani-garcia/vaultwarden/contents/rust-toolchain.toml?ref=<TAG>' -H "Accept: application/vnd.github.raw"
gh release view <WV_TAG> -R dani-garcia/bw_web_builds --json assets -q '.assets[].name'
```

The toolchain file tells you which Rust version the build will download, and therefore which older pinned toolchains the clean-up can remove. The asset list confirms the web-vault file name. Read the release notes for client-compatibility notes ("required for clients vX+").

## Upgrade

### Resources (optional)

```bash
pct set <ID> --cores 4 --memory 6144
```

Offer it, do not require it. The extra resources only speed up the build, and the clean-up sets them back to the recorded values once it is done.

### Build

Fetch the source first:

```bash
pct exec <ID> -- bash -c 'rm -rf /tmp/vaultwarden-src && mkdir -p /tmp/vaultwarden-src && curl -fsSL https://github.com/dani-garcia/vaultwarden/archive/refs/tags/<TAG>.tar.gz | tar xz --strip-components=1 -C /tmp/vaultwarden-src'
```

```bash
pct exec <ID> -- systemd-run --unit=vw-build --working-directory=/tmp/vaultwarden-src \
  -p StandardOutput=truncate:/tmp/vw-build.log -p StandardError=append:/tmp/vw-build.log \
  -E PATH=/root/.cargo/bin:/usr/local/bin:/usr/bin:/bin -E HOME=/root -E VW_VERSION=<TAG> \
  -E CARGO_PROFILE_RELEASE_LTO=false -E CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16 \
  /root/.cargo/bin/cargo build --features postgresql --release
```

Build with **`--features postgresql` only**; this install uses only PostgreSQL.

Poll every 60 s. Then:

```bash
pct exec <ID> -- bash -c 'grep -E "^error|Finished" /tmp/vw-build.log | tail -5; /tmp/vaultwarden-src/target/release/vaultwarden --version'
```

Between 6 and 25 minutes with 4 cores, plus the toolchain download on a new Rust version.

### Download the web-vault

Download and verify the archive while the old version still runs, because GitHub can be slow (about 60 KB/s for a 42 MB file).

```bash
pct exec <ID> -- systemd-run --unit=vw-dl --working-directory=/tmp \
  -p StandardOutput=truncate:/tmp/vw-dl.log -p StandardError=append:/tmp/vw-dl.log \
  /usr/bin/curl -fsSL -C - --retry 10 --retry-all-errors --speed-limit 5000 --speed-time 30 \
  -o /tmp/bw_web_<WV_TAG>.tar.gz https://github.com/dani-garcia/bw_web_builds/releases/download/<WV_TAG>/bw_web_<WV_TAG>.tar.gz
```

Poll `vw-dl` every 15 s. Then:

```bash
pct exec <ID> -- bash -c 'cd /tmp && curl -fsSL https://github.com/dani-garcia/bw_web_builds/releases/download/<WV_TAG>/sha256sums.txt | grep -E "bw_web_<WV_TAG>.tar.gz$" | sha256sum -c - && tar tzf bw_web_<WV_TAG>.tar.gz >/dev/null && echo archive-ok'
```

Continue only when it prints `archive-ok`; the next step stops the service.

### Install binary and web-vault, then verify

```bash
pct exec <ID> -- bash -c 'cd /tmp && systemctl stop vaultwarden && cp /tmp/vaultwarden-src/target/release/vaultwarden /opt/vaultwarden/bin/vaultwarden && chown vaultwarden:vaultwarden /opt/vaultwarden/bin/vaultwarden && rm -rf /opt/vaultwarden/web-vault && mkdir -p /opt/vaultwarden/web-vault && tar xzf bw_web_<WV_TAG>.tar.gz --strip-components=1 -C /opt/vaultwarden/web-vault && chown -R root:root /opt/vaultwarden/web-vault && rm bw_web_<WV_TAG>.tar.gz && systemctl start vaultwarden && sleep 5 && systemctl is-active vaultwarden && /opt/vaultwarden/bin/vaultwarden --version && cat /opt/vaultwarden/web-vault/version.json && journalctl -u vaultwarden -n 20 --no-pager'
```

Expect `Rocket has launched from http://0.0.0.0:8000` in the log. Then:

```bash
pct exec <ID> -- bash -c 'curl -s http://127.0.0.1:8000/api/config | grep -oE "\"version\":[^,}]*" | head -1; curl -s -o /dev/null -w "web %{http_code}\n" http://127.0.0.1:8000/'
```

`/api/config` reports the emulated Bitwarden server version (the "Server: Vaultwarden X" line in client error reports), not the Vaultwarden release number.

## Clean up

```bash
pct exec <ID> -- rm -rf /tmp/vaultwarden-src /tmp/vw-build.log /tmp/vw-dl.log
pct exec <ID> -- rmdir /tmp/data    # empty directory that `vaultwarden --version` creates in its working directory
pct exec <ID> -- /root/.cargo/bin/rustup toolchain list
pct exec <ID> -- /root/.cargo/bin/rustup toolchain uninstall <old pinned versions>
pct fstrim <ID>
```

Keep `stable` (rustup default) and the toolchain the current release pins; remove older pinned ones.

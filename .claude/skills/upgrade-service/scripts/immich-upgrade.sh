#!/usr/bin/env bash
# Upgrade the native Immich install to RELEASE, following the update_script of
# community-scripts ct/immich.sh. Postgres, Redis and ML are external, so the
# VectorChord and machine-learning steps are left out. Maintenance mode is skipped:
# the server has a single user, so stopping immich-web is enough.
# The image-processing libraries and the restic binaries come prebuilt from the
# images that the Dockerfile of RELEASE pins. Upstream compiles restic with Go instead.
# These images, the source and the packages are fetched before immich-web stops.
# Upstream sync: community-scripts ProxmoxVE ct/immich.sh @ 5cb93b1912 (2026-12-19).
# Update this line whenever the script is re-matched against upstream.
set -Eeuo pipefail

: "${RELEASE:?set RELEASE to the Immich tag, e.g. v4.0.0}"
: "${NODE_MAJOR:?set NODE_MAJOR to the NODE_VERSION in ct/immich.sh, e.g. 26}"
INSTALL_DIR=/opt/immich
UPLOAD_DIR=$INSTALL_DIR/upload
SRC_DIR=$INSTALL_DIR/source
APP_DIR=$INSTALL_DIR/app
PLUGIN_DIR=$APP_DIR/plugins/immich-plugin-core
GEO_DIR=$INSTALL_DIR/geodata
# On disk on purpose: /tmp is a tmpfs, and the unpacked base image would fill the RAM
STAGING_DIR=/opt/staging/immich-upgrade
# Optional files downloaded elsewhere when the connection is slow; each one is used if it is there:
# base-oci, restic-oci and restic-proxy-oci (OCI layouts tagged "img"), *.deb,
# rust-<version>-x86_64-unknown-linux-gnu.tar.xz and cargo-home.tgz (registry and git/db of CARGO_HOME)
PREFETCH_DIR=/opt/immich-prefetch
BASE_MARKER=/root/.immich_base_image
RESTIC_MARKER=/root/.immich_restic
export DEBIAN_FRONTEND=noninteractive

WEB_STATE="was not stopped by this run"
trap 'echo "=== $(date +%T) FAILED (exit $?) at line $LINENO. immich-web $WEB_STATE; re-running with the same RELEASE is safe ==="' ERR

# Print the first pinned reference to image $1 in the server Dockerfile
image_ref() {
  grep -oE "$1:[^ ]+@sha256:[0-9a-f]+" "$SRC_DIR"/server/Dockerfile | head -n1
}

# Unpack image $1 into $STAGING_DIR/$2/rootfs
unpack_image() {
  # skopeo refuses a reference with both a tag and a digest; the digest is the pin
  if [[ -d "$PREFETCH_DIR/$2-oci" ]]; then
    cp -a "$PREFETCH_DIR/$2-oci" "$STAGING_DIR/$2-oci"
  else
    skopeo copy --retry-times 3 --override-os linux --override-arch amd64 \
      "docker://${1%%:*}@${1#*@}" "oci:$STAGING_DIR/$2-oci:img"
  fi
  umoci unpack --rootless --image "$STAGING_DIR/$2-oci:img" "$STAGING_DIR/$2"
  rm -rf "${STAGING_DIR:?}/$2-oci"
}

echo "=== $(date +%T) Preparing packages ==="
rm -rf "$STAGING_DIR"
mkdir -p "$STAGING_DIR"
sed -i "s|deb.nodesource.com/node_[0-9]*\.x|deb.nodesource.com/node_${NODE_MAJOR}.x|" /etc/apt/sources.list.d/nodesource.sources
apt-get update
# The prebuilt libraries link against the -dev packages; pigz compresses database backups;
# nasm assembles the AV1 decoder of the Rust addon
apt-get install -y liblcms2-dev libjpeg62-turbo-dev libspng-dev libexif-dev libopenjp2-7-dev libaom-dev libde265-dev pigz nasm mise
apt-get install -y --no-install-recommends skopeo umoci
if compgen -G "$PREFETCH_DIR/*.deb" >/dev/null; then
  cp "$PREFETCH_DIR"/*.deb /var/cache/apt/archives/
fi
apt-get install -y --download-only nodejs jellyfin-ffmpeg8

echo "=== $(date +%T) Fetching Immich $RELEASE ==="
rm -rf "${SRC_DIR:?}"
mkdir -p "$SRC_DIR"
curl -fsSL --retry 3 "https://github.com/immich-app/immich/archive/refs/tags/${RELEASE}.tar.gz" |
  tar -xz --strip-components=1 -C "$SRC_DIR"
BASE_REF="$(image_ref ghcr.io/immich-app/base-server-dev)"
RESTIC_REF="$(image_ref ghcr.io/futo-org/restic)"
RESTIC_PROXY_REF="$(image_ref ghcr.io/futo-org/backups/restic-proxy)"

if [[ "$(cat "$BASE_MARKER" 2>/dev/null)" != "$BASE_REF" ]]; then
  echo "=== $(date +%T) Fetching prebuilt libraries ==="
  unpack_image "$BASE_REF" base
fi

if [[ "$(cat "$RESTIC_MARKER" 2>/dev/null)" != "$RESTIC_REF $RESTIC_PROXY_REF" || ! -x /usr/local/bin/restic || ! -x /usr/local/bin/restic-proxy ]]; then
  echo "=== $(date +%T) Installing restic for FUTO Backups ==="
  unpack_image "$RESTIC_REF" restic
  unpack_image "$RESTIC_PROXY_REF" restic-proxy
  "$STAGING_DIR"/restic/rootfs/usr/bin/restic version
  install -m 0755 "$STAGING_DIR"/restic/rootfs/usr/bin/restic /usr/local/bin/restic
  install -m 0755 "$STAGING_DIR"/restic-proxy/rootfs/usr/local/bin/restic-proxy /usr/local/bin/restic-proxy
  echo "$RESTIC_REF $RESTIC_PROXY_REF" >"$RESTIC_MARKER"
fi

RUST_VERSION="$(grep -oP '^rust = \{ version = "\K[^"]+' "$SRC_DIR"/mise.toml)"
echo "=== $(date +%T) Installing Rust $RUST_VERSION ==="
export PATH="/root/.cargo/bin:/root/.rust/bin:$PATH"
RUST_TARBALL="$PREFETCH_DIR/rust-$RUST_VERSION-x86_64-unknown-linux-gnu.tar.xz"
if [[ -f "$RUST_TARBALL" ]]; then
  mkdir -p "$STAGING_DIR"/rust
  tar -xJf "$RUST_TARBALL" --strip-components=1 -C "$STAGING_DIR"/rust
  "$STAGING_DIR"/rust/install.sh --prefix=/root/.rust --disable-ldconfig \
    --components=rustc,cargo,rust-std-x86_64-unknown-linux-gnu
  rm -rf "$STAGING_DIR"/rust
elif command -v rustup >/dev/null 2>&1; then
  rustup toolchain install "$RUST_VERSION" --profile minimal
  rustup default "$RUST_VERSION"
else
  curl -fsSL --retry 3 https://sh.rustup.rs | sh -s -- -y --no-modify-path --profile minimal --default-toolchain "$RUST_VERSION"
fi
[[ "$(cargo --version)" == "cargo $RUST_VERSION "* ]]

# Fetch the crates and the plugin tools now, so a slow connection does not extend the downtime
echo "=== $(date +%T) Fetching crates and plugin tools ==="
if [[ -f "$PREFETCH_DIR"/cargo-home.tgz ]]; then
  mkdir -p /root/.cargo
  tar -xzf "$PREFETCH_DIR"/cargo-home.tgz --no-same-owner -C /root/.cargo
fi
export CARGO_NET_RETRY=10
(cd "$SRC_DIR"/native && cargo fetch --locked)
MISE_TRUSTED_CONFIG_PATHS="$SRC_DIR"/mise.toml
MISE_DISABLE_TOOLS=github:jellyfin/jellyfin-ffmpeg,java,terragrunt,opentofu,restic,rust,npm:@openapitools/openapi-generator-cli,npm:oazapfts
MISE_LOCKFILE_MODE=merge
MISE_LOCKFILE_PLATFORMS=linux-x64
export MISE_TRUSTED_CONFIG_PATHS MISE_DISABLE_TOOLS MISE_LOCKFILE_MODE MISE_LOCKFILE_PLATFORMS
(cd "$SRC_DIR" && mise install) || echo "mise prefetch failed, the plugin step tries again"

echo "=== $(date +%T) Stopping immich-web ==="
systemctl stop immich-web
WEB_STATE="stays stopped"

echo "=== $(date +%T) Installing Node $NODE_MAJOR ==="
apt-get install -y nodejs
[[ "$(node -p 'process.versions.node.split(".")[0]')" == "$NODE_MAJOR" ]]
# Node 25 and later do not ship corepack
npm install -g --force corepack@latest
corepack enable pnpm

if [[ -d "$STAGING_DIR"/base ]]; then
  echo "=== $(date +%T) Installing prebuilt libraries ==="
  # Leave out the node runtime, global node modules and ffmpeg of the base image
  tar -C "$STAGING_DIR"/base/rootfs/usr/local \
    --exclude=./bin/node --exclude=./bin/npm --exclude=./bin/npx --exclude=./bin/corepack \
    --exclude=./bin/ffmpeg --exclude=./bin/ffprobe \
    --exclude=./lib/node_modules --exclude=./include/node \
    -cf - . | tar -C /usr/local --no-same-owner -xf -
  ldconfig /usr/local/lib
  vips --version
  pkg-config --exists vips
  echo "$BASE_REF" >"$BASE_MARKER"
  # Leftovers of libraries compiled in the container
  rm -rf /opt/staging/base-images /opt/staging/image-source /root/.immich_library_revisions
fi
rm -rf "$STAGING_DIR"
apt-get install -y jellyfin-ffmpeg8
/usr/bin/ffmpeg -version | sed -n 1p

echo "=== $(date +%T) Preparing the app directory ==="
# Keep start.sh across the wipe of APP_DIR. A previous interrupted run leaves APP_DIR
# empty, so regenerate the file when it is missing (mirrors upstream).
if grep -qs "set -a" "$APP_DIR"/bin/start.sh && grep -qs "warnings" "$APP_DIR"/bin/start.sh; then
  cp "$APP_DIR"/bin/start.sh "$INSTALL_DIR"
elif [[ ! -f "$INSTALL_DIR"/start.sh ]]; then
  cat <<EOF >"$INSTALL_DIR"/start.sh
#!/usr/bin/env bash

set -a
. ${INSTALL_DIR}/.env
set +a

/usr/bin/node --no-warnings ${APP_DIR}/dist/main.js "\$@"
EOF
  chmod +x "$INSTALL_DIR"/start.sh
fi
(
  shopt -s dotglob
  rm -rf "${APP_DIR:?}"/*
)

PNPM_VERSION="$(jq -r '.packageManager | split("@")[1] | split("+")[0]' "$SRC_DIR"/package.json)"
export COREPACK_ENABLE_DOWNLOAD_PROMPT=0
export CI=1
corepack prepare "pnpm@${PNPM_VERSION}" --activate
export PATH="/root/.local/share/pnpm/bin:$PATH"
pnpm config set --global dangerouslyAllowAllBuilds true

echo "=== $(date +%T) [1/3] Server build ==="
cd "$SRC_DIR"/server
pnpm --filter @immich/native-core --filter @immich/sdk --filter @immich/plugin-sdk --filter immich install --frozen-lockfile
# Immich 4 decodes and resizes images in its own Rust addon, linked against the prebuilt libvips
pnpm --filter @immich/native-core build
rm -rf "$SRC_DIR"/native/target /root/.cargo/registry /root/.cargo/git
echo "=== $(date +%T) Rust addon built ==="
pnpm --filter @immich/sdk --filter @immich/plugin-sdk --filter immich build
pnpm --filter immich --prod --no-optional deploy "$APP_DIR"

cp "$APP_DIR"/package.json "$APP_DIR"/bin
sed -i "s|^start|${APP_DIR}/bin/start|" "$APP_DIR"/bin/immich-admin

echo "=== $(date +%T) [2/3] Web + CLI build ==="
cd "$SRC_DIR"
echo "packageImportMethod: hardlink" >>./pnpm-workspace.yaml
pnpm --filter @immich/sdk --filter immich-web --filter @immich/cli install --frozen-lockfile
pnpm --filter @immich/sdk --filter immich-web --filter @immich/cli build
pnpm --filter @immich/cli --prod --no-optional deploy "$APP_DIR"/cli
cp -a web/build "$APP_DIR"/www
cp LICENSE "$APP_DIR"
mv "$INSTALL_DIR"/start.sh "$APP_DIR"/bin

echo "=== $(date +%T) [3/3] Plugins ==="
cd "$SRC_DIR"
mise_ok=0
for i in 1 2 3; do
  mise install && {
    mise_ok=1
    break
  }
  echo "mise install failed (attempt $i/3) - retrying"
  sleep 5
done
[[ "$mise_ok" -eq 1 ]] || { echo "=== $(date +%T) mise install failed 3 times ==="; false; }
export PATH="$(mise bin-paths 2>/dev/null | tr '\n' ':')$PATH"
if ! command -v extism-js >/dev/null 2>&1; then
  EXTISM_VERSION="$(grep -oP '"github:extism/js-pdk"\s*=\s*"\K[^"]+' "$SRC_DIR"/mise.toml)"
  curl -fsSL --retry 3 -o /tmp/extism-js.gz "https://github.com/extism/js-pdk/releases/download/${EXTISM_VERSION}/extism-js-x86_64-linux-${EXTISM_VERSION}.gz"
  gunzip -f /tmp/extism-js.gz
  install -m 0755 /tmp/extism-js /usr/local/bin/extism-js
  rm -f /tmp/extism-js
fi
if ! command -v wasm-merge >/dev/null 2>&1; then
  BINARYEN_VERSION="$(grep -oiP 'binaryen"\s*=\s*"\Kversion_[0-9]+' "$SRC_DIR"/mise.toml | head -n1)"
  [[ -z "$BINARYEN_VERSION" ]] && BINARYEN_VERSION="version_124"
  curl -fsSL --retry 3 -o /tmp/binaryen.tar.gz "https://github.com/WebAssembly/binaryen/releases/download/${BINARYEN_VERSION}/binaryen-${BINARYEN_VERSION}-x86_64-linux.tar.gz"
  tar -xzf /tmp/binaryen.tar.gz -C /opt
  rm -f /tmp/binaryen.tar.gz
  export PATH="/opt/binaryen-${BINARYEN_VERSION}/bin:$PATH"
fi
mise exec -- pnpm --filter @immich/sdk --filter @immich/plugin-sdk --filter @immich/plugin-core install --frozen-lockfile
mise exec -- pnpm --filter @immich/sdk --filter @immich/plugin-sdk --filter @immich/plugin-core build
mkdir -p "$PLUGIN_DIR"
cp -r ./packages/plugin-core/dist "$PLUGIN_DIR"/dist
cp ./packages/plugin-core/manifest.json "$PLUGIN_DIR"

echo "=== $(date +%T) Finalizing ==="
ln -sf "$APP_DIR"/resources "$INSTALL_DIR"
cd "$APP_DIR"
# grep exits 1 when nothing matches; under pipefail that must not abort the upgrade
grep -rl /usr/src . | xargs -r -n1 sed -i "s|\/usr/src|$INSTALL_DIR|g" || true
grep -rlE "'/build'" . | xargs -r -n1 sed -i "s|'/build'|'$APP_DIR'|g" || true
[[ -f "$GEO_DIR/countryInfo.txt" ]] || curl -fsSL --retry 3 -o "$GEO_DIR/countryInfo.txt" "https://download.geonames.org/export/dump/countryInfo.txt"
ln -s "$UPLOAD_DIR" "$APP_DIR"/upload
ln -sfn "$GEO_DIR" "$APP_DIR"/geodata
ln -sf "$APP_DIR"/cli/bin/immich /usr/bin/immich
ln -sf "$APP_DIR"/bin/immich-admin /usr/bin/immich-admin

# Upload dir is an NFS bind mount; leave its contents alone
chown immich:immich "$INSTALL_DIR"
find "$INSTALL_DIR" -maxdepth 1 -mindepth 1 ! -name upload -exec chown -R immich:immich {} +
chown immich:immich "$UPLOAD_DIR" 2>/dev/null || true

echo "=== $(date +%T) Starting immich-web ==="
systemctl start immich-web
echo "=== $(date +%T) UPGRADE TO $RELEASE COMPLETE ==="

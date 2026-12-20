#!/usr/bin/env bash
set -euo pipefail

# Build reproducible Linux artifacts (Flatpak + tar.xz + SHA256SUMS) directly
# from an official cake-tech/cake_wallet release tag.
#
# Usage:
#   ./scripts/build-linux.sh <tag> [out_dir]
#
# Optional environment variables:
#   UPSTREAM_REPO           Git URL of official upstream (default: https://github.com/cake-tech/cake_wallet.git)
#   WORK_DIR                Working checkout directory (default: $PWD/src)
#   PRUNE_DOCKER            If "true", remove extracted deps image before pulling Flutter builder (recommended on CI)
#   CAKE_BUILD_SECRETS_JSON Optional JSON object with persistent build salts/keys so upgrades stay compatible across releases

TAG="${1:?Usage: $0 <tag> [out_dir]}"
OUT_DIR="$(mkdir -p "${2:-$PWD/dist}" && cd "${2:-$PWD/dist}" && pwd)"
UPSTREAM_REPO="${UPSTREAM_REPO:-https://github.com/cake-tech/cake_wallet.git}"
WORK_DIR="${WORK_DIR:-$PWD/src}"
PRUNE_DOCKER="${PRUNE_DOCKER:-false}"
HOST_UID="$(id -u)"
HOST_GID="$(id -g)"

log() {
  echo ""
  echo "================================================================"
  echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] $*"
  echo "================================================================"
}

log "1/6 Cloning official upstream tag ${TAG} from ${UPSTREAM_REPO}"
rm -rf "$WORK_DIR"
git clone --depth 1 --branch "$TAG" "$UPSTREAM_REPO" "$WORK_DIR"
UPSTREAM_COMMIT="$(git -C "$WORK_DIR" rev-parse HEAD)"
echo "Upstream tag    : ${TAG}"
echo "Upstream commit : ${UPSTREAM_COMMIT}"

# Detect the official Cake Wallet Docker builder image dynamically from upstream
BUILDER_IMAGE=""
if [[ -f "$WORK_DIR/scripts/linux/docker/Dockerfile.base" ]]; then
  BUILDER_IMAGE="$(grep -Eo 'ghcr\.io/cake-tech/cake_wallet:[^[:space:]]+' "$WORK_DIR/scripts/linux/docker/Dockerfile.base" | head -n 1 || true)"
fi
if [[ -z "$BUILDER_IMAGE" && -f "$WORK_DIR/scripts/linux/build_cake_release.sh" ]]; then
  BUILDER_IMAGE="$(grep -Eo 'ghcr\.io/cake-tech/cake_wallet:[^[:space:]"]+' "$WORK_DIR/scripts/linux/build_cake_release.sh" | head -n 1 || true)"
fi
if [[ -z "$BUILDER_IMAGE" && -f "$WORK_DIR/docs/builds/LINUX.md" ]]; then
  BUILDER_IMAGE="$(grep -Eo 'ghcr\.io/cake-tech/cake_wallet:[^[:space:]`]+' "$WORK_DIR/docs/builds/LINUX.md" | head -n 1 || true)"
fi
if [[ -z "$BUILDER_IMAGE" ]]; then
  echo "ERROR: Could not detect official Docker builder image from upstream repository." >&2
  exit 1
fi
echo "Builder image   : ${BUILDER_IMAGE}"

log "2/6 Extracting prebuilt Linux native dependencies from GHCR"
DEPS_IMAGE_USED="built-from-source"
if [[ -x "$WORK_DIR/scripts/linux/docker/build.sh" ]]; then
  set +e
  CW_DOCKER_REGISTRY="ghcr.io/cake-tech/cake_wallet" \
  CW_DOCKER_USE_CLOUD="true" \
    "$WORK_DIR/scripts/linux/docker/build.sh" --extract
  EXTRACT_RC=$?
  set -e

  if [[ $EXTRACT_RC -eq 0 ]]; then
    DEPS_IMAGE_USED="$(cat /tmp/cakewallet_docker 2>/dev/null || echo 'ghcr-prebuilt')"
    echo "Extracted official prebuilt native dependencies: ${DEPS_IMAGE_USED}"
  else
    echo "Prebuilt final image not found on GHCR for ${TAG}; falling back to local build (no push)."
    CW_DOCKER_REGISTRY="ghcr.io/cake-tech/cake_wallet" \
    CW_DOCKER_USE_CLOUD="" \
      "$WORK_DIR/scripts/linux/docker/build.sh"
    DEPS_IMAGE_USED="local-fallback"
  fi

  if [[ "$PRUNE_DOCKER" == "true" ]]; then
    echo "Reclaiming Docker disk space after extracting native dependencies..."
    if [[ -f /tmp/cakewallet_docker ]]; then
      docker rmi -f "$(cat /tmp/cakewallet_docker)" >/dev/null 2>&1 || true
    fi
    docker image prune -af >/dev/null 2>&1 || true
    docker builder prune -af >/dev/null 2>&1 || true
    df -h /
  fi
else
  echo "ERROR: scripts/linux/docker/build.sh not found in upstream tag ${TAG}." >&2
  exit 1
fi

log "3/6 Applying minimal Linux desktop & Flatpak packaging fixes"
# 1) Add StartupWMClass=cake_wallet so KDE Plasma / GNOME docks match the running window to its icon
DESKTOP_FILE="$WORK_DIR/linux/com.cakewallet.CakeWallet.desktop"
if [[ -f "$DESKTOP_FILE" ]]; then
  if ! grep -q '^StartupWMClass=' "$DESKTOP_FILE"; then
    echo "StartupWMClass=cake_wallet" >> "$DESKTOP_FILE"
    echo "Patched ${DESKTOP_FILE}: added StartupWMClass=cake_wallet"
  fi
fi

# 2) Fix libwarp_api_ffi.so (Zcash) runtime linkage on org.freedesktop.Platform (libbz2.so.1.0 -> libbz2.so.1)
FLATPAK_MANIFEST="$WORK_DIR/com.cakewallet.CakeWallet.yml"
if [[ -f "$FLATPAK_MANIFEST" ]]; then
  python3 - "$FLATPAK_MANIFEST" << 'PYEOF'
import sys
from pathlib import Path

p = Path(sys.argv[1])
text = p.read_text(encoding="utf-8")
marker = "libbz2.so.1.0"
if marker not in text:
    needle = '      - "ln -s /app/cake_wallet/cake_wallet /app/bin/cake_wallet"'
    addition = (
        needle
        + '\n      - "mkdir -p /app/lib"'
        + '\n      - "if [ ! -e /usr/lib/x86_64-linux-gnu/libbz2.so.1.0 ] && [ -e /usr/lib/x86_64-linux-gnu/libbz2.so.1 ]; then ln -sf /usr/lib/x86_64-linux-gnu/libbz2.so.1 /app/lib/libbz2.so.1.0; fi"'
    )
    if needle in text:
        text = text.replace(needle, addition, 1)
    else:
        text = text.replace(
            "    build-commands:\n",
            "    build-commands:\n"
            '      - "mkdir -p /app/lib"\n'
            '      - "if [ ! -e /usr/lib/x86_64-linux-gnu/libbz2.so.1.0 ] && [ -e /usr/lib/x86_64-linux-gnu/libbz2.so.1 ]; then ln -sf /usr/lib/x86_64-linux-gnu/libbz2.so.1 /app/lib/libbz2.so.1.0; fi"\n',
            1,
        )
    p.write_text(text, encoding="utf-8")
    print(f"Patched {p}: added libbz2.so.1.0 compatibility symlink for Zcash")
else:
    print(f"{p} already handles libbz2.so.1.0")
PYEOF
fi

log "4/6 Pulling official Cake Wallet builder image (${BUILDER_IMAGE})"
docker pull "$BUILDER_IMAGE"
df -h / || true

log "5/6 Building Flutter release, Flatpak bundle, tar.xz archive, and verifying sandbox linkage"
# Pass persistent build salts via temp file mounted read-only (never echoed to stdout/logs)
SECRETS_TMP="$(mktemp)"
chmod 600 "$SECRETS_TMP"
trap 'rm -f "$SECRETS_TMP"' EXIT
if [[ -n "${CAKE_BUILD_SECRETS_JSON:-}" ]]; then
  printf '%s' "$CAKE_BUILD_SECRETS_JSON" > "$SECRETS_TMP"
else
  printf '{}' > "$SECRETS_TMP"
fi

docker run --rm -i --privileged \
  -e "TAG=${TAG}" \
  -e "OUT_DIR=${OUT_DIR}" \
  -e "HOST_UID=${HOST_UID}" \
  -e "HOST_GID=${HOST_GID}" \
  -e "GITHUB_TOKEN=${GITHUB_TOKEN:-}" \
  -v "$WORK_DIR:$WORK_DIR" \
  -v "$OUT_DIR:$OUT_DIR" \
  -v "$SECRETS_TMP:/run/cake-build-secrets.json:ro" \
  -w "$WORK_DIR" \
  "$BUILDER_IMAGE" bash -e << 'CONTAINER_EOF'
set -euo pipefail
export GIT_TERMINAL_PROMPT=0
git config --global --add safe.directory '*'
git config --global http.lowSpeedLimit 1000
git config --global http.lowSpeedTime 60
git config --global http.postBuffer 524288000
if [[ -n "${GITHUB_TOKEN:-}" ]]; then
  set +x
  git config --global url."https://x-access-token:${GITHUB_TOKEN}@github.com/".insteadOf "https://github.com/"
fi
if [[ -x ./scripts/patch_git_sources.sh ]]; then
  echo "=== Running upstream scripts/patch_git_sources.sh ==="
  ./scripts/patch_git_sources.sh
fi

cw_pub_get() {
  if flutter pub get --offline; then
    return 0
  fi
  local attempt
  for attempt in 1 2 3; do
    echo "Online flutter pub get fallback (attempt ${attempt}/3)..."
    if flutter pub get; then
      return 0
    fi
    sleep 5
  done
  return 1
}
export -f cw_pub_get

echo "=== Configuring Cake Wallet for Linux ==="
pushd scripts/linux
  set +u
  source ./app_env.sh cakewallet
  set -u
  sed -i 's/flutter pub get/cw_pub_get/g' ./app_config.sh
  ./app_config.sh
popd

echo "=== Installing Flutter dependencies ==="
cw_pub_get

echo "=== Generating secrets config ==="
set +x
SECRET_ARGS=(--force)
if [[ -s /run/cake-build-secrets.json ]]; then
  mapfile -t EXTRA_ARGS < <(python3 - << 'PYSECRETS'
import json, sys

with open("/run/cake-build-secrets.json", "r", encoding="utf-8") as f:
    data = json.load(f)

if not data:
    sys.exit(0)

expected = {
    "salt": 32,
    "keychain_salt": 24,
    "key": 32,
    "wallet_salt": 8,
    "short_key": 24,
    "backup_salt": 16,
    "backup_keychain_salt": 24,
    "wallet_group_salt": 32,
}

for k, length in expected.items():
    v = data.get(k, "")
    if not isinstance(v, str) or len(v) != length:
        raise SystemExit(f"ERROR: Secret '{k}' must be a {length}-character string (got length {len(str(v))})")
    print(f"{k}={v}")
PYSECRETS
  )
  if (( ${#EXTRA_ARGS[@]} > 0 )); then
    echo "Using persistent build keyset from repository secrets (${#EXTRA_ARGS[@]} keys validated)."
    SECRET_ARGS+=("${EXTRA_ARGS[@]}")
  else
    echo "No persistent build keyset provided; generating fresh local build salts."
  fi
fi
dart run tool/generate_new_secrets.dart "${SECRET_ARGS[@]}"
unset EXTRA_ARGS SECRET_ARGS

# Validate generated lib/.secrets.g.dart lengths without ever printing values
python3 - << 'PYCHECK'
import re
from pathlib import Path

content = Path("lib/.secrets.g.dart").read_text(encoding="utf-8")
required = {
    "salt": 32,
    "keychainSalt": 24,
    "key": 32,
    "walletSalt": 8,
    "shortKey": 24,
    "backupSalt": 16,
    "backupKeychainSalt": 24,
    "walletGroupSalt": 32,
}
for name, length in required.items():
    m = re.search(rf"const\s+{name}\s*=\s*'([^']*)'", content)
    if not m or len(m.group(1)) != length:
        raise SystemExit(f"ERROR: Generated secret '{name}' missing or invalid length")
print("Validated all 8 required internal crypto salts/keys in lib/.secrets.g.dart.")
PYCHECK

echo "=== Generating Dart models ==="
if grep -q 'getopts.*j:' ./model_generator.sh; then
  JOBS="$(nproc 2>/dev/null || echo 4)"
  echo "Using upstream parallel model_generator.sh (-j ${JOBS})"
  sed -i 's/flutter pub get --offline || flutter pub get/cw_pub_get/g' ./model_generator.sh
  ./model_generator.sh -j "${JOBS}"
else
  sed -i 's/flutter pub get/cw_pub_get/g' ./model_generator.sh
  ./model_generator.sh
fi

echo "=== Generating localization ==="
dart run tool/generate_localization.dart

if [[ -x ./compile_graphics.sh ]]; then
  echo "=== Compiling SVG vector graphics ==="
  ./compile_graphics.sh
fi

echo "=== Pre-warming Rust toolchains serially (prevents parallel rustup download races) ==="
# 1) cargokit (used by sp_scanner, dnssec_proof, etc.) defaults to 'stable' and ignores numeric-only toolchains like 1.100.0.
if ! rustup toolchain list 2>/dev/null | grep -qE '^stable(-|[[:space:]])'; then
  echo "Installing 'stable' Rust toolchain serially for cargokit plugins..."
  for attempt in 1 2 3; do
    if rustup toolchain install stable --profile minimal --no-self-update && \
       rustup target add --toolchain stable x86_64-unknown-linux-gnu; then
      break
    fi
    if [[ "$attempt" -eq 3 ]]; then
      echo "ERROR: Failed to install stable Rust toolchain after 3 attempts." >&2
      exit 1
    fi
    rm -f /root/.rustup/downloads/*.partial || true
    sleep 5
  done
fi

# 2) Pre-warm any toolchain declared in cargokit.yaml (e.g. nightly/beta)
mapfile -t CARGOKIT_CHANNELS < <(
  find "$PWD" /root/.pub-cache -name 'cargokit.yaml' -type f -exec grep -hEo 'toolchain:[[:space:]]*(stable|beta|nightly)' {} + 2>/dev/null \
    | awk '{print $2}' | sort -u
)
for ch in ${CARGOKIT_CHANNELS[@]+"${CARGOKIT_CHANNELS[@]}"}; do
  if ! rustup toolchain list 2>/dev/null | grep -qE "^${ch}(-|[[:space:]])"; then
    echo "Installing '${ch}' Rust toolchain serially (referenced in cargokit.yaml)..."
    rustup toolchain install "$ch" --profile minimal --no-self-update
    rustup target add --toolchain "$ch" x86_64-unknown-linux-gnu
  fi
done

# 3) Pre-warm any rust-toolchain.toml / rust-toolchain (e.g. zkool2 1.99.0) serially
mapfile -t RUST_TOOLCHAIN_FILES < <(
  find "$PWD" /root/.pub-cache \( -name 'rust-toolchain.toml' -o -name 'rust-toolchain' \) -type f 2>/dev/null | sort -u
)
echo "Found ${#RUST_TOOLCHAIN_FILES[@]} rust-toolchain file(s)."
declare -A SEEN_TOOLCHAIN_HASHES=()
for tc_file in ${RUST_TOOLCHAIN_FILES[@]+"${RUST_TOOLCHAIN_FILES[@]}"}; do
  tc_dir="$(dirname "$tc_file")"
  tc_hash="$(sha256sum "$tc_file" | awk '{print $1}')"
  if [[ -n "${SEEN_TOOLCHAIN_HASHES[$tc_hash]:-}" ]]; then
    continue
  fi
  SEEN_TOOLCHAIN_HASHES[$tc_hash]=1
  echo "Pre-warming Rust toolchain declared in: ${tc_file}"
  cat "$tc_file" || true
  for attempt in 1 2 3; do
    if (cd "$tc_dir" && rustup show active-toolchain); then
      break
    fi
    if [[ "$attempt" -eq 3 ]]; then
      echo "ERROR: Failed to pre-install Rust toolchain for ${tc_file} after 3 attempts." >&2
      exit 1
    fi
    echo "Retrying rustup toolchain install for ${tc_file} (attempt $((attempt + 1))/3)..."
    rm -f /root/.rustup/downloads/*.partial || true
    sleep 5
  done
done
echo "Installed Rust toolchains:"
rustup toolchain list || true

echo "=== Building Flutter Linux release ==="
timeout 45m flutter build linux --release

BUNDLE_DIR="$PWD/build/linux/x64/release/bundle"
for req in cake_wallet lib/libmonero_wallet2_api_c.so lib/libwownero_wallet2_api_c.so lib/libwarp_api_ffi.so; do
  if [[ ! -e "$BUNDLE_DIR/$req" ]]; then
    echo "ERROR: Expected build artifact missing: $BUNDLE_DIR/$req" >&2
    exit 1
  fi
done
echo "Verified bundle binary and native libraries in $BUNDLE_DIR"

echo "=== Packaging portable tar.xz archive ==="
ARCHIVE_ROOT="Cake_Wallet_${TAG}_Linux"
STAGE_DIR="/tmp/${ARCHIVE_ROOT}"
rm -rf "$STAGE_DIR"
mkdir -p "$STAGE_DIR"
cp -a "$BUNDLE_DIR/." "$STAGE_DIR/"
cp -a linux/com.cakewallet.CakeWallet.desktop "$STAGE_DIR/"
cp -a assets/images/cakewallet_icon_180.png "$STAGE_DIR/com.cakewallet.CakeWallet.png"
XZ_OPT="-T0" tar -C /tmp -cJf "${OUT_DIR}/Cake_Wallet_${TAG}_Linux.tar.xz" "${ARCHIVE_ROOT}"
rm -rf "$STAGE_DIR"

echo "=== Ensuring matching Flatpak runtime is available ==="
RT_VER="$(awk -F: '/^runtime-version:/ { gsub(/["'\''[:space:]]/, "", $2); print $2; exit }' com.cakewallet.CakeWallet.yml)"
echo "Flatpak runtime-version: ${RT_VER}"
if [[ -z "${RT_VER}" ]]; then
  echo "ERROR: Could not parse runtime-version from com.cakewallet.CakeWallet.yml" >&2
  exit 1
fi
if ! flatpak info "org.freedesktop.Platform//${RT_VER}" >/dev/null 2>&1; then
  flatpak install -y --noninteractive flathub "org.freedesktop.Platform//${RT_VER}" "org.freedesktop.Sdk//${RT_VER}"
fi

echo "=== Building Flatpak bundle ==="
rm -rf build/linux/current .flatpak-builder flatpak-build export
cp -r build/linux/x64 build/linux/current
flatpak-builder --force-clean flatpak-build com.cakewallet.CakeWallet.yml
flatpak build-export export flatpak-build
flatpak build-bundle export "${OUT_DIR}/Cake_Wallet_${TAG}_Linux.flatpak" com.cakewallet.CakeWallet

echo "=== Verifying Flatpak bundle inside sandbox ==="
flatpak install --system -y --noninteractive "${OUT_DIR}/Cake_Wallet_${TAG}_Linux.flatpak"
echo "--- version.json ---"
VERSION_JSON="$(flatpak run --command=cat com.cakewallet.CakeWallet /app/cake_wallet/data/flutter_assets/version.json)"
echo "${VERSION_JSON}"
BUILT_VERSION="$(echo "${VERSION_JSON}" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("version",""))')"
EXPECTED_VERSION="${TAG#v}"
if [[ "${BUILT_VERSION}" != "${EXPECTED_VERSION}" ]]; then
  echo "WARNING: Built version (${BUILT_VERSION}) differs from tag (${EXPECTED_VERSION})." >&2
fi
echo "--- desktop entry ---"
flatpak run --command=cat com.cakewallet.CakeWallet /app/share/applications/com.cakewallet.CakeWallet.desktop
echo "--- shared library linkage check ---"
flatpak run --command=sh com.cakewallet.CakeWallet -c '
  set -euo pipefail
  export LD_LIBRARY_PATH="/app/cake_wallet/lib:/app/lib"
  for f in \
    /app/cake_wallet/cake_wallet \
    /app/cake_wallet/lib/libmonero_wallet2_api_c.so \
    /app/cake_wallet/lib/libwownero_wallet2_api_c.so \
    /app/cake_wallet/lib/libwarp_api_ffi.so; do
    echo "Checking $f"
    if ldd "$f" | grep -i "not found"; then
      echo "ERROR: Missing shared library for $f" >&2
      exit 1
    fi
  done
  for opt in /app/cake_wallet/lib/libsp_scanner.so /app/cake_wallet/lib/libdnssec_proof.so; do
    if [[ -e "$opt" ]]; then
      echo "Checking optional native lib $opt"
      if ldd "$opt" | grep -i "not found"; then
        echo "ERROR: Missing shared library for $opt" >&2
        exit 1
      fi
    fi
  done
  ls -lh /app/cake_wallet/lib/
  echo "ALL_FLATPAK_LINKAGE_CHECKS_PASSED"
'

chown -R "${HOST_UID}:${HOST_GID}" "${OUT_DIR}"
CONTAINER_EOF

log "6/6 Generating SHA256SUMS and build metadata"
(
  cd "$OUT_DIR"
  sha256sum "Cake_Wallet_${TAG}_Linux.flatpak" "Cake_Wallet_${TAG}_Linux.tar.xz" > SHA256SUMS
  cat SHA256SUMS
)

python3 - "$OUT_DIR/build-metadata.json" "$TAG" "$UPSTREAM_COMMIT" "$BUILDER_IMAGE" "$DEPS_IMAGE_USED" << 'PYMETA'
import json, sys, datetime
out, tag, commit, builder, deps = sys.argv[1:]
meta = {
    "tag": tag,
    "upstream_commit": commit,
    "builder_image": builder,
    "deps_image": deps,
    "built_at_utc": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
}
with open(out, "w", encoding="utf-8") as f:
    json.dump(meta, f, indent=2)
print(json.dumps(meta, indent=2))
PYMETA

ls -lh "$OUT_DIR"
log "Build completed successfully for Cake Wallet ${TAG}!"

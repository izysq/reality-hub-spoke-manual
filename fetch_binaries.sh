#!/usr/bin/env bash
# Download, SHA-256 verify and install the pinned binaries on Ubuntu.
#
#   sudo ./fetch_binaries.sh --role hub
#   sudo ./fetch_binaries.sh --role node
#
# Offline / air-gapped alternative: put the six asset filenames in a directory
# (only the three matching the local CPU architecture are read) and pass
# --asset-dir DIR. --verify-only checks hashes without installing anything.
set -euo pipefail

XRAY_VERSION="v26.12.22"
SING_BOX_VERSION="v1.14.10"
RATHOLE_VERSION="v0.5.0"

ROLE=""
DEST="/usr/local/bin"
ASSET_DIR=""
VERIFY_ONLY=0

usage() {
  cat <<'EOF'
Usage: fetch_binaries.sh --role hub|node [--dest DIR] [--asset-dir DIR] [--verify-only]

  --role hub|node   hub installs xray, rathole and sing-box; node installs xray and rathole
  --dest DIR        installation directory (default: /usr/local/bin)
  --asset-dir DIR   use pre-downloaded release assets from DIR instead of the network
  --verify-only     verify asset hashes and exit without installing
EOF
}

die() {
  echo "ERROR: $*" >&2
  exit 1
}

while (($#)); do
  case "$1" in
    --role)
      (($# >= 2)) || die "--role needs a value"
      ROLE="$2"
      shift 2
      ;;
    --dest)
      (($# >= 2)) || die "--dest needs a value"
      DEST="$2"
      shift 2
      ;;
    --asset-dir)
      (($# >= 2)) || die "--asset-dir needs a value"
      ASSET_DIR="$2"
      shift 2
      ;;
    --verify-only)
      VERIFY_ONLY=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      usage >&2
      die "unknown argument: $1"
      ;;
  esac
done

[[ "$ROLE" == "hub" || "$ROLE" == "node" ]] || die "pass --role hub or --role node"

case "$(uname -m)" in
  x86_64|amd64)
    ARCH="amd64"
    XRAY_ASSET="Xray-linux-64.zip"
    XRAY_SHA="70d9c5eaee8950b117c1a00ee118ae1e65d3bfd4217c7447a4b37b0cb9d7d34e"
    SINGBOX_ASSET="sing-box_1.14.10_linux_amd64.deb"
    SINGBOX_SHA="b66bfef8f801b64e6c6a95f8967ee497d17b6be2f988e1a6ad00fe40cd6267e4"
    RATHOLE_ASSET="rathole-x86_64-unknown-linux-gnu.zip"
    RATHOLE_SHA="3e7d0d0f365120cd3cd351d147d1a12ee960c8068b464d4dd533a3821873b80e"
    ;;
  aarch64|arm64)
    ARCH="arm64"
    XRAY_ASSET="Xray-linux-arm64-v8a.zip"
    XRAY_SHA="8285bb6947cd549abdee391ec022860bdf1230a410b4fc57bd2ecbedbe9c4bd6"
    SINGBOX_ASSET="sing-box_1.14.10_linux_arm64.deb"
    SINGBOX_SHA="ca2612c9c2e2445ee08668cdf58b7a25f80b9dc33b7e07679ef5bf42bf305591"
    RATHOLE_ASSET="rathole-aarch64-unknown-linux-musl.zip"
    RATHOLE_SHA="fa4a6fc63d86f8f1faa7c103a845e4715ce79a048455c0eec897b27237576564"
    ;;
  *)
    die "unsupported CPU architecture: $(uname -m) (supported: x86_64/amd64, aarch64/arm64)"
    ;;
esac

XRAY_URL="https://github.com/XTLS/Xray-core/releases/download/${XRAY_VERSION}/${XRAY_ASSET}"
SINGBOX_URL="https://github.com/SagerNet/sing-box/releases/download/${SING_BOX_VERSION}/${SINGBOX_ASSET}"
RATHOLE_URL="https://github.com/rapiz1/rathole/releases/download/${RATHOLE_VERSION}/${RATHOLE_ASSET}"

if command -v sha256sum >/dev/null 2>&1; then
  sha256() { sha256sum "$1" | awk '{print $1}'; }
elif command -v shasum >/dev/null 2>&1; then
  sha256() { shasum -a 256 "$1" | awk '{print $1}'; }
else
  die "need sha256sum or shasum"
fi

TMP="$(mktemp -d "${TMPDIR:-/tmp}/tunnel-binaries.XXXXXX")"
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

# Resolve every asset into $TMP/assets, either from --asset-dir or by download.
mkdir -p "$TMP/assets" "$TMP/extract"
resolve_asset() {
  local asset="$1" url="$2"
  if [[ -n "$ASSET_DIR" ]]; then
    [[ -f "$ASSET_DIR/$asset" ]] || die "missing asset in --asset-dir: $ASSET_DIR/$asset"
    cp "$ASSET_DIR/$asset" "$TMP/assets/$asset"
  else
    echo "Downloading $asset"
    curl --fail --location --silent --show-error \
      --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 20 \
      --output "$TMP/assets/$asset" "$url"
  fi
}

verify_asset() {
  local asset="$1" expected="$2" actual
  actual="$(sha256 "$TMP/assets/$asset")"
  if [[ "$actual" != "$expected" ]]; then
    die "SHA-256 mismatch for $asset (expected $expected, got $actual)"
  fi
  echo "OK  sha256  $asset  $actual"
}

resolve_asset "$XRAY_ASSET" "$XRAY_URL"
resolve_asset "$RATHOLE_ASSET" "$RATHOLE_URL"
if [[ "$ROLE" == "hub" ]]; then
  resolve_asset "$SINGBOX_ASSET" "$SINGBOX_URL"
fi

verify_asset "$XRAY_ASSET" "$XRAY_SHA"
verify_asset "$RATHOLE_ASSET" "$RATHOLE_SHA"
if [[ "$ROLE" == "hub" ]]; then
  verify_asset "$SINGBOX_ASSET" "$SINGBOX_SHA"
fi

if ((VERIFY_ONLY)); then
  echo "Verification only; nothing installed."
  exit 0
fi

command -v unzip >/dev/null 2>&1 || die "unzip is required (apt-get install -y unzip)"
unzip -q -o "$TMP/assets/$XRAY_ASSET" xray -d "$TMP/extract/xray"
unzip -q -o "$TMP/assets/$RATHOLE_ASSET" rathole -d "$TMP/extract/rathole"

install_bin() {
  local src="$1" name="$2"
  if ((EUID == 0)); then
    install -o root -g root -m 0755 "$src" "$DEST/$name"
  else
    install -m 0755 "$src" "$DEST/$name"
  fi
  echo "Installed $DEST/$name"
}

mkdir -p "$DEST"
install_bin "$TMP/extract/xray/xray" xray
install_bin "$TMP/extract/rathole/rathole" rathole

if [[ "$ROLE" == "hub" ]]; then
  if command -v dpkg-deb >/dev/null 2>&1; then
    dpkg-deb -x "$TMP/assets/$SINGBOX_ASSET" "$TMP/extract/sing-box-deb"
  else
    command -v ar >/dev/null 2>&1 || die "need dpkg-deb (or ar + tar) to unpack $SINGBOX_ASSET"
    mkdir -p "$TMP/extract/sing-box-deb"
    (
      cd "$TMP/extract/sing-box-deb"
      ar x "$TMP/assets/$SINGBOX_ASSET"
      tar -xf data.tar.* ./usr/bin/sing-box
    )
  fi
  [[ -f "$TMP/extract/sing-box-deb/usr/bin/sing-box" ]] || die "sing-box binary missing from .deb"
  install_bin "$TMP/extract/sing-box-deb/usr/bin/sing-box" sing-box
fi

echo "Done. Pinned: Xray ${XRAY_VERSION}, rathole ${RATHOLE_VERSION}$([[ "$ROLE" == "hub" ]] && echo ", sing-box ${SING_BOX_VERSION}") (${ARCH})."

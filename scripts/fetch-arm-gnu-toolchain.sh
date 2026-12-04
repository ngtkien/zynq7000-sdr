#!/bin/bash
# Download Arm GNU toolchain (x86_64 host → arm-none-linux-gnueabihf) into .cache/
# Usage: scripts/fetch-arm-gnu-toolchain.sh
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
CACHE=${ARM_GNU_TOOLCHAIN_CACHE:-$ROOT/.cache}
DEFAULT_VER=14.2.rel1
# Published SHA-256 from:
#   https://developer.arm.com/-/media/Files/downloads/gnu/14.2.rel1/binrel/arm-gnu-toolchain-14.2.rel1-x86_64-arm-none-linux-gnueabihf.tar.xz.sha256asc
PINNED_SHA256_14_2_REL1="32301a5a33aab47810837cdab848a5a513ca22804d3168d3ada5833828b07912"

VER=${ARM_GNU_TOOLCHAIN_VER:-$DEFAULT_VER}
TARBALL=arm-gnu-toolchain-${VER}-x86_64-arm-none-linux-gnueabihf.tar.xz
URL="https://developer.arm.com/-/media/Files/downloads/gnu/${VER}/binrel/${TARBALL}"

if [[ "$VER" == "$DEFAULT_VER" ]]; then
  EXPECTED_SHA256=${ARM_GNU_TOOLCHAIN_SHA256:-$PINNED_SHA256_14_2_REL1}
else
  EXPECTED_SHA256=${ARM_GNU_TOOLCHAIN_SHA256:-}
fi

if [[ ! "$EXPECTED_SHA256" =~ ^[0-9a-fA-F]{64}$ ]]; then
  echo "error: no valid pinned SHA-256 checksum for ARM_GNU_TOOLCHAIN_VER=$VER" >&2
  echo "Verify the official .sha256asc at ${URL}.sha256asc and re-run with:" >&2
  echo "  ARM_GNU_TOOLCHAIN_SHA256=<64-hex-sha256> $0" >&2
  exit 1
fi
EXPECTED_SHA256=${EXPECTED_SHA256,,}

_verify_sha256() {
  local file=$1 expected=$2 actual
  if command -v sha256sum >/dev/null 2>&1; then
    actual=$(sha256sum "$file" | awk '{print tolower($1)}')
  elif command -v shasum >/dev/null 2>&1; then
    actual=$(shasum -a 256 "$file" | awk '{print tolower($1)}')
  else
    echo "error: sha256sum or shasum is required to verify $file" >&2
    exit 1
  fi
  if [[ "$actual" != "$expected" ]]; then
    echo "error: SHA-256 mismatch for $file" >&2
    echo "  expected: $expected" >&2
    echo "  actual:   $actual" >&2
    return 1
  fi
}

mkdir -p "$CACHE"
dst=$CACHE/$TARBALL
part="${dst}.part"
extract_tmp=""

_cleanup() {
  rm -f "$part"
  if [[ -n "$extract_tmp" && -d "$extract_tmp" ]]; then
    rm -rf "$extract_tmp"
  fi
}
trap _cleanup EXIT INT TERM

if [[ -f "$dst" ]]; then
  if ! _verify_sha256 "$dst" "$EXPECTED_SHA256"; then
    echo "Removing corrupted cached archive $dst and re-downloading..." >&2
    rm -f "$dst"
  fi
fi

if [[ ! -f "$dst" ]]; then
  rm -f "$part"
  echo "Downloading $URL ..."
  curl -fL "$URL" -o "$part"
  _verify_sha256 "$part" "$EXPECTED_SHA256"
  mv -f "$part" "$dst"
fi

cd "$CACHE"
dir=arm-gnu-toolchain-${VER}-x86_64-arm-none-linux-gnueabihf
if [[ ! -x "$dir/bin/arm-none-linux-gnueabihf-gcc" ]]; then
  rm -rf "$dir"
  extract_tmp=$(mktemp -d "$CACHE/.extract.XXXXXX")
  tar -xf "$dst" -C "$extract_tmp"
  [[ -x "$extract_tmp/$dir/bin/arm-none-linux-gnueabihf-gcc" ]] || {
    echo "toolchain extraction did not produce $dir/bin/arm-none-linux-gnueabihf-gcc" >&2
    exit 1
  }
  mv -f "$extract_tmp/$dir" "$CACHE/$dir"
  rmdir "$extract_tmp" 2>/dev/null || rm -rf "$extract_tmp"
  extract_tmp=""
fi
[[ -x "$dir/bin/arm-none-linux-gnueabihf-gcc" ]] || {
  echo "toolchain extraction did not produce $dir/bin/arm-none-linux-gnueabihf-gcc" >&2
  exit 1
}
echo "Ready: $CACHE/$dir/bin/arm-none-linux-gnueabihf-gcc"
"$CACHE/$dir/bin/arm-none-linux-gnueabihf-gcc" --version | head -1

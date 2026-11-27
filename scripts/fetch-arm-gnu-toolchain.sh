#!/bin/bash
# Download Arm GNU toolchain (x86_64 host → arm-none-linux-gnueabihf) into .cache/
# Usage: scripts/fetch-arm-gnu-toolchain.sh
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
CACHE=$ROOT/.cache
VER=${ARM_GNU_TOOLCHAIN_VER:-14.2.rel1}
TARBALL=arm-gnu-toolchain-${VER}-x86_64-arm-none-linux-gnueabihf.tar.xz
URL="https://developer.arm.com/-/media/Files/downloads/gnu/${VER}/binrel/${TARBALL}"

mkdir -p "$CACHE"
dst=$CACHE/$TARBALL
if [[ ! -f "$dst" ]]; then
  echo "Downloading $URL ..."
  curl -fL "$URL" -o "$dst"
fi

cd "$CACHE"
dir=arm-gnu-toolchain-${VER}-x86_64-arm-none-linux-gnueabihf
if [[ ! -x "$dir/bin/arm-none-linux-gnueabihf-gcc" ]]; then
  tar -xf "$TARBALL"
fi
[[ -x "$dir/bin/arm-none-linux-gnueabihf-gcc" ]] || {
  echo "toolchain extraction did not produce $dir/bin/arm-none-linux-gnueabihf-gcc" >&2
  exit 1
}
echo "Ready: $CACHE/$dir/bin/arm-none-linux-gnueabihf-gcc"
"$CACHE/$dir/bin/arm-none-linux-gnueabihf-gcc" --version | head -1

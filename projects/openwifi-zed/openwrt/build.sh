#!/usr/bin/env bash
# Build the openwifi OpenWrt SD-card image for zed_fmcs2 (ZedBoard + FMCOMMS2/3).
#
# This is a workspace wrapper around the upstream flow documented in
# repos/open-sdr/openwifi/doc/img_build_instruction/openwrt/README.md.
# It differs from the upstream scripts in two ways, both host-specific:
#
#   1. Docker is invoked with --network host. This host cannot create veth
#      pairs (Docker bridge networking is broken), so containers on the
#      default bridge cannot even start. Host networking is required for the
#      build because OpenWrt downloads package sources continuously.
#   2. The OpenWrt tree is the pinned clone at repos/open-sdr/openwrt-openwifi
#      (branch openwrt-openwifi_v25.12.5, see repos.manifest.json) instead of
#      a nested clone inside the doc directory.
#
# Usage:
#   build.sh [board]           board defconfig name (default: zed_fmcs2)
#   build.sh zed_fmcs2 shell   open an interactive shell in the build container
#
# Environment:
#   MAKE_JOBS   parallelism (default: nproc; upstream recommends ~3 if you hit
#               dependency races — the script retries failed builds 4 times)
#   OPENWIFI_GITHUB_OWNER / OPENWIFI_BRANCH / OPENWIFI_REVISION
#               forwarded to the openwifi package feed (override the openwifi
#               source the image is built from)
#
# Output:
#   projects/openwifi-zed/openwrt/output/<board>__openwrt-*.img.gz
#
# Time/size: first build 1-3 h and ~15 GB in the OpenWrt tree (toolchain).
# Rebuilds are much faster because staging_dir (toolchain) is preserved.

set -euo pipefail

BOARD=${1:-zed_fmcs2}
COMMAND=${2:-build}
ZED_ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
OWRT_TREE="$ZED_ROOT/repos/open-sdr/openwrt-openwifi"
OUT_DIR="$ZED_ROOT/projects/openwifi-zed/openwrt/output"
IMAGE=openwrt:debian_12
DOCKERFILE="$ZED_ROOT/repos/open-sdr/openwifi/doc/img_build_instruction/openwrt/Dockerfile"
MAKE_JOBS=${MAKE_JOBS:-$(nproc)}

die() { echo "error: $*" >&2; exit 1; }
info() { echo "openwrt-build: $*"; }

[[ -d "$OWRT_TREE" ]] || die "$OWRT_TREE missing — run scripts/sync-repos.py"
[[ -f "$OWRT_TREE/configs/${BOARD}_defconfig" ]] || \
  die "no configs/${BOARD}_defconfig in $OWRT_TREE (wrong branch? need openwrt-openwifi_v25.12.5)"

# Hard-code public DNS resolvers: this host resolves through systemd-resolved
# into Tailscale DNS, and under the build's parallel download bursts queries
# get dropped intermittently ("wget: unable to resolve host address"), killing
# package downloads. Direct resolvers bypass the flaky path entirely.
run_docker() {
  docker run --network host --dns 8.8.8.8 --dns 1.1.1.1 \
    --user "$(id -u):$(id -g)" --rm \
    --ulimit 'nofile=1024:262144' \
    -e OPENWIFI_GITHUB_OWNER -e OPENWIFI_BRANCH -e OPENWIFI_REVISION \
    --volume "$OWRT_TREE:/workdir" \
    --workdir /workdir "$IMAGE" /bin/bash -c "$1"
}

# 1. builder image
if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
  info "building docker image $IMAGE (uses --network host; a few minutes)"
  docker build --network host --rm --tag "$IMAGE" --file "$DOCKERFILE" "$OWRT_TREE"
fi

# 2. interactive shell escape hatch
if [[ $COMMAND == shell ]]; then
  info "opening interactive container shell in $OWRT_TREE"
  exec docker run --network host --dns 8.8.8.8 --dns 1.1.1.1 \
    --user "$(id -u):$(id -g)" --rm -it \
    --ulimit 'nofile=1024:262144' \
    -e OPENWIFI_GITHUB_OWNER -e OPENWIFI_BRANCH -e OPENWIFI_REVISION \
    --volume "$OWRT_TREE:/workdir" \
    --workdir /workdir "$IMAGE" /bin/bash
fi

# 3. feeds (openwifi packages feed + upstream openwrt feeds)
#    "update" clones into feeds/; "install" symlinks into package/feeds/ —
#    the build only sees installed packages, so gate on the install result.
if [[ ! -d "$OWRT_TREE/package/feeds/openwifi" ]]; then
  info "updating and installing package feeds (first time only, ~10-20 min)"
  run_docker "./scripts/feeds update && ./scripts/feeds install -a"
else
  info "feeds already installed — skipping (delete $OWRT_TREE/package/feeds to refresh)"
fi

# 4. configure — only on a fresh tree. "make clean" wipes build_dir, so running
#    it on every restart would throw away all already-compiled packages and
#    turn every transient network failure into a near-full rebuild. Delete
#    .config (or the tree) if you want to force reconfiguration.
if [[ ! -f "$OWRT_TREE/.config" ]]; then
  info "configuring $BOARD (defconfig)"
  run_docker "cp ./configs/${BOARD}_defconfig .config && make defconfig && make clean"
else
  info ".config exists — reusing (rm $OWRT_TREE/.config to force reconfigure)"
fi

# 5. build with retries (upstream does the same; parallel make occasionally
#    trips over dependency ordering in the OpenWrt build system)
build_ok=false
for attempt in 1 2 3 4; do
  info "build attempt $attempt (make -j$MAKE_JOBS) — first run takes 1-3 h"
  if run_docker "make -j${MAKE_JOBS} V=sc"; then
    build_ok=true
    break
  fi
  [[ $attempt -lt 4 ]] && info "build failed, retrying..."
done
if [[ $build_ok == false ]]; then
  run_docker "rm -rf ./bin ./build_dir/target-* ./build_dir/toolchain-*/linux-*" || true
  die "build failed after 4 attempts — inspect output above or retry with MAKE_JOBS=3"
fi

# 6. stage artifacts
mkdir -p "$OUT_DIR"
found=0
while IFS= read -r -d '' f; do
  cp "$f" "$OUT_DIR/${BOARD}__$(basename "$f")"
  info "staged ${BOARD}__$(basename "$f")"
  found=1
done < <(find "$OWRT_TREE/bin/targets" -name '*.img.gz' -print0 2>/dev/null)
[[ $found -eq 1 ]] || die "no .img.gz produced — check the build log"

# 7. reclaim space but keep the toolchain for fast rebuilds
run_docker "rm -rf ./bin ./build_dir/target-* ./build_dir/toolchain-*/linux-*" || true

info "done. Flash with:"
info "  gunzip -k $OUT_DIR/${BOARD}__openwrt-*.img.gz"
info "  sudo dd if=<unzipped .img> of=/dev/sdX bs=4M status=progress conv=fsync"
info "see projects/openwifi-zed/openwrt/README.md for first-boot and AP usage"

# shellcheck shell=bash
# Shared helpers for ZedBoard build scripts. Source this file; do not run it.

zed_repo_root() {
  (cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
}

zed_die() {
  echo "error: $*" >&2
  exit 1
}

zed_info() {
  echo "zed-build: $*"
}

zed_need_cmd() {
  local c
  for c in "$@"; do
    command -v "$c" >/dev/null 2>&1 || zed_die "missing command: $c"
  done
}

# Load local machine settings without printing them. build-machine.env is
# intentionally untracked because it can contain host-specific paths.
zed_load_env() {
  local root
  root=$(zed_repo_root)
  if [[ -f "$root/build-machine.env" ]]; then
    set -a
    # shellcheck disable=SC1091
    source "$root/build-machine.env"
    set +a
  fi
}

# Select an ARM Linux cross compiler. CROSS_COMPILE wins when already set.
# The Arm GNU toolchain unpacked under .cache is also considered.
zed_select_cross_compile() {
  local root p d
  root=$(zed_repo_root)

  if [[ -n "${CROSS_COMPILE:-}" ]]; then
    command -v "${CROSS_COMPILE}gcc" >/dev/null 2>&1 || \
      zed_die "CROSS_COMPILE is '$CROSS_COMPILE' but ${CROSS_COMPILE}gcc is not in PATH"
    export CROSS_COMPILE
    return 0
  fi

  for p in arm-linux-gnueabihf- arm-none-linux-gnueabihf-; do
    if command -v "${p}gcc" >/dev/null 2>&1; then
      CROSS_COMPILE=$p
      export CROSS_COMPILE
      return 0
    fi
  done

  for d in "$root/.cache"/arm-gnu-toolchain-*-arm-none-linux-gnueabihf; do
    if [[ -x "$d/bin/arm-none-linux-gnueabihf-gcc" ]]; then
      PATH="$d/bin:$PATH"
      CROSS_COMPILE=arm-none-linux-gnueabihf-
      export PATH CROSS_COMPILE
      return 0
    fi
  done

  zed_die "no ARM Linux cross compiler found; run scripts/fetch-arm-gnu-toolchain.sh or install arm-linux-gnueabihf-gcc"
}

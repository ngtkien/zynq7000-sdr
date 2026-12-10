#!/usr/bin/env bash
# Set up the local Docker-based PetaLinux 2022.2 build machine for this repo.
#
# The container pretends to be <build-machine>: it runs sshd, and the existing
# scripts/penta-linux.sh --remote / scripts/adi-kuiper-linux.sh --remote
# machinery drives it over ssh without any changes.
#
# Usage:
#   docker/petalinux/setup.sh build       # build the Ubuntu 22.04 image (once)
#   docker/petalinux/setup.sh install     # install PetaLinux 2022.2 inside the container
#   docker/petalinux/setup.sh start       # start the container (sshd on 127.0.0.1:2222)
#   docker/petalinux/setup.sh ssh-setup   # key + ~/.ssh/config entry "petalinux-docker"
#   docker/petalinux/setup.sh env         # write matching lines into build-machine.env
#   docker/petalinux/setup.sh verify      # end-to-end ssh + petalinux-create smoke test
#   docker/petalinux/setup.sh shell       # interactive shell in the container
#   docker/petalinux/setup.sh stop        # stop the container
#
# One manual step: download the PetaLinux 2022.2 installer from AMD (free
# account required) and place it in .cache/:
#   https://www.xilinx.com/member/forms/download/xef.html?filename=petalinux-v2022.2-final-installer.run
# (or search "PetaLinux 2022.2 installer" on amd.com)
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
IMAGE=zed-petalinux:2022.2
CONTAINER=zed-petalinux
SSH_HOST_ALIAS=petalinux-docker
SSH_PORT=2222
HOME_VOL=$ROOT/.cache/petalinux-home
INSTALLER_DIR=$ROOT/.cache
PLNX_DIR=/home/petalinux/petalinux-2022.2
KEY=$HOME/.ssh/zed_petalinux_docker

die()  { echo "petalinux-docker: $*" >&2; exit 1; }
info() { echo "petalinux-docker: $*"; }

need() { command -v "$1" >/dev/null 2>&1 || die "missing command: $1"; }

find_installer() {
  local cand=""
  if [[ -n "${PETALINUX_INSTALLER:-}" && -f "${PETALINUX_INSTALLER}" ]]; then
    cand=$PETALINUX_INSTALLER
  else
    cand=$(ls "$INSTALLER_DIR"/petalinux-v2022.2*installer*.run 2>/dev/null | head -1 || true)
  fi
  if [[ -n "$cand" ]]; then
    readlink -f "$cand"
  fi
}

cmd_build() {
  need docker
  info "building image $IMAGE (Ubuntu 22.04 + PetaLinux 2022.2 host deps)"
  docker build --network host --build-arg USER_UID="$(id -u)" --build-arg USER_GID="$(id -g)" \
    -t "$IMAGE" "$HERE"
  info "image built"
}

cmd_install() {
  local installer
  installer=$(find_installer)
  [[ -n "$installer" && -f "$installer" ]] || die "download the PetaLinux 2022.2 installer from AMD and place it in $INSTALLER_DIR or set PETALINUX_INSTALLER=/path/to/installer.run (see header of this script)"
  cmd_start_if_needed
  docker exec -u petalinux "$CONTAINER" true 2>/dev/null || die "container not running"
  if docker exec -u petalinux "$CONTAINER" test -f "$PLNX_DIR/settings.sh"; then
    info "PetaLinux already installed at $PLNX_DIR"
  else
    local base
    base=$(basename "$installer")
    info "copying resolved installer ($installer) into container /tmp/$base"
    docker exec -u root "$CONTAINER" rm -f "/home/petalinux/$base" "/tmp/$base"
    docker cp "$installer" "$CONTAINER:/tmp/$base"
    docker exec -u root "$CONTAINER" chown petalinux:petalinux "/tmp/$base"
    info "running installer (accepting licenses automatically, takes a few minutes)"
    docker exec -u petalinux "$CONTAINER" bash -c \
      "cd /tmp && chmod +x '/tmp/$base' && yes | '/tmp/$base' -d '$PLNX_DIR' >/tmp/plnx-install.log 2>&1"
    docker exec -u petalinux "$CONTAINER" bash -c "tail -8 /tmp/plnx-install.log"
    docker exec -u root "$CONTAINER" rm -f "/tmp/$base"
    docker exec -u petalinux "$CONTAINER" test -f "$PLNX_DIR/settings.sh" \
      || die "install finished but $PLNX_DIR/settings.sh missing — check /tmp/plnx-install.log in the container"
  fi
  if docker exec -u petalinux "$CONTAINER" bash -c "source '$PLNX_DIR/settings.sh' >/dev/null 2>&1 && command -v bootgen" >/dev/null 2>&1; then
    info "bootgen bundled with PetaLinux: yes (no Vivado needed inside container)"
  else
    info "WARNING: bootgen not found in PetaLinux tools — packaging BOOT.BIN may need Vivado"
  fi
  info "PetaLinux 2022.2 installed"
}

cmd_start_if_needed() {
  mkdir -p "$HOME_VOL"
  if docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null | grep -q true; then
    return 0
  fi
  if docker inspect "$CONTAINER" >/dev/null 2>&1; then
    info "starting existing container $CONTAINER"
    docker start "$CONTAINER" >/dev/null
    return 0
  fi
  docker image inspect "$IMAGE" >/dev/null 2>&1 || die "image not built; run: $0 build"
  info "creating container $CONTAINER (sshd on 127.0.0.1:$SSH_PORT, home: $HOME_VOL)"
  docker run -d --name "$CONTAINER" --restart unless-stopped \
    --network host \
    -v "$HOME_VOL:/home/petalinux" \
    "$IMAGE" >/dev/null
  sleep 1
}

cmd_start() {
  cmd_start_if_needed
  info "container running: ssh -p $SSH_PORT petalinux@127.0.0.1"
}

cmd_ssh_setup() {
  cmd_start_if_needed
  need ssh-keygen
  if [[ ! -f "$KEY" ]]; then
    info "generating ssh key $KEY"
    ssh-keygen -t ed25519 -N '' -f "$KEY" -C zed-petalinux-docker >/dev/null
  fi
  docker exec -u petalinux "$CONTAINER" bash -c \
    "mkdir -p /home/petalinux/.ssh && chmod 700 /home/petalinux/.ssh"
  docker exec -i -u petalinux "$CONTAINER" bash -c \
    "cat >> /home/petalinux/.ssh/authorized_keys && chmod 600 /home/petalinux/.ssh/authorized_keys" < "$KEY.pub"
  if ! grep -q "^Host $SSH_HOST_ALIAS\$" "$HOME/.ssh/config" 2>/dev/null; then
    info "adding ssh config entry '$SSH_HOST_ALIAS'"
    {
      echo ""
      echo "Host $SSH_HOST_ALIAS"
      echo "  HostName 127.0.0.1"
      echo "  Port $SSH_PORT"
      echo "  User petalinux"
      echo "  IdentityFile $KEY"
      echo "  StrictHostKeyChecking accept-new"
    } >> "$HOME/.ssh/config"
  fi
  ssh -o BatchMode=yes -o ConnectTimeout=5 "$SSH_HOST_ALIAS" true \
    && info "ssh $SSH_HOST_ALIAS works" \
    || die "ssh test failed — check 'docker logs $CONTAINER'"
}

cmd_env() {
  local envfile=$ROOT/build-machine.env
  [[ -f "$envfile" ]] || cp "$ROOT/build-machine.env.example" "$envfile"
  # Update (or append) the keys the build scripts consume.
  local kv key val
  local -a updates=(
    "BUILD_MACHINE=petalinux-docker"
    "BUILD_MACHINE_SSH=petalinux-docker"
    "XILINX_DIR="
    "VITIS_SETTINGS="
    "VIVADO_SETTINGS="
    "PETALINUX_SETTINGS=$PLNX_DIR/settings.sh"
    "PETALINUX_WORK="
    "REMOTE_ZEDBOARD_DIR=zedboard-sdr-build"
  )
  for kv in "${updates[@]}"; do
    key=${kv%%=*}
    if grep -q "^${key}=" "$envfile"; then
      sed -i "s|^${key}=.*|${kv}|" "$envfile"
    else
      echo "$kv" >> "$envfile"
    fi
  done
  info "build-machine.env updated:"
  grep -E '^(BUILD_MACHINE|BUILD_MACHINE_SSH|PETALINUX_SETTINGS|PETALINUX_WORK|REMOTE_ZEDBOARD_DIR|VIVADO_SETTINGS|XILINX_DIR|VITIS_SETTINGS)=' "$envfile"
}

cmd_verify() {
  info "ssh smoke test"
  ssh -o BatchMode=yes "$SSH_HOST_ALIAS" \
    "source '$PLNX_DIR/settings.sh' >/dev/null 2>&1 && command -v petalinux-create petalinux-build petalinux-config >/dev/null && echo 'petalinux tools: ok' && bootgen -help >/dev/null 2>&1; command -v bootgen >/dev/null && echo 'bootgen: ok'"
  info "next: scripts/penta-linux.sh --remote create"
}

cmd_shell() {
  cmd_start_if_needed
  docker exec -it -u petalinux "$CONTAINER" bash
}

cmd_stop() {
  docker stop "$CONTAINER" >/dev/null 2>&1 && info "stopped" || info "not running"
}

case "${1:-}" in
  build) cmd_build ;;
  install) cmd_install ;;
  start) cmd_start ;;
  ssh-setup) cmd_ssh_setup ;;
  env) cmd_env ;;
  verify) cmd_verify ;;
  shell) cmd_shell ;;
  stop) cmd_stop ;;
  all) cmd_build; cmd_install; cmd_ssh_setup; cmd_env; cmd_verify ;;
  -h|--help|"") sed -n '2,22p' "$0" | sed 's/^# \?//' ;;
  *) die "unknown command: $1 (use --help)" ;;
esac

# Shared SSH authentication helper for fpga-platform scripts (source, do not run).
#
# Inputs (environment):
#   BOARD_IP          required, target board address
#   BOARD_USER        default root
#   BOARD_AUTH        auto (default) | key | password
#                     auto: use public-key auth when a non-interactive key login
#                     works, otherwise fall back to the vendor password.
#   BOARD_PASS        vendor-firmware password, only used for password auth
#                     (default: the documented vendor default, see AGENTS.md)
#   FPGA_KNOWN_HOSTS  host-key file; default <repo>/output/fpga-platform/board_known_hosts
#                     (git-ignored). Host keys are pinned on first use
#                     (StrictHostKeyChecking=accept-new). If a board is replaced
#                     behind a reused IP, drop the stale entry with
#                     `ssh-keygen -R <ip> -f "$FPGA_KNOWN_HOSTS"`.
#   SSH_ASKPASS       if the caller already set one, it is used unchanged.
#
# Outputs: FPGA_SSH_OPTS (bash array, usable by ssh and scp), fpga_ssh_cleanup.
# The password never appears on a command line and is never written to disk:
# the temporary askpass helper only echoes $FPGA_ASKPASS_SECRET from its
# environment, and the helper file is removed by an EXIT/INT/TERM trap.

BOARD_IP=${BOARD_IP:?set BOARD_IP to the target board address}
BOARD_USER=${BOARD_USER:-root}
BOARD_AUTH=${BOARD_AUTH:-auto}

_fpga_lib_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
_fpga_repo_root=$(cd "$_fpga_lib_dir/../../../.." && pwd)
FPGA_KNOWN_HOSTS=${FPGA_KNOWN_HOSTS:-$_fpga_repo_root/output/fpga-platform/board_known_hosts}
mkdir -p "$(dirname "$FPGA_KNOWN_HOSTS")"
[[ -e $FPGA_KNOWN_HOSTS ]] || { : >"$FPGA_KNOWN_HOSTS"; chmod 600 "$FPGA_KNOWN_HOSTS"; }

_FPGA_ASKPASS=""
fpga_ssh_cleanup() {
  if [[ -n ${_FPGA_ASKPASS:-} ]]; then
    rm -f "$_FPGA_ASKPASS"
    _FPGA_ASKPASS=""
  fi
}
trap fpga_ssh_cleanup EXIT
trap 'fpga_ssh_cleanup; exit 130' INT
trap 'fpga_ssh_cleanup; exit 143' TERM

_FPGA_SSH_COMMON=(
  -o StrictHostKeyChecking=accept-new
  -o "UserKnownHostsFile=$FPGA_KNOWN_HOSTS"
  -o "ConnectTimeout=${FPGA_SSH_TIMEOUT:-5}"
  -o LogLevel=ERROR
)

_fpga_key_login_works() {
  ssh "${_FPGA_SSH_COMMON[@]}" -o BatchMode=yes \
      -o PreferredAuthentications=publickey -o PasswordAuthentication=no \
      "$BOARD_USER@$BOARD_IP" true >/dev/null 2>&1
}

_fpga_mode=$BOARD_AUTH
if [[ -n ${SSH_ASKPASS:-} ]]; then
  _fpga_mode=external
elif [[ $_fpga_mode == auto ]]; then
  if _fpga_key_login_works; then _fpga_mode=key; else _fpga_mode=password; fi
fi

case $_fpga_mode in
  key)
    FPGA_SSH_OPTS=("${_FPGA_SSH_COMMON[@]}" -o BatchMode=yes
                   -o PreferredAuthentications=publickey)
    ;;
  external)
    FPGA_SSH_OPTS=("${_FPGA_SSH_COMMON[@]}")
    export SSH_ASKPASS_REQUIRE=${SSH_ASKPASS_REQUIRE:-force}
    ;;
  password)
    _FPGA_ASKPASS=$(mktemp "${TMPDIR:-/tmp}/fpga_ask_XXXXXX")
    chmod 700 "$_FPGA_ASKPASS"
    printf '%s\n' '#!/bin/sh' 'printf "%s\n" "$FPGA_ASKPASS_SECRET"' >"$_FPGA_ASKPASS"
    export FPGA_ASKPASS_SECRET=${BOARD_PASS:-analog}
    export SSH_ASKPASS=$_FPGA_ASKPASS SSH_ASKPASS_REQUIRE=force DISPLAY=${DISPLAY:-:0}
    FPGA_SSH_OPTS=("${_FPGA_SSH_COMMON[@]}"
                   -o PreferredAuthentications=password -o PubkeyAuthentication=no)
    echo "note: key auth unavailable for $BOARD_USER@$BOARD_IP, using password auth" >&2
    ;;
  *)
    echo "error: BOARD_AUTH must be auto, key or password (got '$BOARD_AUTH')" >&2
    return 2 2>/dev/null || exit 2
    ;;
esac

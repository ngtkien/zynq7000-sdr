# Shared Linux GUI/session detection for ofdm-link demo launchers.
# Source this file; do not execute it.
# Sets: DEMO_SESSION (hyprland|wayland|x11|headless), QT_QPA_PLATFORM, DISPLAY/WAYLAND as needed.

ofdm_detect_linux_gui() {
  export PYTHONUNBUFFERED=1

  # macOS: Qt uses cocoa; never force wayland/xcb.
  if [[ "$(uname -s)" == Darwin ]]; then
    DEMO_SESSION=macos
    unset QT_QPA_PLATFORM 2>/dev/null || true
    export DEMO_SESSION
    echo "[ofdm-link] session=macos QT_QPA_PLATFORM=${QT_QPA_PLATFORM:-<qt-default/cocoa>}"
    return 0
  fi

  export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"

  DEMO_SESSION=headless

  # Hyprland (Wayland compositor)
  if [[ -n "${HYPRLAND_INSTANCE_SIGNATURE:-}" ]] || [[ -d /run/user/"$(id -u)"/hypr ]]; then
    if [[ -n "${HYPRLAND_INSTANCE_SIGNATURE:-}" ]] && command -v hyprctl >/dev/null 2>&1; then
      if ! hyprctl version >/dev/null 2>&1; then
        unset HYPRLAND_INSTANCE_SIGNATURE
      fi
    fi
    if [[ -z "${HYPRLAND_INSTANCE_SIGNATURE:-}" ]] && [[ -d /run/user/"$(id -u)"/hypr ]]; then
      while IFS= read -r d; do
        [[ -d "$d" ]] || continue
        cand="$(basename "$d")"
        if command -v hyprctl >/dev/null 2>&1; then
          if HYPRLAND_INSTANCE_SIGNATURE="$cand" hyprctl version >/dev/null 2>&1; then
            export HYPRLAND_INSTANCE_SIGNATURE="$cand"
            break
          fi
        else
          export HYPRLAND_INSTANCE_SIGNATURE="$cand"
          break
        fi
      done < <(find /run/user/"$(id -u)"/hypr -mindepth 1 -maxdepth 1 -type d -printf '%T@ %p\n' 2>/dev/null | sort -rn | awk '{print $2}')
    fi
    if command -v hyprctl >/dev/null 2>&1 && [[ -n "${HYPRLAND_INSTANCE_SIGNATURE:-}" ]]; then
      DEMO_SESSION=hyprland
    fi
  fi

  # Wayland display socket (prefer wayland-0 / wayland-1; skip *.lock)
  if [[ -z "${WAYLAND_DISPLAY:-}" ]]; then
    while IFS= read -r sock; do
      [[ -S "$sock" ]] || continue
      export WAYLAND_DISPLAY="$(basename "$sock")"
      break
    done < <(find "$XDG_RUNTIME_DIR" -maxdepth 1 -type s \( -name 'wayland-?' -o -name 'wayland-[0-9]*' \) 2>/dev/null | sort)
  fi

  # X11 display
  if [[ -z "${DISPLAY:-}" ]]; then
    if [[ -S /tmp/.X11-unix/X1 ]]; then
      export DISPLAY=:1
    elif [[ -S /tmp/.X11-unix/X0 ]]; then
      export DISPLAY=:0
    fi
  fi

  if [[ "$DEMO_SESSION" != hyprland ]]; then
    if [[ -n "${WAYLAND_DISPLAY:-}" ]]; then
      DEMO_SESSION=wayland
    elif [[ -n "${DISPLAY:-}" ]]; then
      DEMO_SESSION=x11
    fi
  fi

  case "$DEMO_SESSION" in
    hyprland|wayland)
      export QT_QPA_PLATFORM="${QT_QPA_PLATFORM:-wayland}"
      ;;
    x11)
      export QT_QPA_PLATFORM="${QT_QPA_PLATFORM:-xcb}"
      ;;
    headless)
      export QT_QPA_PLATFORM="${QT_QPA_PLATFORM:-offscreen}"
      echo "WARNING: no Wayland/X11 display detected; Qt may fail. Run from a desktop session." >&2
      ;;
  esac

  export DEMO_SESSION
  echo "[ofdm-link] session=$DEMO_SESSION QT_QPA_PLATFORM=$QT_QPA_PLATFORM DISPLAY=${DISPLAY:-} WAYLAND_DISPLAY=${WAYLAND_DISPLAY:-}"
}

ofdm_hypr_goto_workspace() {
  local ws="${1:-9}"
  [[ "$DEMO_SESSION" == hyprland ]] || return 0
  command -v hyprctl >/dev/null 2>&1 || return 0
  hyprctl dispatch workspace "$ws" >/dev/null 2>&1 || true
}

ofdm_hypr_pin_titles() {
  local ws="${1:-9}"
  shift || true
  [[ "$DEMO_SESSION" == hyprland ]] || return 0
  command -v hyprctl >/dev/null 2>&1 || return 0
  local py="${PYTHON:-python3}"
  local titles=("$@")
  [[ ${#titles[@]} -gt 0 ]] || titles=("PlutoSky 7020 RX" "PlutoSky 7020 TX" "PlutoSky RX" "PlutoSky TX")
  for _ in 1 2 3 4 5 6; do
    sleep 1
    hyprctl clients -j 2>/dev/null | DEMO_WS="$ws" DEMO_TITLES="$(printf '%s\n' "${titles[@]}")" "$py" - <<'PY' || true
import json, os, subprocess, sys
ws = os.environ["DEMO_WS"]
titles = [t for t in os.environ.get("DEMO_TITLES", "").splitlines() if t]
raw = sys.stdin.read().strip()
if not raw:
    sys.exit(0)
try:
    clients = json.loads(raw)
except ValueError:
    sys.exit(0)
if not isinstance(clients, list):
    sys.exit(0)
for c in clients:
    title = c.get("title") or ""
    if not any(title.startswith(t) for t in titles):
        continue
    cur = str((c.get("workspace") or {}).get("id"))
    if cur == ws:
        continue
    addr = c.get("address")
    if addr:
        subprocess.run(["hyprctl", "dispatch", "movetoworkspacesilent", f"{ws},address:{addr}"], check=False)
PY
  done
}

ofdm_pid_dir() {
  local base="${XDG_RUNTIME_DIR:-/tmp}"
  local dir="$base/ofdm-link-pids-$(id -u)"
  mkdir -p "$dir"
  chmod 700 "$dir" 2>/dev/null || true
  printf '%s\n' "$dir"
}

ofdm_pid_write() {
  local tag="${1:?need tag}"
  local pid="${2:?need pid}"
  local dir
  dir="$(ofdm_pid_dir)"
  printf '%s\n' "$pid" > "$dir/${tag}.pid"
}

ofdm_pid_clear() {
  local tag="${1:?need tag}"
  local expected_pid="${2:-}"
  local dir pf cur
  dir="$(ofdm_pid_dir)"
  pf="$dir/${tag}.pid"
  [[ -f "$pf" ]] || return 0
  if [[ -n "$expected_pid" ]]; then
    cur="$(cat "$pf" 2>/dev/null || true)"
    [[ "$cur" == "$expected_pid" ]] || return 0
  fi
  rm -f "$pf"
}

ofdm_pid_kill() {
  local tag="${1:?need tag}"
  local match="${2:-}"
  local dir pf pid cmdline=""
  dir="$(ofdm_pid_dir)"
  pf="$dir/${tag}.pid"
  [[ -f "$pf" ]] || return 0
  pid="$(cat "$pf" 2>/dev/null || true)"
  if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then
    if [[ -n "$match" ]]; then
      if [[ -r "/proc/$pid/cmdline" ]]; then
        cmdline="$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null || true)"
      else
        cmdline="$(ps -p "$pid" -o args= 2>/dev/null || true)"
      fi
      if [[ "$cmdline" != *"$match"* ]]; then
        rm -f "$pf"
        return 0
      fi
    fi
    kill -TERM "$pid" 2>/dev/null || true
    for _ in 1 2 3 4 5; do
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.1
    done
    if kill -0 "$pid" 2>/dev/null; then
      kill -KILL "$pid" 2>/dev/null || true
    fi
  fi
  rm -f "$pf"
}

ofdm_hypr_prepare_dual() {
  local ws="${1:-}"
  local rx_tag="${2:?need rx_tag}"
  local rx_match="${3:-}"
  local tx_tag="${4:?need tx_tag}"
  local tx_match="${5:-}"
  [[ -n "$ws" ]] && ofdm_hypr_goto_workspace "$ws"
  ofdm_pid_kill "$rx_tag" "$rx_match"
  ofdm_pid_kill "$tx_tag" "$tx_match"
}

ofdm_hypr_finish_dual() {
  local ws="${1:-}"
  local rx_pid="${2:?need rx_pid}"
  local rx_tag="${3:?need rx_tag}"
  local tx_pid="${4:?need tx_pid}"
  local tx_tag="${5:?need tx_tag}"
  local wait_mode="${6:-all}"
  shift 6 || true
  local pin_pid=""
  ofdm_pid_write "$rx_tag" "$rx_pid"
  ofdm_pid_write "$tx_tag" "$tx_pid"
  if [[ -n "$ws" ]]; then
    ofdm_hypr_pin_titles "$ws" "$@" &
    pin_pid=$!
  fi
  trap 'ofdm_pid_clear "'"$rx_tag"'" "'"$rx_pid"'"; ofdm_pid_clear "'"$tx_tag"'" "'"$tx_pid"'"; [[ -n "'"$pin_pid"'" ]] && kill "'"$pin_pid"'" 2>/dev/null || true' RETURN
  if [[ "$wait_mode" == "tx_then_rx" ]]; then
    wait "$tx_pid" || true
    echo "[ofdm-link] TX finished; RX still running (Ctrl-C or close RX window)"
    wait "$rx_pid" || true
  else
    wait "$rx_pid" "$tx_pid" || true
  fi
}

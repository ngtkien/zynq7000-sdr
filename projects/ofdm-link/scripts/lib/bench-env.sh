# Shared bench.env loader for ofdm-link CLI and demo launchers.
# Source this file; do not execute it.
# Explicit caller environment variables always take precedence over bench.env.

ofdm_load_bench_env() {
  local root="${1:?need ofdm-link root}"
  local env_file="$root/bench.env"
  OFDM_BENCH_ENV_LOADED=0
  OFDM_BENCH_ENV_FILE="$env_file"

  if [[ -f "$env_file" ]]; then
    local line key val
    while IFS= read -r line || [[ -n "$line" ]]; do
      # Strip carriage return and leading/trailing whitespace
      line="${line%$'\r'}"
      line="${line#"${line%%[![:space:]]*}"}"
      [[ -z "$line" || "$line" == \#* ]] && continue
      [[ "$line" == export\ * ]] && line="${line#export }"
      [[ "$line" == *=* ]] || continue
      key="${line%%=*}"
      val="${line#*=}"
      key="${key%"${key##*[![:space:]]}"}"
      [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
      # Trim leading/trailing whitespace around value
      val="${val#"${val%%[![:space:]]*}"}"
      val="${val%"${val##*[![:space:]]}"}"
      # Strip matching surrounding quotes (single or double)
      if [[ ${#val} -ge 2 ]]; then
        if [[ "$val" == \"*\" ]] || [[ "$val" == \'*\' ]]; then
          val="${val:1:${#val}-2}"
        fi
      fi
      # Only set if not already set in the caller's environment
      if [[ -z "${!key+x}" ]]; then
        printf -v "$key" '%s' "$val"
        export "${key?}"
      fi
    done < "$env_file"
    OFDM_BENCH_ENV_LOADED=1
  fi

  if [[ -z "${TX_URI:-}" && -n "${TX_IP:-}" ]]; then
    TX_URI="ip:${TX_IP}"
  fi
  if [[ -z "${RX_URI:-}" && -n "${RX_IP:-}" ]]; then
    RX_URI="ip:${RX_IP}"
  fi
  export TX_URI="${TX_URI:-ip:192.168.5.201}"
  export RX_URI="${RX_URI:-ip:192.168.5.200}"
  if [[ -z "${TX_IP:-}" && "$TX_URI" == ip:* ]]; then
    TX_IP="${TX_URI#ip:}"
  fi
  if [[ -z "${RX_IP:-}" && "$RX_URI" == ip:* ]]; then
    RX_IP="${RX_URI#ip:}"
  fi
  export TX_IP="${TX_IP:-}" RX_IP="${RX_IP:-}"
  export OFDM_BENCH_ENV_LOADED OFDM_BENCH_ENV_FILE
}

ofdm_resolve_python() {
  if [[ -n "${PYTHON:-}" ]]; then
    if [[ "$PYTHON" == */* ]]; then
      _ofdm_prepend_path_dir "$(dirname "$PYTHON")"
    fi
    export PYTHON
    return 0
  fi
  export PYTHON="python3"
  return 0
}

_ofdm_prepend_path_dir() {
  local dir="$1"
  [[ -d "$dir" ]] || return 0
  case ":${PATH:-}:" in
    *":$dir:"*) ;;
    *) export PATH="$dir${PATH:+:$PATH}" ;;
  esac
}

ofdm_resolve_gnuradio_python() {
  if [[ -n "${PYTHON:-}" ]]; then
    if [[ "$PYTHON" == */* ]]; then
      _ofdm_prepend_path_dir "$(dirname "$PYTHON")"
    fi
    export PYTHON
    return 0
  fi

  if command -v python3 >/dev/null 2>&1 && \
     python3 -c 'import PyQt5, gnuradio, gnuradio.iio' >/dev/null 2>&1; then
    export PYTHON="python3"
    return 0
  fi

  local candidates=()
  [[ -n "${CONDA_PREFIX:-}" ]] && candidates+=("${CONDA_PREFIX}/bin/python")
  [[ -n "${MAMBA_ROOT_PREFIX:-}" ]] && candidates+=("${MAMBA_ROOT_PREFIX}/envs/gnuradio/bin/python")
  candidates+=(
    "$HOME/mamba/envs/gnuradio/bin/python"
    "$HOME/miniforge3/envs/gnuradio/bin/python"
    "$HOME/mambaforge/envs/gnuradio/bin/python"
    "$HOME/miniconda3/envs/gnuradio/bin/python"
    "$HOME/anaconda3/envs/gnuradio/bin/python"
    "$HOME/radioconda/bin/python"
    "/opt/homebrew/Caskroom/miniforge/base/envs/gnuradio/bin/python"
    "/opt/homebrew/Caskroom/mambaforge/base/envs/gnuradio/bin/python"
    "/opt/radioconda/bin/python"
    "/usr/local/Caskroom/miniforge/base/envs/gnuradio/bin/python"
  )

  local cand
  for cand in "${candidates[@]}"; do
    if [[ -x "$cand" ]] && "$cand" -c 'import PyQt5, gnuradio, gnuradio.iio' >/dev/null 2>&1; then
      export PYTHON="$cand"
      _ofdm_prepend_path_dir "$(dirname "$cand")"
      echo "[ofdm-link] python=$PYTHON (auto-detected GNU Radio env)" >&2
      return 0
    fi
  done

  export PYTHON="python3"
  echo "[ofdm-link] WARNING: GNU Radio + gnuradio.iio + PyQt5 not found in python3 or standard conda/mamba/radioconda paths (PyPI/uv venvs cannot provide gnuradio/gr-iio). Set PYTHON=/path/to/gnuradio/bin/python or add it to projects/ofdm-link/bench.env." >&2
  return 0
}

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

  export TX_URI="${TX_URI:-ip:192.168.5.201}"
  export RX_URI="${RX_URI:-ip:192.168.5.200}"
  export OFDM_BENCH_ENV_LOADED OFDM_BENCH_ENV_FILE
}

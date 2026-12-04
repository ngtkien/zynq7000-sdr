#!/usr/bin/env bash
# 1) Try to capture a fresh RF sample (accepted bench defaults).
# 2) Always rebuild the sendable output/ package with evidence + docs + firmware + host.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPO="$(cd "$ROOT/../.." && pwd)"
# shellcheck source=lib/bench-env.sh
[[ -f "$ROOT/scripts/lib/bench-env.sh" ]] && { source "$ROOT/scripts/lib/bench-env.sh"; ofdm_load_bench_env "$ROOT"; }
if declare -F ofdm_resolve_gnuradio_python >/dev/null; then
  ofdm_resolve_gnuradio_python
else
  PYTHON="${PYTHON:-python3}"
fi
STAMP="$(date +%Y%m%d)"
RUN_NAME="delivery-${STAMP}"
RESULTS="$ROOT/results/gnuradio-live-video-2026-11-27"
TX_URI="${TX_URI:-ip:192.168.5.201}"
RX_URI="${RX_URI:-ip:192.168.5.200}"
DURATION="${VIDEO_TX_DURATION:-30}"
CAPTURED=0

die() { echo "ERROR: $*" >&2; exit 1; }

echo "==> probe boards"
if iio_info -u "$TX_URI" >/tmp/iio-tx.txt 2>&1 && iio_info -u "$RX_URI" >/tmp/iio-rx.txt 2>&1; then
  echo "    TX/RX IIO OK"
  echo "==> fresh RF capture (${DURATION}s, accepted defaults)"
  export RX_URI TX_URI
  # Prefer one-host harness (shared CLOCK_MONOTONIC) when both URIs reachable
  # from this machine. Default URIs in the Python files may still need env.
  cd "$ROOT/rf-demos/qpsk-live-video"
  # Patch harness uses hardcoded RX script URI via env in rx file — set RX_URI env
  # which video_rx.py already reads.
  "$PYTHON" benchmark_video.py "$RUN_NAME" \
    --bit-rate 1024000 \
    --video-fps 8 \
    --max-frame-bytes 10000 \
    --iio-buffer-size 32768 \
    --credit-bytes 4096 \
    --duration "$DURATION" \
    --rx-warmup "${VIDEO_RX_WARMUP:-12}" \
    --tx-uri "$TX_URI" \
    --rx-uri "$RX_URI"
  "$PYTHON" analyze_benchmark.py "$RUN_NAME" \
    --output "$RESULTS/${RUN_NAME}-analyzed.json"
  CAPTURED=1
else
  echo "WARN: boards not reachable ($TX_URI / $RX_URI)."
  echo "      Skip fresh RF capture; packaging prior accepted evidence instead."
  echo "      TX probe:"; sed -n '1,5p' /tmp/iio-tx.txt 2>/dev/null || true
  echo "      RX probe:"; sed -n '1,5p' /tmp/iio-rx.txt 2>/dev/null || true
fi

echo "==> refresh metrics summary from accepted runs"
cd "$ROOT/rf-demos/qpsk-live-video"
ANALYZE_NAMES=(bitrate1024-fps8-credit4 bitrate1024-fps8-credit4-rep2)
if [[ "$CAPTURED" -eq 1 ]]; then
  ANALYZE_NAMES+=("$RUN_NAME")
fi
"$PYTHON" analyze_benchmark.py "${ANALYZE_NAMES[@]}" \
  --output "$RESULTS/delivery-metrics-refresh.json"

echo "==> rebuild full output package (includes evidence)"
INCLUDE_EVIDENCE=1 CAPTURED_RUN="$RUN_NAME" CAPTURED_FLAG="$CAPTURED" \
  "$ROOT/scripts/package-qpsk-live-video-bundle.sh"

echo
echo "Done. Sendable archive under:"
echo "  $REPO/output/plutosky-qpsk-live-video-demo-${STAMP}.tar.gz"
echo "Fresh RF capture this run: $CAPTURED"

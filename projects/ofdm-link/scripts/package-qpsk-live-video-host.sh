#!/usr/bin/env bash
# Build a portable tarball of the QPSK live-video demo (self-contained kit).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPO="$(cd "$ROOT/../.." && pwd)"
STAMP="$(date +%Y%m%d)"
NAME="ofdm-link-live-video-${STAMP}"
DIST="$ROOT/dist"
STAGE="$DIST/$NAME"

rm -rf "$STAGE"
mkdir -p "$STAGE/TX" "$STAGE/RX" "$STAGE/scripts/lib" "$STAGE/samples"

cp -a "$ROOT/rf-demos/qpsk-live-video/stage_monitor.py" "$STAGE/"
cp -a "$ROOT/rf-demos/qpsk-live-video/qpsk_video_common.py" "$STAGE/"
cp -a "$ROOT/rf-demos/qpsk-live-video/TX/video_tx.py" "$STAGE/TX/"
cp -a "$ROOT/rf-demos/qpsk-live-video/TX/video_source_block.py" "$STAGE/TX/"
cp -a "$ROOT/rf-demos/qpsk-live-video/RX/video_rx.py" "$STAGE/RX/"
cp -a "$ROOT/rf-demos/qpsk-live-video/RX/video_receiver_block.py" "$STAGE/RX/"
cp -a "$ROOT/rf-demos/qpsk-live-video/DEMO-KIT.md" "$STAGE/README.md"
cp -a "$ROOT/docs/live-video-datapath.md" "$STAGE/DATAPATH.md"
cp -a "$ROOT/docs/live-video-streaming-demo.md" "$STAGE/OPERATOR.md"
cp -a "$ROOT/scripts/lib/bench-env.sh" "$STAGE/scripts/lib/"
cp -a "$ROOT/scripts/lib/linux-gui-env.sh" "$STAGE/scripts/lib/"
cp -a "$ROOT/scripts/run-qpsk-live-video-tx.sh" "$STAGE/scripts/"
cp -a "$ROOT/scripts/run-qpsk-live-video-rx.sh" "$STAGE/scripts/"

# Sample clip: prefer projects/samples, else existing TX symlink target.
SAMPLE_SRC=""
for cand in \
  "$REPO/projects/samples/sample.mp4" \
  "$ROOT/../samples/sample.mp4" \
  "$ROOT/rf-demos/qpsk-live-video/TX/sample.mp4"
do
  if [[ -f "$cand" ]]; then
    SAMPLE_SRC="$cand"
    break
  fi
done
if [[ -n "$SAMPLE_SRC" ]]; then
  cp -aL "$SAMPLE_SRC" "$STAGE/samples/sample.mp4"
else
  echo "WARNING: sample.mp4 not found; package will need --video-file or --source-mode test" >&2
fi

# Rewrite launcher paths for packaged layout (TX/ RX/ samples/ at package root).
# Packaged ROOT == package top (scripts live in scripts/).
sed -i \
  -e 's|TX_DIR="$ROOT/rf-demos/qpsk-live-video/TX"|TX_DIR="$ROOT/TX"|' \
  -e 's|PROJECTS="$(cd "$ROOT/.." && pwd)"|PROJECTS="$ROOT"|' \
  -e 's|DEFAULT_MP4="$PROJECTS/samples/sample.mp4"|DEFAULT_MP4="$ROOT/samples/sample.mp4"|' \
  -e 's|"$PROJECTS/samples/|"$ROOT/samples/|g' \
  "$STAGE/scripts/run-qpsk-live-video-tx.sh"
sed -i \
  -e 's|RX_DIR="$ROOT/rf-demos/qpsk-live-video/RX"|RX_DIR="$ROOT/RX"|' \
  "$STAGE/scripts/run-qpsk-live-video-rx.sh"

# Soften monorepo-only links inside shipped docs.
sed -i \
  -e 's|](live-video-datapath\.md)|](DATAPATH.md)|g' \
  -e 's|](\.\./docs/live-video-datapath\.md)|](DATAPATH.md)|g' \
  -e 's|](live-video-streaming-demo\.md)|](OPERATOR.md)|g' \
  -e 's|](\.\./docs/live-video-streaming-demo\.md)|](OPERATOR.md)|g' \
  -e 's|projects/ofdm-link/scripts/|scripts/|g' \
  -e 's|projects/samples/|samples/|g' \
  -e 's|projects/ofdm-link/rf-demos/qpsk-live-video/||g' \
  "$STAGE/README.md" "$STAGE/DATAPATH.md" "$STAGE/OPERATOR.md"

cat > "$STAGE/run-tx.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
export VIDEO_FILE="${VIDEO_FILE:-$HERE/samples/sample.mp4}"
exec "$HERE/scripts/run-qpsk-live-video-tx.sh" "$@"
EOF

cat > "$STAGE/run-rx.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
exec "$HERE/scripts/run-qpsk-live-video-rx.sh" "$@"
EOF

cat > "$STAGE/config.example.env" <<'EOF'
# Copy to config.env and:  set -a; source ./config.env; set +a
# TX_URI=ip:192.168.5.201
# RX_URI=ip:192.168.5.200
# VIDEO_TX_DURATION=30
# VIDEO_SOURCE_MODE=file
# VIDEO_FILE=samples/sample.mp4
EOF

cat > "$STAGE/check-deps.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
ok=1
need() {
  if command -v "$1" >/dev/null 2>&1; then
    echo "OK  $1"
  else
    echo "MISSING  $1"
    ok=0
  fi
}
need python3
need iio_info
python3 - <<'PY' || ok=0
import importlib, sys
for m in ("gnuradio", "gnuradio.iio", "PyQt5", "numpy"):
    try:
        importlib.import_module(m)
        print("OK ", m)
    except Exception as e:
        print("MISSING ", m, ":", e)
        sys.exit(1)
PY
if [[ "${1:-}" == "--tx" ]] || [[ -z "${1:-}" ]]; then
  need ffmpeg || true
  if ! command -v ffmpeg >/dev/null 2>&1; then
    echo "NOTE  ffmpeg required only for MP4 (--source-mode file); use --source-mode test without it"
  fi
fi
[[ "$ok" -eq 1 ]]
EOF

chmod +x "$STAGE/run-tx.sh" "$STAGE/run-rx.sh" "$STAGE/check-deps.sh" \
  "$STAGE/scripts/run-qpsk-live-video-tx.sh" "$STAGE/scripts/run-qpsk-live-video-rx.sh"

mkdir -p "$DIST"
TAR="$DIST/${NAME}.tar.gz"
tar -C "$DIST" -czf "$TAR" "$NAME"
echo "Wrote $TAR"
echo "Also staged at $STAGE"
echo
echo "On another machine:"
echo "  tar -xzf $(basename "$TAR")"
echo "  cd $NAME"
echo "  ./check-deps.sh"
echo "  # RX first:"
echo "  ./run-rx.sh --rx-uri ip:<rx>"
echo "  # then TX:"
echo "  ./run-tx.sh --duration 30 --tx-uri ip:<tx>"

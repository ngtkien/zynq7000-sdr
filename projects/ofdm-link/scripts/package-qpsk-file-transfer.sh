#!/usr/bin/env bash
# Build a portable tarball of the QPSK file-transfer demo for other Linux PCs.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
STAMP="$(date +%Y%m%d)"
NAME="ofdm-link-file-transfer-${STAMP}"
DIST="$ROOT/dist"
STAGE="$DIST/$NAME"

rm -rf "$STAGE"
mkdir -p "$STAGE/TX" "$STAGE/RX" "$STAGE/scripts/lib"

cp -a "$ROOT/rf-demos/qpsk-file-transfer/qpsk_file_proto.py" "$STAGE/"
cp -a "$ROOT/rf-demos/qpsk-file-transfer/TX/file_tx.py" "$STAGE/TX/"
cp -a "$ROOT/rf-demos/qpsk-file-transfer/TX/file_framer_block.py" "$STAGE/TX/"
cp -a "$ROOT/rf-demos/qpsk-file-transfer/TX/sample.jpg" "$STAGE/TX/"
cp -a "$ROOT/rf-demos/qpsk-file-transfer/RX/file_rx.py" "$STAGE/RX/"
cp -a "$ROOT/rf-demos/qpsk-file-transfer/RX/file_deframer_block.py" "$STAGE/RX/"
cp -a "$ROOT/rf-demos/qpsk-file-transfer/check-deps.sh" "$STAGE/"
cp -a "$ROOT/rf-demos/qpsk-file-transfer/README.md" "$STAGE/"
cp -a "$ROOT/scripts/lib/bench-env.sh" "$STAGE/scripts/lib/"
cp -a "$ROOT/scripts/lib/linux-gui-env.sh" "$STAGE/scripts/lib/"
cp -a "$ROOT/scripts/run-qpsk-file-transfer.sh" "$STAGE/scripts/"
cp -a "$ROOT/scripts/run-qpsk-file-transfer-ws9.sh" "$STAGE/scripts/"

# Packaged layout uses TX/ RX/ at package root (not rf-demos/qpsk-file-transfer/).
sed -i \
  -e 's|rf-demos/qpsk-file-transfer/TX|TX|g' \
  -e 's|rf-demos/qpsk-file-transfer/RX|RX|g' \
  -e 's|ROOT/../samples|ROOT/samples|g' \
  "$STAGE/scripts/run-qpsk-file-transfer.sh"

cat > "$STAGE/run.sh" <<'EOF'
#!/usr/bin/env bash
# Portable entrypoint for another Linux PC.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
exec "$HERE/scripts/run-qpsk-file-transfer.sh" "$@"
EOF

cat > "$STAGE/config.example.env" <<'EOF'
# Copy to config.env and:  set -a; source ./config.env; set +a; ./run.sh
# TX_URI=ip:192.168.5.201
# RX_URI=ip:192.168.5.200
# TX_FILE=sample.jpg
# AUTO_TX_DELAY=12
EOF

chmod +x "$STAGE/run.sh" "$STAGE/check-deps.sh" \
  "$STAGE/scripts/run-qpsk-file-transfer.sh" "$STAGE/scripts/run-qpsk-file-transfer-ws9.sh"

mkdir -p "$DIST"
TAR="$DIST/${NAME}.tar.gz"
tar -C "$DIST" -czf "$TAR" "$NAME"
# Keep extracted tree for local inspection; tarball is the shareable artifact.
echo "Wrote $TAR"
echo "Also staged at $STAGE"
echo
echo "On the other PC:"
echo "  tar -xzf $(basename "$TAR")"
echo "  cd $NAME"
echo "  ./check-deps.sh"
echo "  ./run.sh --tx-uri ip:<tx> --rx-uri ip:<rx>"

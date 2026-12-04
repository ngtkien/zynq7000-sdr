#!/usr/bin/env bash
# Verify host packages needed by the portable file-transfer demo.
set -euo pipefail
ok=1
need() {
  if command -v "$1" >/dev/null 2>&1; then
    echo "OK  $1 ($("$1" --version 2>&1 | head -1 | tr -d '\r'))"
  else
    echo "MISS $1"
    ok=0
  fi
}
PYTHON="${PYTHON:-python3}"
need "$PYTHON"
if command -v ffmpeg >/dev/null 2>&1; then
  echo "OK  ffmpeg"
else
  echo "MISS ffmpeg (optional; only needed to make sample.jpg from mp4)"
fi

"$PYTHON" - <<'PY' || ok=0
import importlib, sys
mods = [
    ('gnuradio', 'GNU Radio'),
    ('gnuradio.qtgui', 'gnuradio.qtgui'),
    ('gnuradio.digital', 'gnuradio.digital'),
    ('gnuradio.iio', 'gr-iio / gnuradio iio'),
    ('PyQt5', 'PyQt5'),
    ('sip', 'sip'),
    ('numpy', 'numpy'),
]
failed = False
for mod, label in mods:
    try:
        importlib.import_module(mod)
        print(f'OK  python:{label}')
    except Exception as exc:
        print(f'MISS python:{label} ({exc})')
        failed = True
sys.exit(1 if failed else 0)
PY

if command -v iio_info >/dev/null 2>&1; then
  echo "OK  iio_info"
else
  echo "MISS iio_info (libiio tools) — optional but useful"
fi

echo
if [[ "$ok" -eq 1 ]]; then
  echo "Dependencies look ready."
  exit 0
fi
echo "Install tips:"
echo "  Arch/CachyOS:  sudo pacman -S gnuradio libiio python-pyqt5 ffmpeg"
echo "  Ubuntu/Debian: sudo apt install gnuradio gr-iio libiio-utils python3-pyqt5 ffmpeg"
echo "  Fedora:        sudo dnf install gnuradio libiio python3-qt5 ffmpeg"
exit 1

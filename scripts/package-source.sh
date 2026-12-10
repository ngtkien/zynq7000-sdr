#!/usr/bin/env bash
# Package clean, portable, publish-safe source tree of zynq7000-sdr into a .tar.gz archive.
#
# Usage:
#   scripts/package-source.sh [--out <path.tar.gz>] [--no-verify]
#
# Outputs (by default under output/):
#   output/zynq7000-sdr-source-YYYYMMDD.tar.gz
#   output/zynq7000-sdr-source-YYYYMMDD.tar.gz.sha256
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$SCRIPT_DIR/.." && pwd)

OUT=""
VERIFY=1

usage() {
  cat <<'EOF'
Usage: scripts/package-source.sh [OPTIONS]

Options:
  --out <path.tar.gz>   Output tarball path (default: output/zynq7000-sdr-source-YYYYMMDD.tar.gz)
  --verify              Extract and audit the generated archive in a temporary directory (default)
  --no-verify           Skip extraction verification
  -h, --help            Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --out)
      [[ $# -ge 2 ]] || { echo "error: --out requires a path" >&2; exit 2; }
      OUT=$2
      shift 2
      ;;
    --out=*)
      OUT=${1#--out=}
      shift
      ;;
    --verify)
      VERIFY=1
      shift
      ;;
    --no-verify)
      VERIFY=0
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "error: unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

command -v git >/dev/null 2>&1 || { echo "error: git is required" >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "error: python3 is required" >&2; exit 1; }
command -v tar >/dev/null 2>&1 || { echo "error: tar is required" >&2; exit 1; }
command -v sha256sum >/dev/null 2>&1 || { echo "error: sha256sum is required" >&2; exit 1; }

if [[ -z "$OUT" ]]; then
  OUT="$ROOT/output/zynq7000-sdr-source-$(date +%Y%m%d).tar.gz"
elif [[ "$OUT" != /* ]]; then
  OUT="$PWD/$OUT"
fi

mkdir -p "$(dirname "$OUT")"
OUT_DIR=$(cd "$(dirname "$OUT")" && pwd)
OUT_ABS="$OUT_DIR/$(basename "$OUT")"
SHA_ABS="${OUT_ABS}.sha256"

TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/zynq7000-sdr-pkg.XXXXXX")
trap 'rm -rf "$TMP_DIR"' EXIT

MANIFEST="$TMP_DIR/files.z"
COUNTS="$TMP_DIR/counts.txt"

python3 - "$ROOT" "$MANIFEST" "$COUNTS" <<'PY'
import os
import subprocess
import sys

root, manifest_path, counts_path = sys.argv[1], sys.argv[2], sys.argv[3]

def git_z(args):
    out = subprocess.check_output(['git', '-C', root] + args)
    return [p.decode('utf-8', errors='surrogateescape') for p in out.split(b'\0') if p]

tracked = git_z(['ls-files', '-z'])
untracked = git_z(['ls-files', '--others', '--exclude-standard', '-z'])
candidates = sorted(set(tracked + untracked))

keep_results = {
    'projects/ofdm-link/results/ref_stf16_openofdm.csv',
    'projects/ofdm-link/results/ref_ltf_openofdm.csv',
}

excluded_prefixes = (
    'repos/',
    'thirdparty/',
    'docs/pdf/',
    'docs/wiki/',
    'projects/wifi6-zed-lab/',
    'output/',
    'build/',
    '.cache/',
    '.backup/',
    'projects/ofdm-link/dist/',
    'projects/ofdm-link/rf-demos/ofdm-ota/.cache/',
)

forbidden_exts = (
    '.bit',
    '.bit.bin',
    '.xsa',
    '.hdf',
    '.ltx',
    '.lic',
    '.pem',
    '.key',
    '.so',
    '.pyc',
    '.pyo',
)

forbidden_basenames = {
    '.env',
    'build-machine.env',
    'bench.env',
    'lab-nodes.env',
}

selected = []
skipped_missing = 0
skipped_policy = 0

for rel in candidates:
    rel = rel.lstrip('./') if rel.startswith('./') else rel
    full = os.path.join(root, rel)
    if not os.path.lexists(full):
        skipped_missing += 1
        continue

    if rel.startswith('projects/ofdm-link/results/') and rel not in keep_results:
        skipped_policy += 1
        continue

    if any(rel == p.rstrip('/') or rel.startswith(p) for p in excluded_prefixes):
        skipped_policy += 1
        continue

    parts = rel.split('/')
    if '__pycache__' in parts:
        skipped_policy += 1
        continue

    base = parts[-1]
    if base in forbidden_basenames or (base.startswith('.env.') and not base.endswith('.env.example')):
        skipped_policy += 1
        continue

    if any(rel.endswith(ext) for ext in forbidden_exts):
        skipped_policy += 1
        continue

    selected.append(rel)

with open(manifest_path, 'wb') as fh:
    for rel in selected:
        fh.write(rel.encode('utf-8', errors='surrogateescape') + b'\0')

with open(counts_path, 'w', encoding='utf-8') as fh:
    fh.write(f"selected={len(selected)} skipped_missing={skipped_missing} skipped_policy={skipped_policy}\n")
PY

read -r COUNT_INFO < "$COUNTS"
echo "package-source: $COUNT_INFO"

tar -C "$ROOT" \
  --sort=name \
  --owner=0 --group=0 --numeric-owner \
  --transform='s|^|zynq7000-sdr/|' \
  --null -T "$MANIFEST" \
  -czf "$OUT_ABS"

(
  cd "$OUT_DIR"
  sha256sum "$(basename "$OUT_ABS")" > "$(basename "$SHA_ABS")"
)

if [[ "$VERIFY" -eq 1 ]]; then
  EXTRACT_DIR="$TMP_DIR/verify"
  mkdir -p "$EXTRACT_DIR"
  tar -xzf "$OUT_ABS" -C "$EXTRACT_DIR"
  PKG_ROOT="$EXTRACT_DIR/zynq7000-sdr"
  [[ -d "$PKG_ROOT" ]] || { echo "error: missing zynq7000-sdr/ prefix in archive" >&2; exit 1; }

  python3 - "$PKG_ROOT" <<'PY'
import os
import re
import socket
import sys

pkg_root = sys.argv[1]
hostname = socket.gethostname()
cur_user = os.environ.get('USER', '')

allowed_home_names = {'petalinux', '*', '<user>'}
rx_home = re.compile(r'/home/([A-Za-z0-9._*<>-]+)')
rx_users_mac = re.compile(r'/Users/[A-Za-z0-9._-]+')
rx_file_uri = re.compile(r'file:' r'///')
rx_host = re.compile(re.escape(hostname), re.I) if len(hostname) > 2 else None
rx_secrets = [
    re.compile(r'-----BEGIN (?:OPENSSH |RSA |EC )?PRIVATE KEY-----'),
    re.compile(r'XILINXD_LICENSE_FILE=[A-Za-z0-9/].+'),
    re.compile(r'LM_LICENSE_FILE=[A-Za-z0-9/].+'),
    re.compile(r'AKIA[0-9A-Z]{16}'),
    re.compile(r'ghp_[A-Za-z0-9]{20,}'),
    re.compile(r'github_pat_[A-Za-z0-9_]{20,}'),
    re.compile(r'xox[baprs]-[A-Za-z0-9-]{10,}'),
]
forbidden_exts = ('.bit', '.bit.bin', '.xsa', '.hdf', '.ltx', '.lic', '.pem', '.key', '.so')
forbidden_names = {'.env', 'build-machine.env', 'bench.env', 'lab-nodes.env'}

errors = []
file_count = 0

for dirpath, dirnames, filenames in os.walk(pkg_root):
    for name in filenames + dirnames:
        full = os.path.join(dirpath, name)
        rel = os.path.relpath(full, pkg_root)
        if os.path.islink(full):
            target = os.readlink(full)
            if os.path.isabs(target):
                errors.append(f"absolute symlink: {rel} -> {target}")
            elif not os.path.exists(os.path.join(dirpath, target)):
                errors.append(f"broken symlink: {rel} -> {target}")
            continue
        if os.path.isdir(full):
            continue

        file_count += 1
        if name in forbidden_names or (name.startswith('.env.') and not name.endswith('.env.example')):
            errors.append(f"forbidden env file: {rel}")
        if any(rel.endswith(ext) for ext in forbidden_exts):
            errors.append(f"forbidden binary/secret extension: {rel}")

        try:
            raw = open(full, 'rb').read()
        except Exception as exc:
            errors.append(f"unreadable file {rel}: {exc}")
            continue
        if b'\x00' in raw[:4096]:
            continue
        text = raw.decode('utf-8', errors='replace')
        for lineno, line in enumerate(text.splitlines(), 1):
            for m in rx_home.finditer(line):
                who = m.group(1)
                if who not in allowed_home_names or (cur_user and who == cur_user):
                    errors.append(f"host /home path in {rel}:{lineno}: {m.group(0)}")
            if rx_users_mac.search(line):
                errors.append(f"/Users path in {rel}:{lineno}")
            if rx_file_uri.search(line):
                errors.append(f"file URI in {rel}:{lineno}")
            if rx_host and rx_host.search(line):
                errors.append(f"hostname '{hostname}' in {rel}:{lineno}")
            for srx in rx_secrets:
                if srx.search(line):
                    errors.append(f"secret pattern in {rel}:{lineno}")

if errors:
    for err in errors[:30]:
        print(f"verify FAIL: {err}", file=sys.stderr)
    if len(errors) > 30:
        print(f"... (+{len(errors)-30} more)", file=sys.stderr)
    sys.exit(1)

print(f"package-source: verified {file_count} files clean (0 leaks, 0 broken/abs symlinks)")
PY
fi

SIZE_BYTES=$(stat -c '%s' "$OUT_ABS")
SIZE_HUMAN=$(du -h "$OUT_ABS" | awk '{print $1}')
echo "package-source: archive=$OUT_ABS ($SIZE_HUMAN, ${SIZE_BYTES} bytes)"
echo "package-source: sha256=$(awk '{print $1}' "$SHA_ABS") ($SHA_ABS)"

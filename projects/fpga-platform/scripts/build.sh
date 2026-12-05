#!/usr/bin/env bash
# fpga-platform batch build: vivado -mode batch for one board/profile.
# Usage: build.sh [--project-only] [--with-libs] [--threads N] [--jobs J] [board] [profile]
#   --project-only  create Vivado project + block design only (no synth/impl)
#   --with-libs     build missing ADI library IPs before the Vivado step
#   --threads N     override ADI_MAX_THREADS (auto-throttled from host CPU/RAM by default)
#   --jobs J        override ADI_MAX_OOC_JOBS (auto-throttled from host CPU/RAM by default)
# Defaults: plutosky_7020 bypass
set -euo pipefail

PROJECT_ONLY=0
WITH_LIBS=0
CLI_THREADS=""
CLI_JOBS=""
while [[ $# -gt 0 ]]; do
  case $1 in
    --project-only)
      PROJECT_ONLY=1
      shift
      ;;
    --with-libs)
      WITH_LIBS=1
      shift
      ;;
    --threads)
      [[ $# -ge 2 ]] || { echo "missing value for --threads" >&2; exit 2; }
      CLI_THREADS=$2
      shift 2
      ;;
    --jobs)
      [[ $# -ge 2 ]] || { echo "missing value for --jobs" >&2; exit 2; }
      CLI_JOBS=$2
      shift 2
      ;;
    -h|--help)
      sed -n '2,10p' "$0" | sed 's/^# \?//'
      exit 0
      ;;
    --)
      shift
      break
      ;;
    -*)
      echo "unknown option: $1" >&2
      exit 2
      ;;
    *)
      break
      ;;
  esac
done

BOARD=${1:-plutosky_7020}
PROFILE=${2:-bypass}
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
BOARDDIR=$ROOT/projects/fpga-platform/boards/$BOARD
BUILD=${FPGA_BUILD_DIR:-$ROOT/output/fpga-platform/${BOARD}-${PROFILE}}

[[ -d $BOARDDIR ]] || { echo "unknown board: $BOARD"; exit 1; }

export ADI_HDL_DIR=$ROOT/thirdparty/analogdevicesinc/hdl
export FPGA_PLATFORM_DIR=$ROOT/projects/fpga-platform
export FPGA_PLATFORM_PROFILE=$PROFILE
export ADI_IGNORE_VERSION_CHECK=1
export REQUIRED_VIVADO_VERSION=2026.1
# shellcheck source=projects/fpga-platform/scripts/adi-libs.sh
source "$ROOT/projects/fpga-platform/scripts/adi-libs.sh"
if missing=$(fpga_platform_adi_ips_missing "$ADI_HDL_DIR"); [[ -n "$missing" ]]; then
  if [[ $WITH_LIBS -eq 1 ]]; then
    "$ROOT/projects/fpga-platform/scripts/build-libs.sh"
  else
    fpga_platform_require_adi_libs
  fi
fi
# shellcheck source=projects/fpga-platform/scripts/vivado-env.sh
source "$ROOT/projects/fpga-platform/scripts/vivado-env.sh"
fpga_platform_prepare_vivado

mkdir -p "$BUILD"
cp "$BOARDDIR"/system_project.tcl "$BOARDDIR"/system_bd.tcl \
   "$BOARDDIR"/system_top.v "$BOARDDIR"/system_constr.xdc "$BUILD/"

cd "$BUILD"
if [[ $PROJECT_ONLY -eq 1 ]]; then
  export FPGA_PLATFORM_PROJECT_ONLY=1
  log_tag=project
  echo "== fpga-platform project-only: $BOARD/$PROFILE"
else
  log_tag=build
  export ADI_GENERATE_UTILIZATION=1
  [[ -n "$CLI_JOBS" ]] && export ADI_MAX_OOC_JOBS="$CLI_JOBS"
  [[ -n "$CLI_THREADS" ]] && export ADI_MAX_THREADS="$CLI_THREADS"

  total_cores=$(nproc)
  load1=$(awk '{print $1}' /proc/loadavg 2>/dev/null || echo "0.0")
  mem_avail_mb=$(awk '/^MemAvailable:/ {printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo "8192")
  running_vivado=$(pgrep -xc vivado 2>/dev/null || true)
  running_vivado=${running_vivado:-0}

  read -r auto_jobs auto_threads <<<"$(python3 - "$total_cores" "$load1" "$mem_avail_mb" "$running_vivado" <<'PY'
import math, sys
cores = int(sys.argv[1])
load1 = float(sys.argv[2])
mem_mb = int(sys.argv[3])
other_vivado = int(sys.argv[4])

avail_cores = max(2, int(math.floor((cores - math.ceil(load1)) * 0.6)))
if mem_mb < 6144 or load1 >= (cores / 2.0) or other_vivado > 0:
    jobs = 1
else:
    jobs_mem = max(1, (mem_mb - 4096) // 2500)
    jobs = min(2, jobs_mem)

budget = min(8, avail_cores)
threads = max(2, budget // jobs)
if jobs == 1 and load1 < (cores / 3.0) and other_vivado == 0 and mem_mb >= 8192:
    threads = min(6, max(2, avail_cores))
else:
    threads = min(4, threads)
print(f"{jobs} {threads}")
PY
)"
  if [[ -z "${ADI_MAX_OOC_JOBS:-}" ]]; then
    export ADI_MAX_OOC_JOBS="$auto_jobs"
  fi
  if [[ -z "${ADI_MAX_THREADS:-}" ]]; then
    export ADI_MAX_THREADS="$auto_threads"
  fi
  echo "== fpga-platform build: $BOARD/$PROFILE"
  echo "== host workload: cores=$total_cores, load1=$load1, mem_avail=$mem_avail_mb MiB, running_vivado=$running_vivado -> jobs=$ADI_MAX_OOC_JOBS, threads=$ADI_MAX_THREADS =="
fi
echo "   build dir: $BUILD"
echo "   adi hdl:   $ADI_HDL_DIR ($(git -C "$ADI_HDL_DIR" rev-parse --short HEAD 2>/dev/null))"
NICE_CMD=(nice -n "${FPGA_VIVADO_NICE:-10}")
if command -v ionice >/dev/null 2>&1; then
  NICE_CMD+=(ionice -c 2 -n 7)
fi
"${NICE_CMD[@]}" vivado -mode batch -source system_project.tcl -notrace \
  -log "$BUILD/vivado-${log_tag}.log" -journal "$BUILD/vivado-${log_tag}.jou"
if [[ $PROJECT_ONLY -eq 1 ]]; then
  xpr=$(find "$BUILD" -maxdepth 2 -name '*.xpr' | head -1)
  echo "== project ready in $BUILD"
  [[ -n $xpr ]] && echo "   GUI: vivado \"$xpr\""
else
  BIT_FILE=$BUILD/plutosky_7020.runs/impl_1/system_top.bit
  if [[ -f "$BIT_FILE" ]]; then
    mkdir -p "$BUILD/release"
    python3 - "$BIT_FILE" "$BUILD/release/system_top.bit.bin" <<'PY'
import sys
src, dst = sys.argv[1], sys.argv[2]
with open(src, 'rb') as fh:
    data = fh.read()
sync = data.find(b'\xaa\x99\x55\x66')
if sync < 0:
    sys.exit("sync word not found — not a valid .bit file")
payload = data[sync:]
pad = (-len(payload)) % 4
if pad:
    payload += b'\x00' * pad
out = bytearray()
for i in range(0, len(payload), 4):
    out += payload[i:i+4][::-1]
with open(dst, 'wb') as fh:
    fh.write(bytes(out))
print(f"   bit.bin written: {dst} ({len(out)} bytes)")
PY
  fi
  echo "== build finished, artifacts in $BUILD"
fi

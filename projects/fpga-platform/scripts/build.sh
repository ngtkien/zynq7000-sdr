#!/usr/bin/env bash
# fpga-platform batch build: vivado -mode batch for one board/profile.
# Usage: build.sh [--project-only | --synth-only] [--with-libs] [--threads N] [--jobs J] [cgroup opts] [board] [profile]
#   --project-only       create Vivado project + block design only (no synth/impl)
#   --synth-only         run synthesis + constraint/CDC/timing audit reports only (no impl/bitstream)
#   --with-libs          build missing ADI library IPs before the Vivado step
#   --threads N          override ADI_MAX_THREADS (auto-throttled from host CPU/RAM by default)
#   --jobs J             override ADI_MAX_OOC_JOBS (auto-throttled from host CPU/RAM by default)
#   --cpu-quota PCT      systemd cgroup CPUQuota (default ${FPGA_VIVADO_CPU_QUOTA:-300%})
#   --mem-high SIZE      systemd cgroup MemoryHigh throttle (default ${FPGA_VIVADO_MEM_HIGH:-7G})
#   --mem-max SIZE       systemd cgroup MemoryMax hard ceiling (default ${FPGA_VIVADO_MEM_MAX:-9G})
#   --swap-max SIZE      systemd cgroup MemorySwapMax ceiling (default ${FPGA_VIVADO_SWAP_MAX:-1G})
#   --no-cgroup          run without systemd-run cgroup isolation (fallback to nice/ionice)
# Defaults: plutosky_7020 bypass
set -euo pipefail

PROJECT_ONLY=0
SYNTH_ONLY=0
WITH_LIBS=0
CLI_THREADS=""
CLI_JOBS=""
CPU_QUOTA=${FPGA_VIVADO_CPU_QUOTA:-300%}
MEM_HIGH=${FPGA_VIVADO_MEM_HIGH:-7G}
MEM_MAX=${FPGA_VIVADO_MEM_MAX:-9G}
SWAP_MAX=${FPGA_VIVADO_SWAP_MAX:-1G}
USE_CGROUP=1
while [[ $# -gt 0 ]]; do
  case $1 in
    --project-only)
      PROJECT_ONLY=1
      shift
      ;;
    --synth-only)
      SYNTH_ONLY=1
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
    --cpu-quota)
      [[ $# -ge 2 ]] || { echo "missing value for --cpu-quota" >&2; exit 2; }
      CPU_QUOTA=$2
      shift 2
      ;;
    --mem-high)
      [[ $# -ge 2 ]] || { echo "missing value for --mem-high" >&2; exit 2; }
      MEM_HIGH=$2
      shift 2
      ;;
    --mem-max)
      [[ $# -ge 2 ]] || { echo "missing value for --mem-max" >&2; exit 2; }
      MEM_MAX=$2
      shift 2
      ;;
    --swap-max)
      [[ $# -ge 2 ]] || { echo "missing value for --swap-max" >&2; exit 2; }
      SWAP_MAX=$2
      shift 2
      ;;
    --no-cgroup)
      USE_CGROUP=0
      shift
      ;;
    -h|--help)
      sed -n '2,14p' "$0" | sed 's/^# \?//'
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

if [[ $PROJECT_ONLY -eq 1 && $SYNTH_ONLY -eq 1 ]]; then
  echo "error: --project-only and --synth-only are mutually exclusive" >&2
  exit 2
fi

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
if missing=$(fpga_platform_adi_ips_missing "$ADI_HDL_DIR" "$BOARD"); [[ -n "$missing" ]]; then
  if [[ $WITH_LIBS -eq 1 ]]; then
    "$ROOT/projects/fpga-platform/scripts/build-libs.sh" "$BOARD"
  else
    fpga_platform_require_adi_libs "$BOARD"
  fi
fi
# shellcheck source=projects/fpga-platform/scripts/vivado-env.sh
source "$ROOT/projects/fpga-platform/scripts/vivado-env.sh"
fpga_platform_prepare_vivado

mkdir -p "$BUILD"
cp "$BOARDDIR"/system_project.tcl "$BOARDDIR"/system_bd.tcl \
   "$BOARDDIR"/system_top.v "$BOARDDIR"/system_constr*.xdc "$BUILD/"

cd "$BUILD"
if [[ $PROJECT_ONLY -eq 1 ]]; then
  export FPGA_PLATFORM_PROJECT_ONLY=1
  log_tag=project
  echo "== fpga-platform project-only: $BOARD/$PROFILE"
else
  if [[ $SYNTH_ONLY -eq 1 ]]; then
    export FPGA_PLATFORM_SYNTH_ONLY=1
    log_tag=synth
  else
    log_tag=build
  fi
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
  if [[ $SYNTH_ONLY -eq 1 ]]; then
    echo "== fpga-platform synth-only: $BOARD/$PROFILE"
  else
    echo "== fpga-platform build: $BOARD/$PROFILE"
  fi
  echo "== host workload: cores=$total_cores, load1=$load1, mem_avail=$mem_avail_mb MiB, running_vivado=$running_vivado -> jobs=$ADI_MAX_OOC_JOBS, threads=$ADI_MAX_THREADS =="
fi
echo "   build dir: $BUILD"
echo "   adi hdl:   $ADI_HDL_DIR ($(git -C "$ADI_HDL_DIR" rev-parse --short HEAD 2>/dev/null))"
if [[ $USE_CGROUP -eq 1 ]] && command -v systemd-run >/dev/null 2>&1 && systemd-run --user --scope -- true >/dev/null 2>&1; then
  echo "== cgroup limits: CPUQuota=$CPU_QUOTA, MemoryHigh=$MEM_HIGH, MemoryMax=$MEM_MAX, MemorySwapMax=$SWAP_MAX =="
  RUNNER_CMD=(
    systemd-run --user --scope
    "--unit=vivado-${BOARD}-${PROFILE}-$$"
    -p "CPUQuota=$CPU_QUOTA"
    -p "MemoryHigh=$MEM_HIGH"
    -p "MemoryMax=$MEM_MAX"
    -p "MemorySwapMax=$SWAP_MAX"
    --
    nice -n "${FPGA_VIVADO_NICE:-15}"
  )
else
  echo "== cgroup limits: unavailable/disabled (fallback to nice=${FPGA_VIVADO_NICE:-15}) =="
  RUNNER_CMD=(nice -n "${FPGA_VIVADO_NICE:-15}")
fi
if command -v ionice >/dev/null 2>&1; then
  RUNNER_CMD+=(ionice -c 3)
fi
"${RUNNER_CMD[@]}" vivado -mode batch -source system_project.tcl -notrace \
  -log "$BUILD/vivado-${log_tag}.log" -journal "$BUILD/vivado-${log_tag}.jou"
if [[ $PROJECT_ONLY -eq 1 ]]; then
  xpr=$(find "$BUILD" -maxdepth 2 -name '*.xpr' | head -1)
  echo "== project ready in $BUILD"
  [[ -n $xpr ]] && echo "   GUI: vivado \"$xpr\""
elif [[ $SYNTH_ONLY -eq 1 ]]; then
  echo "== synthesis audit finished, reports in $BUILD:"
  echo "   $BUILD/timing_synth.log"
  ls -1 "$BUILD"/fpga_platform_synth_*.rpt 2>/dev/null | sed 's/^/   /' || true
else
  BIT_FILE=$BUILD/${BOARD}.runs/impl_1/system_top.bit
  [[ -f "$BIT_FILE" ]] || BIT_FILE=$(find "$BUILD" -maxdepth 4 -name 'system_top.bit' | head -1 || true)
  if [[ -n "$BIT_FILE" && -f "$BIT_FILE" ]]; then
    mkdir -p "$BUILD/release"
    python3 "$ROOT/projects/fpga-platform/scripts/bit_to_bitbin.py" \
      "$BIT_FILE" "$BUILD/release/system_top.bit.bin" \
      --board "$BOARD" --profile "$PROFILE"
  fi
  echo "== build finished, artifacts in $BUILD"
fi

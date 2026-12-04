#!/usr/bin/env bash
# Offline unit and CLI tests for scripts/sdcard-setup.sh and scripts/fetch-arm-gnu-toolchain.sh.
# Uses ONLY fake block devices via stubbed lsblk/curl and --dry-run mode.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../../../.." && pwd)
SDCARD_SH="$REPO_ROOT/scripts/sdcard-setup.sh"
FETCH_SH="$REPO_ROOT/scripts/fetch-arm-gnu-toolchain.sh"

TMPDIR_TEST=$(mktemp -d)
trap 'rm -rf "$TMPDIR_TEST"' EXIT

DUMMY_IMG="$TMPDIR_TEST/dummy.img"
printf 'fake-image\n' >"$DUMMY_IMG"

PASS=0
FAIL=0

pass() {
  PASS=$((PASS + 1))
  printf 'PASS: %s\n' "$1"
}

fail() {
  FAIL=$((FAIL + 1))
  printf 'FAIL: %s\n' "$1" >&2
}

assert_rc() {
  local expected_rc=$1 desc=$2
  shift 2
  local out rc=0
  out=$("$@" 2>&1) || rc=$?
  if [[ "$rc" -eq "$expected_rc" ]]; then
    pass "$desc"
  else
    fail "$desc (expected rc=$expected_rc, got rc=$rc; output: $out)"
  fi
}

assert_fails_matching() {
  local pattern=$1 desc=$2
  shift 2
  local out rc=0
  out=$("$@" 2>&1) || rc=$?
  if [[ "$rc" -ne 0 && "$out" =~ $pattern ]]; then
    pass "$desc"
  else
    fail "$desc (rc=$rc, pattern='$pattern', output: $out)"
  fi
}

assert_succeeds_matching() {
  local pattern=$1 desc=$2
  shift 2
  local out rc=0
  out=$("$@" 2>&1) || rc=$?
  if [[ "$rc" -eq 0 && "$out" =~ $pattern ]]; then
    pass "$desc"
  else
    fail "$desc (rc=$rc, pattern='$pattern', output: $out)"
  fi
}

# Create a stub lsblk script backed by a static fixtures file.
make_lsblk_stub() {
  local stub_path=$1
  local fixture_file=$2
  cat >"$stub_path" <<EOF
#!/usr/bin/env bash
set -euo pipefail
# Minimal lsblk stub supporting -P/-p/-d/-n/-o queries against fixture lines.
if [[ " \$* " == *" -d "* ]]; then
  target="\${@: -1}"
  line=\$(grep -E "(^| )NAME=\"\${target}\"|(^| )KNAME=\"\${target}\"" "$fixture_file" | head -1 || true)
  [[ -n "\$line" ]] || exit 1
  if [[ " \$* " == *" -o NAME "* ]]; then
    if [[ "\$line" =~ (^|[[:space:]])NAME=\"([^\"]*)\" ]]; then
      printf '%s\n' "\${BASH_REMATCH[2]}"
    fi
  else
    printf '%s\n' "\$line"
  fi
  exit 0
fi
cat "$fixture_file"
EOF
  chmod +x "$stub_path"
}

# ---------------------------------------------------------------------------
# Fixture 1: System disk /dev/sda (SATA, RM=0) holding / and unmounted /dev/sda4,
# plus LVM /dev/mapper/vg0-root on /dev/sda3, LUKS+LVM on /dev/sdd,
# mounted removable disk /dev/sdb, unmounted removable SD /dev/sdc,
# unmounted internal SATA /dev/sde, unmounted NVMe /dev/nvme0n1.
# ---------------------------------------------------------------------------
FIX1="$TMPDIR_TEST/lsblk_main.pairs"
cat >"$FIX1" <<'EOF'
NAME="/dev/sda" KNAME="/dev/sda" TYPE="disk" PKNAME="" MOUNTPOINT="" RM="0" TRAN="sata" FSTYPE="" LABEL="" PARTLABEL="" SIZE="500G" RO="0"
NAME="/dev/sda1" KNAME="/dev/sda1" TYPE="part" PKNAME="/dev/sda" MOUNTPOINT="/boot/efi" RM="0" TRAN="" FSTYPE="vfat" LABEL="EFI" PARTLABEL="EFI" SIZE="512M" RO="0"
NAME="/dev/sda2" KNAME="/dev/sda2" TYPE="part" PKNAME="/dev/sda" MOUNTPOINT="" RM="0" TRAN="" FSTYPE="ext4" LABEL="unused" PARTLABEL="" SIZE="1G" RO="0"
NAME="/dev/sda3" KNAME="/dev/sda3" TYPE="part" PKNAME="/dev/sda" MOUNTPOINT="" RM="0" TRAN="" FSTYPE="LVM2_member" LABEL="" PARTLABEL="" SIZE="400G" RO="0"
NAME="/dev/mapper/vg0-root" KNAME="/dev/dm-0" TYPE="lvm" PKNAME="/dev/sda3" MOUNTPOINT="/" RM="0" TRAN="" FSTYPE="ext4" LABEL="root" PARTLABEL="" SIZE="100G" RO="0"
NAME="/dev/mapper/vg0-data" KNAME="/dev/dm-1" TYPE="lvm" PKNAME="/dev/sda3" MOUNTPOINT="" RM="0" TRAN="" FSTYPE="ext4" LABEL="data" PARTLABEL="" SIZE="200G" RO="0"
NAME="/dev/sda4" KNAME="/dev/sda4" TYPE="part" PKNAME="/dev/sda" MOUNTPOINT="" RM="0" TRAN="" FSTYPE="ext4" LABEL="extra" PARTLABEL="" SIZE="50G" RO="0"
NAME="/dev/sdb" KNAME="/dev/sdb" TYPE="disk" PKNAME="" MOUNTPOINT="" RM="1" TRAN="usb" FSTYPE="" LABEL="" PARTLABEL="" SIZE="32G" RO="0"
NAME="/dev/sdb1" KNAME="/dev/sdb1" TYPE="part" PKNAME="/dev/sdb" MOUNTPOINT="/media/user/USB" RM="1" TRAN="" FSTYPE="vfat" LABEL="BOOT" PARTLABEL="" SIZE="1G" RO="0"
NAME="/dev/sdb2" KNAME="/dev/sdb2" TYPE="part" PKNAME="/dev/sdb" MOUNTPOINT="" RM="1" TRAN="" FSTYPE="ext4" LABEL="rootfs" PARTLABEL="" SIZE="31G" RO="0"
NAME="/dev/sdc" KNAME="/dev/sdc" TYPE="disk" PKNAME="" MOUNTPOINT="" RM="1" TRAN="usb" FSTYPE="" LABEL="" PARTLABEL="" SIZE="32G" RO="0"
NAME="/dev/sdc1" KNAME="/dev/sdc1" TYPE="part" PKNAME="/dev/sdc" MOUNTPOINT="" RM="1" TRAN="" FSTYPE="vfat" LABEL="BOOT" PARTLABEL="" SIZE="1G" RO="0"
NAME="/dev/sdc2" KNAME="/dev/sdc2" TYPE="part" PKNAME="/dev/sdc" MOUNTPOINT="" RM="1" TRAN="" FSTYPE="ext4" LABEL="rootfs" PARTLABEL="" SIZE="31G" RO="0"
NAME="/dev/sdd" KNAME="/dev/sdd" TYPE="disk" PKNAME="" MOUNTPOINT="" RM="1" TRAN="usb" FSTYPE="" LABEL="" PARTLABEL="" SIZE="64G" RO="0"
NAME="/dev/sdd1" KNAME="/dev/sdd1" TYPE="part" PKNAME="/dev/sdd" MOUNTPOINT="" RM="1" TRAN="" FSTYPE="crypto_LUKS" LABEL="" PARTLABEL="" SIZE="64G" RO="0"
NAME="/dev/mapper/crypt_ext" KNAME="/dev/dm-2" TYPE="crypt" PKNAME="/dev/sdd1" MOUNTPOINT="" RM="0" TRAN="" FSTYPE="LVM2_member" LABEL="" PARTLABEL="" SIZE="64G" RO="0"
NAME="/dev/mapper/extvg-home" KNAME="/dev/dm-3" TYPE="lvm" PKNAME="/dev/dm-2" MOUNTPOINT="/mnt/ext-home" RM="0" TRAN="" FSTYPE="ext4" LABEL="exthome" PARTLABEL="" SIZE="64G" RO="0"
NAME="/dev/sde" KNAME="/dev/sde" TYPE="disk" PKNAME="" MOUNTPOINT="" RM="0" TRAN="sata" FSTYPE="" LABEL="" PARTLABEL="" SIZE="1T" RO="0"
NAME="/dev/sde1" KNAME="/dev/sde1" TYPE="part" PKNAME="/dev/sde" MOUNTPOINT="" RM="0" TRAN="" FSTYPE="vfat" LABEL="BOOT" PARTLABEL="" SIZE="1G" RO="0"
NAME="/dev/sde2" KNAME="/dev/sde2" TYPE="part" PKNAME="/dev/sde" MOUNTPOINT="" RM="0" TRAN="" FSTYPE="ext4" LABEL="rootfs" PARTLABEL="" SIZE="100G" RO="0"
NAME="/dev/nvme0n1" KNAME="/dev/nvme0n1" TYPE="disk" PKNAME="" MOUNTPOINT="" RM="1" TRAN="nvme" FSTYPE="" LABEL="" PARTLABEL="" SIZE="256G" RO="0"
NAME="/dev/sdi" KNAME="/dev/sdi" TYPE="disk" PKNAME="" MOUNTPOINT="" RM="0" TRAN="usb" FSTYPE="" LABEL="" PARTLABEL="" SIZE="2T" RO="0"
NAME="/dev/sdf" KNAME="/dev/sdf" TYPE="disk" PKNAME="" MOUNTPOINT="" RM="1" TRAN="usb" FSTYPE="" LABEL="" PARTLABEL="" SIZE="16G" RO="0"
NAME="/dev/sdf1" KNAME="/dev/sdf1" TYPE="part" PKNAME="/dev/sdf" MOUNTPOINT="[SWAP]" RM="1" TRAN="" FSTYPE="swap" LABEL="" PARTLABEL="" SIZE="4G" RO="0"
EOF

STUB_LSBLK="$TMPDIR_TEST/lsblk"
make_lsblk_stub "$STUB_LSBLK" "$FIX1"

# Also test PATH-shim discovery (putting a directory containing 'lsblk' first in PATH).
SHIM_DIR="$TMPDIR_TEST/shim_bin"
mkdir -p "$SHIM_DIR"
cp -a "$STUB_LSBLK" "$SHIM_DIR/lsblk"
chmod +x "$SHIM_DIR/lsblk"

# ---------------------------------------------------------------------------
# 1. Direct guard function unit tests (sourced script)
# ---------------------------------------------------------------------------
# shellcheck source=../../../../scripts/sdcard-setup.sh
source "$SDCARD_SH"
export SDCARD_LSBLK_CMD="$STUB_LSBLK"
DRY_RUN=1
ALLOW_NON_REMOVABLE=0

assert_rc 0 "guard refuses partition of system disk (/dev/sda1)" _sd_is_system_disk /dev/sda1
assert_rc 0 "guard refuses unmounted partition on system disk (/dev/sda4)" _sd_is_system_disk /dev/sda4
assert_rc 0 "guard refuses system disk with LVM root (/dev/sda)" _sd_is_system_disk /dev/sda
assert_rc 0 "guard refuses LVM PV partition on system disk (/dev/sda3)" _sd_is_system_disk /dev/sda3
assert_rc 0 "guard refuses LVM LV on system disk (/dev/mapper/vg0-root)" _sd_is_system_disk /dev/mapper/vg0-root
assert_rc 0 "guard refuses unmounted sibling LV on system disk (/dev/mapper/vg0-data)" _sd_is_system_disk /dev/mapper/vg0-data
assert_rc 0 "guard refuses removable disk with LUKS+LVM mounted fs (/dev/sdd)" _sd_is_system_disk /dev/sdd
assert_rc 0 "guard refuses mounted partition on removable disk (/dev/sdb)" _sd_is_system_disk /dev/sdb
assert_rc 0 "guard refuses swap partition on removable disk (/dev/sdf)" _sd_is_system_disk /dev/sdf
assert_rc 0 "guard refuses non-removable SATA disk (/dev/sde)" _sd_is_system_disk /dev/sde
assert_rc 0 "guard refuses internal NVMe transport even if RM=1 (/dev/nvme0n1)" _sd_is_system_disk /dev/nvme0n1
assert_rc 1 "guard accepts unmounted removable disk (/dev/sdc)" _sd_is_system_disk /dev/sdc

ALLOW_NON_REMOVABLE=1
assert_rc 1 "guard accepts unmounted non-removable disk with ALLOW_NON_REMOVABLE=1 (/dev/sde)" _sd_is_system_disk /dev/sde
assert_rc 0 "ALLOW_NON_REMOVABLE=1 STILL refuses system disk (/dev/sda)" _sd_is_system_disk /dev/sda
ALLOW_NON_REMOVABLE=0
unset SDCARD_LSBLK_CMD

# ---------------------------------------------------------------------------
# 2. CLI dry-run tests via PATH-shim lsblk and SDCARD_LSBLK_CMD
# ---------------------------------------------------------------------------
# Partition of system disk
assert_fails_matching "refusing /dev/sda1.*holds root filesystem /" \
  "CLI refuses partition of system disk (/dev/sda1) via PATH-shim" \
  env PATH="$SHIM_DIR:$PATH" "$SDCARD_SH" --dry-run --yes write-image --dev /dev/sda1 --image "$DUMMY_IMG"

assert_fails_matching "refusing /dev/sda4.*holds root filesystem /" \
  "CLI refuses unmounted partition of system disk (/dev/sda4)" \
  env SDCARD_LSBLK_CMD="$STUB_LSBLK" "$SDCARD_SH" --dry-run --yes erase --dev /dev/sda4

# LVM on system disk
assert_fails_matching "refusing /dev/sda.*holds root filesystem /" \
  "CLI refuses system disk backing LVM root (/dev/sda)" \
  env SDCARD_LSBLK_CMD="$STUB_LSBLK" "$SDCARD_SH" --dry-run --yes write-image --dev /dev/sda --image "$DUMMY_IMG"

assert_fails_matching "refusing /dev/mapper/vg0-root.*holds root filesystem /" \
  "CLI refuses LVM LV target (/dev/mapper/vg0-root)" \
  env SDCARD_LSBLK_CMD="$STUB_LSBLK" "$SDCARD_SH" --dry-run --yes erase --dev /dev/mapper/vg0-root

# LUKS + LVM backing mounted fs on removable disk
assert_fails_matching "refusing /dev/sdd.*backs mounted" \
  "CLI refuses removable disk with LUKS+LVM mounted fs (/dev/sdd)" \
  env SDCARD_LSBLK_CMD="$STUB_LSBLK" "$SDCARD_SH" --dry-run --yes erase --dev /dev/sdd

# Mounted partition on otherwise removable disk
assert_fails_matching "refusing /dev/sdb.*mounted partition /dev/sdb1" \
  "CLI write-image refuses mounted partition on removable disk (/dev/sdb)" \
  env SDCARD_LSBLK_CMD="$STUB_LSBLK" "$SDCARD_SH" --dry-run --yes write-image --dev /dev/sdb --image "$DUMMY_IMG"

assert_fails_matching "refusing /dev/sdb.*mounted partition /dev/sdb1" \
  "CLI erase refuses mounted partition on removable disk (/dev/sdb)" \
  env SDCARD_LSBLK_CMD="$STUB_LSBLK" "$SDCARD_SH" --dry-run --yes erase --dev /dev/sdb

assert_fails_matching "refusing /dev/sdf.*active swap" \
  "CLI refuses removable disk holding active swap (/dev/sdf)" \
  env SDCARD_LSBLK_CMD="$STUB_LSBLK" "$SDCARD_SH" --dry-run --yes erase --dev /dev/sdf

# Non-removable disk refused without override, accepted with --allow-non-removable
assert_fails_matching "(non-removable|internal transport).*--allow-non-removable" \
  "CLI refuses internal SATA disk without --allow-non-removable" \
  env SDCARD_LSBLK_CMD="$STUB_LSBLK" "$SDCARD_SH" --dry-run --yes erase --dev /dev/sde

assert_fails_matching "non-removable.*--allow-non-removable" \
  "CLI refuses non-removable USB disk (RM=0) without --allow-non-removable" \
  env SDCARD_LSBLK_CMD="$STUB_LSBLK" "$SDCARD_SH" --dry-run --yes erase --dev /dev/sdi

assert_succeeds_matching "\[dry-run\] would run wipefs -a /dev/sde" \
  "CLI accepts unmounted non-removable disk with --allow-non-removable" \
  env SDCARD_LSBLK_CMD="$STUB_LSBLK" "$SDCARD_SH" --dry-run --yes --allow-non-removable erase --dev /dev/sde

# SDCARD_YES in environment must NOT skip confirmation
assert_fails_matching "aborted" \
  "SDCARD_YES=1 in env does not skip erase confirmation on closed stdin" \
  bash -c 'SDCARD_YES=1 SDCARD_LSBLK_CMD="$1" "$2" --dry-run erase --dev /dev/sdc </dev/null' _ "$STUB_LSBLK" "$SDCARD_SH"

assert_fails_matching "aborted" \
  "SDCARD_YES=1 in env does not skip write-image confirmation on non-YES input" \
  bash -c 'SDCARD_YES=1 SDCARD_LSBLK_CMD="$1" "$2" --dry-run write-image --dev /dev/sdc --image "$3" <<< "no"' _ "$STUB_LSBLK" "$SDCARD_SH" "$DUMMY_IMG"

# SDCARD_YES in build-machine.env must NOT skip confirmation (use a copied script with isolated REPO_ROOT)
ISO_DIR="$TMPDIR_TEST/iso_repo"
mkdir -p "$ISO_DIR/scripts"
cp -a "$SDCARD_SH" "$ISO_DIR/scripts/sdcard-setup.sh"
printf 'SDCARD_YES=1\nSDCARD_DEV=/dev/sdc\n' >"$ISO_DIR/build-machine.env"
assert_fails_matching "aborted" \
  "SDCARD_YES=1 in build-machine.env does not skip confirmation" \
  bash -c 'SDCARD_LSBLK_CMD="$1" "$2" --dry-run erase </dev/null' _ "$STUB_LSBLK" "$ISO_DIR/scripts/sdcard-setup.sh"

# Regular removable disk accepted in dry-run (with PATH-shim lsblk and --yes, and interactive YES)
assert_succeeds_matching "\[dry-run\] would write .* to /dev/sdc" \
  "CLI accepts regular removable disk in dry-run with --yes via PATH-shim" \
  env PATH="$SHIM_DIR:$PATH" "$SDCARD_SH" --dry-run --yes write-image --dev /dev/sdc --image "$DUMMY_IMG"

assert_succeeds_matching "\[dry-run\] would run wipefs -a /dev/sdc" \
  "CLI accepts interactive YES on regular removable disk in dry-run" \
  bash -c 'SDCARD_LSBLK_CMD="$1" "$2" --dry-run erase --dev /dev/sdc <<< "YES"' _ "$STUB_LSBLK" "$SDCARD_SH"

assert_succeeds_matching "layout: classic" \
  "CLI status succeeds in dry-run on regular removable disk via PATH-shim" \
  env PATH="$SHIM_DIR:$PATH" "$SDCARD_SH" --dry-run status --dev /dev/sdc

# Unmounted partition of removable disk still rejected as non-disk target
assert_fails_matching "pass the whole disk \(e\.g\. /dev/sdc\)" \
  "CLI rejects partition target on removable disk with whole-disk hint" \
  env SDCARD_LSBLK_CMD="$STUB_LSBLK" "$SDCARD_SH" --dry-run --yes erase --dev /dev/sdc1

# Existing UX: umount works in dry-run on a removable disk with a non-system mounted partition
assert_succeeds_matching "\[dry-run\] would unmount partitions on /dev/sdb" \
  "CLI umount succeeds in dry-run on mounted removable disk" \
  env SDCARD_LSBLK_CMD="$STUB_LSBLK" "$SDCARD_SH" --dry-run umount --dev /dev/sdb

# ---------------------------------------------------------------------------
# 3. MD RAID across two disks (/dev/md0 on /dev/sdg1 + /dev/sdh1 mounted at /)
# ---------------------------------------------------------------------------
FIX_MD="$TMPDIR_TEST/lsblk_md.pairs"
cat >"$FIX_MD" <<'EOF'
NAME="/dev/sdg" KNAME="/dev/sdg" TYPE="disk" PKNAME="" MOUNTPOINT="" RM="1" TRAN="usb"
NAME="/dev/sdg1" KNAME="/dev/sdg1" TYPE="part" PKNAME="/dev/sdg" MOUNTPOINT="" RM="1" TRAN=""
NAME="/dev/md0" KNAME="/dev/md0" TYPE="raid1" PKNAME="/dev/sdg1" MOUNTPOINT="/" RM="0" TRAN=""
NAME="/dev/sdh" KNAME="/dev/sdh" TYPE="disk" PKNAME="" MOUNTPOINT="" RM="1" TRAN="usb"
NAME="/dev/sdh1" KNAME="/dev/sdh1" TYPE="part" PKNAME="/dev/sdh" MOUNTPOINT="" RM="1" TRAN=""
NAME="/dev/md0" KNAME="/dev/md0" TYPE="raid1" PKNAME="/dev/sdh1" MOUNTPOINT="/" RM="0" TRAN=""
EOF
STUB_MD="$TMPDIR_TEST/lsblk_md"
make_lsblk_stub "$STUB_MD" "$FIX_MD"

assert_fails_matching "refusing /dev/sdg.*holds root filesystem /" \
  "CLI refuses MD RAID member disk 1 (/dev/sdg)" \
  env SDCARD_LSBLK_CMD="$STUB_MD" "$SDCARD_SH" --dry-run --yes erase --dev /dev/sdg
assert_fails_matching "refusing /dev/sdh.*holds root filesystem /" \
  "CLI refuses MD RAID member disk 2 (/dev/sdh)" \
  env SDCARD_LSBLK_CMD="$STUB_MD" "$SDCARD_SH" --dry-run --yes erase --dev /dev/sdh

# ---------------------------------------------------------------------------
# 4. Offline tests for scripts/fetch-arm-gnu-toolchain.sh
# ---------------------------------------------------------------------------
FETCH_WORK="$TMPDIR_TEST/fetch_work"
mkdir -p "$FETCH_WORK/cache" "$FETCH_WORK/bin" "$FETCH_WORK/payload/arm-gnu-toolchain-99.9.test-x86_64-arm-none-linux-gnueabihf/bin"
cat >"$FETCH_WORK/payload/arm-gnu-toolchain-99.9.test-x86_64-arm-none-linux-gnueabihf/bin/arm-none-linux-gnueabihf-gcc" <<'EOF'
#!/usr/bin/env bash
echo "arm-none-linux-gnueabihf-gcc (test) 99.9"
EOF
chmod +x "$FETCH_WORK/payload/arm-gnu-toolchain-99.9.test-x86_64-arm-none-linux-gnueabihf/bin/arm-none-linux-gnueabihf-gcc"
tar -cJf "$FETCH_WORK/good.tar.xz" -C "$FETCH_WORK/payload" arm-gnu-toolchain-99.9.test-x86_64-arm-none-linux-gnueabihf
GOOD_SHA=$(sha256sum "$FETCH_WORK/good.tar.xz" | awk '{print $1}')

cat >"$FETCH_WORK/bin/curl" <<EOF
#!/usr/bin/env bash
set -euo pipefail
out=""
while [[ \$# -gt 0 ]]; do
  case "\$1" in
    -o) out=\$2; shift 2 ;;
    *) shift ;;
  esac
done
cp "\${FAKE_CURL_SRC}" "\$out"
EOF
chmod +x "$FETCH_WORK/bin/curl"

# Unknown version without ARM_GNU_TOOLCHAIN_SHA256 must fail closed
assert_fails_matching "no valid pinned SHA-256 checksum" \
  "fetch fails closed when custom version lacks ARM_GNU_TOOLCHAIN_SHA256" \
  env ARM_GNU_TOOLCHAIN_VER="99.9.test" ARM_GNU_TOOLCHAIN_CACHE="$FETCH_WORK/cache" "$FETCH_SH"

# Corrupted tarball must fail sha256 verification and leave no .part or final archive
printf 'corrupted\n' >"$FETCH_WORK/bad.tar.xz"
assert_fails_matching "SHA-256 mismatch" \
  "fetch rejects corrupted tarball on SHA-256 mismatch" \
  env PATH="$FETCH_WORK/bin:$PATH" FAKE_CURL_SRC="$FETCH_WORK/bad.tar.xz" \
  ARM_GNU_TOOLCHAIN_VER="99.9.test" ARM_GNU_TOOLCHAIN_SHA256="$GOOD_SHA" \
  ARM_GNU_TOOLCHAIN_CACHE="$FETCH_WORK/cache" "$FETCH_SH"

if [[ -z "$(ls -A "$FETCH_WORK/cache")" ]]; then
  pass "fetch leaves no partial or unverified leftovers on checksum failure"
else
  fail "fetch left files in cache after checksum failure: $(ls -A "$FETCH_WORK/cache")"
fi

# Valid tarball must verify, rename .part -> .tar.xz, extract, and leave no .part
assert_succeeds_matching "Ready: .*/arm-none-linux-gnueabihf-gcc" \
  "fetch verifies valid tarball and extracts toolchain" \
  env PATH="$FETCH_WORK/bin:$PATH" FAKE_CURL_SRC="$FETCH_WORK/good.tar.xz" \
  ARM_GNU_TOOLCHAIN_VER="99.9.test" ARM_GNU_TOOLCHAIN_SHA256="$GOOD_SHA" \
  ARM_GNU_TOOLCHAIN_CACHE="$FETCH_WORK/cache" "$FETCH_SH"

if [[ -f "$FETCH_WORK/cache/arm-gnu-toolchain-99.9.test-x86_64-arm-none-linux-gnueabihf.tar.xz" && \
      ! -e "$FETCH_WORK/cache/arm-gnu-toolchain-99.9.test-x86_64-arm-none-linux-gnueabihf.tar.xz.part" ]]; then
  pass "fetch atomically renamed .part after verification and removed .part"
else
  fail "fetch archive/part state unexpected: $(ls -la "$FETCH_WORK/cache")"
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
printf '\nSummary: %d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]

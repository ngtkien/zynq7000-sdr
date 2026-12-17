#!/bin/sh
# Installed as /mnt/jffs2/autorun.sh on PlutoSky TX (.201).
# Sourced synchronously by /etc/init.d/S98autostart during rcS boot:
# must fork into the background immediately and must NOT call exit.

(
  exec >/tmp/autostart-920.log 2>&1
  echo "[tx920-autorun] Starting 920 MHz OFDM TX autostart..."

  i=0
  while [ ! -b /dev/mmcblk0p1 ] && [ "$i" -lt 30 ]; do
    i=$((i + 1))
    sleep 0.5
  done

  if [ ! -b /dev/mmcblk0p1 ]; then
    echo "[tx920-autorun] ERROR: /dev/mmcblk0p1 did not appear within 15s"
    exit 1
  fi

  SD_MNT="/tmp/tx920_sd"
  RAM_DIR="/tmp/tx920"
  mkdir -p "$SD_MNT" "$RAM_DIR" /lib/firmware

  umount "$SD_MNT" >/dev/null 2>&1 || true
  if ! mount -o ro /dev/mmcblk0p1 "$SD_MNT"; then
    echo "[tx920-autorun] ERROR: failed to mount /dev/mmcblk0p1 read-only"
    rmdir "$SD_MNT" 2>/dev/null || true
    exit 1
  fi

  if [ ! -f "$SD_MNT/tx920/tx920.conf" ]; then
    echo "[tx920-autorun] ERROR: $SD_MNT/tx920/tx920.conf missing on SD card"
    umount "$SD_MNT" >/dev/null 2>&1 || true
    rmdir "$SD_MNT" 2>/dev/null || true
    exit 1
  fi

  cp -f "$SD_MNT"/tx920/* "$RAM_DIR"/ || { umount "$SD_MNT"; exit 1; }
  sync

  # Unmount SD immediately after copying to RAM so sudden power loss cannot corrupt FAT32.
  if ! umount "$SD_MNT"; then
    echo "[tx920-autorun] WARN: umount $SD_MNT failed, retrying lazy umount"
    umount -l "$SD_MNT" >/dev/null 2>&1 || true
  fi
  rmdir "$SD_MNT" 2>/dev/null || true
  echo "[tx920-autorun] Copied payload to RAM and unmounted SD card"

  if [ -f "$RAM_DIR/fpga_plutosky_7020_ofdm_trx_siso.bit.bin" ]; then
    cp -f "$RAM_DIR/fpga_plutosky_7020_ofdm_trx_siso.bit.bin" /lib/firmware/fpga_plutosky_7020_ofdm_trx_siso.bit.bin
  fi

  chmod 0755 \
    "$RAM_DIR/sdr-node-ctl" \
    "$RAM_DIR/pluto_ofdm_tx_daemon" \
    "$RAM_DIR/tx920-start.sh" \
    "$RAM_DIR/tx920-ctl.sh" 2>/dev/null || true

  exec "$RAM_DIR/tx920-start.sh"
) </dev/null >/dev/null 2>&1 &

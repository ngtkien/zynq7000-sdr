# Runtime FPGA load on vendor PlutoSky firmware

Load the fpga-platform bypass bitstream onto a board that still runs vendor
`v0.38` Linux. Rootfs and device tree stay vendor; only the PL changes.
Register map compatibility is required (see `block-design.md`).

## Prerequisites

```bash
# Build + package (once)
projects/fpga-platform/scripts/build.sh plutosky_7020 bypass
# bit.bin only (BOOT.BIN optional):
python3 - <<'PY'  # or scripts/package-boot.sh …
# … see package-boot.sh bit→bit.bin step
PY
# Artifact expected:
#   output/fpga-platform/plutosky_7020-bypass/release/system_top.bit.bin
```

`scripts/package-boot.sh` writes `system_top.bit.bin` (byte-swapped payload for
Zynq FPGA manager). Reboot wipes `/lib/firmware` on the RAM rootfs — recopy
after every reboot.

## One-shot load

```bash
BOARD_IP=192.168.5.200 \
  projects/fpga-platform/scripts/load-bypass-fpga.sh
```

SSH authentication prefers public-key auth when available (`BOARD_AUTH=auto|key|password`),
falling back to `BOARD_PASS` (default `analog`) via a temporary `SSH_ASKPASS`
helper removed on exit. Host keys are pinned with `StrictHostKeyChecking=accept-new`
in `output/fpga-platform/board_known_hosts` (override with `FPGA_KNOWN_HOSTS`).
Use `scp -O` (boards lack SFTP).

## Loading a DSP profile (`dfe_rf` / `sa_fft` / `sa_fft8k` / `ofdm_phy` / ...)

```bash
# Build the profile and package its bitstream (release dir contains
# system_top.bit.bin, the byte-swapped FPGA-manager payload)
projects/fpga-platform/scripts/build.sh plutosky_7020 sa_fft
projects/fpga-platform/scripts/load-fpga.sh --ip 192.168.5.200 --profile sa_fft \
  --bit output/fpga-platform/plutosky_7020-sa_fft/release/system_top.bit.bin
```

`sdr-node-ctl` reports `sa_fft` for `VERSION=0x0001000A` (4096-bin) and
`0x0001000B` (`sa_fft8k`, 8192-bin; build/load with `--profile sa_fft8k`). The loader deploys
the bitstream as `fpga_plutosky_7020_<profile>.bit.bin` in `/lib/firmware`
(RAM on the vendor rootfs — recopy after every reboot).

For `sa_fft`, start the spectrum daemon after the PL load and the IIO rebind:

```bash
BOARD_IP=192.168.5.200 projects/fpga-platform/scripts/deploy-sa-daemon.sh
```

The daemon validates `MAGIC`/`VERSION`, enables the SA engine (`CTRL=0x5`) and
streams frames on UDP 9902. See [`sa-fft-slot.md`](sa-fft-slot.md).

## Driver unbind order (do not improvise)

Validated on vendor kernel 5.15 (2026-12-01):

1. Stop `iiod`.
2. Unbind **`ad9361` (spi0.0)**, then **`cf_axi_adc`**, then **`cf_axi_dds`**.
3. Only then unbind **`dma-axi-dmac`** if still bound.
4. Write a fresh marker to `/dev/kmsg` (or clear `dmesg` if unavailable), `echo 0 > …/fpga0/flags`, write the firmware name to
   `…/fpga0/firmware`, and fail unless `fpga0/state` equals `operating` and
   `writing <firmware>` appears after the fresh marker.
5. Rebind `dma-axi-dmac` (`7c400000.dma`, `7c420000.dma`) → `ad9361` (`spi0.0`) → `cf_axi_dds` + `cf_axi_adc` (retrying on `EAGAIN`), and verify `cf-ad9361-lpc` appears under `/sys/bus/iio/devices/` before starting `iiod`.
6. Restart `iiod` detached (`start-stop-daemon` / `>/dev/null 2>&1 </dev/null`).

**Trap:** Unbinding DMA **before** ADC while the IIO dmaengine buffer is
still held oopses the kernel (`dma_release_channel` in
`__devm_iio_dmaengine_buffer_free`). Recover with power/RST; restore eth IP
over serial if needed (`ip addr add 192.168.5.200/24 dev eth0` — bench IPs
are not persistent).

## Serial consoles (Digilent)

Both boards expose the same Digilent USB serial string. **Never** rely on
`ttyUSB` numbers; use `by-path`. UART is FTDI **interface 1** (`…:1.1…`).
Interface 0 is JTAG — opening it as a TTY can hang the host process.

| Board (bench) | Stable path (when cable on host port N) |
|---|---|
| `.200` | `/dev/serial/by-path/pci-…-usb-0:4:1.1-port0` (example) |
| `.201` | `/dev/serial/by-path/pci-…-usb-0:1:1.1-port0` (example) |

```bash
picocom -b 115200 /dev/serial/by-path/pci-0000:00:14.0-usb-0:4:1.1-port0
# login root / analog
```

Confirm R1/clg400: `iio_attr -C fw_version` → `v0.38` and typically
`v0.38-4-g95aad…` on serial banner (not R2 `…-5-g76414`).

## Pass checks after load

```bash
BOARD_IP=192.168.5.200 projects/fpga-platform/tests/hw/tc-hw-01-boot.sh
BOARD_IP=192.168.5.200 projects/fpga-platform/tests/hw/tc-hw-02-probe.sh
# Fingerprint: dmesg should show
#   fpga_manager fpga0: writing fpga_platform_bypass.bit.bin …
#   cf_axi_dds … (9.02.b)   # was 9.01.b on stock vendor PL
iio_readdev -u ip:192.168.5.200 -b 16384 -s 32768 \
  cf-ad9361-lpc voltage0 voltage1 > /tmp/rx.bin
```

Evidence from first bring-up: `output/fpga-platform/plutosky_7020-bypass/release/`
and `docs/test-plan.md` execution log (2026-12-01).

## Persistence

| Method | Survives reboot? | Notes |
|---|---|---|
| FPGA manager (`load-bypass-fpga.sh`) | **No** | Safest for iteration |
| Replace bitstream inside SD `BOOT.BIN` | Yes | Keep QSPI factory; keep SD backup |
| Fishball full-firmware flash | Yes | Separate stack; use only for R1 images |

## Related

- Block design / traps: `docs/block-design.md`
- Test gates: `docs/test-plan.md`
- Fishball flash/verify playbook (inspiration, not a dependency):
  [fishball7020-fpga-devkit](https://github.com/matsvandamme/fishball7020-fpga-devkit)

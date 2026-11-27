# PlutoSky R2 — firmware worlds, boot chain, flashing and recovery

The board carries **three independent firmware worlds**. Knowing which one is
running — and which boot medium it came from — is the key mental model.

## The three worlds

| | Stock PlutoSDR v0.38 port | Tezuka firmware | openwifi |
|---|---|---|---|
| What it is | Vendor port of ADI's PlutoSDR firmware — the board pretends to be an ADALM-PLUTO | F5OEO's enhanced pluto-community firmware (`tezuka_fw`), PlutoSky R2 build | open-source IEEE 802.11 SDR stack (this project's focus) |
| Where it lives | **QSPI flash** (factory), or SD card if re-installed there | **microSD** (factory), or QSPI if flashed | **QSPI flash** (`.dfu` to `/dev/mtd3`) |
| Boot switch | QSPI or SD | SD (as shipped) | QSPI |
| Use it for | PlutoSDR ecosystem: libiio, IIO Oscilloscope, GNU Radio, MATLAB — plug-and-play SDR | Everything stock does **plus** web dashboard, Maia-SDR waterfall, extended clocking control, active development | Wi-Fi AP/client/monitor, CSI/IQ capture, mac80211 research — the same openwifi feature set as the ZedBoard |
| Login | `root`/`analog` | `root`/`analog` | `root`/`openwifi` |
| IP | USB `192.168.2.1`, ETH `192.168.1.10` | USB `192.168.2.1` (+ dashboard http) | USB `192.168.2.1` |

How to tell which one booted: stock and Tezuka both print `Welcome to Pluto` on
the serial console. Tezuka additionally serves a **web dashboard** and Maia-SDR
waterfall on its IP; stock does not. `cat /etc/os-release` / `uname -a` build
dates differ; Tezuka identifies itself in `fw_printenv` / the dashboard.

## Boot chain anatomy

```
power on
  │
  ├─ BootROM reads boot-mode pins (the BOOT switch)
  │     ├─ QSPI  → FSBL+U-Boot from QSPI flash offset 0
  │     ├─ SD    → BOOT.BIN (FSBL+U-Boot) from SD card
  │     └─ JTAG  → nothing; wait for debugger
  │
  └─ U-Boot (PlutoSDR v0.38 derivative)
        reads uEnv.txt → loads uImage + devicetree.dtb + uramdisk.image.gz
        → Linux 5.15 pluto-style kernel + busybox ramdisk rootfs
```

Observed on our unit (SD boot): U-Boot reads `uEnv.txt` (7586 bytes) from SD,
then `uImage` (4.5 MB), `devicetree.dtb` (22 kB), `uramdisk.image.gz` (6.6 MB)
— the classic PlutoSDR file set. The SD card itself is a tiny ~120 MiB volume
(`asdfg`), matching the PlutoSDR image layout.

QSPI flash partition layout (from the devicetree):

| Region | Offset | Size | Content |
|---|---|---|---|
| `qspi-fsbl-uboot` | 0x0 | 1 MiB | boot chain (factory FSBL+U-Boot) — **do not overwrite casually** |
| `qspi-uboot-env` | 0x100000 | 128 KiB | U-Boot environment (`fw_setenv` writes here) |
| `qspi-nvmfs` | 0x120000 | ~896 KiB | calibration/NVM data |
| `qspi-linux` | 0x200000 | 14 MiB | the Linux FIT image (`/dev/mtd3` — where openwifi and DFU payloads land) |

## Flashing tasks

### Re-install stock firmware to SD (easiest, zero risk)

1. Format microSD as FAT32, copy all files from `PlutoSky-R2_SD-card-firmware_v0.38.zip` (vendor GitHub Releases).
2. Boot switch → SD, insert card, power on.
3. Vendor backup of the factory SD content also lives in `repos/opensourcesdrlab/PlutoSky-R2/firmware/SD card firmware/` — all five files (`BOOT.bin`, `devicetree.dtb`, `uEnv.txt`, `uImage`, `uramdisk.image.gz`) must be present.

### Install/refresh Tezuka on SD

1. Download `tezuka-plutoskyr2-*.zip` from <https://github.com/F5OEO/tezuka_fw/releases> — use the `sdimg/` folder only (the `flash/` folder is for QSPI, do not touch unless you mean it).
2. Follow the vendor Tezuka manual (offline copy in `docs/wiki/opensourcesdrlab/plutosky-r2-tezuka-firmware-user-manual/`).
3. Back up the factory SD card contents before overwriting anything.

### Restore factory QSPI firmware (unbrick path)

1. Boot switch → **JTAG**, connect the DEBUG port.
2. Vivado/Vitis *Program Flash*: write `boot.bin` from `PlutoSky-R2_QSPI-flash-firmware_v0.38.zip` (flash type `qspi-x4-single`, FSBL `fsbl.elf`).
3. Power off, boot switch → QSPI, connect USB2.0 → board boots into **DFU mode**.
4. `dfu-util` the `pluto.dfu` + `uboot-env.dfu` (Linux: copy the two commands out of the vendor `program_dfu.bat`).
5. Power-cycle.

### openwifi flashing

See `openwifi-on-plutosky.md` — it is a different workflow (DFU to `/dev/mtd3`).

## Recovery notes

- The board is practically unbrickable: worst case is always recoverable over
  JTAG through the DEBUG cable with Vivado Lab (free) `program_flash`.
- openwifi's repo additionally keeps `restore_factory_qspi_boot.tcl` /
  `restore_factory_dfu.cmd` in `kernel_boot/boards/plutosky_r2/`.
- The factory boot chain in `qspi-fsbl-uboot` is a **vendor binary** — openwifi
  cannot rebuild it from source yet (their from-source FSBL+U-Boot builds but
  the BootROM refuses it — documented in the openwifi board README). Do not
  overwrite offset 0 unless you know exactly why. Normal openwifi flashing
  touches only `/dev/mtd3`.

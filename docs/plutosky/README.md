# PlutoSky R2 — board documentation

The second SDR platform in this workspace, alongside the ZedBoard + FMCOMMS2/3.
Everything PlutoSky-specific lives in this directory; everything ZedBoard-specific
stays in the flat `docs/` files and `docs/wiki/analog/`. Shared material
(AD9361 data sheets, Zynq TRM, openwifi app notes, IIO theory) applies to both
boards and is indexed once in `INDEX.md`.

## What the board is

**PlutoSky R2** by [OpenSourceSDRLab](https://opensourcesdrlab.com/products/plutosky-r2) —
an upgraded ADALM-PLUTO-class SDR:

| | PlutoSky R2 | ADALM-PLUTO (reference) | ZedBoard + FMCOMMS3 (the other board) |
|---|---|---|---|
| SoC | XC7Z020-**2CLG484I** (more I/O than PLUTO's CLG400) | XC7Z020-2CLG400 | XC7Z020 on ZedBoard |
| RFIC | **AD9361 or AD9363** — depends on the bundle ordered | AD9363 | AD9361 (wide-range) |
| RAM | 1 GB DDR3 | 512 MB | 512 MB DDR3 |
| Networking | **Gigabit Ethernet (PL-side)** + USB gadget | USB gadget only | Gigabit Ethernet (PS) |
| Storage | 16 MB QSPI flash + **microSD slot** | QSPI only | SD card |
| Clocking | 40 MHz OCXO + **10 MHz reference input w/ hardware PLL lock** | TCXO only | FMCOMMS board 40 MHz |
| Extras | optional TX PA, 19 expansion GPIO, external 40 MHz clock select | — | FMC expansion, OLED, etc. |
| RF front end | TC1-1-13MX+ balun; **2.4 GHz tested, 5 GHz not expected to work** (openwifi notes) | similar balun limit | full FMCOMMS front end |

Software-compatible with the ADALM-PLUTO ecosystem: libiio, IIO Oscilloscope,
GNU Radio and MATLAB connect unmodified, because the factory firmware is a port
of the Analog Devices PlutoSDR firmware v0.38.

## Which variant do we have? (AD9361 vs AD9363 — verify, don't assume)

The vendor ships both RFIC options under the same product name, and the stock
firmware device tree *always* claims `AD9363` in its model string — so the boot
log line `PlutoSDR Rev.C (Z7020/AD9363)` does **not** prove the chip. Check:

1. **U-Boot environment** on the serial console: `fw_printenv compatible` —
   the PlutoSDR "frequency hack" variables (`compatible ad9361` / `ad9364`) tell
   what the firmware was told to emulate.
2. **On the board**: `iio_info` / `cat /sys/bus/iio/devices/iio:device1/name`
   and try tuning below 325 MHz or above 3.8 GHz — only a real AD9361 goes there.
3. Physically: chip marking under the RF shield (last resort).

This matters for openwifi: openwifi's `plutosky_r2` device tree declares
`AD9361` and the openwifi build assumes the wide-range chip.

**Our unit — resolved 2026-11-27: genuine AD9361.** Verified by tuning the LO
to 150 MHz and 5.8 GHz (both outside the AD9363's 325–3800 MHz range) with
correct readback, plus `hw_model: (Z7020-AD9361)` and a FULL gain table over
IIO. Details in `first-boot-notes.md`.

## Documentation map

| File | Content |
|---|---|
| `hardware.md` | Connectors, boot-mode switch, clocking, GPIO, power, LEDs, the DEBUG vs USB2.0 ports |
| `firmware-and-boot.md` | The three firmware worlds (stock PlutoSDR v0.38 port, Tezuka, openwifi), boot modes, flashing, unbrick/recovery |
| `openwifi-on-plutosky.md` | The openwifi buildroot path for `plutosky_r2`: build, QSPI/DFU flashing, what differs from the ZedBoard flow |
| `connecting.md` | USB gadget networking, serial console, Ethernet IPs, iio host tools, first login |
| `first-boot-notes.md` | What we observed on **our unit** (2026-11-27) — boot log analysis |
| `references.md` | All upstream links: vendor repos, manuals, videos, releases, Tezuka, ADI PlutoSDR wiki |

Vendor material mirrored/cloned locally:

| Location | Content |
|---|---|
| `repos/opensourcesdrlab/PlutoSky-R2/` | Vendor repo: **schematic PDF**, Quick Start Guide (md+pdf), firmware source patches, GNU Radio examples, Vivado bare-metal test designs |
| `docs/wiki/opensourcesdrlab/` | Offline snapshots of the vendor blog manuals (user manual, Tezuka manual, openwifi manual) |
| `docs/pdf/plutosky/` | Key PDFs copied for the offline collection |

## The 30-second version

- Factory state: **QSPI flash** = modified PlutoSDR firmware v0.38; **microSD** = Tezuka firmware. Boot switch picks which one runs.
- Plug the **USB2.0** port into a PC → board is `192.168.2.1`, appears as network adapter + USB drive + serial. `iio_info -u ip:192.168.2.1` verifies.
- The middle **DEBUG** USB-C port is an FT2232H: **serial console (115200) + JTAG** — this is the port that showed up as `/dev/ttyUSB5` on our host.
- Default login everywhere: `root` / `analog` (openwifi image: `root` / `openwifi`).
- openwifi is an **officially supported target** (`plutosky_r2`) in the openwifi buildroot flow — but it flashes to QSPI, not SD, and the RF front end realistically limits it to 2.4 GHz.

# PlutoSky R2 — references

## Vendor (OpenSourceSDRLab)

| Resource | Link / location |
|---|---|
| Product page | <https://opensourcesdrlab.com/products/plutosky-r2> |
| Vendor repo (cloned) | `repos/opensourcesdrlab/PlutoSky-R2/` — upstream: <https://github.com/OpenSourceSDRLab/PlutoSky-R2> |
| Schematic (PDF) | `repos/opensourcesdrlab/PlutoSky-R2/hardware/PlutoSky-R2_Schematic.pdf` |
| Quick Start Guide | `repos/opensourcesdrlab/PlutoSky-R2/docs/Quick-Start-Guide.md` (+PDF) |
| Firmware Releases | <https://github.com/OpenSourceSDRLab/PlutoSky-R2/releases> — SD-card zip, QSPI zip, `jtag_spi_openwifi.zip` |
| Firmware source patches | `repos/opensourcesdrlab/PlutoSky-R2/firmware/source/` — diff against ADI plutosdr-fw v0.38 |
| GNU Radio examples | `repos/opensourcesdrlab/PlutoSky-R2/gnuradio/` — loopback, RF loopback, two-PC file transfer, live camera |
| Vivado bare-metal tests | `repos/opensourcesdrlab/PlutoSky-R2/vivado/` — AD936X reference design + peripheral tests (Vivado 2021.1) |
| **User manual** (blog) | <https://blog.opensourcesdrlab.com/archives/plutosky-r2-user-manual> — offline: `docs/wiki/opensourcesdrlab/plutosky-r2-user-manual/` |
| **Tezuka manual** (blog) | <https://blog.opensourcesdrlab.com/archives/plutosky-r2-tezuka-firmware-user-manual> — offline: `docs/wiki/opensourcesdrlab/plutosky-r2-tezuka-firmware-user-manual/` |
| **openwifi manual** (blog) | <https://blog.opensourcesdrlab.com/archives/plutosky-r2-openwifi-user-manual> — offline: `docs/wiki/opensourcesdrlab/plutosky-r2-openwifi-user-manual/` |
| Video: Windows manual | <https://www.youtube.com/watch?v=a-ufK1EsBNM> |
| Videos: Ubuntu manual | <https://www.youtube.com/watch?v=t9zjT0DF9BU>, <https://www.youtube.com/watch?v=1UBGZGpJbus> |
| Support | support@opensourcesdrlab.com, vendor forum + Discord (linked on product page) |

Sibling products (context, **not** our board): PlutoSky R1 (XC7Z020-CLG400,
repo `OpenSourceSDRLab/PlutoSky_7020_AD936X_SDR`), PlutoSky P1 (XC7Z010+AD9363
entry level, repo `OpenSourceSDRLab/PlutoSky-P1`).

## openwifi upstream

| Resource | Location |
|---|---|
| Board port notes (authoritative) | `repos/open-sdr/openwifi/kernel_boot/boards/plutosky_r2/README.md` |
| Device tree | `repos/open-sdr/openwifi/kernel_boot/boards/plutosky_r2/devicetree.dts` |
| Buildroot build instructions | `repos/open-sdr/openwifi/doc/img_build_instruction/buildroot/README.md` |
| Build script | `repos/open-sdr/openwifi/buildroot-build.sh` (`plutosky_r2` target) |
| Prebuilt XSA (local) | `repos/open-sdr/openwifi-hw-img/boards/plutosky_r2/sdk/system_top.xsa` |
| FPGA project source | `repos/open-sdr/openwifi-hw/boards/plutosky_r2/` |

## Tezuka firmware

| Resource | Link |
|---|---|
| Project | <https://github.com/F5OEO/tezuka_fw> |
| Releases (use `tezuka-plutoskyr2-*.zip` → `sdimg/` only) | <https://github.com/F5OEO/tezuka_fw/releases> |

## ADALM-PLUTO ecosystem (applies because the board is firmware-compatible)

| Resource | Link |
|---|---|
| ADI PlutoSDR users wiki | <https://wiki.analog.com/university/tools/pluto/users> |
| plutosdr-fw upstream | <https://github.com/analogdevicesinc/plutosdr-fw> |
| PlutoSDR USB drivers (Windows) | linked from the ADI users wiki |
| libiio / iio-oscilloscope | already cloned in `repos/analogdevicesinc/` |

## Shared transceiver documentation (same as ZedBoard track)

The AD9361 data sheet, UG-570 reference manual, UG-671 register map, the IIO
driver docs and the Zynq-7000 TRM are in `docs/pdf/` and `docs/wiki/analog/` —
they apply unchanged to this board. See `INDEX.md` section 1–2.

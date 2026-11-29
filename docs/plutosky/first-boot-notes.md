# First boot notes — our unit, 2026-11-27

Observed on the lab PlutoSky R2 through the DEBUG serial console
(`/dev/ttyUSB5`, 115200). Kept as lab documentation; compare future boots
against this baseline.

## What was observed

```
U-Boot PlutoSDR v0.38-dirty (Dec 16 2025 - 19:40:53 -0800)
Model: Zynq Pluto SDR Board
DRAM: 1 GiB
SF: Detected W25Q128BV ... 16 MiB            <- the 16 MB QSPI flash
reading uEnv.txt  →  Importing environment from SD
Copying Linux from SD to RAM: uImage 4.5 MB, devicetree.dtb 22 kB, uramdisk 6.6 MB
Linux version 5.15.0 ... #15 SMP PREEMPT Tue Dec 16 2025
Machine model: Analog Devices PlutoSDR Rev.C (Z7020/AD9363)
mmcblk0: asdfg 120 MiB (p1)                  <- tiny PlutoSDR-layout SD card
ad9361 spi0.0: AD936x Rev 0 successfully initialized
cf_axi_dds / cf_axi_adc probed               <- the ADI PL data path is live
usb0: RNDIS/CDC gadget up (HOST MAC 00:e0:22:...)
eth0: RTL8211F Gigabit PHY detected          <- Ethernet present in this bitstream
Welcome to Pluto / pluto login:
```

## What this tells us

1. **The unit booted from the SD card**, not QSPI — U-Boot imported `uEnv.txt`
   from SD and loaded the kernel/ramdisk/dtb from SD. The boot switch was in
   the SD position (or a firmware arrangement chain-loading SD).
2. **The SD card is the factory PlutoSDR-layout card** (~120 MiB, volume
   `asdfg`). Whether it is the Tezuka build or the vendor v0.38 SD build was
   not yet determined — check for the Tezuka web dashboard at
   `http://192.168.2.1` (dashboard + Maia-SDR waterfall ⇒ Tezuka).
3. **`Z7020/AD9363` in the model string is not evidence of the RFIC** — the
   stock device tree always says that. The AD9361-vs-AD9363 question stays open
   until checked per `README.md` §variant.
4. **The AD936x probe succeeded** — RF chip alive on SPI (`spi0.0`), the same
   driver/bindings family as the ZedBoard setup. `cf_axi_dds`/`cf_axi_adc`
   probed means the FPGA data path matches the ADI reference arrangement.
5. **DDR is 1 GiB** — confirms the R2-class hardware (original PLUTO has 512 MB).
6. The kernel command line `root=/dev/ram rw` + busybox ramdisk — PlutoSDR
   style, everything in RAM, no persistent rootfs (config persists via U-Boot
   env / USB mass-storage `config.txt` only).

## Baseline facts for the bench

| | |
|---|---|
| Serial | `/dev/ttyUSB5` @ 115200 (DEBUG port) |
| Boot medium observed | SD, switch in SD position |
| USB gadget IP | `192.168.2.1` (not yet verified from host) |
| Ethernet | RTL8211F link detected; stock default `192.168.1.10` |
| Login | `root` / `analog` |
| MACs | random per boot (`using random self/host ethernet address`) — expected pluto behavior |

## Open items / next checks

- [x] ~~RFIC variant check~~ **RESOLVED 2026-11-27: genuine AD9361.** LO tunes to 150 MHz and 5.8 GHz — far outside the AD9363 range (325–3800 MHz). `hw_model: PlutoSDR Rev.C (Z7020-AD9361)`, `ad9361-phy,model: ad9361`, FULL gain table. Our unit is the AD9361 bundle.
- [x] ~~Verify iio from host~~ **RESOLVED: `iio_info -u ip:192.168.5.200` works over the lab Ethernet** — full device tree visible (`ad9361-phy`, `cf-ad9361-dds/lpc` buffer devices, xadc). Note: the board takes **`192.168.5.200` on the lab LAN** (not the stock `192.168.1.10` — the Ethernet environment was already customized). The USB gadget address `192.168.2.1` times out from this host — USB cable path not in use.
- [x] ~~IQ capture smoke test~~ **RESOLVED: pyadi-iio capture works** — 2×2 channels at 20 MSPS / 18 MHz BW / 2.437 GHz, real data on both RX channels (rms ~116/136). The `wifi6-zed-lab` `zed_he` tooling drives this board unmodified — same ADI IIO interface as the ZedBoard.
- [ ] Determine firmware identity: Tezuka dashboard present? `cat /etc/os-release` on board
- [ ] Back up the factory SD card contents **before** any experiments (five files; see `firmware-and-boot.md`)
- [ ] Back up / note the QSPI state — the factory boot chain is irreplaceable-by-source for now

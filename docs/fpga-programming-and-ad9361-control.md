# FPGA programming (.bit / .bit.bin / BOOT.BIN) and AD9361 control on zed_fmcs2

This document explains the two things that are easy to confuse on the
ZedBoard + FMCOMMS2/3 setup, and how they connect:

1. **Programming the FPGA** (the Zynq-7020 PL fabric) with a *bitstream*.
2. **Controlling the AD9361** RF transceiver chip.

They are **not** the same operation:

- The bitstream configures the FPGA logic — it creates the data-path hardware
  (DMA engines, the AD9361 interface cores, the openwifi TX/RX blocks) inside
  the Zynq chip.
- The AD9361 itself is a separate RF chip on the FMC card. It is never
  "programmed" by the bitstream. It is **controlled over SPI** by the Linux
  kernel driver (`ad9361` IIO driver), which writes its registers to set
  frequency, gain, sample rate, filters, and so on.

```
FMCOMMS2/3 card                     ZedBoard (Zynq-7020)
┌─────────────┐   SPI (control)   ┌────────────────────────────────┐
│   AD9361    │◄─────────────────►│ PS: ad9361 IIO kernel driver   │
│  RF chip    │                   │     iio_info / pyadi-iio       │
│             │   LVDS/CMOS data  │                                │
│  TX/RX data │◄─────────────────►│ PL: cf-ad9361-lpc / -dds cores │
└─────────────┘   (bitstream!)    │     openwifi TX/RX, DMA        │
                                  └────────────────────────────────┘
```

## 1. The bitstream file formats — .bit vs .bit.bin vs BOOT.BIN

| File | Format | Used for | Produced by |
|------|--------|----------|-------------|
| `system_top.bit` | Binary bitstream **with a header** (Vivado tool metadata) | Input to bootgen; JTAG programming in Vivado Hardware Manager | Vivado (inside `system_top.xsa`) |
| `system_top.bit.bin` | **Headerless, byte-swapped** raw configuration data | Runtime FPGA reload through the Linux **fpga manager** | `bootgen -process_bitstream bin` |
| `BOOT.BIN` | Boot-image container: `[FSBL | system_top.bit | u-boot.elf]` | Boot-time FPGA programming by the **FSBL** before U-Boot/Linux | `bootgen` |

In this repo both output files are staged in `output/openwifi-boot/`:

- `BOOT.BIN` — the bootrom loads the FSBL, the FSBL programs the PL with the
  embedded bitstream, then hands over to U-Boot. **This is the normal path:**
  the FPGA is already configured when Linux boots.
- `system_top.bit.bin` — used at runtime to *reload* the FPGA without
  rebooting (see section 3). openwifi's scripts expect this file in
  `/root/openwifi/` on the board.

The `.bit` → `.bit.bin` conversion is part of the build
(`scripts/adi-kuiper-linux.sh bootbin`); manually it is:

```bash
unzip -o system_top.xsa system_top.bit
printf 'all:\n{\nsystem_top.bit\n}\n' > fpga.bif
bootgen -image fpga.bif -arch zynq -process_bitstream bin -w
# -> system_top.bit.bin
```

## 2. Boot-time FPGA programming (the normal boot)

```
BootROM → FSBL (in BOOT.BIN) → u-boot → Linux
              │
              └─ programs PL with the bitstream embedded in BOOT.BIN
                 before U-Boot even starts
```

How to verify on the board:

```bash
cat /sys/class/fpga_manager/fpga0/state
# expected: operating   (PL configured and running)

cat /proc/device-tree/model
# confirms which device tree booted
```

If `fpga0` is missing or `state` is not `operating`, the bitstream was never
loaded — check that `BOOT.BIN` on the SD boot partition is the one from
`output/openwifi-boot/` (the zed_fmcs2 design), not a leftover from another
image.

## 3. Runtime FPGA reload (no reboot)

openwifi reloads the PL at runtime — for example when switching between the
openwifi design and a different FPGA image — using the **Zynq fpga manager**.
The userspace script is `~/openwifi/load_fpga_img.sh` on the board. Reading it
is the best documentation; the core steps are:

```bash
# 1. quiesce everything that touches the PL
ifconfig sdr0 down
rmmod sdr openofdm_rx openofdm_tx rx_intf tx_intf xpu

# 2. unbind the AD9361 control + data-path drivers
#    (zynq-7000 device names; see section 4)
echo spi0.0                         > /sys/bus/spi/drivers/ad9361/unbind
echo 79020000.cf-ad9361-lpc         > /sys/bus/platform/drivers/cf_axi_adc/unbind
echo 79024000.cf-ad9361-dds-core-lpc > /sys/bus/platform/drivers/cf_axi_dds/unbind

# 3. load the new bitstream through the fpga manager
echo 0 > /sys/class/fpga_manager/fpga0/flags
cp system_top.bit.bin /lib/firmware/
echo system_top.bit.bin > /sys/class/fpga_manager/fpga0/firmware

# 4. re-bind the drivers — the AD9361 is re-initialized over SPI
echo spi0.0                          > /sys/bus/spi/drivers/ad9361/bind
echo 79024000.cf-ad9361-dds-core-lpc > /sys/bus/platform/drivers/cf_axi_dds/bind
echo 79020000.cf-ad9361-lpc          > /sys/bus/platform/drivers/cf_axi_adc/bind
```

Important details:

- The file written to the fpga manager must be the **`.bit.bin` format**
  (headerless), not the `.bit` with the Vivado header.
- `flags = 0` means a full reconfiguration. The fpga-region in the
  `zed_fmcs2` device tree (`fpga-full` node) re-applies the PL-side device
  tree nodes after loading.
- `load_fpga_img.sh` additionally stops/restarts `iiod` while the PL is
  replaced, because a userspace IIO client touching the AXI cores during
  reprogramming can lock the bus.
- The standard openwifi driver bring-up `~/openwifi/wgd.sh` calls this
  automatically when a `system_top.bit.bin` is present in the current
  directory (`OPENWIFI_RELOAD_FPGA=0/1` overrides).

## 4. How the AD9361 is controlled

### The split: SPI for control, AXI/PL for data

After the FPGA is programmed, three kernel drivers bind (device tree nodes in
`zed_fmcs2/devicetree.dts`):

| Driver | Binds to | Role |
|--------|----------|------|
| `ad9361` (SPI) | `spi0.0` / `ad9361-phy@0` (`adi,ad9361`) | **Control**: initialize the RF chip, set LO frequency, gain, bandwidth, sample rate, AGC, calibrations |
| `cf_axi_adc` | `79020000.cf-ad9361-lpc` (`adi,axi-ad9361-6.00.a`) | **RX data**: capture I/Q samples coming from the AD9361 through the PL |
| `cf_axi_dds` | `79024000.cf-ad9361-dds-core-lpc` | **TX data**: DDS/buffer playback feeding I/Q samples to the AD9361 |

The SPI interface is inside the Zynq PS and wired to the FMC connector, so
AD9361 *control* works as soon as the kernel boots — but the data-path cores
only exist if the correct bitstream is in the PL.

### Verifying control on the board

```bash
ls /sys/bus/iio/devices/
# expect entries like iio:device0 (ad9361-phy), cf-ad9361-lpc, cf-ad9361-dds-core-lpc

cat /sys/bus/iio/devices/iio:device0/name    # -> ad9361-phy

iio_info | grep -E 'ad9361|cf-ad9361'        # if libiio tools are installed
```

### Controlling it: IIO attributes

Everything the driver exposes is a file under the ad9361-phy IIO device.
Examples (run on the board):

```bash
cd /sys/bus/iio/devices/iio:device0   # the ad9361-phy device (number may vary)

# LO frequencies
cat out_altvoltage0_RX_LO_frequency          # read RX LO (Hz)
echo 2400000000 > out_altvoltage0_RX_LO_frequency
echo 2400000000 > out_altvoltage1_TX_LO_frequency

# RX gain control mode and gain
cat in_voltage0_gain_control_mode            # manual / slow_attack / fast_attack
echo manual > in_voltage0_gain_control_mode
echo 40 > in_voltage0_hardwaregain           # dB

# sample rate and RF bandwidth
echo 25000000 > in_voltage_sampling_frequency
echo 20000000 > in_voltage_rf_bandwidth
```

The full attribute list is the AD9361 IIO ABI; the driver source is
`drivers/iio/adc/ad9361.c` in the ADI kernel tree (`.cache/adi-linux` after a
fetch), and the offline wiki copies under `docs/wiki/analog/` document the
meaning of each knob.

### Controlling it: pyadi-iio / libiio over Ethernet

The Kuiper/openwifi rootfs runs `iiod` (the IIO daemon). From the host PC:

```bash
iio_info -u ip:192.168.5.168 | grep -A3 ad9361-phy
```

```python
import adi
sdr = adi.ad9361(uri="ip:192.168.5.168")
sdr.rx_lo = 2400000000
sdr.tx_lo = 2400000000
sdr.sample_rate = 25000000
sdr.rx_rf_bandwidth = 20000000
sdr.gain_control_mode_chan0 = "manual"
sdr.rx_hardwaregain_chan0 = 40
iq = sdr.rx()          # complex64 numpy buffer via the cf-ad9361-lpc core
```

See `docs/datapath-and-iq-streaming.md` for the full streaming recipes
(`pyadi-iio`, `iio_readdev`, Gqrx, SDR++) — that guide covers the *data* side;
this document covers the *programming/control* side.

### Controlling it: openwifi mode

When the openwifi design is in the PL, the AD9361 does not directly serve
user-space I/Q. Instead the openwifi driver (`sdr.ko`, a mac80211 driver)
configures the AD9361 through the same kernel driver internally, and you
control the radio with Wi-Fi tools:

```bash
cd ~/openwifi
./wgd.sh                 # load FPGA img + insmod openwifi modules -> sdr0 interface
sdrctl dev sdr0 set reg ...   # openwifi-specific register access
hostapd hostapd-openwifi.conf # run as an AP (fosdem.sh wraps this+dhcp+web)
```

`./fosdem.sh` is the canned demo: `wgd`-style bring-up, static IP
192.168.13.1 on `sdr0`, dhcpd, hostapd, and a small web server.

## 5. End-to-end summary for zed_fmcs2

1. `BOOT.BIN` (FSBL + bitstream + U-Boot) boots the board **with the FPGA
   already programmed** — nothing else needed for the PL.
2. Linux device tree binds `ad9361` on `spi0.0`; the kernel driver initializes
   the RF chip over SPI. `iio:device*` nodes appear.
3. Use `iio` sysfs / `iio_info` / `pyadi-iio` to control frequency, gain,
   bandwidth — or boot openwifi and control it as `sdr0`.
4. To swap FPGA designs without rebooting, use `system_top.bit.bin` through
   the fpga manager (section 3) — then let the drivers rebind so the AD9361 is
   re-initialized against the new logic.

## 6. Troubleshooting

| Symptom | Likely cause / fix |
|---------|--------------------|
| `/sys/class/fpga_manager/fpga0` missing | kernel booted without fpga manager support or wrong dtb — use the `zed_fmcs2` `devicetree.dtb` from `output/openwifi-boot/` |
| `state` never reaches `operating` after runtime reload | wrong file format — you wrote `.bit` instead of `.bit.bin`; regenerate with `bootgen -process_bitstream bin` |
| No `iio:device` entries at all | FPGA not programmed, or the wrong (non-ADI) kernel — the `ad9361` driver only exists in the ADI kernel; check `CONFIG_AD9361=y` in `output/openwifi-boot/kernel.config` |
| `ad9361` probe errors in `dmesg` (`ad9361 spi0.0`) | FMC card not seated / powered, or the bitstream in the PL is not the fmcomms2-compatible design — the AD9361 interface cores are missing |
| FPGA reload hangs | unbind order wrong or `iiod` still running — follow `load_fpga_img.sh` exactly; never write the fpga manager while a DMA/consumer is active |
| iio works but no Wi-Fi interface | openwifi modules not loaded — run `~/openwifi/wgd.sh`; check `dmesg` for `sdr` probe output |

## References

- `repos/open-sdr/openwifi/user_space/load_fpga_img.sh` — the authoritative runtime-reload procedure
- `repos/open-sdr/openwifi/user_space/wgd.sh` — driver + FPGA bring-up logic
- `repos/open-sdr/openwifi/kernel_boot/boards/zed_fmcs2/devicetree.dts` — the exact device tree nodes (`ad9361-phy@0`, `cf-ad9361-lpc`, `cf-ad9361-dds-core-lpc`, `fpga-full` region)
- `docs/datapath-and-iq-streaming.md` — data-path flowcharts and streaming recipes
- `docs/wiki/analog/` — offline ADI wiki (AD9361 IIO driver attribute documentation)
- AMD UG585 (Zynq-7000 TRM, in `docs/pdf/`) — PCAP/fpga manager internals

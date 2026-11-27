# ZedBoard (Zynq-7020) + AD-FMCOMMS3 Datapath & I/Q Streaming Guide

This note documents how the **Zynq-7020 PS (ARM)** and **PL (FPGA fabric)** work together with the **AD9361** (`AD-FMCOMMS3-EBZ`), how to switch between the **ADI 2×2** and **openwifi** bitstreams on the SD card, and how to stream live I/Q samples to Python, CLI tools, and desktop SDR software (**Gqrx** and **SDR++**).

---

## 1. Does I/Q Streaming Use the Zynq-7020 PL?

**Yes.** All high-speed AD9361 data pins (`rx_clk_in`, `rx_frame_in`, `rx_data_in[5:0]`, `tx_clk_out`, `tx_frame_out`, `tx_data_out[5:0]`) connect across the FMC LPC header exclusively to **Zynq PL Banks 34 & 35** (`LVDS_25`, requiring `J18 = 2.5V`). Without the PL bitstream in `BOOT.BIN`, the PS (ARM) cannot send or receive I/Q samples.

What differs between the two FPGA images is **how much DSP lives in the PL vs. software**:

| Component / Stage | **ADI 2×2 (`fmcomms2/zed`)** | **openwifi (`zed_fmcs2`)** |
|---|---|---|
| **AD9361 LVDS PHY + Calibration** | **PL** (`cf-ad9361-lpc` @ `0x79020000`, `cf-ad9361-dds-core-lpc` @ `0x79024000`) | **PL** (`cf-ad9361-lpc` @ `0x79020000`, `cf-ad9361-dds-core-lpc` @ `0x79024000`) |
| **DMA to DDR3** | **PL** (`axi_dmac` RX @ `0x7c400000`, TX @ `0x7c420000`) | **PL** (`axi_dma` @ `0x80400000` / `0x80410000`) |
| **OFDM FFT/IFFT, Equalizer, Viterbi** | **Software** (`pyadi-iio`, `Gqrx`, `SDR++` on PS/PC) | **PL** (`openofdm_rx` @ `0x83c30000`, `openofdm_tx` @ `0x83c10000`) |
| **CSMA/CA & 10 µs SIFS ACK** | None | **PL** (`xpu` @ `0x83c40000`, `rx_intf` @ `0x83c20000`, `tx_intf` @ `0x83c00000`) |
| **CSI / Triggered I/Q Tap** | Computed in software from raw I/Q | **PL** (`side_ch` @ `0x83c50000`, max `iq_len_init=4095` on 7Z020) |
| **Radio Channels & Bandwidth** | **2×2 MIMO** (`[0, 1]`), up to **56 MHz** | **1×1 SISO**, **20 MHz** Wi-Fi 4 (`sdr0` `mac80211`) |

---

## 2. Datapath Flowcharts

### A. ADI 2×2 (`fmcomms2/zed`) — Raw I/Q Streaming Datapath

```mermaid
flowchart TB
    subgraph RF["AD-FMCOMMS3-EBZ (FMC Card)"]
        ANT_RX["RX1A / RX2A Antennas"] --> RX_FE["AD9361 2x RX Chain<br/>(LNA -> RX_LO Mixer -> LPF -> 12-bit ADC -> FIR/HB)"]
        TX_FE["AD9361 2x TX Chain<br/>(12-bit DAC <- FIR/HB <- LPF <- TX_LO Mixer <- PA)"] --> ANT_TX["TX1A / TX2A Antennas"]
        SPI_SLAVE["AD9361 SPI & Control Pins<br/>(resetb, enable, txnrx, en_agc)"]
    end

    subgraph PL["Zynq-7020 PL (FPGA Fabric, Bank 34/35 @ VADJ=2.5V)"]
        direction TB
        AXI_ADC["cf-ad9361-lpc @ 0x79020000<br/>(LVDS IDDR -> IQ/DC Cal -> 4ch Unpack:<br/>voltage0..3 = RX1_I/Q, RX2_I/Q)"]
        RX_DMAC["axi_dmac RX @ 0x7c400000<br/>(S2MM High-Speed DMA)"]

        TX_DMAC["axi_dmac TX @ 0x7c420000<br/>(MM2S High-Speed DMA)"]
        AXI_DDS["cf-ad9361-dds-core-lpc @ 0x79024000<br/>(MUX: DMA Samples OR 8x DDS Tones -> LVDS ODDR)"]
    end

    subgraph PS["Zynq-7020 PS (Dual ARM Cortex-A9, Kuiper Linux)"]
        direction TB
        DDR["512 MB DDR3 RAM<br/>(IIO Ring Buffers)"]
        KDRV["Linux Kernel IIO Subsystem<br/>- ad9361-phy (iio:device1)<br/>- cf-ad9361-dds-core-lpc (iio:device3)<br/>- cf-ad9361-lpc (iio:device4)"]
        IIOD["iiod Daemon (TCP :30431)<br/>or On-Board Python (pyadi-iio)"]
        GEM0["Gigabit Ethernet GEM0 @ 0xe000b000<br/>(eth0)"]
    end

    subgraph HOST["Host PC"]
        APPS["DSP / SDR Software<br/>- Gqrx (soapyplutosdr)<br/>- SDR++ (Network Source)<br/>- iio_readdev / pyadi-iio (FFT, OFDM, Constellation)"]
    end

    %% High-speed RX path
    RX_FE == "LVDS 2R2T RX<br/>(rx_clk, rx_frame, rx_data[5:0])" ==> AXI_ADC
    AXI_ADC == "64-bit FIFO<br/>(4x 16-bit I/Q)" ==> RX_DMAC
    RX_DMAC == "AXI HP0 (64-bit)" ==> DDR

    %% High-speed TX path
    DDR == "AXI HP1 (64-bit)" ==> TX_DMAC
    TX_DMAC == "64-bit FIFO<br/>(4x 16-bit I/Q)" ==> AXI_DDS
    AXI_DDS == "LVDS 2R2T TX<br/>(tx_clk, tx_frame, tx_data[5:0])" ==> TX_FE

    %% Control & Userspace path
    DDR <--> KDRV
    KDRV -. "PS SPI0 (spi0.0) & EMIO GPIO<br/>(Tune LO, BW, Sample Rate, Gain)" .-> SPI_SLAVE
    KDRV -. "M_AXI_GP0 (32-bit AXI-Lite)<br/>(Register Control & Interrupts)" .-> AXI_ADC
    KDRV -. "M_AXI_GP0" .-> AXI_DDS
    KDRV <--> IIOD
    IIOD <==> GEM0
    GEM0 <== "Ethernet TCP/UDP<br/>(I/Q Stream + Control)" ==> APPS
```

### B. Side-by-Side Comparison: ADI 2×2 vs. `openwifi` (`zed_fmcs2`)

```text
====================================================================================================
A) ADI 2x2 (fmcomms2/zed) — Raw 2x2 I/Q Streaming (DSP in Software)
====================================================================================================

  [AD9361 RF]                     [Zynq-7020 PL (FPGA)]                  [Zynq-7020 PS (ARM)]
  +---------+   LVDS    +------------------------+   +---------------+   +------------------+
  | 2x RX   | ========> | cf-ad9361-lpc          |=> | axi_dmac (RX) |=> | DDR3 -> iiod     | ==> Ethernet
  | ADC     |  (Bank    | 0x79020000             |   | 0x7c400000    |   | /dev/iio:device4 |     to PC
  +---------+  34/35)   +------------------------+   +---------------+   +------------------+     (Gqrx,
  | 2x TX   | <======== | cf-ad9361-dds-core-lpc |<= | axi_dmac (TX) |<= | DDR3 <- iiod     | <== SDR++,
  | DAC     |           | 0x79024000 (DMA / DDS) |   | 0x7c420000    |   | /dev/iio:device3 |     Python)
  +---------+           +------------------------+   +---------------+   +------------------+
       ^                                                     ^                    |
       +--------------------- SPI0 (spi0.0) & M_AXI_GP0 -----+--------------------+


====================================================================================================
B) openwifi (zed_fmcs2) — Hardware 802.11a/g/n OFDM PHY & Low-MAC in PL
====================================================================================================

  [AD9361 RF]                     [Zynq-7020 PL (FPGA)]                               [Zynq-7020 PS]
  +---------+   LVDS    +---------------+   +---------------+   +-----------------+   +------------+
  | 1x RX   | ========> | cf-ad9361-lpc |=> | rx_intf &     |=> | openofdm_rx     |=> | axi_dma    |=> sdr0
  | (20MHz) |           | 0x79020000    |   | xpu (CCA/ACK) |   | (FFT/EQ/Viterbi)|   | 0x80400000 |   (mac80211)
  +---------+           +---------------+   | 0x83c40000    |   | 0x83c30000      |   +------------+
  | 1x TX   | <======== | DDS / TX mux  |<= | tx_intf &     |<= | openofdm_tx     |<= | axi_dma    |<= sdr0
  | (20MHz) |           | 0x79024000    |   | xpu (CSMA/CA) |   | (Enc/QAM/IFFT)  |   | 0x80410000 |   (hostapd)
  +---------+           +---------------+   +---------------+   +-----------------+   +------------+
                                                    |                    |
                                                    v                    v
                                            +-------------------------------------+   +------------+
                                            | side_ch @ 0x83c50000                |=> | side_ch.ko |=> UDP to PC
                                            | (Triggered I/Q <=4095 & CSI Tap)    |   | side_ch_ctl|   (iq_capture.py)
                                            +-------------------------------------+   +------------+
```

---

## 3. Switching Boot Modes on the Kuiper SD Card (`/boot`)

On a booted Kuiper card (default SSH user `analog`, or `root` once `PermitRootLogin yes` is enabled):

### Switch to ADI 2×2 (`fmcomms2/zed`) for `docs/course/labs/adi_2x2/`

`BOOT/zynq-zed-adv7511-ad936x-fmcomms2-3-4/` on the Kuiper card contains the ADI 2×2 `BOOT.BIN` and `devicetree.dtb`. If the ZedBoard SD socket reports `(ro)`, patch `disable-wp;` onto `mmc@e0100000` before rebooting:

```bash
# On the ZedBoard (as root or via sudo)
mkdir -p /boot/backup-openwifi
cp -a /boot/BOOT.BIN /boot/devicetree.dtb /boot/backup-openwifi/
cp -f /boot/zynq-zed-adv7511-ad936x-fmcomms2-3-4/BOOT.BIN /boot/BOOT.BIN

dtc -I dtb -O dts -o /tmp/adi2x2.dts \
  /boot/zynq-zed-adv7511-ad936x-fmcomms2-3-4/zynq-zed-adv7511-ad9361-fmcomms2-3/devicetree.dtb
sed -i '/mmc@e0100000/,/reg = <0xe0100000/ s/status = "okay";/status = "okay";\n\t\t\tdisable-wp;/' /tmp/adi2x2.dts
dtc -I dts -O dtb -o /boot/devicetree.dtb /tmp/adi2x2.dts
rm -f /tmp/adi2x2.dts
sync && reboot
```

After reboot, verify on the host PC that both DMA buffer devices appear:

```bash
iio_info -u ip:<board-ip> | grep -E "iio:device|buffer capable"
# Expected:
#   iio:device3: cf-ad9361-dds-core-lpc (buffer capable)
#   iio:device4: cf-ad9361-lpc (buffer capable)
```

### Switch back to `openwifi` (`zed_fmcs2`) for `docs/course/labs/openwifi/`

Restore the `zed_fmcs2` `BOOT.BIN` and `devicetree.dtb` (and ensure `/boot/uImage` matches `/lib/modules/$(uname -r)` when using locally built `.ko` modules from `/root/openwifi` or `output/openwifi-boot/modules/`):

```bash
cp -f /boot/backup-openwifi/BOOT.BIN /boot/BOOT.BIN
cp -f /boot/backup-openwifi/devicetree.dtb /boot/devicetree.dtb
# If using the stock 5.15 openwifi rootfs modules:
# cp -f /boot/backup-openwifi-5.15/uImage /boot/uImage
sync && reboot
```

---

## 4. Streaming I/Q in ADI 2×2 Mode (`fmcomms2/zed`)

Replace `<board-ip>` with your ZedBoard IP (for example `192.168.5.168` or `analog.local`).

### A. Python 2×2 TX/RX (`pyadi-iio`)

Start from `repos/analogdevicesinc/pyadi-iio/examples/ad9361_example.py`. If `pyadi-iio` is installed on the host PC, set `uri="ip:<board-ip>"`; if running on the ZedBoard directly over SSH, set `uri="ip:127.0.0.1"` (or `"local:"`):

```python
import adi
import numpy as np

sdr = adi.ad9361(uri="ip:<board-ip>")
sdr.rx_enabled_channels = [0, 1]
sdr.tx_enabled_channels = [0, 1]
sdr.tx_lo = int(2.437e9)
sdr.rx_lo = int(2.437e9)
sdr.sample_rate = int(30.72e6)
sdr.rx_rf_bandwidth = int(20e6)
sdr.tx_rf_bandwidth = int(20e6)
sdr.tx_hardwaregain_chan0 = -30
sdr.tx_hardwaregain_chan1 = -30
sdr.gain_control_mode_chan0 = "slow_attack"
sdr.gain_control_mode_chan1 = "slow_attack"
sdr.rx_buffer_size = 4096

# Capture one 2x2 buffer (complex64 per channel)
_ = sdr.rx()  # discard first stale buffer
rx0, rx1 = sdr.rx()
```

### B. `libiio` CLI (`iio_readdev`)

Stream interleaved 16-bit signed I/Q (`RX1_I`, `RX1_Q`, `RX2_I`, `RX2_Q`) to a binary file (`4096 × 4 × 2 = 32768` bytes):

```bash
iio_readdev -u ip:<board-ip> -b 4096 -s 4096 cf-ad9361-lpc > rx_2x2.bin
```

Select only RX1 (`voltage0`, `voltage1`) for a single 1R1T I/Q stream:

```bash
iio_readdev -u ip:<board-ip> -b 4096 -s 4096 cf-ad9361-lpc voltage0 voltage1 > rx1.bin
```

### C. Live Spectrum & Waterfall GUI on Host PC

#### Option 1: Gqrx (direct control over Ethernet)

Install `gqrx` and the `soapyplutosdr` (`libiio` AD9361) plugin on Arch/CachyOS:

```bash
sudo pacman -S gqrx soapyplutosdr
gqrx
```

In **Configure I/O devices**:
- **Device:** `Other...`
- **Device string:** `driver=plutosdr,hostname=<board-ip>`
- **Input rate:** `2400000` (2.4 MSPS; or up to ~10 MSPS over Gigabit Ethernet)

#### Option 2: SDR++ (`sdrpp` via UDP Network Source)

Tune `ad9361-phy` over `libiio` and pipe RX1 (`voltage0`, `voltage1`) to `sdrpp`:

```bash
iio_attr -u ip:<board-ip> -c ad9361-phy -o altvoltage0 frequency 100100000
iio_attr -u ip:<board-ip> -c ad9361-phy -i voltage0 sampling_frequency 2400000
iio_attr -u ip:<board-ip> -c ad9361-phy -i voltage0 rf_bandwidth 2000000

iio_readdev -u ip:<board-ip> -b 4096 cf-ad9361-lpc voltage0 voltage1 | nc -u 127.0.0.1 5000
```

In `sdrpp` (**Source** panel):
- **Source:** `Network Source`, **Protocol:** `UDP`
- **Host / Port:** `127.0.0.1` / `5000`
- **Sample type:** `Int16`, **Sample rate:** `2400000`

---

## 5. Streaming I/Q in `openwifi` Mode (`zed_fmcs2`)

In `openwifi` mode, `cf-ad9361-lpc` does not expose a generic `libiio` DMA stream because the PL routes samples through `xpu` and `openofdm_rx`. Instead, capture triggered I/Q bursts via `side_ch` (see `repos/open-sdr/openwifi/doc/app_notes/iq.md` and `docs/course/labs/openwifi/02-csi-iq-constellation.md`):

On the ZedBoard (matching the kernel version in `/lib/modules/$(uname -r)`):

```bash
cd /root/openwifi
./wgd.sh
./monitor_ch.sh sdr0 11
insmod side_ch.ko iq_len_init=4095   # Zynq-7020 max FIFO < 4096
./side_ch_ctl wh3h01                 # enable I/Q capture source
./side_ch_ctl wh11d4094              # pre-trigger length for zed_fmcs2
# Optional free-running trigger (continuous capture without packets):
# ./side_ch_ctl wh8d0 && ./side_ch_ctl wh5d1
./side_ch_ctl g
```

On the host PC (`192.168.10.1`):

```bash
python3 repos/open-sdr/openwifi/user_space/side_ch_ctl_src/iq_capture.py 4095
```


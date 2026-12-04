# ofdm-link — System Specification

| | |
|---|---|
| Document status | Living specification, revision 1 (2026-11-27) |
| Scope | Whole `projects/ofdm-link/` project: hardware, boot, device tree, PS/PL datapath, RF front end, PHY/waveforms, applications, operation, verification, roadmap |
| Audience | Engineers joining the project; no prior FPGA knowledge assumed |
| Companion documents | `projects/ofdm-link/milestones.md` (status), `projects/ofdm-link/reports/` (evidence per milestone), `docs/ofdm-link/masterplan.md` (original plan) |

Every statement in this document carries one of three confidence levels:

- **[V] Verified** — measured on the bench or read from the running board / factory backup. Evidence is cited.
- **[D] Design** — implemented and validated in simulation or on the host, not yet exercised on the target path.
- **[P] Planned** — proposed, not implemented.

Where a section describes something that does **not** work, it says so explicitly.

---

## 1. Purpose and current state

### 1.1 Goal

Transfer application data (files, images, live video) between two Zynq-7000 SDR boards over a real RF link, and understand every layer between the application byte and the antenna well enough to modify it.

### 1.2 Current state at a glance

| Layer | State |
|---|---|
| Hardware bring-up, factory backup | [V] done, both boards |
| Vendor firmware v0.38 on both boards | [V] running, AD9361 probes, IIO reachable over Ethernet |
| Real-time QPSK file transfer over RF | [V] byte-identical MP4 (`reports/rf-demos/file-transfer-qpsk.md`) |
| Real-time QPSK live video over RF | [V] ~8 fps, ~161–165 ms median latency (`reports/rf-demos/live-video-qpsk.md`) |
| Multi-waveform campaign (OOK, AM, NBFM, FSK, BPSK/QPSK/8PSK/16QAM, OFDM) | [V] done (`reports/rf-demos/waveform-lab-campaign.md`) |
| 802.11a/g OFDM reference PHY (Octave) | [D] validated against external golden captures; [V] one time-scaled over-the-air packet decoded |
| openwifi hardware PHY (802.11 in FPGA) | **Blocked** — upstream bitstream targets the wrong FPGA package (section 4.3) |
| Custom PL datapath, common SD image for PlutoSky + ZedBoard | [P] roadmap (section 13) |

### 1.3 The architectural pivot

The original architecture decision (2026-06-10) was to use the **openwifi** FPGA 802.11 PHY as the transport. On 2026-11-27 this was proven impossible with the upstream bitstream on the boards actually on the bench. The project pivoted to the **vendor firmware + host-side software PHY** architecture described in section 2. The openwifi path remains documented in section 12 because the retarget is possible future work and because its datapath is the reference for a real FPGA PHY.

---

## 2. System architecture

### 2.1 Deployed architecture (host-side software PHY)

```mermaid
flowchart LR
    subgraph HOST_TX["Host PC — TX (GNU Radio / Python / Octave)"]
        direction TB
        HT1["App: file / JPEG video / text / audio / test bits"]:::host
        HT2["Framing + CRC"]:::host
        HT3["PHY TX: modulate, pulse-shape (complex IQ)"]:::host
        HT4["libiio network client"]:::host
        HT1 --> HT2 --> HT3 --> HT4
    end

    subgraph B1["Board 1 (TX) .200"]
        direction TB
        B1_1["PS: Linux, iiod"]:::ps
        B1_2["PL: axi_ad9361 + DMA"]:::fpga
        B1_3["AD9361 TX chain"]:::rf
        B1_1 --> B1_2 --> B1_3
    end

    subgraph B2["Board 2 (RX) .201"]
        direction TB
        B2_1["AD9361 RX chain"]:::rf
        B2_2["PL: axi_ad9361 + DMA"]:::fpga
        B2_3["PS: Linux, iiod"]:::ps
        B2_1 --> B2_2 --> B2_3
    end

    subgraph HOST_RX["Host PC — RX (GNU Radio / Python / Octave)"]
        direction TB
        HR1["libiio network client"]:::host
        HR2["PHY RX: sync, equalise, demodulate"]:::host
        HR3["Deframing + CRC"]:::host
        HR4["App: file / JPEG video / text / audio / test bits"]:::host
        HR1 --> HR2 --> HR3 --> HR4
    end

    HOST_TX -->|"TCP, Ethernet 192.168.5.0/24"| B1
    B1 -.->|"2.45 GHz RF"| B2
    B2 -->|"TCP, Ethernet 192.168.5.0/24"| HOST_RX

    classDef host fill:#eef4ff,stroke:#4a76c9,color:#1a2b4c
    classDef ps fill:#eef9f0,stroke:#3d9950,color:#163b1e
    classDef fpga fill:#fff4e5,stroke:#d9822b,color:#4a2b09
    classDef rf fill:#fceef5,stroke:#c23b7a,color:#4a102b
```

Key property: **the boards are generic IQ converters.** All signal processing (modulation, synchronisation, decoding) runs on the host. The FPGA only moves samples between the AD9361 and DDR memory. This is why one firmware supports every waveform in section 9.

### 2.2 Two operating modes of the host PHY

| Mode | TX | RX | Used for |
|---|---|---|---|
| Real-time streaming | GNU Radio flowgraph → `fmcomms2_sink` | `fmcomms2_source` → GNU Radio flowgraph | QPSK file transfer, live video |
| Capture-and-decode | IQ file (`.cf32`) played cyclically | Fixed-length IQ capture to file, decoded offline | All waveform-lab demos, OFDM |

Capture-and-decode trades latency for flexibility: a capture can be re-decoded any number of times while the decoder is corrected, and no real-time demodulator has to be written per waveform.

### 2.3 Who owns time

This is the most important architectural consequence and the reason openwifi was originally chosen:

| | Host software PHY (deployed) | FPGA PHY (openwifi, blocked) |
|---|---|---|
| Sample-to-decision latency | milliseconds (network + OS scheduling) | microseconds |
| Can meet 802.11 SIFS (16 µs ACK turnaround) | No | Yes |
| MAC | none (one-way broadcast, repetition/CRC for reliability) | full CSMA/CA + L2 ACK/retry |
| Standard IP networking over the link | No | Yes (`wlan0`) |
| Waveform flexibility | Total | Fixed to 802.11a/g/n |

The deployed link is therefore **simplex and unacknowledged**: reliability comes from forward repetition and end-to-end CRC, not from retransmission.

---

## 3. Hardware specification

### 3.1 Boards [V]

Both bench boards are **PlutoSky 7020 (original)**, not PlutoSky R2. Identification evidence: QSPI flash `w25q128` (16 MiB), factory bitstream header `7z020clg400`, vendor repository specification.

| Item | Value |
|---|---|
| SoC | Xilinx Zynq-7000 `XC7Z020`, package **CLG400** |
| PS | 2 × ARM Cortex-A9 |
| PL | Artix-7 class fabric: ~85 k logic cells, 4.9 Mb block RAM, 220 DSP48E1 slices |
| DDR3 | 1 GB |
| QSPI flash | 16 MiB (`w25q128`) |
| RF transceiver | Analog Devices AD9361 (reported by IIO as `ad9361`; the device-tree model string says "Z7020/AD9363") |
| RF reference clock | 40 MHz (`clock@0`, `xo_correction` = 40000000) |
| Ethernet | Gigabit, PS GEM0, RGMII (`phy-mode = "rgmii-id"`) |
| Console | USB-C, shared with power: Digilent-style USB-serial, 115200 8N1 |
| Storage | microSD (PS SDIO) |

### 3.2 Why the package matters

`CLG400` and `CLG484` contain the same silicon die bonded to a different number of balls. The same ball name is a different I/O site in each package, and CLG400 bonds only 29 of the bank-13 I/Os that CLG484 exposes (57). **A bitstream is valid only for the exact device + package + board pinout it was built for.** This single fact blocked openwifi (section 4.3) and constrains the common SD image (section 13.3).

### 3.3 Bench network [V]

| Node | Address | Role |
|---|---|---|
| Board 1 | `192.168.5.200` | Transmitter |
| Board 2 | `192.168.5.201` | Receiver |
| Credentials | `root` / `analog` | ssh, vendor firmware |

Addresses are assigned at runtime (`ip addr add ... dev eth0`) and are **lost on power cycle**; the firmware defaults to DHCP. A persistent address can be set through the U-Boot environment variable `ipaddr_eth` (not done, to avoid writing QSPI).

### 3.4 ZedBoard [P]

The second target platform is the ZedBoard (`XC7Z020-CLG484`) with an AD-FMCOMMS2/3 FMC card (AD9361). It shares the SoC die and the transceiver family but not the package, pinout, or boot media layout. It has not been part of the two-board bench so far.

---

## 4. Boot and firmware

### 4.1 Zynq-7000 boot chain (general)

```
BootROM (mask ROM) --> FSBL --> [bitstream into PL] --> U-Boot --> kernel + DTB + rootfs
```

- **BootROM** reads the boot-mode pins and loads the FSBL from QSPI or SD.
- **FSBL** (First Stage Boot Loader) initialises DDR and clocks from the PS configuration exported by Vivado, optionally programs the PL, then starts U-Boot.
- **U-Boot** loads the kernel, device tree blob and root filesystem and jumps to Linux.
- Zynq-7000 has no ARM Trusted Firmware stage (that exists only on ZynqMP/Versal).

### 4.2 Vendor boot chain as deployed [V]

| Stage | Location | Content |
|---|---|---|
| FSBL + U-Boot | QSPI `mtd0` `qspi-fsbl-uboot` (0x000000, 1 MiB) | factory, never modified |
| U-Boot environment | QSPI `mtd1` `qspi-uboot-env` (0x100000, 128 KiB) | factory |
| NVM filesystem | QSPI `mtd2` `qspi-nvmfs` (0x120000, 896 KiB) | factory |
| Linux FIT | QSPI `mtd3` `qspi-linux` (0x200000, 14 MiB) | factory |
| SD FAT partition | `BOOT.bin`, `uImage`, `devicetree.dtb`, `uramdisk.image.gz`, `uEnv.txt` | vendor SD boot set |

U-Boot `sdboot` copies kernel, DTB and ramdisk from SD to RAM and runs `bootm`. `uEnv.txt` on the SD card can override the environment (`uenvcmd` hook); this is the mechanism used to switch between vendor boot and experimental FIT images **without touching QSPI**.

Running software: Linux 5.15.0, firmware v0.38, buildroot-based ramdisk root filesystem (changes to the rootfs do not persist), `iiod` started at boot.

**Deployment rule:** QSPI stays factory on every board. All experiments go on SD. A byte-identical backup of both SD cards and all four QSPI partitions is kept in `projects/ofdm-link/results/plutosky-factory-backup/` with `SHA256SUMS`.

### 4.3 openwifi boot attempt and root cause [V]

1. The openwifi Buildroot image for target `plutosky_r2` boots Linux on these boards, but the AD9361 does not respond (`PRODUCT_ID 0xFF`) and any read of a PL register in the RF clock domain hangs the AXI bus (hard hang, power cycle required).
2. Root cause: the `plutosky_r2` bitstream is built for `xc7z020clg484-2`. Its SPI pins (`V10/U12/U10/U9`) are different I/O sites — one of them a power ball — on the CLG400 board.
3. Control experiment (`reports/hardware-openwifi/hybrid-fit-control-experiment.md`): a FIT image combining the **openwifi kernel and userspace** with the **vendor CLG400 bitstream** boots and logs `ad9361_probe : AD936x Rev 0 successfully initialized`. This isolates the fault to the FPGA bitstream/pinout; kernel, device tree and userspace are fine.
4. Consequence: openwifi on these boards needs a full `openwifi-hw` retarget to CLG400 (new constraints for every bank, timing closure). The correct pinout was extracted to `projects/ofdm-link/refs/plutosky-hw/plutosky-7020-clg400-pinout.xdc`.

Also: the QSPI DFU path is impossible regardless — the openwifi FIT is 20.2 MiB and `mtd3` is 14 MiB.

---

## 5. Device tree specification

The device tree is the contract between the hardware (PS configuration + PL address map) and the Linux drivers. Source of truth for this section: the factory DTB decompiled to `projects/ofdm-link/legacy/plutosky-factory-boot/plutosky-factory.dts` [V].

### 5.1 Structure

```
/                         model = "Analog Devices PlutoSDR Rev.C (Z7020/AD9363)"
├── cpus                  2 × arm,cortex-a9
├── clocks/clock@0        40 MHz AD9361 reference ("ad9364_ext_refclk")
├── axi  (label amba)     PS hard peripherals, 0xE000_0000 / 0xF800_0000
│   ├── spi@e0006000      SPI0 ── ad9361-phy@0      (control plane)
│   ├── spi@e000d000      QSPI ── flash partitions
│   ├── ethernet@e000b000 GEM0, RGMII
│   ├── mmc@e0100000      SD
│   ├── serial@e0001000   UART1 = console
│   ├── gpio@e000a000     MIO/EMIO GPIO (AD9361 reset/enable lines)
│   ├── devcfg@f8007000   PL configuration port (FPGA manager)
│   └── dmac@f8003000     PS PL330 DMA (not used for IQ)
└── fpga-axi@0            PL soft peripherals (exist only while the bitstream is loaded)
    ├── i2c@41600000                    AXI IIC
    ├── dma@7c400000        rx_dma      ADI AXI DMAC, RX
    ├── dma@7c420000        tx_dma      ADI AXI DMAC, TX
    ├── cf-ad9361-lpc@79020000          RX data-plane core
    ├── cf-ad9361-dds-core-lpc@79024000 TX data-plane core
    └── mwipcore@43c00000               MathWorks IP placeholder
```

### 5.2 PL address map and interrupts [V]

| Node | Compatible | Base | Size | DT interrupt (GIC ID − 32) | Function |
|---|---|---|---|---|---|
| `axi_i2c0` | `xlnx,axi-iic-1.02.a` | `0x41600000` | 64 KiB | 59 | I2C in fabric |
| `mwipcore` | `mathworks,mwipcore-axi4lite-v1.00` | `0x43C00000` | 64 KiB | – | user IP slot |
| `cf_ad9364_adc_core_0` | `adi,axi-ad9361-6.00.a` | `0x79020000` | 24 KiB | – | RX interface core |
| `cf_ad9364_dac_core_0` | `adi,axi-ad9361-dds-6.00.a` | `0x79024000` | 4 KiB | – | TX interface core |
| `rx_dma` | `adi,axi-dmac-1.00.a` | `0x7C400000` | 4 KiB | 57 | RX samples → DDR |
| `tx_dma` | `adi,axi-dmac-1.00.a` | `0x7C420000` | 4 KiB | 56 | DDR → TX samples |

DMAC channel description: RX has a 32-bit FIFO source (`source-bus-type = 2`) and a 64-bit AXI memory-mapped destination (`destination-bus-type = 0`); TX is the mirror image.

**Rule:** these nodes describe hardware that exists only if the matching bitstream is loaded. A device tree that lists a PL peripheral which the bitstream does not contain causes probe failures or bus hangs. Device tree and bitstream must always be built from the same hardware export (XSA).

### 5.3 AD9361 control node [V]

`/axi/spi@e0006000/ad9361-phy@0`, `compatible = "adi,ad9361"`:

| Property | Value | Meaning |
|---|---|---|
| `spi-max-frequency` | 10 MHz, `spi-cpha` | control SPI |
| `clocks` | `clock@0` (40 MHz) | reference clock |
| `adi,lvds-mode-enable`, `adi,lvds-bias-mV = 150` | – | LVDS digital data interface to the FPGA |
| `adi,rx-data-delay = 4`, `adi,tx-fb-clock-delay = 7`, `adi,tx-data-delay = 9` | – | board-specific interface timing; do not copy from another board |
| `adi,pp-tx-swap-enable`, `adi,pp-rx-swap-enable` | – | I/Q port swap matching the PCB routing |
| `adi,frequency-division-duplex-mode-enable` | – | FDD: TX and RX chains run simultaneously |
| `adi,rx-synthesizer-frequency-hz`, `adi,tx-...` | 2.4 GHz | default LO |
| `adi,rf-rx-bandwidth-hz`, `adi,rf-tx-...` | 18 MHz | default analog bandwidth |
| `adi,tx-attenuation-mdB` | 10000 | default TX attenuation 10 dB |
| `adi,rx-path-clock-frequencies` | 983.04 M, 245.76 M, 122.88 M, 61.44 M, 30.72 M, 30.72 M | BBPLL → ADC → R2 → R1 → RF → RX sample clock (default 30.72 MSPS) |
| `adi,gc-rx1-mode = 2` | slow-attack AGC | default gain mode |

The data-plane nodes reference this node through `spibus-connected`, which is how the kernel links the control device to the sample cores.

### 5.4 Resulting Linux devices [V]

| IIO device | Name | Role |
|---|---|---|
| `iio:device0` | `ad9361-phy` | Control: LO, gain, sample rate, bandwidth, filters |
| `iio:device1` | `xadc` | Zynq temperature/voltage monitor |
| `iio:device2` | `cf-ad9361-dds-core-lpc` | TX buffer device (write samples) |
| `iio:device3` | `cf-ad9361-lpc` | RX buffer device (read samples) |

Supported ranges read from the board: RX gain −3…71 dB, analog bandwidth 200 kHz…56 MHz, sample rate 520.833 kSPS…30.72 MSPS (the lower bound requires the FIR decimation filter enabled).

### 5.5 Device-tree rules for future custom logic [P]

1. Give every new PL IP a node under `fpga-axi@0` with the base address and size assigned in the Vivado Address Editor.
2. PL interrupts enter the GIC through `IRQ_F2P`. On Zynq-7000, `IRQ_F2P[0..7]` are GIC IDs 61–68 and `IRQ_F2P[8..15]` are GIC IDs 84–91. The device-tree `interrupts` cell uses the shared-peripheral number, which is the GIC ID minus 32 (so 29–36 and 52–59). The factory tree follows this: the DMACs use 57 and 56 (`IRQ_F2P[13]`, `IRQ_F2P[12]`) and the AXI IIC uses 59 (`IRQ_F2P[15]`). Always confirm against the exported hardware description.
3. For register-only IP without a kernel driver, use `compatible = "generic-uio"` and access it from user space through `/dev/uioN`.
4. Never read a PL register whose clock comes from the AD9361 while that clock is absent — the AXI transaction never completes and the system hangs.

---

## 6. PS–PL datapath

### 6.1 Concepts

- **PS** (Processing System): hard ARM subsystem running Linux.
- **PL** (Programmable Logic): FPGA fabric configured by the bitstream.
- **AXI**: the bus family joining them.

| Interface | Direction | Purpose in this design |
|---|---|---|
| `M_AXI_GP0` (AXI4-Lite via interconnect) | PS master → PL slaves | register access: `axi_ad9361`, DMAC control, user IP |
| `S_AXI_HP` | PL master → PS DDR | bulk sample transfer by the DMACs |
| `IRQ_F2P` | PL → PS GIC | DMAC transfer-complete interrupts |
| `FCLK_CLK0..3` | PS → PL | fabric clocks |

### 6.2 Control plane vs data plane [V]

```mermaid
flowchart TB
    subgraph CTRL["Control Plane (slow, configuration)"]
        direction LR
        C1["User space"]:::host --> C2["sysfs / libiio"]:::ps --> C3["ad9361 driver -> PS SPI0"]:::ps --> C4["AD9361 registers"]:::rf
    end

    subgraph RX["Data Plane — RX (fast, samples)"]
        direction LR
        R1["Antenna -> AD9361 RX"]:::rf --> R2["LVDS -> axi_ad9361 -> decimation -> FIFO"]:::fpga --> R3["axi_dmac -> S_AXI_HP"]:::fpga --> R4["DDR -> IIO buffer -> iiod"]:::ps --> R5["TCP -> Host"]:::host
    end

    subgraph TX["Data Plane — TX (fast, samples)"]
        direction LR
        T1["Host -> TCP"]:::host --> T2["iiod -> IIO buffer -> DDR"]:::ps --> T3["S_AXI_HP -> axi_dmac"]:::fpga --> T4["FIFO -> interpolation -> axi_ad9361 -> LVDS"]:::fpga --> T5["AD9361 TX -> Antenna"]:::rf
    end

    classDef host fill:#eef4ff,stroke:#4a76c9,color:#1a2b4c
    classDef ps fill:#eef9f0,stroke:#3d9950,color:#163b1e
    classDef fpga fill:#fff4e5,stroke:#d9822b,color:#4a2b09
    classDef rf fill:#fceef5,stroke:#c23b7a,color:#4a102b
```

The CPU never touches individual samples in the kernel: the DMAC writes whole buffers into DDR and raises one interrupt per buffer.

### 6.3 Sample format

| Property | Value |
|---|---|
| Converter resolution | 12 bit |
| Buffer format | signed 16-bit I, signed 16-bit Q, interleaved, little-endian |
| Bytes per complex sample (one channel) | 4 |
| Host-side type | `complex64` (`.cf32` files: float32 I, float32 Q, full scale ±1.0) |

### 6.4 Throughput budget

Network payload rate = sample rate × 4 bytes:

| Sample rate | Payload rate | Observed behaviour on the bench network path |
|---|---|---|
| 1.024 MSPS | 4.1 MB/s (32.8 Mbit/s) | reliable with a 262144-sample TX buffer |
| 2.048 MSPS | 8.2 MB/s (65.5 Mbit/s) | real-time QPSK works with tuned buffering; cyclic OFDM playback suffered underruns |
| 4.096 MSPS | 16.4 MB/s (131 Mbit/s) | video link degraded by underruns |

The bottleneck is the host↔board streaming path, not the RF link or the FPGA. A TX underrun (`U` printed by GNU Radio) leaves a gap in the transmitted waveform; it destroyed short Morse dots and the periodic structure of the OFDM preamble.

### 6.5 TX buffer sizing [V]

| Use | IIO TX buffer | Reason |
|---|---|---|
| Live video (latency-critical, credit-paced) | 32768 samples | larger buffers add latency and break the credit pacing |
| File/IQ playback (throughput-critical) | 262144 samples | absorbs network jitter; eliminated the dropped Morse elements |

---

## 7. RF front end

### 7.1 AD9361 signal chain

```mermaid
flowchart TB
    subgraph TX["AD9361 TX Chain"]
        direction LR
        T1["IQ samples"]:::fpga --> T2["FIR (prog.) -> HB interpolators"]:::fpga --> T3["DAC -> Analog LPF"]:::ps --> T4["Mixer (LO_TX) -> Atten -> PA -> ANT"]:::rf
    end

    subgraph RX["AD9361 RX Chain"]
        direction LR
        R1["ANT -> LNA -> Mixer (LO_RX)"]:::rf --> R2["TIA / LPF -> ADC"]:::ps --> R3["HB decimators -> FIR (prog.)"]:::fpga --> R4["IQ samples"]:::fpga
    end

    classDef ps fill:#eef9f0,stroke:#3d9950,color:#163b1e
    classDef fpga fill:#fff4e5,stroke:#d9822b,color:#4a2b09
    classDef rf fill:#fceef5,stroke:#c23b7a,color:#4a102b
```

The AD9361 is a direct-conversion (zero-IF) transceiver. Three consequences shape every waveform in this project:

1. **LO leakage / DC offset** sits at the centre of the baseband spectrum. Narrowband waveforms are therefore generated at a **+150 kHz baseband offset** instead of at DC; the OFDM waveform is centred at DC because its DC subcarrier is null by design.
2. **Carrier frequency offset (CFO)**: the two boards have independent 40 MHz references. Measured offset between the bench boards at 2.45 GHz is about **−500 to −630 Hz** (≈0.25 ppm). Every coherent receiver must estimate and remove it.
3. **I/Q imbalance and DC tracking** are handled by the chip's own calibration loops (`quadrature_tracking_en`, `rf_dc_offset_tracking_en`, `bb_dc_offset_tracking_en` all enabled).

### 7.2 Operating point used on the bench [V]

| Parameter | Value | Note |
|---|---|---|
| Centre frequency | 2.45 GHz | 2.4 GHz ISM band; shared with Wi-Fi/Bluetooth, expect interference |
| TX attenuation | 10 dB | bench default |
| RX gain mode | manual | AGC would distort amplitude-carrying waveforms and bursts |
| RX gain | 35 dB (constant-envelope and single-carrier), **15 dB (OFDM)** | OFDM has high peak-to-average power and clipped at 35 dB |
| Antennas | short bench separation | high SNR regime |

### 7.3 Link margin measured with FSK [V]

With 8 kbit/s 2-FSK, RX gain 35 dB, increasing TX attenuation:

| TX attenuation | CRC-OK frames |
|---|---|
| 10 dB | 100 % |
| 20 dB | 90.5 % |
| 30 dB | 66.7 % |
| 40 dB | 9.5 % |

RX gain between 25 and 45 dB made no difference: at this distance the link is not receiver-noise limited at the default power. These figures are single short runs in a shared band and should be read as indicative, not as a calibrated link budget.

### 7.4 Regulatory note

All transmissions were made in the 2.4 GHz ISM band at short range with on-board output power. Any change of band, power, or antenna must be checked against local regulations before transmitting.

---

## 8. OFDM physical layer

### 8.1 Reference model

`projects/ofdm-link/sim/octave/` contains an IEEE 802.11a/g OFDM transmitter and receiver (Octave, MATLAB-compatible, no toolboxes). It is the specification-by-example for any future FPGA implementation.

| Parameter | 802.11a/g native | Time-scaled bench waveform |
|---|---|---|
| Sample rate | 20 MSPS | 1.024 MSPS |
| FFT size | 64 | 64 |
| Subcarrier spacing | 312.5 kHz | 16 kHz |
| Cyclic prefix | 16 samples = 0.8 µs | 16 samples = 15.6 µs |
| Symbol duration | 80 samples = 4 µs | 80 samples = 78.1 µs |
| Used subcarriers | −26…+26 except 0 (52) | same |
| Data / pilot subcarriers | 48 / 4 (pilots at −21, −7, +7, +21) | same |
| Occupied bandwidth | ±8.125 MHz | ±416 kHz |
| Bit rate in "6 Mbps" mode | 6 Mbit/s | 307.2 kbit/s |

Time scaling means the identical sample sequence is clocked out more slowly. Every ratio in the waveform is preserved, so the unmodified receiver algorithm applies; only the absolute frequency scale used for CFO reporting changes.

### 8.2 Frame structure

```
| STF 160 samples | LTF 160 samples | SIGNAL 80 | DATA 80 × Nsym |
  10 × 16-sample    GI2(32) + 2×64    BPSK 1/2    rate-dependent
  short symbols     long symbols      24 bits
```

- **STF** — energy on every fourth subcarrier, giving a 16-sample period: packet detection and coarse CFO.
- **LTF** — two identical 64-sample symbols: fine timing, fine CFO, channel estimate.
- **SIGNAL** — RATE (4 bits), reserved, LENGTH (12 bits, LSB first), even parity, 6 tail bits; always BPSK rate 1/2, never scrambled.
- **DATA** — SERVICE (16 bits) + PSDU + 6 tail bits + padding to a whole symbol.

### 8.3 Transmit chain

```mermaid
flowchart TB
    subgraph BIT["Bit & FEC Processing"]
        direction LR
        B1["PSDU bytes (LSB first)"]:::host --> B2["+ SERVICE (16) + TAIL (6) + pad"]:::host --> B3["Scrambler (x^7 + x^4 + 1)"]:::ps --> B4["Conv. Encoder (K=7, 133o/171o, R=1/2)"]:::ps --> B5["Puncture (2/3 or 3/4)"]:::ps
    end

    subgraph SYM["OFDM Modulation & Framing"]
        direction LR
        S1["Block Interleaver (2 perms/sym)"]:::fpga --> S2["Gray Mapper (BPSK..64-QAM)"]:::fpga --> S3["Insert 4 Pilots (127-entry polarity)"]:::fpga --> S4["64-pt IFFT + 16-sample CP"]:::rf --> S5["Prepend STF + LTF + SIGNAL"]:::rf
    end

    BIT --> SYM

    classDef host fill:#eef4ff,stroke:#4a76c9,color:#1a2b4c
    classDef ps fill:#eef9f0,stroke:#3d9950,color:#163b1e
    classDef fpga fill:#fff4e5,stroke:#d9822b,color:#4a2b09
    classDef rf fill:#fceef5,stroke:#c23b7a,color:#4a102b
```

Rate table:

| Mbit/s | Modulation | Code rate | Coded bits/symbol | Data bits/symbol | SIGNAL RATE bits |
|---|---|---|---|---|---|
| 6 | BPSK | 1/2 | 48 | 24 | 1101 |
| 9 | BPSK | 3/4 | 48 | 36 | 1111 |
| 12 | QPSK | 1/2 | 96 | 48 | 0101 |
| 18 | QPSK | 3/4 | 96 | 72 | 0111 |
| 24 | 16-QAM | 1/2 | 192 | 96 | 1001 |
| 36 | 16-QAM | 3/4 | 192 | 144 | 1011 |
| 48 | 64-QAM | 2/3 | 288 | 192 | 0001 |
| 54 | 64-QAM | 3/4 | 288 | 216 | 0011 |

Constellation normalisation: BPSK 1, QPSK 1/√2, 16-QAM 1/√10, 64-QAM 1/√42.

### 8.4 Receive chain

| Stage | Method | Output |
|---|---|---|
| 1. Packet detection | Schmidl–Cox: autocorrelation at lag 16 normalised by energy, threshold 0.75 | plateau start/end |
| 2. Coarse CFO | angle of the lag-16 autocorrelation inside the plateau | ± (fs/32) unambiguous range |
| 3. Fine timing | cross-correlation with the known LTF symbol; require **twin peaks exactly 64 samples apart** | LTF start index |
| 4. Fine CFO | angle between the two LTF symbols | residual CFO |
| 5. Channel estimate | average of the two LTF FFTs divided by the known sequence | H[k] for 52 subcarriers |
| 6. Per symbol | strip CP, FFT, divide by H[k], rotate by the common pilot phase | 48 equalised points |
| 7. SIGNAL decode | BPSK demap → deinterleave → Viterbi | rate, length, parity check |
| 8. DATA decode | demap → deinterleave → depuncture → Viterbi → descramble | PSDU bytes |

### 8.5 Design rules learned the hard way

1. **Loopback tests cannot detect consistent-but-wrong implementations.** A convolutional encoder with reversed taps passed all 12 loopback gates because the decoder had the same error. Every block must be validated against independent external data.
2. **Detection must use LTF pair verification**, not an STF plateau alone; plateaus also occur on other periodic signals.
3. **The scrambler is self-synchronising**; the receiver must not assume the transmitter seed.
4. **MATLAB/Octave integer division rounds**; cast bytes to `double` before bit arithmetic.
5. **In continuous captures, choose the longest detection plateau, not the first threshold crossing.** Receiver start-up transients cross the threshold for a few samples (implemented in `waveform-lab/ofdm_rx_scaled.m`).
6. **OFDM needs amplitude headroom.** Scale the waveform peak to 0.2 of full scale and reduce RX gain; clipping destroys the constellation long before it is visible in the spectrum.

### 8.6 Validation status

| Evidence | Result |
|---|---|
| `sim/octave/test_loopback.m` | 12/12 gates (must stay green when PHY code changes) |
| openofdm golden captures (`sim/refdec/validate_frames.py`) | 7 captures: SERVICE, FCS and rate all correct |
| End-to-end image transfer simulation with CFO + multipath + AWGN | byte-identical |
| Normative sim→FPGA→RF scorecard | `docs/ofdm-link/simulation-before-fpga-evaluation.md` |
| Over-the-air, time-scaled, 6 Mbps mode, 94-byte PSDU | 94/94 bytes exact, SIGNAL parity OK, CFO −627.6 Hz [V] |

**Not yet demonstrated over the air:** rates above 6 Mbps mode, payloads longer than one short packet, native 20 MSPS operation, packet error rate statistics. One decoded packet proves the chain is correct; it does not characterise reliability.

### 8.7 OFDM over the RF front end — integration

```mermaid
flowchart LR
    A["Octave ofdm_tx (peak 0.20, 5x, 4 ms gap) -> .cf32"]:::host
    B["tx_iq_file.py (cyclic, 1.024 MSPS, 1.1 MHz BW, 10 dB atten)"]:::fpga
    C["rx_iq_capture.py (1.5 s, 15 dB manual gain) -> .cf32"]:::fpga
    D["Octave ofdm_rx_scaled (1.024 MSPS) -> PSDU bytes"]:::host

    A --> B -.->|"2.45 GHz RF"| C --> D

    classDef host fill:#eef4ff,stroke:#4a76c9,color:#1a2b4c
    classDef fpga fill:#fff4e5,stroke:#d9822b,color:#4a2b09
```

Command: `python3 projects/ofdm-link/rf-demos/waveform-lab/demo_ofdm_rf.py --sample-rate 1024000 --bandwidth 1100000 --rx-gain 15`

---

## 9. Other waveforms

All generated and decoded by `projects/ofdm-link/rf-demos/waveform-lab/` using the capture-and-decode mode. Common settings: 1.024 MSPS, 768 kHz analog bandwidth, +150 kHz baseband offset.

| Waveform | Parameters | Receiver | Result [V] |
|---|---|---|---|
| OOK / Morse | 40 ms dot | envelope threshold, run-length classification | text decoded exactly |
| AM audio | modulation index 0.8 | envelope detector | **partial**: correlation 0.398 |
| NBFM audio | 5 kHz deviation | phase-difference discriminator | correlation 0.9989 |
| 2-FSK telemetry | 8 kbit/s, 8 kHz deviation, preamble + 32-bit sync + length + CRC32 | discriminator, preamble correlation | 31/31 frames CRC-OK |
| BPSK / QPSK / 8-PSK / 16-QAM | 64 ksym/s, RRC roll-off 0.35, CW prefix, 96-symbol preamble, 4 pilots per 32 data symbols | CFO from CW, matched filter, preamble timing, pilot phase tracking | 0, 0, 1, 0 bit errors in 1024–4096 bits |

Caveats: the bit-error counts come from one frame each, so they bound the error rate only loosely. The AM result is unexplained beyond the general sensitivity of envelope detection and is recorded as a partial result, not a pass. The FSK decoder fails at 32 kbit/s because of its fixed filter and sample-per-bit design, not because of a demonstrated channel limit.

### 9.1 Real-time QPSK link (vendor design, adapted)

| Item | Value |
|---|---|
| Modulation | differential QPSK, RRC roll-off 0.35, 4 samples/symbol |
| Receiver | polyphase clock sync → linear equaliser → Costas loop → decision → differential decode |
| Frame | 8-byte preamble `AC DD A4 E2 F2 8C 20 FC` + 4-byte frame number × 3 + payload (36 bytes) × 3 |
| Reliability | threefold repetition inside the frame, cyclic retransmission of the whole file, CRC32 over the file |
| File header frame | total length (4 bytes) + file CRC32 (4 bytes) + `0x55` padding |
| Video | JPEG per frame, 640×360, 8 fps, ≤10 kB/frame, 1.024 Mbit/s, credit-based pacing (4096-byte credit) |

---

## 10. Application layer

| Application | Transport | State |
|---|---|---|
| File transfer | real-time QPSK link | [V] 78,056-byte MP4, SHA-256 identical |
| Live video | real-time QPSK link | [V] moving test pattern; camera mode implemented but untested (host has no camera) |
| `IMG1` image transfer (`legacy/app/imgtx`, `imgrx`; Python and C99) | TCP/IP | [D] host-verified incl. corruption and path-traversal tests; needs an IP link (openwifi) |
| `VID1` video transport (`legacy/app/vidtx`, `vidrx`; C99) | UDP/IP | [D] host-verified; needs an IP link |

The `IMG1`/`VID1` programs assume a network interface. The deployed software-PHY link does not provide one, so they are parked until an IP-capable link exists.

---

## 11. Operation

### 11.1 Power-up and network

1. Connect USB-C (power + console). Identify consoles by **USB path**, never by `ttyUSB` number: both boards report the same serial string, and numbers change between power cycles. Use `/dev/serial/by-path/`.
2. Only one process may read a serial device; a second reader silently steals bytes.
3. Log in as `root` / `analog` and assign the address:
   `ip addr add 192.168.5.200/24 dev eth0` (board 1), `.201` (board 2).
4. Verify from the host: `iio_attr -u ip:192.168.5.200 -C`.

### 11.2 Running the demonstrations

```bash
cd projects/ofdm-link/rf-demos

# Real-time QPSK file transfer: start RX first, then TX
python3 qpsk-file-transfer/RX/file_rx.py
python3 qpsk-file-transfer/TX/file_tx.py

# QPSK live video with metrics
python3 qpsk-live-video/benchmark_video.py

# Waveform lab
python3 waveform-lab/demo_analog_fsk.py               # OOK, AM, NBFM, FSK
python3 waveform-lab/benchmark_psk_qam.py             # BPSK..16-QAM
python3 waveform-lab/sweep_fsk.py
python3 waveform-lab/demo_ofdm_rf.py --sample-rate 1024000 --bandwidth 1100000 --rx-gain 15
```

Results are written under `projects/ofdm-link/results/`. IQ captures (`.cf32`, tens of MB each) are local evidence and must not be committed.

### 11.3 Safety rules

| Rule | Reason |
|---|---|
| Never write QSPI | factory boot chain is the recovery path |
| Verify SD files by hash before rebooting into them | FAT is often dirty after hard power cycles; writes can be lost silently |
| Never read openofdm/PL registers without the AD9361 clock | AXI hang, needs a power cycle |
| Never run the stock openwifi `wgd.sh` FPGA reload on these boards | PL access during reload hangs the system |
| Stop TX flowgraphs when a test ends | do not leave a carrier on air |
| Do not match processes with `pkill -f <pattern>` from a shell whose own command line contains the pattern | it kills the calling shell |

### 11.4 Recovery

Restore the SD boot set from `results/plutosky-factory-backup/` (hash-verified), keep `uEnv.txt` equal to the factory file, power-cycle. QSPI partitions are backed up as `mtdblock0..3.gz` but have never needed restoring.

---

## 12. Reference: FPGA PHY datapath (openwifi)

Not running on these boards (section 4.3). Kept as the reference architecture for a hardware PHY.

```mermaid
flowchart TB
    subgraph TX["TX Path (PS -> FPGA -> RF)"]
        direction LR
        T1["App -> TCP -> IP -> mac80211"]:::ps
        T2["openwifi driver -> DMA ring (DDR)"]:::ps
        T3["FPGA: xpu (CSMA/CA, timing)"]:::fpga
        T4["FPGA: ofdm_tx (scramble..IFFT+CP, 20 MSPS)"]:::fpga
        T5["AD9361 TX"]:::rf
        T1 --> T2 --> T3 --> T4 --> T5
    end

    subgraph RX["RX Path (RF -> FPGA -> PS)"]
        direction LR
        R1["AD9361 RX"]:::rf
        R2["FPGA: ofdm_rx (detect, CFO, ch. est., FFT, equalise, Viterbi, FCS)"]:::fpga
        R3["DMA ring -> driver IRQ"]:::ps
        R4["mac80211 -> IP -> TCP -> App"]:::ps
        R1 --> R2 --> R3 --> R4
    end

    TX -.->|"802.11 OFDM RF"| RX

    classDef ps fill:#eef9f0,stroke:#3d9950,color:#163b1e
    classDef fpga fill:#fff4e5,stroke:#d9822b,color:#4a2b09
    classDef rf fill:#fceef5,stroke:#c23b7a,color:#4a102b
```

- The FPGA `xpu` block owns microsecond timing: channel sensing, back-off, and the ACK sent 16 µs after reception.
- Two reliability layers stack: layer-2 retransmission (microseconds, invisible to Linux) and TCP retransmission (milliseconds).
- A 1 MB file becomes about 720 TCP segments of ≤1460 bytes, each in its own Wi-Fi frame.

Full walk-through: `projects/ofdm-link/reports/hardware-openwifi/openwifi-datapath.md`.

---

## 13. Build system and roadmap [P]

Nothing in this section is implemented. It records the agreed direction and the constraints already known.

### 13.1 From HDL to a booting board

```mermaid
flowchart TB
    subgraph VIV["Vivado (Hardware / PL)"]
        direction LR
        V1["Block Design (PS7 + IP) + Constraints (.xdc)"]:::fpga --> V2["Synthesis -> Place & Route -> Bitstream (.bit)"]:::fpga --> V3["Export Hardware -> system_top.xsa"]:::fpga
    end

    subgraph PLX["PetaLinux (Linux / PS)"]
        direction LR
        P1["petalinux-config --get-hw-description (XSA)"]:::ps --> P2["Auto-generated Device Tree"]:::ps --> P3["petalinux-build (FSBL, U-Boot, kernel, rootfs)"]:::ps --> P4["petalinux-package --boot (BOOT.BIN)"]:::host
    end

    VIV -->|"system_top.xsa"| PLX

    classDef host fill:#eef4ff,stroke:#4a76c9,color:#1a2b4c
    classDef ps fill:#eef9f0,stroke:#3d9950,color:#163b1e
    classDef fpga fill:#fff4e5,stroke:#d9822b,color:#4a2b09
```

- **Bitstream**: configuration of the fabric for one exact device, package and pinout.
- **XSA**: archive holding the bitstream plus the PS configuration and PL address map; the single hand-over artefact from FPGA to software.
- **Constraints (`.xdc`)**: map design ports to physical balls and I/O standards. This is the board-specific part.

### 13.2 Tool versions

| Tool | Where | Version | Note |
|---|---|---|---|
| Vivado | host `/opt/Xilinx` | 2026.1 | suitable for new designs using only Xilinx IP |
| openwifi-hw projects | `repos/open-sdr/openwifi-hw` | built for 2022.2 | CLG484 targets |
| Vendor PlutoSky reference designs | `repos/opensourcesdrlab/PlutoSky-R2/vivado` | 2021.1 | for the R2 (CLG484) board; pinout must be replaced by the CLG400 constraints for these boards |
| PetaLinux | docker container `zed-petalinux` | 2022.2 installer present, **not yet installed** | driven by `scripts/penta-linux.sh` |

Vivado projects and ADI HDL libraries are version-locked. Rebuilding an AD9361 design requires the matching Vivado release; a new design without ADI IP does not.

### 13.3 Recommended build system

**PetaLinux for development**, because it regenerates the device tree from the XSA whenever the PL changes, which removes the most common failure for newcomers (device tree out of step with the bitstream). Buildroot is a reasonable later optimisation for a small, fast-booting image once the hardware description is frozen.

### 13.4 One SD image for PlutoSky and ZedBoard

A single bitstream cannot serve both boards (different packages and pinouts). The achievable design is **one image, per-board boot sets, shared root filesystem**:

```
SD card
├── p1 FAT32
│   ├── plutosky/  BOOT.BIN  kernel  devicetree.dtb   (CLG400 bitstream)
│   ├── zedboard/  BOOT.BIN  kernel  devicetree.dtb   (CLG484 bitstream)
│   └── selection mechanism (copy the matching set to the FAT root)
└── p2 ext4  common root filesystem (ARMv7, identical for both)
```

Open points: the two boards boot from different media by default (PlutoSky: QSPI FSBL/U-Boot then SD; ZedBoard: SD BOOT.BIN), so the selection mechanism differs per board and must be designed; automatic board detection is not assumed.

### 13.5 Proposed phases

| Phase | Deliverable | Acceptance gate |
|---|---|---|
| F0 | Minimal PS + AXI GPIO/register design, built by script, booted | register read/write from Linux user space |
| F1 | AXI DMA loopback with a processing stage (e.g. FIR) | data integrity + measured PS↔PL throughput |
| F2 | A DSP block from this project in fabric (e.g. matched filter or FM modulator) | output equal to the software model on recorded IQ |
| F3 | Common SD image | same image boots both boards |
| F4 | Own AD9361 datapath or openwifi CLG400 retarget | AD9361 probes under a self-built bitstream |

---

## 14. Verification summary

| Command | Expectation |
|---|---|
| `./projects/ofdm-link/ofdm-link sim` (or `cd projects/ofdm-link/sim/octave && flatpak run org.octave.Octave --no-gui --quiet test_loopback.m`) | `== 12/12 gates passed ==` |
| `./projects/ofdm-link/ofdm-link refdec` (`python3 projects/ofdm-link/sim/refdec/validate_frames.py`) | all 7 golden captures: service, FCS, rate OK |
| `iio_attr -u ip:192.168.5.20x -C` | context with `fw_version: v0.38` |
| waveform-lab runners (section 11.2) | summaries in `results/waveform-lab-2026-11-27/` |

## 15. Repository map

| Path | Content |
|---|---|
| `projects/ofdm-link/ofdm-link`, `Makefile` | unified CLI and `make` targets |
| `projects/ofdm-link/milestones.md` | milestone tracker |
| `projects/ofdm-link/reports/` | one evidence report per milestone |
| `projects/ofdm-link/sim/octave/` | 802.11a/g reference PHY + regression |
| `projects/ofdm-link/sim/refdec/` | independent Python validation chain |
| `projects/ofdm-link/rf-demos/qpsk-file-transfer`, `qpsk-live-video` | real-time QPSK link |
| `projects/ofdm-link/rf-demos/ofdm-ota/` | two-board hybrid FPGA+Host 802.11a OFDM OTA link (`ofdm_phy` v3.2) |
| `projects/ofdm-link/rf-demos/waveform-lab/` | IQ playback/capture, waveform generators and decoders |
| `projects/ofdm-link/legacy/` | `app/` (`IMG1`/`VID1`), `openwifi-bench/`, `plutosky-factory-boot/` |
| `projects/ofdm-link/refs/plutosky-hw/` | schematics, CLG400 pinout, vendor firmware patch, vendor demos |
| `projects/ofdm-link/results/` | measurement evidence, factory backup |
| `scripts/`, `docker/petalinux/` | image build scripts and PetaLinux container |

## 16. Glossary

| Term | Meaning |
|---|---|
| AXI | ARM bus standard connecting PS and PL |
| BOOT.BIN | boot container: FSBL, optional bitstream, U-Boot |
| CFO | carrier frequency offset between transmitter and receiver oscillators |
| CP | cyclic prefix, the guard interval copied from the end of an OFDM symbol |
| DMAC | ADI AXI DMA controller moving sample buffers between PL and DDR |
| DTB / DTS | device tree blob / source |
| EVM | error vector magnitude, distance between received and ideal constellation points |
| FSBL | First Stage Boot Loader |
| IIO | Linux Industrial I/O subsystem; `iiod` exports it over the network |
| LTF / STF | long / short training field of the 802.11 preamble |
| PAPR | peak-to-average power ratio |
| PL / PS | programmable logic / processing system of a Zynq device |
| PSDU | PHY service data unit, the payload bytes handed to the PHY |
| RRC | root-raised-cosine pulse-shaping filter |
| XSA | Xilinx hardware export archive |

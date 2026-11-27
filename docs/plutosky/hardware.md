# PlutoSky R2 hardware

Source material: `repos/opensourcesdrlab/PlutoSky-R2/hardware/PlutoSky-R2_Schematic.pdf`
(the full schematic, Apache-2.0), the vendor Quick Start Guide, and the openwifi
`plutosky_r2` board files in `repos/open-sdr/openwifi/kernel_boot/boards/plutosky_r2/`.

## Core

| Block | Detail |
|---|---|
| SoC | Xilinx Zynq **XC7Z020-2CLG484I**, speed grade -2; dual Cortex-A9 + Artix-7-class PL. The CLG**484** package exposes far more I/O than the original PLUTO's CLG400 — this is what makes the added Ethernet/GPIO possible |
| RFIC | AD9361 **or** AD9363 depending on order bundle — see `README.md` §variant check. TX1/RX1/TX2/RX2 on SMA, 2R2T full duplex |
| RAM | 1 GB DDR3 |
| Flash | 16 MB QSPI (`qspi-x4-single`), holds the factory boot chain + PlutoSDR firmware |
| microSD | TF slot — primary boot alternative; ships with Tezuka firmware |

## Connectors and controls

| Connector / control | Function |
|---|---|
| **USB2.0** (USB-C) | OTG port: RNDIS network adapter + ACM serial + mass-storage gadget; also main power input |
| **DEBUG** (USB-C, middle) | FT2232H: **UART serial console (115200 8N1) + JTAG** in one cable. On Linux hosts appears as `/dev/ttyUSB*` (serial) and a JTAG channel for Vivado/xsdb/`program_flash` |
| **ETH** | Gigabit Ethernet wired to the **FPGA (PL)**, not the PS MAC — the running firmware decides how/if it is used. Stock v0.38 port: static `192.168.1.10` (change with `fw_setenv ipaddr_eth …`) |
| **10M_IN** | 10 MHz station-reference input; onboard hardware PLL locks the 40 MHz radio clock to it. LOCK LED indicates lock |
| **BOOT** | 2-position boot-mode switch — see below |
| **RST** | reset button |
| **GPIO header** | 19 expansion I/O, **1.8 V** levels — not 3.3 V tolerant |
| TX1/RX1/TX2/RX2 | SMA RF ports |
| DONE / LED / PWR | FPGA-configured / status / power LEDs |

## Boot-mode switch (change only while powered off!)

| Mode | Switch 1 | Switch 2 | Result |
|---|---|---|---|
| QSPI (factory) | up (1) | down (0) | Boots the QSPI flash: modified PlutoSDR firmware v0.38 |
| SD | up (1) | up (1) | Boots the microSD card (Tezuka firmware as shipped) |
| JTAG | down (0) | down (0) | Boots nothing — for Vivado/xsdb flash programming and recovery |

## Clocking

- 40 MHz onboard oscillator drives the AD936x reference.
- Optional **external 40 MHz** input: selectable either by a 2.54 mm jumper
  (power off before changing!) or, under Tezuka firmware, by GPIO control.
- Optional **10 MHz reference** on 10M_IN locks the onboard 40 MHz through the
  hardware PLL — the feature to use for frequency-accurate multi-device or
  GPSDO-disciplined setups.

## RF front end — important for openwifi

- The RX/TX path uses a **TC1-1-13MX+ balun** and (on the no-PA variant) no
  transmit amplifier. The balun passband rolls off above ~3 GHz.
- openwifi's board notes: **only 2.4 GHz tested; 5 GHz not expected to work**
  on this hardware. Plan demos/labs accordingly (the ZedBoard+FMCOMMS3 remains
  the full-range 70 MHz–6 GHz platform).
- A PA variant (PGA-102+ class on both TX outputs) exists as a separate order
  option; schematic variants are in the vendor repo `hardware/`.

## Power

- Powered over the USB-C ports. The DEBUG port can power the board for
  serial/JTAG work; normal operation usually powers through USB2.0.
- No external DC jack — power budget is USB-class; the optional PA variant
  draws noticeably more.

## Compared to the ZedBoard setup — practical implications

| | PlutoSky R2 | ZedBoard + FMCOMMS3 |
|---|---|---|
| Power bench setup | one or two USB-C cables | 12 V brick + USB-UART |
| Console | DEBUG USB-C (`/dev/ttyUSB*`) | USB-UART (`/dev/ttyACM0` or ttyUSB) |
| JTAG | same DEBUG cable | separate JTAG-HS2/platform cable |
| Mass storage boot | QSPI **or** SD — switchable | SD only |
| Firmware recovery | DFU mode over USB + JTAG flash — hard to brick permanently | rewrite SD card — trivial |
| RF range usable | 2.4 GHz band focus | 70 MHz–6 GHz |

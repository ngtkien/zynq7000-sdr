# Connecting to the PlutoSky R2

## Ports recap

```
[TX1][RX1][TX2][RX2]  SMA RF
[10M_IN]              10 MHz reference input
[ETH]                 Gigabit Ethernet (PL-side)
[DEBUG]   USB-C ────► serial console 115200 + JTAG   (FT2232H)
[USB2.0]  USB-C ────► RNDIS network + ACM serial + USB drive + power
[TF]                  microSD
[BOOT]                boot-mode switch      [RST] reset
```

## Serial console (the bring-up lifeline)

- Cable: USB-C into **DEBUG**. On the host it enumerates as `/dev/ttyUSB*`
  (on our machine: `/dev/ttyUSB5`; the FT2232H actually exposes two channels —
  the first is usually the UART, the second JTAG).
- Settings: **115200 8N1**, no flow control.
- Linux clients: `tio /dev/ttyUSB5` or `picocom -b 115200 /dev/ttyUSB5`.
- Login `root` / `analog` (stock/Tezuka), `root` / `openwifi` (openwifi).

## USB gadget networking (the default data path)

When booted into stock or Tezuka firmware, plugging **USB2.0** into the PC gives:

| Gadget function | What appears |
|---|---|
| RNDIS/CDC network | new host interface; **board is `192.168.2.1`** |
| USB serial (ACM) | extra console on some firmwares |
| Mass storage | small USB drive with `config.txt` — the PlutoSDR-style config file (network settings, frequency-hack vars, etc.) |

- Linux hosts: the RNDIS interface usually comes up automatically; assign
  `192.168.2.2/24` if DHCP doesn't (nothing on the board serves DHCP on some
  firmware builds — when in doubt go static).
- Windows: install the ADI PlutoSDR USB drivers first.
- Verify the IIO link:

```bash
iio_info -u ip:192.168.2.1
# then point IIO Oscilloscope / GNU Radio / pyadi-iio at  ip:192.168.2.1
```

- **Multiple boards on one PC**: all stock boards report the *same USB serial
  number* — differentiate by IP instead: edit `config.txt` on the USB drive of
  each board.

## Ethernet

- Stock v0.38 port: static **`192.168.1.10`** on the ETH port. Change it on the
  serial console: `fw_setenv ipaddr_eth 192.168.x.y` then reboot.
- Tezuka: configured through its `config.txt` / web dashboard.
- The PHY sits behind the **FPGA** fabric — it only exists when the running
  bitstream implements it. Bare-metal or custom FPGA designs must instantiate
  it explicitly (the vendor `vivado/` peripheral tests show how).

## Host tools worth having

| Tool | Why |
|---|---|
| `libiio` / `iio_info` / `iio_readdev` | the fundamental PlutoSDR-ecosystem link |
| IIO Oscilloscope | GUI spectrum/time-domain — fastest "is RF alive" check |
| GNU Radio + gr-iio | the vendor repo ships 4 ready examples: software loopback, single-board RF loopback, two-PC file transfer, two-PC live camera — see `repos/opensourcesdrlab/PlutoSky-R2/gnuradio/` |
| `dfu-util` | firmware flashing/recovery |
| `pyadi-iio` | Python scripting (`adi.ad9361(uri="ip:192.168.2.1")`) — same API as documented for the ZedBoard in `../fpga-programming-and-ad9361-control.md` |

## Frequency-range unlock (the classic Pluto "hack")

If the board carries an AD9361 but firmware treats it as AD9363 (325–3800 MHz
limit), the PlutoSDR-compatible environment variables apply on stock/Tezuka:

```
fw_setenv compatible ad9361      # or ad9364 for single-channel wide range
reboot
```

Then verify: `iio_info -u ip:192.168.2.1 | grep -i ad936`. Details and caveats
are in the vendor user manual (offline copy in `docs/wiki/opensourcesdrlab/`).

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
- **Our unit on the lab LAN: `192.168.5.200`** — verified working for IIO and
  pyadi-iio capture. This is the convenient bench path: no USB-cable network
  setup needed at all.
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

## SDR++ (SDRplusplus) — verified 2026-11-27

The board needs **zero configuration** for SDR++ — iiod already runs. The
problems are all host/network-side; findings from a deep investigation:

**Why Ethernet + SDR++ does NOT work out of the box here:**

1. SDR++'s plutosdr module enumerates devices *only* through libiio's
   avahi/DNS-SD scan — there is no manual-IP entry (verified in the module
   source; the config file cannot override this — devices re-enumerate on
   every refresh).
2. mDNS multicast is filtered on the lab Wi-Fi network (proven with raw
   multicast tests — nothing is discoverable at all, `pluto.local` doesn't
   resolve).
3. Even a host-local avahi-published `_iio._tcp` service is never picked up
   by libiio's scan on this machine (reproduced with the exact
   `iio_create_scan_context` call SDR++ makes — count=0). A TCP relay +
   avahi publish bridge was built and tested: the relay itself carries IIO
   traffic perfectly, but discovery still never fires. Dead end.

**Path A — USB cable (recommended, immediate):** plug the **USB2.0** port
into the PC. The board exposes IIO over USB FunctionFS (`/dev/iio_ffs` is
present in the firmware), and SDR++ finds it through libiio's **usb backend
scan — no network, multicast or avahi involved**. This is the standard
PlutoSDR way and needs no configuration at all. Bonus: the RNDIS gadget also
gives you the `192.168.2.1` network link.

**Path B — Ethernet via SoapySDR (advanced):** `soapysdr` + `soapyplutosdr`
are installed on this host and — unlike the scan path — **connect over
Ethernet by explicit URI**. Verified working:

```bash
SoapySDRUtil --probe="driver=plutosdr,uri=ip:192.168.5.200"
# -> hardware=ADALM-PLUTO, hw_model=PlutoSDR Rev.C (Z7020-AD9361)
```

The catch: the installed `sdrpp-git` package was built **without** the
soapy source module — it is absent from `/usr/lib/sdrpp/plugins/`. Using
this path requires an SDR++ build that includes `soapysdr_source` (the
module exists in the SDR++ source tree; the AUR build detects SoapySDR at
compile time).

**Everything else already works over Ethernet** with explicit URIs —
no discovery needed: pyadi-iio (`adi.ad9361(uri='ip:192.168.5.200')`),
GNU Radio IIO blocks, `iio_info`/`iio_readdev`, and ssh (`root`/`analog`).

## Streaming I/Q software over Ethernet — verified working 2026-11-27

Everything below accepts the explicit `ip:192.168.5.200` URI, so none of it
needs mDNS discovery. All verified against the live board.

### gqrx (immediate SDR++ replacement — spectrum + demod + recording)

This host's gr-osmosdr build has no `plutosdr` driver, but it has `soapy` —
and SoapyPlutoSDR connects by explicit URI (proven live):

1. gqrx → Configure I/O devices (green chip icon)
2. In the **Device string** field, replace everything with:

   ```
   soapy=0,driver=plutosdr,uri=ip:192.168.5.200
   ```

3. Device: "Other", input rate e.g. `2000000` (Pluto minimum is ~521 kHz,
   max 61.44 MHz — but over Ethernet realistically ≤ 8-10 MSPS)
4. Start DSP. Verified: osmosdr connects, sets rate and center frequency.

### GNU Radio / GNU Radio Companion

`gr-iio` is installed. Use the **FMComms2/3/4 Source** block (Pluto speaks
the same interface) — put `ip:192.168.5.200` in the *IIO context URI* field.
The vendor repo `repos/opensourcesdrlab/PlutoSky-R2/` ships example
flowgraphs (including the video-transmission demo). Python API block:
`iio.fmcomms2_source_fc32(uri, ...)`.

### SoapySDR directly

`soapysdr` + `soapyplutosdr` installed; verified probe:

```bash
SoapySDRUtil --probe="driver=plutosdr,uri=ip:192.168.5.200"
```

Anything SoapySDR-capable (CubicSDR, Pothos, radiosonde tools, …) can use
`driver=plutosdr,uri=ip:192.168.5.200` as the device arguments.

### Python / pyadi-iio (scripting)

Already proven on this exact board from `projects/wifi6-zed-lab` —
`connect_ad9361('ip:192.168.5.200')` configures and streams live IQ;
`iq_live_viewer_pg.py` is a working spectrum/time viewer.

### Not installed but worth knowing

**IIO Oscilloscope** (`osc`) is ADI's own Pluto companion app — spectrum,
time domain, capture, register access, manual-IP connect. AUR:
`iio-oscilloscope`.

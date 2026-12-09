# Standalone PlutoSky Cortex-A9 OFDM TX & RX Mailbox Daemons

Zero-dependency C99 daemons (`pluto_ofdm_rx_daemon.c`, `pluto_ofdm_tx_daemon.c`, shared definitions in `ofdm_standalone_common.h`) for PlutoSky 7020 Cortex-A9 Linux that drive the `ofdm_phy` / `ofdm_trx_siso` AXI4-Lite packet mailbox at `0x43C0_0000`, eliminating host-PC `libiio`/USB streaming jitter:

- **`pluto_ofdm_rx_daemon`** (`VERSION >= 0x00040002`, works on both SISO `0x02` and MIMO `0x03` profiles): pops hardware-decoded IEEE 802.11a/g + 256-QAM (`6..54, 72 Mbps`) PSDUs (`4..2044` B), streams length-prefixed (`uint16_be + psdu`) packets to an outbound TCP client (`--tcp-listen <[ip:]port>`), forwards raw PSDUs over UDP (`--udp-dest`) or writes per-packet files (`--out-dir`), optionally reassembles `OFTA` files with SHA-256 verification (`--reassemble-dir`), and reports `0xA0..0xA8` MIMO telemetry when running on `ofdm_rx_mimo` (`0x03`).
- **`pluto_ofdm_tx_daemon`** (`VERSION >= 0x00050002` **and** `(VERSION & 0xFF) == 0x02`, i.e. `ofdm_trx_siso`): writes TX PSDUs (`4..2044` B including 4-byte IEEE CRC-32 FCS) into the `0x800..0xFFC` TX BRAM mailbox, drives `0x90..0x98` hardware TX control/status (`6..54, 72 Mbps`), and supports numbered bench frames (`--bench-frames`), live UDP-to-RF forwarding (`--udp-listen`), and `OFTA` wire-compatible file carousel transmission (`--send-file`). Rejects MIMO RX bitstreams (`0x00050103`) cleanly.

## Register interface (`0x43C0_0000`, 4 KiB window)

Matches [`projects/fpga-platform/docs/ofdm-phy-slot.md`](../../../fpga-platform/docs/ofdm-phy-slot.md) and [`ofdm_rx_decoder.v`](../../../fpga-platform/rtl/ofdm_phy/ofdm_rx_decoder.v):

| Offset | Register | Fields used |
|---|---|---|
| `0x00` | `MAGIC_ID` | Must equal `0x44464531` (`"DFE1"`) |
| `0x04` | `VERSION` | `>= 0x00040002` for RX (`0x88` SFO when `>= 0x00040202`); `>= 0x00050002` for HW TX |
| `0x74..0x80` | `OFDM_LSIG_CNT` / `FCS_OK` / `FCS_BAD` / `LAST_SIG` | RX telemetry counters and last signature |
| `0x84` | `OFDM_PKT_FIFO_STATUS` | Read: `fcs_ok[31]`, `he_flag[30]`, `rate_code[27:24]`, `pkt_overflow[23]`, `pkt_avail_cnt[22:20]`, `psdu_len[11:0]`; write `0x00000001` to pop head slot |
| `0x88` | `OFDM_SFO_STATUS` (`v4.2+`) | `total_slips[31:24]`, signed `last_net_slips[23:16]`, signed `last_omega_q26[15:0]` (`ppm_est = omega_q26 / 64 / (80 * 16384) * 1e6`) |
| `0x90` | `OFDM_TX_CTRL` (`v5.0+`) | `[0]` `tx_phy_en`, `[1]` `tx_start` (W1P), `[5:2]` `tx_rate_code`, `[14:8]` `tx_scram_seed` (`0x5D`), `[27:16]` `tx_gain_q10` (`1024 = 1.0x`) |
| `0x94` | `OFDM_TX_LEN` (`v5.0+`) | `[11:0]` `tx_psdu_len` (`4..2044` incl 4B FCS), `[27:16]` `tx_inter_gap` (`64..4095`, default `512`) |
| `0x98` | `OFDM_TX_STATUS` (`0x02` only) | `[0]` `tx_busy`, `[1]` `tx_fifo_afull`, `[31:16]` `tx_pkt_done_cnt` |
| `0xA0..0xA8` | `MIMO_CTRL` / `RX1_PWR` / `MIMO_SNR` (`0x03` only) | Ch1 DFE/MRC mode (`0xA0`), post-DFE RX1 power (`0xA4`), `{mrc_gain_q8[31:16], ch1_h_pwr[15:0]}` (`0xA8`) |
| `0x800..0xFFC` | `PKT_MAILBOX[0..511]` | Little-endian 32-bit PSDU words (`ceil(psdu_len / 4)` words; writes load TX BRAM on `0x02`, reads drain RX head slot) |

Rate codes (`rate_code[3:0]`): `0xB`=6, `0xF`=9, `0xA`=12, `0xE`=18, `0x9`=24, `0xD`=36, `0x8`=48, `0xC`=54, `0x5`=72 Mbps (`256-QAM`, R=3/4).

RX slots with `fcs_ok == 0` (or out-of-range length) are counted as dropped and popped without forwarding. By default, `pluto_ofdm_tx_daemon` restores `tx_phy_en = 0` cleanly on exit unless `--tx-phy-en` is specified.

## Host build and self-test

```bash
cd projects/ofdm-link/rf-demos/standalone-node

# Build both host binaries
make

# Run deterministic offline host tests (compiles into a temp dir)
make test
# or directly:
nice -n 15 python3 test_standalone_daemon.py

# Clean build artifacts before git staging
make clean
```

## ARM Cortex-A9 cross-compilation

```bash
# Dynamic link (matching target libc)
make CROSS_COMPILE=arm-linux-gnueabihf-

# Static link (recommended for vendor PlutoSDR v0.38 rootfs)
make CROSS_COMPILE=arm-linux-gnueabihf- CFLAGS="-O2 -static"

# Static musl cross-compile (zero-dependency ELF for PlutoSky 7020)
.cache/petalinux-home/owbuild/openwifi/output/common/host/bin/arm-buildroot-linux-musleabihf-gcc \
  -static -std=c99 -O2 -Wall -Wextra -Werror -o /tmp/pluto_ofdm_rx_daemon_arm pluto_ofdm_rx_daemon.c
.cache/petalinux-home/owbuild/openwifi/output/common/host/bin/arm-buildroot-linux-musleabihf-gcc \
  -static -std=c99 -O2 -Wall -Wextra -Werror -o /tmp/pluto_ofdm_tx_daemon_arm pluto_ofdm_tx_daemon.c
```

Note: Do not commit compiled binaries; run `make clean` before staging changes.

## Measured PlutoSky 7020 OTA verification (2026-12-05)

- **`ofdm_phy` v4.2 (`0x00040202`, RX daemon only, `10 MSPS`):** Verified live over RF (`192.168.5.201` TX -> `192.168.5.200` RX, `2.495 GHz`, `OFDM_CTRL = 0x00000901`, `loopback = 0`) with zero host RX `libiio` DMA streaming (`output/fpga-platform/hw-logs/standalone_daemon_ota_200.json`): `/tmp/pluto_ofdm_rx_daemon` received and popped **`10 / 10`** live OTA frames across `6, 12, 24, 36, 54 Mbps` (`4,800` B total, `10/10` byte-exact PSDUs).
- **`ofdm_trx_siso` v5.0 (`0x00050002`, standalone TX+RX daemons):**
  - **20 MSPS digital loopback on `.200` (`standalone_loopback_v50.json`):** With `axi_ad9361` `DAC_DDS_SEL = 2` (`0x79024418 = 2`, `0x79024458 = 2`), all **9** rates (`6, 9, 12, 18, 24, 36, 48, 54, 72 Mbps`) passed **`20 / 20` TX -> `20 / 20` RX, `0` FCS bad, `20 / 20` byte-exact** (`180 / 180` frames total).
  - **100% standalone `.201` TX -> `.200` RX RF OTA (`2.495 GHz`, zero host DMA, `standalone_ota_rates_v50.json`):** At `10 MSPS` (`tx_atten=10 dB`, `rx_gain=35 dB`): `6..54 Mbps` **`50 / 50`** (`0.000 PER`), `72 Mbps` (`256-QAM`) **`47 / 50`** (`0.060 PER`). At `20 MSPS` (`tx_atten=14 dB`, `rx_gain=30 dB`): `54 Mbps` **`50 / 50`** (`0.000 PER`), `72 Mbps` **`48 / 50`** (`0.040 PER`), with host `OfdmBurstRx` capture measuring `72 Mbps` OTA `mean_evm_pct = 6.052%` (`-24.36 dB`, `ota_72mbps_evm_v50.json`).
  - **Standalone `OFTA` `256 KiB` (`262,144 B`) binary transfers (`standalone_ota_file_v50.json`, exact `sha256_match = true`):** `20 MSPS 54 Mbps` (`repeats=2`) completed in **`0.445 s` (`4,716.3 kbps`)**; `20 MSPS 72 Mbps` (`repeats=4`) completed in **`0.682 s` (`3,075.5 kbps`)**; `20 MSPS 36 Mbps` (`repeats=4`) in `0.867 s` (`2,418.55 kbps`); `10 MSPS 54 Mbps` (`repeats=4`) in `0.867 s` (`2,419.63 kbps`).
  - **720p UDP video RX (`video_720p_udp_v50.json`):** At `20 MSPS 54 Mbps`, `.200` `pluto_ofdm_rx_daemon --udp-dest 192.168.5.198:9900` decoded and forwarded **`4,874`** OVID PSDUs (`5,646,012 B`, `udp_sent=4874`, `udp_errors=0`) over RF from `.201`; `tshark` confirmed packets arriving on host `enp1s0`, where host `/etc/nftables.conf` (`policy drop`, `admin-prohibited`) blocked unsolicited inbound UDP port `9900`.

## PlutoSky `/dev/mem` usage

1. Load an `ofdm_phy` v4.x (RX) or `ofdm_trx_siso` v5.x (TX+RX) bitstream on the PlutoSky board and ensure passive hardware decoding is enabled (`0x00000901` on `ofdm_phy` v4.2, or `0x00001901` on `ofdm_trx_siso` for 256-QAM 72 Mbps):
   ```sh
   devmem 0x43C00050 32 0x00001901
   ```
   When running `pluto_ofdm_tx_daemon` standalone **without** opening a host `libiio` TX DMA buffer, also switch `axi_ad9361` DAC ch0 I/Q `REG_CHAN_CNTRL_7` (`DAC_DDS_SEL`) from boot DDS (`0`) to external DMA/slot input (`2`) so `user_slot_0/tx_out_data_{i0,q0}` drives the DAC:
   ```sh
   devmem 0x79024418 32 2
   devmem 0x79024458 32 2
   ```
2. Copy the cross-compiled binaries to the boards (e.g., `/tmp/pluto_ofdm_rx_daemon`, `/tmp/pluto_ofdm_tx_daemon`) and run:
   ```sh
   # RX: reassemble incoming OFTA files with SHA-256 verification
   /tmp/pluto_ofdm_rx_daemon --reassemble-dir /tmp/ofdm_rx_files --poll-us 250

   # RX: accept outbound host TCP connection (avoids host inbound UDP firewall drops)
   /tmp/pluto_ofdm_rx_daemon --tcp-listen 9901 --poll-us 200

   # RX: forward valid PSDUs as raw UDP datagrams and dump JSON telemetry on SIGINT/SIGTERM
   /tmp/pluto_ofdm_rx_daemon --udp-dest 192.168.5.1:9000 --poll-us 250

   # TX: send a file using OFTA META+DATA carousel at 72 Mbps
   /tmp/pluto_ofdm_tx_daemon --send-file /tmp/sample.bin --rate 72 --repeats 4

   # TX: bridge UDP payloads (1..2040 B) directly to RF
   /tmp/pluto_ofdm_tx_daemon --udp-listen 9001 --rate 24
   ```
3. Offline `--mmio-file` simulation mode:
   ```sh
   ./pluto_ofdm_rx_daemon --mmio-file /tmp/mock_mmio.bin --udp-dest 127.0.0.1:9000 --max-polls 10
   ./pluto_ofdm_tx_daemon --mmio-file /tmp/mock_tx_mmio.bin --rate 72 --bench-frames 5
   ```

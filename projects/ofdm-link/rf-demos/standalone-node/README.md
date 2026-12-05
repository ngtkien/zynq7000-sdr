# Standalone PlutoSky Cortex-A9 OFDM RX Mailbox Daemon

Zero-dependency C99 daemon (`pluto_ofdm_rx_daemon.c`) for PlutoSky 7020 Cortex-A9 Linux that reads hardware-decoded IEEE 802.11a/g PSDUs (`4..2044` bytes) directly from the `ofdm_phy` v4.x (`VERSION >= 0x00040002`) AXI4-Lite packet mailbox at `0x43C0_0000`, eliminating host-PC `libiio`/USB streaming jitter.

## Register interface (`0x43C0_0000`, 4 KiB window)

Matches [`projects/fpga-platform/docs/ofdm-phy-slot.md`](../../../fpga-platform/docs/ofdm-phy-slot.md) and [`ofdm_rx_decoder.v`](../../../fpga-platform/rtl/ofdm_phy/ofdm_rx_decoder.v):

| Offset | Register | Fields used |
|---|---|---|
| `0x00` | `MAGIC_ID` | Must equal `0x44464531` (`"DFE1"`) |
| `0x04` | `VERSION` | Must be `>= 0x00040002` (`0x88` SFO decoded when `>= 0x00040202`) |
| `0x74..0x80` | `OFDM_LSIG_CNT` / `FCS_OK` / `FCS_BAD` / `LAST_SIG` | Telemetry counters and last signature |
| `0x84` | `OFDM_PKT_FIFO_STATUS` | Read: `fcs_ok[31]`, `he_flag[30]`, `rate_code[27:24]`, `pkt_overflow[23]`, `pkt_avail_cnt[22:20]`, `psdu_len[11:0]`; write `0x00000001` to pop head slot |
| `0x88` | `OFDM_SFO_STATUS` (`v4.2+`) | `total_slips[31:24]`, signed `last_net_slips[23:16]`, signed `last_omega_q26[15:0]` (`ppm_est = omega_q26 / 64 / (80 * 16384) * 1e6`) |
| `0x800..0xFFC` | `PKT_MAILBOX[0..511]` | Little-endian 32-bit PSDU words (`ceil(psdu_len / 4)` words) |

Slots with `fcs_ok == 0` (or out-of-range length) are counted as dropped and popped without forwarding.

## Host build and self-test

```bash
cd projects/ofdm-link/rf-demos/standalone-node

# Build host binary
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

# Static musl cross-compile (zero-dependency 60 KiB ELF verified on PlutoSky 7020)
.cache/petalinux-home/owbuild/openwifi/output/common/host/bin/arm-buildroot-linux-musleabihf-gcc \
  -static -std=c99 -O2 -Wall -Wextra -Werror -o /tmp/pluto_ofdm_rx_daemon_arm pluto_ofdm_rx_daemon.c
```

Note: Do not commit compiled binaries; run `make clean` before staging changes.

## Measured PlutoSky 7020 OTA verification (2026-12-05)

Verified live over RF (`192.168.5.201` TX -> `192.168.5.200` RX, `2.495 GHz`, `10 MSPS`, `ofdm_phy` v4.2 `0x00040202`, `OFDM_CTRL = 0x00000901`, `loopback = 0`) with **zero host RX `libiio` DMA streaming** (`output/fpga-platform/hw-logs/standalone_daemon_ota_200.json`):

- Running `/tmp/pluto_ofdm_rx_daemon --out-dir /tmp/ofdm_rx_pkts --poll-us 1000 --max-polls 3000` on `.200` Cortex-A9 received and popped **`10 / 10`** live OTA frames across `6, 12, 24, 36, 54 Mbps` (`400` and `600` B PSDUs, `4,800` B total, `0` dropped FCS, `0` overflow events, `last_rate_mbps = 54`, `0x88` SFO telemetry active).
- All `10 / 10` written `/tmp/ofdm_rx_pkts/pkt_*.bin` files on `.200` matched the transmitted IEEE 802.11a PSDUs byte-for-byte.

## PlutoSky `/dev/mem` usage

1. Load an `ofdm_phy` v4.x bitstream on the PlutoSky RX board and ensure passive hardware decoding is enabled (`0x00000101` on v4.0/v4.1, or `0x00000901` on v4.2 with SFO tracking enabled):
   ```sh
   devmem 0x43C00050 32 0x00000901
   ```
2. Copy the cross-compiled binary to the board (e.g., `/tmp/pluto_ofdm_rx_daemon`) and run:
   ```sh
   # Forward valid PSDUs as raw UDP datagrams and dump JSON telemetry on SIGINT/SIGTERM
   /tmp/pluto_ofdm_rx_daemon --udp-dest 192.168.5.1:9000 --poll-us 250

   # Or drain a single poll cycle and write PSDU files to /tmp/rx_pkts
   /tmp/pluto_ofdm_rx_daemon --out-dir /tmp/rx_pkts --once
   ```
3. Offline `--mmio-file` simulation mode:
   ```sh
   ./pluto_ofdm_rx_daemon --mmio-file /tmp/mock_mmio.bin --udp-dest 127.0.0.1:9000 --max-polls 10
   ```

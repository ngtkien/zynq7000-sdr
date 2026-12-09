# ofdm-link

Two-PlutoSky RF demos (QPSK file transfer, QPSK live JPEG video, multi-waveform lab) and host-side IEEE 802.11a/g OFDM reference PHY models.

## Hardware truth & active architecture

| Layer | Active path | Notes |
|---|---|---|
| **Boards** | 2× **PlutoSky 7020** (`XC7Z020 clg400`) | Vendor firmware **`v0.38`** on SD; keep QSPI factory |
| **RF defaults** | `2.45 GHz`, TX atten `10 dB`, RX gain `35 dB` | Bench IPs: TX `ip:192.168.5.201`, RX `ip:192.168.5.200` |
| **Live RF DSP** | **Host PCs** (GNU Radio 3.10+ over Ethernet/libiio) | Boards act as AD9361 I/Q front-ends |
| **802.11a/g PHY** | **Host simulation** (`sim/octave/` + `sim/refdec/`) | Reference specification for future PL work |
| **openwifi path** | **Blocked** (`legacy/`) | Upstream `plutosky_r2` targets `clg484`, not `clg400` |

See [`../../docs/ofdm-link/system-specification.md`](../../docs/ofdm-link/system-specification.md) for the full specification and [`reports/hardware-openwifi/clg400-vs-clg484-rootcause.md`](reports/hardware-openwifi/clg400-vs-clg484-rootcause.md) for the hardware mismatch root cause.

---

## Quickstart

```bash
cd projects/ofdm-link

# 1. Optional: customize board IPs or video defaults (gitignored)
cp bench.env.example bench.env

# 2. Check host tools, sample assets, and board reachability
./ofdm-link doctor             # add --offline when boards are disconnected

# 3. Run host OFDM regression (no hardware needed) or an RF demo
./ofdm-link sim                # expect "== 12/12 gates passed =="
./ofdm-link file-demo          # two-board QPSK file transfer on one PC
```

Every `./ofdm-link` command also has a `make` target (`make help`).

---

## Common commands

| Task | `./ofdm-link` CLI | `make` target |
|---|---|---|
| Check deps & probe boards | `./ofdm-link doctor` | `make doctor` |
| Check deps offline | `./ofdm-link doctor --offline` | `make doctor-offline` |
| Show active `bench.env` config | `./ofdm-link config` | `make config` |
| File transfer (QPSK, one PC, 2 boards) | `./ofdm-link qpsk-file-demo` (alias: `file-demo`) | `make qpsk-file-demo` (alias: `file-demo`) |
| File transfer (QPSK, split PC: RX / TX) | `./ofdm-link qpsk-file-rx` / `qpsk-file-tx` | `make qpsk-file-rx` / `qpsk-file-tx` |
| Live video (QPSK, split PC: Mac RX first) | `./ofdm-link qpsk-video-rx` / `qpsk-video-tx` | `make qpsk-video-rx` / `qpsk-video-tx` |
| Live video (QPSK, one PC, 2 boards) | `./ofdm-link qpsk-video-demo` (alias: `video-demo`) | `make qpsk-video-demo` (alias: `video-demo`) |
| Live video QPSK benchmark | `./ofdm-link qpsk-video-bench <name>` | `make qpsk-video-bench RUN=<name>` |
| **802.11a OFDM OTA suite** (`ofdm_phy`) | `./ofdm-link ofdm-demo` (`ofdm-bench`, `ofdm-file`, `ofdm-video-rx`/`tx`/`headless`/`record`) | `make ofdm-demo` (`ofdm-bench`, `ofdm-file`, `ofdm-video-*`) |
| **1 km narrowband OFDM video** (`ofdm_trx_siso` + `ofdm_rx_mimo`) | `./ofdm-link ofdm-lr-video` (`ofdm-lr-video-rx` / `-tx` / `-headless`) | — |
| Waveform-lab RF campaigns | `./ofdm-link waveform <basic\|mod-bench\|ofdm>` | `make waveform-basic` / `-mod` / `-ofdm` |
| Octave 12/12 PHY loopback | `./ofdm-link sim` | `make sim` |
| Octave full suite + plots | `./ofdm-link sim all` | `make sim-all` |
| Python 7/7 golden decode | `./ofdm-link refdec` | `make refdec` |
| Legacy C99 `IMG1`/`VID1` test | `./ofdm-link app test-img` / `test-vid` | `make app-test` |
| Offline unit tests (QPSK, FEC, env, C99, SD) | — | `make test-unit` |
| Build portable QPSK tarball | `./ofdm-link package <file\|video\|full>` | `make package-file` / `-video` / `-full` |

`scripts/lib/bench-env.sh` is the single source of truth for board addresses: it exports `TX_URI`/`RX_URI` (defaults `ip:192.168.5.201` / `ip:192.168.5.200`) and derived `TX_IP`/`RX_IP` (shown by `./ofdm-link config`). Runbook with parameters and expected outputs: [`EXAMPLES.md`](EXAMPLES.md).

---

## Directory map

| Path | Purpose |
|---|---|
| [`ofdm-link`](ofdm-link), [`Makefile`](Makefile), [`bench.env.example`](bench.env.example) | Unified CLI, `make` wrapper, and local bench config template |
| [`rf-demos/`](rf-demos/) | Active RF flows: `qpsk-file-transfer/`, `qpsk-live-video/`, `ofdm-ota/`, `waveform-lab/` |
| [`sim/`](sim/) | Host-only 802.11a/g PHY validation: [`sim/octave/`](sim/octave/README.md) and `sim/refdec/` |
| [`docs/`](docs/README.md) | Operator guides and datapath notes for live video |
| [`scripts/`](scripts/README.md) | Launchers, GUI/env helpers, and standalone tarball packagers |
| [`legacy/`](legacy/README.md) | Blocked/reference items: `app/` (`IMG1`/`VID1`), `openwifi-bench/`, `plutosky-factory-boot/` |
| [`refs/`](refs/) | PlutoSky 7020 schematics, CLG400 pinout XDC, vendor patches/demos |
| [`reports/`](reports/README.md) | Milestone evidence reports ([`milestones.md`](milestones.md)) |
| [`results/`](results/) | Captured RF evidence, plots, and factory board backups |

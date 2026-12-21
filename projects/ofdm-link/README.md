# ofdm-link

[Operator guide](../PLUTOSKY.md) · [Examples](EXAMPLES.md) · [Reports](reports/README.md) · [Milestones](milestones.md)

Two PlutoSky boards carry files and video using host and FPGA implementations. Choose the path by application. The bench defaults are TX `192.168.5.201` and RX `192.168.5.200`, both R1 CLG400 with vendor v0.38.

| Application | Processing path | Start here |
|---|---|---|
| Long-range H.265 video | OLRV transport with FPGA SISO TX and SISO or 1×2 MRC reception | [Mode selection](reports/rf-demos/video-link-sweep.md) |
| 2×2 transmit diversity | Host Alamouti replay and synchronized dual-channel cable bursts | [Reference and tests](rf-demos/ofdm-mimo/README.md) · [Results](reports/rf-demos/m1-920-dual-path.md) |
| OFDM file and MJPEG demos | Hybrid FPGA timing and host codec | [Hybrid link](rf-demos/ofdm-ota/README.md) |
| QPSK files and live JPEG | GNU Radio and libiio | [File demo](rf-demos/qpsk-file-transfer/README.md) · [Video demo](rf-demos/qpsk-live-video/README.md) |
| PHY verification | Octave reference and independent Python capture decoder | [Simulation](sim/octave/README.md) |

See [`../../docs/ofdm-link/system-specification.md`](../../docs/ofdm-link/system-specification.md) for the full specification and [`reports/hardware-openwifi/clg400-vs-clg484-rootcause.md`](reports/hardware-openwifi/clg400-vs-clg484-rootcause.md) for the hardware mismatch root cause.

---

## Quickstart

```bash
cd projects/ofdm-link

# 1. Optional: customize board IPs or video defaults (gitignored)
cp bench.env.example bench.env

# 2. Check host tools, sample assets, and board reachability
./ofdm-link doctor             # add --offline when boards are disconnected

# 3. Run host OFDM regression (no hardware needed) or split RF RX/TX demos
./ofdm-link sim                # expect "== 12/12 gates passed =="
./ofdm-link qpsk-file-rx       # start QPSK file-transfer RX first
./ofdm-link qpsk-file-tx       # then send file from TX host
```

Every `./ofdm-link` command also has a `make` target (`make help`).

---

## Common commands

| Task | `./ofdm-link` CLI | `make` target |
|---|---|---|
| Check deps & probe boards | `./ofdm-link doctor` | `make doctor` |
| Check deps offline | `./ofdm-link doctor --offline` | `make doctor-offline` |
| Show active `bench.env` config | `./ofdm-link config` | `make config` |
| File transfer (QPSK, split RX / TX) | `./ofdm-link qpsk-file-rx` / `qpsk-file-tx` (aliases: `file-rx`, `file-tx`) | `make qpsk-file-rx` / `qpsk-file-tx` |
| Live video (QPSK, split RX / TX) | `./ofdm-link qpsk-video-rx` / `qpsk-video-tx` (aliases: `video-rx`, `video-tx`) | `make qpsk-video-rx` / `qpsk-video-tx` |
| File transfer (802.11a OFDM OTA, split RX / TX) | `./ofdm-link ofdm-file-rx` / `ofdm-file-tx` | `make ofdm-file-rx` / `ofdm-file-tx` |
| Live video (802.11a OFDM 720p MJPEG, split RX / TX) | `./ofdm-link ofdm-video-rx` / `ofdm-video-tx` | `make ofdm-video-rx` / `ofdm-video-tx` |
| 1 km narrowband OFDM video (`ofdm_trx_siso` + `ofdm_rx_mimo`, split RX / TX) | `./ofdm-link ofdm-lr-video-rx` / `ofdm-lr-video-tx` | `make ofdm-lr-video-rx` / `ofdm-lr-video-tx` |
| Long-range UAV modulation review & bench (DFE + OFDM 2.5/5 MSPS SISO thresholds, link budgets) | — (report) | [long-range-modulation-review.md](reports/rf-demos/long-range-modulation-review.md) |
| Phase 1 >1 km OTA test plan + field runner (TX + RX + logs + plots, clean stop) | `./scripts/run-long-range-field.sh` | [long-range-ota-test-plan.md](reports/rf-demos/long-range-ota-test-plan.md) |
| Multi-rate 802.11a OFDM OTA benchmark (`ofdm_phy`, 1 script) | `./ofdm-link ofdm-bench` | `make ofdm-bench` |
| Waveform-lab RF campaigns (`waveform_lab.py`, 1 script) | `./ofdm-link waveform <basic\|fsk-sweep\|mod-bench\|ofdm\|tx-iq\|rx-iq\|capture>` | `make waveform-basic` / `-mod` / `-ofdm` |
| Octave 12/12 PHY loopback | `./ofdm-link sim` | `make sim` |
| Octave full suite + plots | `./ofdm-link sim all` | `make sim-all` |
| Python 7/7 golden decode (`validate_frames.py`, 1 script) | `./ofdm-link refdec [full\|signal]` | `make refdec` |
| Legacy C99 `IMG1`/`VID1` test | `./ofdm-link app test-img` / `test-vid` | `make app-test` |
| Offline unit tests (QPSK, OVID+GF256, bench-env, C99, SD) | — | `make test-unit` |

`scripts/lib/bench-env.sh` is the single source of truth for board addresses: it exports `TX_URI`/`RX_URI` (defaults `ip:192.168.5.201` / `ip:192.168.5.200`) and derived `TX_IP`/`RX_IP` (shown by `./ofdm-link config`). Runbook with parameters and expected outputs: [`EXAMPLES.md`](EXAMPLES.md).

---

## Directory map

| Path | Purpose |
|---|---|
| [`ofdm-link`](ofdm-link), [`Makefile`](Makefile), [`bench.env.example`](bench.env.example) | Unified CLI, `make` wrapper, and local bench config template |
| [`rf-demos/`](rf-demos/) | Active RF flows: `qpsk-file-transfer/`, `qpsk-live-video/`, `ofdm-ota/`, `waveform-lab/` |
| [`sim/`](sim/) | Host-only 802.11a/g PHY validation: [`sim/octave/`](sim/octave/README.md) and `sim/refdec/` |
| [`docs/`](docs/README.md) | Operator guides and datapath notes for live video |
| [`scripts/`](scripts/README.md) | Split TX/RX demo launchers and `bench-env`/`linux-gui-env` helpers |
| [`legacy/`](legacy/README.md) | Blocked/reference items: `app/` (`IMG1`/`VID1`), `openwifi-bench/`, `plutosky-factory-boot/` |
| [`refs/`](refs/) | PlutoSky 7020 schematics, CLG400 pinout XDC, vendor patches/demos |
| [`reports/`](reports/README.md) | Milestone evidence reports ([`milestones.md`](milestones.md)) |
| [`results/`](results/) | Captured RF evidence, plots, and factory board backups |

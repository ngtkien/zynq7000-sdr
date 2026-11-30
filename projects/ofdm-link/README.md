# ofdm-link

OFDM image/audio link between **ZedBoard + FMCOMMS2/3** (Board A) and
**PlutoSky 7020** (Board B).

- **How to run all examples:** [`EXAMPLES.md`](EXAMPLES.md)
- **Master plan:** [`../../docs/ofdm-link/masterplan.md`](../../docs/ofdm-link/masterplan.md)
- **Milestone tracker:** [`milestones.md`](milestones.md)

## Strategy recap (decisions 2026-11-27)

- Radio link: **openwifi** (standard 802.11a/g OFDM) — AP on one board, client on the other
- Demo distance: **20–30 m** first, engineered to grow toward 1 km+
- OS: one **PetaLinux** rootfs for both boards (per-board boot artifacts only)
- Simulation: **GNU Octave** `.m` models, validated against openofdm golden
  captures and against real CSI/IQ captured from the live link
- Bitstream: prebuilt XSA for both boards — no Vivado work required for the demo

## Layout

| Dir / File | Content |
|---|---|
| [`EXAMPLES.md`](EXAMPLES.md) | **step-by-step guide to run every example (RF, Octave, Python, C99)** |
| `gnuradio/` | working GNU Radio two-board RF examples (file transfer, live video, waveform lab) |
| `octave/` | OFDM TX/RX `.m` models (MATLAB-compatible) |
| `refdec/` | independent Python 802.11a/g reference decoder for `openofdm` captures |
| `app/` | standalone C99 + Python `IMG1`/`VID1` network transfer apps |
| `scripts/` | bench/diagnostic helpers (host and board) |
| `results/` | measured data — link tables, BER curves, CSI captures (gitignored bulk) |
| `reports/` | **one report per milestone** — see `milestones.md` |

## Milestone workflow

Every milestone is small (half-day or less of focused work), has explicit
acceptance gates, and closes with a report in `reports/M<id>-<slug>.md`
using the template in `reports/_template.md`. Tracking table:
[`milestones.md`](milestones.md).

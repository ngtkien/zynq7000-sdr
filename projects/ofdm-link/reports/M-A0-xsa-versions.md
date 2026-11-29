# M-A0 — XSA/PetaLinux version facts, both boards

**Date:** 2026-11-27 · **Status:** done · **Workstream:** A (OS)

## Goal

Know the exact Vivado version that produced each board's `system_top.xsa`,
because PetaLinux must match it — version mismatch is the #1 cause of
PetaLinux build failures.

## What was done

- Inspected `xsa.xml`/`xsa.json` inside both prebuilt XSAs
  (`repos/open-sdr/openwifi-hw-img/boards/{zed_fmcs2,plutosky_r2}/sdk/`)
- Extracted device identity per XSA
- Compared AD9361-related HWH entries at a glance

## Evidence

| Fact | zed_fmcs2 | plutosky_r2 |
|---|---|---|
| Vivado `generatedVersion` | **2022.2** | **2022.2** |
| Device | `xc7z020clg484-1` | `xc7z020clg484-2` |
| Speed grade | **-1** | **-2** |
| XSA file date | 2025-06-20 | 2026-10-08 |
| Bitstream size | 4,045,670 B | 4,045,670 B (identical size — same device family) |
| AD9361 nodes in HWH | present (`ad9361_0`, adc data i/q) | present, identical naming |

## Acceptance gate result

| Gate | Expected | Actual | Pass? |
|---|---|---|---|
| both generatedVersions known | yes | both = 2022.2 | ✔ |
| toolchain decision recorded | yes | below | ✔ |

## Decision

**One toolchain serves both boards: Vivado/PetaLinux 2022.2.** This matches
the existing in-repo workflow (`scripts/penta-linux.sh`,
`build-machine.env`) — no version gymnastics needed.

**Bitstreams are not interchangeable** despite identical size/package: the
speed grades differ (-1 vs -2). Each board must use its own BOOT.BIN — which
the architecture already assumes (per-board boot artifacts, shared rootfs).

## Deviations / surprises

- plutosky_r2 XSA is dated 2026-10-08 — much newer than zed_fmcs2
  (2025-06-20), consistent with it coming from the newer
  `add-plutosky-r2-board` branch. Worth knowing if subtle IP-core revision
  differences ever appear in driver behavior.
- No `ref_clk`/xo-correction differences visible at HWH level — the
  PlutoSky clocking difference (10 MHz ref + PLL) is a board-level hardware
  fact, expected to surface in the **devicetree** instead. Confirms the A3
  plan step: use `kernel_boot/boards/plutosky_r2/devicetree.dts` as ground
  truth, not ADI's stock pluto dts.

## Next

- A1: verify/reproduce the existing ZedBoard PetaLinux baseline build
- A3 prep: diff the two devicetrees (deferred to A3 milestone)
- This report unblocks pinning `PETALINUX_VERSION=2022.2` for the whole
  ofdm-link OS workstream

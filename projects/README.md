# Lab programs (ZedBoard + FMCOMMS3)

This folder holds two **multi-session bench programs** that extend the single-file labs in [`docs/course/README.md`](../docs/course/README.md). The course already splits work by FPGA image: **ADI `projects/fmcomms2/zed`** (IIO, labs in `labs/adi_2x2/`) versus **openwifi `zed_fmcs2` on Kuiper** (`sdr0`, labs in `labs/openwifi/`). Program A (**Wi‑Fi 6 (HE-shaped) PHY**) stays on the ADI image; program B (**Zed router lab**) stays on Kuiper. Both are **lab-only** (low TX power, attenuators or short OTA, no certification claims).

| Program | Folder | Image |
|---------|--------|--------|
| HE-shaped PHY research | [`wifi6-zed-lab/`](wifi6-zed-lab/README.md) (`fmcomms2/zed`; doc target: PL HE slice after M0–M3) | `fmcomms2/zed` — no `sdr0` |
| PS router + openwifi radio | [`zed-router-lab/`](zed-router-lab/README.md) | Kuiper + `zed_fmcs2` |
| Self-built openwifi images (OpenWrt + PetaLinux versions) | [`openwifi-zed/`](openwifi-zed/README.md) | source-built `zed_fmcs2` — no prebuilt image |

Switching programs usually means **reflashing or swapping SD** boot files ([`docs/sdcard-flash.md`](../docs/sdcard-flash.md), [`scripts/sdcard-setup.sh`](../scripts/sdcard-setup.sh)).

## Shared lab rules

- Seat **AD-FMCOMMS3** before power-on; ZedBoard FMC **`J18 = 2.5V`**.
- Default RF: **2.437 GHz** (channel 6), TX hardware gain **−30 dB**, RX **`slow_attack`** unless a scenario says otherwise.
- Log every capture with [`docs/course/data-collection.md`](../docs/course/data-collection.md); store IQ under `output/course/` (gitignored).
- RadiPhy (`repos/radiphy/`, untracked clone) is **reference only**; target hardware is B210 + FX3, not Zed. Start with [`repos/radiphy/docs/architecture.md`](../repos/radiphy/docs/architecture.md).

**Router program:** `zed-router-lab/` holds `equipment-minimum.md`, `test-scenarios.md`, and `milestones.md` in this notebook.

**HE program:** [`projects/wifi6-zed-lab/`](wifi6-zed-lab/README.md) — host Lab 07 first, then PL notes in `rtl/` and `docs/decisions.md` (see [`wifi6-zed-lab/docs/milestones.md`](wifi6-zed-lab/docs/milestones.md)).
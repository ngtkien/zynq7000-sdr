# Legacy & Reference Assets

This directory holds workstreams that are **blocked** on the current PlutoSky 7020 (`clg400`) hardware or preserved for reference only. They are not required for the active GNU Radio RF demos (`../rf-demos/`) or host 802.11a/g PHY simulations (`../sim/`).

## Contents

| Path | Status | Description |
|---|---|---|
| [`app/`](app/README.md) | **Reference / host-verified** | Zero-dependency C99 + Python `IMG1` (TCP file transfer) and `VID1` (UDP video transport) apps originally built for an openwifi IP link (`sdr0`) |
| `openwifi-bench/` | **Blocked on hardware** | `ap-setup.sh`, `sta-setup.sh`, and `bench-test.sh` for bringing up an openwifi `sdr0` AP/STA link. Blocked because upstream openwifi `plutosky_r2` targets `clg484`, whereas these boards are `clg400` (see [`../reports/hardware-openwifi/clg400-vs-clg484-rootcause.md`](../reports/hardware-openwifi/clg400-vs-clg484-rootcause.md)). Compatibility symlinks remain under `../scripts/`. |
| `plutosky-factory-boot/` | **Reference** | Decompiled factory devicetree (`plutosky-factory.dts`), `devicetree.dtb`, and `uEnv.txt` from the vendor `v0.38` SD image |

## Testing `app/` on host loopback

From `projects/ofdm-link/`:

```bash
./ofdm-link app build      # compile imgtx, imgrx, vidtx, vidrx
./ofdm-link app test-img   # run localhost IMG1 transfer and verify byte identity
./ofdm-link app test-vid   # run localhost VID1 stream and verify frame 0 pattern
./ofdm-link app clean
```

See [`app/README.md`](app/README.md) for wire-protocol details, `--loss`/`--corrupt` flags, and ARM static cross-compilation.

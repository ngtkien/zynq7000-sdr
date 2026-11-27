# OFDM course for ZedBoard + FMCOMMS3

This course is a set of labs on one ZedBoard (Zynq-7020) and one AD-FMCOMMS3-EBZ (AD9361). A second pair of boards is used only for the two-board lab and the openwifi access-point lab. Each lab is one file with the same headings. Write the report from [report-template.md](report-template.md). Record every capture with [data-collection.md](data-collection.md).

The AD9361 has two transmitters, two receivers, two local oscillators, and an analog bandwidth up to 56 MHz. The course files the labs by the FPGA image that actually runs.

## Two FPGA images

| Image | What it brings up | Labs |
|-------|-------------------|------|
| ADI `projects/fmcomms2/zed` | Both chains over IIO. No `sdr0` | `labs/adi_2x2/` |
| openwifi `zed_fmcs2` on Kuiper | `sdr0`, 802.11a/g/n, one spatial stream, a 20 MHz channel | `labs/openwifi/` |

These two images are separate boot files. The self-built openwifi set in `output/openwifi-boot/` is the openwifi image. The ramdisk `output/petalinux/image.ub` has the AD9361 IIO driver and can take a one-channel capture. The 2x2 labs need the ADI `fmcomms2/zed` design. See [datapath-and-iq-streaming.md](../datapath-and-iq-streaming.md) for the PS/PL datapath flowcharts, `/boot` switching, and `pyadi-iio` / `iio_readdev` / Gqrx / SDR++ streaming steps.

openwifi in this tree is Wi-Fi 4 (802.11a/g/n OFDM). `openofdm_rx` and `openofdm_tx` take one IQ stream. A 40 MHz channel appears only in the 802.11n note.

For multi-session bench plans (equipment lists, scenarios, milestones), see [`projects/README.md`](../../projects/README.md): **Wi‑Fi 6 (HE-shaped) PHY** on the ADI image vs **Zed router lab** on Kuiper/`zed_fmcs2`. Switching programs usually means reflashing SD boot files ([`docs/sdcard-flash.md`](../sdcard-flash.md)).

## Lab trees

Numbers restart inside each tree. Inside `adi_2x2`, the last branch is the narrower question: split local oscillators, the FIR, diversity, and the Wi-Fi 6 and Wi-Fi 7 waveforms.

```mermaid
flowchart TD
  subgraph adi [adi_2x2]
    subgraph adiCore [Core]
      ofdm[01_Wideband_OFDM]
      csi2[02_CSI_IQ_constellation]
      stream[03_Two_board_stream]
    end
    subgraph adiLast [Last]
      fdd[04_Split_LOs]
      fir[05_FIR_56MHz]
      uav[06_Diversity_telemetry]
      wifi6[07_Wifi6_waveform]
      wifi7[08_Wifi7_waveform]
    end
  end
  subgraph ow [openwifi]
    wifi4[01_WiFi4]
    csi1[02_CSI_IQ_constellation]
  end
```

Core, `labs/adi_2x2/`:

1. [Wideband OFDM](labs/adi_2x2/01-wideband-ofdm.md)
2. [2x2 CSI, IQ, and constellation](labs/adi_2x2/02-csi-iq-constellation.md)
3. [Two-board music and video](labs/adi_2x2/03-two-board-stream.md)

Last, `labs/adi_2x2/`:

1. [Split local oscillators](labs/adi_2x2/04-split-los.md)
2. [FIR and 56 MHz](labs/adi_2x2/05-fir-56mhz.md)
3. [Diversity telemetry](labs/adi_2x2/06-diversity-telemetry.md)
4. [Wi-Fi 6 waveform](labs/adi_2x2/07-wifi6-waveform.md)
5. [Wi-Fi 7 waveform](labs/adi_2x2/08-wifi7-waveform.md)

`labs/openwifi/`:

1. [Wi-Fi 4 OFDM](labs/openwifi/01-wifi4.md)
2. [CSI, IQ, and constellation, 1x1](labs/openwifi/02-csi-iq-constellation.md)

## Shared radio settings

Unless a lab says otherwise:

- Bench frequency 2.437 GHz (Wi-Fi channel 6), cable or a short antenna, TX hardware gain −30 dB, RX gain mode `slow_attack`.
- ADI host code starts from `repos/analogdevicesinc/pyadi-iio/examples/ad9361_example.py`. Set `rx_enabled_channels` and `tx_enabled_channels` to `[0, 1]`.
- IIO URI on Kuiper is `ip:analog.local`. Replace it with the board address you actually use.
- IQ captures are NumPy `complex64` `.npy` files under `output/course/`. Git ignores `output/`.

## Notes saved for these labs

The offline copies are under `docs/wiki/analog/2x2/`. The reading list in `INDEX.md` names each page. AN-2597, the ADI OFDM HDL modem note, is still listed as not fetched.

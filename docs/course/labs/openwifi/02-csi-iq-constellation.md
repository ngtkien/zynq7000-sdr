# CSI, IQ, and constellation, 1x1

openwifi image. These displays ship with openwifi. They are the one-stream comparison for the ADI 2x2 CSI lab.

## Purpose

Capture CSI and IQ from `sdr0` and show frequency offset, one per-subcarrier channel response, one equalizer constellation, and an IQ time plot.

## What you need

- One ZedBoard + FMCOMMS3 on the Kuiper `zed_fmcs2` image, with `sdr0` up. A second board or any nearby Wi-Fi traffic gives the receiver something to decode. The CSI and IQ app notes use monitor mode on a busy channel.
- On the board: `side_ch.ko` and `side_ch_ctl`, built from `repos/open-sdr/openwifi`. The notes say to compile `side_ch_ctl` on the board (`gcc -o side_ch_ctl side_ch_ctl.c`).
- On the computer: `repos/open-sdr/openwifi/user_space/side_ch_ctl_src/side_info_display.py` and `iq_capture.py`. Packages: `python3-numpy`, `python3-matplotlib`, `python3-tk`.
- Procedures: `repos/open-sdr/openwifi/doc/app_notes/csi.md` and `doc/app_notes/iq.md`. The same notes are on GitHub at `open-sdr/openwifi`.

This Zynq-7020 is a small FPGA. For IQ, `iq_len_init` stays under 4096. Use 4095, not 8187.

## Signal and radio settings

| Item | Value |
|------|-------|
| Image | `zed_fmcs2` |
| Stream | one |
| CSI load | `insmod side_ch.ko` then `./side_ch_ctl g` |
| IQ load | `insmod side_ch.ko iq_len_init=4095` |
| IQ length register | `./side_ch_ctl wh11d4094` (required on zed) |
| IQ source | `./side_ch_ctl wh3h01` |
| Monitor | `./monitor_ch.sh sdr0 11` in the app notes. Use a busy channel you can actually hear |
| Viewer | `side_info_display.py` for CSI, `iq_capture.py 4095` for IQ |

`side_info_display.py` draws frequency offset, one per-subcarrier channel response, and one equalizer constellation. `iq_capture.py` draws IQ samples, AGC, and RSSI. The demodulator is one stream, so the viewer stays one stream.

## Steps

1. Bring up monitor mode as in the app note (`./wgd.sh`, then `./monitor_ch.sh`).
2. CSI path. Insert the module, run `./side_ch_ctl g`, and on the computer run `python3 side_info_display.py`. The board prints a side-info count that increases. Copy `side_info.txt` to `output/course/openwifi/02-csi-side_info.txt`.
3. Stop that capture. Remove the module.
4. IQ path. Insert `side_ch.ko` with `iq_len_init=4095`, run `wh3h01`, `wh11d4094`, and `./side_ch_ctl g`. On the computer run `python3 iq_capture.py 4095`. Copy `iq.txt` to `output/course/openwifi/02-iq.txt`.
5. Save a screenshot or a plot of the three CSI figures and of the IQ time plot for the report.

## Data to collect

Two rows, both lab `openwifi/02-csi-iq-constellation`, image `zed_fmcs2`. One row names `side_info.txt`. One row names `iq.txt` and records `iq_len_init` 4095. Channel is the monitor channel you used.

## Expected result

The CSI window shows frequency offset in hertz, a channel response across subcarriers, and one constellation from the equalizer. The IQ window shows I and Q versus sample for 4095 samples. A side-info count that stays at zero means the trigger is not seeing frames; change the monitor channel.

## Compare with

[adi_2x2/02-csi-iq-constellation.md](../adi_2x2/02-csi-iq-constellation.md). That lab computes H11, H21, H12, and H22 from a two-transmitter capture. This lab has one channel response and one constellation because the openwifi demodulator is one stream.

## Report questions

- Why is `iq_len_init` 4095 on this board?
- Which script drew the constellation, and which script drew the IQ time plot?
- How many spatial streams are in the figure, and why?

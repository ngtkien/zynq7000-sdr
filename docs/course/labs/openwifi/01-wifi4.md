# Wi-Fi 4 OFDM

openwifi image, one spatial stream. Written next to the ADI wideband OFDM lab.

## Purpose

Bring up an access point, connect one client, and show a beacon and one data frame.

## What you need

- Two ZedBoard + FMCOMMS3 boards, each booted from the self-built openwifi `zed_fmcs2` image (`sdr0`). The boot files for that image are under `output/openwifi-boot/`.
- Two computers, each with Ethernet to one board. The app note uses static IP 192.168.10.1 on the computer and `ssh root@192.168.10.122`. The password in the note is `openwifi`. A serial console on `ttyPS0` at 115200 also works; the note says so.
- Follow `repos/open-sdr/openwifi/doc/app_notes/ap-client-two-sdr.md`. The shipped AP config in this tree is `repos/open-sdr/openwifi/user_space/hostapd-openwifi.conf`: `hw_mode=a`, `channel=36`, SSID `openwifi`.

## Signal and radio settings

| Item | Value |
|------|-------|
| FPGA image | openwifi `zed_fmcs2` |
| Interface | `sdr0` |
| Standard | 802.11a/g/n OFDM, one spatial stream |
| Channel | 36 (5 GHz), as in the shipped hostapd file |
| Width | 20 MHz |
| What you must see | The beacon, then one data frame (the ping) |

The datapath takes a single IQ stream. The second AD9361 chain is not a second spatial stream in this image.

## Steps

1. On the AP board, run `./fosdem.sh` from the openwifi directory and wait until it finishes. Run `cat /proc/interrupts` several times. The `sdr,tx_itrpt1` count grows because the AP sends the `openwifi` beacon.
2. On the client board, run `./wgd.sh`, then `ifconfig sdr0 up`, `iwlist sdr0 scan`, and `wpa_supplicant -i sdr0 -c wpa-openwifi.conf`. Leave that process running. The scan lists SSID `openwifi`. The client log shows association.
3. On a second client terminal, run `dhclient sdr0` and `ping 192.168.13.1`. That ping is the data frame.
4. Copy the interrupt counts and the ping replies into the notes you will attach to the capture row. There is no `.npy` for this lab unless you also run the side-channel lab.

## Data to collect

One row, lab `openwifi/01-wifi4`, image `zed_fmcs2`, bench channel 36, constellation `802.11a/g/n`, FFT and cyclic prefix blank unless you record them from the rate you observed. Link is antenna. Distance is whatever the bench actually was. IQ file column: `beacon interrupts and ping`, plus the path of any log you saved under `output/course/openwifi/`.

## Expected result

`sdr,tx_itrpt1` increases while the AP is up. `iwlist` shows `openwifi`. `wpa_supplicant` prints association. `ping` gets replies. The app note's sample log mentions 5220 MHz; the config in this tree is channel 36. Record the channel you actually ran.

## Compare with

[adi_2x2/01-wideband-ofdm.md](../adi_2x2/01-wideband-ofdm.md). This lab is a real 802.11 MAC on one chain and a 20 MHz channel. The ADI lab is a QPSK-OFDM waveform on both chains, at 30.72 MHz, with no MAC.

## Report questions

- Did `sdr,tx_itrpt1` increase, and what does that count?
- What SSID and channel did the client scan report?
- What did the ping prove that the beacon alone did not?

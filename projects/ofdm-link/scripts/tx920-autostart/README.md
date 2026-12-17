# Standalone PlutoSky video transmitter

The package loops a prerecorded H.265 clip using the FPGA OFDM transmitter.
The supplied configuration **enables transmission on boot** at 920 MHz,
2.5 MSPS, BPSK rate 1/2, with 15 dB TX attenuation. Set `ENABLED=0` in
`tx920.conf` before installation for an inactive boot. The launcher also
defaults to disabled when the configuration is missing. Verify the intended
RF path and attenuation before enabling the transmitter.

## Offline verification

From the repository root, use FFmpeg with libx265 and ffprobe to generate
a clip and check two complete passes. This command leaves the boards alone.

```sh
python3 projects/ofdm-link/rf-demos/standalone-node/build_olrv_clip.py \
  --duration 20 --verify-loop --output /tmp/olrv_920_720p.bin
```

The verification compares the reconstructed transport stream with two copies
of the original and checks decoded frame counts. Check the reported pacing
against `PACING_US` in the configuration. The daemon accepts files up to 16 MiB.

## Installation effects

Running `install-tx920-autostart.sh` writes the FPGA image, ARM daemon,
controller, clip and launch files to the first SD partition under `/tx920`.
It replaces `/mnt/jffs2/autorun.sh` and saves the previous script as
`autorun.sh.bak` if present. The default target is the transmitter at
`192.168.5.201`. Verify its identity before installing. The installer uses
the shared FPGA SSH helper and supports `TARGET_IP`, `BITSTREAM`,
`TX_DAEMON_ARM`, `OLRV_CLIP` and `KNOWN_HOSTS` overrides.

At boot the launcher copies the files to RAM and unmounts the SD partition.
On the transmitter, `/tmp/tx920/tx920-ctl.sh stop` stops the running loop.
For a persistent stop, disable it in the SD configuration before reboot.

# PlutoSky 7020 operator guide

[Workspace](../README.md) · [Applications](README.md) · [FPGA](fpga-platform/README.md) · [Radio links](ofdm-link/README.md) · [Instruments](vna-sa/README.md)

Use this guide for the two R1 boards running vendor Linux v0.38. Their Zynq package is **XC7Z020 CLG400**. The upstream PlutoSky R2 and the ZedBoard use different FPGA targets. Read the [package investigation](ofdm-link/reports/hardware-openwifi/clg400-vs-clg484-rootcause.md) before selecting a board image.

## 1. Prepare the host

Start each command block at the repository root. Choose the dependencies for the work you intend to do.

| Task | Host tools and inputs |
|---|---|
| Video replay | Python 3 with NumPy and Pillow, GCC for the cached C99 codec, FFmpeg with libx265, ffprobe and [sample.mp4](samples/sample.mp4) |
| Graphs and GUI tests | Matplotlib, SciPy and PyQt5. Use a graphical session for interactive displays. |
| Radio access | Ethernet, libiio and its command-line utilities, OpenSSH and a dedicated lab network |
| Reference PHY | Octave via Flatpak, Python and the openofdm conducted captures under `thirdparty/` |
| QPSK and FM demos | See the [QPSK setup](ofdm-link/rf-demos/qpsk-live-video/README.md) and [FM dependencies](fm-radio/README.md) for their separate runtimes. |
| RTL and bitstreams | Vivado/xsim, the pinned ADI HDL sources and the [platform build environment](fpga-platform/README.md). Vitis is used for the boot image workflow. |

```sh
python3 -c 'import numpy, PIL'
ffmpeg -hide_banner -encoders 2>/dev/null | grep libx265
ffprobe -v error -show_entries stream=codec_name,width,height projects/samples/sample.mp4
./projects/ofdm-link/ofdm-link doctor --offline
```

A fresh clone can lack the external reference captures or built bitstreams. Inspect the individual doctor findings. Fetch pinned sources using `python3 scripts/sync-repos.py` when needed. A missing FPGA image does not prevent software replay. Keep local IP overrides in `projects/ofdm-link/bench.env` using [the example](ofdm-link/bench.env.example).

## 2. Understand the video path

```mermaid
flowchart LR
  A["Video input and scaling to 720p15"] --> B["H.265 encoder"]
  B --> C["MPEG-TS and OLRV packets"]
  C --> D["6 data + 3 parity"]
  D --> E["OFDM modulator"]
  E --> F["TX .201"]
  F -->|"TX1 · 30 dB pad · coax · RX1"| G["RX .200"]
  F -->|"TX2 · 20 dB pad · coax · RX2"| G
  G --> H["Timing and channel estimation"]
  H --> I["Combine and decode"]
  I --> J["FCS, erasure recovery, block CRC"]
  J --> K["TS decoder and display"]
```

The included sample is 640×360 H.264. Replay scales it to 1280×720 before H.265 encoding. The frame counts demonstrate transport and decode integrity. Use native 720p footage for a visual detail assessment.

This diagram shows the two-cable Alamouti experiment. The SISO preset uses only the upper path. In 1×2 MRC, both receivers need a copy of **one** transmitted signal. Two independent coax paths do not provide that topology.

| Parameter | Conducted video baseline | Interpretation |
|---|---|---|
| Center / sample rate / RF bandwidth | 920 MHz / 2.5 MSPS / 3 MHz | Carrier, complex sampling rate and analog filter setting are distinct. |
| Modulation | BPSK, coding rate 1/2 | Rate code 6 scales from 20 to 2.5 MSPS, giving 0.75 Mbps PHY. |
| Video | H.265, 1280×720, 15 fps, 275 kbps | Encoder target excludes TS, parity, packet and timing overhead. |
| Transport | Six data and three parity packets | Up to 6,768 TS bytes per group. The paced SISO ceiling is about 419 kbps for full groups. |
| Manual RX gain | 55 dB on active inputs | Record actual gain and clipping indicators for every run. |
| TX attenuation | 70 dB on TX1, 81 dB on TX2 for the paired clip | Fixture-specific settings. Increasing attenuation reduces output. The fixed pads remain installed. |

The [sweep](ofdm-link/reports/rf-demos/video-link-sweep.md) explains the baseline choice. The [paired clip results](ofdm-link/reports/rf-demos/m1-920-dual-path.md) explain why the matched waveforms used an 11 dB trim. The earlier 12 dB trim applied to different signals.

## 3. Run offline first

```sh
demo=projects/ofdm-link/rf-demos/ofdm-ota
python3 "$demo/replay_video_channel.py" --rate 6 --center-mhz 920 \
  --snr-db 9 --seconds 600 --out output/m1-siso.json
python3 "$demo/m1_bench.py" --score output/m1-siso.json
```

To check the scoring code immediately, substitute [the recorded JSON](ofdm-link/reports/rf-demos/assets/m1-920/offline-600s.json) for the output file. The software gate requires at least 600 seconds, ≥14 fps, a positive maximum frame gap below 500 ms, recovery of all complete groups and zero dropped blocks, CRC errors or send failures. Block latency excludes camera, encoder and display delay.

For a two-path run, follow the [Alamouti replay and branch-loss guide](ofdm-link/rf-demos/ofdm-mimo/README.md). The software model keeps noise independent on the two direct paths. The SISO scorer checks a different profile.

## 4. Connect and identify the boards

**Check the physical paths before powering the boards.** The [standalone TX package](ofdm-link/scripts/tx920-autostart/README.md) can start transmitting automatically at 15 dB attenuation after a reboot. Keep both pads installed for this experiment. Never connect an unattenuated TX port directly to RX.

| Board | Ethernet default | RF connection |
|---|---|---|
| TX | 192.168.5.201 | TX1 → 30 dB SMA attenuator → coax → RX1 |
| RX | 192.168.5.200 | RX2 ← coax ← 20 dB SMA attenuator ← TX2 |

```sh
iio_info -s
ip neigh show
ls -l /dev/serial/by-path/
python3 projects/ofdm-link/rf-demos/ofdm-ota/m1_bench.py --preflight
```

The preflight reads Ethernet identities and SSH pins. It cannot confirm wiring or stop an active transmitter. Confirm hostname and Ethernet address over the corresponding Digilent serial console at 115200 baud, interface `:1.1`. Use one reader per port. Board serial strings can match.

If an SSH key changes, compare the fingerprint on the physical console with the Ethernet result before updating the affected pin. On this vendor image, the console command below prints the public key and fingerprint.

```sh
dropbearkey -y -f /etc/dropbear/dropbear_ed25519_host_key
```

The FPGA scripts use `output/fpga-platform/board_known_hosts` by default. The OFDM application has its own `rf-demos/ofdm-ota/.cache/known_hosts` under `projects/ofdm-link/`. Verify both when changing tools. A temporary RX MAC adjustment can disappear on reboot.

## 5. Select one hardware role per board

| Task | FPGA or software path | Guide |
|---|---|---|
| Raw I/Q or hardware bring-up | `bypass` or compatible raw IIO path | [Runtime load](fpga-platform/docs/runtime-load.md) |
| Digital front end | `dfe_rf` | [Filters and controls](fpga-platform/docs/dfe-rf-slot.md) |
| Hybrid file or MJPEG transfer | `ofdm_phy` with host codec | [Hybrid link](ofdm-link/rf-demos/ofdm-ota/README.md) |
| Long-range packet engine | `ofdm_trx_siso` TX, compatible SISO or `ofdm_rx_mimo` RX | [OFDM slots](fpga-platform/docs/ofdm-phy-slot.md) |
| Synchronized 2×2 burst capture | Single timed TX I/Q buffer, two RX channels, host Alamouti codec | [Hardware evidence](ofdm-link/reports/rf-demos/m1-920-dual-path.md) |
| FPGA spectrum analyzer | `sa_fft` or `sa_fft8k` with `sa_daemon` | [FFT configuration](fpga-platform/docs/sa-fft-slot.md) |

Stop competing apps and the boot loop before changing profiles. Confirm the board package, loaded profile and IIO channels after every load. A runtime load replaces the active logic. The boot image returns on restart, and files in the RAM firmware directory need to be recopied. Keep the factory QSPI and recovery backups intact.

### SISO hardware rehearsal

```sh
./projects/ofdm-link/scripts/run-long-range-field.sh --m1-bench --plan-only
```

This prints the SISO settings without touching either radio. For a live conducted run, first complete the [daemon and board setup](ofdm-link/rf-demos/ofdm-ota/README.md), confirm TX1 has the 30 dB pad, verify TX2 is inactive and check that the supervisor is stopped. Replace `--plan-only` with `--confirm-30db-pad` only for that physical setup. The runner then controls both boards for ten minutes. This command cannot repeat the dual-TX capture.

### Analyzer and VNA

Use `make -C projects/vna-sa sim-sa`, `sim-s21` or `sim-s11` for an offline GUI. For hardware, release the RX board from video first. Use the [instrument guide](vna-sa/README.md) to select the input and calibrate the fixture.

- For an FPGA spectrum trace, load the FFT profile and start its daemon before `make -C projects/vna-sa pl-peek`. Use the libiio path for low-level adjacent-channel or noise-floor work. See [measured limits](fpga-platform/docs/sa-fft-bench-report.md).
- For vector S21, use a splitter with a reference arm and a device-under-test arm. For S11, use a directional bridge and short, open and load standards. A dual-cable video connection is neither calibration fixture.

## 6. Diagnose and close a run

| Symptom | Check first |
|---|---|
| Both IPs resolve to one MAC | Identify each board physically and restore distinct network identities before remote configuration. |
| TX2 works, TX1 ignores host I/Q | Look for a boot supervisor and an active FPGA TX mux. Stopping the host GUI alone may leave TX running. |
| Spectrum appears but no valid packets | Check sample rate, channel order, preamble spacing, frequency offset and clipping. Compare with a known capture. |
| Good FCS counts but video freezes | Inspect missing sequences, parity recovery, queue delay, decoder restarts and the longest frame gap. |
| Analyzer is blank | Check the active slot, daemon, UDP 9902 and span. Reloading the video slot removes the FFT source. |

Stop the source and any supervisor, raise both TX attenuations to the bench idle setting of 89.75 dB and read them back. Restore RX gain control, LO, bandwidth and sampling rate. Record any remaining boot behavior. Store raw data under `output/` or local results. Publish small sanitized summaries with settings, time, unique packet counts, frame gaps and failures using the [report template](ofdm-link/reports/_template.md).

## 7. Verify changes

| Change | Verification from the repository root |
|---|---|
| PHY math | `./projects/ofdm-link/ofdm-link sim` for 12/12 gates, then `./projects/ofdm-link/ofdm-link refdec` for seven independent captures |
| Host MIMO | `(cd projects/ofdm-link/rf-demos/ofdm-mimo && python3 -m unittest test_ofdm_mimo)` |
| Transport and video | `(cd projects/ofdm-link/rf-demos/ofdm-ota && python3 -m unittest test_m1_bench test_long_range_field test_replay_video_channel test_ofdm_ota)` |
| Instrument software | `make -C projects/vna-sa test` |
| RTL | Under `projects/fpga-platform/tests/sim/`, use `run-sim.sh`, `run-sim-ofdm.sh`, `run-sim-mimo.sh` or `run-sim-sa.sh` for the changed slot. Review [timing and bench gates](fpga-platform/docs/test-plan.md). |

Before any outdoor trial, review the [field plan](ofdm-link/reports/rf-demos/long-range-ota-test-plan.md) and verify the permitted frequency, bandwidth and transmit power for the site. A conducted attenuation setting is not a field power limit or a measured distance.

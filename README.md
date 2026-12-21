# Zynq-7000 SDR lab

This workspace develops a video radio link and the instruments used to measure it. Two **PlutoSky 7020 R1** boards pair an XC7Z020 in the **CLG400** package with an AD9361. The FPGA handles sample processing, and Linux and the host handle control, video and experiments. The ZedBoard projects use separate images.

**Start with the [PlutoSky operator guide](projects/PLUTOSKY.md)** for wiring, software setup, FPGA profiles, test procedures and recovery. The [project directory](projects/README.md) lists applications. The [reference index](INDEX.md) covers board and vendor documentation, including optional local downloads.

## What works

| Path | Demonstrated result | Evidence |
|---|---|---|
| Conducted 2×2 Alamouti | Two-second 720p H.265 clip, 30/30 frames, matching SHA-256. Burst processing took 11.85 s. | [Dual-path measurements](projects/ofdm-link/reports/rf-demos/m1-920-dual-path.md) |
| Paced software replay | 14.95 fps for 600 s in SISO. Each 60 s Alamouti run with one weakened branch averaged 14.60 fps. | [Replay conditions and logs](projects/ofdm-link/reports/rf-demos/m1-920-dual-path.md#software-verification) |
| Frequency and bandwidth selection | 920 MHz, 2.5 MSPS and BPSK 1/2 led the high-attenuation cable trials. | [Frequency sweep](projects/ofdm-link/reports/rf-demos/video-link-sweep.md) |
| FPGA spectrum analyzer | 4096- and 8192-point FFT profiles, hold, zero span and trigger measurements | [Analyzer characterization](projects/fpga-platform/docs/sa-fft-bench-report.md) |

The next video milestone is **continuous 2×2 streaming**. The two cables exercise separate direct paths. Field range and performance in a fully coupled radio channel remain open.

## First run without transmitting

Run from the repository root on Linux. The doctor checks local dependencies and optional assets. See the [setup guide](projects/PLUTOSKY.md#1-prepare-the-host) if anything is missing.

```sh
./projects/ofdm-link/ofdm-link doctor --offline
./projects/ofdm-link/scripts/run-long-range-field.sh --m1-bench --plan-only
make -C projects/vna-sa test
```

## Where to work

| Task | Starting point |
|---|---|
| Build FPGA images or change RTL | [FPGA platform](projects/fpga-platform/README.md) · [Architecture](projects/fpga-platform/docs/block-design.md) · [Test plan](projects/fpga-platform/docs/test-plan.md) |
| Send files or video | [OFDM and QPSK](projects/ofdm-link/README.md) · [Examples](projects/ofdm-link/EXAMPLES.md) · [Sample media](projects/samples/README.md) |
| Study reception and diversity | [MIMO reference](projects/ofdm-link/rf-demos/ofdm-mimo/README.md) · [Illustrated course](projects/ofdm-link/docs/README.md) |
| Inspect signals, filters and antennas | [Spectrum analyzer and VNA](projects/vna-sa/README.md) · [FPGA FFT](projects/fpga-platform/docs/sa-fft-slot.md) |
| Run other applications | [FM radio](projects/fm-radio/README.md) · [Lab role manager](projects/sdr-lab/README.md) · [ZedBoard openwifi](projects/openwifi-zed/README.md) |
| Review research | [Milestones](projects/ofdm-link/milestones.md) · [Experiment reports](projects/ofdm-link/reports/README.md) · [Field plan](projects/ofdm-link/reports/rf-demos/long-range-ota-test-plan.md) |

![FPGA spectrum analyzer showing example signals from the bench](projects/vna-sa/docs/images/pl_sa_gallery.png)

Keep credentials, generated builds, raw captures and board backups local. See the [publication policy](SECURITY.md) before sharing results.

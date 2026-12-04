.DEFAULT_GOAL := help

CLI := ./ofdm-link

.PHONY: help doctor doctor-offline config \
	qpsk-file-demo qpsk-file-rx qpsk-file-tx \
	qpsk-video-rx qpsk-video-tx qpsk-video-demo qpsk-video-bench \
	file-demo file-rx file-tx \
	video-rx video-tx video-demo video-bench \
	ofdm-demo ofdm-bench ofdm-file \
	ofdm-video-rx ofdm-video-tx ofdm-video-headless ofdm-video-record \
	waveform-basic waveform-mod waveform-ofdm \
	sim sim-all sim-e2e sim-gui refdec \
	app app-test test-unit \
	package-file package-video package-full

help: ## Show available targets
	@echo "ofdm-link targets (wraps $(CLI)):"
	@grep -E '^[a-zA-Z0-9_-]+:.*?## ' $(MAKEFILE_LIST) | \
		awk -F ':.*?## ' '{printf "  %-20s %s\n", $$1, $$2}'

doctor: ## Check host deps, assets, and PlutoSky boards
	@$(CLI) doctor

doctor-offline: ## Check host deps and assets without probing boards
	@$(CLI) doctor --offline

config: ## Show resolved configuration (bench.env + env overrides)
	@$(CLI) config

qpsk-file-demo: ## Run QPSK file-transfer RX + TX on this PC
	@$(CLI) qpsk-file-demo

qpsk-file-rx: ## Run QPSK file-transfer RX only
	@$(CLI) qpsk-file-rx

qpsk-file-tx: ## Run QPSK file-transfer TX only
	@$(CLI) qpsk-file-tx

qpsk-video-rx: ## Run QPSK live-video RX only (start before TX)
	@$(CLI) qpsk-video-rx

qpsk-video-tx: ## Run QPSK live-video TX only (30s MP4 loop)
	@$(CLI) qpsk-video-tx

qpsk-video-demo: ## Run QPSK live-video RX + TX on one PC
	@$(CLI) qpsk-video-demo

qpsk-video-bench: ## Run automated QPSK live-video benchmark (RUN=name)
	@$(CLI) qpsk-video-bench $(or $(RUN),bench-demo)

file-demo: qpsk-file-demo
file-rx: qpsk-file-rx
file-tx: qpsk-file-tx
video-rx: qpsk-video-rx
video-tx: qpsk-video-tx
video-demo: qpsk-video-demo
video-bench: qpsk-video-bench

ofdm-demo: ## Run full 2-board OFDM OTA suite (bench+file+720p)
	@$(CLI) ofdm-demo

ofdm-bench: ## Run multi-rate (6..36 Mbps) OFDM OTA benchmark
	@$(CLI) ofdm-bench

ofdm-file: ## Run >=256 KB SHA-256 OFDM file transfer
	@$(CLI) ofdm-file

ofdm-video-rx: ## Run 720p MJPEG OFDM RX GUI
	@$(CLI) ofdm-video-rx

ofdm-video-tx: ## Run 720p MJPEG OFDM TX
	@$(CLI) ofdm-video-tx

ofdm-video-headless: ## Run 720p MJPEG OFDM headless benchmark
	@$(CLI) ofdm-video-headless

ofdm-video-record: ## Record dual TX/RX 720p OFDM GUI demo
	@$(CLI) ofdm-video-record

waveform-basic: ## Run OOK/AM/NBFM/2-FSK waveform-lab demos
	@$(CLI) waveform basic

waveform-mod: ## Run BPSK/QPSK/8-PSK/16-QAM burst benchmark
	@$(CLI) waveform mod-bench

waveform-ofdm: ## Run time-scaled 802.11a OFDM over RF
	@$(CLI) waveform ofdm

sim: ## Run Octave 802.11a/g loopback regression (12/12 gates)
	@$(CLI) sim

sim-all: ## Run all Octave PHY tests and evidence plots
	@$(CLI) sim all

sim-e2e: ## Run Octave end-to-end image transfer simulation
	@$(CLI) sim e2e

sim-gui: ## Launch interactive Octave GUI in sim/octave/
	@$(CLI) sim gui

refdec: ## Run Python 7/7 openofdm golden-capture decoder
	@$(CLI) refdec

app: ## Build legacy C99 IMG1/VID1 apps
	@$(CLI) app build

app-test: ## Run legacy C99 IMG1 + VID1 localhost loopback tests
	@$(CLI) app test-img
	@$(CLI) app test-vid

test-unit: ## Run offline unit tests (QPSK, OVID+GF256, bench-env, sdcard, cimg)
	@bash -c 'set -euo pipefail; \
		for s in tests/cimg/test_*.sh tests/sdcard/test_*.sh; do \
			if [[ -e "$$s" ]]; then bash "$$s"; fi; \
		done; \
		python3 -m unittest discover -s tests -p "test_*.py" -v'

package-file: ## Build portable file-transfer tarball under dist/
	@$(CLI) package file

package-video: ## Build portable live-video tarball under dist/
	@$(CLI) package video

package-full: ## Build full SD/firmware/host/evidence bundle under output/
	@$(CLI) package full

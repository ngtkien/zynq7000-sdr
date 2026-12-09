.DEFAULT_GOAL := help

CLI := ./ofdm-link

.PHONY: help doctor doctor-offline config \
	qpsk-file-rx qpsk-file-tx \
	qpsk-video-rx qpsk-video-tx \
	file-rx file-tx \
	video-rx video-tx \
	ofdm-bench ofdm-file-rx ofdm-file-tx \
	ofdm-video-rx ofdm-video-tx \
	ofdm-lr-video-rx ofdm-lr-video-tx \
	waveform-basic waveform-mod waveform-ofdm \
	sim sim-all sim-e2e sim-gui refdec \
	app app-test test-unit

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

qpsk-file-rx: ## Run QPSK file-transfer RX only
	@$(CLI) qpsk-file-rx

qpsk-file-tx: ## Run QPSK file-transfer TX only
	@$(CLI) qpsk-file-tx

qpsk-video-rx: ## Run QPSK live-video RX only (start before TX)
	@$(CLI) qpsk-video-rx

qpsk-video-tx: ## Run QPSK live-video TX only (30s MP4 loop)
	@$(CLI) qpsk-video-tx

file-rx: qpsk-file-rx
file-tx: qpsk-file-tx
video-rx: qpsk-video-rx
video-tx: qpsk-video-tx

ofdm-bench: ## Run multi-rate (6..36 Mbps) OFDM OTA benchmark
	@$(CLI) ofdm-bench

ofdm-file-rx: ## Run >=256 KB SHA-256 OFDM file-transfer RX (start before TX)
	@$(CLI) ofdm-file-rx

ofdm-file-tx: ## Run >=256 KB SHA-256 OFDM file-transfer TX
	@$(CLI) ofdm-file-tx

ofdm-video-rx: ## Run 720p MJPEG OFDM RX GUI
	@$(CLI) ofdm-video-rx

ofdm-video-tx: ## Run 720p MJPEG OFDM TX
	@$(CLI) ofdm-video-tx

ofdm-lr-video-rx: ## Run 1 km H.264/H.265 1x2 MRC RX GUI
	@$(CLI) ofdm-lr-video-rx

ofdm-lr-video-tx: ## Run 1 km H.264/H.265 1x2 MRC TX GUI
	@$(CLI) ofdm-lr-video-tx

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

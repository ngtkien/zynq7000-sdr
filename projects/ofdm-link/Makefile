.DEFAULT_GOAL := help

CLI := ./ofdm-link

.PHONY: help doctor doctor-offline config \
	file-demo file-rx file-tx \
	video-rx video-tx video-demo \
	waveform-basic waveform-mod waveform-ofdm \
	sim sim-all sim-e2e sim-gui refdec \
	app app-test \
	package-file package-video package-full

help: ## Show available targets
	@echo "ofdm-link targets (wraps $(CLI)):"
	@grep -E '^[a-zA-Z0-9_-]+:.*?## ' $(MAKEFILE_LIST) | \
		awk -F ':.*?## ' '{printf "  %-16s %s\n", $$1, $$2}'

doctor: ## Check host deps, assets, and PlutoSky boards
	@$(CLI) doctor

doctor-offline: ## Check host deps and assets without probing boards
	@$(CLI) doctor --offline

config: ## Show resolved configuration (bench.env + env overrides)
	@$(CLI) config

file-demo: ## Run QPSK file-transfer RX + TX on this PC
	@$(CLI) file-demo

file-rx: ## Run QPSK file-transfer RX only
	@$(CLI) file-rx

file-tx: ## Run QPSK file-transfer TX only
	@$(CLI) file-tx

video-rx: ## Run QPSK live-video RX only (start before TX)
	@$(CLI) video-rx

video-tx: ## Run QPSK live-video TX only (30s MP4 loop)
	@$(CLI) video-tx

video-demo: ## Run QPSK live-video RX + TX on this PC
	@$(CLI) video-demo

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

package-file: ## Build portable file-transfer tarball under dist/
	@$(CLI) package file

package-video: ## Build portable live-video tarball under dist/
	@$(CLI) package video

package-full: ## Build full SD/firmware/host/evidence bundle under output/
	@$(CLI) package full

.DEFAULT_GOAL := help

PYTHON ?= python3
SCRIPT := ./pluto_vna_sa.py
PL_HOST ?= 192.168.5.200
PL_CENTER ?= 1e9
PL_FS_IN ?= 61.44e6
PL_DECIM ?= 6

.PHONY: help sa s21 s11 sa-pl pl-peek sim-sa sim-s21 sim-s11 sim-burst tx-gen test

help: ## Show standalone PlutoSky VNA / Spectrum Analyzer targets
	@grep -E '^[a-zA-Z0-9_-]+:.*?## ' $(MAKEFILE_LIST) | \
		awk -F ':.*?## ' '{printf "  %-12s %s\n", $$1, $$2}'

sa: ## Launch Spectrum Analyzer GUI on RX board (.200)
	@$(PYTHON) $(SCRIPT) --board rx --mode sa

s21: ## Launch 2-Port S21 VNA GUI on RX board (.200)
	@$(PYTHON) $(SCRIPT) --board rx --mode s21

s11: ## Launch 1-Port S11 Antenna / Smith Chart VNA GUI on RX board (.200)
	@$(PYTHON) $(SCRIPT) --board rx --mode s11

sa-pl: ## SA GUI using the sa_fft on-chip FFT source (RX board + sa_daemon)
	@$(PYTHON) $(SCRIPT) --board rx --mode sa --source pl \
		--pl-host $(PL_HOST) --center-freq $(PL_CENTER) \
		--pl-fs-in $(PL_FS_IN) --pl-decim $(PL_DECIM)

pl-peek: ## Print a terminal spectrum trace from the sa_fft PL source
	@$(PYTHON) tools/pl_peek.py --host $(PL_HOST) --center $(PL_CENTER) \
		--fs-in $(PL_FS_IN) --decim $(PL_DECIM)

sim-sa: ## Run offline simulated Spectrum Analyzer GUI
	@$(PYTHON) $(SCRIPT) --simulate --mode sa --center-freq 433.92e6 --rx-gain 55

sim-s21: ## Run offline simulated 2-Port S21 VNA GUI
	@$(PYTHON) $(SCRIPT) --simulate --mode s21 --start-freq 400e6 --stop-freq 470e6

sim-s11: ## Run offline simulated 1-Port S11 + Smith Chart VNA GUI
	@$(PYTHON) $(SCRIPT) --simulate --mode s11 --start-freq 400e6 --stop-freq 470e6

sim-burst: ## Offline bursty-OFDM SA demo (13.5% duty @ 40 bursts/s, max-hold + burst monitor)
	@$(PYTHON) $(SCRIPT) --simulate --mode sa --sim-mod ofdm --sim-snr 25 \
		--sim-duty 13.5 --sim-rate 40 --burst-monitor \
		--center-freq 2450e6 --span 4e6 --ch-bw 1.5e6

tx-gen: ## Generate a 1 GHz CW test signal on the TX board (.201, 30 dB atten)
	@$(PYTHON) tools/tx_signal.py --freq 1e9 --mode cw --atten 30

test: ## Run standalone unit and simulation tests
	@$(PYTHON) -m unittest discover -s tests -p "test_*.py" -v

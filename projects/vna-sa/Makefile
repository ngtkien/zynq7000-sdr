.DEFAULT_GOAL := help

PYTHON ?= python3
SCRIPT := ./pluto_vna_sa.py

.PHONY: help sa s21 s11 sim-sa sim-s21 sim-s11 test

help: ## Show standalone PlutoSky VNA / Spectrum Analyzer targets
	@grep -E '^[a-zA-Z0-9_-]+:.*?## ' $(MAKEFILE_LIST) | \
		awk -F ':.*?## ' '{printf "  %-12s %s\n", $$1, $$2}'

sa: ## Launch Spectrum Analyzer GUI on RX board (.200)
	@$(PYTHON) $(SCRIPT) --board rx --mode sa

s21: ## Launch 2-Port S21 VNA GUI on RX board (.200)
	@$(PYTHON) $(SCRIPT) --board rx --mode s21

s11: ## Launch 1-Port S11 Antenna / Smith Chart VNA GUI on RX board (.200)
	@$(PYTHON) $(SCRIPT) --board rx --mode s11

sim-sa: ## Run offline simulated Spectrum Analyzer GUI
	@$(PYTHON) $(SCRIPT) --simulate --mode sa --center-freq 433.92e6 --rx-gain 55

sim-s21: ## Run offline simulated 2-Port S21 VNA GUI
	@$(PYTHON) $(SCRIPT) --simulate --mode s21 --start-freq 400e6 --stop-freq 470e6

sim-s11: ## Run offline simulated 1-Port S11 + Smith Chart VNA GUI
	@$(PYTHON) $(SCRIPT) --simulate --mode s11 --start-freq 400e6 --stop-freq 470e6

test: ## Run standalone unit and simulation tests
	@$(PYTHON) -m unittest discover -s tests -p "test_*.py" -v

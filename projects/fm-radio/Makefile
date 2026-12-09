.DEFAULT_GOAL := help

PYTHON ?= python3
RX_URI ?= ip:192.168.5.200
TX_URI ?= ip:192.168.5.201

.PHONY: help rx tx sim-rx sim-rx-headless sim-tx test

help: ## Show standalone FM Radio targets (strictly split TX / RX)
	@grep -E '^[a-zA-Z0-9_-]+:.*?## ' $(MAKEFILE_LIST) | \
		awk -F ':.*?## ' '{printf "  %-18s %s\n", $$1, $$2}'

rx: ## Launch FM Radio RX GUI (.200 default)
	@$(PYTHON) RX/fm_rx.py --rx-uri "$(RX_URI)"

tx: ## Launch FM Radio TX GUI (.201 default)
	@$(PYTHON) TX/fm_tx.py --tx-uri "$(TX_URI)"

sim-rx: ## Run calibrated offline -80 dBm FM RX GUI simulator
	@$(PYTHON) RX/fm_rx.py --simulate-dbm -80.0 --no-local-audio

sim-rx-headless: ## Run calibrated offline -80 dBm FM RX CLI measurement (3 s)
	@$(PYTHON) RX/fm_rx.py --simulate-dbm -80.0 --headless --duration 3 --no-local-audio

sim-tx: ## Run dry-run FM TX GUI generator
	@$(PYTHON) TX/fm_tx.py --dry-run --source demo

test: ## Run standalone FM Radio unit and simulation tests
	@$(PYTHON) -m unittest discover -s tests -p "test_*.py" -v

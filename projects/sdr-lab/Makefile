.PHONY: help nodes status test clean

help:
	@echo "sdr-lab — Unified 4-board role manager (2x PlutoSky 7020 + 2x ZedBoard)"
	@echo "  make nodes   — list configured 4-board lab inventory"
	@echo "  make status  — probe hardware + active FPGA/AD9361 state on all nodes"
	@echo "  make test    — run offline firmware mock-sysroot & multi-board lab tests"

nodes:
	python3 sdr_lab.py nodes

status:
	python3 sdr_lab.py status

test:
	python3 -m unittest discover -s tests -v

clean:
	rm -rf __pycache__ tests/__pycache__ .pytest_cache

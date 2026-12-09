CROSS_COMPILE ?=
ifeq ($(origin CC),default)
CC := $(CROSS_COMPILE)gcc
endif

CFLAGS ?= -O2
ALL_CFLAGS := -std=c99 -Wall -Wextra -Werror $(CFLAGS)

TARGETS := pluto_ofdm_rx_daemon pluto_ofdm_tx_daemon
HDRS := ofdm_standalone_common.h

.PHONY: all clean test

all: $(TARGETS)

pluto_ofdm_rx_daemon: pluto_ofdm_rx_daemon.c $(HDRS)
	$(CC) $(ALL_CFLAGS) -o $@ $< -lm

pluto_ofdm_tx_daemon: pluto_ofdm_tx_daemon.c $(HDRS)
	$(CC) $(ALL_CFLAGS) -o $@ $<

test:
	nice -n 15 python3 test_standalone_daemon.py

clean:
	rm -f $(TARGETS) *.o

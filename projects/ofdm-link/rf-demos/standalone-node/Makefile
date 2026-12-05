CROSS_COMPILE ?=
ifeq ($(origin CC),default)
CC := $(CROSS_COMPILE)gcc
endif

CFLAGS ?= -O2
ALL_CFLAGS := -std=c99 -Wall -Wextra -Werror $(CFLAGS)

TARGET := pluto_ofdm_rx_daemon
SRC := pluto_ofdm_rx_daemon.c

.PHONY: all clean test

all: $(TARGET)

$(TARGET): $(SRC)
	$(CC) $(ALL_CFLAGS) -o $@ $<

test:
	nice -n 15 python3 test_standalone_daemon.py

clean:
	rm -f $(TARGET) *.o

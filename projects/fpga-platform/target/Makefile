# sa_daemon build. Cross-compile with:
#   make CC=arm-linux-gnueabihf-gcc
CC ?= gcc
CFLAGS ?= -O2 -Wall -Wextra
LDLIBS ?= -lm

all: sa_daemon

sa_daemon: sa_daemon.c
	$(CC) $(CFLAGS) $(LDFLAGS) -o $@ $< $(LDLIBS)

HOSTCC ?= cc
test-snapshot:
	@set -e; test_bin=$$(mktemp); trap 'rm -f "$$test_bin"' EXIT; \
	  $(HOSTCC) -O2 -Wall -Wextra -Werror ../tests/sim/test_sa_snapshot.c -lm -o "$$test_bin"; \
	  "$$test_bin"

clean:
	rm -f sa_daemon

.PHONY: all clean test-snapshot

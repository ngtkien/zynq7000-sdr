CC ?= cc
CFLAGS ?= -O2 -Wall -Wextra -Werror -std=c99 -D_POSIX_C_SOURCE=200809L
LDFLAGS ?=

ifdef CROSS_COMPILE
CC := $(CROSS_COMPILE)gcc
endif

.PHONY: all static clean

all: imgtx imgrx vidtx vidrx

imgtx: imgtx.o sha256.o
	$(CC) $(CFLAGS) -o $@ $^ $(LDFLAGS)

imgrx: imgrx.o sha256.o
	$(CC) $(CFLAGS) -o $@ $^ $(LDFLAGS)

vidtx: vidtx.o crc32.o
	$(CC) $(CFLAGS) -o $@ $^ $(LDFLAGS)

vidrx: vidrx.o crc32.o
	$(CC) $(CFLAGS) -o $@ $^ $(LDFLAGS)

%.o: %.c
	$(CC) $(CFLAGS) -c -o $@ $<

imgtx.o imgrx.o sha256.o: sha256.h
vidtx.o vidrx.o crc32.o: crc32.h

static: LDFLAGS += -static
static: clean all

clean:
	rm -f imgtx imgrx vidtx vidrx *.o

# Builds the two small static helpers that go into the gateway image.
#   make          -> ./qvif ./qlink
#   make strict   -> the same, with -Werror (warnings are errors)
#   make test     -> strict build, then unit/flow tests (needs root, nft, unshare, python3)
#   make clean
# Static linking matters: Tiny Core's userland has no glibc of its own to rely on.
CC     ?= cc
# -Werror is deliberately not in the default flags: a newer compiler that adds a warning
# must not stop anyone from building the image. 'make strict' and 'make test' use it.
CFLAGS ?= -O2 -Wall -Wextra

all: qvif qlink

qvif: qvif.c
	$(CC) $(CFLAGS) -static -o $@ $<

qlink: qlink.c
	$(CC) $(CFLAGS) -static -o $@ $<

strict:
	rm -f qvif qlink
	$(MAKE) all CFLAGS="$(CFLAGS) -Werror"

test: strict
	sh tests/run.sh

clean:
	rm -f qvif qlink ov2.gz initramfs.gz

.PHONY: all strict test clean

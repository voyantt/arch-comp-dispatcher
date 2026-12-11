CC ?= gcc
STRIP ?= strip

# Feature toggles (override via command line or install.sh)
BUILD_X64 ?= 1
BUILD_I386 ?= 1
HAVE_BOX64_RT ?= 1
HAVE_BOX64_STATIC ?= 0
HAVE_BOX32_RT ?= 1
DEFAULT_HOST_NOBANNER ?= 0
DEFAULT_CONTAINER_NOBANNER ?= 1

# Auto-detect QEMU static binaries across Ubuntu/Debian versions
QEMU_X86_64 ?= $(shell if [ -x /usr/bin/qemu-x86_64-static ]; then echo /usr/bin/qemu-x86_64-static; else echo /usr/bin/qemu-x86_64; fi)
QEMU_I386 ?= $(shell if [ -x /usr/bin/qemu-i386-static ]; then echo /usr/bin/qemu-i386-static; else echo /usr/bin/qemu-i386; fi)
HOST_BOX64 ?= $(shell if [ -x /usr/local/bin/box64 ]; then echo /usr/local/bin/box64; elif [ -x /usr/bin/box64 ]; then echo /usr/bin/box64; else echo /usr/local/bin/box64; fi)

BOX64_STATIC ?= /usr/local/lib/box64-static
BOX64_RT_DIR ?= /usr/local/lib/box64-rt
PREFIX ?= /usr/local
BINFMT_DIR ?= /etc/binfmt.d

COMMON_CFLAGS := -O2 -Wall -Wextra -static \
	-DHOST_BOX64_PATH=\"$(HOST_BOX64)\" \
	-DDEFAULT_HOST_NOBANNER=$(DEFAULT_HOST_NOBANNER) \
	-DDEFAULT_CONTAINER_NOBANNER=$(DEFAULT_CONTAINER_NOBANNER)

X64_CFLAGS := $(COMMON_CFLAGS) \
	-DHAVE_BOX64_RT=$(HAVE_BOX64_RT) \
	-DHAVE_BOX64_STATIC=$(HAVE_BOX64_STATIC) \
	-DBOX64_RT_HOST_DIR=\"$(BOX64_RT_DIR)\" \
	-DBOX64_STATIC_PATH=\"$(BOX64_STATIC)\" \
	-DQEMU_X86_64_PATH=\"$(QEMU_X86_64)\"

I386_CFLAGS := $(COMMON_CFLAGS) \
	-DHAVE_BOX32_RT=$(HAVE_BOX32_RT) \
	-DBOX64_RT_HOST_DIR=\"$(BOX64_RT_DIR)\" \
	-DQEMU_I386_PATH=\"$(QEMU_I386)\"

TARGETS :=
ifeq ($(BUILD_X64),1)
TARGETS += build/acd-x86_64
endif
ifeq ($(BUILD_I386),1)
TARGETS += build/acd-i386
endif

.PHONY: all rt install clean

all: $(TARGETS)

build:
	mkdir -p build

rt: src/box64-shim.c
	bash ./scripts/prepare-box64-rt.sh "$(HOST_BOX64)" "$(BOX64_RT_DIR)"

build/acd-x86_64: src/acd-x86_64.c src/dispatch_common.h src/box64_rt.h | build
	$(CC) $(X64_CFLAGS) -o $@ src/acd-x86_64.c
	$(STRIP) $@

build/acd-i386: src/acd-i386.c src/dispatch_common.h src/box64_rt.h | build
	$(CC) $(I386_CFLAGS) -o $@ src/acd-i386.c
	$(STRIP) $@

install: all
	mkdir -p $(PREFIX)/bin $(BINFMT_DIR)
ifeq ($(BUILD_X64),1)
	install -m 0755 build/acd-x86_64 $(PREFIX)/bin/acd-x86_64.new
	mv -f $(PREFIX)/bin/acd-x86_64.new $(PREFIX)/bin/acd-x86_64
	install -m 0644 binfmt.d/acd-x86_64.conf $(BINFMT_DIR)/acd-x86_64.conf
endif
ifeq ($(BUILD_I386),1)
	install -m 0755 build/acd-i386 $(PREFIX)/bin/acd-i386.new
	mv -f $(PREFIX)/bin/acd-i386.new $(PREFIX)/bin/acd-i386
	install -m 0644 binfmt.d/acd-i386.conf $(BINFMT_DIR)/acd-i386.conf
endif
	@if command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files systemd-binfmt.service >/dev/null 2>&1; then \
		systemctl restart systemd-binfmt; \
	fi

clean:
	rm -rf build

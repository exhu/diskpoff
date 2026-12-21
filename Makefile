# Builds diskpoff-tui with the current commit hash as its version.
# `make`         builds a default binary.
# `make release` makes a size-optimized build without symbols.
# `make small`   also packs relocations (DT_RELR, needs glibc >= 2.36), drops
#                source code locations from panic messages, RUNPATH, build-id
#                and the page-alignment gap. Runtime checks stay enabled.

ODIN ?= odin
SRC_DIR := src
BUILD_DIR := build
BIN := $(BUILD_DIR)/diskpoff-tui
TEST_BIN := $(BUILD_DIR)/diskpoff-test

# 'shared' collection path to look for ovisiotui
SHARED_PATH ?= ..

# --exclude='*' ignores tags, so the result is always a hash
ifndef VERSION
VERSION := $(shell git describe --always --dirty --exclude='*' 2>/dev/null || echo unknown)
endif

COLLECTION_FLAG := -collection:shared="$(SHARED_PATH)"
COMMON_FLAGS := $(COLLECTION_FLAG) -define:VERSION="$(VERSION)"
RELEASE_FLAGS := -o:size -extra-linker-flags:-s
SMALL_FLAGS := -o:size -no-rpath -source-code-locations:none \
	-extra-linker-flags:"-s -Wl,-z,pack-relative-relocs -Wl,--build-id=none -Wl,-z,noseparate-code"

.PHONY: all build release small test clean help

all: build

build:
	@mkdir -p $(BUILD_DIR)
	$(ODIN) build $(SRC_DIR) -out:$(BIN) $(COMMON_FLAGS)
	@echo "Built $(BIN) ($(VERSION))"

release:
	@mkdir -p $(BUILD_DIR)
	$(ODIN) build $(SRC_DIR) -out:$(BIN) $(COMMON_FLAGS) $(RELEASE_FLAGS)
	@echo "Built $(BIN) ($(VERSION))"

small:
	@mkdir -p $(BUILD_DIR)
	$(ODIN) build $(SRC_DIR) -out:$(BIN) $(COMMON_FLAGS) $(SMALL_FLAGS)
	@echo "Built $(BIN) ($(VERSION))"

test:
	@mkdir -p $(BUILD_DIR)
	$(ODIN) test $(SRC_DIR) -out:$(TEST_BIN) $(COLLECTION_FLAG)

clean:
	rm -rf $(BUILD_DIR)

help:
	@echo "Targets:"
	@echo "  build    Build $(BIN) (default)"
	@echo "  release  Size-optimized build without symbols"
	@echo "  small    Smallest build (DT_RELR, needs glibc >= 2.36)"
	@echo "  test     Run unit tests"
	@echo "  clean    Remove $(BUILD_DIR)/"
	@echo ""
	@echo "Variables:"
	@echo "  SHARED_PATH  Path for 'shared' collection (default: $(SHARED_PATH))"
	@echo "  VERSION      Version string embedded in binary (default: git commit hash)"
	@echo "  ODIN         Odin compiler command (default: $(ODIN))"

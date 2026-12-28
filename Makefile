# Standalone ARM64 iOS dylib build (macOS / Xcode iOS SDK)
# Auto-discovers every src/*.m file (v3.0 library modules + IGRSUBBridge runtime adapter).
# Links strictly against standard Apple iOS system frameworks and libobjc only.
# Never links CydiaSubstrate / ElleKit / any third-party hooking library.

SDK       ?= $(shell xcrun --sdk iphoneos --show-sdk-path 2>/dev/null)
CC        := xcrun --sdk iphoneos clang
MIN_IOS   := 15.0
OUT_DIR   := build
OUT_DYLIB := $(OUT_DIR)/IGReelsJordanSub.dylib
OUT_LIB   := $(OUT_DIR)/libIGReelsJordanSub.a

SRCS := $(sort $(wildcard src/*.m))
OBJS := $(patsubst src/%.m,$(OUT_DIR)/%.o,$(SRCS))

COMMON_FLAGS := \
	-arch arm64 \
	-isysroot $(SDK) \
	-miphoneos-version-min=$(MIN_IOS) \
	-fobjc-arc \
	-fmodules \
	-O2 \
	-fvisibility=hidden \
	-Wall \
	-Wextra \
	-Werror=implicit-function-declaration \
	-Isrc

LDFLAGS := \
	-dynamiclib \
	-install_name @executable_path/IGReelsJordanSub.dylib \
	-framework Foundation \
	-framework UIKit \
	-framework AVFoundation -framework CoreMedia \
	-framework QuartzCore \
	-framework CoreGraphics \
	-lobjc

.PHONY: all dylib static clean check-sdk list-sources

all: dylib

list-sources:
	@echo "Sources: $(SRCS)"

check-sdk:
	@test -n "$(SDK)" || (echo "Error: iOS SDK not found. Run on macOS with Xcode installed." && exit 1)

$(OUT_DIR)/%.o: src/%.m
	@mkdir -p $(OUT_DIR)
	$(CC) $(COMMON_FLAGS) -c $< -o $@

dylib: check-sdk $(OUT_DYLIB)

$(OUT_DYLIB): $(OBJS)
	$(CC) $(COMMON_FLAGS) $(OBJS) $(LDFLAGS) -o $@
	@echo "Built $(OUT_DYLIB) from $(words $(SRCS)) source file(s)."

static: check-sdk $(OUT_LIB)

$(OUT_LIB): $(OBJS)
	ar rcs $@ $(OBJS)
	@echo "Built $(OUT_LIB) from $(words $(SRCS)) source file(s)."

clean:
	rm -rf $(OUT_DIR)

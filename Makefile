SWIFTC ?= swiftc
CLANG ?= clang
SOURCES := $(wildcard Sources/*/*.swift)
INFO := Sources/CLI/Info.plist
FRAMEWORKS := -framework CoreBluetooth -framework AppKit -framework PDFKit
BUILD_DIR ?= build
LZO_PREFIX ?= /opt/homebrew
LZO_CFLAGS := -I$(LZO_PREFIX)/include -I/usr/local/include
# Static linking keeps the CUPS filter and backend out of the Homebrew path;
# macOS sandboxes CUPS child processes and denies /opt/homebrew at dyld time.
LZO_STATIC := $(LZO_PREFIX)/lib/liblzo2.a
TARGET := $(BUILD_DIR)/a285m
LZO_OBJ := $(BUILD_DIR)/lzo_wrapper.o
CUPS_SDK := $(shell xcrun --show-sdk-path)
CUPS_FILTER := $(BUILD_DIR)/rastertoa285m

.PHONY: all cups clean install

all: $(TARGET)

$(LZO_OBJ): Sources/Printing/lzo_wrapper.c
	@mkdir -p $(@D)
	$(CLANG) -O2 $(LZO_CFLAGS) -c $< -o $@

$(TARGET): $(SOURCES) $(INFO) $(LZO_OBJ) $(LZO_STATIC)
	@mkdir -p $(@D)
	$(SWIFTC) $(SWIFTFLAGS) -O $(SOURCES) $(LZO_OBJ) $(LZO_STATIC) -o $(TARGET) $(FRAMEWORKS) \
		-Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker $(INFO)
	codesign -s - --force $(TARGET)

$(CUPS_FILTER): cups/rastertoa285m.c $(LZO_STATIC)
	@mkdir -p $(@D)
	$(CLANG) -O2 -Wall -Wextra -isysroot "$(CUPS_SDK)" \
		$(LZO_CFLAGS) $< -o $@ $(LZO_STATIC) -lcups

cups: $(CUPS_FILTER)

clean:
	rm -rf build

install: $(TARGET)
	install -d /usr/local/bin
	install -m 755 $(TARGET) /usr/local/bin/a285m

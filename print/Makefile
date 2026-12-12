CC = xcrun clang
CFLAGS = -O2 -Wall -Wextra -arch arm64
BUILD = build
FILTER = $(BUILD)/rastertozjs
PPD = $(BUILD)/HP_LaserJet_M1132_USB.ppd
DECODER = $(BUILD)/decode_jbig
SOURCES = src/rastertozjs.c src/jbig.c src/jbig_ar.c
HEADERS = src/jbig.h src/jbig_ar.h src/zjs.h

all: $(FILTER) $(PPD)

$(BUILD):
	mkdir -p $@

$(FILTER): $(SOURCES) $(HEADERS) Makefile | $(BUILD)
	$(CC) $(CFLAGS) $(SOURCES) -lcups -lcupsimage -o $@
	/usr/bin/codesign --force --sign - $@

$(PPD): tools/make_ppd.py | $(BUILD)
	python3 tools/make_ppd.py > $@.tmp
	mv $@.tmp $@

$(DECODER): tools/decode_jbig.c src/jbig.c src/jbig_ar.c src/jbig.h src/jbig_ar.h Makefile | $(BUILD)
	$(CC) $(CFLAGS) -Isrc $(filter %.c,$^) -o $@

check: all $(DECODER)
	test "$$(/usr/bin/lipo -archs $(FILTER))" = arm64
	/usr/bin/codesign --verify --strict $(FILTER)
	/usr/bin/cupstestppd -I filters $(PPD)
	python3 tools/check.py $(FILTER) $(PPD) $(DECODER)

.PHONY: all check

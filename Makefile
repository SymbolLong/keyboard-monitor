SWIFT = xcrun swiftc -module-cache-path build/swift-cache -target arm64-apple-macos15.0
APP = build/KeyboardMonitor.app
BIN = $(APP)/Contents/MacOS/KeyboardMonitor
all: $(BIN)
	/bin/sh scripts/sign.sh "$(APP)"
$(BIN): $(wildcard Sources/*.swift) Info.plist Makefile $(wildcard .bundle-id)
	mkdir -p $(APP)/Contents/MacOS
	cp Info.plist $(APP)/Contents/
	@if test -f .bundle-id; then /usr/bin/plutil -replace CFBundleIdentifier -string "$$(cat .bundle-id)" "$(APP)/Contents/Info.plist"; fi
	$(SWIFT) -Osize -whole-module-optimization Sources/*.swift -o $@
	strip -x $@
test:
	mkdir -p build
	$(SWIFT) -D TESTING Sources/Stats.swift Sources/Drive.swift Tests/main.swift -o build/tests
	build/tests
.PHONY: test all

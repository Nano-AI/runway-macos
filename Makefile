APP_NAME := Runway
VERSION := 0.1.0
ARCH := arm64
APP_BUNDLE := dist/$(APP_NAME).app
ZIP_ARCHIVE := dist/$(APP_NAME)-v$(VERSION)-macos-$(ARCH).zip

.PHONY: help build test app zip install run clean

help:
	@echo "Runway — macOS build targets:"
	@echo "  make build    Build release binary with SwiftPM"
	@echo "  make test     Run full Swift Testing unit test suite"
	@echo "  make app      Build, assemble, lint, and ad-hoc sign dist/Runway.app"
	@echo "  make zip      Package dist/Runway.app into a release zip + SHA-256"
	@echo "  make install  Build dist/Runway.app and install to /Applications/Runway.app"
	@echo "  make run      Build dist/Runway.app and launch it in the menu bar"
	@echo "  make clean    Remove SwiftPM build artifacts and dist/"

build:
	swift build -c release

test:
	swift test

app:
	./Scripts/bundle-app.sh

zip: app
	@rm -f "$(ZIP_ARCHIVE)"
	ditto -c -k --sequesterRsrc --keepParent "$(APP_BUNDLE)" "$(ZIP_ARCHIVE)"
	shasum -a 256 "$(ZIP_ARCHIVE)"

install: app
	rm -rf "/Applications/$(APP_NAME).app"
	cp -R "$(APP_BUNDLE)" "/Applications/$(APP_NAME).app"
	@echo "Installed /Applications/$(APP_NAME).app"

run: app
	open "$(APP_BUNDLE)"

clean:
	swift package clean
	rm -rf dist

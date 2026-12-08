.PHONY: help build test app install uninstall run probe probe-json clean

APP_BUNDLE := dist/FanPulse.app
VERSION := $(shell cat VERSION 2>/dev/null || echo 0.1.0)

help:
	@echo "FanPulse v$(VERSION) — Make targets:"
	@echo "  make test        - Run all Swift unit tests"
	@echo "  make build       - Build debug binaries"
	@echo "  make app         - Build & sign release bundle ($(APP_BUNDLE))"
	@echo "  make install     - Build, sign & install to /Applications/FanPulse.app"
	@echo "  make uninstall   - Quit app, unload helper, remove /Applications/FanPulse.app (PURGE=1 also wipes prefs & logs)"
	@echo "  make run         - Build (if needed) and launch $(APP_BUNDLE)"
	@echo "  make probe       - Run read-only fanpulse-probe CLI"
	@echo "  make probe-json  - Run fanpulse-probe with JSON output"
	@echo "  make clean       - Remove .build and dist directories"

build:
	swift build

test:
	swift test

app:
	./scripts/bundle-app.sh

install:
	./scripts/bundle-app.sh --install

uninstall:
	./scripts/uninstall.sh $(if $(filter 1 true yes,$(PURGE)),--purge,)

run: app
	open "$(APP_BUNDLE)"

probe:
	swift run fanpulse-probe

probe-json:
	swift run fanpulse-probe --json

clean:
	rm -rf .build dist

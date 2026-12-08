# Dev-loop task runner. `make help` for the list.
#
# Device identifier: pass the iPad's devicectl identifier via the
# environment or the command line, e.g. `make ipad IPAD=<identifier>`.
# Find it with `xcrun devicectl list devices`.

IPAD ?=
BUNDLE_ID := com.hidapple.sanzuterm
PROJECT := SanzuTerm.xcodeproj
SCHEME := SanzuTerm
# Fixed derived-data path so artifact locations are predictable.
DERIVED := .build
APP_DEVICE := $(DERIVED)/Build/Products/Debug-iphoneos/SanzuTerm.app
APP_SIM := $(DERIVED)/Build/Products/Debug-iphonesimulator/SanzuTerm.app

.PHONY: help gen check-ipad build-ipad ipad build-sim sim clean

help:
	@echo "make ipad       - build, install, and launch on the iPad (requires IPAD=<id>)"
	@echo "make sim        - build, install, and launch on the booted simulator"
	@echo "make gen        - regenerate SanzuTerm.xcodeproj from project.yml"
	@echo "make build-ipad - device build only"
	@echo "make build-sim  - simulator build only"
	@echo "make clean      - remove the .build directory"

gen:
	nix develop -c xcodegen generate

build-ipad: gen
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) \
	  -destination 'generic/platform=iOS' \
	  -derivedDataPath $(DERIVED) -allowProvisioningUpdates build

check-ipad:
	@test -n "$(IPAD)" || { echo "error: set IPAD=<devicectl identifier> (see: xcrun devicectl list devices)" >&2; exit 1; }

# check-ipad first so a missing IPAD fails before the long build.
ipad: check-ipad build-ipad
	xcrun devicectl device install app --device $(IPAD) $(APP_DEVICE)
	@# Launch fails when the iPad is locked; the install has already
	@# succeeded at that point, so treat launch as best-effort.
	-xcrun devicectl device process launch --device $(IPAD) $(BUNDLE_ID)

build-sim: gen
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) \
	  -destination 'generic/platform=iOS Simulator' \
	  -derivedDataPath $(DERIVED) build

# `booted` targets whichever simulator is currently running.
sim: build-sim
	xcrun simctl install booted $(APP_SIM)
	xcrun simctl terminate booted $(BUNDLE_ID) 2>/dev/null || true
	xcrun simctl launch booted $(BUNDLE_ID)

clean:
	rm -rf $(DERIVED)

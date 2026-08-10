# Dev-loop task runner. `make help` for the list.
#
# Device identifiers: override on the command line when targeting other
# hardware, e.g. `make ipad IPAD=<devicectl-identifier>`.

IPAD ?= 5B248786-C6AE-5261-A2EF-96E277DA3ABD# iPad Air 11-inch (M3)
BUNDLE_ID := com.hidapple.sanzuterm
PROJECT := SanzuTerm.xcodeproj
SCHEME := SanzuTerm
# Fixed derived-data path so artifact locations are predictable.
DERIVED := .build
APP_DEVICE := $(DERIVED)/Build/Products/Debug-iphoneos/SanzuTerm.app
APP_SIM := $(DERIVED)/Build/Products/Debug-iphonesimulator/SanzuTerm.app

.PHONY: help gen build-ipad ipad build-sim sim clean

help:
	@echo "make ipad       - build, install, and launch on the iPad (IPAD=<id> to override)"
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

ipad: build-ipad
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

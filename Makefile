SHELL := /bin/zsh
APP_NAME := LocalShare
VERSION := 1.3.0
BUILD_DIR := build
DIST_DIR := dist
APP_DIR := $(DIST_DIR)/$(APP_NAME).app
CONTENTS := $(APP_DIR)/Contents
MACOS_DIR := $(CONTENTS)/MacOS
RESOURCES_DIR := $(CONTENTS)/Resources
SOURCE := Sources/LocalShare/main.swift
TARGET_MIN := 13.0
MODULE_CACHE := $(abspath $(BUILD_DIR)/module-cache)
SDK_COMPILER_VERSION := 6.3.2.1.2
SWIFT_FLAGS := -swift-version 5 -O -module-cache-path $(MODULE_CACHE) -Xfrontend -interface-compiler-version -Xfrontend $(SDK_COMPILER_VERSION)
CLOUDFLARED_ARM64 ?= $(BUILD_DIR)/cloudflared/arm64/cloudflared
CLOUDFLARED_AMD64 ?= $(BUILD_DIR)/cloudflared/amd64/cloudflared
CLOUDFLARED_ARM64_SHA256 := 0588df58494a6cadd38b9deb6078908a5054063c80784d92fdb8d4a5f3de1c67
CLOUDFLARED_AMD64_SHA256 := a5afb0ba3da859da47bebc9a918d5b196bf7e4aec23589419b46356731bcc75f
SIGN_IDENTITY ?= -
NOTARY_PROFILE ?=

ifeq ($(SIGN_IDENTITY),-)
CODESIGN_OPTIONS :=
else
CODESIGN_OPTIONS := --options runtime --timestamp
endif

.PHONY: all fetch-cloudflared verify-cloudflared app test dmg notarize clean

all: app

fetch-cloudflared:
	./scripts/fetch-cloudflared.sh $(BUILD_DIR)/cloudflared

verify-cloudflared:
	@test -x "$(CLOUDFLARED_ARM64)" || (echo "Missing ARM64 cloudflared; run 'make fetch-cloudflared'" >&2; exit 1)
	@test -x "$(CLOUDFLARED_AMD64)" || (echo "Missing Intel cloudflared; run 'make fetch-cloudflared'" >&2; exit 1)
	@print -r -- "$(CLOUDFLARED_ARM64_SHA256)  $(CLOUDFLARED_ARM64)" | shasum -a 256 -c -
	@print -r -- "$(CLOUDFLARED_AMD64_SHA256)  $(CLOUDFLARED_AMD64)" | shasum -a 256 -c -

$(BUILD_DIR):
	mkdir -p $(BUILD_DIR)

$(DIST_DIR):
	mkdir -p $(DIST_DIR)

$(BUILD_DIR)/LocalShare-arm64: $(SOURCE) | $(BUILD_DIR)
	mkdir -p $(MODULE_CACHE)
	CLANG_MODULE_CACHE_PATH=$(MODULE_CACHE) SWIFT_MODULECACHE_PATH=$(MODULE_CACHE) swiftc $(SWIFT_FLAGS) -target arm64-apple-macosx$(TARGET_MIN) -framework AppKit -framework Network $(SOURCE) -o $@

$(BUILD_DIR)/LocalShare-x86_64: $(SOURCE) | $(BUILD_DIR)
	mkdir -p $(MODULE_CACHE)
	CLANG_MODULE_CACHE_PATH=$(MODULE_CACHE) SWIFT_MODULECACHE_PATH=$(MODULE_CACHE) swiftc $(SWIFT_FLAGS) -target x86_64-apple-macosx$(TARGET_MIN) -framework AppKit -framework Network $(SOURCE) -o $@

$(BUILD_DIR)/LocalShare: $(BUILD_DIR)/LocalShare-arm64 $(BUILD_DIR)/LocalShare-x86_64
	lipo -create $^ -output $@

$(BUILD_DIR)/render-icon: scripts/render-icon.m | $(BUILD_DIR)
	clang -fobjc-arc -framework AppKit scripts/render-icon.m -o $@

$(BUILD_DIR)/pack-icns: scripts/pack-icns.c | $(BUILD_DIR)
	clang -O2 scripts/pack-icns.c -o $@

$(BUILD_DIR)/AppIcon.icns: $(BUILD_DIR)/render-icon $(BUILD_DIR)/pack-icns | $(BUILD_DIR)
	rm -rf $(BUILD_DIR)/AppIcon.iconset
	mkdir -p $(BUILD_DIR)/AppIcon.iconset
	$(BUILD_DIR)/render-icon $(BUILD_DIR)/AppIcon-1024.png
	for size in 16 32 128 256 512; do \
		sips -s format png -z $$size $$size $(BUILD_DIR)/AppIcon-1024.png --out $(BUILD_DIR)/AppIcon.iconset/icon_$${size}x$${size}.png >/dev/null; \
		double=$$((size * 2)); \
		sips -s format png -z $$double $$double $(BUILD_DIR)/AppIcon-1024.png --out $(BUILD_DIR)/AppIcon.iconset/icon_$${size}x$${size}@2x.png >/dev/null; \
	done
	$(BUILD_DIR)/pack-icns $(BUILD_DIR)/AppIcon.iconset $@

app: $(BUILD_DIR)/LocalShare $(BUILD_DIR)/AppIcon.icns verify-cloudflared | $(DIST_DIR)
	rm -rf $(APP_DIR)
	mkdir -p $(MACOS_DIR) $(RESOURCES_DIR)
	cp $(BUILD_DIR)/LocalShare $(MACOS_DIR)/LocalShare
	cp Info.plist $(CONTENTS)/Info.plist
	cp $(BUILD_DIR)/AppIcon.icns $(RESOURCES_DIR)/AppIcon.icns
	cp README.md LICENSE PRIVACY.md PrivacyInfo.xcprivacy THIRD_PARTY_NOTICES.md $(RESOURCES_DIR)/
	cp -R THIRD_PARTY_LICENSES $(RESOURCES_DIR)/
	lipo -create "$(CLOUDFLARED_ARM64)" "$(CLOUDFLARED_AMD64)" -output $(RESOURCES_DIR)/cloudflared
	chmod +x $(MACOS_DIR)/LocalShare $(RESOURCES_DIR)/cloudflared
	codesign --force --sign "$(SIGN_IDENTITY)" $(CODESIGN_OPTIONS) $(RESOURCES_DIR)/cloudflared
	codesign --force --sign "$(SIGN_IDENTITY)" $(CODESIGN_OPTIONS) $(APP_DIR)
	@echo "Built $(APP_DIR)"

test: app
	./scripts/smoke-test.sh $(APP_DIR)

dmg: test
	rm -rf $(BUILD_DIR)/dmg-root
	mkdir -p $(BUILD_DIR)/dmg-root
	cp -R $(APP_DIR) $(BUILD_DIR)/dmg-root/
	ln -s /Applications $(BUILD_DIR)/dmg-root/Applications
	cp README.md $(BUILD_DIR)/dmg-root/使用說明.md
	rm -f $(DIST_DIR)/$(APP_NAME)-$(VERSION)-macOS.dmg
	hdiutil create -volname "LocalShare $(VERSION)" -srcfolder $(BUILD_DIR)/dmg-root -size 200m -ov -format UDZO $(DIST_DIR)/$(APP_NAME)-$(VERSION)-macOS.dmg
	cd $(DIST_DIR) && shasum -a 256 $(APP_NAME)-$(VERSION)-macOS.dmg > $(APP_NAME)-$(VERSION)-macOS.dmg.sha256
	@echo "Built $(DIST_DIR)/$(APP_NAME)-$(VERSION)-macOS.dmg"

notarize: dmg
	@test "$(SIGN_IDENTITY)" != "-" || (echo "Set SIGN_IDENTITY to a Developer ID Application certificate" >&2; exit 1)
	@test -n "$(NOTARY_PROFILE)" || (echo "Set NOTARY_PROFILE to a notarytool keychain profile" >&2; exit 1)
	codesign --force --sign "$(SIGN_IDENTITY)" --timestamp $(DIST_DIR)/$(APP_NAME)-$(VERSION)-macOS.dmg
	xcrun notarytool submit $(DIST_DIR)/$(APP_NAME)-$(VERSION)-macOS.dmg --keychain-profile "$(NOTARY_PROFILE)" --wait
	xcrun stapler staple $(DIST_DIR)/$(APP_NAME)-$(VERSION)-macOS.dmg
	xcrun stapler validate $(DIST_DIR)/$(APP_NAME)-$(VERSION)-macOS.dmg

clean:
	rm -rf $(BUILD_DIR) $(DIST_DIR)

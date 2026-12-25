PACKAGE_PATH := src/core
SIGN_IDENTITY ?= -

.PHONY: test build-cli install-cli sync-config check-config

sync-config:
	python3 scripts/sync-service-config.py

check-config:
	python3 scripts/sync-service-config.py --check

test:
	swift test --package-path $(PACKAGE_PATH)

build-cli:
	swift build -c release --package-path $(PACKAGE_PATH) --product quillore -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker $(PACKAGE_PATH)/Sources/QuilloreCLI/Info.plist

install-cli: build-cli
	mkdir -p $(HOME)/.local/bin
	cp "$$(swift build -c release --package-path $(PACKAGE_PATH) --product quillore --show-bin-path)/quillore" $(HOME)/.local/bin/quillore
	codesign --force --sign "$(SIGN_IDENTITY)" -i com.nullskymc.quillore.cli $(HOME)/.local/bin/quillore

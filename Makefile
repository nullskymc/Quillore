PACKAGE_PATH := Packages/QuilloreCore

.PHONY: test build-cli install-cli

test:
	swift test --package-path $(PACKAGE_PATH)

build-cli:
	swift build -c release --package-path $(PACKAGE_PATH) --product quillore

install-cli: build-cli
	mkdir -p $(HOME)/.local/bin
	cp "$$(swift build -c release --package-path $(PACKAGE_PATH) --product quillore --show-bin-path)/quillore" $(HOME)/.local/bin/quillore

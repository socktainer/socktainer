# Copyright © 2025 Florent Benoit. All rights reserved.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#   https://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

BUILD_CONFIGURATION ?= debug

SWIFT := "swift"
DESTDIR ?= /usr/local/
ROOT_DIR := $(shell git rev-parse --show-toplevel)

MACOS_VERSION := $(shell sw_vers -productVersion)
MACOS_MAJOR := $(shell echo $(MACOS_VERSION) | cut -d. -f1)
# Build information - only shows real version if exactly on a tagged commit
export BUILD_VERSION := $(shell git describe --tags --exact-match HEAD 2>/dev/null || echo "0.0.0-dev")
export BUILD_GIT_COMMIT := $(shell git rev-parse --short HEAD 2>/dev/null || echo "unknown")
export BUILD_TIME := $(shell date -u +"%Y-%m-%dT%H:%M:%SZ")
# Build information - docker engine API versions
export DOCKER_ENGINE_API_MIN_VERSION := 1.32
export DOCKER_ENGINE_API_MAX_VERSION := 1.51

SUDO ?= sudo
.DEFAULT_GOAL := all

.PHONY: all
all: socktainer

.PHONY: build
build:
	@echo Building socktainer binary...
	@$(SWIFT) build -c $(BUILD_CONFIGURATION)

.PHONY: socktainer
socktainer: build 

.PHONY: release
release: BUILD_CONFIGURATION = release
release: all
	@echo Extracting dSYM and stripping socktainer binary...
	@BIN="$$($(SWIFT) build -c release --show-bin-path)/socktainer"; \
		dsymutil "$$BIN" -o "$$BIN.dSYM" && strip "$$BIN"

.PHONY: version
version:
	@echo "Version: $(BUILD_VERSION)"
	@echo "Commit: $(BUILD_GIT_COMMIT)"
	@echo "Build Time: $(BUILD_TIME)"
	@echo "Docker Engine API Min version: $(DOCKER_ENGINE_API_MIN_VERSION)"
	@echo "Docker Engine API Max version: $(DOCKER_ENGINE_API_MAX_VERSION)"

.PHONY: help
help:
	@echo "Available targets:"
	@echo "  all              - Build socktainer (default)"
	@echo "  build            - Build in debug mode"
	@echo "  release          - Build in release mode"
	@echo "  test             - Run tests"
	@echo "  fmt              - Format source code"
	@echo "  tck              - Check the Docker API of a running socktainer, endpoint by endpoint"
	@echo "  tck-reference    - Run the same checks against a real dockerd (REFERENCE=unix://...)"
	@echo "  tck-report       - Build and open the TCK report page"
	@echo "  clean            - Clean build artifacts"
	@echo "  version          - Show version information"
	@echo "  installer        - Build unsigned macOS .pkg installer"
	@echo "  installer-signed - Build signed macOS .pkg installer"
	@echo "  installer-notarized - Build signed and notarized .pkg installer"
	@echo "  installer-help   - Show detailed installer help"
	@echo "  help             - Show this help message"

.PHONY: test
test: lint-pipes
	@$(if $(TEST_TIME_LIMIT),bash scripts/test-with-time-limit.sh) $(SWIFT) test -c $(BUILD_CONFIGURATION)

# TCK: black-box checks of every Docker API endpoint against a running daemon.
#   make tck                                   checks socktainer ($$DOCKER_HOST or ~/.socktainer/container.sock)
#   make tck TCK_FILTER=ContainersTCK          runs a subset (not added to the history)
#   make tck-reference REFERENCE=unix://$$HOME/.colima/default/docker.sock
#                                              same checks against a real dockerd, for comparison
#   make tck-report                            builds and opens the report page
TCK_OUT ?= $(ROOT_DIR)/.build/tck
TCK_TARGET ?= socktainer
TCK_FILTER ?= socktainerTCK

.PHONY: tck
tck:
	@SOCKTAINER_TCK=1 TCK_OUT="$(TCK_OUT)" TCK_TARGET=$(TCK_TARGET) $(if $(filter-out socktainerTCK,$(TCK_FILTER)),TCK_PARTIAL=1) \
		$(SWIFT) test -c $(BUILD_CONFIGURATION) --filter "$(TCK_FILTER)" $(TCK_ARGS)

.PHONY: tck-reference
tck-reference:
	@test -n "$(REFERENCE)" || { echo "usage: make tck-reference REFERENCE=unix:///path/to/docker.sock"; exit 1; }
	@DOCKER_HOST="$(REFERENCE)" $(MAKE) tck TCK_TARGET=reference

.PHONY: tck-report
tck-report:
	@test -f "$(TCK_OUT)/socktainer.jsonl" || { echo "no results yet: run 'make tck' first"; exit 1; }
	@cp tck/report.html "$(TCK_OUT)/report.html"
	@{ printf 'window.TCK = {catalog: '; cat tck/docker-api.json; printf ', runs: {'; \
		for f in socktainer reference; do \
			[ -f "$(TCK_OUT)/$$f.jsonl" ] && { printf '"%s": [' $$f; sed 's/$$/,/' "$(TCK_OUT)/$$f.jsonl"; printf '],'; }; \
		done; \
		printf '}, history: ['; [ -f "$(TCK_OUT)/history.jsonl" ] && sed 's/$$/,/' "$(TCK_OUT)/history.jsonl"; printf ']};\n'; \
	} > "$(TCK_OUT)/data.js"
	@echo "Report: $(TCK_OUT)/report.html"
	@$(if $(NO_OPEN),true,open "$(TCK_OUT)/report.html")

# Prevent Foundation's Pipe() from being used when passing fds to Apple Container
# APIs (createProcess/bootstrap). Apple closes those fds immediately after duping
# them into the container, causing Pipe.deinit to double-close a reused fd and
# corrupt NIO's fd table (writev/kevent EBADF crash). Use StdioPipes instead.
.PHONY: lint-pipes
lint-pipes:
	@bash scripts/lint-pipes.sh

.PHONY: fmt
fmt:	swift-fmt

.PHONY: swift-fmt
SWIFT_SRC = $(shell find . -type f -name '*.swift' -not -path "*/.*" -not -path "*.pb.swift" -not -path "*.grpc.swift" -not -path "*/checkouts/*")
swift-fmt:
	@echo Applying the standard code formatting...
	@$(SWIFT) format --recursive --configuration .swift-format -i $(SWIFT_SRC)

# Installer targets - delegated to pkginstaller subdirectory
.PHONY: installer
installer: release
	@$(MAKE) -C pkginstaller BUILD_VERSION="$(BUILD_VERSION)" pkginstaller

.PHONY: installer-signed
installer-signed: release
	@$(MAKE) -C pkginstaller BUILD_VERSION="$(BUILD_VERSION)" installer-signed

.PHONY: installer-notarized
installer-notarized: 
	@$(MAKE) -C pkginstaller BUILD_VERSION="$(BUILD_VERSION)" installer-notarized

.PHONY: installer-help
installer-help:
	@$(MAKE) -C pkginstaller help

.PHONY: installer-clean
installer-clean:
	@$(MAKE) -C pkginstaller clean

.PHONY: clean
clean: installer-clean
	@echo Cleaning the build files...
	@rm -rf bin/ libexec/
	@$(SWIFT) package clean

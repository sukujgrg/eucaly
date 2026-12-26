.DEFAULT_GOAL := help
.PHONY: help build dmg test test-integrations test-network-architecture test-codex-agents test-ndi-stress test-ndi-diagnostics test-release clean release release-check release-notarize release-publish

NOTARY_PROFILE ?= eucalyNotary
NOTES_FILE ?=
NDI_STRESS_SECONDS ?= 900
NDI_DIAGNOSTIC_SECONDS ?= 600
# Optional notes must be outside the checkout, e.g. /tmp/eucaly-notes.md.

help:
	@printf '%s\n' \
	  'make build             Build an Apple Silicon app into ~/Applications' \
	  'make dmg               Package ~/Applications/eucaly.app into build/eucaly.dmg' \
	  'make release           Validate, sign, notarize, tag, and publish from this Mac' \
	  'make release-check     Check source, destination, and CI only' \
	  'make release-notarize  Produce signed local artifacts without publishing' \
	  'make release-publish   Publish saved artifacts without building or notarizing' \
	  'make test              Run app and release regression tests' \
	  'make test-integrations Run JS SDK and Companion module tests' \
	  'make test-network-architecture  Check shared network and SDK ownership' \
	  'make test-codex-agents  Validate project agent configuration and references' \
	  'make test-ndi-stress   Run the opt-in 15-minute real-SDK NDI stress test' \
	  'make test-ndi-diagnostics  Publish steady video/audio for a remote receiver check' \
	  'make clean             Remove build caches; preserve saved releases'

clean:
	python3 scripts/release.py --clean

build:
	./scripts/build.sh

dmg:
	python3 scripts/create-dmg.py --app "$(HOME)/Applications/eucaly.app" --output build/eucaly.dmg --volname eucaly

ifneq ($(filter release release-check release-notarize release-publish,$(MAKECMDGOALS)),)
ifneq ($(strip $(VERSION)$(TAG)$(BUILD_NUMBER)$(SKIP_VERSION_FILE_CHECK)$(GH_REPO)$(TEAM_ID)$(SIGNING_IDENTITY)),)
$(error Release settings are derived automatically. Edit VERSION, commit and merge or push to main, then run make release without VERSION, TAG, BUILD_NUMBER, SKIP_VERSION_FILE_CHECK, GH_REPO, TEAM_ID or SIGNING_IDENTITY overrides)
endif
endif

release:
	python3 scripts/release.py --notary-profile "$(NOTARY_PROFILE)" $(if $(NOTES_FILE),--notes "$(NOTES_FILE)")

release-check:
	python3 scripts/release.py --check

release-notarize:
	python3 scripts/release.py --notary-profile "$(NOTARY_PROFILE)" --no-publish

release-publish:
	python3 scripts/release.py --publish-only $(if $(NOTES_FILE),--notes "$(NOTES_FILE)")

test-release:
	python3 scripts/test-update-feed.py
	python3 scripts/test-release-workflow.py

test-integrations:
	test -d Integrations/eucaly-control-client/node_modules || npm --prefix Integrations/eucaly-control-client ci
	npm --prefix Integrations/eucaly-control-client test
	test -d Integrations/companion-module-eucaly/node_modules || npm --prefix Integrations/companion-module-eucaly ci
	npm --prefix Integrations/companion-module-eucaly test

test: test-release test-network-architecture
	xcodebuild -project eucaly.xcodeproj -scheme eucaly \
		-destination 'platform=macOS' -configuration Debug \
		-derivedDataPath build/DerivedData test \
		CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" DEVELOPMENT_TEAM=""

test-codex-agents:
	python3 scripts/test-codex-agents.py
	python3 scripts/check-agent-contracts.py

test-network-architecture:
	python3 scripts/test-network-architecture.py

test-ndi-stress:
	python3 scripts/test-ndi-stress.py --seconds "$(NDI_STRESS_SECONDS)"

test-ndi-diagnostics:
	python3 scripts/test-ndi-stress.py --mode steady --seconds "$(NDI_DIAGNOSTIC_SECONDS)"

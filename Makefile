CLI := bun cli/bin/sage.js
DERIVED := build

.PHONY: all cli app site skill test release

all: cli app site ## link CLI, build+launch menu bar app, serve site

cli: ## put `sage` on your PATH (bun link)
	cd cli && bun link

app: ## build and launch the macOS menu bar app
	xcodebuild -project sage.xcodeproj -scheme sage -destination 'platform=macOS' -derivedDataPath $(DERIVED) build
	open $(DERIVED)/Build/Products/Debug/sage.app

site: ## serve the website at http://localhost:8080
	python3 -m http.server 8080 -d site

skill: ## install the agent skill into this project (./.agents/skills/sage)
	$(CLI) skill install --project

test: ## offline CLI smoke test in a sandboxed HOME (no keys touched)
	bun test cli/test/
	@rm -rf /tmp/sage-test && mkdir -p /tmp/sage-test
	HOME=/tmp/sage-test $(CLI) cycle
	HOME=/tmp/sage-test $(CLI) cycle --set-reset-day 15
	HOME=/tmp/sage-test $(CLI) cycle --json
	HOME=/tmp/sage-test $(CLI) status
	HOME=/tmp/sage-test $(CLI) add kimi --key sk-fake-test-key || true
	HOME=/tmp/sage-test $(CLI) add gemini --key AIza-fake-test-key || true
	HOME=/tmp/sage-test $(CLI) status
	HOME=/tmp/sage-test $(CLI) status --json | bun -e "JSON.parse(await Bun.stdin.text()); console.log('json OK')"
	HOME=/tmp/sage-test $(CLI) remove kimi
	HOME=/tmp/sage-test $(CLI) remove gemini
	HOME=/tmp/sage-test $(CLI) skill install
	@ls -la /tmp/sage-test/.sage /tmp/sage-test/.agents/skills/sage
	@rm -rf /tmp/sage-test
	@echo "smoke test OK"

release: ## cut a release: make release VERSION=0.1.5 (CI publishes npm + brew + app)
	@test -n "$(VERSION)" || { echo "usage: make release VERSION=0.1.5"; exit 1; }
	@git diff --quiet || { echo "working tree is dirty"; exit 1; }
	cd cli && npm version $(VERSION) --no-git-tag-version
	git commit -am "sage v$(VERSION)"
	git tag -a v$(VERSION) -m "sage v$(VERSION)"   # annotated: --follow-tags skips lightweight tags
	git push origin main --follow-tags

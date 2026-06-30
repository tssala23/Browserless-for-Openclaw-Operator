NAMESPACE ?= taj-claw
CLAW_NAME ?= instance
BROWSER_NAME ?= openclaw-browser
OVERLAY ?= overlays/taj-claw

.PHONY: render apply browser-patch validate check

render:
	oc kustomize $(OVERLAY)

apply:
	oc apply -k $(OVERLAY)

browser-patch:
	NAMESPACE=$(NAMESPACE) CLAW_NAME=$(CLAW_NAME) BROWSER_NAME=$(BROWSER_NAME) scripts/generate-claw-browser-patch.sh

validate:
	NAMESPACE=$(NAMESPACE) CLAW_NAME=$(CLAW_NAME) BROWSER_NAME=$(BROWSER_NAME) scripts/validate.sh

check:
	oc kustomize $(OVERLAY) >/dev/null
	bash -n scripts/generate-claw-browser-patch.sh
	bash -n scripts/validate.sh
	node --check scripts/generate-cdp-url.js
	@if command -v kubeconform >/dev/null; then oc kustomize $(OVERLAY) | kubeconform -strict -ignore-missing-schemas; else echo "kubeconform not installed; skipped schema validation"; fi

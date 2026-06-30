# OpenClaw Browserless Bundle

This repository contains Kubernetes resources and operational helpers for running
Browserless/Chromium for an OpenClaw `Claw` instance on OpenShift.

The default overlay is written for:

```sh
NAMESPACE=taj-claw
CLAW_NAME=instance
BROWSER_NAME=openclaw-browser
```

For a different namespace or Claw instance, copy `overlays/taj-claw` and update
the namespace plus the NetworkPolicy patch values.

## Layout

- `base/` - reusable Browserless Deployment, Service, and NetworkPolicies.
- `overlays/taj-claw/` - the default namespace and Claw instance customization.
- `scripts/generate-cdp-url.js` - generates the Browserless CDP URL with the
  Claw proxy launch argument.
- `scripts/generate-claw-browser-patch.sh` - reads the live Claw CR and writes a
  merge patch that preserves existing `spec.credentials`.
- `scripts/validate.sh` - rollout, DNS, TCP, and log checks.
- `docs/runbook.md` - operational notes and troubleshooting.

## Apply

Render first:

```sh
oc kustomize overlays/taj-claw
```

Apply the Browserless resources:

```sh
oc apply -k overlays/taj-claw
oc rollout status -n taj-claw deploy/openclaw-browser
```

Generate and review the Claw CR patch:

```sh
NAMESPACE=taj-claw CLAW_NAME=instance BROWSER_NAME=openclaw-browser \
  scripts/generate-claw-browser-patch.sh
```

Apply the generated patch only after reviewing it:

```sh
oc patch claw instance \
  -n taj-claw \
  --type=merge \
  --patch-file claw-browser-config.generated.merge-patch.json
```

Wait for OpenClaw to roll:

```sh
oc rollout status -n taj-claw deploy/instance
oc rollout status -n taj-claw deploy/instance-proxy
```

Validate:

```sh
NAMESPACE=taj-claw CLAW_NAME=instance BROWSER_NAME=openclaw-browser \
  scripts/validate.sh
```

## Why This Shape

Browserless runs as a separate pod so it has its own resources, lifecycle, logs,
and NetworkPolicy. Chromium is launched with:

```text
--proxy-server=http://instance-proxy.taj-claw.svc:8080
```

That keeps external web traffic flowing through the Claw proxy, preserving the
operator-managed domain allowlist and credential injection model.

External browsing domains usually need two allowlist entries:

- `spec.credentials`, usually `type: none`, so the proxy allows the domain.
- `spec.config.raw.browser.ssrfPolicy.allowedHostnames`, so OpenClaw is allowed
  to ask the browser to open the hostname.

Avoid broad wildcard browsing unless the operator/platform explicitly supports it
and the namespace accepts the risk.

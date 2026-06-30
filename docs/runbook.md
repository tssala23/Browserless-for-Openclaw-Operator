# OpenClaw Browserless On OpenShift

This runbook describes the Browserless integration for OpenClaw on OpenShift.
Browserless provides the Chromium runtime; the Claw proxy remains the only
external network path.

## Design

- Browserless runs in a separate pod because Kubernetes NetworkPolicy is
  pod-scoped, not container-scoped.
- The Browserless pod can only egress to OpenShift DNS and the Claw proxy.
- Chromium is launched with `--proxy-server=http://<claw-name>-proxy.<namespace>.svc:8080`.
- The Claw CR `spec.credentials` list controls which domains the proxy allows.
- `spec.config.raw.browser.ssrfPolicy.allowedHostnames` controls which hostnames
  OpenClaw may ask the browser to open.

## Deploy Browserless

```sh
export NAMESPACE=taj-claw
export CLAW_NAME=instance
export BROWSER_NAME=openclaw-browser

oc apply -k overlays/taj-claw
oc rollout status -n "$NAMESPACE" "deploy/$BROWSER_NAME"
```

## Configure The Claw CR

Generate a patch from the live CR:

```sh
NAMESPACE="$NAMESPACE" CLAW_NAME="$CLAW_NAME" BROWSER_NAME="$BROWSER_NAME" \
  scripts/generate-claw-browser-patch.sh
```

Review `claw-browser-config.generated.merge-patch.json` before applying it. The
script preserves the current `spec.credentials` list and adds the browser-related
entries by name.

```sh
oc patch claw "$CLAW_NAME" \
  -n "$NAMESPACE" \
  --type=merge \
  --patch-file claw-browser-config.generated.merge-patch.json
```

Wait for the OpenClaw workloads:

```sh
oc rollout status -n "$NAMESPACE" "deploy/$CLAW_NAME"
oc rollout status -n "$NAMESPACE" "deploy/$CLAW_NAME-proxy"
```

## Validate

```sh
NAMESPACE="$NAMESPACE" CLAW_NAME="$CLAW_NAME" BROWSER_NAME="$BROWSER_NAME" \
  scripts/validate.sh
```

Expected proxy connectivity output:

```text
proxy service tcp ok
```

## Add Browsing Domains

Add each new browser destination in two places in
`scripts/generate-claw-browser-patch.sh` or in the generated patch before
applying it:

- `spec.credentials` as a `type: none` entry for proxy routing.
- `spec.config.raw.browser.ssrfPolicy.allowedHostnames` for browser request
  authorization.

Prefer explicit hostnames/domains over broad wildcards.

## DNS Fallbacks

The preferred Chromium launch argument uses the proxy service DNS name:

```text
--proxy-server=http://instance-proxy.taj-claw.svc:8080
```

If service DNS regresses, a temporary fallback is the proxy Service ClusterIP:

```sh
oc get svc -n "$NAMESPACE" "$CLAW_NAME-proxy" -o jsonpath='{.spec.clusterIP}{"\n"}'
```

Then regenerate or edit the CDP URL so the launch argument uses that IP. Avoid
proxy pod IPs except for short debugging sessions because pod IPs change during
rollouts.

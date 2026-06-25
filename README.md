# OpenClaw Browserless Bundle

This directory contains the Kubernetes resources and Claw CR patch template for
running Browserless/Chromium for an OpenClaw instance on OpenShift.

The bundle is written for:

```sh
NAMESPACE=taj-claw
CLAW_NAME=instance
BROWSER_NAME=openclaw-browser
```

For another namespace or Claw name, replace those values in the YAML before
applying.

## Files

- `01-browserless.yaml`  
  Browserless Deployment and Service.

- `02-networkpolicies.yaml`  
  NetworkPolicies for:
  - OpenClaw/Proxy -> Browserless on TCP `3000`
  - Browserless -> Claw proxy on TCP `8080`
  - Browserless -> OpenShift DNS pods on TCP/UDP `5353`
  - instance pod and Browserless -> Claw proxy on TCP `8080`

- `03-claw-browser-config.merge-patch.yaml`  
  Patch template for the Claw CR. This enables the Browserless profile, adds
  proxy/domain allowlist entries, and configures browser SSRF allowlisting.

## Important: Credentials List Replacement

Be careful with `03-claw-browser-config.merge-patch.yaml`.

The Claw CR `spec.credentials` list is declarative. If you apply a patch that
contains only the browser-related credentials, any existing credentials not
included in the patch can be removed.

Before applying the Claw patch:

```sh
oc get claw "$CLAW_NAME" -n "$NAMESPACE" -o yaml > claw-current.yaml
```

Then make sure the patch includes every existing `spec.credentials` entry plus
the new browser-related entries.

## Apply Order

```sh
export NAMESPACE=taj-claw
export CLAW_NAME=instance

oc apply -n "$NAMESPACE" -f 01-browserless.yaml
oc apply -n "$NAMESPACE" -f 02-networkpolicies.yaml
oc rollout status -n "$NAMESPACE" deploy/openclaw-browser
```

Then review and apply the Claw patch:

```sh
oc get claw "$CLAW_NAME" -n "$NAMESPACE" -o yaml > claw-current.yaml

# Edit 03-claw-browser-config.merge-patch.yaml first.
# Preserve all existing spec.credentials entries.
oc patch claw "$CLAW_NAME" \
  -n "$NAMESPACE" \
  --type=merge \
  --patch-file 03-claw-browser-config.merge-patch.yaml
```

If your `oc` version does not support `--patch-file`, use:

```sh
oc patch claw "$CLAW_NAME" \
  -n "$NAMESPACE" \
  --type=merge \
  --patch "$(cat 03-claw-browser-config.merge-patch.yaml)"
```

Wait for OpenClaw to roll:

```sh
oc rollout status -n "$NAMESPACE" deploy/"$CLAW_NAME"
oc rollout status -n "$NAMESPACE" deploy/"$CLAW_NAME-proxy"
```

## Validate

Check Browserless is running:

```sh
oc get pods -n "$NAMESPACE" -l app.kubernetes.io/name=openclaw-browser
oc logs -n "$NAMESPACE" deploy/openclaw-browser --tail=80
```

Check Browserless can resolve and connect to the Claw proxy service:

```sh
oc exec -n "$NAMESPACE" deploy/openclaw-browser -- node -e "
const net = require('net');
const host = '$CLAW_NAME-proxy.$NAMESPACE.svc';
const s = net.connect(8080, host);
s.setTimeout(5000);
s.on('connect', () => { console.log('proxy service tcp ok'); s.destroy(); });
s.on('timeout', () => { console.error('proxy service tcp timeout'); process.exit(1); });
s.on('error', e => { console.error(e.message); process.exit(1); });
"
```

Expected:

```text
proxy service tcp ok
```

## Why These Choices

Browserless runs as a separate pod so it can have its own resources, lifecycle,
and NetworkPolicy. NetworkPolicy is pod-scoped, not container-scoped, so a
sidecar would share the OpenClaw instance pod's network policy.

Chromium is launched with:

```text
--proxy-server=http://instance-proxy.taj-claw.svc:8080
```

That keeps external web traffic flowing through the Claw proxy, preserving the
operator-managed domain allowlist and credential injection model.

The Browserless NetworkPolicy allows only DNS plus the Claw proxy. It does not
give Browserless arbitrary internet egress.

External browsing domains usually need two allowlist entries:

- `spec.credentials`, usually `type: none`, so the proxy allows the domain
- `spec.config.raw.browser.ssrfPolicy.allowedHostnames`, so OpenClaw is allowed
  to ask the browser to open the hostname

Avoid broad wildcard browsing unless the operator/platform explicitly supports it
and the namespace accepts the risk.

## Extract This Directory To Your Local Machine

From your local shell:

```sh
oc get pods -n taj-claw -l app=claw
oc cp -n taj-claw <instance-pod-name>:/home/node/.openclaw/workspace/openclaw-browserless-bundle ./openclaw-browserless-bundle
```

If `oc cp` supports copying from the deployment in your environment, this may
also work:

```sh
oc cp -n taj-claw deploy/instance:/home/node/.openclaw/workspace/openclaw-browserless-bundle ./openclaw-browserless-bundle
```

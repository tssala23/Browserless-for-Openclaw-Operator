# OpenClaw Browserless on OpenShift Runbook

This documents the working approach for giving an OpenClaw `Claw` instance browser
access in an OpenShift namespace by running Browserless/Chromium as a separate
pod and configuring OpenClaw to attach to it over CDP.

The working version uses the Claw proxy service DNS name in Chromium launch args:

```text
--proxy-server=http://instance-proxy.<namespace>.svc:8080
```

This avoids depending on the proxy pod IP, which changes whenever the proxy pod
rolls.

## Design Rationale

The goal is to make browser automation work without weakening the OpenClaw
instance's normal security model.

- Browserless runs Chromium in a separate pod because the OpenClaw gateway pod
  does not include a local browser binary and is not a good place to install one
  at runtime.
- Chromium is launched with `--proxy-server=http://<claw-proxy-service>:8080` so
  all external web traffic still flows through the OpenClaw proxy. That preserves
  the operator-managed domain allowlist and credential-injection model.
- The Browserless pod's NetworkPolicy only allows egress to OpenShift DNS and
  the Claw proxy. It should not have direct arbitrary internet egress.
- The Claw CR `credentials` list controls which external domains the proxy will
  allow. For browser-only domains, use `type: none` entries.
- The browser `ssrfPolicy.allowedHostnames` list controls which hostnames
  OpenClaw is allowed to ask the browser to open. This is a separate protection
  from the proxy allowlist.
- Avoid opening the proxy/browser to the whole internet by default. A browser
  processes untrusted pages, redirects, scripts, and downloads, so broad egress
  increases SSRF, data exfiltration, abuse, and auditability risk.

In short: Browserless provides the browser runtime; the Claw proxy remains the
only external network path; credentials decide which external domains are
allowed; `ssrfPolicy` decides which browser destinations the agent may request.

### Why A Separate Pod Instead Of A Sidecar

Browserless could theoretically run as a sidecar container in the Claw instance
pod, but the separate pod is the safer and cleaner default for this OpenShift
deployment.

- Kubernetes NetworkPolicy applies at the pod level, not the container level. If
  Browserless ran as a sidecar, it would share network policy with the OpenClaw
  gateway container. A separate pod lets us restrict Browserless egress to only
  OpenShift DNS and the Claw proxy.
- The Claw operator owns and reconciles the instance Deployment. Adding a sidecar
  would require first-class operator support or a supported customization point;
  otherwise reconciliation could overwrite or fight the change.
- Browser workloads are heavier and less predictable than the gateway. A separate
  pod gives Browserless its own CPU/memory requests, limits, restarts, logs, and
  rollout lifecycle.
- Chromium needs browser-specific runtime setup such as writable `/tmp`,
  `/dev/shm`, and launch flags like `--no-sandbox`. Keeping that in a dedicated
  pod avoids mixing browser runtime assumptions into the main OpenClaw pod.
- The failure domain is smaller. If Chromium crashes, leaks memory, or hangs,
  the Browserless pod can restart without taking down the OpenClaw instance pod.
- The service boundary is explicit: OpenClaw connects to
  `openclaw-browser.<namespace>.svc:3000` over CDP, and Chromium's own outbound
  web traffic goes through `instance-proxy.<namespace>.svc:8080`.

A sidecar would reduce one service hop and could use localhost-style connectivity,
but it weakens network isolation and couples the browser lifecycle to the main
instance pod. Use a sidecar only if the Claw operator grows explicit support for
it and the weaker pod-level isolation is acceptable.

## Variables

Replace these values for a new namespace/instance:

```sh
NAMESPACE=taj-claw
CLAW_NAME=instance
BROWSER_NAME=openclaw-browser
```

## 1. Capture The Existing Claw CR

Always start from the live CR because applying a changed CR replaces list fields
such as `spec.credentials`.

```sh
oc get claw "$CLAW_NAME" -n "$NAMESPACE" -o yaml > claw-current.yaml
```

Keep every existing credential entry when editing the CR. Do not apply a partial
`credentials` list.

Why: the Claw CR is declarative. If you apply a CR with only the new browser
credentials, the operator treats that as the desired full credential list and can
remove existing provider credentials.

## 2. Deploy Browserless

Apply this manifest in the same namespace as the Claw instance.

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: openclaw-browser
  namespace: taj-claw
  labels:
    app.kubernetes.io/name: openclaw-browser
spec:
  replicas: 1
  selector:
    matchLabels:
      app.kubernetes.io/name: openclaw-browser
  template:
    metadata:
      labels:
        app.kubernetes.io/name: openclaw-browser
    spec:
      containers:
        - name: browserless
          image: ghcr.io/browserless/chromium:latest
          imagePullPolicy: IfNotPresent
          ports:
            - name: http
              containerPort: 3000
              protocol: TCP
          env:
            - name: HOST
              value: "0.0.0.0"
            - name: PORT
              value: "3000"
            - name: CONCURRENT
              value: "2"
            - name: QUEUED
              value: "4"
            - name: TIMEOUT
              value: "120000"
            - name: HEALTH
              value: "true"
            - name: DATA_DIR
              value: /tmp
            - name: DOWNLOAD_DIR
              value: /tmp
            - name: HOME
              value: /tmp
            - name: CORS
              value: "true"
            - name: CORS_ALLOW_ORIGIN
              value: "*"
          readinessProbe:
            tcpSocket:
              port: 3000
            initialDelaySeconds: 5
            periodSeconds: 10
          livenessProbe:
            tcpSocket:
              port: 3000
            initialDelaySeconds: 30
            periodSeconds: 20
          resources:
            requests:
              cpu: 250m
              memory: 512Mi
            limits:
              cpu: "2"
              memory: 2Gi
          securityContext:
            allowPrivilegeEscalation: false
            capabilities:
              drop:
                - ALL
            runAsNonRoot: true
            seccompProfile:
              type: RuntimeDefault
          volumeMounts:
            - name: tmp
              mountPath: /tmp
            - name: dshm
              mountPath: /dev/shm
      volumes:
        - name: tmp
          emptyDir: {}
        - name: dshm
          emptyDir:
            medium: Memory
            sizeLimit: 512Mi
---
apiVersion: v1
kind: Service
metadata:
  name: openclaw-browser
  namespace: taj-claw
  labels:
    app.kubernetes.io/name: openclaw-browser
spec:
  type: ClusterIP
  selector:
    app.kubernetes.io/name: openclaw-browser
  ports:
    - name: http
      protocol: TCP
      port: 3000
      targetPort: 3000
```

Notes:

- Do not set `TOKEN` for now. OpenClaw probes Browserless CDP without a token.
- Use TCP probes. HTTP probes to `/pressure` can return `401` if auth is enabled.
- `DATA_DIR=/tmp` avoids Browserless failing on missing `/tmp/browserless-data`.
- `emptyDir` mounts give Browserless and Chromium writable locations that work
  with OpenShift's random non-root UID model.
- `--no-sandbox` is passed later in the CDP launch args because OpenShift's
  restricted container environment does not provide Chromium's normal sandbox
  assumptions. The pod still runs with restricted Kubernetes security settings.

Apply:

```sh
oc apply -f browserless.yaml
oc rollout status -n "$NAMESPACE" deploy/openclaw-browser
```

## 3. Add NetworkPolicies

### Browser Pod Policy

This allows OpenClaw/proxy traffic into Browserless on `3000`, and restricts
Browserless egress to the Claw proxy plus OpenShift DNS.

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: openclaw-browser
  namespace: taj-claw
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/name: openclaw-browser
  policyTypes:
    - Ingress
    - Egress
  ingress:
    - from:
        - podSelector: {}
      ports:
        - protocol: TCP
          port: 3000
  egress:
    - to:
        - podSelector:
            matchLabels:
              app: claw-proxy
              claw.sandbox.redhat.com/instance: instance
      ports:
        - protocol: TCP
          port: 8080
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: openshift-dns
          podSelector:
            matchLabels:
              dns.operator.openshift.io/daemonset-dns: default
      ports:
        - protocol: UDP
          port: 5353
        - protocol: TCP
          port: 5353
```

OpenShift exposes the DNS service on port `53`, but the `dns-default` endpoint
pods listen on target port `5353`. In this cluster, NetworkPolicy needed to allow
the endpoint port `5353`; allowing only the service IP on `53` was not enough.

Why keep egress this tight: Browserless runs a real browser that loads untrusted
web content. It should only be able to resolve names and talk to the Claw proxy.
The proxy then enforces the CR-managed domain allowlist for external sites.

### Allow Browser To Reach The Instance Proxy

This selects the Claw proxy pod and permits inbound traffic on `8080`.

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-to-instance-proxy
  namespace: taj-claw
spec:
  podSelector:
    matchLabels:
      app: claw-proxy
      claw.sandbox.redhat.com/instance: instance
  policyTypes:
    - Ingress
  ingress:
    - from:
        - podSelector:
            matchLabels:
              app: claw
              claw.sandbox.redhat.com/instance: instance
        - podSelector:
            matchLabels:
              app.kubernetes.io/name: openclaw-browser
      ports:
        - protocol: TCP
          port: 8080
```

If this causes the Claw instance pod's `wait-for-proxy` init container to hang,
temporarily broaden the `from` rule to namespace-local pods while debugging:

```yaml
from:
  - podSelector: {}
```

Why: adding an ingress policy to the proxy pod changes who can connect to it.
The Claw instance itself must still be able to reach its proxy during startup,
and Browserless must be able to reach it for Chromium web traffic.

### Allow The Instance Proxy To Reach Browserless

The proxy also needs egress to Browserless because OpenClaw connects to the
Browserless CDP URL through the proxy unless bypassed.

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-instance-proxy-to-browser
  namespace: taj-claw
spec:
  podSelector:
    matchLabels:
      app: claw-proxy
      claw.sandbox.redhat.com/instance: instance
  policyTypes:
    - Egress
  egress:
    - to:
        - podSelector:
            matchLabels:
              app.kubernetes.io/name: openclaw-browser
      ports:
        - protocol: TCP
          port: 3000
```

Why: the OpenClaw gateway connects to the Browserless CDP endpoint. In this
deployment that route goes through the instance proxy, so the proxy pod needs
egress to the Browserless service on `3000`.

## 4. Validate Proxy Service DNS

Verify that Browserless can resolve and connect to the Claw proxy service:

```sh
oc exec -n "$NAMESPACE" deploy/openclaw-browser -- node -e "
const net = require('net');
const host = '$CLAW_NAME-proxy.' + '$NAMESPACE' + '.svc';
const s = net.connect(8080, host);
s.setTimeout(5000);
s.on('connect', () => { console.log('proxy service tcp ok'); s.destroy(); });
s.on('timeout', () => { console.error('proxy service tcp timeout'); process.exit(1); });
s.on('error', e => { console.error(e.message); process.exit(1); });
"
```

Expected output:

```text
proxy service tcp ok
```

## 5. Generate The Browserless CDP URL

Generate a URL-encoded Browserless launch payload using the proxy service name:

```sh
node -e "
const ns = '$NAMESPACE';
const clawName = '$CLAW_NAME';
const proxy = clawName + '-proxy.' + ns + '.svc';
const launch = {
  args: [
    '--no-sandbox',
    '--disable-setuid-sandbox',
    '--disable-dev-shm-usage',
    '--proxy-server=http://' + proxy + ':8080'
  ]
};
console.log('ws://openclaw-browser.' + ns + '.svc:3000?launch=' + encodeURIComponent(JSON.stringify(launch)));
"
```

Why use the service name instead of a pod IP: the proxy pod IP changes during
rollouts. `instance-proxy.<namespace>.svc` is stable and resolves to the current
proxy endpoint.

If `NAMESPACE=taj-claw` and `CLAW_NAME=instance`, the output should look like:

```text
ws://openclaw-browser.taj-claw.svc:3000?launch=%7B%22args%22%3A%5B%22--no-sandbox%22%2C%22--disable-setuid-sandbox%22%2C%22--disable-dev-shm-usage%22%2C%22--proxy-server%3Dhttp%3A%2F%2Finstance-proxy.taj-claw.svc%3A8080%22%5D%7D
```

## 6. Update The Claw CR

Edit the current CR captured in step 1. The important additions are:

- `spec.credentials` entries for Browserless and each external browsing domain.
- `spec.network.inClusterBypass: true`.
- `spec.network.additionalEgress` from the Claw instance to Browserless on `3000`.
- `spec.config.raw.browser` profile pointing at the Browserless CDP URL.
- `spec.config.raw.browser.ssrfPolicy.allowedHostnames` for each site OpenClaw
  should be allowed to open.

Why both `credentials` and `ssrfPolicy` are needed:

- `credentials` entries allow the proxy to route to external domains. For normal
  browsing, these are usually `type: none` entries because no credential injection
  is needed.
- `ssrfPolicy.allowedHostnames` limits what browser destinations the agent may
  request. It is a browser safety control, separate from proxy routing.
- A domain usually needs to appear in both places for browser navigation to work.

Prefer explicit domains or suffixes such as `.google.com` over an unrestricted
allow-all approach. Opening all domains would make the browser more flexible, but
it also makes untrusted pages, redirects, and compromised sessions harder to
contain and audit.

Example snippet:

```yaml
spec:
  credentials:
    # Preserve every existing credential here, including provider credentials.
    - name: openai
      provider: openai
      secretRef:
        - name: openclaw-instance-openai-api-key
          key: api-key

    # Allows the OpenClaw proxy to connect to Browserless CDP.
    - name: browserless-cdp
      type: none
      domain: openclaw-browser.taj-claw.svc

    # Example browsing domains.
    - name: web-example
      type: none
      domain: example.com
    - name: web-google
      type: none
      domain: .google.com
    - name: web-gstatic
      type: none
      domain: .gstatic.com

  network:
    inClusterBypass: true
    additionalEgress:
      - to:
          - podSelector:
              matchLabels:
                app.kubernetes.io/name: openclaw-browser
        ports:
          - protocol: TCP
            port: 3000

  config:
    management: operator
    mergeMode: merge
    raw:
      browser:
        enabled: true
        attachOnly: true
        defaultProfile: browserless
        ssrfPolicy:
          allowedHostnames:
            - example.com
            - www.google.com
        profiles:
          browserless:
            driver: openclaw
            attachOnly: true
            color: "#FF4500"
            cdpUrl: "ws://openclaw-browser.taj-claw.svc:3000?launch=%7B%22args%22%3A%5B%22--no-sandbox%22%2C%22--disable-setuid-sandbox%22%2C%22--disable-dev-shm-usage%22%2C%22--proxy-server%3Dhttp%3A%2F%2Finstance-proxy.taj-claw.svc%3A8080%22%5D%7D"
```

Apply the edited CR:

```sh
oc apply -n "$NAMESPACE" -f claw-current.yaml
oc rollout status -n "$NAMESPACE" deploy/"$CLAW_NAME"
oc rollout status -n "$NAMESPACE" deploy/"$CLAW_NAME-proxy"
```

## 7. Validate

Check Browserless:

```sh
oc get pods -n "$NAMESPACE" -l app.kubernetes.io/name=openclaw-browser
oc logs -n "$NAMESPACE" deploy/openclaw-browser --tail=80
```

Check Browserless can reach the proxy service:

```sh
oc exec -n "$NAMESPACE" deploy/openclaw-browser -- node -e "
const net = require('net');
const s = net.connect(8080, '$CLAW_NAME-proxy.' + '$NAMESPACE' + '.svc');
s.setTimeout(5000);
s.on('connect', () => { console.log('proxy service tcp ok'); s.destroy(); });
s.on('timeout', () => { console.error('proxy service tcp timeout'); process.exit(1); });
s.on('error', e => { console.error(e.message); process.exit(1); });
"
```

Then use OpenClaw's browser tool to open:

```text
https://example.com
https://www.google.com
```

Expected result:

- Browserless starts a Chromium session.
- OpenClaw browser status reports CDP/page readiness.
- `example.com` and Google render when the corresponding credential and
  `ssrfPolicy.allowedHostnames` entries exist.

## 8. Known Limitations

### Manual Proxy Pod IP Fallback

If service DNS regresses, the temporary fallback is to use the current proxy pod
IP in the launch payload:

```sh
oc get endpoints -n "$NAMESPACE" "$CLAW_NAME-proxy" -o jsonpath='{.subsets[0].addresses[0].ip}{"\n"}'
```

Then use:

```text
--proxy-server=http://<proxy-pod-ip>:8080
```

This should only be treated as a fallback because the pod IP changes when the
proxy pod rolls.

### Service ClusterIP Fallback

If DNS is unreliable but service routing works, use the stable proxy Service
ClusterIP instead of the pod IP:

```sh
oc get svc -n "$NAMESPACE" "$CLAW_NAME-proxy" -o jsonpath='{.spec.clusterIP}{"\n"}'
```

Then launch with:

```text
--proxy-server=http://<service-cluster-ip>:8080
```

### New Browsing Domains

Each external site generally needs both:

- a `spec.credentials` allowlist entry, usually `type: none`
- a `spec.config.raw.browser.ssrfPolicy.allowedHostnames` entry

For example:

```yaml
credentials:
  - name: web-example
    type: none
    domain: example.com

config:
  raw:
    browser:
      ssrfPolicy:
        allowedHostnames:
          - example.com
```

For larger sites, include supporting asset domains as needed. For example, Google
needed both `.google.com` and `.gstatic.com` in `credentials`, while the browser
SSRF policy needed the concrete destination hostname such as `www.google.com`.

Do not add a broad wildcard unless the operator/platform explicitly supports it
and the risk is acceptable for the namespace. Broad allowlisting makes the browser
act more like an unrestricted internet client, which weakens the main reason this
OpenClaw deployment uses a proxy and NetworkPolicies.

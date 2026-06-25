# OpenClaw Browserless on OpenShift Runbook

This documents the working approach for giving an OpenClaw `Claw` instance browser
access in an OpenShift namespace by running Browserless/Chromium as a separate
pod and configuring OpenClaw to attach to it over CDP.

The current version uses a manual proxy pod IP in Chromium launch args. That is
not ideal, but it proves the architecture and avoids the unresolved DNS issue
from the Browserless pod to `instance-proxy.<namespace>.svc`.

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

Apply:

```sh
oc apply -f browserless.yaml
oc rollout status -n "$NAMESPACE" deploy/openclaw-browser
```

## 3. Add NetworkPolicies

### Browser Pod Policy

This allows OpenClaw/proxy traffic into Browserless on `3000`, browser egress to
the proxy on `8080`, and DNS egress.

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
    - ports:
        - protocol: TCP
          port: 8080
    - ports:
        - protocol: UDP
          port: 53
        - protocol: TCP
          port: 53
```

If the cluster requires explicit DNS service egress, add the resolver ClusterIP
from the browser pod's `/etc/resolv.conf`, for example:

```yaml
    - to:
        - ipBlock:
            cidr: 172.30.0.10/32
      ports:
        - protocol: UDP
          port: 53
        - protocol: TCP
          port: 53
```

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

## 4. Get The Proxy Pod IP

Until DNS from Browserless to `instance-proxy.<namespace>.svc` is fixed, use the
current proxy pod IP in the Chromium proxy launch arg.

```sh
oc get endpoints -n "$NAMESPACE" "$CLAW_NAME-proxy" -o jsonpath='{.subsets[0].addresses[0].ip}{"\n"}'
```

Example:

```text
10.129.7.51
```

Test it from Browserless:

```sh
PROXY_POD_IP=10.129.7.51

oc exec -n "$NAMESPACE" deploy/openclaw-browser -- node -e "
const net = require('net');
const host = '$PROXY_POD_IP';
const s = net.connect(8080, host);
s.setTimeout(5000);
s.on('connect', () => { console.log('proxy pod tcp ok'); s.destroy(); });
s.on('timeout', () => { console.error('proxy pod tcp timeout'); process.exit(1); });
s.on('error', e => { console.error(e.message); process.exit(1); });
"
```

## 5. Generate The Browserless CDP URL

Generate a URL-encoded Browserless launch payload using the proxy pod IP:

```sh
PROXY_POD_IP=10.129.7.51

node -e "
const ns = '$NAMESPACE';
const proxy = '$PROXY_POD_IP';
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

If `NAMESPACE=taj-claw` and `PROXY_POD_IP=10.129.7.51`, the output should look
like:

```text
ws://openclaw-browser.taj-claw.svc:3000?launch=%7B%22args%22%3A%5B%22--no-sandbox%22%2C%22--disable-setuid-sandbox%22%2C%22--disable-dev-shm-usage%22%2C%22--proxy-server%3Dhttp%3A%2F%2F10.129.7.51%3A8080%22%5D%7D
```

## 6. Update The Claw CR

Edit the current CR captured in step 1. The important additions are:

- `spec.credentials` entries for Browserless and each external browsing domain.
- `spec.network.inClusterBypass: true`.
- `spec.network.additionalEgress` from the Claw instance to Browserless on `3000`.
- `spec.config.raw.browser` profile pointing at the Browserless CDP URL.
- `spec.config.raw.browser.ssrfPolicy.allowedHostnames` for each site OpenClaw
  should be allowed to open.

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
            cdpUrl: "ws://openclaw-browser.taj-claw.svc:3000?launch=%7B%22args%22%3A%5B%22--no-sandbox%22%2C%22--disable-setuid-sandbox%22%2C%22--disable-dev-shm-usage%22%2C%22--proxy-server%3Dhttp%3A%2F%2F10.129.7.51%3A8080%22%5D%7D"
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

Check Browserless can reach the proxy pod IP:

```sh
oc exec -n "$NAMESPACE" deploy/openclaw-browser -- node -e "
const net = require('net');
const s = net.connect(8080, '$PROXY_POD_IP');
s.setTimeout(5000);
s.on('connect', () => { console.log('proxy pod tcp ok'); s.destroy(); });
s.on('timeout', () => { console.error('proxy pod tcp timeout'); process.exit(1); });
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

### Manual Proxy Pod IP

The proxy pod IP changes when the proxy pod rolls. If the proxy restarts, update:

```yaml
--proxy-server=http://<new-proxy-pod-ip>:8080
```

inside the Browserless `cdpUrl` launch payload.

Better future options:

1. Fix DNS egress from Browserless and use:

   ```text
   --proxy-server=http://instance-proxy.<namespace>.svc:8080
   ```

2. If service IP routing works, use the stable `instance-proxy` Service ClusterIP
   instead of the pod IP:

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

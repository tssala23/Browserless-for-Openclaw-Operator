# Validation Commands

Set variables:

```sh
export NAMESPACE=taj-claw
export CLAW_NAME=instance
```

Check Browserless rollout:

```sh
oc rollout status -n "$NAMESPACE" deploy/openclaw-browser
oc get pods -n "$NAMESPACE" -l app.kubernetes.io/name=openclaw-browser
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

Check DNS resolution from Browserless:

```sh
oc exec -n "$NAMESPACE" deploy/openclaw-browser -- getent hosts "$CLAW_NAME-proxy.$NAMESPACE.svc.cluster.local"
```

Check logs:

```sh
oc logs -n "$NAMESPACE" deploy/openclaw-browser --tail=120
oc logs -n "$NAMESPACE" deploy/"$CLAW_NAME-proxy" --tail=120
```

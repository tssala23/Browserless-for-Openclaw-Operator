#!/usr/bin/env bash
set -euo pipefail

NAMESPACE="${NAMESPACE:-taj-claw}"
CLAW_NAME="${CLAW_NAME:-instance}"
BROWSER_NAME="${BROWSER_NAME:-openclaw-browser}"

echo "Checking Browserless rollout"
oc rollout status -n "$NAMESPACE" "deploy/$BROWSER_NAME"
oc get pods -n "$NAMESPACE" -l "app.kubernetes.io/name=$BROWSER_NAME"

echo
echo "Checking Browserless DNS and proxy TCP connectivity"
oc exec -n "$NAMESPACE" "deploy/$BROWSER_NAME" -- getent hosts "$CLAW_NAME-proxy.$NAMESPACE.svc.cluster.local"
oc exec -n "$NAMESPACE" "deploy/$BROWSER_NAME" -- node -e "
const net = require('net');
const host = '$CLAW_NAME-proxy.$NAMESPACE.svc';
const s = net.connect(8080, host);
s.setTimeout(5000);
s.on('connect', () => { console.log('proxy service tcp ok'); s.destroy(); });
s.on('timeout', () => { console.error('proxy service tcp timeout'); process.exit(1); });
s.on('error', e => { console.error(e.message); process.exit(1); });
"

echo
echo "Recent logs"
oc logs -n "$NAMESPACE" "deploy/$BROWSER_NAME" --tail=120
oc logs -n "$NAMESPACE" "deploy/$CLAW_NAME-proxy" --tail=120

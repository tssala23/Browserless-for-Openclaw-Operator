#!/usr/bin/env bash
set -euo pipefail

NAMESPACE="${NAMESPACE:-taj-claw}"
CLAW_NAME="${CLAW_NAME:-instance}"
BROWSER_NAME="${BROWSER_NAME:-openclaw-browser}"
OUTPUT="${OUTPUT:-claw-browser-config.generated.merge-patch.json}"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

command -v oc >/dev/null || {
  echo "oc is required" >&2
  exit 1
}

command -v jq >/dev/null || {
  echo "jq is required" >&2
  exit 1
}

CDP_URL="$(NAMESPACE="$NAMESPACE" CLAW_NAME="$CLAW_NAME" BROWSER_NAME="$BROWSER_NAME" node "$SCRIPT_DIR/generate-cdp-url.js")"

oc get claw "$CLAW_NAME" -n "$NAMESPACE" -o json |
  jq --arg browserName "$BROWSER_NAME" \
     --arg namespace "$NAMESPACE" \
     --arg cdpUrl "$CDP_URL" '
    def credential($name; $domain): {
      name: $name,
      type: "none",
      domain: $domain
    };

    def by_name:
      reduce .[] as $item ({}; .[$item.name] = $item) | [.[]];

    def browser_egress:
      {
        to: [
          {
            podSelector: {
              matchLabels: {
                "app.kubernetes.io/name": $browserName
              }
            }
          }
        ],
        ports: [
          {
            protocol: "TCP",
            port: 3000
          }
        ]
      };

    {
      spec: {
        credentials: (
          ((.spec.credentials // [])
          + [
              credential("browserless-cdp"; ($browserName + "." + $namespace + ".svc")),
              credential("web-example"; "example.com"),
              credential("web-google"; ".google.com"),
              credential("web-gstatic"; ".gstatic.com")
            ]) | by_name
        ),
        network: {
          inClusterBypass: true,
          additionalEgress: ((.spec.network.additionalEgress // []) + [browser_egress] | unique)
        },
        config: {
          management: "operator",
          mergeMode: "merge",
          raw: {
            browser: {
              enabled: true,
              attachOnly: true,
              defaultProfile: "browserless",
              ssrfPolicy: {
                allowedHostnames: (((.spec.config.raw.browser.ssrfPolicy.allowedHostnames // []) + [
                  "example.com",
                  "www.google.com"
                ]) | unique)
              },
              profiles: {
                browserless: {
                  driver: "openclaw",
                  attachOnly: true,
                  color: "#FF4500",
                  cdpUrl: $cdpUrl
                }
              }
            }
          }
        }
      }
    }
  ' > "$OUTPUT"

echo "Wrote $OUTPUT"
echo "Review it before applying:"
echo "  oc patch claw \"$CLAW_NAME\" -n \"$NAMESPACE\" --type=merge --patch-file \"$OUTPUT\""

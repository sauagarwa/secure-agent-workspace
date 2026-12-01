#!/usr/bin/env bash
# Render charts/saw-kata/files/initdata.toml.in with the Trustee KBS URL and
# print the gzip+base64 initdata for peerPods.initdata, plus its SHA-256 (the
# measured value the Trustee can pin).
#   KBS_URL (default: https://<kbs-route host in trustee-operator-system>)
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
url="${KBS_URL:-}"
if [ -z "$url" ]; then
  host="$(oc get route -n trustee-operator-system kbs-route -o jsonpath='{.spec.host}')"
  [ -n "$host" ] || { echo "no kbs-route in trustee-operator-system; set KBS_URL" >&2; exit 1; }
  url="https://${host}"
fi
toml="$(sed "s#@KBS_URL@#${url}#g" "${root}/charts/saw-kata/files/initdata.toml.in")"
echo "KBS_URL=${url}" >&2
echo "INITDATA_SHA256=$(printf '%s' "$toml" | sha256sum | cut -d' ' -f1)" >&2
printf '%s' "$toml" | gzip -9n | base64 -w0
echo

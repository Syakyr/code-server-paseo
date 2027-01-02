#!/usr/bin/env bash
# Verify the image's Paseo STT default without starting a daemon.
set -euo pipefail

IMAGE="${1:?usage: test_tinyasr_default.sh <image>}"
DOCKER="${DOCKER:-docker}"
TMP="$(mktemp -d)"
CID=""
cleanup() {
    if [ -n "$CID" ]; then
        "$DOCKER" rm -f "$CID" >/dev/null 2>&1 || true
    fi
    rm -rf "$TMP"
}
trap cleanup EXIT

mkdir -p "$TMP/bin" "$TMP/home" "$TMP/opt-out" "$TMP/invalid"
cat > "$TMP/bin/paseo" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod +x "$TMP/bin/paseo"

cat > "$TMP/home/config.json" <<'EOF'
{
  "version": 1,
  "features": {
    "dictation": {
      "enabled": false,
      "stt": {"provider": "local", "language": "fr"}
    },
    "voiceMode": {
      "enabled": false,
      "stt": {"provider": "local", "language": "de"}
    },
    "webUi": {"enabled": false}
  }
}
EOF

cat > "$TMP/opt-out/config.json" <<'EOF'
{"version":1,"features":{"dictation":{"stt":{"provider":"local","language":"fr"}}}}
EOF
cp "$TMP/opt-out/config.json" "$TMP/opt-out/config.before"
printf '%s\n' '{not json' > "$TMP/invalid/config.json"
cp "$TMP/invalid/config.json" "$TMP/invalid/config.before"

cat > "$TMP/assert.js" <<'EOF'
const fs = require("node:fs");
const root = "/tmp/csp-tinyasr-default";
const config = JSON.parse(fs.readFileSync(`${root}/home/config.json`, "utf8"));
if (config.version !== 1 || config.features.webUi.enabled !== false) {
  throw new Error("unrelated Paseo settings changed");
}
for (const feature of ["dictation", "voiceMode"]) {
  if (config.features[feature].enabled !== false) {
    throw new Error(`${feature} enabled flag changed`);
  }
  const stt = config.features[feature].stt;
  if (stt.provider !== "openai" || stt.baseUrl !== "http://127.0.0.1:12024/v1" ||
      stt.model !== "tinyasr" || stt.language !== "auto") {
    throw new Error(`missing TinyASR ${feature} default`);
  }
}
for (const name of ["opt-out", "invalid"]) {
  const before = fs.readFileSync(`${root}/${name}/config.before`, "utf8");
  const after = fs.readFileSync(`${root}/${name}/config.json`, "utf8");
  if (before !== after) throw new Error(`${name} config changed`);
}
console.log("existing home default, opt-out, and invalid-config handling passed");
EOF

CID="$("$DOCKER" run -d --rm --entrypoint sh "$IMAGE" -c 'while :; do sleep 3600; done')"
"$DOCKER" exec "$CID" mkdir -p /tmp/csp-tinyasr-default
"$DOCKER" cp "$TMP/." "$CID:/tmp/csp-tinyasr-default/"
"$DOCKER" exec "$CID" sh -c '
set -eu
export PATH="/tmp/csp-tinyasr-default/bin:$PATH"
export TINYASR_LISTEN="0.0.0.0:12024"
export TINYASR_PASEO_STT=true
export PASEO_HOME="/tmp/csp-tinyasr-default/home"
/entrypoint.d/90-paseo
export PASEO_HOME="/tmp/csp-tinyasr-default/opt-out"
export TINYASR_PASEO_STT=false
/entrypoint.d/90-paseo
export PASEO_HOME="/tmp/csp-tinyasr-default/invalid"
export TINYASR_PASEO_STT=true
/entrypoint.d/90-paseo
node /tmp/csp-tinyasr-default/assert.js
'

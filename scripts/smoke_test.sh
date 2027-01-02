#!/usr/bin/env bash
# Smoke test a code-server-paseo image end to end.
#
# Usage:
#   scripts/smoke_test.sh <image> [paseo_version] [pi_version] [tinyasr_version] [tinyasr_commit]
#
# Runs against $DOCKER (default: docker). Covers:
#   1. paseo runs and reports the exact pinned version (not "some" version)
#   2. code-server is still present and reports a version
#   3. the entrypoint hook is in place and executable
#   4. license texts ship inside the image
#   5. the container boots and Paseo, code-server, and TinyASR answer over HTTP
#   5a. fresh and existing Paseo homes receive the TinyASR STT default
#   5b. TinyASR transcribes a WAV fixture through its OpenAI-compatible endpoint
#   6. the built-in healthcheck passes against the live daemon
#   7. the healthcheck FAILS against a dead endpoint (a probe that always
#      returns 0 is worse than no probe)
#   8. the healthcheck discovers a non-default PASEO_LISTEN port on its own
#   9. daemon hook failures do not take code-server down with them
#  10. fish is the default shell and starship owns the prompt
#  11. a stale pid lock left by an earlier container does not silence the daemon
set -euo pipefail

IMAGE="${1:?usage: smoke_test.sh <image> [paseo_version] [pi_version] [tinyasr_version] [tinyasr_commit]}"
PASEO_VERSION="${2:-}"
PI_VERSION="${3:-}"
TINYASR_VERSION="${4:-}"
TINYASR_COMMIT="${5:-}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FIXTURE="${SCRIPT_DIR}/fixtures/jfk.wav"
DOCKER="${DOCKER:-docker}"

CID=""
cleanup() { [ -n "$CID" ] && "$DOCKER" rm -f "$CID" >/dev/null 2>&1 || true; }
trap cleanup EXIT

pass() { printf '  ok   %s\n' "$1"; }
fail() { printf '  FAIL %s\n' "$1" >&2; [ -z "$CID" ] || "$DOCKER" logs "$CID" 2>&1 | tail -40 >&2; exit 1; }

wait_http() { # url attempts -> sets CODE
    local url="$1" attempts="${2:-40}" i
    CODE="000"
    for i in $(seq 1 "$attempts"); do
        CODE="$(curl -s -o /dev/null -w '%{http_code}' "$url" || true)"
        # code-server redirects to /login (302/307) when auth is on; Paseo
        # answers 200 on /api/health.
        case "$CODE" in 2?? | 301 | 302 | 307) return 0 ;; esac
        sleep 1
    done
    return 1
}

wait_tinyasr() { # container attempts -> health endpoint must answer
    local cid="$1" attempts="${2:-60}" i
    for i in $(seq 1 "$attempts"); do
        if "$DOCKER" exec "$cid" curl -fs --max-time 2 -o /dev/null \
            http://127.0.0.1:12017/health 2>/dev/null; then
            return 0
        fi
        sleep 1
    done
    return 1
}

echo "== $IMAGE =="

# 1. exact pinned version ----------------------------------------------------
installed="$("$DOCKER" run --rm --entrypoint paseo "$IMAGE" --version 2>&1 | tail -1)"
echo "  paseo --version: $installed"
if [ -n "$PASEO_VERSION" ]; then
    [ "${installed#v}" = "${PASEO_VERSION}" ] ||
        fail "expected paseo ${PASEO_VERSION}, got ${installed}"
fi
pass "paseo CLI runs and reports the expected version"

# 1b. pi baked in ------------------------------------------------------------
piout="$("$DOCKER" run --rm --entrypoint pi "$IMAGE" --version 2>&1 | tail -1)"
echo "  pi --version: $piout"
if [ -n "$PI_VERSION" ]; then
    [ "${piout#v}" = "${PI_VERSION}" ] || fail "expected pi ${PI_VERSION}, got ${piout}"
fi
pass "pi CLI runs and reports the expected version"

# 1c. TinyASR adapter and exact upstream pin --------------------------------
tinyout="$("$DOCKER" run --rm --entrypoint paseo-tinyasr "$IMAGE" --version 2>&1 | tail -1)"
echo "  TinyASR: $tinyout"
if [ -n "$TINYASR_VERSION" ]; then
    case "$tinyout" in
        *"tinyasr ${TINYASR_VERSION}"*) ;;
        *) fail "expected TinyASR ${TINYASR_VERSION}, got ${tinyout}" ;;
    esac
fi
if [ -n "$TINYASR_COMMIT" ]; then
    case "$tinyout" in
        *"${TINYASR_COMMIT}"*) ;;
        *) fail "expected TinyASR commit ${TINYASR_COMMIT}, got ${tinyout}" ;;
    esac
fi
pass "TinyASR adapter runs and reports the expected upstream pin"

# 2. code-server still there -------------------------------------------------
# No `| head -1` here: this script runs with pipefail, and code-server prints
# several lines, so closing the pipe early fails the pipeline with SIGPIPE.
out="$("$DOCKER" run --rm --entrypoint code-server "$IMAGE" --version 2>&1)"
echo "  code-server: ${out%%$'\n'*}"
[ -n "$out" ] || fail "code-server --version produced no output"
pass "code-server runs"

# 3. entrypoint hook ---------------------------------------------------------
"$DOCKER" run --rm --entrypoint sh "$IMAGE" -c \
    'test -x /entrypoint.d/90-paseo && test -x /entrypoint.d/92-tinyasr && test -x /usr/local/bin/paseo-healthcheck' ||
    fail "an entrypoint hook or the health probe is missing/not executable"
pass "entrypoint hook and health probe present"

# 4. license redistribution --------------------------------------------------
"$DOCKER" run --rm --entrypoint sh "$IMAGE" -c '
    d=/usr/share/licenses/code-server-paseo
    test -s "$d/NOTICE"
    test -s "$d/licenses/paseo-LICENSE"
    test -s "$d/licenses/tinyasr-LICENSE"
    test -s "$d/licenses/tinyasr-README.md"
    test -s "$d/licenses/silero-vad-LICENSE"
    test -s "$d/licenses/code-server-LICENSE"' ||
    fail "NOTICE or license texts missing from the image"
pass "redistribution notices and license texts present"

# 5. all three HTTP services answer ------------------------------------------
CID="$("$DOCKER" run -d --rm -e PASEO_LISTEN=0.0.0.0:6767 \
    -p 127.0.0.1:18080:8080 -p 127.0.0.1:16767:6767 "$IMAGE")"
wait_http http://127.0.0.1:16767/api/health 60 ||
    fail "paseo /api/health never answered 200 (last: ${CODE})"
pass "paseo daemon serves /api/health"
"$DOCKER" exec "$CID" node -e '
const fs = require("node:fs");
const home = process.env.PASEO_HOME || `${process.env.HOME}/.paseo`;
const config = JSON.parse(fs.readFileSync(`${home}/config.json`, "utf8"));
for (const feature of ["dictation", "voiceMode"]) {
  const stt = config.features?.[feature]?.stt;
  if (stt?.provider !== "openai" || stt?.baseUrl !== "http://127.0.0.1:12017/v1" ||
      stt?.model !== "tinyasr" || stt?.language !== "auto") {
    throw new Error(`missing TinyASR ${feature} STT configuration`);
  }
}
' || fail "fresh Paseo home was not configured for TinyASR"
pass "fresh Paseo home is configured for TinyASR"
bash "$SCRIPT_DIR/test_tinyasr_default.sh" "$IMAGE" ||
    fail "existing Paseo home default or opt-out failed"
pass "existing Paseo homes receive the TinyASR STT default"
wait_tinyasr "$CID" 90 ||
    fail "TinyASR /health did not answer (container ${CID})"
pass "TinyASR server starts from the image entrypoint"
languages="$("$DOCKER" exec "$CID" curl -fsS \
    http://127.0.0.1:12017/v1/languages)" ||
    fail "TinyASR language catalog request failed"
printf '%s' "$languages" | python3 -c '
import json, sys
codes = {item["code"] for item in json.load(sys.stdin)["data"]}
required = {"en", "zh-Hans", "zh-Hant", "ms", "ja"}
assert required <= codes, (required - codes, codes)
' || fail "TinyASR language catalog is missing required languages: ${languages}"
pass "TinyASR exposes English, Mandarin, Malay, and Japanese"
"$DOCKER" cp "$FIXTURE" "$CID:/tmp/csp-smoke.wav" ||
    fail "could not copy the speech fixture into the container"
transcript="$("$DOCKER" exec "$CID" curl -fsS --max-time 300 \
    -F "file=@/tmp/csp-smoke.wav;type=audio/wav" \
    -F model=tinyasr \
    -F language=auto \
    -F response_format=json \
    http://127.0.0.1:12017/v1/audio/transcriptions)" ||
    fail "TinyASR transcription request failed"
printf '%s' "$transcript" | python3 -c 'import json,sys; data=json.load(sys.stdin); assert isinstance(data.get("text"), str) and data["text"].strip(); assert data.get("language") == "en"' ||
    fail "TinyASR returned an invalid transcription response: ${transcript}"
pass "TinyASR auto-detects a WAV fixture through the OpenAI-compatible endpoint"
wait_http http://127.0.0.1:18080/ 60 ||
    fail "code-server never answered (last: ${CODE})"
pass "code-server serves its login/start page"

# 6. healthcheck passes ------------------------------------------------------
"$DOCKER" exec "$CID" /usr/local/bin/paseo-healthcheck ||
    fail "healthcheck failed against a live daemon"
pass "built-in healthcheck passes"

# 7. healthcheck fails on a dead endpoint ------------------------------------
if "$DOCKER" exec -e HEALTHCHECK_URL="http://127.0.0.1:9/api/health" \
        "$CID" /usr/local/bin/paseo-healthcheck >/dev/null 2>&1; then
    fail "healthcheck returned 0 against a dead endpoint"
fi
pass "built-in healthcheck fails against a dead endpoint"
if "$DOCKER" exec -e TINYASR_LISTEN=127.0.0.1:9 \
        "$CID" /usr/local/bin/paseo-healthcheck >/dev/null 2>&1; then
    fail "healthcheck returned 0 against a dead TinyASR endpoint"
fi
pass "built-in healthcheck fails against a dead TinyASR endpoint"

# 8. healthcheck follows PASEO_LISTEN ----------------------------------------
# Regression guard: a probe pinned to :6767 reports a healthy daemon as dead
# the moment the operator moves the port.
"$DOCKER" rm -f "$CID" >/dev/null 2>&1 || true
CID="$("$DOCKER" run -d --rm -e PASEO_LISTEN=0.0.0.0:16767 \
    -e TINYASR_ENABLED=false \
    -p 127.0.0.1:16767:16767 "$IMAGE")"
wait_http http://127.0.0.1:16767/api/health 60 ||
    fail "paseo on the non-default port never came up (last: ${CODE})"
"$DOCKER" exec "$CID" /usr/local/bin/paseo-healthcheck ||
    fail "healthcheck did not discover the non-default PASEO_LISTEN port"
pass "healthcheck discovers a non-default PASEO_LISTEN port"

# 9. daemon hook failures do not take code-server down with them
# The base entrypoint runs hooks under `set -eu`, so a hook that exits non-zero
# aborts the container before code-server starts. Our hook therefore always
# exits 0. This drives it down that path with an uncreatable PASEO_HOME: the
# daemon cannot start, the IDE must still come up. The TinyASR hook is driven
# down the same path with an uncreatable model directory.
"$DOCKER" rm -f "$CID" >/dev/null 2>&1 || true
CID="$("$DOCKER" run -d --rm -e PASEO_LISTEN=0.0.0.0:6767 \
    -e TINYASR_MODELS_DIR=/proc/forbidden \
    -e PASEO_HOME=/proc/forbidden \
    -p 127.0.0.1:18080:8080 "$IMAGE")"
wait_http http://127.0.0.1:18080/ 90 ||
    fail "code-server did not start while the paseo hook was failing"
"$DOCKER" logs "$CID" >"${TMPDIR:-/tmp}/csp-smoke.log" 2>&1 || true
grep -q "90-paseo" "${TMPDIR:-/tmp}/csp-smoke.log" ||
    fail "the paseo hook never ran"
grep -q "92-tinyasr" "${TMPDIR:-/tmp}/csp-smoke.log" ||
    fail "the TinyASR hook did not run"
pass "code-server survives daemon hooks that cannot start"

# 10. fish + starship --------------------------------------------------------
# Four separate levers, because the binaries existing is not the same thing as a
# fresh terminal being fish with starship: the login shell and $SHELL (both set
# by the build), the prompt (a system-wide fish drop-in), and the IDE default
# (written at boot by 91-fish-default, since $HOME is usually a volume that hides
# whatever the image baked into ~/.local/share/code-server).
"$DOCKER" run --rm --entrypoint sh "$IMAGE" -c \
    'test -x /usr/bin/fish && test -x /usr/bin/starship' ||
    fail "fish or starship missing from the image"
pass "fish and starship installed"

login_shell="$("$DOCKER" run --rm --entrypoint sh "$IMAGE" -c \
    'getent passwd "$(id -un)" | cut -d: -f7')"
[ "$login_shell" = /usr/bin/fish ] ||
    fail "expected the workspace user's login shell to be /usr/bin/fish, got ${login_shell}"
[ "$("$DOCKER" run --rm --entrypoint sh "$IMAGE" -c 'printf %s "${SHELL:-unset}"')" = /usr/bin/fish ] ||
    fail 'SHELL is not /usr/bin/fish'
pass "fish is the login shell and SHELL"

# fish sources its configuration before -c runs the command, so this exercises
# the real startup path rather than sourcing the drop-in by hand.
prompt="$("$DOCKER" run --rm --entrypoint fish "$IMAGE" -c 'functions fish_prompt' 2>&1)"
case "$prompt" in
    *starship*) pass "starship owns the fish prompt, system-wide" ;;
    *) fail "fish_prompt does not come from starship: ${prompt}" ;;
esac

"$DOCKER" run --rm --entrypoint sh "$IMAGE" -c '
    /entrypoint.d/91-fish-default &&
    grep -q "terminal.integrated.defaultProfile.linux.*fish" \
        "$HOME/.local/share/code-server/User/settings.json"' ||
    fail "91-fish-default did not seed the integrated terminal default"
pass "integrated terminal default seeded at boot"

# The hook must add the key, never overwrite one. A default profile the operator
# chose by hand has to survive a container restart.
"$DOCKER" run --rm --entrypoint sh "$IMAGE" -c '
    s="$HOME/.local/share/code-server/User/settings.json"
    mkdir -p "$(dirname "$s")"
    printf "%s\n" "{\"terminal.integrated.defaultProfile.linux\":\"bash\"}" > "$s"
    /entrypoint.d/91-fish-default
    grep -q bash "$s"' ||
    fail "91-fish-default overwrote an explicit user choice of default profile"
pass "an explicit default profile is left alone"

# 11. a stale lock from a previous container ---------------------------------
# The production failure this guards: a home volume carried over with a
# paseo.pid whose pid has been recycled. Paseo's own staleness test is bootId
# then pid, and containers inherit the host's boot_id, so the lock looks fresh
# while the recycled pid looks alive, and `daemon run` exits 0 having done
# nothing. Pid 1 is the stand-in: always alive, never Paseo.
stale="$("$DOCKER" run --rm --entrypoint sh "$IMAGE" -c '
    home="$HOME/.paseo"
    mkdir -p "$home"
    printf %s "{\"pid\":1,\"startedAt\":\"2026-01-01T00:00:00.000Z\",\"listen\":\"127.0.0.1:6767\"}" \
        > "$home/paseo.pid"
    /entrypoint.d/90-paseo > /tmp/hook.log 2>&1
    i=0
    while [ "$i" -lt 30 ]; do
        curl -sf -m 3 -o /dev/null http://127.0.0.1:6767/api/health && break
        i=$((i + 1)); sleep 1
    done
    if curl -sf -m 5 -o /dev/null http://127.0.0.1:6767/api/health; then
        echo HEALTH_OK
    else
        echo HEALTH_FAIL; sed -n 1,20p /tmp/hook.log
    fi')"
case "$stale" in
    *HEALTH_OK*) pass "a stale lock is dropped and the daemon still comes up" ;;
    *) fail "daemon did not start over a stale lock: ${stale}" ;;
esac

echo "all smoke tests passed"

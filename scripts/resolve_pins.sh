#!/usr/bin/env bash
# Resolve the upstream facts this image pins, from the Dockerfile in this
# repo. Used by .github/workflows/watch.yml and runnable locally.
#
#   scripts/resolve_pins.sh --all             # KEY=VALUE lines for all pins
#   scripts/resolve_pins.sh --paseo-version   # newest @getpaseo/cli release
#   scripts/resolve_pins.sh --pi-version      # newest pi release
#   scripts/resolve_pins.sh --cs-digest       # current digest of CODE_SERVER_TAG
#   scripts/resolve_pins.sh --tinyasr-commit  # current dkaraush/tinyasr main commit
#   scripts/resolve_pins.sh --tinyasr-version # package version at a commit (default: main)
#   scripts/resolve_pins.sh --check           # diff upstream vs Dockerfile pins
#
# Exit code 1 when a lookup fails or the registry answers something unexpected;
# there is no "guess and continue" path.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DOCKERFILE="${DOCKERFILE:-$REPO_ROOT/Dockerfile}"

dockerfile_arg() {
    local key="$1"
    sed -n -E "s|^ARG ${key}=(.*)$|\1|p" "$DOCKERFILE" | head -1
}

CODE_SERVER_IMAGE="$(dockerfile_arg CODE_SERVER_IMAGE)"
CODE_SERVER_TAG="$(dockerfile_arg CODE_SERVER_TAG)"
PASEO_PIN="$(dockerfile_arg PASEO_VERSION)"
CS_DIGEST_PIN="$(dockerfile_arg CODE_SERVER_DIGEST)"
[ -n "$CODE_SERVER_IMAGE" ] || { echo "CODE_SERVER_IMAGE not found in $DOCKERFILE" >&2; exit 1; }
[ -n "$CODE_SERVER_TAG" ] || { echo "CODE_SERVER_TAG not found in $DOCKERFILE" >&2; exit 1; }

http_get() {
    # $1 = url, prints body; fails on anything but 200.
    local body code
    body="$(mktemp)"
    code="$(curl -sS --retry 3 --retry-all-errors -o "$body" -w '%{http_code}' "$1")" || {
        rm -f "$body"; return 1; }
    if [ "$code" != "200" ]; then
        echo "HTTP $code for $1" >&2
        head -c 400 "$body" >&2 || true
        rm -f "$body"; return 1
    fi
    cat "$body"
    rm -f "$body"
}

paseo_version() {
    # dist-tags.latest is what `npm i -g @getpaseo/cli` resolves to, which is
    # exactly what "the latest version" has to mean here.
    http_get "https://registry.npmjs.org/@getpaseo/cli/latest" |
        python3 -c 'import json,sys; v=json.load(sys.stdin).get("version",""); sys.exit("no version in npm response") if not v else print(v)'
}

cs_digest() {
    # The top-level `digest` is the multi-arch image index, which is what a
    # buildx multi-platform build pins to. Per-arch digests are listed under
    # `images[]` and are NOT what we want.
    http_get "https://hub.docker.com/v2/repositories/${CODE_SERVER_IMAGE}/tags/${CODE_SERVER_TAG}" |
        python3 -c 'import json,sys; d=json.load(sys.stdin).get("digest",""); sys.exit("no digest in Docker Hub response") if not d else print(d)'
}

pi_version() {
    # Same rule as paseo: dist-tags.latest is what a plain install resolves to.
    http_get "https://registry.npmjs.org/@earendil-works/pi-coding-agent/latest" |
        python3 -c 'import json,sys; v=json.load(sys.stdin).get("version",""); sys.exit("no version in npm response") if not v else print(v)'
}

tinyasr_commit() {
    # Upstream has no releases or tags. Its main commit is the effective version.
    http_get "https://api.github.com/repos/dkaraush/tinyasr/commits/main" |
        python3 -c 'import json,sys; v=json.load(sys.stdin).get("sha",""); sys.exit("no commit in GitHub response") if not v else print(v)'
}

tinyasr_version() {
    local ref="${1:-main}"
    http_get "https://raw.githubusercontent.com/dkaraush/tinyasr/${ref}/Cargo.toml" |
        python3 -c 'import re,sys; text=sys.stdin.read(); match=re.search(r"(?m)^version\s*=\s*\"([^\"]+)\"", text); sys.exit("no package version in upstream Cargo.toml") if not match else print(match.group(1))'
}

case "${1:---all}" in
    --paseo-version) paseo_version ;;
    --pi-version)    pi_version ;;
    --cs-digest)     cs_digest ;;
    --tinyasr-commit) tinyasr_commit ;;
    --tinyasr-version) tinyasr_version "${2:-main}" ;;
    --all)
        all_tinyasr_commit="$(tinyasr_commit)"
        printf 'PASEO_VERSION=%s\n' "$(paseo_version)"
        printf 'PI_VERSION=%s\n' "$(pi_version)"
        printf 'CODE_SERVER_DIGEST=%s\n' "$(cs_digest)"
        printf 'TINYASR_VERSION=%s\n' "$(tinyasr_version "$all_tinyasr_commit")"
        printf 'TINYASR_COMMIT=%s\n' "$all_tinyasr_commit"
        ;;
    --check)
        up_paseo="$(paseo_version)"
        up_pi="$(pi_version)"
        up_digest="$(cs_digest)"
        up_tinyasr_commit="$(tinyasr_commit)"
        up_tinyasr_version="$(tinyasr_version "$up_tinyasr_commit")"
        changed=0
        pin() { sed -n -E "s|^ARG $1=(.*)$|\1|p" "$DOCKERFILE" | head -1; }
        report() { # name upstream pinned
            if [ "$2" = "$3" ]; then
                echo "$1       ${3} (upstream ${2}) unchanged"
            else
                echo "$1       ${3} -> ${2}"
                printf 'yes' > "$TMPDIR_CHANGED"
            fi
        }
        TMPDIR_CHANGED="$(mktemp)"
        report paseo "$(paseo_version)" "$(pin PASEO_VERSION)"
        report pi    "$(pi_version)"    "$(pin PI_VERSION)"
        report base  "$(cs_digest)"     "$(pin CODE_SERVER_DIGEST)"
        report tinyasr-version "$up_tinyasr_version" "$(pin TINYASR_VERSION)"
        report tinyasr-commit "$up_tinyasr_commit" "$(pin TINYASR_COMMIT)"
        [ ! -s "$TMPDIR_CHANGED" ] || changed=1
        rm -f "$TMPDIR_CHANGED"
        exit "$changed"
        ;;
    *)
        echo "usage: $0 [--all|--paseo-version|--pi-version|--cs-digest|--tinyasr-commit|--tinyasr-version [ref]|--check]" >&2
        exit 2
        ;;
esac

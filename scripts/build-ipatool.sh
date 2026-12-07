#!/usr/bin/env bash
#
# Build a universal macOS ipatool binary from a pinned upstream commit + local
# fast-RPC patches, so AppDowngrader is no longer blocked waiting for upstream
# patch releases and gets the persistent RPC / direct-HTTP performance boost.
#
# Usage:
#   scripts/build-ipatool.sh [--force] [--host-only]
#
# Environment:
#   BIN_CACHE_DIR   Cache root (default: ~/Library/Caches/AppDowngrader/bin)
#   CODESIGN_ID     Optional codesign identity for local dev (avoids Keychain prompts)
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd -- "$SCRIPT_DIR/.." && pwd)
MANIFEST=${BIN_MANIFEST:-"$SCRIPT_DIR/binaries.json"}
DEST="$REPO_ROOT/Sources/bin/ipatool"
CACHE_ROOT=${BIN_CACHE_DIR:-"$HOME/Library/Caches/AppDowngrader/bin"}
FORMAT=2

force=0
host_only=0
while [ $# -gt 0 ]; do
    case "$1" in
        --force) force=1 ;;
        --host-only) host_only=1 ;;
        *) echo "error: unknown argument: $1" >&2; exit 2 ;;
    esac
    shift
done

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
if ! command -v go >/dev/null 2>&1; then
    echo "error: go is required to build ipatool from source (brew install go)" >&2
    exit 1
fi

read_meta() {
    python3 - "$MANIFEST" "$REPO_ROOT" <<'PY'
import hashlib, json, os, sys
manifest, root = sys.argv[1], sys.argv[2]
data = json.load(open(manifest))
tool = next(t for t in data["tools"] if t["name"] == "ipatool")
src = tool["source"]
patches = src.get("patches", [])
h = hashlib.sha256()
h.update(json.dumps(tool, sort_keys=True, separators=(",", ":")).encode())
for p in patches:
    full = os.path.join(root, p)
    h.update(open(full, "rb").read())
print("\x1f".join([
    tool["version"],
    src["repo"],
    src["commit"],
    ",".join(tool["archs"]),
    ",".join(patches),
    h.hexdigest()[:12],
]))
PY
}

IFS=$'\x1f' read -r version repo commit archs patches cachekey <<<"$(read_meta)"
if [ "$host_only" -eq 1 ]; then
    host_arch=$(uname -m)
    archs="$host_arch"
    cachekey="${cachekey}-${host_arch}"
fi

cache_dir="$CACHE_ROOT/ipatool-$version-$cachekey"
staged="$cache_dir/ipatool"
src_mirror="$CACHE_ROOT/ipatool-git"

mkdir -p "$(dirname "$DEST")" "$CACHE_ROOT"

if [ "$force" -eq 0 ] && [ -f "$staged" ] && [ -x "$staged" ] &&
    [ "$(cat "$cache_dir/.stamp" 2>/dev/null || true)" = "$FORMAT:$cachekey" ]; then
    echo "==> ipatool $version (cached build)"
else
    echo "==> building ipatool $version from $repo @ ${commit:0:8}"
    if [ ! -d "$src_mirror/.git" ]; then
        git clone --depth 50 --no-checkout "$repo" "$src_mirror"
    fi
    if ! git -C "$src_mirror" cat-file -e "${commit}^{commit}" 2>/dev/null; then
        git -C "$src_mirror" fetch --depth 1 origin "$commit"
    fi

    work=$(mktemp -d "$CACHE_ROOT/.build-ipatool.XXXXXX")
    trap 'rm -rf "$work"' EXIT

    git -C "$src_mirror" worktree add --detach "$work/src" "$commit" >/dev/null 2>&1
    trap 'git -C "$src_mirror" worktree remove --force "$work/src" >/dev/null 2>&1 || true; rm -rf "$work"' EXIT

    IFS=',' read -r -a patch_list <<<"$patches"
    for p in "${patch_list[@]}"; do
        [ -n "$p" ] || continue
        echo "    applying $p"
        git -C "$work/src" apply --whitespace=nowarn "$REPO_ROOT/$p"
    done

    slices=()
    IFS=',' read -r -a arch_list <<<"$archs"
    for arch in "${arch_list[@]}"; do
        case "$arch" in
            arm64) goarch="arm64" ;;
            x86_64) goarch="amd64" ;;
            *) echo "error: unsupported arch $arch" >&2; exit 1 ;;
        esac
        out="$work/ipatool-$arch"
        echo "    compiling darwin/$goarch..."
        (
            cd "$work/src"
            CGO_ENABLED=1 CC="clang -arch $arch" GOOS=darwin GOARCH="$goarch" GOTOOLCHAIN=auto \
                go build -trimpath \
                -ldflags "-s -w -X github.com/majd/ipatool/v2/cmd.version=${version}" \
                -o "$out" .
        )
        slices+=("$out")
    done

    assembled="$work/ipatool"
    if [ "${#slices[@]}" -eq 1 ]; then
        cp "${slices[0]}" "$assembled"
    else
        lipo -create "${slices[@]}" -output "$assembled"
    fi
    chmod +x "$assembled"

    got_archs=$(lipo -archs "$assembled")
    for want in "${arch_list[@]}"; do
        case " $got_archs " in
            *" $want "*) ;;
            *) echo "error: ipatool missing arch '$want' (got: $got_archs)" >&2; exit 1 ;;
        esac
    done

    mkdir -p "$cache_dir"
    cp "$assembled" "$staged"
    printf '%s' "$FORMAT:$cachekey" >"$cache_dir/.stamp"
fi

cp "$staged" "$DEST"
chmod +x "$DEST"

# For local development on machines with the Developer ID cert installed, sign
# Sources/bin/ipatool with identifier "ipatool" so it shares the existing macOS
# Keychain ACL and never triggers repeated Keychain password prompts.
if [ -z "${CI:-}" ]; then
    sign_id="${CODESIGN_ID:-}"
    if [ -z "$sign_id" ]; then
        sign_id=$(security find-identity -v -p codesigning 2>/dev/null \
            | awk -F'"' '/Developer ID Application:.*N2X78TUUFG/{print $2; exit}' || true)
    fi
    if [ -n "$sign_id" ]; then
        codesign --force --options runtime --timestamp \
            --identifier ipatool \
            --entitlements "$REPO_ROOT/AppDowngrader.entitlements" \
            --sign "$sign_id" "$DEST" 2>/dev/null || true
    fi
fi

printf '    -> %s (%s bytes, archs: %s)\n' \
    "${DEST#"$REPO_ROOT"/}" \
    "$(wc -c <"$DEST" | tr -d ' ')" \
    "$(lipo -archs "$DEST")"

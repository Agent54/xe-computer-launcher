#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
macos_dir="$(cd "$script_dir/../.." && pwd)"
source "$macos_dir/XeConnect.lock"

destination="${1:?usage: stage-xe-connect.sh DESTINATION}"
source_dir="${XE_CONNECT_SOURCE_DIR:-}"

# The launcher runs the agent only on Unix sockets with the preview echo upstream.
verify_preview_support() {
    "$1" serve --help | grep -q -- '--echo-upstream' || {
        echo "xe-connect must support 'serve --echo-upstream' and unix: addresses; update the release pin or build the updated source." >&2
        return 1
    }
}

if [[ -n "$source_dir" ]]; then
    [[ -f "$source_dir/Cargo.toml" ]] || { echo "xe-connect source is missing Cargo.toml: $source_dir" >&2; exit 1; }
    command -v cargo >/dev/null 2>&1 || { echo "Install Rust to build XE_CONNECT_SOURCE_DIR." >&2; exit 1; }
    command -v deno >/dev/null 2>&1 || { echo "Install Deno to build the embedded xe-connect UI." >&2; exit 1; }
    source_dir="$(cd "$source_dir" && pwd)"
    mkdir -p "$(dirname "$destination")"
    destination="$(cd "$(dirname "$destination")" && pwd)/$(basename "$destination")"
    source_version="$(git -C "$source_dir" describe --tags --always --dirty 2>/dev/null || echo local)"
    (cd "$source_dir" && deno task build)
    cp "$source_dir/target/release/xe-connect" "$destination"
    chmod 755 "$destination"
    file "$destination" | grep -q 'Mach-O 64-bit executable arm64'
    verify_preview_support "$destination"
    echo "Built local xe-connect $source_version from $source_dir at $destination"
    exit 0
fi

cache_dir="${XE_CONNECT_CACHE_DIR:-$macos_dir/.build/xe-connect-assets/$XE_CONNECT_RELEASE_TAG}"
asset_dir="${XE_CONNECT_ASSET_DIR:-}"

if [[ -n "$asset_dir" ]]; then
    asset_path="$asset_dir/$XE_CONNECT_ASSET"
else
    mkdir -p "$cache_dir"
    asset_path="$cache_dir/$XE_CONNECT_ASSET"
    if [[ ! -f "$asset_path" ]]; then
        command -v gh >/dev/null 2>&1 || {
            echo "Install and authenticate gh, or set XE_CONNECT_ASSET_DIR." >&2
            exit 1
        }
        temporary_path="$(mktemp "$cache_dir/.download.XXXXXX")"
        trap 'rm -f "$temporary_path"' EXIT
        gh release download "$XE_CONNECT_RELEASE_TAG" \
            --repo "$XE_CONNECT_GITHUB_REPOSITORY" \
            --pattern "$XE_CONNECT_ASSET" --output "$temporary_path" --clobber || {
            echo "Could not download xe-connect release $XE_CONNECT_RELEASE_TAG from $XE_CONNECT_GITHUB_REPOSITORY." >&2
            exit 1
        }
        mv "$temporary_path" "$asset_path"
    fi
fi

[[ -s "$asset_path" ]] || { echo "xe-connect asset is missing or empty: $asset_path" >&2; exit 1; }
actual="$(shasum -a 256 "$asset_path" | awk '{print $1}')"
[[ "$actual" == "$XE_CONNECT_SHA256" ]] || {
    echo "xe-connect checksum mismatch: expected $XE_CONNECT_SHA256, got $actual" >&2
    exit 1
}

extract_dir="$(mktemp -d)"
trap 'rm -rf "$extract_dir"' EXIT
tar -xzf "$asset_path" -C "$extract_dir" ./xe-connect
file "$extract_dir/xe-connect" | grep -q 'Mach-O 64-bit executable arm64'

mkdir -p "$(dirname "$destination")"
cp "$extract_dir/xe-connect" "$destination"
chmod 755 "$destination"
verify_preview_support "$destination"
echo "Staged xe-connect $XE_CONNECT_RELEASE_TAG (SHA-256 $actual) at $destination"

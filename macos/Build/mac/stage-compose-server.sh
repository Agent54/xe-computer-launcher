#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
macos_dir="$(cd "$script_dir/../.." && pwd)"
source "$macos_dir/ComposeServer.lock"

destination="${1:?usage: stage-compose-server.sh DESTINATION [RELAY_DESTINATION]}"
relay_destination="${2:-$(dirname "$destination")/compose-relay}"
source_dir="${COMPOSE_SERVER_SOURCE_DIR:-}"

verify_compose_binary() {
    local help_output
    help_output="$("$1" --no-classic-builder serve --help 2>&1)" || {
        echo "Compose server must support --no-classic-builder; update the release pin or build the updated source." >&2
        return 1
    }
    grep -q -- '--gateway-socket' <<< "$help_output" || {
        echo "Compose server must support --gateway-socket; update the release pin or build the updated source." >&2
        return 1
    }
}

if [[ -n "$source_dir" ]]; then
    [[ -f "$source_dir/go.mod" ]] || { echo "Compose server source is missing go.mod: $source_dir" >&2; exit 1; }
    command -v go >/dev/null 2>&1 || { echo "Install Go to build COMPOSE_SERVER_SOURCE_DIR." >&2; exit 1; }
    source_dir="$(cd "$source_dir" && pwd)"
    mkdir -p "$(dirname "$destination")" "$(dirname "$relay_destination")"
    destination="$(cd "$(dirname "$destination")" && pwd)/$(basename "$destination")"
    relay_destination="$(cd "$(dirname "$relay_destination")" && pwd)/$(basename "$relay_destination")"
    source_version="$(git -C "$source_dir" describe --tags --always --dirty 2>/dev/null || echo local)"
    (
        cd "$source_dir"
        if [[ ! -f server/webui/index.html || "${COMPOSE_REBUILD_WEBUI:-1}" == "1" ]]; then
            make webui
        fi
        go build -trimpath -tags fsnotify \
            -ldflags "-w -X github.com/docker/compose/v5/internal.Version=$source_version" \
            -o "$destination" ./cmd
        GOOS=linux GOARCH=arm64 CGO_ENABLED=0 go build -trimpath \
            -ldflags "-w -s -X github.com/docker/compose/v5/internal.Version=$source_version" \
            -o "$relay_destination" ./cmd/compose-relay
    )
    file "$destination" | grep -q 'Mach-O 64-bit executable arm64'
    file "$relay_destination" | grep -q 'ELF 64-bit LSB executable, ARM aarch64'
    verify_compose_binary "$destination"
    echo "Built local Compose server + relay $source_version from $source_dir"
    exit 0
fi

cache_dir="${COMPOSE_SERVER_CACHE_DIR:-$macos_dir/.build/compose-server-assets/$COMPOSE_SERVER_RELEASE_TAG}"
asset_dir="${COMPOSE_SERVER_ASSET_DIR:-}"

fetch_asset() {
    local asset_name="$1"
    local expected_sha="$2"
    local asset_path
    if [[ -n "$asset_dir" ]]; then
        asset_path="$asset_dir/$asset_name"
    else
        mkdir -p "$cache_dir"
        asset_path="$cache_dir/$asset_name"
        if [[ ! -f "$asset_path" ]]; then
            command -v gh >/dev/null 2>&1 || {
                echo "Install and authenticate gh, or set COMPOSE_SERVER_ASSET_DIR." >&2
                exit 1
            }
            local temporary_path
            temporary_path="$(mktemp "$cache_dir/.download.XXXXXX")"
            if ! gh release download "$COMPOSE_SERVER_RELEASE_TAG" \
                --repo "$COMPOSE_SERVER_GITHUB_REPOSITORY" \
                --pattern "$asset_name" --output "$temporary_path" --clobber; then
                rm -f "$temporary_path"
                echo "Could not download $asset_name ($COMPOSE_SERVER_RELEASE_TAG) from $COMPOSE_SERVER_GITHUB_REPOSITORY." >&2
                exit 1
            fi
            mv "$temporary_path" "$asset_path"
        fi
    fi
    [[ -s "$asset_path" ]] || { echo "Compose asset is missing or empty: $asset_path" >&2; exit 1; }
    local actual
    actual="$(shasum -a 256 "$asset_path" | awk '{print $1}')"
    [[ -n "$expected_sha" && "$actual" == "$expected_sha" ]] || {
        echo "Checksum mismatch for $asset_name: expected ${expected_sha:-<unset>}, got $actual" >&2
        exit 1
    }
    printf '%s\n' "$asset_path"
}

server_asset_path="$(fetch_asset "$COMPOSE_SERVER_ASSET" "$COMPOSE_SERVER_SHA256")"
file "$server_asset_path" | grep -q 'Mach-O 64-bit executable arm64'

relay_asset_path="$(fetch_asset "${COMPOSE_RELAY_ASSET:?Set COMPOSE_RELAY_ASSET in ComposeServer.lock}" "${COMPOSE_RELAY_SHA256:-}")"
file "$relay_asset_path" | grep -q 'ELF 64-bit LSB executable, ARM aarch64'

mkdir -p "$(dirname "$destination")" "$(dirname "$relay_destination")"
cp "$server_asset_path" "$destination"
chmod 755 "$destination"
cp "$relay_asset_path" "$relay_destination"
chmod 755 "$relay_destination"
verify_compose_binary "$destination"
echo "Staged Compose server + relay $COMPOSE_SERVER_RELEASE_TAG"

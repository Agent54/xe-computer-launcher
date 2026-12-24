#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=test-paths.sh
source "$SCRIPT_DIR/test-paths.sh"
readonly TEST_NAME="guest-relay-package"
TEST_ROOT="$(make_safe_test_dir "$MACOS_DIR" "$TEST_NAME")"
readonly TEST_ROOT
trap 'remove_safe_test_dir "$MACOS_DIR" "$TEST_NAME" "$TEST_ROOT"' EXIT

mkdir -p "$TEST_ROOT/build/compose-server" "$TEST_ROOT/build/guest-relay/stale"
printf 'fake linux relay binary\n' > "$TEST_ROOT/build/compose-server/compose-relay"
printf 'stale file\n' > "$TEST_ROOT/build/guest-relay/stale/old"

make --no-print-directory -s -C "$MACOS_DIR" -f "$MACOS_DIR/Makefile" \
    -o compose-server guest-relay DEVELOPMENT_ID=- \
    BUILD_DIR="$TEST_ROOT/build"

stage="$TEST_ROOT/build/guest-relay"
[[ ! -e "$stage/stale" ]]
cmp "$TEST_ROOT/build/compose-server/compose-relay" "$stage/compose-relay"
cmp "$MACOS_DIR/Runtime/vm/start-relay.sh" "$stage/start-relay.sh"
[[ -x "$stage/compose-relay" && -x "$stage/start-relay.sh" ]]
(
    cd "$stage"
    shasum -a 256 --check checksums.txt
)
printf 'PASS: guest relay staging replaces stale files and verifies checksums\n'

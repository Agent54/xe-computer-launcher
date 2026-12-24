#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=Integration/test-paths.sh
source "$SCRIPT_DIR/Integration/test-paths.sh"
cd "$MACOS_DIR"

swift_compiler="$(/usr/bin/xcrun --find swiftc)"
/usr/bin/xcode-select --print-path
/usr/bin/xcrun swift --version
echo "Swift compiler: $swift_compiler"

# This suite uses Swift Testing exclusively. CLT has no XCTest runner.
test_args=(test --configuration "${BUILD_CONFIG:-debug}" --disable-xctest --enable-swift-testing)
developer_root="$(cd -P "$(dirname "$swift_compiler")/../.." && pwd -P)"
frameworks_dir="$developer_root/Library/Developer/Frameworks"
if [[ -d "$frameworks_dir/Testing.framework" ]]; then
  # SwiftPM 6.3 discovers CLT's Testing.framework but emits -I/-L for its
  # containing directory. Supply framework search paths and the runtime path.
  echo "Swift Testing frameworks: $frameworks_dir"
  test_args+=(
    -Xswiftc -F -Xswiftc "$frameworks_dir"
    -Xlinker -F -Xlinker "$frameworks_dir"
    -Xlinker -rpath -Xlinker "$frameworks_dir"
    -Xlinker -rpath -Xlinker "$developer_root/Library/Developer/usr/lib"
  )
fi

/bin/bash "$MACOS_DIR/Tests/Integration/test-install-targets.sh"
/bin/bash "$MACOS_DIR/Tests/Integration/test-build-graph.sh"
/bin/bash "$MACOS_DIR/Tests/Integration/test-guest-relay-package.sh"

# Actions annotations highlight failures in the log and include the exact
# diagnostic in the run's native summary. pipefail preserves Swift's exit status.
/usr/bin/xcrun swift "${test_args[@]}" "$@" 2>&1 | while IFS= read -r line || [[ -n "$line" ]]; do
  if [[ "${GITHUB_ACTIONS:-}" == true && ( "$line" == ✘* || "$line" == error:* || "$line" =~ ^.+:[0-9]+:[0-9]+:\ error: ) ]]; then
    line="${line//%/%25}"
    line="${line//$'\r'/%0D}"
    printf '::error::%s\n' "$line"
  else
    printf '%s\n' "$line"
  fi
done

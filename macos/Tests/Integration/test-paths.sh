#!/bin/bash
# Shared path resolution and temp-directory lifecycle invariants for launcher
# shell tests. Fails closed rather than ever operating on or deleting a folder
# outside a dedicated, marker-verified temp test directory.

verify_macos_dir() {
    local dir="${1:?usage: verify_macos_dir DIR}"
    [[ -n "$dir" && "$dir" != "/" && ! -L "$dir" && \
       "$(basename "$dir")" == "macos" && \
       -f "$dir/Package.swift" && \
       -f "$dir/Makefile" && \
       -d "$dir/Sources/macos" && \
       -d "$dir/Tests/Integration" ]] || {
        printf 'Refusing unverified macos directory: %s\n' "$dir" >&2
        return 1
    }
}

MACOS_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
verify_macos_dir "$MACOS_DIR"
readonly MACOS_DIR

make_safe_test_dir() {
    local macos_dir="${1:?usage: make_safe_test_dir MACOS_DIR TEST_NAME}"
    local test_name="${2:?usage: make_safe_test_dir MACOS_DIR TEST_NAME}"
    verify_macos_dir "$macos_dir" || return 1
    [[ "$test_name" =~ ^[a-z0-9-]+$ ]] || {
        printf 'Invalid test directory name: %s\n' "$test_name" >&2
        return 1
    }
    local parent="$macos_dir/.build/xe-test-tmp"
    mkdir -p "$parent"
    [[ ! -L "$parent" && -d "$parent" ]] || {
        printf 'Test temp parent is not a real directory: %s\n' "$parent" >&2
        return 1
    }
    local raw dir
    raw="$(mktemp -d "$parent/xe-test-${test_name}.XXXXXXXX")" || return 1
    dir="${raw}.xe-test-tmp"
    mv "$raw" "$dir" || {
        rmdir "$raw" 2>/dev/null || true
        return 1
    }
    printf '%s\n' "$test_name" > "$dir/.xe-test-temp-dir" || return 1
    printf '%s\n' "$dir"
}

remove_safe_test_dir() {
    local macos_dir="${1:-}"
    local test_name="${2:-}"
    local dir="${3:-}"
    verify_macos_dir "$macos_dir" || return 1
    [[ "$test_name" =~ ^[a-z0-9-]+$ ]] || {
        printf 'Refusing cleanup with invalid test name: %s\n' "$test_name" >&2
        return 1
    }
    local expected_parent="$macos_dir/.build/xe-test-tmp"
    [[ -n "$dir" && ! -L "$expected_parent" && -d "$expected_parent" ]] || {
        printf 'Refusing cleanup: invalid test parent %s\n' "$expected_parent" >&2
        return 1
    }
    [[ "$dir" == "$expected_parent/"* && "$dir" != *"/../"* && "$dir" != *"/.." ]] || {
        printf 'Refusing cleanup outside %s: %s\n' "$expected_parent" "$dir" >&2
        return 1
    }
    local base
    base="$(basename "$dir")"
    [[ "$dir" == "$expected_parent/$base" && "$base" =~ ^xe-test-${test_name}\.[A-Za-z0-9]{8}\.xe-test-tmp$ ]] || {
        printf 'Refusing cleanup outside %s: %s\n' "$expected_parent" "$dir" >&2
        return 1
    }
    [[ ! -L "$dir" && -d "$dir" ]] || {
        printf 'Refusing cleanup: target is not a real directory: %s\n' "$dir" >&2
        return 1
    }
    local sentinel="$dir/.xe-test-temp-dir"
    [[ ! -L "$sentinel" && -f "$sentinel" && "$(cat "$sentinel")" == "$test_name" ]] || {
        printf 'Refusing cleanup: missing or mismatched sentinel in %s\n' "$dir" >&2
        return 1
    }
    rm -rf -- "$dir"
}

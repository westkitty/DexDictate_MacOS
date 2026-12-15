#!/bin/bash
# Proves build/package is separated from install and that packaging preserves
# historical releases. Sources build.sh (functions only; its build flow is guarded
# to run only when executed directly). Portable: runs on macOS and Linux.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASSES=0
FAILURES=0

pass() { printf 'PASS: %s\n' "$1"; PASSES=$((PASSES + 1)); }
failed() { printf 'FAIL: %s\n' "$1"; FAILURES=$((FAILURES + 1)); }

# Run a snippet in a fresh subshell with build.sh sourced; prints its stdout.
in_build_env() {
    (
        set +e
        # shellcheck disable=SC1091
        source "$ROOT_DIR/build.sh"
        set -e
        eval "$1"
    )
}

install_decision() {
    in_build_env "parse_args $1 >/dev/null; if wants_install; then echo install; else echo none; fi" 2>/dev/null
}

expect_decision() {
    local args="$1" expected="$2" actual
    actual="$(install_decision "$args" || echo error)"
    if [ "$actual" = "$expected" ]; then
        pass "build.sh $args -> $expected"
    else
        failed "build.sh $args -> expected $expected, got $actual"
    fi
}

expect_decision "" install
expect_decision "--release" none
expect_decision "--release --install" install
expect_decision "--release --user" install
expect_decision "--no-install" none
expect_decision "--release --no-install" none

if in_build_env "parse_args --no-install --install" >/dev/null 2>&1; then
    failed "--no-install with --install must be rejected"
else
    pass "--no-install with --install is rejected"
fi

# Version drift gate against the real repo files.
if in_build_env "validate_version_consistency" >/dev/null 2>&1; then
    pass "VERSION matches source Info.plist and template is templated"
else
    failed "validate_version_consistency failed on the committed repo files"
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

cp "$ROOT_DIR/Sources/DexDictate/Info.plist" "$TMP/Info.plist"
echo "9.9.9" > "$TMP/VERSION"
if in_build_env "VERSION_FILE='$TMP/VERSION'; SOURCE_INFO_PLIST='$TMP/Info.plist'; validate_version_consistency" >/dev/null 2>&1; then
    failed "version drift (VERSION=9.9.9) was not detected"
else
    pass "version drift is detected"
fi

# Historical releases: existing artifacts for this version block packaging; other
# versions' artifacts are never touched.
mkdir -p "$TMP/rel"
echo old > "$TMP/rel/DexDictate-1.0.0-macos-arm64.zip"
if in_build_env "RELEASE_DIR='$TMP/rel'; ensure_release_artifacts_absent DexDictate-2.0.0-macos-arm64.zip" >/dev/null 2>&1; then
    pass "packaging a new version is allowed alongside historical artifacts"
else
    failed "packaging a new version was refused"
fi
if in_build_env "RELEASE_DIR='$TMP/rel'; ensure_release_artifacts_absent DexDictate-1.0.0-macos-arm64.zip" >/dev/null 2>&1; then
    failed "existing artifact for the same version would be overwritten"
else
    pass "existing artifact for the same version is never overwritten"
fi
[ "$(cat "$TMP/rel/DexDictate-1.0.0-macos-arm64.zip")" = "old" ] && pass "historical artifact left intact" || failed "historical artifact modified"

if grep -nE 'rm -f[^#]*RELEASE_DIR' "$ROOT_DIR/build.sh" >/dev/null; then
    failed "build.sh still deletes files in RELEASE_DIR"
else
    pass "build.sh has no rm against RELEASE_DIR"
fi

printf '\n%d passed, %d failed\n' "$PASSES" "$FAILURES"
[ "$FAILURES" -eq 0 ]

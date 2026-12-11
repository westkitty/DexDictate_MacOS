#!/usr/bin/env bash
# Runs strict SwiftLint against the committed baseline from ANY checkout path.
#
# SwiftLint keys baseline entries by absolute file URL (realm/SwiftLint#5599). The
# committed .swiftlint-baseline.json was generated at GitHub Actions' checkout path,
# so from any other clone it suppresses nothing and `make lint` showed all historical
# debt. This wrapper rewrites ONLY that path prefix to the current checkout in a
# temporary copy. Rule IDs, line text and everything else used for matching are
# untouched, so a new violation is still reported and still fails --strict.
#
# Usage: scripts/swiftlint_portable.sh [extra swiftlint lint args]
#        scripts/swiftlint_portable.sh --rewrite-only OUT.json   (no swiftlint needed)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

BASELINE=".swiftlint-baseline.json"
CANONICAL_ROOT="/Users/runner/work/DexDictate_MacOS/DexDictate_MacOS"
LINT_ROOT="${DEXDICTATE_LINT_ROOT:-$ROOT}"

command -v jq >/dev/null 2>&1 || { echo "error: jq is required" >&2; exit 1; }
[ -f "$BASELINE" ] || { echo "error: $BASELINE not found" >&2; exit 1; }

rewrite_baseline() {
    local out="$1"
    # SwiftLint builds these from URL(fileURLWithPath:), which percent-encodes spaces.
    local encoded_root="${LINT_ROOT// /%20}"
    jq --arg from "file://$CANONICAL_ROOT/" --arg to "file://$encoded_root/" '
        map(.violation.location.file |= (
            if type == "string" and startswith($from) then $to + ltrimstr($from) else . end
        ))
    ' "$BASELINE" > "$out"
    local total rewritten
    total="$(jq 'length' "$out")"
    rewritten="$(jq --arg to "file://$encoded_root/" '[.[] | select(.violation.location.file | startswith($to))] | length' "$out")"
    if [ "$total" != "$rewritten" ]; then
        echo "error: only $rewritten of $total baseline entries map into $LINT_ROOT" >&2
        exit 1
    fi
}

if [ "${1:-}" = "--rewrite-only" ]; then
    rewrite_baseline "${2:?output path required}"
    exit 0
fi

command -v swiftlint >/dev/null 2>&1 || {
    echo "error: swiftlint is not installed (expected $(cat .swiftlint-version 2>/dev/null || echo unknown))" >&2
    exit 1
}

TMP_BASELINE="$(mktemp "${TMPDIR:-/tmp}/swiftlint-baseline.XXXXXX")"
trap 'rm -f "$TMP_BASELINE"' EXIT
rewrite_baseline "$TMP_BASELINE"

swiftlint lint --strict --baseline "$TMP_BASELINE" "$@"

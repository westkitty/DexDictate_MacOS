#!/bin/bash
# Runs the live-streaming provider tests that CI always skips (no Nemotron/Parakeet
# models, no Speech Recognition permission on GitHub runners) and reports each test
# as passed, failed or SKIPPED. Skipped is not passed: a skip here means this Mac is
# also missing the model or permission that test needs.
#
# Run from the repository root on the Mac. Read-only: it builds and runs tests only.
# Usage: scripts/run_live_provider_tests.sh [output-dir]
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
[ "$(uname -s)" = "Darwin" ] || { echo "This script must run on the Mac." >&2; exit 1; }

OUT_DIR="${1:-$ROOT/artifacts/live-provider-tests}"
mkdir -p "$OUT_DIR"
LOG="$OUT_DIR/live-provider-tests-$(date +%Y%m%dT%H%M%S).log"
FILTER='LiveStreamingStatusVocabularyTests|NemotronDirectManagerDiagnosticTests|NemotronRealAudioPartialPipelineTests|TranscriptionProviderRegistryAutoLoadTests'

{
    echo "commit: $(git rev-parse HEAD)"
    echo "macOS: $(sw_vers -productVersion) ($(uname -m))"
    echo "swift: $(swift --version 2>&1 | head -1)"
    for d in "$HOME/Library/Application Support/FluidAudio/Models" "$HOME/Library/Application Support/DexDictate/Models"; do
        if [ -d "$d" ]; then echo "models: $d"; ls -1 "$d" | sed 's/^/  /'; else echo "models: (absent) $d"; fi
    done
    echo ""
} | tee "$LOG"

set +e
swift test --filter "$FILTER" 2>&1 | tee -a "$LOG"
status=${PIPESTATUS[0]}
set -e

echo "" | tee -a "$LOG"
echo "== Per-test outcome" | tee -a "$LOG"
grep -E "Test Case '.*' (passed|failed|skipped)" "$LOG" \
    | sed -E "s/.*Test Case '-\[DexDictateTests\.([A-Za-z]+) ([A-Za-z0-9_]+)\]' (passed|failed|skipped).*/\3  \1.\2/" \
    | sort | tee -a "$LOG"
grep -E "Executed [0-9]+ tests" "$LOG" | tail -1 | tee -a "$LOG"
echo "Skip reasons:" | tee -a "$LOG"
grep -iE "skipped|XCTSkip" "$LOG" | grep -vE "Test Case|Executed" | sort -u | head -20 | tee -a "$LOG"
echo ""
echo "Full log: $LOG"
exit "$status"

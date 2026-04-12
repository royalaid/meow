#!/usr/bin/env bash
# Run all PSM V2 Forktender integration tests
#
# Usage: ./run-all.sh [options] [test-name]
#   No args:    run all tests
#   test-name:  run a specific test (e.g., "deposit", "withdrawal", "sweep")
#
# Options:
#   --cleanup   Delete VNets after run (default: leave for reuse)
#   --fresh     Force re-create VNets (delete existing + create new)
set -euo pipefail

RUNNER_DIR="$(cd "$(dirname "$0")" && pwd)"

# ── Parse flags ──────────────────────────────────────────────────────────────
FILTER="all"
for arg in "$@"; do
  case "$arg" in
    --cleanup) export HARNESS_CLEANUP=true ;;
    --fresh)   export HARNESS_FRESH=true ;;
    -*)        echo "Unknown flag: $arg"; exit 1 ;;
    *)         FILTER="$arg" ;;
  esac
done

source "$RUNNER_DIR/lib/harness.sh"

SUITE_FAILURES=0

echo "╔══════════════════════════════════════════════════════╗"
echo "║  PSM V2 Forktender Integration Tests                ║"
echo "╚══════════════════════════════════════════════════════╝"
echo ""

# VNets are created lazily by each test file via ensure_base_vnet / ensure_mainnet_vnet.
# No upfront creation needed — first test file to need a chain creates it.

# ── Run test files ───────────────────────────────────────────────────────────

run_test_file() {
  local file="$1"
  local name
  name=$(basename "$file" .sh | sed 's/^test-//')
  if [[ "$FILTER" != "all" && "$FILTER" != "$name" ]]; then
    return 0
  fi
  echo ""
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  echo " Running: $name"
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  # Each test file gets a fresh VNet. Tenderly Starter VNets have a 50-block cap
  # that doesn't reset on evm_revert, so a single VNet can't survive all files.
  # Clear state so ensure_base_vnet creates a new one (deletes old by slug first).
  export BASE_VNET_URL="" MAINNET_VNET_URL=""
  export BASE_VNET_ID="" MAINNET_VNET_ID=""
  export BASE_FUNDED_SNAPSHOT="" MAINNET_FUNDED_SNAPSHOT=""
  export HARNESS_FRESH=true
  export HARNESS_CLEANUP
  # Don't let a failing test file abort the whole suite
  set +e
  bash "$file"
  local rc=$?
  set -e
  if [[ $rc -ne 0 ]]; then
    SUITE_FAILURES=$((SUITE_FAILURES + 1))
  fi
}

for test_file in \
  "$RUNNER_DIR/test-deposit.sh" \
  "$RUNNER_DIR/test-withdrawal.sh" \
  "$RUNNER_DIR/test-sweep.sh" \
  "$RUNNER_DIR/test-evacuation.sh" \
  "$RUNNER_DIR/test-force-settle.sh" \
  "$RUNNER_DIR/test-upgrade.sh" \
  "$RUNNER_DIR/test-access-control.sh" \
  "$RUNNER_DIR/test-fees-and-decimals.sh" \
  "$RUNNER_DIR/test-limits-and-admin.sh" \
  "$RUNNER_DIR/test-cross-psm.sh" \
; do
  if [[ -f "$test_file" ]]; then
    run_test_file "$test_file"
  fi
done

# Cleanup happens via _harness_exit trap (only if --cleanup was passed)

if [[ $SUITE_FAILURES -gt 0 ]]; then
  echo ""
  echo "════════════════════════════════════════════════════"
  echo " $SUITE_FAILURES test file(s) had failures"
  echo "════════════════════════════════════════════════════"
  exit 1
fi

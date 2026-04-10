#!/usr/bin/env bash
# Run all PSM V2 Forktender integration tests
# Usage: ./run-all.sh [test-name]
#   No args: run all tests
#   test-name: run a specific test (e.g., "deposit", "withdrawal", "sweep")
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/lib/harness.sh"

# Cleanup on exit
trap cleanup EXIT

echo "╔══════════════════════════════════════════════════════╗"
echo "║  PSM V2 Forktender Integration Tests                ║"
echo "╚══════════════════════════════════════════════════════╝"
echo ""

# ── Create VNets ─────────────────────────────────────────────────────────────
create_base_vnet "psm-v2-base-tests"
create_mainnet_vnet "psm-v2-mainnet-tests"

# Fund owner, test accounts, and PSMs on both VNets
echo -e "${BLUE}[harness]${NC} Funding accounts..."
fund_owner "$BASE_VNET_URL"
fund_owner "$MAINNET_VNET_URL"
fund_test_user "$BASE_VNET_URL"    "$TEST_USER_1"
fund_test_user "$BASE_VNET_URL"    "$TEST_USER_2"
fund_test_user "$MAINNET_VNET_URL" "$TEST_USER_1"
fund_test_user "$MAINNET_VNET_URL" "$TEST_USER_2"
fund_eth "$BASE_VNET_URL" "$TEST_GUARDIAN" 10
fund_eth "$MAINNET_VNET_URL" "$TEST_GUARDIAN" 10
# PSMs need MAI liquidity to distribute to depositors
fund_psms_with_mai "$BASE_VNET_URL"
fund_psms_with_mai "$MAINNET_VNET_URL"
echo -e "${GREEN}[harness]${NC} Accounts funded"
echo ""

# ── Determine which tests to run ─────────────────────────────────────────────
FILTER="${1:-all}"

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
  # Export VNet URLs so test scripts can access them
  export BASE_VNET_URL MAINNET_VNET_URL
  bash "$file"
}

# Run test files in order
for test_file in \
  "$SCRIPT_DIR/test-deposit.sh" \
  "$SCRIPT_DIR/test-withdrawal.sh" \
  "$SCRIPT_DIR/test-sweep.sh" \
  "$SCRIPT_DIR/test-evacuation.sh" \
  "$SCRIPT_DIR/test-force-settle.sh" \
  "$SCRIPT_DIR/test-upgrade.sh" \
  "$SCRIPT_DIR/test-access-control.sh" \
  "$SCRIPT_DIR/test-fees-and-decimals.sh" \
  "$SCRIPT_DIR/test-limits-and-admin.sh" \
  "$SCRIPT_DIR/test-cross-psm.sh" \
; do
  if [[ -f "$test_file" ]]; then
    run_test_file "$test_file"
  fi
done

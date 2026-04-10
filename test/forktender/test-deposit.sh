#!/usr/bin/env bash
# Unit 2: Deposit & USDC→MAI swap tests
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/lib/harness.sh"

# Ensure VNet exists (creates one in standalone mode, no-op if run-all.sh set it)
ensure_base_vnet

# Use first Base PSM as the primary test target
PSM="$BASE_GAUNTLET_PRIME_PSM"
URL="$BASE_VNET_URL"
USDC="$BASE_USDC"
MAI="$BASE_MAI"

# ── Helpers ──────────────────────────────────────────────────────────────────

setup_deposit() {
  fund_test_user "$URL" "$TEST_USER_1"
  approve "$URL" "$TEST_USER_1" "$USDC" "$PSM" "$(cast max-uint)"
}

# ── Tests ────────────────────────────────────────────────────────────────────

test_deposit_1000_usdc() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_deposit

  local mai_before
  mai_before=$(balance_of "$URL" "$MAI" "$TEST_USER_1")

  # Deposit 1000 USDC (1000e6 = 1000000000)
  psm_send "$URL" "$TEST_USER_1" "$PSM" "deposit(uint256)" 1000000000 >/dev/null

  local mai_after
  mai_after=$(balance_of "$URL" "$MAI" "$TEST_USER_1")

  # Fee is max(0% of 1000e6, 1e6) = 1e6 ($1 minimum)
  # Net USDC deposited = 1000e6 - 1e6 = 999e6
  # MAI received = 999e6 * 1e12 = 999e18 (scaled from 6 to 18 decimals)
  # But actual conversion goes through Beefy vault share price, so just check MAI increased
  local mai_diff
  mai_diff=$(uint_sub "$(normalize "$mai_after")" "$(normalize "$mai_before")")
  assert_gt "$mai_diff" 0 "MAI balance should increase after deposit"

  revert_snapshot "$URL" "$snap"
}

test_deposit_10000_usdc() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_deposit

  local liq_before
  liq_before=$(psm_call "$URL" "$PSM" "totalStableLiquidity()(uint256)")

  psm_send "$URL" "$TEST_USER_1" "$PSM" "deposit(uint256)" 10000000000 >/dev/null

  local liq_after
  liq_after=$(psm_call "$URL" "$PSM" "totalStableLiquidity()(uint256)")

  # totalStableLiquidity should increase by the net deposit (10000e6 - 1e6 fee)
  local liq_diff
  liq_diff=$(uint_sub "$(normalize "$liq_after")" "$(normalize "$liq_before")")
  assert_gt "$liq_diff" 0 "totalStableLiquidity should increase after deposit"

  revert_snapshot "$URL" "$snap"
}

test_deposit_checks_beefy_shares() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_deposit

  local gem="$BASE_GAUNTLET_PRIME_GEM"
  local shares_before
  shares_before=$(balance_of "$URL" "$gem" "$PSM")

  psm_send "$URL" "$TEST_USER_1" "$PSM" "deposit(uint256)" 5000000000 >/dev/null

  local shares_after
  shares_after=$(balance_of "$URL" "$gem" "$PSM")

  local shares_diff
  shares_diff=$(uint_sub "$(normalize "$shares_after")" "$(normalize "$shares_before")")
  assert_gt "$shares_diff" 0 "Beefy vault shares should increase after deposit"

  revert_snapshot "$URL" "$snap"
}

test_deposit_updates_available_for_withdrawal() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_deposit

  local avail_before
  avail_before=$(psm_call "$URL" "$PSM" "availableForWithdrawal()(uint256)")

  psm_send "$URL" "$TEST_USER_1" "$PSM" "deposit(uint256)" 5000000000 >/dev/null

  local avail_after
  avail_after=$(psm_call "$URL" "$PSM" "availableForWithdrawal()(uint256)")

  local avail_diff
  avail_diff=$(uint_sub "$(normalize "$avail_after")" "$(normalize "$avail_before")")
  assert_gt "$avail_diff" 0 "availableForWithdrawal should increase after deposit"

  revert_snapshot "$URL" "$snap"
}

test_deposit_zero_reverts() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_deposit

  if expect_revert "$URL" "$TEST_USER_1" "$PSM" "deposit(uint256)" 0; then
    true  # expected
  else
    return 1  # should have reverted
  fi

  revert_snapshot "$URL" "$snap"
}

test_deposit_no_approval_reverts() {
  local snap
  snap=$(take_snapshot "$URL")
  # Fund user but do NOT approve
  fund_test_user "$URL" "$TEST_USER_1"

  if expect_revert "$URL" "$TEST_USER_1" "$PSM" "deposit(uint256)" 1000000000; then
    true
  else
    return 1
  fi

  revert_snapshot "$URL" "$snap"
}

test_deposit_when_paused_reverts() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_deposit

  # Pause the deposit function
  local deposit_selector
  deposit_selector=$(cast sig "deposit(uint256)")
  psm_send "$URL" "$PSM_OWNER" "$PSM" "setPaused(bytes4,bool)" "$deposit_selector" true >/dev/null

  if expect_revert "$URL" "$TEST_USER_1" "$PSM" "deposit(uint256)" 1000000000; then
    true
  else
    # Unpause before reverting snapshot (not strictly needed with revert, but clean)
    return 1
  fi

  revert_snapshot "$URL" "$snap"
}

test_deposit_exceeding_max_reverts() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_deposit

  # Set maxDeposit to a small value
  psm_send "$URL" "$PSM_OWNER" "$PSM" "updateMax(uint256,uint256)" 100000000 "$(cast max-uint)" >/dev/null

  # Try to deposit more than max
  if expect_revert "$URL" "$TEST_USER_1" "$PSM" "deposit(uint256)" 200000000; then
    true
  else
    return 1
  fi

  revert_snapshot "$URL" "$snap"
}

# ── Run ──────────────────────────────────────────────────────────────────────

run_test test_deposit_1000_usdc
run_test test_deposit_10000_usdc
run_test test_deposit_checks_beefy_shares
run_test test_deposit_updates_available_for_withdrawal
run_test test_deposit_zero_reverts
run_test test_deposit_no_approval_reverts
run_test test_deposit_when_paused_reverts
run_test test_deposit_exceeding_max_reverts

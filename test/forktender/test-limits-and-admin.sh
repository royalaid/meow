#!/usr/bin/env bash
# Unit 5: Limits, reserves, and admin operations tests
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/lib/harness.sh"

# Ensure VNet exists (creates one in standalone mode, no-op if run-all.sh set it)
ensure_base_vnet

PSM="$BASE_GAUNTLET_PRIME_PSM"
URL="$BASE_VNET_URL"
USDC="$BASE_USDC"
MAI="$BASE_MAI"

# ── Helpers ──────────────────────────────────────────────────────────────────

setup_user_with_approval() {
  local amount="${1:-1000000000000}"  # default 1M USDC
  fund_test_user "$URL" "$TEST_USER_1"
  approve "$URL" "$TEST_USER_1" "$USDC" "$PSM" "$(cast max-uint)"
  approve "$URL" "$TEST_USER_1" "$MAI" "$PSM" "$(cast max-uint)"
}

deposit_as_user() {
  local amount="$1"
  psm_send "$URL" "$TEST_USER_1" "$PSM" "deposit(uint256)" "$amount" >/dev/null
}

# ── Tests ────────────────────────────────────────────────────────────────────

# 1. updateMax then deposit within new limit succeeds
test_update_max_deposit_within_limit() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_user_with_approval

  # Set maxDeposit=5000e6, maxWithdraw=5000e6
  psm_send "$URL" "$PSM_OWNER" "$PSM" "updateMax(uint256,uint256)" 5000000000 5000000000 >/dev/null

  # Verify view functions reflect the update
  local max_dep
  max_dep=$(psm_call "$URL" "$PSM" "maxDeposit()(uint256)")
  assert_eq "$(normalize "$max_dep")" "5000000000" "maxDeposit should be 5000e6"

  local max_wd
  max_wd=$(psm_call "$URL" "$PSM" "maxWithdraw()(uint256)")
  assert_eq "$(normalize "$max_wd")" "5000000000" "maxWithdraw should be 5000e6"

  # Deposit 4000 USDC (within limit) should succeed
  deposit_as_user 4000000000

  local mai_bal
  mai_bal=$(balance_of "$URL" "$MAI" "$TEST_USER_1")
  assert_gt "$(normalize "$mai_bal")" 0 "User should receive MAI after deposit within limit"

  revert_snapshot "$URL" "$snap"
}

# 2. Deposit exceeding maxDeposit should revert
test_deposit_exceeds_max_reverts() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_user_with_approval

  # Set maxDeposit=5000e6
  psm_send "$URL" "$PSM_OWNER" "$PSM" "updateMax(uint256,uint256)" 5000000000 "$(cast max-uint)" >/dev/null

  # Try to deposit 6000 USDC (exceeds limit)
  if expect_revert "$URL" "$TEST_USER_1" "$PSM" "deposit(uint256)" 6000000000; then
    true
  else
    return 1
  fi

  revert_snapshot "$URL" "$snap"
}

# 3. claimFees after deposit that generated fees
test_claim_fees_after_deposit() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_user_with_approval
  fund_owner "$URL"

  # Deposit 1000 USDC — minimum $1 fee applies (0 bps deposit fee, $1 min)
  deposit_as_user 1000000000

  # Check that fees accumulated
  local fees
  fees=$(psm_call "$URL" "$PSM" "collectedFees()(uint256)")
  assert_gt "$(normalize "$fees")" 0 "collectedFees should be > 0 after deposit"

  # Record owner USDC balance before claiming
  local owner_usdc_before
  owner_usdc_before=$(balance_of "$URL" "$USDC" "$PSM_OWNER")

  # Owner claims fees
  psm_send "$URL" "$PSM_OWNER" "$PSM" "claimFees()" >/dev/null

  # Owner USDC balance should increase
  local owner_usdc_after
  owner_usdc_after=$(balance_of "$URL" "$USDC" "$PSM_OWNER")

  local owner_diff
  owner_diff=$(uint_sub "$(normalize "$owner_usdc_after")" "$(normalize "$owner_usdc_before")")
  assert_gt "$owner_diff" 0 "Owner USDC balance should increase after claimFees"

  # Fees should be cleared
  local fees_after
  fees_after=$(psm_call "$URL" "$PSM" "collectedFees()(uint256)")
  assert_eq "$(normalize "$fees_after")" "0" "collectedFees should be 0 after claim"

  revert_snapshot "$URL" "$snap"
}

# 4. withdrawMAI when excess MAI exists
test_withdraw_mai_excess() {
  local snap
  snap=$(take_snapshot "$URL")
  fund_owner "$URL"

  # Fund PSM with extra MAI directly (not through deposit)
  local extra_mai="5000000000000000000000"  # 5000e18
  fund_erc20 "$URL" "$MAI" "$PSM" "$extra_mai"

  # Record owner MAI balance before
  local owner_mai_before
  owner_mai_before=$(balance_of "$URL" "$MAI" "$PSM_OWNER")

  # Owner withdraws excess MAI
  psm_send "$URL" "$PSM_OWNER" "$PSM" "withdrawMAI()" >/dev/null

  # Owner MAI balance should increase
  local owner_mai_after
  owner_mai_after=$(balance_of "$URL" "$MAI" "$PSM_OWNER")

  local mai_diff
  mai_diff=$(uint_sub "$(normalize "$owner_mai_after")" "$(normalize "$owner_mai_before")")
  assert_gt "$mai_diff" 0 "Owner MAI balance should increase after withdrawMAI"

  revert_snapshot "$URL" "$snap"
}

# 5. setMinimumReserves prevents withdrawal that would breach minimum
test_minimum_reserves_blocks_withdrawal() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_user_with_approval
  fund_owner "$URL"

  # Deposit 10000 USDC to establish liquidity
  deposit_as_user 10000000000

  # Set minimum reserves to 8000e6
  psm_send "$URL" "$PSM_OWNER" "$PSM" "setMinimumReserves(uint256)" 8000000000 >/dev/null

  # Verify view function
  local min_res
  min_res=$(psm_call "$URL" "$PSM" "minimumReserves()(uint256)")
  assert_eq "$(normalize "$min_res")" "8000000000" "minimumReserves should be 8000e6"

  # Schedule withdrawal of 5000 MAI worth (~5000 USDC)
  # After withdrawal, only ~5000 USDC would remain, which is < 8000 minimum reserves
  local withdraw_mai="5000000000000000000000"  # 5000e18
  psm_send "$URL" "$TEST_USER_1" "$PSM" "scheduleWithdraw(uint256)" "$withdraw_mai" >/dev/null

  # Advance past the 3-day delay
  advance_time "$URL" $((THREE_DAYS_SECONDS + 1))

  # Withdraw should revert because it would breach minimum reserves
  if expect_revert "$URL" "$TEST_USER_1" "$PSM" "withdraw()"; then
    true
  else
    return 1
  fi

  revert_snapshot "$URL" "$snap"
}

# 6. withdrawMAI when all MAI reserved for queued withdrawals
test_withdraw_mai_all_reserved() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_user_with_approval
  fund_owner "$URL"

  # Deposit to get MAI
  deposit_as_user 5000000000

  # Schedule withdrawal so MAI is queued
  local mai_bal
  mai_bal=$(balance_of "$URL" "$MAI" "$TEST_USER_1")
  psm_send "$URL" "$TEST_USER_1" "$PSM" "scheduleWithdraw(uint256)" "$mai_bal" >/dev/null

  # Owner tries to withdrawMAI — no excess should be available
  local owner_mai_before
  owner_mai_before=$(balance_of "$URL" "$MAI" "$PSM_OWNER")

  # This may either revert or succeed with 0 transfer
  if psm_send "$URL" "$PSM_OWNER" "$PSM" "withdrawMAI()" >/dev/null 2>&1; then
    # If it succeeded, owner MAI should not have increased
    local owner_mai_after
    owner_mai_after=$(balance_of "$URL" "$MAI" "$PSM_OWNER")
    local mai_diff
    mai_diff=$(uint_sub "$(normalize "$owner_mai_after")" "$(normalize "$owner_mai_before")")
    assert_eq "$mai_diff" "0" "Owner should receive 0 MAI when all is reserved"
  else
    true  # reverted, also acceptable
  fi

  revert_snapshot "$URL" "$snap"
}

# 7. claimFees as non-owner should revert
test_claim_fees_non_owner_reverts() {
  local snap
  snap=$(take_snapshot "$URL")
  fund_eth "$URL" "$TEST_USER_1" 10

  if expect_revert "$URL" "$TEST_USER_1" "$PSM" "claimFees()"; then
    true
  else
    return 1
  fi

  revert_snapshot "$URL" "$snap"
}

# 8. updateMax as non-owner should revert
test_update_max_non_owner_reverts() {
  local snap
  snap=$(take_snapshot "$URL")
  fund_eth "$URL" "$TEST_USER_1" 10

  if expect_revert "$URL" "$TEST_USER_1" "$PSM" "updateMax(uint256,uint256)" 1000000000 1000000000; then
    true
  else
    return 1
  fi

  revert_snapshot "$URL" "$snap"
}

# 9. setMinimumReserves as non-owner should revert
test_set_minimum_reserves_non_owner_reverts() {
  local snap
  snap=$(take_snapshot "$URL")
  fund_eth "$URL" "$TEST_USER_1" 10

  if expect_revert "$URL" "$TEST_USER_1" "$PSM" "setMinimumReserves(uint256)" 1000000000; then
    true
  else
    return 1
  fi

  revert_snapshot "$URL" "$snap"
}

# ── Run ──────────────────────────────────────────────────────────────────────

run_test test_update_max_deposit_within_limit
run_test test_deposit_exceeds_max_reverts
run_test test_claim_fees_after_deposit
run_test test_withdraw_mai_excess
run_test test_minimum_reserves_blocks_withdrawal
run_test test_withdraw_mai_all_reserved
run_test test_claim_fees_non_owner_reverts
run_test test_update_max_non_owner_reverts
run_test test_set_minimum_reserves_non_owner_reverts

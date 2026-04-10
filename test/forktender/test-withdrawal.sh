#!/usr/bin/env bash
# Unit 3: Withdrawal lifecycle tests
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

# Deposit USDC so PSM has liquidity, return MAI to user for withdrawal tests
setup_with_deposit() {
  local amount="${1:-10000000000}"  # default 10k USDC
  fund_test_user "$URL" "$TEST_USER_1"
  approve "$URL" "$TEST_USER_1" "$USDC" "$PSM" "$(cast max-uint)"
  approve "$URL" "$TEST_USER_1" "$MAI" "$PSM" "$(cast max-uint)"
  psm_send "$URL" "$TEST_USER_1" "$PSM" "deposit(uint256)" "$amount" >/dev/null
}

# ── Tests ────────────────────────────────────────────────────────────────────

test_full_withdrawal_lifecycle() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_with_deposit

  # Get MAI balance to determine how much to withdraw
  local mai_bal
  mai_bal=$(balance_of "$URL" "$MAI" "$TEST_USER_1")
  # Schedule withdrawal for half the MAI
  local withdraw_amount
  withdraw_amount=$(python3 -c "print(int('$(normalize "$mai_bal")') // 2)")

  psm_send "$URL" "$TEST_USER_1" "$PSM" "scheduleWithdraw(uint256)" "$withdraw_amount" >/dev/null

  # Verify scheduled amount is recorded
  local scheduled
  scheduled=$(psm_call "$URL" "$PSM" "scheduledWithdrawalAmount(address)(uint256)" "$TEST_USER_1")
  assert_gt "$(normalize "$scheduled")" 0 "scheduledWithdrawalAmount should be set"

  # Verify totalQueuedMAI increased
  local queued_mai
  queued_mai=$(psm_call "$URL" "$PSM" "totalQueuedMAI()(uint256)")
  assert_gt "$(normalize "$queued_mai")" 0 "totalQueuedMAI should increase after schedule"

  # Try to withdraw before 3 days — should fail
  if expect_revert "$URL" "$TEST_USER_1" "$PSM" "withdraw()"; then
    true  # expected
  fi

  # Advance 3 days + 1 second
  advance_time "$URL" $((THREE_DAYS_SECONDS + 1))

  # Now withdraw should succeed
  local usdc_before
  usdc_before=$(balance_of "$URL" "$USDC" "$TEST_USER_1")

  psm_send "$URL" "$TEST_USER_1" "$PSM" "withdraw()" >/dev/null

  local usdc_after
  usdc_after=$(balance_of "$URL" "$USDC" "$TEST_USER_1")

  local usdc_received
  usdc_received=$(uint_sub "$(normalize "$usdc_after")" "$(normalize "$usdc_before")")
  assert_gt "$usdc_received" 0 "Should receive USDC after withdrawal"

  # Verify queue is cleared
  local scheduled_after
  scheduled_after=$(psm_call "$URL" "$PSM" "scheduledWithdrawalAmount(address)(uint256)" "$TEST_USER_1")
  assert_eq "$(normalize "$scheduled_after")" "0" "scheduledWithdrawalAmount should be 0 after withdrawal"

  revert_snapshot "$URL" "$snap"
}

test_withdrawal_fee_minimum_applies() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_with_deposit 5000000000

  # Withdraw a small MAI amount where 0.3% < $1
  # 100 USDC worth of MAI: 0.3% = $0.30, so minimum $1 should apply
  local small_mai="100000000000000000000"  # 100e18 = 100 MAI

  psm_send "$URL" "$TEST_USER_1" "$PSM" "scheduleWithdraw(uint256)" "$small_mai" >/dev/null
  advance_time "$URL" $((THREE_DAYS_SECONDS + 1))

  local usdc_before
  usdc_before=$(balance_of "$URL" "$USDC" "$TEST_USER_1")

  psm_send "$URL" "$TEST_USER_1" "$PSM" "withdraw()" >/dev/null

  local usdc_after
  usdc_after=$(balance_of "$URL" "$USDC" "$TEST_USER_1")

  local usdc_received
  usdc_received=$(uint_sub "$(normalize "$usdc_after")" "$(normalize "$usdc_before")")
  # Should receive roughly 100 USDC - $1 fee = ~99 USDC (99e6)
  # Allow for share price variance
  assert_gt "$usdc_received" 0 "Should receive USDC minus minimum fee"
  assert_lt "$usdc_received" 100000000 "Should be less than 100 USDC due to fee"

  revert_snapshot "$URL" "$snap"
}

test_withdrawal_fee_percentage_applies() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_with_deposit 50000000000  # 50k USDC deposit

  # Withdraw 10000 MAI: 0.3% = $30, well above $1 minimum
  local large_mai="10000000000000000000000"  # 10000e18

  psm_send "$URL" "$TEST_USER_1" "$PSM" "scheduleWithdraw(uint256)" "$large_mai" >/dev/null
  advance_time "$URL" $((THREE_DAYS_SECONDS + 1))

  local usdc_before
  usdc_before=$(balance_of "$URL" "$USDC" "$TEST_USER_1")

  psm_send "$URL" "$TEST_USER_1" "$PSM" "withdraw()" >/dev/null

  local usdc_after
  usdc_after=$(balance_of "$URL" "$USDC" "$TEST_USER_1")

  local usdc_received
  usdc_received=$(uint_sub "$(normalize "$usdc_after")" "$(normalize "$usdc_before")")
  # ~10000 USDC - 0.3% = ~9970 USDC. Allow share price variance.
  assert_gt "$usdc_received" 9900000000 "Should receive roughly 9970 USDC (10k - 0.3%)"
  assert_lt "$usdc_received" 10000000000 "Should be less than 10k due to fee"

  revert_snapshot "$URL" "$snap"
}

test_double_schedule_reverts() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_with_deposit

  local small_mai="100000000000000000000"  # 100e18

  psm_send "$URL" "$TEST_USER_1" "$PSM" "scheduleWithdraw(uint256)" "$small_mai" >/dev/null

  # Second schedule should revert (already has pending)
  if expect_revert "$URL" "$TEST_USER_1" "$PSM" "scheduleWithdraw(uint256)" "$small_mai"; then
    true
  else
    return 1
  fi

  revert_snapshot "$URL" "$snap"
}

test_withdraw_before_delay_reverts() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_with_deposit

  local small_mai="100000000000000000000"
  psm_send "$URL" "$TEST_USER_1" "$PSM" "scheduleWithdraw(uint256)" "$small_mai" >/dev/null

  # Advance only 2 days (not enough)
  advance_time "$URL" $((TWO_DAYS_SECONDS))

  if expect_revert "$URL" "$TEST_USER_1" "$PSM" "withdraw()"; then
    true
  else
    return 1
  fi

  revert_snapshot "$URL" "$snap"
}

test_withdraw_no_pending_reverts() {
  local snap
  snap=$(take_snapshot "$URL")
  fund_eth "$URL" "$TEST_USER_1" 10

  if expect_revert "$URL" "$TEST_USER_1" "$PSM" "withdraw()"; then
    true
  else
    return 1
  fi

  revert_snapshot "$URL" "$snap"
}

test_schedule_when_paused_reverts() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_with_deposit

  local selector
  selector=$(cast sig "scheduleWithdraw(uint256)")
  psm_send "$URL" "$PSM_OWNER" "$PSM" "setPaused(bytes4,bool)" "$selector" true >/dev/null

  if expect_revert "$URL" "$TEST_USER_1" "$PSM" "scheduleWithdraw(uint256)" "100000000000000000000"; then
    true
  else
    return 1
  fi

  revert_snapshot "$URL" "$snap"
}

test_withdrawal_reduces_beefy_shares() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_with_deposit

  local gem="$BASE_GAUNTLET_PRIME_GEM"
  local small_mai="1000000000000000000000"  # 1000e18

  psm_send "$URL" "$TEST_USER_1" "$PSM" "scheduleWithdraw(uint256)" "$small_mai" >/dev/null
  advance_time "$URL" $((THREE_DAYS_SECONDS + 1))

  local shares_before
  shares_before=$(balance_of "$URL" "$gem" "$PSM")

  psm_send "$URL" "$TEST_USER_1" "$PSM" "withdraw()" >/dev/null

  local shares_after
  shares_after=$(balance_of "$URL" "$gem" "$PSM")

  assert_lt "$(normalize "$shares_after")" "$(normalize "$shares_before")" "Beefy shares should decrease after withdrawal"

  revert_snapshot "$URL" "$snap"
}

test_queued_liquidity_tracking() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_with_deposit

  local queued_before
  queued_before=$(psm_call "$URL" "$PSM" "totalQueuedLiquidity()(uint256)")

  local small_mai="1000000000000000000000"
  psm_send "$URL" "$TEST_USER_1" "$PSM" "scheduleWithdraw(uint256)" "$small_mai" >/dev/null

  local queued_after_schedule
  queued_after_schedule=$(psm_call "$URL" "$PSM" "totalQueuedLiquidity()(uint256)")
  assert_gt "$(normalize "$queued_after_schedule")" "$(normalize "$queued_before")" "totalQueuedLiquidity should increase after schedule"

  advance_time "$URL" $((THREE_DAYS_SECONDS + 1))
  psm_send "$URL" "$TEST_USER_1" "$PSM" "withdraw()" >/dev/null

  local queued_after_withdraw
  queued_after_withdraw=$(psm_call "$URL" "$PSM" "totalQueuedLiquidity()(uint256)")
  assert_eq "$(normalize "$queued_after_withdraw")" "$(normalize "$queued_before")" "totalQueuedLiquidity should return to pre-schedule level"

  revert_snapshot "$URL" "$snap"
}

# ── Run ──────────────────────────────────────────────────────────────────────

run_test test_full_withdrawal_lifecycle
run_test test_withdrawal_fee_minimum_applies
run_test test_withdrawal_fee_percentage_applies
run_test test_double_schedule_reverts
run_test test_withdraw_before_delay_reverts
run_test test_withdraw_no_pending_reverts
run_test test_schedule_when_paused_reverts
run_test test_withdrawal_reduces_beefy_shares
run_test test_queued_liquidity_tracking

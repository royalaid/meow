#!/usr/bin/env bash
# Unit 4: Emergency evacuation tests
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/lib/harness.sh"

# Ensure VNet exists (creates one in standalone mode, no-op if run-all.sh set it)
ensure_base_vnet

PSM="$BASE_GAUNTLET_PRIME_PSM"
URL="$BASE_VNET_URL"
USDC="$BASE_USDC"
MAI="$BASE_MAI"
GEM="$BASE_GAUNTLET_PRIME_GEM"

# ── Helpers ──────────────────────────────────────────────────────────────────

setup_with_deposit() {
  local amount="${1:-10000000000}"  # default 10k USDC
  fund_test_user "$URL" "$TEST_USER_1"
  approve "$URL" "$TEST_USER_1" "$USDC" "$PSM" "$(cast max-uint)"
  approve "$URL" "$TEST_USER_1" "$MAI" "$PSM" "$(cast max-uint)"
  psm_send "$URL" "$TEST_USER_1" "$PSM" "deposit(uint256)" "$amount" >/dev/null
}

setup_guardian() {
  psm_send "$URL" "$PSM_OWNER" "$PSM" "setGuardian(address,bool)" "$TEST_GUARDIAN" true >/dev/null
}

# ── Tests ────────────────────────────────────────────────────────────────────

test_evacuate_redeems_all_shares() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_with_deposit

  # Verify shares exist before evacuation
  local shares_before
  shares_before=$(balance_of "$URL" "$GEM" "$PSM")
  assert_gt "$(normalize "$shares_before")" 0 "Should have Beefy shares before evacuation"

  # Evacuate as owner
  psm_send "$URL" "$PSM_OWNER" "$PSM" "evacuateVault()" >/dev/null

  # Verify all shares redeemed
  local shares_after
  shares_after=$(balance_of "$URL" "$GEM" "$PSM")
  assert_eq "$(normalize "$shares_after")" "0" "Beefy vault shares should be 0 after evacuation"

  # Verify evacuated flag is true
  local evacuated
  evacuated=$(psm_call "$URL" "$PSM" "evacuated()(bool)")
  assert_eq "$evacuated" "true" "evacuated should be true"

  # Verify USDC landed in the contract
  local usdc_in_psm
  usdc_in_psm=$(balance_of "$URL" "$USDC" "$PSM")
  assert_gt "$(normalize "$usdc_in_psm")" 0 "USDC should be in PSM contract after evacuation"

  revert_snapshot "$URL" "$snap"
}

test_evacuate_with_queued_withdrawal_claim_refund() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_with_deposit

  # Schedule a withdrawal (1000 MAI)
  psm_send "$URL" "$TEST_USER_1" "$PSM" "scheduleWithdraw(uint256)" "1000000000000000000000" >/dev/null

  # Verify queue exists
  local queued
  queued=$(psm_call "$URL" "$PSM" "scheduledWithdrawalAmount(address)(uint256)" "$TEST_USER_1")
  assert_gt "$(normalize "$queued")" 0 "Should have queued withdrawal"

  # Evacuate
  psm_send "$URL" "$PSM_OWNER" "$PSM" "evacuateVault()" >/dev/null

  # User claims refund — should get MAI back
  local mai_before
  mai_before=$(balance_of "$URL" "$MAI" "$TEST_USER_1")

  psm_send "$URL" "$TEST_USER_1" "$PSM" "claimRefund()" >/dev/null

  local mai_after
  mai_after=$(balance_of "$URL" "$MAI" "$TEST_USER_1")

  local mai_received
  mai_received=$(uint_sub "$(normalize "$mai_after")" "$(normalize "$mai_before")")
  assert_gt "$mai_received" 0 "User should receive MAI back via claimRefund"

  # Verify queue is cleared
  local queued_after
  queued_after=$(psm_call "$URL" "$PSM" "scheduledWithdrawalAmount(address)(uint256)" "$TEST_USER_1")
  assert_eq "$(normalize "$queued_after")" "0" "Queued withdrawal should be cleared after claimRefund"

  revert_snapshot "$URL" "$snap"
}

test_evacuate_as_guardian() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_with_deposit
  setup_guardian
  fund_eth "$URL" "$TEST_GUARDIAN" 1

  # Evacuate as guardian
  psm_send "$URL" "$TEST_GUARDIAN" "$PSM" "evacuateVault()" >/dev/null

  local evacuated
  evacuated=$(psm_call "$URL" "$PSM" "evacuated()(bool)")
  assert_eq "$evacuated" "true" "Guardian should be able to evacuate"

  local shares_after
  shares_after=$(balance_of "$URL" "$GEM" "$PSM")
  assert_eq "$(normalize "$shares_after")" "0" "Beefy shares should be 0 after guardian evacuation"

  revert_snapshot "$URL" "$snap"
}

test_evacuate_empty_vault() {
  local snap
  snap=$(take_snapshot "$URL")

  # Evacuate with no deposits — should succeed (idempotent)
  psm_send "$URL" "$PSM_OWNER" "$PSM" "evacuateVault()" >/dev/null

  local evacuated
  evacuated=$(psm_call "$URL" "$PSM" "evacuated()(bool)")
  assert_eq "$evacuated" "true" "Evacuating empty vault should still set evacuated=true"

  revert_snapshot "$URL" "$snap"
}

test_double_evacuation_no_revert() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_with_deposit

  # First evacuation
  psm_send "$URL" "$PSM_OWNER" "$PSM" "evacuateVault()" >/dev/null

  # Second evacuation — should not revert
  psm_send "$URL" "$PSM_OWNER" "$PSM" "evacuateVault()" >/dev/null

  local evacuated
  evacuated=$(psm_call "$URL" "$PSM" "evacuated()(bool)")
  assert_eq "$evacuated" "true" "evacuated should still be true after double evacuation"

  revert_snapshot "$URL" "$snap"
}

test_deposit_after_evacuation_reverts() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_with_deposit

  psm_send "$URL" "$PSM_OWNER" "$PSM" "evacuateVault()" >/dev/null

  # Fund a second user for the deposit attempt
  fund_test_user "$URL" "$TEST_USER_2"
  approve "$URL" "$TEST_USER_2" "$USDC" "$PSM" "$(cast max-uint)"

  if expect_revert "$URL" "$TEST_USER_2" "$PSM" "deposit(uint256)" 1000000000; then
    true
  else
    return 1
  fi

  revert_snapshot "$URL" "$snap"
}

test_schedule_withdraw_after_evacuation_reverts() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_with_deposit

  psm_send "$URL" "$PSM_OWNER" "$PSM" "evacuateVault()" >/dev/null

  if expect_revert "$URL" "$TEST_USER_1" "$PSM" "scheduleWithdraw(uint256)" "1000000000000000000000"; then
    true
  else
    return 1
  fi

  revert_snapshot "$URL" "$snap"
}

test_withdraw_after_evacuation_reverts() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_with_deposit

  # Schedule withdrawal before evacuation
  psm_send "$URL" "$TEST_USER_1" "$PSM" "scheduleWithdraw(uint256)" "1000000000000000000000" >/dev/null
  advance_time "$URL" $((THREE_DAYS_SECONDS + 1))

  # Evacuate
  psm_send "$URL" "$PSM_OWNER" "$PSM" "evacuateVault()" >/dev/null

  # withdraw() should revert even though delay has passed
  if expect_revert "$URL" "$TEST_USER_1" "$PSM" "withdraw()"; then
    true
  else
    return 1
  fi

  revert_snapshot "$URL" "$snap"
}

test_evacuate_as_random_user_reverts() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_with_deposit
  fund_eth "$URL" "$TEST_USER_2" 1

  if expect_revert "$URL" "$TEST_USER_2" "$PSM" "evacuateVault()"; then
    true
  else
    return 1
  fi

  revert_snapshot "$URL" "$snap"
}

test_available_for_withdrawal_zero_after_evacuation() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_with_deposit

  # Verify non-zero before evacuation
  local avail_before
  avail_before=$(psm_call "$URL" "$PSM" "availableForWithdrawal()(uint256)")
  assert_gt "$(normalize "$avail_before")" 0 "availableForWithdrawal should be >0 before evacuation"

  psm_send "$URL" "$PSM_OWNER" "$PSM" "evacuateVault()" >/dev/null

  local avail_after
  avail_after=$(psm_call "$URL" "$PSM" "availableForWithdrawal()(uint256)")
  assert_eq "$(normalize "$avail_after")" "0" "availableForWithdrawal should be 0 after evacuation"

  revert_snapshot "$URL" "$snap"
}

test_total_queued_mai_decreases_after_claim_refund() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_with_deposit

  # Schedule withdrawal
  psm_send "$URL" "$TEST_USER_1" "$PSM" "scheduleWithdraw(uint256)" "1000000000000000000000" >/dev/null

  local queued_before
  queued_before=$(psm_call "$URL" "$PSM" "totalQueuedMAI()(uint256)")
  assert_gt "$(normalize "$queued_before")" 0 "totalQueuedMAI should be >0 after schedule"

  # Evacuate
  psm_send "$URL" "$PSM_OWNER" "$PSM" "evacuateVault()" >/dev/null

  # Claim refund
  psm_send "$URL" "$TEST_USER_1" "$PSM" "claimRefund()" >/dev/null

  local queued_after
  queued_after=$(psm_call "$URL" "$PSM" "totalQueuedMAI()(uint256)")
  assert_lt "$(normalize "$queued_after")" "$(normalize "$queued_before")" "totalQueuedMAI should decrease after claimRefund"

  revert_snapshot "$URL" "$snap"
}

# ── Run ──────────────────────────────────────────────────────────────────────

run_test test_evacuate_redeems_all_shares
run_test test_evacuate_with_queued_withdrawal_claim_refund
run_test test_evacuate_as_guardian
run_test test_evacuate_empty_vault
run_test test_double_evacuation_no_revert
run_test test_deposit_after_evacuation_reverts
run_test test_schedule_withdraw_after_evacuation_reverts
run_test test_withdraw_after_evacuation_reverts
run_test test_evacuate_as_random_user_reverts
run_test test_available_for_withdrawal_zero_after_evacuation
run_test test_total_queued_mai_decreases_after_claim_refund

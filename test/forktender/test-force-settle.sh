#!/usr/bin/env bash
# Unit: forceSettle tests — owner force-settles stale queued withdrawals after evacuation + 30-day timeout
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

# Deposit USDC, schedule a withdrawal, and evacuate — ready for forceSettle
setup_evacuated_with_queued_withdrawal() {
  local user="${1:-$TEST_USER_1}"
  local deposit_amount="${2:-10000000000}"        # 10k USDC
  local withdraw_mai="${3:-1000000000000000000000}" # 1000 MAI (1000e18)

  fund_test_user "$URL" "$user"
  approve "$URL" "$user" "$USDC" "$PSM" "$(cast max-uint)"
  approve "$URL" "$user" "$MAI" "$PSM" "$(cast max-uint)"
  psm_send "$URL" "$user" "$PSM" "deposit(uint256)" "$deposit_amount" >/dev/null
  psm_send "$URL" "$user" "$PSM" "scheduleWithdraw(uint256)" "$withdraw_mai" >/dev/null
  psm_send "$URL" "$PSM_OWNER" "$PSM" "evacuateVault()" >/dev/null
}

# ── Tests ────────────────────────────────────────────────────────────────────

test_force_settle_after_timeout() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_evacuated_with_queued_withdrawal

  # Advance past the 30-day settlement timeout
  advance_time "$URL" $((THIRTY_DAYS_SECONDS + 1))

  local mai_before
  mai_before=$(balance_of "$URL" "$MAI" "$TEST_USER_1")

  # Owner force-settles the user's queued withdrawal
  psm_send "$URL" "$PSM_OWNER" "$PSM" "forceSettle(address)" "$TEST_USER_1" >/dev/null

  local mai_after
  mai_after=$(balance_of "$URL" "$MAI" "$TEST_USER_1")

  # User should receive MAI
  local mai_diff
  mai_diff=$(uint_sub "$(normalize "$mai_after")" "$(normalize "$mai_before")")
  assert_gt "$mai_diff" 0 "User should receive MAI after forceSettle"

  # Queue entry should be cleared
  local scheduled_after
  scheduled_after=$(psm_call "$URL" "$PSM" "scheduledWithdrawalAmount(address)(uint256)" "$TEST_USER_1")
  assert_eq "$(normalize "$scheduled_after")" "0" "scheduledWithdrawalAmount should be 0 after forceSettle"

  revert_snapshot "$URL" "$snap"
}

test_force_settle_before_timeout_reverts() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_evacuated_with_queued_withdrawal

  # Advance only 15 days — not enough for the 30-day timeout
  advance_time "$URL" $((THIRTY_DAYS_SECONDS / 2))

  if expect_revert "$URL" "$PSM_OWNER" "$PSM" "forceSettle(address)" "$TEST_USER_1"; then
    true  # expected — timeout not reached
  else
    return 1
  fi

  revert_snapshot "$URL" "$snap"
}

test_force_settle_no_queued_withdrawal_reverts() {
  local snap
  snap=$(take_snapshot "$URL")

  # Fund user and deposit, but do NOT schedule a withdrawal
  fund_test_user "$URL" "$TEST_USER_1"
  approve "$URL" "$TEST_USER_1" "$USDC" "$PSM" "$(cast max-uint)"
  psm_send "$URL" "$TEST_USER_1" "$PSM" "deposit(uint256)" 10000000000 >/dev/null

  # Evacuate without any queued withdrawal for the user
  psm_send "$URL" "$PSM_OWNER" "$PSM" "evacuateVault()" >/dev/null
  advance_time "$URL" $((THIRTY_DAYS_SECONDS + 1))

  if expect_revert "$URL" "$PSM_OWNER" "$PSM" "forceSettle(address)" "$TEST_USER_1"; then
    true  # expected — no queued withdrawal
  else
    return 1
  fi

  revert_snapshot "$URL" "$snap"
}

test_force_settle_non_owner_reverts() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_evacuated_with_queued_withdrawal

  advance_time "$URL" $((THIRTY_DAYS_SECONDS + 1))

  # Non-owner attempts forceSettle — should revert
  fund_eth "$URL" "$TEST_USER_2" 1
  if expect_revert "$URL" "$TEST_USER_2" "$PSM" "forceSettle(address)" "$TEST_USER_1"; then
    true  # expected — only owner can force settle
  else
    return 1
  fi

  revert_snapshot "$URL" "$snap"
}

test_force_settle_not_evacuated_reverts() {
  local snap
  snap=$(take_snapshot "$URL")

  # Setup: deposit and schedule withdrawal, but do NOT evacuate
  fund_test_user "$URL" "$TEST_USER_1"
  approve "$URL" "$TEST_USER_1" "$USDC" "$PSM" "$(cast max-uint)"
  approve "$URL" "$TEST_USER_1" "$MAI" "$PSM" "$(cast max-uint)"
  psm_send "$URL" "$TEST_USER_1" "$PSM" "deposit(uint256)" 10000000000 >/dev/null
  psm_send "$URL" "$TEST_USER_1" "$PSM" "scheduleWithdraw(uint256)" "1000000000000000000000" >/dev/null

  # Advance time past 30 days, but vault is NOT evacuated
  advance_time "$URL" $((THIRTY_DAYS_SECONDS + 1))

  if expect_revert "$URL" "$PSM_OWNER" "$PSM" "forceSettle(address)" "$TEST_USER_1"; then
    true  # expected — vault not evacuated
  else
    return 1
  fi

  revert_snapshot "$URL" "$snap"
}

# ── Run ──────────────────────────────────────────────────────────────────────

run_test test_force_settle_after_timeout
run_test test_force_settle_before_timeout_reverts
run_test test_force_settle_no_queued_withdrawal_reverts
run_test test_force_settle_non_owner_reverts
run_test test_force_settle_not_evacuated_reverts

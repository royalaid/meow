#!/usr/bin/env bash
# Unit: Access control & pause tests for BeefyVaultPSM V2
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

setup_deposit() {
  fund_test_user "$URL" "$TEST_USER_1"
  approve "$URL" "$TEST_USER_1" "$USDC" "$PSM" "$(cast max-uint)"
}

# ── Tests ────────────────────────────────────────────────────────────────────

# 1. Set guardian, guardian calls evacuateVault() -> succeeds
test_guardian_can_evacuate() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_deposit

  # Deposit so there is something to evacuate
  psm_send "$URL" "$TEST_USER_1" "$PSM" "deposit(uint256)" 5000000000 >/dev/null

  # Set guardian
  fund_eth "$URL" "$TEST_GUARDIAN" 10
  psm_send "$URL" "$PSM_OWNER" "$PSM" "setGuardian(address,bool)" "$TEST_GUARDIAN" true >/dev/null

  # Guardian calls evacuateVault() — should succeed
  psm_send "$URL" "$TEST_GUARDIAN" "$PSM" "evacuateVault()" >/dev/null

  revert_snapshot "$URL" "$snap"
}

# 2. Remove guardian, ex-guardian calls evacuateVault() -> reverts
test_removed_guardian_cannot_evacuate() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_deposit

  psm_send "$URL" "$TEST_USER_1" "$PSM" "deposit(uint256)" 5000000000 >/dev/null

  # Set then remove guardian
  fund_eth "$URL" "$TEST_GUARDIAN" 10
  psm_send "$URL" "$PSM_OWNER" "$PSM" "setGuardian(address,bool)" "$TEST_GUARDIAN" true >/dev/null
  psm_send "$URL" "$PSM_OWNER" "$PSM" "setGuardian(address,bool)" "$TEST_GUARDIAN" false >/dev/null

  # Ex-guardian calls evacuateVault() — should revert
  if expect_revert "$URL" "$TEST_GUARDIAN" "$PSM" "evacuateVault()"; then
    true
  else
    return 1
  fi

  revert_snapshot "$URL" "$snap"
}

# 3. Pause deposit selector, user tries deposit -> reverts; unpause -> succeeds
test_pause_deposit_then_unpause() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_deposit

  local deposit_selector
  deposit_selector=$(cast sig "deposit(uint256)")

  # Pause deposit
  psm_send "$URL" "$PSM_OWNER" "$PSM" "setPaused(bytes4,bool)" "$deposit_selector" true >/dev/null

  # User tries deposit — should revert
  if expect_revert "$URL" "$TEST_USER_1" "$PSM" "deposit(uint256)" 1000000000; then
    true
  else
    return 1
  fi

  # Unpause deposit
  psm_send "$URL" "$PSM_OWNER" "$PSM" "setPaused(bytes4,bool)" "$deposit_selector" false >/dev/null

  # User tries deposit again — should succeed
  local mai_before
  mai_before=$(balance_of "$URL" "$MAI" "$TEST_USER_1")

  psm_send "$URL" "$TEST_USER_1" "$PSM" "deposit(uint256)" 1000000000 >/dev/null

  local mai_after
  mai_after=$(balance_of "$URL" "$MAI" "$TEST_USER_1")

  local mai_diff
  mai_diff=$(uint_sub "$(normalize "$mai_after")" "$(normalize "$mai_before")")
  assert_gt "$mai_diff" 0 "MAI balance should increase after unpaused deposit"

  revert_snapshot "$URL" "$snap"
}

# 4. Pause scheduleWithdraw selector, user tries to schedule -> reverts
test_pause_schedule_withdraw() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_deposit

  # Deposit first so there is something to withdraw
  psm_send "$URL" "$TEST_USER_1" "$PSM" "deposit(uint256)" 5000000000 >/dev/null

  local schedule_selector
  schedule_selector=$(cast sig "scheduleWithdraw(uint256)")

  # Pause scheduleWithdraw
  psm_send "$URL" "$PSM_OWNER" "$PSM" "setPaused(bytes4,bool)" "$schedule_selector" true >/dev/null

  # User tries to schedule withdrawal — should revert
  if expect_revert "$URL" "$TEST_USER_1" "$PSM" "scheduleWithdraw(uint256)" 1000000000; then
    true
  else
    return 1
  fi

  revert_snapshot "$URL" "$snap"
}

# 5. Transfer ownership, new owner calls claimFees() -> succeeds, old owner -> reverts
test_transfer_ownership() {
  local snap
  snap=$(take_snapshot "$URL")

  fund_eth "$URL" "$TEST_USER_2" 10

  # Transfer ownership to TEST_USER_2
  psm_send "$URL" "$PSM_OWNER" "$PSM" "transferOwnership(address)" "$TEST_USER_2" >/dev/null

  # New owner calls claimFees() — should succeed
  psm_send "$URL" "$TEST_USER_2" "$PSM" "claimFees()" >/dev/null

  # Old owner tries claimFees() — should revert
  if expect_revert "$URL" "$PSM_OWNER" "$PSM" "claimFees()"; then
    true
  else
    return 1
  fi

  revert_snapshot "$URL" "$snap"
}

# 6. Guardian tries sweep() -> reverts (owner-only)
test_guardian_cannot_sweep() {
  local snap
  snap=$(take_snapshot "$URL")

  fund_eth "$URL" "$TEST_GUARDIAN" 10
  psm_send "$URL" "$PSM_OWNER" "$PSM" "setGuardian(address,bool)" "$TEST_GUARDIAN" true >/dev/null

  if expect_revert "$URL" "$TEST_GUARDIAN" "$PSM" "sweep()"; then
    true
  else
    return 1
  fi

  revert_snapshot "$URL" "$snap"
}

# 7. Guardian tries setPaused() -> reverts
test_guardian_cannot_set_paused() {
  local snap
  snap=$(take_snapshot "$URL")

  fund_eth "$URL" "$TEST_GUARDIAN" 10
  psm_send "$URL" "$PSM_OWNER" "$PSM" "setGuardian(address,bool)" "$TEST_GUARDIAN" true >/dev/null

  local deposit_selector
  deposit_selector=$(cast sig "deposit(uint256)")

  if expect_revert "$URL" "$TEST_GUARDIAN" "$PSM" "setPaused(bytes4,bool)" "$deposit_selector" true; then
    true
  else
    return 1
  fi

  revert_snapshot "$URL" "$snap"
}

# 8. Guardian tries transferOwnership() -> reverts
test_guardian_cannot_transfer_ownership() {
  local snap
  snap=$(take_snapshot "$URL")

  fund_eth "$URL" "$TEST_GUARDIAN" 10
  psm_send "$URL" "$PSM_OWNER" "$PSM" "setGuardian(address,bool)" "$TEST_GUARDIAN" true >/dev/null

  if expect_revert "$URL" "$TEST_GUARDIAN" "$PSM" "transferOwnership(address)" "$TEST_GUARDIAN"; then
    true
  else
    return 1
  fi

  revert_snapshot "$URL" "$snap"
}

# 9. Non-owner tries setGuardian() -> reverts
test_non_owner_cannot_set_guardian() {
  local snap
  snap=$(take_snapshot "$URL")

  fund_eth "$URL" "$TEST_USER_1" 10

  if expect_revert "$URL" "$TEST_USER_1" "$PSM" "setGuardian(address,bool)" "$TEST_USER_1" true; then
    true
  else
    return 1
  fi

  revert_snapshot "$URL" "$snap"
}

# 10. Non-owner tries setPaused() -> reverts
test_non_owner_cannot_set_paused() {
  local snap
  snap=$(take_snapshot "$URL")

  fund_eth "$URL" "$TEST_USER_1" 10

  local deposit_selector
  deposit_selector=$(cast sig "deposit(uint256)")

  if expect_revert "$URL" "$TEST_USER_1" "$PSM" "setPaused(bytes4,bool)" "$deposit_selector" true; then
    true
  else
    return 1
  fi

  revert_snapshot "$URL" "$snap"
}

# ── Run ──────────────────────────────────────────────────────────────────────

run_test test_guardian_can_evacuate
run_test test_removed_guardian_cannot_evacuate
run_test test_pause_deposit_then_unpause
run_test test_pause_schedule_withdraw
run_test test_transfer_ownership
run_test test_guardian_cannot_sweep
run_test test_guardian_cannot_set_paused
run_test test_guardian_cannot_transfer_ownership
run_test test_non_owner_cannot_set_guardian
run_test test_non_owner_cannot_set_paused

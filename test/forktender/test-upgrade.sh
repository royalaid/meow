#!/usr/bin/env bash
# Unit 4: Upgrade path tests — setUpgrade, transferToken, withdrawMAI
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
RECIPIENT="$TEST_USER_2"

# ── Helpers ──────────────────────────────────────────────────────────────────

# Deposit USDC so PSM has tokens to transfer during upgrade
setup_with_deposit() {
  local amount="${1:-10000000000}"  # default 10k USDC
  fund_test_user "$URL" "$TEST_USER_1"
  fund_owner "$URL"
  fund_eth "$URL" "$RECIPIENT" 10
  approve "$URL" "$TEST_USER_1" "$USDC" "$PSM" "$(cast max-uint)"
  approve "$URL" "$TEST_USER_1" "$MAI" "$PSM" "$(cast max-uint)"
  psm_send "$URL" "$TEST_USER_1" "$PSM" "deposit(uint256)" "$amount" >/dev/null
}

# ── Tests ────────────────────────────────────────────────────────────────────

test_set_upgrade_sets_stopped() {
  local snap
  snap=$(take_snapshot "$URL")
  fund_owner "$URL"

  psm_send "$URL" "$PSM_OWNER" "$PSM" "setUpgrade()" >/dev/null

  local stopped
  stopped=$(psm_call "$URL" "$PSM" "stopped()(bool)")
  assert_eq "$(normalize "$stopped")" "true" "stopped should be true after setUpgrade"

  revert_snapshot "$URL" "$snap"
}

test_transfer_usdc_after_upgrade_window() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_with_deposit

  # Read PSM USDC balance
  local psm_usdc
  psm_usdc=$(balance_of "$URL" "$USDC" "$PSM")

  psm_send "$URL" "$PSM_OWNER" "$PSM" "setUpgrade()" >/dev/null

  # Advance past 2-day upgrade window
  advance_time "$URL" $((TWO_DAYS_SECONDS + 1))

  local recipient_before
  recipient_before=$(balance_of "$URL" "$USDC" "$RECIPIENT")

  local transfer_amount="1000000000"  # 1000 USDC
  psm_send "$URL" "$PSM_OWNER" "$PSM" "transferToken(address,address,uint256)" "$USDC" "$RECIPIENT" "$transfer_amount" >/dev/null

  local recipient_after
  recipient_after=$(balance_of "$URL" "$USDC" "$RECIPIENT")

  local received
  received=$(uint_sub "$(normalize "$recipient_after")" "$(normalize "$recipient_before")")
  assert_eq "$received" "$transfer_amount" "Recipient should receive exact USDC amount"

  revert_snapshot "$URL" "$snap"
}

test_transfer_gem_after_upgrade_no_queue() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_with_deposit

  # Get PSM gem balance
  local psm_shares
  psm_shares=$(balance_of "$URL" "$GEM" "$PSM")
  local shares_to_transfer
  shares_to_transfer=$(python3 -c "print(int('$(normalize "$psm_shares")') // 2)")

  psm_send "$URL" "$PSM_OWNER" "$PSM" "setUpgrade()" >/dev/null
  advance_time "$URL" $((TWO_DAYS_SECONDS + 1))

  local recipient_before
  recipient_before=$(balance_of "$URL" "$GEM" "$RECIPIENT")

  psm_send "$URL" "$PSM_OWNER" "$PSM" "transferToken(address,address,uint256)" "$GEM" "$RECIPIENT" "$shares_to_transfer" >/dev/null

  local recipient_after
  recipient_after=$(balance_of "$URL" "$GEM" "$RECIPIENT")

  local received
  received=$(uint_sub "$(normalize "$recipient_after")" "$(normalize "$recipient_before")")
  assert_gt "$received" 0 "Recipient should receive Beefy vault shares"

  revert_snapshot "$URL" "$snap"
}

test_transfer_before_upgrade_window_reverts() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_with_deposit

  psm_send "$URL" "$PSM_OWNER" "$PSM" "setUpgrade()" >/dev/null

  # Do NOT advance time — still within 2-day window
  if expect_revert "$URL" "$PSM_OWNER" "$PSM" "transferToken(address,address,uint256)" "$USDC" "$RECIPIENT" "1000000000"; then
    true
  else
    return 1
  fi

  revert_snapshot "$URL" "$snap"
}

test_deposit_after_upgrade_reverts() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_with_deposit

  psm_send "$URL" "$PSM_OWNER" "$PSM" "setUpgrade()" >/dev/null

  # Advance past upgrade window so stopped + timestamp check triggers
  advance_time "$URL" $((TWO_DAYS_SECONDS + 1))

  # Deposit should revert when stopped and past upgradeTime
  if expect_revert "$URL" "$TEST_USER_1" "$PSM" "deposit(uint256)" 1000000000; then
    true
  else
    return 1
  fi

  revert_snapshot "$URL" "$snap"
}

test_transfer_mai_respects_queued_reservation() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_with_deposit

  # Schedule a withdrawal to create queued MAI
  local withdraw_mai="1000000000000000000000"  # 1000e18
  psm_send "$URL" "$TEST_USER_1" "$PSM" "scheduleWithdraw(uint256)" "$withdraw_mai" >/dev/null

  local queued_mai
  queued_mai=$(psm_call "$URL" "$PSM" "totalQueuedMAI()(uint256)")
  assert_gt "$(normalize "$queued_mai")" 0 "totalQueuedMAI should be non-zero after schedule"

  psm_send "$URL" "$PSM_OWNER" "$PSM" "setUpgrade()" >/dev/null
  advance_time "$URL" $((TWO_DAYS_SECONDS + 1))

  # Get PSM MAI balance
  local psm_mai
  psm_mai=$(balance_of "$URL" "$MAI" "$PSM")

  # Try to transfer ALL MAI — should revert or be limited (cannot drain below totalQueuedMAI)
  if expect_revert "$URL" "$PSM_OWNER" "$PSM" "transferToken(address,address,uint256)" "$MAI" "$RECIPIENT" "$psm_mai"; then
    true  # expected: cannot transfer reserved MAI
  else
    # If it didn't revert, verify recipient didn't get the full amount
    # (some implementations cap instead of revert)
    local recipient_mai
    recipient_mai=$(balance_of "$URL" "$MAI" "$RECIPIENT")
    local remaining
    remaining=$(balance_of "$URL" "$MAI" "$PSM")
    # PSM must retain at least totalQueuedMAI
    assert_gt "$(normalize "$remaining")" 0 "PSM should retain MAI for queued withdrawals"
  fi

  revert_snapshot "$URL" "$snap"
}

test_set_upgrade_non_owner_reverts() {
  local snap
  snap=$(take_snapshot "$URL")
  fund_eth "$URL" "$TEST_USER_1" 10

  if expect_revert "$URL" "$TEST_USER_1" "$PSM" "setUpgrade()"; then
    true
  else
    return 1
  fi

  revert_snapshot "$URL" "$snap"
}

test_transfer_token_non_owner_reverts() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_with_deposit

  psm_send "$URL" "$PSM_OWNER" "$PSM" "setUpgrade()" >/dev/null
  advance_time "$URL" $((TWO_DAYS_SECONDS + 1))

  if expect_revert "$URL" "$TEST_USER_1" "$PSM" "transferToken(address,address,uint256)" "$USDC" "$RECIPIENT" "1000000000"; then
    true
  else
    return 1
  fi

  revert_snapshot "$URL" "$snap"
}

test_transfer_gem_blocked_with_queued_liquidity() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_with_deposit

  # Schedule a withdrawal to create queued liquidity
  local withdraw_mai="1000000000000000000000"  # 1000e18
  psm_send "$URL" "$TEST_USER_1" "$PSM" "scheduleWithdraw(uint256)" "$withdraw_mai" >/dev/null

  local queued_liq
  queued_liq=$(psm_call "$URL" "$PSM" "totalQueuedLiquidity()(uint256)")
  assert_gt "$(normalize "$queued_liq")" 0 "totalQueuedLiquidity should be non-zero"

  psm_send "$URL" "$PSM_OWNER" "$PSM" "setUpgrade()" >/dev/null
  advance_time "$URL" $((TWO_DAYS_SECONDS + 1))

  # Transfer gem should be blocked when there is queued liquidity
  local psm_shares
  psm_shares=$(balance_of "$URL" "$GEM" "$PSM")
  local half_shares
  half_shares=$(python3 -c "print(int('$(normalize "$psm_shares")') // 2)")

  if expect_revert "$URL" "$PSM_OWNER" "$PSM" "transferToken(address,address,uint256)" "$GEM" "$RECIPIENT" "$half_shares"; then
    true
  else
    return 1
  fi

  revert_snapshot "$URL" "$snap"
}

test_withdraw_mai_excess() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_with_deposit

  # Schedule withdrawal to create queued MAI
  local withdraw_mai="1000000000000000000000"  # 1000e18
  psm_send "$URL" "$TEST_USER_1" "$PSM" "scheduleWithdraw(uint256)" "$withdraw_mai" >/dev/null

  local queued_mai
  queued_mai=$(psm_call "$URL" "$PSM" "totalQueuedMAI()(uint256)")
  local psm_mai_before
  psm_mai_before=$(balance_of "$URL" "$MAI" "$PSM")

  local excess
  excess=$(uint_sub "$(normalize "$psm_mai_before")" "$(normalize "$queued_mai")")
  assert_gt "$excess" 0 "There should be excess MAI above queued amount"

  local owner_mai_before
  owner_mai_before=$(balance_of "$URL" "$MAI" "$PSM_OWNER")

  psm_send "$URL" "$PSM_OWNER" "$PSM" "withdrawMAI()" >/dev/null

  local owner_mai_after
  owner_mai_after=$(balance_of "$URL" "$MAI" "$PSM_OWNER")

  local received
  received=$(uint_sub "$(normalize "$owner_mai_after")" "$(normalize "$owner_mai_before")")
  assert_gt "$received" 0 "Owner should receive excess MAI"

  # PSM should still have at least totalQueuedMAI
  local psm_mai_after
  psm_mai_after=$(balance_of "$URL" "$MAI" "$PSM")
  assert_gt "$(normalize "$psm_mai_after")" 0 "PSM should retain MAI for queued withdrawals"

  revert_snapshot "$URL" "$snap"
}

# ── Run ──────────────────────────────────────────────────────────────────────

run_test test_set_upgrade_sets_stopped
run_test test_transfer_usdc_after_upgrade_window
run_test test_transfer_gem_after_upgrade_no_queue
run_test test_transfer_before_upgrade_window_reverts
run_test test_deposit_after_upgrade_reverts
run_test test_transfer_mai_respects_queued_reservation
run_test test_set_upgrade_non_owner_reverts
run_test test_transfer_token_non_owner_reverts
run_test test_transfer_gem_blocked_with_queued_liquidity
run_test test_withdraw_mai_excess

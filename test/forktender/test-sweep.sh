#!/usr/bin/env bash
# Unit: sweep() tests — depositing idle USDC into Beefy vault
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

# Fund TEST_USER_1 with USDC and approve PSM for deposits
setup_user_with_usdc() {
  fund_test_user "$URL" "$TEST_USER_1"
  approve "$URL" "$TEST_USER_1" "$USDC" "$PSM" "$(cast max-uint)"
}

# ── Tests ────────────────────────────────────────────────────────────────────

test_sweep_idle_usdc() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_user_with_usdc

  local gem="$BASE_GAUNTLET_PRIME_GEM"

  # Record state before
  local liq_before shares_before
  liq_before=$(psm_call "$URL" "$PSM" "totalStableLiquidity()(uint256)")
  shares_before=$(balance_of "$URL" "$gem" "$PSM")

  # Transfer 5000 USDC (5000e6) directly to PSM, bypassing deposit()
  cast send "$USDC" "transfer(address,uint256)" "$PSM" "5000000000" \
    --from "$TEST_USER_1" --unlocked --rpc-url "$URL" >/dev/null

  # Verify idle USDC is sitting in the PSM
  local idle_usdc
  idle_usdc=$(balance_of "$URL" "$USDC" "$PSM")
  assert_gt "$(normalize "$idle_usdc")" 0 "PSM should hold idle USDC after direct transfer"

  # Owner calls sweep()
  psm_send "$URL" "$PSM_OWNER" "$PSM" "sweep()" >/dev/null

  # Verify totalStableLiquidity increased
  local liq_after
  liq_after=$(psm_call "$URL" "$PSM" "totalStableLiquidity()(uint256)")
  local liq_diff
  liq_diff=$(uint_sub "$(normalize "$liq_after")" "$(normalize "$liq_before")")
  assert_gt "$liq_diff" 0 "totalStableLiquidity should increase after sweep"

  # Verify Beefy vault shares increased
  local shares_after
  shares_after=$(balance_of "$URL" "$gem" "$PSM")
  local shares_diff
  shares_diff=$(uint_sub "$(normalize "$shares_after")" "$(normalize "$shares_before")")
  assert_gt "$shares_diff" 0 "Beefy vault shares should increase after sweep"

  # Verify idle USDC is gone (or near zero)
  local idle_after
  idle_after=$(balance_of "$URL" "$USDC" "$PSM")
  assert_lt "$(normalize "$idle_after")" "$(normalize "$idle_usdc")" "Idle USDC should decrease after sweep"

  revert_snapshot "$URL" "$snap"
}

test_sweep_no_idle_usdc() {
  local snap
  snap=$(take_snapshot "$URL")

  local gem="$BASE_GAUNTLET_PRIME_GEM"

  # Record state before — no idle USDC transferred
  local liq_before shares_before
  liq_before=$(psm_call "$URL" "$PSM" "totalStableLiquidity()(uint256)")
  shares_before=$(balance_of "$URL" "$gem" "$PSM")

  # Owner calls sweep() with nothing to sweep
  psm_send "$URL" "$PSM_OWNER" "$PSM" "sweep()" >/dev/null

  # Verify state unchanged
  local liq_after shares_after
  liq_after=$(psm_call "$URL" "$PSM" "totalStableLiquidity()(uint256)")
  shares_after=$(balance_of "$URL" "$gem" "$PSM")

  assert_eq "$(normalize "$liq_after")" "$(normalize "$liq_before")" "totalStableLiquidity should be unchanged when nothing to sweep"
  assert_eq "$(normalize "$shares_after")" "$(normalize "$shares_before")" "Beefy shares should be unchanged when nothing to sweep"

  revert_snapshot "$URL" "$snap"
}

test_sweep_non_owner_reverts() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_user_with_usdc

  # Transfer some USDC directly so there is something to sweep
  cast send "$USDC" "transfer(address,uint256)" "$PSM" "1000000000" \
    --from "$TEST_USER_1" --unlocked --rpc-url "$URL" >/dev/null

  # Non-owner tries to sweep — should revert
  if expect_revert "$URL" "$TEST_USER_1" "$PSM" "sweep()"; then
    true  # expected
  else
    return 1
  fi

  revert_snapshot "$URL" "$snap"
}

test_sweep_after_evacuation_reverts() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_user_with_usdc

  # Deposit some USDC via normal flow so vault has liquidity
  psm_send "$URL" "$TEST_USER_1" "$PSM" "deposit(uint256)" 5000000000 >/dev/null

  # Evacuate the vault
  psm_send "$URL" "$PSM_OWNER" "$PSM" "evacuateVault()" >/dev/null

  # Transfer USDC directly so there would be something to sweep
  cast send "$USDC" "transfer(address,uint256)" "$PSM" "1000000000" \
    --from "$TEST_USER_1" --unlocked --rpc-url "$URL" >/dev/null

  # sweep() after evacuation should revert
  if expect_revert "$URL" "$PSM_OWNER" "$PSM" "sweep()"; then
    true  # expected
  else
    return 1
  fi

  revert_snapshot "$URL" "$snap"
}

test_sweep_after_deposit_and_direct_transfer() {
  local snap
  snap=$(take_snapshot "$URL")
  setup_user_with_usdc

  local gem="$BASE_GAUNTLET_PRIME_GEM"

  # Deposit 5000 USDC via normal deposit()
  psm_send "$URL" "$TEST_USER_1" "$PSM" "deposit(uint256)" 5000000000 >/dev/null

  # Record state after deposit, before direct transfer
  local liq_after_deposit shares_after_deposit
  liq_after_deposit=$(psm_call "$URL" "$PSM" "totalStableLiquidity()(uint256)")
  shares_after_deposit=$(balance_of "$URL" "$gem" "$PSM")

  # Transfer additional 3000 USDC (3000e6) directly to PSM
  cast send "$USDC" "transfer(address,uint256)" "$PSM" "3000000000" \
    --from "$TEST_USER_1" --unlocked --rpc-url "$URL" >/dev/null

  # sweep() should pick up the directly transferred USDC
  psm_send "$URL" "$PSM_OWNER" "$PSM" "sweep()" >/dev/null

  # Verify totalStableLiquidity increased beyond the deposit amount
  local liq_after_sweep
  liq_after_sweep=$(psm_call "$URL" "$PSM" "totalStableLiquidity()(uint256)")
  local liq_diff
  liq_diff=$(uint_sub "$(normalize "$liq_after_sweep")" "$(normalize "$liq_after_deposit")")
  assert_gt "$liq_diff" 0 "totalStableLiquidity should increase after sweeping directly transferred USDC"

  # Verify Beefy shares increased beyond the deposit amount
  local shares_after_sweep
  shares_after_sweep=$(balance_of "$URL" "$gem" "$PSM")
  local shares_diff
  shares_diff=$(uint_sub "$(normalize "$shares_after_sweep")" "$(normalize "$shares_after_deposit")")
  assert_gt "$shares_diff" 0 "Beefy shares should increase after sweeping directly transferred USDC"

  # Verify idle USDC is gone
  local idle_after
  idle_after=$(balance_of "$URL" "$USDC" "$PSM")
  assert_eq "$(normalize "$idle_after")" "0" "No idle USDC should remain after sweep"

  revert_snapshot "$URL" "$snap"
}

# ── Run ──────────────────────────────────────────────────────────────────────

run_test test_sweep_idle_usdc
run_test test_sweep_no_idle_usdc
run_test test_sweep_non_owner_reverts
run_test test_sweep_after_evacuation_reverts
run_test test_sweep_after_deposit_and_direct_transfer

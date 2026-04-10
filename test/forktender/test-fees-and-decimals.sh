#!/usr/bin/env bash
# Unit: Fee edge cases & decimal precision tests for BeefyVaultPSM V2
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

setup_deposit_user() {
  fund_test_user "$URL" "$TEST_USER_1"
  approve "$URL" "$TEST_USER_1" "$USDC" "$PSM" "$(cast max-uint)"
  approve "$URL" "$TEST_USER_1" "$MAI" "$PSM" "$(cast max-uint)"
}

# ── Tests: calculateFee pure reads ───────────────────────────────────────────

test_calculate_fee_deposit_1000_usdc_minimum_applies() {
  # 1000 USDC deposit → 0 bps = $0 percentage fee → minimum $1 wins
  local fee
  fee=$(psm_call "$URL" "$PSM" "calculateFee(uint256,bool)(uint256)" 1000000000 true)
  assert_eq "$(normalize "$fee")" "$MINIMUM_FEE" \
    "Deposit fee for 1000 USDC should equal minimum fee (\$1)"
}

test_calculate_fee_withdrawal_1000_usdc_percentage_wins() {
  # 1000 USDC withdrawal → 30 bps = 1000000000*30/10000 = 3000000 ($3) > $1 minimum
  local fee
  fee=$(psm_call "$URL" "$PSM" "calculateFee(uint256,bool)(uint256)" 1000000000 false)
  assert_eq "$(normalize "$fee")" "3000000" \
    "Withdrawal fee for 1000 USDC should be 3000000 (\$3, 30 bps)"
}

test_calculate_fee_withdrawal_100_usdc_minimum_wins() {
  # 100 USDC withdrawal → 30 bps = 100000000*30/10000 = 300000 ($0.30) < $1 minimum
  local fee
  fee=$(psm_call "$URL" "$PSM" "calculateFee(uint256,bool)(uint256)" 100000000 false)
  assert_eq "$(normalize "$fee")" "$MINIMUM_FEE" \
    "Withdrawal fee for 100 USDC should equal minimum fee (\$1)"
}

test_calculate_fee_withdrawal_333_usdc_boundary_minimum_wins() {
  # 333 USDC → 333000000*30/10000 = 999000 ($0.999) < $1 minimum → minimum wins
  local fee
  fee=$(psm_call "$URL" "$PSM" "calculateFee(uint256,bool)(uint256)" 333000000 false)
  assert_eq "$(normalize "$fee")" "$MINIMUM_FEE" \
    "Withdrawal fee for 333 USDC should equal minimum fee (boundary, 999000 < 1000000)"
}

test_calculate_fee_withdrawal_334_usdc_percentage_exceeds_minimum() {
  # 334 USDC → 334000000*30/10000 = 1002000 ($1.002) > $1 minimum → percentage wins
  local fee
  fee=$(psm_call "$URL" "$PSM" "calculateFee(uint256,bool)(uint256)" 334000000 false)
  assert_eq "$(normalize "$fee")" "1002000" \
    "Withdrawal fee for 334 USDC should be 1002000 (percentage exceeds minimum)"
}

# ── Tests: deposit edge cases ────────────────────────────────────────────────

test_deposit_1_usdc_fee_consumes_entire_amount() {
  # 1 USDC (1000000 raw) → fee = $1 minimum (1000000) → net = 0
  # Should revert because net deposit after fee is zero
  local snap
  snap=$(take_snapshot "$URL")
  setup_deposit_user

  if expect_revert "$URL" "$TEST_USER_1" "$PSM" "deposit(uint256)" 1000000; then
    true  # expected: fee consumes entire deposit
  else
    return 1  # should have reverted
  fi

  revert_snapshot "$URL" "$snap"
}

test_deposit_dust_1_raw_usdc() {
  # 1 raw USDC unit (0.000001 USDC) → fee = $1 minimum >> amount → should revert
  local snap
  snap=$(take_snapshot "$URL")
  setup_deposit_user

  if expect_revert "$URL" "$TEST_USER_1" "$PSM" "deposit(uint256)" 1; then
    true  # expected: dust amount smaller than minimum fee
  else
    return 1
  fi

  revert_snapshot "$URL" "$snap"
}

# ── Tests: withdrawal dust / decimal truncation ─────────────────────────────

test_schedule_withdraw_dust_mai() {
  # 1 wei MAI → 18-to-6 decimal conversion truncates to 0 USDC → should revert
  local snap
  snap=$(take_snapshot "$URL")
  setup_deposit_user

  # Deposit first so PSM has liquidity and user has MAI
  psm_send "$URL" "$TEST_USER_1" "$PSM" "deposit(uint256)" 5000000000 >/dev/null

  if expect_revert "$URL" "$TEST_USER_1" "$PSM" "scheduleWithdraw(uint256)" 1; then
    true  # expected: dust MAI truncates to 0 USDC
  else
    return 1
  fi

  revert_snapshot "$URL" "$snap"
}

# ── Tests: owner fee updates ────────────────────────────────────────────────

test_update_fees_bp() {
  # Update to 10 bps deposit, 50 bps withdrawal; verify calculateFee returns new values
  local snap
  snap=$(take_snapshot "$URL")

  fund_owner "$URL"

  # updateFeesBP(10, 50) — 0.1% deposit, 0.5% withdrawal
  psm_send "$URL" "$PSM_OWNER" "$PSM" "updateFeesBP(uint256,uint256)" 10 50 >/dev/null

  # 10000 USDC deposit → 10 bps = 10000000000*10/10000 = 10000000 ($10) > $1 minimum
  local deposit_fee
  deposit_fee=$(psm_call "$URL" "$PSM" "calculateFee(uint256,bool)(uint256)" 10000000000 true)
  assert_eq "$(normalize "$deposit_fee")" "10000000" \
    "Deposit fee at 10 bps for 10000 USDC should be 10000000 (\$10)"

  # 10000 USDC withdrawal → 50 bps = 10000000000*50/10000 = 50000000 ($50)
  local withdraw_fee
  withdraw_fee=$(psm_call "$URL" "$PSM" "calculateFee(uint256,bool)(uint256)" 10000000000 false)
  assert_eq "$(normalize "$withdraw_fee")" "50000000" \
    "Withdrawal fee at 50 bps for 10000 USDC should be 50000000 (\$50)"

  revert_snapshot "$URL" "$snap"
}

test_update_minimum_fees() {
  # Update minimum fees to $2 each, verify floor applies
  local snap
  snap=$(take_snapshot "$URL")

  fund_owner "$URL"

  # updateMinimumFees(2000000, 2000000) — $2 min deposit, $2 min withdrawal
  psm_send "$URL" "$PSM_OWNER" "$PSM" "updateMinimumFees(uint256,uint256)" 2000000 2000000 >/dev/null

  # 1000 USDC deposit → 0 bps = $0 → new $2 minimum wins
  local deposit_fee
  deposit_fee=$(psm_call "$URL" "$PSM" "calculateFee(uint256,bool)(uint256)" 1000000000 true)
  assert_eq "$(normalize "$deposit_fee")" "2000000" \
    "Deposit fee should use new \$2 minimum"

  # 100 USDC withdrawal → 30 bps = 300000 ($0.30) < $2 minimum → new minimum wins
  local withdraw_fee
  withdraw_fee=$(psm_call "$URL" "$PSM" "calculateFee(uint256,bool)(uint256)" 100000000 false)
  assert_eq "$(normalize "$withdraw_fee")" "2000000" \
    "Withdrawal fee for 100 USDC should use new \$2 minimum"

  # 1000 USDC withdrawal → 30 bps = 3000000 ($3) > $2 minimum → percentage wins
  local withdraw_fee_large
  withdraw_fee_large=$(psm_call "$URL" "$PSM" "calculateFee(uint256,bool)(uint256)" 1000000000 false)
  assert_eq "$(normalize "$withdraw_fee_large")" "3000000" \
    "Withdrawal fee for 1000 USDC should still be \$3 (percentage > new \$2 minimum)"

  revert_snapshot "$URL" "$snap"
}

# ── Run ──────────────────────────────────────────────────────────────────────

run_test test_calculate_fee_deposit_1000_usdc_minimum_applies
run_test test_calculate_fee_withdrawal_1000_usdc_percentage_wins
run_test test_calculate_fee_withdrawal_100_usdc_minimum_wins
run_test test_calculate_fee_withdrawal_333_usdc_boundary_minimum_wins
run_test test_calculate_fee_withdrawal_334_usdc_percentage_exceeds_minimum
run_test test_deposit_1_usdc_fee_consumes_entire_amount
run_test test_deposit_dust_1_raw_usdc
run_test test_schedule_withdraw_dust_mai
run_test test_update_fees_bp
run_test test_update_minimum_fees

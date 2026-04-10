#!/usr/bin/env bash
# Unit 7: Cross-PSM consistency validation
# Verifies that all 4 deployed BeefyVaultPSM V2 contracts behave identically
# for fee calculations, config defaults, deposits, and the withdrawal lifecycle.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/lib/harness.sh"

# Ensure VNets exist (creates in standalone mode, no-op if run-all.sh set them)
ensure_base_vnet
ensure_mainnet_vnet

# ── Helpers ──────────────────────────────────────────────────────────────────

# Return the VNet URL for a given PSM address
url_for_psm() {
  local psm="$1"
  for base_psm in "${BASE_PSMS[@]}"; do
    if [[ "$psm" == "$base_psm" ]]; then
      echo "$BASE_VNET_URL"
      return
    fi
  done
  echo "$MAINNET_VNET_URL"
}

# Return the USDC address for a given VNet URL
usdc_for() {
  if [[ "$1" == "$BASE_VNET_URL" ]]; then echo "$BASE_USDC"; else echo "$MAINNET_USDC"; fi
}

# Return the MAI address for a given VNet URL
mai_for() {
  if [[ "$1" == "$BASE_VNET_URL" ]]; then echo "$BASE_MAI"; else echo "$MAINNET_MAI"; fi
}

# Build combined arrays of all PSMs and names across both chains
ALL_PSMS=("${BASE_PSMS[@]}" "${MAINNET_PSMS[@]}")
ALL_PSM_NAMES=("${BASE_PSM_NAMES[@]}" "${MAINNET_PSM_NAMES[@]}")

# ── Test 1: calculateFee consistency across all PSMs ────────────────────────

test_calculate_fee_consistent_across_all_psms() {
  local snap_base snap_mainnet
  snap_base=$(take_snapshot "$BASE_VNET_URL")
  snap_mainnet=$(take_snapshot "$MAINNET_VNET_URL")

  local reference_fee=""
  local reference_name=""

  for i in "${!ALL_PSMS[@]}"; do
    local psm="${ALL_PSMS[$i]}"
    local name="${ALL_PSM_NAMES[$i]}"
    local url
    url=$(url_for_psm "$psm")

    # calculateFee(uint256 amount, bool isDeposit) — false = withdrawal fee
    local fee
    fee=$(psm_call "$url" "$psm" "calculateFee(uint256,bool)(uint256)" 1000000000 false)
    fee=$(normalize "$fee")

    if [[ -z "$reference_fee" ]]; then
      reference_fee="$fee"
      reference_name="$name"
    else
      assert_eq "$fee" "$reference_fee" \
        "calculateFee(1000000000, false) on $name should match $reference_name"
    fi
  done

  revert_snapshot "$BASE_VNET_URL" "$snap_base"
  revert_snapshot "$MAINNET_VNET_URL" "$snap_mainnet"
}

# ── Test 2: Config defaults (maxDeposit, maxWithdraw, minimumReserves) ──────

test_max_deposit_consistent_across_all_psms() {
  local snap_base snap_mainnet
  snap_base=$(take_snapshot "$BASE_VNET_URL")
  snap_mainnet=$(take_snapshot "$MAINNET_VNET_URL")

  for i in "${!ALL_PSMS[@]}"; do
    local psm="${ALL_PSMS[$i]}"
    local name="${ALL_PSM_NAMES[$i]}"
    local url
    url=$(url_for_psm "$psm")

    local max_dep
    max_dep=$(psm_call "$url" "$psm" "maxDeposit()(uint256)")
    max_dep=$(normalize "$max_dep")

    # maxDeposit should be a very large number (type(uint256).max or similar)
    # uint256 max = 115792089237316195423570985008687907853269984665640564039457584007913129639935
    # Just check it's bigger than 1e30 — that's sufficient to confirm it's "unlimited"
    assert_gt "$max_dep" "1000000000000000000000000000000" \
      "maxDeposit on $name should be a very large number"
  done

  revert_snapshot "$BASE_VNET_URL" "$snap_base"
  revert_snapshot "$MAINNET_VNET_URL" "$snap_mainnet"
}

test_max_withdraw_consistent_across_all_psms() {
  local snap_base snap_mainnet
  snap_base=$(take_snapshot "$BASE_VNET_URL")
  snap_mainnet=$(take_snapshot "$MAINNET_VNET_URL")

  for i in "${!ALL_PSMS[@]}"; do
    local psm="${ALL_PSMS[$i]}"
    local name="${ALL_PSM_NAMES[$i]}"
    local url
    url=$(url_for_psm "$psm")

    local max_wd
    max_wd=$(psm_call "$url" "$psm" "maxWithdraw()(uint256)")
    max_wd=$(normalize "$max_wd")

    assert_gt "$max_wd" "1000000000000000000000000000000" \
      "maxWithdraw on $name should be a very large number"
  done

  revert_snapshot "$BASE_VNET_URL" "$snap_base"
  revert_snapshot "$MAINNET_VNET_URL" "$snap_mainnet"
}

test_minimum_reserves_zero_across_all_psms() {
  local snap_base snap_mainnet
  snap_base=$(take_snapshot "$BASE_VNET_URL")
  snap_mainnet=$(take_snapshot "$MAINNET_VNET_URL")

  for i in "${!ALL_PSMS[@]}"; do
    local psm="${ALL_PSMS[$i]}"
    local name="${ALL_PSM_NAMES[$i]}"
    local url
    url=$(url_for_psm "$psm")

    local min_res
    min_res=$(psm_call "$url" "$psm" "minimumReserves()(uint256)")
    min_res=$(normalize "$min_res")

    assert_eq "$min_res" "0" \
      "minimumReserves on $name should be 0"
  done

  revert_snapshot "$BASE_VNET_URL" "$snap_base"
  revert_snapshot "$MAINNET_VNET_URL" "$snap_mainnet"
}

# ── Test 3: Deposit 1000 USDC into each Base PSM ───────────────────────────

test_deposit_1000_usdc_all_base_psms() {
  local snap
  snap=$(take_snapshot "$BASE_VNET_URL")

  for i in "${!BASE_PSMS[@]}"; do
    local psm="${BASE_PSMS[$i]}"
    local name="${BASE_PSM_NAMES[$i]}"

    fund_test_user "$BASE_VNET_URL" "$TEST_USER_1"
    approve "$BASE_VNET_URL" "$TEST_USER_1" "$BASE_USDC" "$psm" "$(cast max-uint)"

    local mai_before
    mai_before=$(balance_of "$BASE_VNET_URL" "$BASE_MAI" "$TEST_USER_1")

    psm_send "$BASE_VNET_URL" "$TEST_USER_1" "$psm" "deposit(uint256)" 1000000000 >/dev/null

    local mai_after
    mai_after=$(balance_of "$BASE_VNET_URL" "$BASE_MAI" "$TEST_USER_1")

    local mai_diff
    mai_diff=$(uint_sub "$(normalize "$mai_after")" "$(normalize "$mai_before")")
    assert_gt "$mai_diff" 0 "Deposit 1000 USDC into $name should yield MAI"
  done

  revert_snapshot "$BASE_VNET_URL" "$snap"
}

# ── Test 4: Full withdrawal lifecycle on Gauntlet Prime ─────────────────────

test_full_withdrawal_lifecycle_gauntlet_prime() {
  local snap
  snap=$(take_snapshot "$BASE_VNET_URL")

  local psm="$BASE_GAUNTLET_PRIME_PSM"

  # Deposit first to have liquidity and MAI
  fund_test_user "$BASE_VNET_URL" "$TEST_USER_1"
  approve "$BASE_VNET_URL" "$TEST_USER_1" "$BASE_USDC" "$psm" "$(cast max-uint)"
  approve "$BASE_VNET_URL" "$TEST_USER_1" "$BASE_MAI" "$psm" "$(cast max-uint)"
  psm_send "$BASE_VNET_URL" "$TEST_USER_1" "$psm" "deposit(uint256)" 10000000000 >/dev/null

  # Get MAI balance, schedule withdrawal for half
  local mai_bal
  mai_bal=$(balance_of "$BASE_VNET_URL" "$BASE_MAI" "$TEST_USER_1")
  local withdraw_amount
  withdraw_amount=$(python3 -c "print(int('$(normalize "$mai_bal")') // 2)")

  psm_send "$BASE_VNET_URL" "$TEST_USER_1" "$psm" "scheduleWithdraw(uint256)" "$withdraw_amount" >/dev/null

  # Verify scheduled amount is recorded
  local scheduled
  scheduled=$(psm_call "$BASE_VNET_URL" "$psm" "scheduledWithdrawalAmount(address)(uint256)" "$TEST_USER_1")
  assert_gt "$(normalize "$scheduled")" 0 "scheduledWithdrawalAmount should be set"

  # Advance past 3-day delay
  advance_time "$BASE_VNET_URL" $((THREE_DAYS_SECONDS + 1))

  # Complete withdrawal
  local usdc_before
  usdc_before=$(balance_of "$BASE_VNET_URL" "$BASE_USDC" "$TEST_USER_1")

  psm_send "$BASE_VNET_URL" "$TEST_USER_1" "$psm" "withdraw()" >/dev/null

  local usdc_after
  usdc_after=$(balance_of "$BASE_VNET_URL" "$BASE_USDC" "$TEST_USER_1")

  local usdc_received
  usdc_received=$(uint_sub "$(normalize "$usdc_after")" "$(normalize "$usdc_before")")
  assert_gt "$usdc_received" 0 "Should receive USDC after withdrawal on Gauntlet Prime"

  # Verify queue is cleared
  local scheduled_after
  scheduled_after=$(psm_call "$BASE_VNET_URL" "$psm" "scheduledWithdrawalAmount(address)(uint256)" "$TEST_USER_1")
  assert_eq "$(normalize "$scheduled_after")" "0" "scheduledWithdrawalAmount should be 0 after withdrawal"

  revert_snapshot "$BASE_VNET_URL" "$snap"
}

# ── Run ──────────────────────────────────────────────────────────────────────

run_test test_calculate_fee_consistent_across_all_psms
run_test test_max_deposit_consistent_across_all_psms
run_test test_max_withdraw_consistent_across_all_psms
run_test test_minimum_reserves_zero_across_all_psms
run_test test_deposit_1000_usdc_all_base_psms
run_test test_full_withdrawal_lifecycle_gauntlet_prime

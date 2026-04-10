#!/usr/bin/env bash
# Forktender test harness — shared functions for PSM V2 integration tests
# Source this file from test scripts: source "$(dirname "$0")/lib/harness.sh"
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/addresses.sh"

# ── State (preserve env vars from run-all.sh if already set) ─────────────────
BASE_VNET_URL="${BASE_VNET_URL:-}"
MAINNET_VNET_URL="${MAINNET_VNET_URL:-}"
BASE_VNET_ID="${BASE_VNET_ID:-}"
MAINNET_VNET_ID="${MAINNET_VNET_ID:-}"
BASE_FUNDED_SNAPSHOT="${BASE_FUNDED_SNAPSHOT:-}"
MAINNET_FUNDED_SNAPSHOT="${MAINNET_FUNDED_SNAPSHOT:-}"
CREATED_BASE_THIS_SESSION=false
CREATED_MAINNET_THIS_SESSION=false
PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0
CURRENT_TEST=""

# ── CLI flags (parsed by callers before sourcing, or set as env vars) ────────
HARNESS_CLEANUP="${HARNESS_CLEANUP:-false}"  # --cleanup: delete VNets on exit
HARNESS_FRESH="${HARNESS_FRESH:-false}"      # --fresh: force re-create VNets

# ── Colors ───────────────────────────────────────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# ── VNet Lifecycle ───────────────────────────────────────────────────────────
# VNets are reused across runs via deterministic slugs. Create only when needed.
# Use --cleanup to explicitly delete, --fresh to force re-create.

BASE_SLUG="psm-v2-base-tests"
MAINNET_SLUG="psm-v2-mainnet-tests"

# Try to resolve an existing VNet by slug. Sets URL and ID vars if found.
# Returns 0 if found, 1 if not found.
_resolve_vnet() {
  local slug="$1"
  local result
  if result=$(forktender get "$slug" --show-secrets --json 2>/dev/null); then
    local id url
    id=$(echo "$result" | jq -r '.vnet.id // empty')
    url=$(echo "$result" | jq -r '.vnet.admin_rpc_url // empty')
    if [[ -n "$id" && -n "$url" ]]; then
      echo "$id $url"
      return 0
    fi
  fi
  return 1
}

# Fund all Base accounts and PSMs, then take a baseline snapshot.
_fund_and_snapshot_base() {
  echo -e "${BLUE}[harness]${NC} Funding Base accounts..."
  fund_eth "$BASE_VNET_URL" "$PSM_OWNER" 10
  fund_eth "$BASE_VNET_URL" "$TEST_USER_1" 10
  fund_erc20_max "$BASE_VNET_URL" "$BASE_USDC" "$TEST_USER_1"
  fund_eth "$BASE_VNET_URL" "$TEST_USER_2" 10
  fund_erc20_max "$BASE_VNET_URL" "$BASE_USDC" "$TEST_USER_2"
  fund_eth "$BASE_VNET_URL" "$TEST_GUARDIAN" 10
  for psm in "${BASE_PSMS[@]}"; do
    fund_erc20_max "$BASE_VNET_URL" "$BASE_MAI" "$psm"
  done
  echo -e "${GREEN}[harness]${NC} Base accounts funded"
  BASE_FUNDED_SNAPSHOT=$(take_snapshot "$BASE_VNET_URL")
  echo -e "${GREEN}[harness]${NC} Base funded-baseline snapshot: $BASE_FUNDED_SNAPSHOT"
}

_create_and_fund_base() {
  echo -e "${BLUE}[harness]${NC} Creating Base VNet: $BASE_SLUG"
  local result
  result=$(forktender create --name "PSM V2 Base Tests" --slug "$BASE_SLUG" --chain 8453 --explorer --json)
  BASE_VNET_ID=$(echo "$result" | jq -r '.vnet.id')
  BASE_VNET_URL=$(forktender get "$BASE_VNET_ID" --show-secrets --json | jq -r '.vnet.admin_rpc_url')
  CREATED_BASE_THIS_SESSION=true
  echo -e "${GREEN}[harness]${NC} Base VNet created: $BASE_VNET_ID"
  _fund_and_snapshot_base
}

# Fund all Mainnet accounts and PSMs, then take a baseline snapshot.
_fund_and_snapshot_mainnet() {
  echo -e "${BLUE}[harness]${NC} Funding Mainnet accounts..."
  fund_eth "$MAINNET_VNET_URL" "$PSM_OWNER" 10
  fund_eth "$MAINNET_VNET_URL" "$TEST_USER_1" 10
  fund_erc20_max "$MAINNET_VNET_URL" "$MAINNET_USDC" "$TEST_USER_1"
  fund_eth "$MAINNET_VNET_URL" "$TEST_USER_2" 10
  fund_erc20_max "$MAINNET_VNET_URL" "$MAINNET_USDC" "$TEST_USER_2"
  fund_eth "$MAINNET_VNET_URL" "$TEST_GUARDIAN" 10
  for psm in "${MAINNET_PSMS[@]}"; do
    fund_erc20_max "$MAINNET_VNET_URL" "$MAINNET_MAI" "$psm"
  done
  echo -e "${GREEN}[harness]${NC} Mainnet accounts funded"
  MAINNET_FUNDED_SNAPSHOT=$(take_snapshot "$MAINNET_VNET_URL")
  echo -e "${GREEN}[harness]${NC} Mainnet funded-baseline snapshot: $MAINNET_FUNDED_SNAPSHOT"
}

_create_and_fund_mainnet() {
  echo -e "${BLUE}[harness]${NC} Creating Mainnet VNet: $MAINNET_SLUG"
  local result
  result=$(forktender create --name "PSM V2 Mainnet Tests" --slug "$MAINNET_SLUG" --chain 1 --explorer --json)
  MAINNET_VNET_ID=$(echo "$result" | jq -r '.vnet.id')
  MAINNET_VNET_URL=$(forktender get "$MAINNET_VNET_ID" --show-secrets --json | jq -r '.vnet.admin_rpc_url')
  CREATED_MAINNET_THIS_SESSION=true
  echo -e "${GREEN}[harness]${NC} Mainnet VNet created: $MAINNET_VNET_ID"
  _fund_and_snapshot_mainnet
}

# Ensure a Base VNet exists — reuses by slug, creates + funds if needed.
ensure_base_vnet() {
  if [[ -n "$BASE_VNET_URL" && "$HARNESS_FRESH" != "true" ]]; then
    return 0  # already resolved (by prior test file or env)
  fi

  # --fresh: delete existing by slug before re-creating
  if [[ "$HARNESS_FRESH" == "true" ]]; then
    echo -e "${YELLOW}[harness]${NC} --fresh: deleting existing Base VNet (if any)"
    forktender delete "$BASE_SLUG" --json >/dev/null 2>&1 || true
    BASE_VNET_URL=""
    BASE_VNET_ID=""
    BASE_FUNDED_SNAPSHOT=""
  fi

  # Try to reuse existing VNet by slug (skipped if --fresh just deleted it)
  local resolved
  if [[ "$HARNESS_FRESH" != "true" ]] && resolved=$(_resolve_vnet "$BASE_SLUG"); then
    BASE_VNET_ID=$(echo "$resolved" | awk '{print $1}')
    BASE_VNET_URL=$(echo "$resolved" | awk '{print $2}')
    echo -e "${GREEN}[harness]${NC} Reusing Base VNet: $BASE_VNET_ID"
    if [[ -n "$BASE_FUNDED_SNAPSHOT" ]]; then
      revert_snapshot "$BASE_VNET_URL" "$BASE_FUNDED_SNAPSHOT"
    else
      # No funded snapshot from this session — re-fund and snapshot
      _fund_and_snapshot_base
    fi
    return 0
  fi

  # No existing VNet — create and fund
  _create_and_fund_base
  trap _harness_exit EXIT
}

# Ensure a Mainnet VNet exists
ensure_mainnet_vnet() {
  if [[ -n "$MAINNET_VNET_URL" && "$HARNESS_FRESH" != "true" ]]; then
    return 0
  fi

  if [[ "$HARNESS_FRESH" == "true" ]]; then
    echo -e "${YELLOW}[harness]${NC} --fresh: deleting existing Mainnet VNet (if any)"
    forktender delete "$MAINNET_SLUG" --json >/dev/null 2>&1 || true
    MAINNET_VNET_URL=""
    MAINNET_VNET_ID=""
    MAINNET_FUNDED_SNAPSHOT=""
  fi

  local resolved
  if [[ "$HARNESS_FRESH" != "true" ]] && resolved=$(_resolve_vnet "$MAINNET_SLUG"); then
    MAINNET_VNET_ID=$(echo "$resolved" | awk '{print $1}')
    MAINNET_VNET_URL=$(echo "$resolved" | awk '{print $2}')
    echo -e "${GREEN}[harness]${NC} Reusing Mainnet VNet: $MAINNET_VNET_ID"
    if [[ -n "$MAINNET_FUNDED_SNAPSHOT" ]]; then
      revert_snapshot "$MAINNET_VNET_URL" "$MAINNET_FUNDED_SNAPSHOT"
    else
      _fund_and_snapshot_mainnet
    fi
    return 0
  fi

  _create_and_fund_mainnet
  trap _harness_exit EXIT
}

# Exit handler — only deletes VNets if --cleanup was passed
_harness_exit() {
  if [[ "$HARNESS_CLEANUP" == "true" ]]; then
    echo ""
    echo -e "${BLUE}[harness]${NC} --cleanup: deleting VNets..."
    if [[ -n "$BASE_VNET_ID" ]]; then
      forktender delete "$BASE_VNET_ID" --json >/dev/null 2>&1 || true
      echo -e "${GREEN}[harness]${NC} Deleted Base VNet: $BASE_VNET_ID"
    fi
    if [[ -n "$MAINNET_VNET_ID" ]]; then
      forktender delete "$MAINNET_VNET_ID" --json >/dev/null 2>&1 || true
      echo -e "${GREEN}[harness]${NC} Deleted Mainnet VNet: $MAINNET_VNET_ID"
    fi
  fi
  print_summary
}

# ── Snapshot / Revert ────────────────────────────────────────────────────────

take_snapshot() {
  local url="$1"
  forktender rpc snapshot "$url" --json | jq -r '.result'
}

revert_snapshot() {
  local url="$1"
  local snapshot_id="$2"
  forktender rpc revert "$url" "$snapshot_id" --json >/dev/null
}

# ── Time Manipulation ────────────────────────────────────────────────────────

advance_time() {
  local url="$1"
  local seconds="$2"
  forktender rpc increase-time "$url" "$seconds" --json >/dev/null
  # Mine a block so the new timestamp takes effect
  forktender rpc increase-blocks "$url" 1 --json >/dev/null
}

# ── Account Funding ──────────────────────────────────────────────────────────

fund_eth() {
  local url="$1"
  local addr="$2"
  local ether="${3:-10}"
  forktender rpc set-balance "$url" "$addr" "$ether" --json >/dev/null
}

fund_erc20_max() {
  # set-erc20 with specific amounts fails on proxy tokens (Base USDC).
  # Use set-max-erc20 which works reliably across all token types.
  local url="$1"
  local token="$2"
  local addr="$3"
  forktender rpc set-max-erc20 "$url" "$token" "$addr" --json >/dev/null
}

# Fund a test user with ETH and USDC for a given chain.
# Does NOT fund MAI — max-uint256 MAI breaks deposits (ERC20 overflow on transfer).
# Tests that need MAI should deposit USDC first, or call fund_mai() explicitly.
fund_test_user() {
  local url="$1"
  local user="$2"
  shift 2

  if [[ "$url" == "$BASE_VNET_URL" ]]; then
    fund_eth "$url" "$user" 10
    fund_erc20_max "$url" "$BASE_USDC" "$user"
  else
    fund_eth "$url" "$user" 10
    fund_erc20_max "$url" "$MAINNET_USDC" "$user"
  fi
}

# Fund MAI separately when needed (e.g., for scheduleWithdraw tests).
# Uses cast to transfer from PSM's MAI pool or directly via set-max-erc20.
# WARNING: Do not call this if the user will later receive MAI from a deposit.
fund_mai() {
  local url="$1"
  local user="$2"
  if [[ "$url" == "$BASE_VNET_URL" ]]; then
    fund_erc20_max "$url" "$BASE_MAI" "$user"
  else
    fund_erc20_max "$url" "$MAINNET_MAI" "$user"
  fi
}

fund_owner() {
  local url="$1"
  fund_eth "$url" "$PSM_OWNER" 10
}

# ── Contract Interaction Helpers ─────────────────────────────────────────────

# Read a view function (cast call)
psm_call() {
  local url="$1"
  local psm="$2"
  local sig="$3"
  shift 3
  cast call "$psm" "$sig" "$@" --rpc-url "$url"
}

# Gas limit for all transactions. Fork gas estimation underestimates for deep call
# stacks (e.g., PSM → Beefy vault → strategy → Morpho → USDC proxy → blacklist check).
# 10M gas is generous but safe — real Base block limit is 60M.
TX_GAS_LIMIT="${TX_GAS_LIMIT:-10000000}"

# Send a transaction (cast send --unlocked)
psm_send() {
  local url="$1"
  local from="$2"
  local psm="$3"
  local sig="$4"
  shift 4
  cast send "$psm" "$sig" "$@" --from "$from" --unlocked --gas-limit "$TX_GAS_LIMIT" --rpc-url "$url" 2>&1
}

# Send a transaction and expect it to revert — returns 0 if it reverted, 1 if it succeeded
expect_revert() {
  local url="$1"
  local from="$2"
  local psm="$3"
  local sig="$4"
  shift 4
  local output
  if output=$(cast send "$psm" "$sig" "$@" --from "$from" --unlocked --gas-limit "$TX_GAS_LIMIT" --rpc-url "$url" 2>&1); then
    # Check if the transaction reverted (status 0)
    local status
    status=$(echo "$output" | grep -i "status" | head -1 | grep -oE '0x[0-9a-fA-F]+|[0-9]+' | tail -1)
    if [[ "$status" == "0" || "$status" == "0x0" ]]; then
      return 0  # reverted as expected
    fi
    return 1  # succeeded when we expected revert
  else
    return 0  # cast itself errored, likely a revert
  fi
}

# Approve ERC20 spending
approve() {
  local url="$1"
  local from="$2"
  local token="$3"
  local spender="$4"
  local amount="$5"
  cast send "$token" "approve(address,uint256)" "$spender" "$amount" \
    --from "$from" --unlocked --gas-limit "$TX_GAS_LIMIT" --rpc-url "$url" >/dev/null 2>&1
}

# Read ERC20 balance
balance_of() {
  local url="$1"
  local token="$2"
  local addr="$3"
  cast call "$token" "balanceOf(address)(uint256)" "$addr" --rpc-url "$url"
}

# ── Assertion Helpers ────────────────────────────────────────────────────────

# Strip cast output to a clean decimal integer.
# Cast returns values like: "7237005577332262[7.237e75]" or "  1000000  " or "true"
# We strip whitespace, the [annotation] suffix, and leading zeros.
normalize() {
  echo "$1" | tr -d '[:space:]' | sed 's/\[.*\]//' | sed 's/^0x0*/0x/' | sed 's/^0*\([1-9]\)/\1/' | sed 's/^$/0/'
}

# uint256-safe comparison using Python (bash arithmetic overflows at 2^63)
# Also handles boolean strings (true/false) from cast output
_py_cmp() {
  python3 -c "
def parse(v):
    if v.lower() == 'true': return 1
    if v.lower() == 'false': return 0
    return int(v)
a = parse('${1:-0}')
b = parse('${2:-0}')
op = '${3}'
if op == 'eq': exit(0 if a == b else 1)
if op == 'gt': exit(0 if a > b else 1)
if op == 'lt': exit(0 if a < b else 1)
exit(1)
"
}

# uint256-safe subtraction: prints a - b
uint_sub() {
  python3 -c "print(int('${1:-0}') - int('${2:-0}'))"
}

assert_eq() {
  local actual
  local expected
  actual=$(normalize "$1")
  expected=$(normalize "$2")
  local msg="${3:-}"
  if _py_cmp "$actual" "$expected" "eq"; then
    return 0
  else
    echo -e "  ${RED}ASSERT_EQ FAILED${NC}: expected=$expected actual=$actual ${msg}"
    return 1
  fi
}

assert_gt() {
  local actual
  local threshold
  actual=$(normalize "$1")
  threshold=$(normalize "$2")
  local msg="${3:-}"
  if _py_cmp "$actual" "$threshold" "gt"; then
    return 0
  else
    echo -e "  ${RED}ASSERT_GT FAILED${NC}: actual=$actual not > threshold=$threshold ${msg}"
    return 1
  fi
}

assert_lt() {
  local actual
  local threshold
  actual=$(normalize "$1")
  threshold=$(normalize "$2")
  local msg="${3:-}"
  if _py_cmp "$actual" "$threshold" "lt"; then
    return 0
  else
    echo -e "  ${RED}ASSERT_LT FAILED${NC}: actual=$actual not < threshold=$threshold ${msg}"
    return 1
  fi
}

# ── Test Runner ──────────────────────────────────────────────────────────────

begin_test() {
  CURRENT_TEST="$1"
  echo -e "${BLUE}[TEST]${NC} $CURRENT_TEST"
}

pass() {
  echo -e "  ${GREEN}PASS${NC}: $CURRENT_TEST"
  PASS_COUNT=$((PASS_COUNT + 1))
}

fail() {
  local reason="${1:-}"
  echo -e "  ${RED}FAIL${NC}: $CURRENT_TEST ${reason}"
  FAIL_COUNT=$((FAIL_COUNT + 1))
}

skip() {
  local reason="${1:-}"
  echo -e "  ${YELLOW}SKIP${NC}: $CURRENT_TEST ${reason}"
  SKIP_COUNT=$((SKIP_COUNT + 1))
}

# Run a test function, catch failures.
# Temporarily disable errexit so the parent doesn't exit on test failure,
# while the subshell uses set -e so assertion failures propagate correctly.
run_test() {
  local test_fn="$1"
  begin_test "$test_fn"
  local rc
  set +e
  ( set -e; "$test_fn" )
  rc=$?
  set -e
  if [[ "$rc" -eq 0 ]]; then
    pass
  else
    fail
  fi
}

print_summary() {
  echo ""
  echo "════════════════════════════════════════════════════"
  echo -e " Results: ${GREEN}${PASS_COUNT} passed${NC}, ${RED}${FAIL_COUNT} failed${NC}, ${YELLOW}${SKIP_COUNT} skipped${NC}"
  echo "════════════════════════════════════════════════════"
  if (( FAIL_COUNT > 0 )); then
    exit 1
  fi
}

# ── Resolve chain-specific addresses ─────────────────────────────────────────

usdc_for_url() {
  if [[ "$1" == "$BASE_VNET_URL" ]]; then echo "$BASE_USDC"; else echo "$MAINNET_USDC"; fi
}

mai_for_url() {
  if [[ "$1" == "$BASE_VNET_URL" ]]; then echo "$BASE_MAI"; else echo "$MAINNET_MAI"; fi
}

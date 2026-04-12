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

# Tenderly Starter plan: 50 cumulative blocks per VNet. The counter is
# monotonic — evm_revert resets eth_blockNumber but NOT the internal counter.
# Forktender tracks blocks per-VNet in SQLite (~/.cache/forktender/blocks.db).
# The harness reads it via `forktender blocks <slug> --json`.
VNET_BLOCK_LIMIT="${VNET_BLOCK_LIMIT:-50}"
_BLOCK_WARNING_SHOWN=false

# Forktender CLI retry config — let it handle transient TU window limits
# (5000 TU/s window, resets in ~1s). 10 retries with 1.1s base backoff.
export FORKTENDER_MAX_RETRIES="${FORKTENDER_MAX_RETRIES:-10}"
export FORKTENDER_BACKOFF_BASE_MS="${FORKTENDER_BACKOFF_BASE_MS:-1100}"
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

# ── Block Budget Tracking ────────────────────────────────────────────────────
# Tenderly's 50-block limit is cumulative and monotonic. evm_revert resets
# eth_blockNumber but NOT the internal counter (no RPC to query it).
# We track it ourselves by incrementing BLOCKS_MINED on every block-mining op.

# SQLite DB path — same as forktender uses
_BLOCKS_DB="$HOME/.cache/forktender/blocks.db"

# Read blocks mined for current VNet from SQLite.
_get_blocks() {
  local vnet_id="${BASE_VNET_ID:-}"
  if [[ -z "$vnet_id" ]]; then echo "0"; return; fi
  sqlite3 "$_BLOCKS_DB" "SELECT COALESCE(blocks_mined, 0) FROM vnet_blocks WHERE vnet_id = '$vnet_id'" 2>/dev/null || echo "0"
}

# Increment block counter in SQLite. Called after every cast send.
_record_block() {
  local vnet_id="${BASE_VNET_ID:-}"
  if [[ -z "$vnet_id" ]]; then return; fi
  sqlite3 "$_BLOCKS_DB" "
    INSERT INTO vnet_blocks (vnet_id, blocks_mined) VALUES ('$vnet_id', 1)
    ON CONFLICT(vnet_id) DO UPDATE SET blocks_mined = blocks_mined + 1
  " 2>/dev/null || true
}

# Check block budget. Call AFTER _record_block.
# Warns at 80%, rotates VNet at limit.
_check_block_budget() {
  local count
  count=$(_get_blocks)

  if [[ $count -ge $VNET_BLOCK_LIMIT ]]; then
    echo -e "${RED}[blocks]${NC} BLOCK BUDGET EXHAUSTED: ${count}/${VNET_BLOCK_LIMIT}. Rotating VNet..." >&2
    _rotate_base_vnet
    return
  fi

  if [[ $count -ge 40 && "$_BLOCK_WARNING_SHOWN" != "true" ]]; then
    echo -e "  ${YELLOW}[blocks]${NC} WARNING: ${count}/${VNET_BLOCK_LIMIT} blocks used (80%)" >&2
    _BLOCK_WARNING_SHOWN=true
  fi
}

# Delete current Base VNet, create fresh one.
_rotate_base_vnet() {
  echo -e "${YELLOW}[harness]${NC} Rotating Base VNet (block limit reached)..."
  forktender delete "$BASE_SLUG" --json >/dev/null 2>&1 || true
  BASE_VNET_URL=""
  BASE_VNET_ID=""
  BASE_FUNDED_SNAPSHOT=""
  _BLOCK_WARNING_SHOWN=false
  _create_and_fund_base
  echo -e "${GREEN}[harness]${NC} VNet rotated. Fresh budget: $(_get_blocks)/${VNET_BLOCK_LIMIT}"
}

# Simple retry wrapper — retries once after 2s on any failure.
# With the harness counter, block-exhaustion -32004 never reaches here.
# Any -32004 that does is a transient TU window limit (~1s reset).
_rpc_with_retry() {
  local url="$1"
  shift
  local output rc

  set +e
  output=$("$@" 2>&1)
  rc=$?
  set -e

  if [[ $rc -eq 0 ]]; then
    echo "$output"
    return 0
  fi

  # Retry once after 2s for transient errors
  sleep 2
  set +e
  output=$("$@" 2>&1)
  rc=$?
  set -e
  echo "$output"
  return $rc
}

# ── VNet Lifecycle ───────────────────────────────────────────────────────────
# VNets are reused across runs via deterministic slugs. Create only when needed.
# Use --cleanup to explicitly delete, --fresh to force re-create.

BASE_SLUG="psm-v2-base-tests"
MAINNET_SLUG="psm-v2-mainnet-tests"

# Try to resolve an existing VNet by slug. Prints "id url".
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
  # Pre-approve the primary test PSM (Gauntlet Prime) for both test users.
  # Each approve is 1 mined block. Baking them into the funded snapshot means
  # individual tests don't burn blocks on redundant max-uint approvals.
  echo -e "${BLUE}[harness]${NC} Pre-approving primary PSM (Gauntlet Prime)..."
  approve "$BASE_VNET_URL" "$TEST_USER_1" "$BASE_USDC" "$BASE_GAUNTLET_PRIME_PSM" "$(cast max-uint)"
  approve "$BASE_VNET_URL" "$TEST_USER_1" "$BASE_MAI" "$BASE_GAUNTLET_PRIME_PSM" "$(cast max-uint)"
  approve "$BASE_VNET_URL" "$TEST_USER_2" "$BASE_USDC" "$BASE_GAUNTLET_PRIME_PSM" "$(cast max-uint)"
  approve "$BASE_VNET_URL" "$TEST_USER_2" "$BASE_MAI" "$BASE_GAUNTLET_PRIME_PSM" "$(cast max-uint)"
  echo -e "${GREEN}[harness]${NC} Primary PSM pre-approved (4 blocks)"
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
  _BLOCK_WARNING_SHOWN=false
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
  # Pre-approve the primary Mainnet PSM (Steakhouse) for both test users.
  echo -e "${BLUE}[harness]${NC} Pre-approving primary PSM (Steakhouse)..."
  approve "$MAINNET_VNET_URL" "$TEST_USER_1" "$MAINNET_USDC" "$MAINNET_STEAKHOUSE_PSM" "$(cast max-uint)"
  approve "$MAINNET_VNET_URL" "$TEST_USER_1" "$MAINNET_MAI" "$MAINNET_STEAKHOUSE_PSM" "$(cast max-uint)"
  approve "$MAINNET_VNET_URL" "$TEST_USER_2" "$MAINNET_USDC" "$MAINNET_STEAKHOUSE_PSM" "$(cast max-uint)"
  approve "$MAINNET_VNET_URL" "$TEST_USER_2" "$MAINNET_MAI" "$MAINNET_STEAKHOUSE_PSM" "$(cast max-uint)"
  echo -e "${GREEN}[harness]${NC} Primary PSM pre-approved (4 blocks)"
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
  _BLOCK_WARNING_SHOWN=false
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
  # snapshot does NOT mine a block on Tenderly
  _rpc_with_retry "$url" forktender rpc snapshot "$url" --json | jq -r '.result'
}

revert_snapshot() {
  local url="$1"
  local snapshot_id="$2"
  _record_block  # revert DOES mine a block on Tenderly
  _rpc_with_retry "$url" forktender rpc revert "$url" "$snapshot_id" --json >/dev/null
}

# ── Time Manipulation ────────────────────────────────────────────────────────

advance_time() {
  local url="$1"
  local seconds="$2"
  _record_block  # evm_increaseTime mines a block on Tenderly
  _rpc_with_retry "$url" forktender rpc increase-time "$url" "$seconds" --json >/dev/null
}

# ── Account Funding ──────────────────────────────────────────────────────────

fund_eth() {
  local url="$1"
  local addr="$2"
  local ether="${3:-10}"
  _record_block  # cheatcodes mine a block on Tenderly
  _rpc_with_retry "$url" forktender rpc set-balance "$url" "$addr" "$ether" --json >/dev/null
}

fund_erc20_max() {
  # set-erc20 with specific amounts fails on proxy tokens (Base USDC).
  # Use set-max-erc20 which works reliably across all token types.
  local url="$1"
  local token="$2"
  local addr="$3"
  _record_block  # cheatcodes mine a block on Tenderly
  _rpc_with_retry "$url" forktender rpc set-max-erc20 "$url" "$token" "$addr" --json >/dev/null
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

# Read a view function (cast call) — with rate limit retry
psm_call() {
  local url="$1"
  local psm="$2"
  local sig="$3"
  shift 3
  _rpc_with_retry "$url" cast call "$psm" "$sig" "$@" --rpc-url "$url"
}

# Gas limit for all transactions. Fork gas estimation underestimates for deep call
# stacks (e.g., PSM → Beefy vault → strategy → Morpho → USDC proxy → blacklist check).
# 10M gas is generous but safe — real Base block limit is 60M.
TX_GAS_LIMIT="${TX_GAS_LIMIT:-10000000}"

# Send a transaction (cast send --unlocked) — mines 1 block
psm_send() {
  local url="$1"
  local from="$2"
  local psm="$3"
  local sig="$4"
  shift 4
  _rpc_with_retry "$url" cast send "$psm" "$sig" "$@" --from "$from" --unlocked --gas-limit "$TX_GAS_LIMIT" --rpc-url "$url"
  _record_block
  _check_block_budget
}

# Send a transaction and expect it to revert — returns 0 if it reverted, 1 if it succeeded.
# Mines 1 block regardless of revert (Tenderly mines the block even for reverted txs).
expect_revert() {
  local url="$1"
  local from="$2"
  local psm="$3"
  local sig="$4"
  shift 4
  _record_block
  _check_block_budget
  local output
  if output=$(cast send "$psm" "$sig" "$@" --from "$from" --unlocked --gas-limit "$TX_GAS_LIMIT" --rpc-url "$url" 2>&1); then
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

# Approve ERC20 spending — mines 1 block
approve() {
  local url="$1"
  local from="$2"
  local token="$3"
  local spender="$4"
  local amount="$5"
  _rpc_with_retry "$url" cast send "$token" "approve(address,uint256)" "$spender" "$amount" \
    --from "$from" --unlocked --gas-limit "$TX_GAS_LIMIT" --rpc-url "$url" >/dev/null
  _record_block
  _check_block_budget
}

# Read ERC20 balance — with rate limit retry
balance_of() {
  local url="$1"
  local token="$2"
  local addr="$3"
  _rpc_with_retry "$url" cast call "$token" "balanceOf(address)(uint256)" "$addr" --rpc-url "$url"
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

skip() {
  local reason="${1:-}"
  echo -e "  ${YELLOW}SKIP${NC}: $CURRENT_TEST ${reason}"
  SKIP_COUNT=$((SKIP_COUNT + 1))
}

# Run a test function, catch failures.
# Takes a snapshot BEFORE the test and reverts AFTER — guaranteed cleanup even
# if an assertion kills the subshell via set -e. Individual tests should NOT
# call take_snapshot / revert_snapshot themselves.
run_test() {
  local test_fn="$1"
  begin_test "$test_fn"
  local pre_blocks
  pre_blocks=$(_get_blocks)

  # Snapshot all active VNets so we can revert regardless of test outcome
  local base_snap="" mainnet_snap=""
  if [[ -n "$BASE_VNET_URL" ]]; then
    base_snap=$(take_snapshot "$BASE_VNET_URL")
  fi
  if [[ -n "$MAINNET_VNET_URL" ]]; then
    mainnet_snap=$(take_snapshot "$MAINNET_VNET_URL")
  fi

  local rc
  set +e
  ( set -e; "$test_fn" )
  rc=$?
  set -e

  # ALWAYS revert — best-effort
  if [[ -n "$base_snap" ]]; then
    revert_snapshot "$BASE_VNET_URL" "$base_snap" || echo -e "  ${YELLOW}[warn]${NC} Base snapshot revert failed" >&2
  fi
  if [[ -n "$mainnet_snap" ]]; then
    revert_snapshot "$MAINNET_VNET_URL" "$mainnet_snap" || echo -e "  ${YELLOW}[warn]${NC} Mainnet snapshot revert failed" >&2
  fi

  local post_blocks
  post_blocks=$(_get_blocks)
  local blocks_this_test=$((post_blocks - pre_blocks))
  if [[ "$rc" -eq 0 ]]; then
    echo -e "  ${GREEN}PASS${NC}: $CURRENT_TEST (+${blocks_this_test} blocks, ${post_blocks}/${VNET_BLOCK_LIMIT} total)"
    PASS_COUNT=$((PASS_COUNT + 1))
  else
    echo -e "  ${RED}FAIL${NC}: $CURRENT_TEST (+${blocks_this_test} blocks, ${post_blocks}/${VNET_BLOCK_LIMIT} total)"
    FAIL_COUNT=$((FAIL_COUNT + 1))
  fi
}

print_summary() {
  echo ""
  echo -e " Blocks mined: $(_get_blocks)/${VNET_BLOCK_LIMIT}"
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

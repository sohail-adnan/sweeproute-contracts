#!/usr/bin/env bash
# One-command testnet E2E proof for SweepFactory.
#
#   PRIVATE_KEY=0x... ./scripts/testnet-e2e.sh            # Base Sepolia
#   CHAIN=bsc-testnet PRIVATE_KEY=0x... ./scripts/testnet-e2e.sh
#
# What it does, on a real testnet with real blocks:
#   1. Deploys TestnetMockStablecoin (tUSD, testnet-only, NOT Circle USDC /
#      Binance-Peg USDT) and SweepFactory pinned to it.
#   2. Mints 50 tUSD to the payer, derives the CREATE2 deposit address for
#      committed terms (merchant, operator, $1 flat + 1% platform, 2%
#      operator), and pays 50 tUSD to that address (the "invoice payment").
#   3. Watcher step: polls the chain until the payment block has
#      CONFIRMATIONS (default 2) confirmations and the forwarder balance
#      equals the gross amount.
#   4. Submits sweep(), then verifies merchant / operator / platform /
#      forwarder balances on-chain against the exact expected split.
#   5. Writes e2e-evidence.json (chain, addresses, tx hashes, balances).
#
# The only external prerequisite is native testnet gas in the payer wallet
# (Base Sepolia ETH or BSC Testnet tBNB from a faucet). If the balance is
# zero the script stops before sending anything and prints the exact
# address to fund. The private key is read from the environment, is never
# printed, and must be an ephemeral testnet-only key. Mainnet chain IDs
# are a hard stop.
set -euo pipefail
cd "$(dirname "$0")/.."

CHAIN="${CHAIN:-base-sepolia}"
CONFIRMATIONS="${CONFIRMATIONS:-2}"
EVIDENCE="${EVIDENCE:-e2e-evidence.json}"
# Default split recipients are the well-known public Anvil test addresses
# (no keys needed: they only receive mock testnet tokens). Override with
# MERCHANT / OPERATOR / PLATFORM for a run against real test wallets.
MERCHANT="${MERCHANT:-0x70997970C51812dc3A010C7d01b50e0d17dc79C8}"
OPERATOR="${OPERATOR:-0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC}"
PLATFORM="${PLATFORM:-0x90F79bf6EB2c4f870365E785982E1f101E93b906}"

case "$CHAIN" in
  base-sepolia) RPC_URL="${RPC_URL:-https://sepolia.base.org}"; EXPECT_CHAIN=84532; DECIMALS=6 ;;
  bsc-testnet)  RPC_URL="${RPC_URL:-https://bsc-testnet-rpc.publicnode.com}"; EXPECT_CHAIN=97; DECIMALS=18 ;;
  anvil)        RPC_URL="${RPC_URL:-http://127.0.0.1:8545}"; EXPECT_CHAIN=31337; DECIMALS=6 ;;
  *) echo "FAIL: CHAIN must be base-sepolia, bsc-testnet or anvil (got: $CHAIN)" >&2; exit 2 ;;
esac

command -v forge >/dev/null || { echo "FAIL: forge not on PATH (install Foundry)" >&2; exit 2; }
command -v cast  >/dev/null || { echo "FAIL: cast not on PATH (install Foundry)" >&2; exit 2; }
[ -n "${PRIVATE_KEY:-}" ] || { echo "FAIL: set PRIVATE_KEY to an ephemeral testnet-only key" >&2; exit 2; }

CHAIN_ID="$(cast chain-id --rpc-url "$RPC_URL")"
if [ "$CHAIN_ID" != "$EXPECT_CHAIN" ]; then
  echo "FAIL: RPC chain id $CHAIN_ID != expected $EXPECT_CHAIN for $CHAIN; refusing to send" >&2
  exit 2
fi
case "$CHAIN_ID" in 84532|97|31337) ;; *) echo "FAIL: chain $CHAIN_ID is not an allowed testnet" >&2; exit 2 ;; esac

PAYER="$(cast wallet address --private-key "$PRIVATE_KEY")"
NATIVE_BAL="$(cast balance "$PAYER" --rpc-url "$RPC_URL")"
echo "chain=$CHAIN id=$CHAIN_ID payer=$PAYER native_balance_wei=$NATIVE_BAL"
if [ "$NATIVE_BAL" = "0" ]; then
  echo "BLOCKER: payer has no native testnet gas. Fund this exact address, then re-run the same command:" >&2
  echo "  $PAYER" >&2
  echo "  Base Sepolia ETH: Coinbase CDP faucet / Alchemy / thirdweb (account, mainnet-balance or captcha gates apply)" >&2
  echo "  BSC Testnet tBNB: official BNB Chain faucet (captcha; may require mainnet BNB)" >&2
  exit 3
fi

forge build --quiet

deploy() { # contract_path:Name constructor_args...
  local target="$1"; shift
  cast send --rpc-url "$RPC_URL" --private-key "$PRIVATE_KEY" --json \
    --create "$(forge inspect "$target" bytecode)" "$@" \
    | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["contractAddress"], d["transactionHash"], int(d["blockNumber"],16))'
}
send() { # to signature args... -> "txhash blocknumber"
  cast send --rpc-url "$RPC_URL" --private-key "$PRIVATE_KEY" --json "$@" \
    | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["status"] in ("0x1",1), d; print(d["transactionHash"], int(d["blockNumber"],16))'
}
bal() { cast call "$1" "balanceOf(address)(uint256)" "$2" --rpc-url "$RPC_URL" | awk '{print $1}'; }

read -r TOKEN TOKEN_TX _ <<<"$(deploy TestnetMockStablecoin "constructor(uint8)" "$DECIMALS")"
read -r FACTORY FACTORY_TX _ <<<"$(deploy SweepFactory "constructor(address,address,uint8)" "$PLATFORM" "$TOKEN" "$DECIMALS")"
[ -n "$TOKEN" ] && [ -n "$FACTORY" ] || { echo "FAIL: deploy failed" >&2; exit 1; }
echo "token=$TOKEN factory=$FACTORY"

# Big-integer math via python3: at 18 decimals (BSC) gross is 5e19, which
# overflows bash signed 64-bit arithmetic and would corrupt the terms.
read -r GROSS PLATFORM_FEE OPERATOR_FEE NET <<<"$(python3 -c "
scale = 10 ** $DECIMALS
gross = 50 * scale                    # 50.00 tUSD
platform = scale + gross // 100       # \$1.00 flat + 1.00%
operator = gross * 2 // 100           # 2.00%
print(gross, platform, operator, gross - platform - operator)")"
ORDER_ID="$(cast keccak "sweeproute-e2e-$(date +%s)-$PAYER")"
TERMS="($MERCHANT,$OPERATOR,$ORDER_ID,$TOKEN,$DECIMALS,1000000,100,200,$GROSS)"
FORWARDER="$(cast call "$FACTORY" "computeAddress((address,address,bytes32,address,uint8,uint32,uint16,uint16,uint256))(address)" "$TERMS" --rpc-url "$RPC_URL")"
INIT_CODE_HASH="$(cast call "$FACTORY" "INIT_CODE_HASH()(bytes32)" --rpc-url "$RPC_URL")"
echo "forwarder=$FORWARDER init_code_hash=$INIT_CODE_HASH gross=$GROSS platform_fee=$PLATFORM_FEE operator_fee=$OPERATOR_FEE net=$NET"

M0="$(bal "$TOKEN" "$MERCHANT")"; O0="$(bal "$TOKEN" "$OPERATOR")"; P0="$(bal "$TOKEN" "$PLATFORM")"
send "$TOKEN" "mint(address,uint256)" "$PAYER" "$GROSS" >/dev/null
read -r PAY_TX PAY_BLOCK <<<"$(send "$TOKEN" "transfer(address,uint256)" "$FORWARDER" "$GROSS")"
echo "payment_tx=$PAY_TX block=$PAY_BLOCK"

# Watcher: wait for CONFIRMATIONS real blocks past the payment, then check
# the forwarder actually holds the gross amount.
TRIES=0
while :; do
  HEAD="$(cast block-number --rpc-url "$RPC_URL")"
  [ $((HEAD - PAY_BLOCK)) -ge "$CONFIRMATIONS" ] && break
  # Local Anvil only mines on transactions; mine empty blocks explicitly.
  if [ "$CHAIN_ID" = "31337" ]; then cast rpc evm_mine --rpc-url "$RPC_URL" >/dev/null; fi
  TRIES=$((TRIES + 1)); [ "$TRIES" -lt 150 ] || { echo "FAIL: watcher timed out waiting for $CONFIRMATIONS confirmations" >&2; exit 1; }
  sleep 2
done
F_BAL="$(bal "$TOKEN" "$FORWARDER")"
echo "watcher: head=$HEAD confirmations=$((HEAD - PAY_BLOCK)) forwarder_balance=$F_BAL"
[ "$F_BAL" = "$GROSS" ] || { echo "FAIL: forwarder balance $F_BAL != gross $GROSS" >&2; exit 1; }

read -r SWEEP_TX SWEEP_BLOCK <<<"$(send "$FACTORY" "sweep(((address,address,bytes32,address,uint8,uint32,uint16,uint16,uint256),uint256))" "($TERMS,$NET)")"
echo "sweep_tx=$SWEEP_TX block=$SWEEP_BLOCK"

M1="$(bal "$TOKEN" "$MERCHANT")"; O1="$(bal "$TOKEN" "$OPERATOR")"; P1="$(bal "$TOKEN" "$PLATFORM")"; F1="$(bal "$TOKEN" "$FORWARDER")"
python3 - "$EVIDENCE" <<PYEOF
import json, sys
ev = {
  "chain": "$CHAIN", "chain_id": $CHAIN_ID, "init_code_hash": "$INIT_CODE_HASH",
  "payer": "$PAYER", "token_mock_tusd": "$TOKEN", "factory": "$FACTORY",
  "forwarder": "$FORWARDER", "merchant": "$MERCHANT", "operator": "$OPERATOR",
  "platform": "$PLATFORM", "order_id": "$ORDER_ID", "decimals": $DECIMALS,
  "gross": $GROSS, "platform_fee": $PLATFORM_FEE, "operator_fee": $OPERATOR_FEE, "net": $NET,
  "tx": {"deploy_token": "$TOKEN_TX", "deploy_factory": "$FACTORY_TX",
         "payment": "$PAY_TX", "sweep": "$SWEEP_TX"},
  "blocks": {"payment": $PAY_BLOCK, "sweep": $SWEEP_BLOCK},
  "balances_before": {"merchant": $M0, "operator": $O0, "platform": $P0},
  "balances_after": {"merchant": $M1, "operator": $O1, "platform": $P1, "forwarder": $F1},
}
assert ev["balances_after"]["merchant"] - ev["balances_before"]["merchant"] == $NET, ev
assert ev["balances_after"]["operator"] - ev["balances_before"]["operator"] == $OPERATOR_FEE, ev
assert ev["balances_after"]["platform"] - ev["balances_before"]["platform"] == $PLATFORM_FEE, ev
assert ev["balances_after"]["forwarder"] == 0, ev
json.dump(ev, open(sys.argv[1], "w"), indent=2)
print(json.dumps(ev, indent=2))
print("E2E PASS: merchant/operator/platform deltas match the committed split exactly")
PYEOF

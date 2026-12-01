#!/usr/bin/env bash
# Settle — full live deployment + loop-proof runbook.
#
# Topology:
#   SettleReactive  -> Reactive Lasna testnet (chain 5318007)
#   SettleVault     -> Base Sepolia (chain 84532), origin of ScheduleSet + callback target
#
# Prerequisites (the ONLY manual step):
#   The deployer address must hold >= 0.12 Base Sepolia ETH.
#   Claim from any Base Sepolia faucet (Alchemy / QuickNode / Coinbase CDP).
#   Everything else — including lREACT for Lasna — is obtained by this script
#   through the Reactive faucet-exchange contract on Base Sepolia.
#
# Usage:
#   export PRIVATE_KEY=...        # deployer key (dedicated testnet wallet only!)
#   export BENEFICIARY=0x...      # who receives the allowance
#   ./script/deploy.sh
#
# The script is resumable in spirit: every step prints what it did; if it stops,
# read the last step number and continue manually from the runbook in the README.
set -euo pipefail

: "${PRIVATE_KEY:?Set PRIVATE_KEY (dedicated testnet wallet)}"
: "${BENEFICIARY:?Set BENEFICIARY (allowance recipient address)}"

BASE_RPC="${BASE_RPC:-https://sepolia.base.org}"
LASNA_RPC="${LASNA_RPC:-https://lasna-rpc.rnk.dev}"
BASE_PROXY="0x476F44b11F5C942c58f4c8E3d0300E5710743585"   # Reactive callback proxy, Base Sepolia
FAUCET_EXCHANGE="0x2afaFD298b23b62760711756088F75B7409f5967" # lREACT exchange, Base Sepolia
OWNER="$(cast wallet address --private-key "$PRIVATE_KEY")"

AMOUNT_PER_PERIOD="${AMOUNT_PER_PERIOD:-0.005ether}"
PERIOD_SECONDS="${PERIOD_SECONDS:-180}"
VAULT_FUND="${VAULT_FUND:-0.05ether}"
RSC_FUND_LREACT="${RSC_FUND_LREACT:-3ether}"   # lREACT sent with the RSC deployment

echo "Deployer: $OWNER"
echo "Beneficiary: $BENEFICIARY"

echo "== Preflight: balances =="
BAL="$(cast balance "$OWNER" --rpc-url "$BASE_RPC")"
echo "Base Sepolia balance (wei): $BAL"
LB0="$(cast balance "$OWNER" --rpc-url "$LASNA_RPC")"
echo "Lasna lREACT balance (wei): $LB0"
# Resumable: if a previous run already exchanged (lREACT >= 5), only the vault
# funding + Base gas remain, so the Base Sepolia requirement drops to 0.06 ETH.
python3 - "$BAL" "$LB0" <<'PY'
import sys
bal, lb = int(sys.argv[1]), int(sys.argv[2])
need = 60_000_000_000_000_000 if lb >= 5_000_000_000_000_000_000 else 120_000_000_000_000_000
if bal < need:
    sys.exit(f"Need >= {need} wei Base Sepolia ETH. Claim from a Base Sepolia faucet first.")
PY

echo "== Build =="
forge build

if python3 - "$LB0" <<'PY'
import sys
sys.exit(0 if int(sys.argv[1]) >= 5_000_000_000_000_000_000 else 1)
PY
then
  echo "== Step 1: SKIPPED (lREACT already >= 5 from a previous run) =="
else
  echo "== Step 1: exchange 0.1 Base Sepolia ETH -> 10 lREACT on Lasna =="
  cast send "$FAUCET_EXCHANGE" "request(address)" "$OWNER" \
    --value 0.1ether --rpc-url "$BASE_RPC" --private-key "$PRIVATE_KEY"
  echo "Waiting for lREACT to land on Lasna..."
  for i in $(seq 1 30); do
    LB="$(cast balance "$OWNER" --rpc-url "$LASNA_RPC")"
    echo "  lREACT balance (wei): $LB"
    python3 - "$LB" <<'PY' && break
import sys
sys.exit(0 if int(sys.argv[1]) >= 5_000_000_000_000_000_000 else 1)
PY
    sleep 10
  done
fi

echo "== Step 2: deploy SettleReactive on Lasna (cast --create; forge script cannot run its constructor) =="
RSC_BYTECODE="$(python3 -c "import json;print(json.load(open('out/SettleReactive.sol/SettleReactive.json'))['bytecode']['object'])")"
RSC_TX="$(cast send --value "$RSC_FUND_LREACT" \
  --rpc-url "$LASNA_RPC" --private-key "$PRIVATE_KEY" --json --create "$RSC_BYTECODE")"
RSC="$(echo "$RSC_TX" | python3 -c "import json,sys;print(json.load(sys.stdin)['contractAddress'])")"
RSC_DEPLOY_TX="$(echo "$RSC_TX" | python3 -c "import json,sys;print(json.load(sys.stdin)['transactionHash'])")"
echo "SettleReactive: $RSC (deploy tx $RSC_DEPLOY_TX)"

echo "== Step 3: deploy SettleVault on Base Sepolia =="
VAULT_BYTECODE="$(python3 -c "import json;print(json.load(open('out/SettleVault.sol/SettleVault.json'))['bytecode']['object'])")"
ARGS="$(cast abi-encode "constructor(address,address)" "$BASE_PROXY" "$RSC")"
VAULT_TX="$(cast send \
  --rpc-url "$BASE_RPC" --private-key "$PRIVATE_KEY" --json --create "${VAULT_BYTECODE}${ARGS#0x}")"
VAULT="$(echo "$VAULT_TX" | python3 -c "import json,sys;print(json.load(sys.stdin)['contractAddress'])")"
VAULT_DEPLOY_TX="$(echo "$VAULT_TX" | python3 -c "import json,sys;print(json.load(sys.stdin)['transactionHash'])")"
echo "SettleVault: $VAULT (deploy tx $VAULT_DEPLOY_TX)"

echo "== Step 4: link vault on the reactive contract (subscribes to ScheduleSet) =="
cast send "$RSC" "setVault(address)" "$VAULT" --rpc-url "$LASNA_RPC" --private-key "$PRIVATE_KEY"

echo "== Step 5: fund the vault =="
cast send "$VAULT" --value "$VAULT_FUND" --rpc-url "$BASE_RPC" --private-key "$PRIVATE_KEY"

echo "== Step 6: configure the schedule (emits ScheduleSet -> mirrored on Lasna) =="
CONFIGURE_TX="$(cast send "$VAULT" "configure(address,uint256,uint256)" "$BENEFICIARY" "$AMOUNT_PER_PERIOD" "$PERIOD_SECONDS" \
  --rpc-url "$BASE_RPC" --private-key "$PRIVATE_KEY" --json | python3 -c "import json,sys;print(json.load(sys.stdin)['transactionHash'])")"
echo "configure tx (origin event): $CONFIGURE_TX"

echo "== Step 7: wait for the loop to fire (Cron100 tick -> reactive tx -> callback -> Paid) =="
echo "Polling vault.paidPeriods() ..."
for i in $(seq 1 60); do
  PAID="$(cast call "$VAULT" "paidPeriods()(uint256)" --rpc-url "$BASE_RPC")"
  echo "  paidPeriods = $PAID"
  [ "$PAID" != "0" ] && break
  sleep 20
done

echo "== Evidence =="
echo "--- Paid events on the vault (Base Sepolia) ---"
# The public Base Sepolia RPC caps eth_getLogs at 200 blocks per request and
# Lasna at 30,000 — scan bounded windows instead of --from-block 0.
BASE_HEAD="$(cast block-number --rpc-url "$BASE_RPC")"
SCAN_FROM=$((BASE_HEAD - 4000)); [ "$SCAN_FROM" -lt 0 ] && SCAN_FROM=0
F=$SCAN_FROM
while [ "$F" -le "$BASE_HEAD" ]; do
  T=$((F + 199)); [ "$T" -gt "$BASE_HEAD" ] && T=$BASE_HEAD
  cast logs --rpc-url "$BASE_RPC" --address "$VAULT" "Paid(uint256,address,uint256,uint256)" \
    --from-block "$F" --to-block "$T" 2>/dev/null || true
  F=$((T + 1))
done
echo "--- PayoutRequested events on the reactive contract (Lasna) ---"
LASNA_HEAD="$(cast block-number --rpc-url "$LASNA_RPC")"
LASNA_FROM=$((LASNA_HEAD - 29999)); [ "$LASNA_FROM" -lt 0 ] && LASNA_FROM=0
cast logs --rpc-url "$LASNA_RPC" --address "$RSC" "PayoutRequested(uint256,address,uint256)" \
  --from-block "$LASNA_FROM" --to-block "$LASNA_HEAD" || true
echo "--- Beneficiary balance (Base Sepolia) ---"
cast balance "$BENEFICIARY" --rpc-url "$BASE_RPC"

cat <<EOF

DEPLOYMENT SUMMARY
  SettleReactive (Lasna 5318007):        $RSC
    deploy tx:                           $RSC_DEPLOY_TX
  SettleVault (Base Sepolia 84532):      $VAULT
    deploy tx:                           $VAULT_DEPLOY_TX
  configure tx (ScheduleSet origin):     $CONFIGURE_TX
  Record the reactive tx + callback tx hashes from the event logs above /
  Reactscan (Lasna) and Basescan (Base Sepolia), then fill in the README table.
EOF

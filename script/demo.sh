#!/usr/bin/env bash
# Scripted demo run. Usage:
#   script/demo.sh setup    # mint demo tokens, approve, register on both chains
#   script/demo.sh drain    # "thief" (holding the user's key) moves one token on Base
#   script/demo.sh panic    # alternative: user presses panic() on Base
#   script/demo.sh status   # balances of user and safe on both chains
set -euo pipefail
export PATH="$HOME/.foundry/bin:$PATH" FOUNDRY_DISABLE_NIGHTLY_WARNING=1
cd "$(dirname "$0")/.."
set -a; source .env; source deployments.env; set +a

USER=$(cast wallet address --private-key "$PRIVATE_KEY")
THIEF=$(cast wallet address --private-key "$THIEF_PRIVATE_KEY")
MAX=0xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff
THRESHOLD=100000000000000000000 # 100 tokens

send() { cast send "$@" --private-key "$PRIVATE_KEY" --json | sed -n 's/.*"transactionHash": *"\(0x[0-9a-f]*\)".*/\1/p'; }
bal() { cast call "$2" "balanceOf(address)(uint256)" "$3" --rpc-url "$1" | awk '{print $1}'; }

case "${1:-status}" in
  setup)
    for chain in BASE UNI; do
      if [ $chain = BASE ]; then RPC=$BASE_SEPOLIA_RPC; G=$GUARDIAN_BASE; U=$USDC_BASE; W=$WETH_BASE
      else RPC=$UNICHAIN_SEPOLIA_RPC; G=$GUARDIAN_UNI; U=$USDC_UNI; W=$WETH_UNI; fi
      echo "== $chain"
      send "$U" "mint(address,uint256)" "$USER" 1000ether --rpc-url "$RPC" >/dev/null
      send "$W" "mint(address,uint256)" "$USER" 1000ether --rpc-url "$RPC" >/dev/null
      send "$U" "approve(address,uint256)" "$G" $MAX --rpc-url "$RPC" >/dev/null
      send "$W" "approve(address,uint256)" "$G" $MAX --rpc-url "$RPC" >/dev/null
      if [ "$(cast call "$G" "isActive(address)(bool)" "$USER" --rpc-url "$RPC")" = true ]; then echo "   already protected, tokens refilled"
      else echo "   register tx: $(send "$G" "register(address,uint256,address[])" "$SAFE_ADDRESS" $THRESHOLD "[$U,$W]" --rpc-url "$RPC")"; fi
    done ;;
  drain)
    echo "thief moves 500 dUSDC out of the user's wallet on Base..."
    echo "   origin tx: $(cast send "$USDC_BASE" "transfer(address,uint256)" "$THIEF" 500ether --rpc-url "$BASE_SEPOLIA_RPC" --private-key "$PRIVATE_KEY" --json | sed -n 's/.*"transactionHash": *"\(0x[0-9a-f]*\)".*/\1/p')"
    echo "   (signed with the user's key: that's the point, the thief has it)" ;;
  panic)
    echo "   panic tx: $(send "$GUARDIAN_BASE" "panic()" --rpc-url "$BASE_SEPOLIA_RPC")" ;;
  status)
    for chain in BASE UNI; do
      if [ $chain = BASE ]; then RPC=$BASE_SEPOLIA_RPC; U=$USDC_BASE; W=$WETH_BASE
      else RPC=$UNICHAIN_SEPOLIA_RPC; U=$USDC_UNI; W=$WETH_UNI; fi
      echo "$chain  user: usdc=$(bal $RPC $U $USER) weth=$(bal $RPC $W $USER) | safe: usdc=$(bal $RPC $U $SAFE_ADDRESS) weth=$(bal $RPC $W $SAFE_ADDRESS) | thief usdc=$(bal $RPC $U $THIEF)"
    done ;;
esac

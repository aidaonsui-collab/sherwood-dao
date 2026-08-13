#!/usr/bin/env bash
# Launch SherwoodDAO / $Swood on pools.fun PartyFactory (Robinhood Chain).
# Default: mine salt + simulate. BROADCAST=1 in .env to send.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT"

if [[ -f "$ROOT/.env" ]]; then
  set -a
  # shellcheck disable=SC1091
  source "$ROOT/.env"
  set +a
fi

RPC_URL="${RPC_URL:-https://rpc.mainnet.chain.robinhood.com}"
FACTORY="${FACTORY:-0x626C3d09B65bF5d1D40E0D5F25e19fa49783B3D4}"
WETH="${WETH:-0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73}"
DEPLOYER="${DEPLOYER:-0xB01eB72f3a4B4CaF2696324D9F775669f081f666}"
NAME="${NAME:-SherwoodDAO}"
SYMBOL="${SYMBOL:-Swood}"
DEV_BUY_ETH="${DEV_BUY_ETH:-0}"
BROADCAST="${BROADCAST:-0}"

URI="$(tr -d '\n' < "$ROOT/metadata.uri")"
if [[ -z "$URI" ]]; then
  echo "missing $ROOT/metadata.uri" >&2
  exit 1
fi

echo "== pools.fun launch =="
echo "name     $NAME"
echo "symbol   $SYMBOL"
echo "deployer $DEPLOYER"
echo "factory  $FACTORY"
echo "pair     WETH $WETH"
echo "uri len  ${#URI}"

paused="$(cast call "$FACTORY" "paused()(bool)" --rpc-url "$RPC_URL")"
if [[ "$paused" == "true" ]]; then
  echo "factory is paused" >&2
  exit 1
fi

tick_out="$(cast call "$FACTORY" "startTickFor(address)(int24,bool)" "$WETH" --rpc-url "$RPC_URL")"
TICK="$(printf '%s\n' "$tick_out" | awk 'NR==1{print $1}')"
LIVE="$(printf '%s\n' "$tick_out" | awk 'NR==2{print $1}')"
echo "startTick $TICK  live=$LIVE"

mine_salt() {
  local i salt token
  echo "== mining CREATE2 salt (token must sort below WETH) =="
  for i in $(seq 0 20000); do
    salt="$(printf '0x%064x' "$i")"
    token="$(cast call "$FACTORY" \
      "computeTokenAddress(address,bytes32,string,string,string)(address)" \
      "$DEPLOYER" "$salt" "$NAME" "$SYMBOL" "$URI" \
      --rpc-url "$RPC_URL" | awk 'NR==1{print $1}')"
    if python3 - "$token" "$WETH" <<'PY'
import sys
a=int(sys.argv[1], 16)
b=int(sys.argv[2], 16)
sys.exit(0 if a < b else 1)
PY
    then
      echo "$salt" > "$ROOT/salt.txt"
      echo "$token" > "$ROOT/predicted-token.txt"
      echo "salt  $salt"
      echo "token $token"
      return 0
    fi
    if (( i % 25 == 0 )); then
      echo "  tried $i ..."
    fi
  done
  echo "failed to mine a token0 salt in 20000 tries" >&2
  exit 1
}

if [[ -f "$ROOT/salt.txt" && -f "$ROOT/predicted-token.txt" ]]; then
  SALT="$(tr -d '\n' < "$ROOT/salt.txt")"
  TOKEN="$(tr -d '\n' < "$ROOT/predicted-token.txt")"
  check="$(cast call "$FACTORY" \
    "computeTokenAddress(address,bytes32,string,string,string)(address)" \
    "$DEPLOYER" "$SALT" "$NAME" "$SYMBOL" "$URI" \
    --rpc-url "$RPC_URL" | awk 'NR==1{print $1}')"
  if [[ "${check,,}" != "${TOKEN,,}" ]]; then
    echo "saved salt no longer matches URI/name; reminting"
    mine_salt
    SALT="$(tr -d '\n' < "$ROOT/salt.txt")"
    TOKEN="$(tr -d '\n' < "$ROOT/predicted-token.txt")"
  else
    echo "reusing salt $SALT"
    echo "token      $TOKEN"
  fi
else
  mine_salt
  SALT="$(tr -d '\n' < "$ROOT/salt.txt")"
  TOKEN="$(tr -d '\n' < "$ROOT/predicted-token.txt")"
fi

DEADLINE="$(( $(date +%s) + 3600 ))"
DEV_WEI="$(cast --to-wei "$DEV_BUY_ETH" eth)"

# Simulate with devBuyMinOut=0 to read the exact fill, then pin it.
echo "== simulate launch =="
SIM_ARGS=(
  "$FACTORY"
  "launch(string,string,string,bytes32,address,int24,uint256,address,address,uint256,uint256)(address,address,uint256)"
  "$NAME" "$SYMBOL" "$URI" "$SALT" "$WETH" "$TICK" "$DEADLINE"
  "$DEPLOYER" "$DEPLOYER" 0 0
  --value "$DEV_WEI"
  --from "$DEPLOYER"
  --rpc-url "$RPC_URL"
)

if ! SIM_OUT="$(cast call "${SIM_ARGS[@]}" 2>&1)"; then
  echo "$SIM_OUT" >&2
  echo "simulation failed. Common causes: factory paused, tick moved, deployer != creator, not enough ETH for gas+dev buy." >&2
  exit 1
fi

TOKEN_OUT="$(printf '%s\n' "$SIM_OUT" | awk 'NR==1{print $1}')"
POOL_OUT="$(printf '%s\n' "$SIM_OUT" | awk 'NR==2{print $1}')"
DEV_OUT="$(printf '%s\n' "$SIM_OUT" | awk 'NR==3{print $1}')"
echo "sim token  $TOKEN_OUT"
echo "sim pool   $POOL_OUT"
echo "sim buyOut $DEV_OUT"
echo "$POOL_OUT" > "$ROOT/predicted-pool.txt"

if [[ "$BROADCAST" != "1" ]]; then
  echo
  echo "Dry run only. To send:"
  echo "  1. Put the deployer key in $ROOT/.env  (see .env.example)"
  echo "  2. BROADCAST=1 $ROOT/launch.sh"
  echo
  echo "Do not paste the private key into chat."
  exit 0
fi

if [[ -z "${PRIVATE_KEY:-}" ]]; then
  echo "BROADCAST=1 but PRIVATE_KEY is empty in $ROOT/.env" >&2
  exit 1
fi

# Normalize 0x prefix
if [[ "$PRIVATE_KEY" != 0x* ]]; then
  PRIVATE_KEY="0x$PRIVATE_KEY"
fi

got="$(cast wallet address --private-key "$PRIVATE_KEY")"
if [[ "${got,,}" != "${DEPLOYER,,}" ]]; then
  echo "PRIVATE_KEY is for $got, expected $DEPLOYER" >&2
  exit 1
fi

# Re-read tick immediately before send
tick_out="$(cast call "$FACTORY" "startTickFor(address)(int24,bool)" "$WETH" --rpc-url "$RPC_URL")"
TICK="$(printf '%s\n' "$tick_out" | awk 'NR==1{print $1}')"
DEADLINE="$(( $(date +%s) + 1800 ))"

echo "== broadcasting =="
cast send "$FACTORY" \
  "launch(string,string,string,bytes32,address,int24,uint256,address,address,uint256,uint256)" \
  "$NAME" "$SYMBOL" "$URI" "$SALT" "$WETH" "$TICK" "$DEADLINE" \
  "$DEPLOYER" "$DEPLOYER" 0 "$DEV_OUT" \
  --value "$DEV_WEI" \
  --private-key "$PRIVATE_KEY" \
  --rpc-url "$RPC_URL" \
  --gas-limit 8000000 | tee "$ROOT/broadcast.log"

echo
echo "token $TOKEN"
echo "explorer https://robinhoodchain.blockscout.com/token/$TOKEN"
echo "sushi    https://www.sushi.com/robinhood/launchpad/token/${TOKEN,,}"

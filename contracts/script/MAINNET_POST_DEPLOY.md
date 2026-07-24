# Mainnet post-deploy (Robinhood Chain 4663)

## What DeployMainnet already does

| Step | Status |
| --- | --- |
| Core stack (Authority, WOOD, sWOOD, Treasury, Camp, Heist, Vault, RangeBound, Redeem) | Yes |
| Real USDG seed + ManualOracle @ $1 | Yes |
| TaxCollector deployed, exempt, recipients/split | Yes |
| **5% tax locked** (`taxBps=500`, `taxLocked=true`) | Yes |
| Tax **active** on a pair | **No** — needs `setTaxedPair` |
| TaxCollector **convert()** | **No** — needs router + WOOD oracle |
| **EthHeistRouter** (buy with ETH) | **If `WETH_ADDRESS` set** — still needs `V2_ROUTER` |
| Heist bond market | **No** |
| RangeBound spot oracle | **No** |
| Multi-asset RFV (SGOV) | **No** |

## ConfigureMainnet — all follow-ups in one script

```bash
cd contracts
set -a && source .env && set +a

# Required — paste from DeployMainnet logs
export WOOD=0x...
export TREASURY=0x...
export HEIST=0x...
export RANGE_BOUND=0x...
export TAX_COLLECTOR=0x...
export USDG=0x...          # same as USDG_ADDRESS at deploy
export USDG_ORACLE=0x...

# ── Follow-ups (omit any line to skip that step) ───────────────────────────

# 1) Activate 5% tax on the live WOOD/USDG pair
export WOOD_PAIR=0x...

# 2) TaxCollector convert path + EthHeistRouter (ETH → USDG → bond)
export V2_ROUTER=0x...                   # WETH/USDG (and WOOD/USDG for tax convert)
export ETH_HEIST_ROUTER=0x...            # from DeployMainnet if WETH_ADDRESS was set
export TAX_POOL=0x...                    # optional, informational
export WOOD_SPOT_PRICE_WAD=1000000000000000000   # $1 ManualOracle, or set WOOD_SPOT_ORACLE=
# export WOOD_SPOT_ORACLE=0x...
export TAX_MAX_SLIPPAGE_BPS=100          # 1% below oracle fair (default)

# 3) RangeBound uses the same WOOD_SPOT_* as above (auto)

# 4) Open USDG Heist market (testnet shape: ≥ RFV floor, 2× price default)
export HEIST_ENABLE=1
export HEIST_CAPACITY=1000000000000000000000   # 1000 WOOD (18-dec)
export HEIST_VESTING_SEC=432000                # 5 days
export HEIST_CV_MULT_BPS=20000                 # controlVariable = minPrice * 2

# 5) Optional second reserve (SGOV / bill / equity token)
# export SGOV_ADDRESS=0x...
# export SGOV_PRICE_WAD=1000000000000000000    # or SGOV_ORACLE=
# export SGOV_UI_MULT_WAD=1000000000000000000  # 1e18 full RFV; 0.9e18 haircut
# export SGOV_DECIMALS=18                      # optional; defaults to token.decimals()

# Dry-run
forge script script/ConfigureMainnet.s.sol --tc ConfigureMainnet \
  --rpc-url https://rpc.mainnet.chain.robinhood.com -vvvv

# Broadcast
forge script script/ConfigureMainnet.s.sol --tc ConfigureMainnet \
  --rpc-url https://rpc.mainnet.chain.robinhood.com --broadcast -vvvv
```

### Order of operations (script internal)

1. Resolve WOOD spot oracle (existing or deploy `ManualOracle`)
2. `WOOD.setTaxedPair(WOOD_PAIR, true)` → 5% tax goes live on buys/sells
3. `TaxCollector.setRouter` + `setWoodOracle` + `setMaxSlippageBps`
4. `EthHeistRouter.setRouter(V2_ROUTER)` if `ETH_HEIST_ROUTER` set
5. `RangeBound.setSpotOracle`
6. `Heist.setMarket(USDG, …)` if `HEIST_ENABLE=1`
7. `Treasury.registerAsset(SGOV, …)` if `SGOV_ADDRESS` set

### Buy with ETH (after Heist market + EthHeistRouter router are live)

```bash
# minUsdgOut = slippage floor in USDG raw units (6 dec on mainnet)
ETH_ROUTER=0x...
cast send "$ETH_ROUTER" "bondWithEth(uint256,uint256)" \
  0 $(($(date +%s)+600)) \
  --value 0.1ether --rpc-url "$RPC" --private-key "$PRIVATE_KEY"
```

Flow: ETH → swap to USDG on V2 path → `Heist.depositFor(buyer)` → bond credits the sender.

### Notes

- **Tax is permanently locked** — you cannot change the 5% rate after deploy. You *can* still list new pairs with `setTaxedPair`.
- **TaxCollector USDG floor** scales to **6-dec USDG** (mainnet). Unit tests still use 18-dec mocks.
- **Heist** requires USDG already registered at full RFV with matching oracle (DeployMainnet does this).
- **Treasury USDG from convert** lands on the Treasury contract address as ERC-20 balance; if you want it in RFV accounting, deposit via `Treasury.deposit` (governor/`RESERVE_DEPOSITOR`) or re-point `setRecipients` to a depositor wallet.

## Stake / unstake smoke (cast)

```bash
RPC=https://rpc.mainnet.chain.robinhood.com
CAMP=0x...
WOOD=0x...
set -a && source .env && set +a
FROM=$(cast wallet address --private-key "$PRIVATE_KEY")

amount=100000000000000000   # 0.1 WOOD
cast send "$WOOD" "approve(address,uint256)" "$CAMP" "$amount" \
  --rpc-url "$RPC" --private-key "$PRIVATE_KEY"
cast send "$CAMP" "stake(uint256)" "$amount" \
  --rpc-url "$RPC" --private-key "$PRIVATE_KEY"

SWOOD=$(cast call "$CAMP" "sWood()(address)" --rpc-url "$RPC")
shares=$(cast call "$SWOOD" "balanceOf(address)(uint256)" "$FROM" --rpc-url "$RPC")
cast send "$CAMP" "unstake(uint256)" "$shares" \
  --rpc-url "$RPC" --private-key "$PRIVATE_KEY"
```

Expected: stake mints sWOOD; unstake returns the same WOOD (index starts 1:1; no rebase required).

# Mainnet post-deploy smoke (cast)

After a successful `DeployMainnet` broadcast, fill in the printed addresses and run these
against Robinhood Chain mainnet.

**Deploy defaults (testnet parity):** WOOD transfer tax is **5% (500 bps)** on registered
pairs only; TaxCollector is exempt and split **33.4% Treasury / 66.6% platform**. Tax config
is **permanently locked** at deploy (`taxLocked=true` — no later `setTax`). Tax stays inert
until `WOOD.setTaxedPair(pool, true)` (pair listing is still open after lock).

This smoke exercises **stake / unstake** — no bond market, no pool.

```bash
RPC=https://rpc.mainnet.chain.robinhood.com
# from DeployMainnet logs:
CAMP=0x...
WOOD=0x...
# deployer (same key as deploy)
set -a && source .env && set +a
FROM=$(cast wallet address --private-key "$PRIVATE_KEY")

# ── balances ──────────────────────────────────────────────────────────────
cast balance "$FROM" --rpc-url "$RPC"
cast call "$WOOD" "balanceOf(address)(uint256)" "$FROM" --rpc-url "$RPC"
cast call "$CAMP" "woodBalanceOf(address)(uint256)" "$FROM" --rpc-url "$RPC"

# ── stake a small amount of WOOD (e.g. 0.1 WOOD = 1e17 wei if 18-dec) ─────
AMOUNT=100000000000000000   # 0.1 WOOD
cast send "$WOOD" "approve(address,uint256)" "$CAMP" "$amount" \
  --rpc-url "$RPC" --private-key "$PRIVATE_KEY"

cast send "$CAMP" "stake(uint256)" "$amount" \
  --rpc-url "$RPC" --private-key "$PRIVATE_KEY"

cast call "$CAMP" "woodBalanceOf(address)(uint256)" "$FROM" --rpc-url "$RPC"
SWOOD=$(cast call "$CAMP" "sWood()(address)" --rpc-url "$RPC")
cast call "$SWOOD" "balanceOf(address)(uint256)" "$FROM" --rpc-url "$RPC"

# ── unstake all shares ────────────────────────────────────────────────────
shares=$(cast call "$SWOOD" "balanceOf(address)(uint256)" "$FROM" --rpc-url "$RPC")
cast send "$CAMP" "unstake(uint256)" "$shares" \
  --rpc-url "$RPC" --private-key "$PRIVATE_KEY"

cast call "$WOOD" "balanceOf(address)(uint256)" "$FROM" --rpc-url "$RPC"
cast call "$CAMP" "woodBalanceOf(address)(uint256)" "$FROM" --rpc-url "$RPC"
```

Expected: stake mints sWOOD shares, unstake returns the same WOOD amount (index starts 1:1;
no rebase required for this smoke).

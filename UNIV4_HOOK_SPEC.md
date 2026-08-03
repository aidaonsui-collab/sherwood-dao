# SherwoodHook — Uniswap v4 spec (Phase 2)

**Status:** implemented in `contracts/src/SherwoodHook.sol` (tests green). Not mainnet-deployed.

One hook contract on the WOOD/USDG v4 pool that does two jobs sharing a single `beforeSwap` entry
and a single `backingPerWood()` read:

1. **Takes protocol revenue at swap time, in USDG** — replacing the WOOD fee-on-transfer tax.
2. **Prices the RangeBound band directionally** — automating the ask side that PROTOCOL.md says
   has "no NET-style equivalent."

Both need the same two numbers (RFV and pool spot) on the same call, which is the whole reason
they belong in one contract rather than two.

## Why this is worth doing

The current revenue path is `WOOD.transfer` tax → `TaxCollector` accumulates WOOD →
`convert()` sells WOOD→USDG through a V2 router behind an oracle floor. That design costs:

| Problem | Cause |
| --- | --- |
| WOOD is a fee-on-transfer token | Most aggregators and routers refuse FOT tokens outright |
| LPs are taxed entering and exiting | Tax fires when `isTaxedPair[from] \|\| isTaxedPair[to]`, and add/remove liquidity transfers against the pair |
| A registry to maintain | `isTaxExempt` exists only so the collector can sell without re-skimming itself |
| A sandwich surface | `convert()` needs `woodOracle` + `maxSlippageBps` purely to defend its own swap |
| A V2 dependency | Blocked on a live market that does not exist yet |

Charging the fee inside the swap deletes all five. WOOD becomes a clean ERC-20, Treasury receives
USDG directly, and `TaxCollector`, `woodOracle`, `maxSlippageBps` and the exempt registry all
become dead code for the v4 market.

**This does not fight the tax lock.** PROTOCOL.md ships mainnet with `taxBps = 500` permanently
locked, but `setTaxedPair` is deliberately outside the lock. The v4 pool is simply never registered
as a taxed pair — the rate stays frozen at 5% and inert, and the hook charges instead. No unlock
path is needed and none is proposed.

**Never tax the PoolManager.** v4 transfers hit `PoolManager`, not a pair contract. Calling
`WOOD.setTaxedPair(poolManager, true)` would re-FOT every WOOD movement through any v4 pool.
Deployment rule: leave the v4 pool unset, and never register PoolManager as a taxed pair.
A V2 pair (if one exists later) may still be taxed independently.

## Economics change (product decision — confirmed for Phase 2)

Today's transfer-tax path (PROTOCOL + `DeployMainnet`) splits convert proceeds
**66.6% platform / 33.4% Treasury**. This hook sends **100% of skimmed USDG to Treasury**.
Destination is constructor-immutable; no platform split on the swap path.

That is intentional for Phase 2:

- Disclosed revenue lands in one place (Treasury), matching the PROTOCOL posture that platform
  splits are opt-in exceptions, not the default.
- If a platform share is ever wanted again, it belongs in **Treasury accounting** (one disclosed
  place), not in the swap hook.
- PROTOCOL.md revenue table must be updated in the same PR as implementation so docs match
  shipped economics.

Platform tax revenue on the v4 market is therefore **retired**, not relocated into the hook.

## Scope

**In:** swap-time protocol fee in USDG (hook deltas only); directional band pricing; fee routing
to Treasury with deposit fail-safe; a pool-derived TWAP `IPriceOracle`; governor configuration;
fail-safe behaviour; decimal-aware spot and amounts.

**Out (Phase 2):** hook-owned POL, JIT liquidity, `beforeAddLiquidity` gating, routing sells into
`Redeem`, epoch-aligned fee regimes, multi-pool support. Listed in *Deferred* with reasons.

## Contract

`SherwoodHook is BaseHook, IPriceOracle` — one pool, one hook, immutable wiring:

```solidity
constructor(
    IPoolManager _poolManager,
    address      _authority,   // GOVERNOR gate (address + cast, matches other modules)
    address      _treasury,    // backingPerWood() + fee destination
    address      _wood,
    address      _usdg
)
```

Read `usdgDecimals = IERC20Metadata(_usdg).decimals()` once at deploy (same pattern as `Redeem`
and `TaxCollector`). Do not assume 18. WOOD is 18-dec.

Permissions required (these bits must be mined into the address — see *Deployment*):

| Flag | Why |
| --- | --- |
| `BEFORE_SWAP` | read RFV + spot, compute fee bps, return input delta on buys |
| `BEFORE_SWAP_RETURNS_DELTA` | take the protocol fee when USDG is the input (buys) |
| `AFTER_SWAP` | write the TWAP observation; take fee on sells if needed |
| `AFTER_SWAP_RETURNS_DELTA` | take the protocol fee when USDG is the output (sells) |

### Fee path decision (resolved)

**Protocol fee only via hook return deltas.** Not via dynamic LP fee.

| Mechanism | Who is paid | Used here? |
| --- | --- | --- |
| `updateDynamicLPFee` / `LPFeeLibrary.DYNAMIC_FEE_FLAG` | LPs | **No** |
| `BeforeSwapDelta` / after-swap return delta | Hook → Treasury | **Yes** |

Band rates (0–20%) are protocol revenue. Applying them as LP fees would pay LPs instead of
Treasury; applying both would double-charge. Therefore:

- Initialize the pool with a **fixed LP fee of 0** (or a separately justified small constant LP
  fee that is *not* the band schedule — default **0** for Phase 2).
- Do **not** set `DYNAMIC_FEE_FLAG`. Do **not** call `updateDynamicLPFee` for band logic.
- Fee bps from the band table are applied only when building the hook's currency deltas.

## Mechanism A — the fee is always taken in USDG

The protocol must never accumulate WOOD again; that is what forced `convert()` to exist.

| Direction | Input | Fee taken | Where |
| --- | --- | --- | --- |
| Buy | USDG → WOOD | on the USDG **input** | `beforeSwap`, positive delta in USDG |
| Sell | WOOD → USDG | on the USDG **output** | `afterSwap`, positive delta in USDG |

In both cases the hook takes USDG from the PoolManager and forwards it to `Treasury` via
`treasury.deposit(usdg, amount)` (hook holds **`RESERVE_DEPOSITOR`**). Prefer `deposit` over
`donate` so the allowlist and audit trail stay explicit.

Invariant: **the hook never holds WOOD, never mints, and never burns.** It touches USDG only,
toward Treasury. Transient USDG on the hook is allowed only as a deposit fail-safe (below).

Emits `SwapFeeTaken(sender, isSell, feeBps, usdgAmount)` on every successful skim — same
disclosure posture as `TransferTaxed` and `BondClaimed`. On deposit failure emit
`FeeDepositFailed(sender, isSell, feeBps, usdgAmount)` instead (fee still taken from the swap;
USDG sits on the hook until recovered).

### Swap accounting matrix (launch support)

Currency order is address-sorted in the `PoolKey`. Implement `isSell` / `isBuy` from
`zeroForOne` and whether `currency0` is WOOD, not from human labels.

**Phase 2 launch: support exactIn fully; exactOut must not mis-account.**

| User intent | exact | Fee timing | Delta meaning |
| --- | --- | --- | --- |
| Buy WOOD | exactIn USDG | `beforeSwap` | Take `feeBps` of **specified** USDG input; remainder swaps for WOOD |
| Buy WOOD | exactOut WOOD | — | **Unsupported at launch:** revert in hook (or document router-only exactIn). ExactOut buy fee on unspecified USDG is easy to get wrong; defer. |
| Sell WOOD | exactIn WOOD | `afterSwap` | Take `feeBps` of **actual USDG output**; user receives net |
| Sell WOOD | exactOut USDG | — | **Unsupported at launch:** revert. ExactOut sell implies gross-up or shortfall; defer. |

UniversalRouter / aggregator paths that are exactIn-only work. If a caller forces exactOut,
fail closed (revert that swap) rather than charge an ambiguous fee. Expand the matrix in a
later revision only with dedicated tests for both amountSpecified signs.

Fee formula (native USDG decimals, not WAD):

```
feeUsdg = usdgAmount * feeBps / 10_000
```

where `usdgAmount` is the specified input (buy exactIn) or the observed output (sell exactIn),
already in `usdgDecimals` units.

## Mechanism B — directional band pricing

Reuses the band already specified in `RangeBound` (`lowerBps = 9_500`, `upperBps = 10_500`), read
from the same `Treasury.backingPerWood()`:

```
backing = treasury.backingPerWood()            // WAD, USD per WOOD
lower   = backing * lowerBps / 10_000
upper   = backing * upperBps / 10_000
spot    = poolSpotWad()                        // WAD; see Decimal-aware spot
isSell  = swapping WOOD -> USDG

spot <  lower  ->  fee = isSell ? sellFeeBelow : buyFeeBelow     // defend the floor
spot >  upper  ->  fee = isSell ? sellFeeAbove : buyFeeAbove     // sell into strength
otherwise      ->  fee = isSell ? baseSellFee  : baseBuyFee
```

Suggested defaults, all governor-settable:

| Regime | Sell (WOOD→USDG) | Buy (USDG→WOOD) |
| --- | --- | --- |
| Below band | `2_000` (20%) | `0` |
| In band | `500` (5%) | `500` (5%) |
| Above band | `100` (1%) | `1_500` (15%) |

In-band 5% deliberately matches the locked `taxBps`, so behaviour at launch is what the current
design would have produced on the tax path — the band only changes things at the edges.
(Economics destination differs: 100% Treasury vs prior platform split; see *Economics change*.)

`MAX_HOOK_FEE_BPS = 2_000` mirrors `WOOD.MAX_TAX_BPS`: the same 20% ceiling, the same reason (a
seatbelt against a confiscatory rate, not a target). Every setter reverts above it.

**This is the automated ask.** Above the band the hook makes buying expensive and selling cheap
without a guardian transaction, continuously and permissionlessly. `RangeBound.executeAsk` stays
exactly as it is for discretionary ops; this does not replace or call it.

### Regime uses pre-swap pool spot (accepted trade-off)

Fee regime is selected from the **instantaneous pre-swap** pool price (`sqrtPriceX96` at
`beforeSwap`), not from the TWAP.

Consequences (accepted for Phase 2):

- A multi-hop sandwich can push spot across `lower`/`upper` so a victim lands in a high-fee
  regime (e.g. 15% buy above band).
- Large directional flow self-selects regime from the price *before* that trade moves the pool.
- TWAP is reserved for `IPriceOracle.latestPrice()` / RangeBound wiring, where manipulation
  resistance matters more than per-swap reactivity.

Document in threat notes; add a test that a prior hop moving spot above upper applies
`buyFeeAbove` on the subsequent buy. Future option: short TWAP for regime selection, or
hysteresis vs last observation — not Phase 2.

### Interaction with Redeem

Below band, pool sell fee is 20% while `Redeem` pays ~RFV minus `spreadBps` (default 1.5%).
Rational sellers leave the pool for Redeem. That is **intentional** floor defence: pool volume
may collapse below band; Redeem epoch caps still rate-limit outflows. Do not route swaps into
`Redeem` from the hook (breaks aggregators). Optional later: lower `sellFeeBelow` once Redeem
cap/epoch dynamics are proven live.

### Band sync with RangeBound

Hook `lowerBps`/`upperBps` are independent storage from `RangeBound`. Bounds match
(`0 < lower < upper ≤ 20_000`). Governor process keeps them aligned for ops clarity; on-chain
divergence is allowed and means fee regime ≠ guardian band gates — avoid unless deliberate.

## Decimal-aware spot

Production USDG is **6 decimals**; WOOD is **18**. Spot used for band logic must be WAD
(1e18 = $1 per WOOD when USDG ≈ $1):

```
// Pseudocode — implement carefully for currency0/currency1 order
raw = price from sqrtPriceX96 (token1 per token0 in raw units)
spotWad = adjust(raw, woodDecimals=18, usdgDecimals)  // → 1e18 USD per 1 WOOD
```

Unit test required: pool at economic 1:1 WOOD:USDG (accounting for decimals) →
`spotWad ≈ 1e18` (tolerance for tick spacing). Wrong decimal adjustment misplaces the entire band.

Fee **amounts** stay in native USDG units (`usdgDecimals`); only **prices** are WAD.

## Failure behaviour — fail *safe*, never fail *open*

### A. RFV read (`backingPerWood`)

`beforeSwap` depends on an external `backingPerWood()` that loops enabled assets and touches
oracles via `readPrice`. It can revert (e.g. `maxPriceAge != 0` and a stale feed), and RFV can
be zero or unusable. Three rules, in priority order:

1. **Never revert the swap because RFV failed.** A Treasury hiccup must not brick the market.
2. **Never fall through to a zero fee.** The failure mode of "cannot read RFV" is
   *charge the in-band rate*, not *charge nothing*.
3. **Never widen the band on stale data.** If the last good RFV is older than
   `maxBackingStaleness` (default 8h, Camp-aligned), stop applying band modulation and use the
   in-band rate.

```
try treasury.backingPerWood() returns (uint256 b) {
    // supply==0 returns WAD ($1) in Treasury today — not 0.
    // b==0 only when supply>0 and totalReserves==0 (unbacked).
    if (b == 0) return baseFee;          // unbacked supply -> base, not free
    cache = b; cachedAt = block.timestamp;
    return bandFee(b, spot, isSell);
} catch {
    if (block.timestamp - cachedAt <= maxBackingStaleness) return bandFee(cache, spot, isSell);
    return baseFee;                       // last resort: charge, do not stop charging
}
```

Explicitly: there is no configuration in which a swap executes with **no** fee because a read
failed. The only zero-fee case is a governor deliberately setting `buyFeeBelow = 0` to invite
floor-defence buying.

### B. Fee deposit (must not brick the market)

`treasury.deposit(usdg, amount)` reverts if USDG is disabled in the asset registry, the hook
lacks `RESERVE_DEPOSITOR`, allowance/balance is wrong, or the transfer fails. That must **not**
revert the swap.

```
// After taking USDG from PoolManager into the hook:
try this.safeDeposit(usdg, feeUsdg) {
    emit SwapFeeTaken(...);
} catch {
    // USDG remains on the hook; governor/ops recover via sweepToTreasury()
    emit FeeDepositFailed(...);
}
```

- `safeDeposit` is an external self-call or dedicated internal pattern so try/catch can catch
  reverts (Solidity try/catch only on external calls).
- Operational invariant: **USDG should stay enabled** for the life of the pool — that is ops
  discipline, not a code guarantee; the try/catch is the code guarantee.
- Constructor may set infinite ERC-20 allowance hook→Treasury after first successful path is
  proven in tests; still handle deposit failure.

`sweepToTreasury()` (governor-only): push any stranded USDG balance via `deposit`/`donate`;
never sweeps WOOD (balance should always be 0).

## Mechanism C — the hook as `woodSpotOracle`

`afterSwap` records observations; the hook implements the existing surface:

```solidity
function latestPrice() external view returns (uint256 priceE18, uint256 updatedAt);
```

so `RangeBound.setSpotOracle(hook)` works with no interface change, retiring `ManualOracle` from
the stability path once live.

**Must be a TWAP, not last-swap spot.** A single-swap read is trivially manipulable by the same
transaction that reads it, and this value may gate RangeBound. Minimum window `minTwapWindow`
(default 30 min); below that, `updatedAt` is returned stale on purpose so consumers apply their
own staleness rules rather than trusting a fresh-looking number.

### TWAP sketch (required before implement)

v4 core does not ship v3-style oracle observations; the hook owns storage:

| Piece | Phase 2 choice |
| --- | --- |
| What is stored | Tick (or log price) + timestamp per observation |
| Buffer | Ring buffer; cardinality governor-fixed at deploy or small constant (e.g. 64–256) |
| Update | On every `afterSwap` that moves the pool (skip zero-liquidity no-ops if any) |
| Read | Time-weighted mean tick over `[now - minTwapWindow, now]`, convert to `priceE18` with same decimal adjustment as `poolSpotWad` |
| Bootstrap | Until cumulative time ≥ `minTwapWindow`, return last price with **stale** `updatedAt` (e.g. `0` or `block.timestamp - minTwapWindow - 1`) so `Treasury.readPrice` / consumers reject if `maxPriceAge` is set |
| Gas | O(1) write per swap; O(window) or O(1) cumulative read — prefer cumulative tick like Uniswap v3 |

Porting v3 observation math or a GeomeanOracle-style accumulator is acceptable; inventing a
last-price "TWAP" is not.

Wiring this into `RangeBound` is **optional and separate** — ship the hook first, point the
oracle at it only once the TWAP has live history.

## Governance surface

All `onlyGovernor` via the existing `Authority`, all emitting events:

| Setter | Bounds |
| --- | --- |
| `setBandFees(sellBelow, buyBelow, sellBase, buyBase, sellAbove, buyAbove)` | each ≤ `MAX_HOOK_FEE_BPS` |
| `setBand(lowerBps, upperBps)` | `0 < lower < upper ≤ 20_000` (mirrors `RangeBound.setBand`) |
| `setMaxBackingStaleness(seconds)` | ≤ 24h |
| `setMinTwapWindow(seconds)` | ≥ 5 min |
| `setPaused(bool)` | fees fall to in-band base; band modulation off. **Never disables the fee.** |
| `sweepToTreasury()` | recover stranded USDG after `FeeDepositFailed` |

Deliberately **not** included: any setter that can send fees anywhere but `Treasury`. The
destination is constructor-immutable. The founder-fee/platform-split pattern from `Heist` and
`TaxCollector` is not reproduced here — if a split is ever wanted, it belongs in Treasury
accounting where it is one disclosed place, not in the swap path.

## Roles

| Role | Why the hook needs it |
| --- | --- |
| `RESERVE_DEPOSITOR` | `treasury.deposit(usdg, ...)` on every successful fee skim |

That is the entire list. The hook needs no `WOOD_MINTER`, no `RESERVE_SPENDER`, no
`GOVERNOR` — it cannot mint, cannot burn, and cannot move anything out of Treasury. Worth
stating because it is the strongest safety property in this design: a fully compromised hook can
misprice swaps, forgo revenue, or strand fees on itself, but **cannot drain reserves**.

(`donate` would avoid the role but loses the depositor allowlist; Phase 2 sticks to `deposit`.)

## Deployment

1. Vendor `v4-core` + `v4-periphery` (`lib/` currently holds only `forge-std` and
   `openzeppelin-contracts`) and add remappings.
2. **Mine the hook address.** v4 encodes permissions in the address, so the deploy is a CREATE2
   salt search for an address whose low bits carry the four flags above. Consequence worth
   internalising: **the hook is not upgradeable.** A new hook is a new address, which is a new
   `PoolKey`, which is a new pool with new liquidity. Get it right or plan a migration.
3. Deploy `SherwoodHook`, grant `RESERVE_DEPOSITOR`, confirm USDG is an enabled Treasury asset.
4. Initialize the WOOD/USDG pool with **fixed LP fee = 0** (not `DYNAMIC_FEE_FLAG`) and this hook.
5. Seed liquidity.
6. Leave `WOOD.setTaxedPair(v4Pool, ...)` **unset, permanently.** Never
   `setTaxedPair(poolManager, true)`. Registering the v4 pool (or PoolManager) as a taxed pair
   would charge transfer tax and/or FOT all v4 WOOD flows on top of the hook fee.
7. Later, once TWAP history exists: `RangeBound.setSpotOracle(hook)`.
8. Same PR as implementation: update PROTOCOL.md revenue section for 100% Treasury hook fees and
   inert transfer tax on the v4 market.

## Test plan

Beyond unit coverage of the fee maths:

- **Double-charge guard** — assert the v4 pool is not an `isTaxedPair`; a trade pays the hook fee
  exactly once and no transfer tax. Assert PoolManager is not taxed.
- **Fee currency** — after a buy and a sell, hook WOOD balance is 0 and Treasury USDG rose by
  exactly the expected amount (native decimals).
- **LP fee isolation** — pool LP fee is 0; protocol fee alone matches band table (no double charge).
- **Band boundaries** — fee flips at exactly `lower` and `upper`, tested at, one wei below, and one
  wei above each.
- **Spot decimals** — 1:1 economic pool with 18/6 decimals yields `spotWad ≈ 1e18`.
- **exactIn only** — exactOut buy/sell reverts (or is out of scope and covered by router constraints).
- **Treasury RFV reverts** — mock `backingPerWood()` to revert; assert the swap still succeeds and
  charges the in-band rate, **not** zero. This is the test that would have caught the fail-open
  guards in this project's history; it is the most important RFV test here.
- **Unbacked RFV** — `b == 0` path charges base fee.
- **Stale cache** — advance past `maxBackingStaleness`; assert fall-back to base, not to cached
  band pricing.
- **Deposit failure** — mock `deposit` revert (e.g. disable USDG asset); swap still succeeds; USDG
  stranded on hook; `FeeDepositFailed` emitted; `sweepToTreasury` recovers.
- **Regime sandwich note** — prior swap moves spot above upper; next buy pays `buyFeeAbove`.
- **TWAP manipulation** — single large swap must not move `latestPrice()` by more than the window
  allows; bootstrap returns stale `updatedAt`.
- **Fee ceiling** — every setter reverts above `MAX_HOOK_FEE_BPS`.
- **Pause** — band modulation off; base fees still charged.

## Open questions

- **Is PoolManager deployed on Robinhood testnet 46630?** Verified live on **mainnet 4663**
  (PoolManager `0x8366a39CC670B4001A1121B8F6A443A643e40951`, 48,021 bytecode chars; UniversalRouter
  `0x8876789976dEcBfCbBbe364623C63652db8C0904`, 49,095). Every Sherwood deploy so far is 46630 and
  **v4 there is unverified** — if absent, testing means a mainnet fork.
- **Gas per swap.** `backingPerWood()` loops enabled assets; if the registry grows, the live read
  may need to become cache-first with periodic refresh rather than try-first.
- **Small non-zero LP fee later?** Phase 2 default is 0. If LPs need a spread beyond inventory
  risk, that is a separate constant — never the band schedule.

## Deferred, with reasons

| Item | Why not now |
| --- | --- |
| Hook-owned POL | Wants liquidity to exist first; independent of the fee mechanism |
| Route sells into `Redeem` | Reverting or diverting swaps breaks aggregator routing; steep below-band sell fee already pushes volume to Redeem without touching the swap path |
| `beforeAddLiquidity` gating | Only useful if POL-only depth is wanted at launch — a launch decision, not a protocol one |
| Epoch-aligned fee regimes | Camp/Redeem run 8h epochs; aligning fees to them is a refinement once there is live data showing it matters |
| Multi-pool | One market exists. Generalising before that is speculation |
| exactOut fee accounting | Easy to mis-settle; exactIn covers UniversalRouter launch paths |
| TWAP-based fee regime | Instant spot accepted for Phase 2; TWAP reserved for oracle surface |
| Platform split on hook | Retired for v4 path; any future split is Treasury-side only |

## Review resolution log

| Review item | Resolution |
| --- | --- |
| Dynamic LP fee vs hook delta | Protocol deltas only; LP fee = 0; no `DYNAMIC_FEE_FLAG` |
| Deposit can brick swaps | try/catch deposit; strand + `sweepToTreasury`; emit `FeeDepositFailed` |
| exactIn/exactOut underspecified | Launch matrix: exactIn only; exactOut reverts |
| sqrtPriceX96 / 6-dec USDG | `poolSpotWad` + required 1:1 unit test |
| 66.6% platform split | Retired on v4 path; 100% Treasury; PROTOCOL update same PR |
| Fee-regime sandwich | Accepted; documented; test note |
| `b == 0` vs supply==0 | Comment fixed (WAD when supply 0) |
| TWAP stub | Observation ring + bootstrap stale `updatedAt` sketch |
| Redeem equilibrium | Intentional; documented |
| `donate` vs `deposit` | Prefer `deposit` + `RESERVE_DEPOSITOR` |
| Band sync RangeBound | Process-aligned; independent storage |
| PoolManager taxed | Explicit never |
| Constructor address style | Match modules (`address` + cast) |

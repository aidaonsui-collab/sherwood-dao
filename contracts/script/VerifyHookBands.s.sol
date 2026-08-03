// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {SherwoodHook} from "../src/SherwoodHook.sol";

/// @notice Live proof of the directional band schedule: below-band, above-band, both directions.
///
/// Drives the branches by MOVING THE BAND, not the market. `_feeBps` compares pool spot against
/// `backingPerWood * lowerBps/upperBps`, so shifting the band past a fixed spot exercises exactly
/// the same comparison a price move would — but deterministically, instead of depending on how far
/// a given swap size happens to push price against whatever liquidity is in range. The branch under
/// test is identical; only the way we get there is cheaper and repeatable.
///
/// Every assertion is an EXACT expected fee. "Treasury went up" would pass with the wrong rate.
///
///   PRIVATE_KEY=0x… POOL_MANAGER=0x… HOOK=0x… WOOD=0x… USDG=0x… TREASURY=0x… SWAP_ROUTER=0x… \
///     forge script script/VerifyHookBands.s.sol --tc VerifyHookBands \
///       --rpc-url https://rpc.testnet.chain.robinhood.com --broadcast
contract VerifyHookBands is Script {
    using PoolIdLibrary for PoolKey;
    struct Cfg {
        address hook;
        address wood;
        address usdg;
        address treasury;
        address swapRouter;
    }

    uint256 internal constant BUY_IN = 200 * 1e6; // 200 USDG
    uint256 internal constant SELL_IN = 200 ether; // 200 WOOD

    Cfg internal c;
    uint256 internal pk;

    function run() external {
        pk = vm.envUint("PRIVATE_KEY");
        c = Cfg({
            hook: vm.envAddress("HOOK"),
            wood: vm.envAddress("WOOD"),
            usdg: vm.envAddress("USDG"),
            treasury: vm.envAddress("TREASURY"),
            swapRouter: vm.envAddress("SWAP_ROUTER")
        });

        // BANDS ARE DERIVED FROM LIVE SPOT, NEVER HARDCODED.
        //
        // A first attempt assumed spot was still $1.00 and hardcoded 10500/11000 for the
        // below-band case. It wasn't: an earlier 1,000 USDG buy against thin liquidity had pushed
        // spot to ~$1.42, so that "below band" setting still left spot ABOVE the ceiling and the
        // hook correctly returned the above-band rate. The test was wrong, not the hook. Read
        // where spot actually is and place the band around it.

        // ── ABOVE BAND: ceiling comfortably under spot ────────────────────────
        _setBandRelativeToSpot(70, 85);
        console2.log("-- ABOVE band --");
        _expectBuy(SherwoodHook(c.hook).buyFeeAbove()); // 15%
        _expectSell(SherwoodHook(c.hook).sellFeeAbove()); // 1%

        // ── BELOW BAND: floor comfortably above spot ──────────────────────────
        _setBandRelativeToSpot(115, 130);
        console2.log("-- BELOW band --");
        _expectSell(SherwoodHook(c.hook).sellFeeBelow()); // 20%
        _expectBuy(SherwoodHook(c.hook).buyFeeBelow()); // 0% - must still SWAP, just free

        // ── IN BAND: straddle spot ────────────────────────────────────────────
        _setBandRelativeToSpot(95, 105);
        console2.log("-- IN band --");
        _expectBuy(SherwoodHook(c.hook).buyFeeBase()); // 5%
        _expectSell(SherwoodHook(c.hook).sellFeeBase()); // 5%

        // Leave the hook on its shipped defaults, not on whatever the last case needed.
        _setBand(9500, 10500);
        console2.log("-- restored 9500/10500 --");

        console2.log("");
        console2.log("PASS: all six band/direction fees exact.");
    }

    function _setBand(uint256 lo, uint256 hi) internal {
        vm.broadcast(pk);
        SherwoodHook(c.hook).setBand(lo, hi);
    }

    /// @dev Place the band at [loPct%, hiPct%] of where spot currently sits relative to backing.
    ///      Re-read every time: each measured swap moves spot, so a band computed once would drift
    ///      out from under the later cases.
    function _setBandRelativeToSpot(uint256 loPct, uint256 hiPct) internal {
        uint256 spot = SherwoodHook(c.hook).poolSpotWad(_key().toId());
        uint256 backing = SherwoodHook(c.hook).treasury().backingPerWood();
        uint256 ratioBps = spot * 10_000 / backing; // where spot is, in bps of backing
        uint256 lo = ratioBps * loPct / 100;
        uint256 hi = ratioBps * hiPct / 100;
        if (hi > 20_000) hi = 20_000; // setBand ceiling
        if (lo >= hi) lo = hi - 1;
        if (lo == 0) lo = 1;
        console2.log("  spot/backing bps, band lo/hi", ratioBps, lo, hi);
        _setBand(lo, hi);
    }

    function _key() internal view returns (PoolKey memory) {
        bool woodIsC0 = SherwoodHook(c.hook).woodIsCurrency0();
        Currency cW = Currency.wrap(c.wood);
        Currency cU = Currency.wrap(c.usdg);
        (Currency c0, Currency c1) = woodIsC0 ? (cW, cU) : (cU, cW);
        return PoolKey({currency0: c0, currency1: c1, fee: 0, tickSpacing: int24(60), hooks: IHooks(c.hook)});
    }

    function _swap(bool zeroForOne, uint256 amountIn) internal {
        vm.startBroadcast(pk);
        IERC20(c.usdg).approve(c.swapRouter, type(uint256).max);
        IERC20(c.wood).approve(c.swapRouter, type(uint256).max);
        PoolSwapTest(c.swapRouter).swap(
            _key(),
            IPoolManager.SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: -int256(amountIn),
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
        vm.stopBroadcast();
    }

    /// @dev Buy = USDG in. Fee is taken on the USDG INPUT, so expected = feeBps of BUY_IN.
    function _expectBuy(uint256 feeBps) internal {
        uint256 before = IERC20(c.usdg).balanceOf(c.treasury);
        _swap(!SherwoodHook(c.hook).woodIsCurrency0(), BUY_IN);
        uint256 gained = IERC20(c.usdg).balanceOf(c.treasury) - before;
        uint256 want = BUY_IN * feeBps / 10_000;
        console2.log("  buy  feeBps / gained / want", feeBps, gained, want);
        require(gained == want, "buy fee != expected");
    }

    /// @dev Sell = WOOD in, USDG out. Fee is taken on the USDG OUTPUT, whose size depends on the
    ///      swap, so assert the RATIO against the realised output rather than a precomputed amount:
    ///      gained * 10_000 / (gross out) == feeBps, where gross = net received + fee.
    function _expectSell(uint256 feeBps) internal {
        uint256 tBefore = IERC20(c.usdg).balanceOf(c.treasury);
        uint256 uBefore = IERC20(c.usdg).balanceOf(vm.addr(pk));
        _swap(SherwoodHook(c.hook).woodIsCurrency0(), SELL_IN);
        uint256 gained = IERC20(c.usdg).balanceOf(c.treasury) - tBefore;
        uint256 net = IERC20(c.usdg).balanceOf(vm.addr(pk)) - uBefore;
        uint256 gross = net + gained;
        uint256 impliedBps = gross == 0 ? 0 : gained * 10_000 / gross;
        console2.log("  sell feeBps / impliedBps / gained", feeBps, impliedBps, gained);
        // Integer division on the output can cost at most 1bp of precision.
        require(impliedBps + 1 >= feeBps && impliedBps <= feeBps + 1, "sell fee ratio != expected");
        require(IERC20(c.wood).balanceOf(c.hook) == 0, "hook accumulated WOOD");
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {PoolModifyLiquidityTest} from "v4-core/src/test/PoolModifyLiquidityTest.sol";
import {SherwoodHook} from "../src/SherwoodHook.sol";

/// @notice Add liquidity AROUND THE ACTUAL POOL TICK.
///
/// Fixes a real bug found by the first live run, not by any unit test: a WOOD(18dp)/USDG(6dp) pair
/// at economic parity sits at a RAW ratio of 1e12, which is tick ~276,324 — nowhere near tick 0.
/// Seeding a hand-picked [-6000, 6000] range therefore put the whole position out of range, so it
/// deposited as WOOD only and the PoolManager ended up holding ZERO USDG. The hook then did exactly
/// the right thing and reverted: `take(USDG, 50e6)` against a zero balance.
///
/// Lesson worth keeping: with mismatched decimals, NEVER hardcode a tick range around 0. Read the
/// pool's current tick and build the range from it.
///
///   PRIVATE_KEY=0x… POOL_MANAGER=0x… HOOK=0x… WOOD=0x… USDG=0x… LP_ROUTER=0x… \
///     forge script script/SeedLiquidity.s.sol --tc SeedLiquidity \
///       --rpc-url https://rpc.testnet.chain.robinhood.com [--broadcast]
contract SeedLiquidity is Script {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    int24 internal constant SPACING = 60;
    /// @dev Half-width of the seeded band, in ticks. ~±30% in price terms — wide enough that a
    ///      1,000 USDG test swap stays in range.
    int24 internal constant HALF_WIDTH = 6000;

    struct Cfg {
        address hook;
        address wood;
        address usdg;
        address lpRouter;
    }

    function run() external {
        IPoolManager pm = IPoolManager(vm.envAddress("POOL_MANAGER"));
        Cfg memory c = Cfg({
            hook: vm.envAddress("HOOK"),
            wood: vm.envAddress("WOOD"),
            usdg: vm.envAddress("USDG"),
            lpRouter: vm.envAddress("LP_ROUTER")
        });

        PoolKey memory key = _key(c);
        (, int24 tick,,) = pm.getSlot0(key.toId());

        // Align to spacing, then widen symmetrically. Alignment must round toward -inf for
        // negatives, which Solidity division does not do, hence the explicit adjustment.
        int24 centre = (tick / SPACING) * SPACING;
        if (tick < 0 && tick % SPACING != 0) centre -= SPACING;
        int24 lower = centre - HALF_WIDTH;
        int24 upper = centre + HALF_WIDTH;

        console2.log("current tick");
        console2.logInt(tick);
        console2.log("range lower / upper");
        console2.logInt(lower);
        console2.logInt(upper);

        vm.startBroadcast(vm.envUint("PRIVATE_KEY"));
        IERC20(c.wood).approve(c.lpRouter, type(uint256).max);
        IERC20(c.usdg).approve(c.lpRouter, type(uint256).max);
        PoolModifyLiquidityTest(c.lpRouter).modifyLiquidity(
            key,
            IPoolManager.ModifyLiquidityParams({
                tickLower: lower,
                tickUpper: upper,
                liquidityDelta: int256(5e15),
                salt: bytes32(0)
            }),
            ""
        );
        vm.stopBroadcast();

        // The whole point: the manager must now hold BOTH sides, or the hook cannot take its fee.
        console2.log("PoolManager USDG", IERC20(c.usdg).balanceOf(address(pm)));
        console2.log("PoolManager WOOD", IERC20(c.wood).balanceOf(address(pm)));
        require(IERC20(c.usdg).balanceOf(address(pm)) > 0, "manager still holds no USDG");
    }

    function _key(Cfg memory c) internal view returns (PoolKey memory) {
        bool woodIsC0 = SherwoodHook(c.hook).woodIsCurrency0();
        Currency cWood = Currency.wrap(c.wood);
        Currency cUsdg = Currency.wrap(c.usdg);
        (Currency c0, Currency c1) = woodIsC0 ? (cWood, cUsdg) : (cUsdg, cWood);
        return PoolKey({currency0: c0, currency1: c1, fee: 0, tickSpacing: SPACING, hooks: IHooks(c.hook)});
    }
}

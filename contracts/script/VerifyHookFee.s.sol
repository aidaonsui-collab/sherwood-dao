// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {SherwoodHook} from "../src/SherwoodHook.sol";

/// @notice Live proof that the hook charges the in-band rate, in USDG, straight to Treasury.
///
/// Asserts the EXACT expected delta, not "Treasury went up". A fee of the wrong size, in the wrong
/// currency, or landing on the hook instead of Treasury all pass a loose check and fail this one.
/// Also asserts the hook holds no WOOD afterwards — the invariant that lets TaxCollector die.
///
/// Read-only dry-run:
///   PRIVATE_KEY=0x… POOL_MANAGER=0x… HOOK=0x… WOOD=0x… USDG=0x… TREASURY=0x… SWAP_ROUTER=0x… \
///     forge script script/VerifyHookFee.s.sol --tc VerifyHookFee \
///       --rpc-url https://rpc.testnet.chain.robinhood.com
/// Submit: same, plus --broadcast
contract VerifyHookFee is Script {
    /// @dev Struct not locals — `run()` hit "Stack too deep", and enabling via_ir project-wide to
    ///      satisfy a script would change every deployed contract's bytecode.
    struct Cfg {
        address hook;
        address wood;
        address usdg;
        address treasury;
        address swapRouter;
    }

    uint256 internal constant AMOUNT_IN = 1_000 * 1e6; // 1,000 USDG (6dp)

    function run() external {
        Cfg memory c = Cfg({
            hook: vm.envAddress("HOOK"),
            wood: vm.envAddress("WOOD"),
            usdg: vm.envAddress("USDG"),
            treasury: vm.envAddress("TREASURY"),
            swapRouter: vm.envAddress("SWAP_ROUTER")
        });

        uint256 feeBps = SherwoodHook(c.hook).buyFeeBase();
        uint256 expectedFee = AMOUNT_IN * feeBps / 10_000;
        uint256 treBefore = IERC20(c.usdg).balanceOf(c.treasury);
        uint256 hookWoodBefore = IERC20(c.wood).balanceOf(c.hook);

        console2.log("in-band buy  ", AMOUNT_IN);
        console2.log("feeBps       ", feeBps);
        console2.log("expected fee ", expectedFee);
        console2.log("treasury pre ", treBefore);

        _swap(vm.envUint("PRIVATE_KEY"), c);

        uint256 gained = IERC20(c.usdg).balanceOf(c.treasury) - treBefore;
        console2.log("treasury post", IERC20(c.usdg).balanceOf(c.treasury));
        console2.log("gained       ", gained);
        console2.log("hook WOOD    ", IERC20(c.wood).balanceOf(c.hook));

        require(gained == expectedFee, "fee != expected in-band 5%");
        require(IERC20(c.wood).balanceOf(c.hook) == hookWoodBefore, "hook accumulated WOOD");
        console2.log("");
        console2.log("PASS: exact in-band fee, in USDG, to Treasury; hook holds no WOOD.");
    }

    function _key(Cfg memory c) internal view returns (PoolKey memory) {
        bool woodIsC0 = SherwoodHook(c.hook).woodIsCurrency0();
        Currency cWood = Currency.wrap(c.wood);
        Currency cUsdg = Currency.wrap(c.usdg);
        (Currency c0, Currency c1) = woodIsC0 ? (cWood, cUsdg) : (cUsdg, cWood);
        return PoolKey({currency0: c0, currency1: c1, fee: 0, tickSpacing: int24(60), hooks: IHooks(c.hook)});
    }

    function _swap(uint256 pk, Cfg memory c) internal {
        // Buy = USDG -> WOOD. zeroForOne is true when USDG is currency0.
        bool zeroForOne = !SherwoodHook(c.hook).woodIsCurrency0();
        vm.startBroadcast(pk);
        IERC20(c.usdg).approve(c.swapRouter, type(uint256).max);
        PoolSwapTest(c.swapRouter).swap(
            _key(c),
            IPoolManager.SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: -int256(AMOUNT_IN), // negative = exactIn
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
        vm.stopBroadcast();
    }
}

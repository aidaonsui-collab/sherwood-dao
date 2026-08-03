// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";

import {Authority} from "../src/Authority.sol";
import {WOOD} from "../src/WOOD.sol";
import {Treasury} from "../src/Treasury.sol";
import {MockOracle} from "../src/oracles/MockOracle.sol";
import {SherwoodHook} from "../src/SherwoodHook.sol";

contract MockUSD is ERC20 {
    uint8 private immutable _decimals;

    constructor(string memory n, string memory s, uint8 d) ERC20(n, s) {
        _decimals = d;
    }

    function decimals() public view override returns (uint8) {
        return _decimals;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

// RFV fail-safe is exercised via maxPriceAge + stale oracle (Treasury.backingPerWood is not virtual).

contract SherwoodHookTest is Test, Deployers {
    using StateLibrary for IPoolManager;
    using CurrencyLibrary for Currency;

    Authority internal auth;
    WOOD internal woodToken;
    Treasury internal treasury;
    MockUSD internal usdgToken;
    MockOracle internal usdgOracle;
    SherwoodHook internal hook;

    address internal owner = makeAddr("owner");
    address internal alice = makeAddr("alice");

    PoolKey internal poolKey;
    bool internal woodIsC0;

    uint256 internal constant WAD = 1e18;

    function setUp() public {
        // ── Sherwood stack ────────────────────────────────────────────────────
        vm.startPrank(owner);
        auth = new Authority(owner);
        woodToken = new WOOD(address(auth));
        treasury = new Treasury(address(auth), address(woodToken));
        usdgToken = new MockUSD("USDG", "USDG", 6);
        usdgOracle = new MockOracle(WAD); // $1

        auth.grantRole(auth.WOOD_MINTER(), address(treasury));
        auth.grantRole(auth.RESERVE_DEPOSITOR(), owner);

        // Seed RFV: mint WOOD via treasury excess path needs minter; simpler: mint WOOD to
        // supply and deposit USDG reserves so backing ≈ $1.
        // WOOD.mint only by WOOD_MINTER — grant owner temporarily.
        auth.grantRole(auth.WOOD_MINTER(), owner);
        woodToken.mint(owner, 1_000_000 ether);
        // Treasury registers USDG and deposits so totalReserves backs supply 1:1 at $1.
        treasury.registerAsset(address(usdgToken), address(usdgOracle), WAD, 6);
        // 1e6 USDG raw per WOOD at $1 → need 1_000_000 * 1e6 USDG for 1M WOOD
        usdgToken.mint(owner, 2_000_000 * 1e6);
        usdgToken.approve(address(treasury), type(uint256).max);
        treasury.deposit(address(usdgToken), 1_000_000 * 1e6);
        // backingPerWood ≈ 1e18
        vm.stopPrank();

        // ── v4 manager + routers ──────────────────────────────────────────────
        deployFreshManagerAndRouters();

        woodIsC0 = address(woodToken) < address(usdgToken);
        Currency cWood = Currency.wrap(address(woodToken));
        Currency cUsdg = Currency.wrap(address(usdgToken));
        (Currency c0, Currency c1) = woodIsC0 ? (cWood, cUsdg) : (cUsdg, cWood);

        // Economic 1:1 WOOD:USDG with 18/6 decimals → raw ratio depends on order.
        // If wood is c0: R = usdg/wood = 1e6/1e18 = 1e-12 → sqrtPrice = 2^96 / 1e6
        // If wood is c1: R = wood/usdg = 1e18/1e6 = 1e12 → sqrtPrice = 2^96 * 1e6
        uint160 sqrtPrice;
        if (woodIsC0) {
            sqrtPrice = uint160(FullMath.mulDiv(uint256(1) << 96, 1, 1e6));
        } else {
            sqrtPrice = uint160(FullMath.mulDiv(uint256(1) << 96, 1e6, 1));
        }

        // Mine hook address with required permission flags
        uint160 flags = uint160(
            Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
                | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
        );
        address hookAddr = address(flags | (uint160(0x80) << 144));

        bytes memory ctorArgs =
            abi.encode(manager, address(auth), address(treasury), address(woodToken), address(usdgToken));
        deployCodeTo("SherwoodHook.sol:SherwoodHook", ctorArgs, hookAddr);
        hook = SherwoodHook(hookAddr);

        vm.startPrank(owner);
        auth.grantRole(auth.RESERVE_DEPOSITOR(), address(hook));
        hook.ensureUsdgApproval();
        vm.stopPrank();

        // Init pool LP fee = 0 with explicit tickSpacing (fee=0 would yield spacing 0)
        (poolKey,) = initPool(c0, c1, IHooks(hookAddr), 0, int24(60), sqrtPrice);

        // Fund alice + this for liquidity and swaps (large balances for 18/6 decimal pool)
        vm.startPrank(owner);
        woodToken.mint(alice, 1_000_000 ether);
        woodToken.mint(address(this), type(uint128).max / 2);
        usdgToken.mint(alice, 5_000_000 * 1e6);
        usdgToken.mint(address(this), type(uint128).max / 2);
        // Restore ~$1 RFV after extra WOOD mint: usdgRaw ≈ supply / 1e12
        uint256 needUsdg = woodToken.totalSupply() / 1e12;
        uint256 haveUsdg = usdgToken.balanceOf(address(treasury));
        if (needUsdg > haveUsdg) {
            uint256 topUp = needUsdg - haveUsdg;
            usdgToken.mint(owner, topUp);
            treasury.deposit(address(usdgToken), topUp);
        }
        vm.stopPrank();

        // Approvals for routers
        woodToken.approve(address(modifyLiquidityRouter), type(uint256).max);
        usdgToken.approve(address(modifyLiquidityRouter), type(uint256).max);
        woodToken.approve(address(swapRouter), type(uint256).max);
        usdgToken.approve(address(swapRouter), type(uint256).max);

        vm.startPrank(alice);
        woodToken.approve(address(swapRouter), type(uint256).max);
        usdgToken.approve(address(swapRouter), type(uint256).max);
        vm.stopPrank();

        // Liquidity around the economic-1:1 tick (not full-range — that is token-starving at 18/6).
        (, int24 tick,,) = manager.getSlot0(poolKey.toId());
        int24 spacing = poolKey.tickSpacing;
        int24 tickLower = ((tick - int24(120_000)) / spacing) * spacing;
        int24 tickUpper = ((tick + int24(120_000)) / spacing) * spacing;
        if (tickLower < TickMath.MIN_TICK) tickLower = (TickMath.MIN_TICK / spacing + 1) * spacing;
        if (tickUpper > TickMath.MAX_TICK) tickUpper = (TickMath.MAX_TICK / spacing - 1) * spacing;

        modifyLiquidityRouter.modifyLiquidity(
            poolKey,
            IPoolManager.ModifyLiquidityParams({
                tickLower: tickLower,
                tickUpper: tickUpper,
                liquidityDelta: 1e18,
                salt: 0
            }),
            ZERO_BYTES
        );
    }

    // ── unit-style: fee config ────────────────────────────────────────────────

    function test_setBandFees_revertsAboveMax() public {
        vm.prank(owner);
        vm.expectRevert(SherwoodHook.FeeTooHigh.selector);
        hook.setBandFees(2_001, 0, 500, 500, 100, 1_500);
    }

    function test_setBand_bounds() public {
        vm.prank(owner);
        vm.expectRevert(SherwoodHook.BadBand.selector);
        hook.setBand(0, 10_500);

        vm.prank(owner);
        hook.setBand(9_000, 11_000);
        assertEq(hook.lowerBps(), 9_000);
        assertEq(hook.upperBps(), 11_000);
    }

    function test_spotWad_nearOneAtParity() public {
        uint256 spot = hook.poolSpotWad(poolKey.toId());
        // Allow 2% tolerance for tick spacing / init precision
        assertApproxEqRel(spot, WAD, 0.02e18, "spot ~ $1");
    }

    // ── swaps: fee currency + direction ───────────────────────────────────────

    function test_buy_exactIn_takesUsdgFee_notWood() public {
        uint256 treasuryUsdgBefore = usdgToken.balanceOf(address(treasury));
        uint256 hookWoodBefore = woodToken.balanceOf(address(hook));

        uint256 amountIn = 1_000 * 1e6; // 1000 USDG
        bool buyZeroForOne = woodIsC0 ? false : true; // USDG → WOOD

        vm.prank(alice);
        swapRouter.swap(
            poolKey,
            IPoolManager.SwapParams({
                zeroForOne: buyZeroForOne,
                amountSpecified: -int256(amountIn),
                sqrtPriceLimitX96: buyZeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );

        uint256 feeExpected = amountIn * 500 / 10_000; // in-band 5%
        uint256 treasuryGain = usdgToken.balanceOf(address(treasury)) - treasuryUsdgBefore;
        assertEq(treasuryGain, feeExpected, "treasury got buy fee");
        assertEq(woodToken.balanceOf(address(hook)), hookWoodBefore, "hook holds no WOOD");
    }

    function test_sell_exactIn_takesUsdgFee_notWood() public {
        uint256 treasuryUsdgBefore = usdgToken.balanceOf(address(treasury));
        uint256 hookWoodBefore = woodToken.balanceOf(address(hook));

        uint256 amountIn = 100 ether; // WOOD
        bool sellZeroForOne = woodIsC0 ? true : false; // WOOD → USDG

        vm.prank(alice);
        swapRouter.swap(
            poolKey,
            IPoolManager.SwapParams({
                zeroForOne: sellZeroForOne,
                amountSpecified: -int256(amountIn),
                sqrtPriceLimitX96: sellZeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );

        uint256 treasuryGain = usdgToken.balanceOf(address(treasury)) - treasuryUsdgBefore;
        assertGt(treasuryGain, 0, "treasury got sell fee in USDG");
        // ~5% of output; output roughly 100 * 1e6 USDG raw at parity
        assertApproxEqRel(treasuryGain, 5 * 1e6, 0.15e18, "sell fee ~5% of ~100 USDG");
        assertEq(woodToken.balanceOf(address(hook)), hookWoodBefore, "hook holds no WOOD");
    }

    function test_exactOut_reverts() public {
        bool buyZeroForOne = woodIsC0 ? false : true;
        vm.prank(alice);
        vm.expectRevert();
        swapRouter.swap(
            poolKey,
            IPoolManager.SwapParams({
                zeroForOne: buyZeroForOne,
                amountSpecified: int256(1 ether), // exactOut WOOD
                sqrtPriceLimitX96: buyZeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );
    }

    function test_doubleCharge_poolNotTaxedPair() public {
        assertFalse(woodToken.isTaxedPair(address(manager)));
        assertFalse(woodToken.isTaxedPair(address(hook)));
        // taxBps still 0 by default; even if set, pool must not be registered
        vm.prank(owner);
        woodToken.setTax(500, 0, address(0), address(treasury), false);
        assertFalse(woodToken.isTaxedPair(Currency.unwrap(poolKey.currency0)));
        assertFalse(woodToken.isTaxedPair(Currency.unwrap(poolKey.currency1)));
    }

    // ── fail-safe: RFV revert → base fee, swap succeeds ───────────────────────

    function test_treasuryRfvRevert_stillChargesBaseFee() public {
        // Force backingPerWood to revert via stale oracle + maxPriceAge
        vm.prank(owner);
        treasury.setMaxPriceAge(1);
        vm.warp(block.timestamp + 100);
        // MockOracle updatedAt is old → readPrice reverts → backingPerWood reverts

        // Seed cache first while RFV works? It's already stale. Cache may be empty → base fee.
        // Write a good cache by temporarily fixing oracle age.
        vm.prank(owner);
        treasury.setMaxPriceAge(0);
        // Touch cache via a tiny buy
        uint256 amountIn = 10 * 1e6;
        bool buyZfo = woodIsC0 ? false : true;
        vm.prank(alice);
        swapRouter.swap(
            poolKey,
            IPoolManager.SwapParams({
                zeroForOne: buyZfo,
                amountSpecified: -int256(amountIn),
                sqrtPriceLimitX96: buyZfo ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );
        assertGt(hook.cachedBacking(), 0);

        // Now break RFV and expire cache
        vm.prank(owner);
        treasury.setMaxPriceAge(1);
        vm.warp(block.timestamp + hook.maxBackingStaleness() + 10);

        uint256 treasuryBefore = usdgToken.balanceOf(address(treasury));
        amountIn = 1_000 * 1e6;
        vm.prank(alice);
        swapRouter.swap(
            poolKey,
            IPoolManager.SwapParams({
                zeroForOne: buyZfo,
                amountSpecified: -int256(amountIn),
                sqrtPriceLimitX96: buyZfo ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );
        // Base buy fee 5% — not zero
        uint256 gain = usdgToken.balanceOf(address(treasury)) - treasuryBefore;
        assertEq(gain, amountIn * 500 / 10_000, "base fee on RFV failure");
    }

    // ── deposit failure: swap still succeeds, fee stranded ────────────────────

    function test_depositFailure_strandsUsdg_swapOk() public {
        // Disable USDG asset → deposit reverts
        vm.prank(owner);
        treasury.setAsset(address(usdgToken), false, address(0), 0);

        uint256 amountIn = 1_000 * 1e6;
        bool buyZfo = woodIsC0 ? false : true;
        uint256 hookUsdgBefore = usdgToken.balanceOf(address(hook));

        vm.prank(alice);
        swapRouter.swap(
            poolKey,
            IPoolManager.SwapParams({
                zeroForOne: buyZfo,
                amountSpecified: -int256(amountIn),
                sqrtPriceLimitX96: buyZfo ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );

        uint256 stranded = usdgToken.balanceOf(address(hook)) - hookUsdgBefore;
        assertEq(stranded, amountIn * 500 / 10_000, "fee stranded on hook");

        // Re-enable and sweep
        vm.startPrank(owner);
        treasury.setAsset(address(usdgToken), true, address(0), 0);
        uint256 treasuryBefore = usdgToken.balanceOf(address(treasury));
        hook.sweepToTreasury();
        vm.stopPrank();
        assertEq(usdgToken.balanceOf(address(treasury)) - treasuryBefore, stranded);
        assertEq(usdgToken.balanceOf(address(hook)), 0);
    }

    // ── pause keeps base fee ──────────────────────────────────────────────────

    function test_pause_stillChargesBase() public {
        vm.prank(owner);
        hook.setPaused(true);

        uint256 amountIn = 1_000 * 1e6;
        bool buyZfo = woodIsC0 ? false : true;
        uint256 treasuryBefore = usdgToken.balanceOf(address(treasury));

        vm.prank(alice);
        swapRouter.swap(
            poolKey,
            IPoolManager.SwapParams({
                zeroForOne: buyZfo,
                amountSpecified: -int256(amountIn),
                sqrtPriceLimitX96: buyZfo ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );
        assertEq(usdgToken.balanceOf(address(treasury)) - treasuryBefore, amountIn * 500 / 10_000);
    }

    // ── band above: higher buy fee ────────────────────────────────────────────

    function test_aboveBand_buyFeeHigher() public {
        // Push spot well above band by large buy, then measure fee on next buy.
        // Simpler: set band so current spot is above upper (backing * upperBps).
        // spot ≈ 1e18, backing ≈ 1e18 → set upperBps = 5_000 (50% of RFV) so spot > upper.
        vm.prank(owner);
        hook.setBand(1_000, 5_000); // lower 10%, upper 50% of RFV — spot $1 is above

        uint256 amountIn = 1_000 * 1e6;
        bool buyZfo = woodIsC0 ? false : true;
        uint256 treasuryBefore = usdgToken.balanceOf(address(treasury));

        vm.prank(alice);
        swapRouter.swap(
            poolKey,
            IPoolManager.SwapParams({
                zeroForOne: buyZfo,
                amountSpecified: -int256(amountIn),
                sqrtPriceLimitX96: buyZfo ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );
        // buyFeeAbove = 15%
        assertEq(usdgToken.balanceOf(address(treasury)) - treasuryBefore, amountIn * 1_500 / 10_000);
    }

    // ── TWAP bootstrap stale ──────────────────────────────────────────────────

    function test_twap_bootstrap_staleUpdatedAt() public {
        // After one swap, window not filled
        bool buyZfo = woodIsC0 ? false : true;
        vm.prank(alice);
        swapRouter.swap(
            poolKey,
            IPoolManager.SwapParams({
                zeroForOne: buyZfo,
                amountSpecified: -int256(int256(10 * 1e6)),
                sqrtPriceLimitX96: buyZfo ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );

        (uint256 price, uint256 updatedAt) = hook.latestPrice();
        // Bootstrap / thin window → updatedAt intentionally stale (0)
        assertEq(updatedAt, 0, "stale until window filled");
        // price may be 0 or last spot depending on path
        price;
    }

    function test_twap_afterWindow_fresh() public {
        bool buyZfo = woodIsC0 ? false : true;
        // First observation
        vm.prank(alice);
        swapRouter.swap(
            poolKey,
            IPoolManager.SwapParams({
                zeroForOne: buyZfo,
                amountSpecified: -int256(int256(10 * 1e6)),
                sqrtPriceLimitX96: buyZfo ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );

        // Advance past minTwapWindow and write another observation
        vm.warp(block.timestamp + hook.minTwapWindow() + 60);
        vm.prank(alice);
        swapRouter.swap(
            poolKey,
            IPoolManager.SwapParams({
                zeroForOne: buyZfo,
                amountSpecified: -int256(int256(10 * 1e6)),
                sqrtPriceLimitX96: buyZfo ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );

        (uint256 price, uint256 updatedAt) = hook.latestPrice();
        assertGt(updatedAt, 0, "fresh after window");
        assertApproxEqRel(price, WAD, 0.05e18, "twap near $1");
    }

    function test_hook_cannotDrainReserves() public {
        // Compromised hook surface: no RESERVE_SPENDER, no mint
        assertFalse(auth.hasRole(auth.RESERVE_SPENDER(), address(hook)));
        assertFalse(auth.hasRole(auth.WOOD_MINTER(), address(hook)));
        assertTrue(auth.hasRole(auth.RESERVE_DEPOSITOR(), address(hook)));
    }
}

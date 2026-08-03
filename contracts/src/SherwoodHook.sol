// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SafeCast} from "@uniswap/v4-core/src/libraries/SafeCast.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, toBeforeSwapDelta} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

import {Authority} from "./Authority.sol";
import {Treasury} from "./Treasury.sol";
import {IPriceOracle} from "./interfaces/IPriceOracle.sol";

/// @title SherwoodHook
/// @notice Uniswap v4 hook for the WOOD/USDG pool: protocol fee always in USDG + directional
///         band pricing around `Treasury.backingPerWood()`, with a TWAP `IPriceOracle` surface.
/// @dev Fee path is hook return-deltas only (not dynamic LP fee). LP fee on the pool should be 0.
///      Launch: exactIn only; exactOut reverts. See UNIV4_HOOK_SPEC.md.
contract SherwoodHook is IHooks, IPriceOracle {
    using SafeERC20 for IERC20;
    using StateLibrary for IPoolManager;
    using SafeCast for uint256;

    // ── constants ─────────────────────────────────────────────────────────────

    uint256 public constant BPS = 10_000;
    uint256 public constant WAD = 1e18;
    uint256 public constant MAX_HOOK_FEE_BPS = 2_000;
    uint16 public constant OBSERVATION_CARDINALITY = 256;

    // ── immutables ────────────────────────────────────────────────────────────

    IPoolManager public immutable poolManager;
    Authority public immutable authority;
    Treasury public immutable treasury;
    IERC20 public immutable wood;
    IERC20 public immutable usdg;
    /// @notice Native decimals of USDG (e.g. 6 on mainnet). WOOD is 18.
    uint8 public immutable usdgDecimals;
    /// @notice True when address(wood) < address(usdg) so WOOD is currency0.
    bool public immutable woodIsCurrency0;
    Currency public immutable usdgCurrency;

    // ── band / fee config (governor) ──────────────────────────────────────────

    uint256 public lowerBps = 9_500;
    uint256 public upperBps = 10_500;

    uint256 public sellFeeBelow = 2_000;
    uint256 public buyFeeBelow = 0;
    uint256 public sellFeeBase = 500;
    uint256 public buyFeeBase = 500;
    uint256 public sellFeeAbove = 100;
    uint256 public buyFeeAbove = 1_500;

    uint256 public maxBackingStaleness = 8 hours;
    uint256 public minTwapWindow = 30 minutes;
    bool public paused;

    // ── RFV cache (fail-safe) ─────────────────────────────────────────────────

    uint256 public cachedBacking;
    uint256 public cachedBackingAt;

    // ── TWAP observations ─────────────────────────────────────────────────────

    struct Observation {
        uint32 blockTimestamp;
        int56 tickCumulative;
        bool initialized;
    }

    Observation[OBSERVATION_CARDINALITY] public observations;
    uint16 public observationIndex;
    uint16 public observationCount;
    int24 public lastTick;
    uint32 public lastObservationTimestamp;
    int56 public lastTickCumulative;
    bool public oracleBootstrapped;

    // ── events ────────────────────────────────────────────────────────────────

    event SwapFeeTaken(address indexed sender, bool isSell, uint256 feeBps, uint256 usdgAmount);
    event FeeDepositFailed(address indexed sender, bool isSell, uint256 feeBps, uint256 usdgAmount);
    event BandFeesSet(
        uint256 sellBelow,
        uint256 buyBelow,
        uint256 sellBase,
        uint256 buyBase,
        uint256 sellAbove,
        uint256 buyAbove
    );
    event BandSet(uint256 lowerBps, uint256 upperBps);
    event MaxBackingStalenessSet(uint256 seconds_);
    event MinTwapWindowSet(uint256 seconds_);
    event PausedSet(bool paused);
    event SweptToTreasury(uint256 usdgAmount);

    // ── errors ────────────────────────────────────────────────────────────────

    error ZeroAddress();
    error NotPoolManager();
    error Unauthorized();
    error ExactOutUnsupported();
    error FeeTooHigh();
    error BadBand();
    error BadConfig();
    error NothingToSweep();

    modifier onlyPoolManager() {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        _;
    }

    modifier onlyGovernor() {
        if (!authority.hasRole(authority.GOVERNOR(), msg.sender)) {
            revert Authority.NotAuthorized(authority.GOVERNOR(), msg.sender);
        }
        _;
    }

    constructor(
        IPoolManager poolManager_,
        address authority_,
        address treasury_,
        address wood_,
        address usdg_
    ) {
        if (
            address(poolManager_) == address(0) || authority_ == address(0) || treasury_ == address(0)
                || wood_ == address(0) || usdg_ == address(0)
        ) {
            revert ZeroAddress();
        }
        if (wood_ == usdg_) revert BadConfig();

        poolManager = poolManager_;
        authority = Authority(authority_);
        treasury = Treasury(treasury_);
        wood = IERC20(wood_);
        usdg = IERC20(usdg_);

        uint8 dec = IERC20Metadata(usdg_).decimals();
        if (dec > 18) revert BadConfig();
        usdgDecimals = dec;

        woodIsCurrency0 = wood_ < usdg_;
        usdgCurrency = Currency.wrap(usdg_);

        IERC20(usdg_).forceApprove(treasury_, type(uint256).max);

        Hooks.validateHookPermissions(
            IHooks(address(this)),
            Hooks.Permissions({
                beforeInitialize: false,
                afterInitialize: false,
                beforeAddLiquidity: false,
                afterAddLiquidity: false,
                beforeRemoveLiquidity: false,
                afterRemoveLiquidity: false,
                beforeSwap: true,
                afterSwap: true,
                beforeDonate: false,
                afterDonate: false,
                beforeSwapReturnDelta: true,
                afterSwapReturnDelta: true,
                afterAddLiquidityReturnDelta: false,
                afterRemoveLiquidityReturnDelta: false
            })
        );
    }

    // ── governance ────────────────────────────────────────────────────────────

    function setBandFees(
        uint256 sellBelow,
        uint256 buyBelow,
        uint256 sellBase,
        uint256 buyBase,
        uint256 sellAbove,
        uint256 buyAbove
    ) external onlyGovernor {
        if (
            sellBelow > MAX_HOOK_FEE_BPS || buyBelow > MAX_HOOK_FEE_BPS || sellBase > MAX_HOOK_FEE_BPS
                || buyBase > MAX_HOOK_FEE_BPS || sellAbove > MAX_HOOK_FEE_BPS || buyAbove > MAX_HOOK_FEE_BPS
        ) {
            revert FeeTooHigh();
        }
        sellFeeBelow = sellBelow;
        buyFeeBelow = buyBelow;
        sellFeeBase = sellBase;
        buyFeeBase = buyBase;
        sellFeeAbove = sellAbove;
        buyFeeAbove = buyAbove;
        emit BandFeesSet(sellBelow, buyBelow, sellBase, buyBase, sellAbove, buyAbove);
    }

    function setBand(uint256 lowerBps_, uint256 upperBps_) external onlyGovernor {
        if (lowerBps_ == 0 || upperBps_ <= lowerBps_ || upperBps_ > 20_000) revert BadBand();
        lowerBps = lowerBps_;
        upperBps = upperBps_;
        emit BandSet(lowerBps_, upperBps_);
    }

    function setMaxBackingStaleness(uint256 seconds_) external onlyGovernor {
        if (seconds_ > 24 hours) revert BadConfig();
        maxBackingStaleness = seconds_;
        emit MaxBackingStalenessSet(seconds_);
    }

    function setMinTwapWindow(uint256 seconds_) external onlyGovernor {
        if (seconds_ < 5 minutes) revert BadConfig();
        minTwapWindow = seconds_;
        emit MinTwapWindowSet(seconds_);
    }

    function setPaused(bool paused_) external onlyGovernor {
        paused = paused_;
        emit PausedSet(paused_);
    }

    /// @notice Recover USDG stranded after a failed `treasury.deposit` during a swap.
    function sweepToTreasury() external onlyGovernor {
        uint256 bal = usdg.balanceOf(address(this));
        if (bal == 0) revert NothingToSweep();
        _depositToTreasury(bal);
        emit SweptToTreasury(bal);
    }

    /// @notice Idempotent allowance refresh (needed after etch-based test deploys).
    function ensureUsdgApproval() external {
        usdg.forceApprove(address(treasury), type(uint256).max);
    }

    // ── IPriceOracle ──────────────────────────────────────────────────────────

    /// @inheritdoc IPriceOracle
    /// @dev TWAP over `minTwapWindow`. Until bootstrap fills the window, `updatedAt` is stale
    ///      on purpose so consumers with `maxPriceAge` reject rather than trust a thin sample.
    function latestPrice() external view returns (uint256 priceE18, uint256 updatedAt) {
        if (!oracleBootstrapped || observationCount < 2) {
            return (0, 0);
        }

        uint32 nowTs = uint32(block.timestamp);
        uint32 window = uint32(minTwapWindow);
        if (nowTs < lastObservationTimestamp) {
            return (0, 0);
        }

        // Current cumulative at last written tick
        int56 tickCumulNow = lastTickCumulative;
        if (nowTs > lastObservationTimestamp) {
            tickCumulNow =
                lastTickCumulative + int56(int256(lastTick)) * int56(uint56(nowTs - lastObservationTimestamp));
        }

        uint32 target = nowTs - window;
        (bool found, int56 tickCumulThen, uint32 tsThen) = _observeAt(target);
        if (!found || tsThen == 0 || nowTs <= tsThen) {
            // Not enough history spanning the window — report stale.
            uint256 spot = _spotWadFromTick(lastTick);
            return (spot, 0);
        }

        uint32 dt = nowTs - tsThen;
        if (dt < window) {
            uint256 spot = _spotWadFromTick(lastTick);
            return (spot, 0);
        }

        int56 tickDelta = tickCumulNow - tickCumulThen;
        int24 meanTick = int24(tickDelta / int56(uint56(dt)));
        // Round toward negative infinity for negative ticks (Solidity truncates toward zero)
        if (tickDelta < 0 && (tickDelta % int56(uint56(dt)) != 0)) {
            meanTick -= 1;
        }

        priceE18 = _spotWadFromTick(meanTick);
        updatedAt = nowTs;
    }

    // ── IHooks (unused callbacks) ─────────────────────────────────────────────

    function beforeInitialize(address, PoolKey calldata, uint160) external pure returns (bytes4) {
        revert Hooks.InvalidHookResponse();
    }

    function afterInitialize(address, PoolKey calldata, uint160, int24) external pure returns (bytes4) {
        revert Hooks.InvalidHookResponse();
    }

    function beforeAddLiquidity(address, PoolKey calldata, IPoolManager.ModifyLiquidityParams calldata, bytes calldata)
        external
        pure
        returns (bytes4)
    {
        revert Hooks.InvalidHookResponse();
    }

    function afterAddLiquidity(
        address,
        PoolKey calldata,
        IPoolManager.ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) external pure returns (bytes4, BalanceDelta) {
        revert Hooks.InvalidHookResponse();
    }

    function beforeRemoveLiquidity(
        address,
        PoolKey calldata,
        IPoolManager.ModifyLiquidityParams calldata,
        bytes calldata
    ) external pure returns (bytes4) {
        revert Hooks.InvalidHookResponse();
    }

    function afterRemoveLiquidity(
        address,
        PoolKey calldata,
        IPoolManager.ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) external pure returns (bytes4, BalanceDelta) {
        revert Hooks.InvalidHookResponse();
    }

    function beforeDonate(address, PoolKey calldata, uint256, uint256, bytes calldata)
        external
        pure
        returns (bytes4)
    {
        revert Hooks.InvalidHookResponse();
    }

    function afterDonate(address, PoolKey calldata, uint256, uint256, bytes calldata)
        external
        pure
        returns (bytes4)
    {
        revert Hooks.InvalidHookResponse();
    }

    // ── swap hooks ────────────────────────────────────────────────────────────

    /// @inheritdoc IHooks
    function beforeSwap(
        address sender,
        PoolKey calldata key,
        IPoolManager.SwapParams calldata params,
        bytes calldata
    ) external onlyPoolManager returns (bytes4, BeforeSwapDelta, uint24) {
        // Phase 2: exactIn only (amountSpecified < 0). ExactOut reverts.
        if (params.amountSpecified >= 0) revert ExactOutUnsupported();

        bool isSell = _isSell(params.zeroForOne);
        uint256 feeBps = _feeBps(key.toId(), isSell);

        if (!isSell && feeBps > 0) {
            // Buy exactIn: specified currency is USDG input — take fee from it.
            uint256 amountIn = uint256(-params.amountSpecified);
            uint256 fee = amountIn * feeBps / BPS;
            if (fee > 0) {
                // Cap fee so hook delta cannot consume the entire swap (leave ≥1 wei for pool).
                if (fee >= amountIn) fee = amountIn - 1;
                poolManager.take(usdgCurrency, address(this), fee);
                _forwardFee(sender, false, feeBps, fee);
                return (
                    IHooks.beforeSwap.selector,
                    toBeforeSwapDelta(fee.toInt128(), 0),
                    0
                );
            }
        }

        return (IHooks.beforeSwap.selector, toBeforeSwapDelta(0, 0), 0);
    }

    /// @inheritdoc IHooks
    function afterSwap(
        address sender,
        PoolKey calldata key,
        IPoolManager.SwapParams calldata params,
        BalanceDelta delta,
        bytes calldata
    ) external onlyPoolManager returns (bytes4, int128) {
        // TWAP: record post-swap tick
        (, int24 tick,,) = poolManager.getSlot0(key.toId());
        _writeObservation(tick);

        if (params.amountSpecified >= 0) {
            // exactOut already rejected in beforeSwap; belt-and-suspenders
            return (IHooks.afterSwap.selector, 0);
        }

        bool isSell = _isSell(params.zeroForOne);
        if (!isSell) {
            return (IHooks.afterSwap.selector, 0);
        }

        uint256 feeBps = _feeBps(key.toId(), true);
        if (feeBps == 0) {
            return (IHooks.afterSwap.selector, 0);
        }

        // USDG is the unspecified currency on a WOOD exactIn sell.
        bool specifiedTokenIs0 = (params.amountSpecified < 0 == params.zeroForOne);
        int128 usdgAmount = specifiedTokenIs0 ? delta.amount1() : delta.amount0();
        if (usdgAmount < 0) usdgAmount = -usdgAmount;

        uint256 fee = uint256(uint128(usdgAmount)) * feeBps / BPS;
        if (fee == 0) {
            return (IHooks.afterSwap.selector, 0);
        }
        // Do not take more than the output.
        if (fee >= uint256(uint128(usdgAmount))) {
            fee = uint256(uint128(usdgAmount)) > 0 ? uint256(uint128(usdgAmount)) - 1 : 0;
        }
        if (fee == 0) {
            return (IHooks.afterSwap.selector, 0);
        }

        poolManager.take(usdgCurrency, address(this), fee);
        _forwardFee(sender, true, feeBps, fee);
        return (IHooks.afterSwap.selector, fee.toInt128());
    }

    // ── views / pure helpers ──────────────────────────────────────────────────

    function _isSell(bool zeroForOne) internal view returns (bool) {
        // Sell = WOOD → USDG
        return woodIsCurrency0 ? zeroForOne : !zeroForOne;
    }

    /// @notice Spot WOOD/USD in WAD from current pool sqrt price (pre-swap when called in beforeSwap).
    function poolSpotWad(PoolId poolId) public view returns (uint256) {
        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(poolId);
        return _spotWadFromSqrtPrice(sqrtPriceX96);
    }

    function _feeBps(PoolId poolId, bool isSell) internal returns (uint256) {
        if (paused) {
            return isSell ? sellFeeBase : buyFeeBase;
        }

        uint256 spot = poolSpotWad(poolId);
        uint256 backing = _readBackingSafe();
        if (backing == 0) {
            return isSell ? sellFeeBase : buyFeeBase;
        }

        uint256 lower = backing * lowerBps / BPS;
        uint256 upper = backing * upperBps / BPS;

        if (spot < lower) {
            return isSell ? sellFeeBelow : buyFeeBelow;
        }
        if (spot > upper) {
            return isSell ? sellFeeAbove : buyFeeAbove;
        }
        return isSell ? sellFeeBase : buyFeeBase;
    }

    /// @dev Never reverts: try/catch RFV, cache, fall back to base fee path via backing=0 or cached.
    function _readBackingSafe() internal returns (uint256) {
        try treasury.backingPerWood() returns (uint256 b) {
            // Treasury returns WAD when supply==0; b==0 only if supply>0 and reserves==0.
            if (b == 0) return 0;
            cachedBacking = b;
            cachedBackingAt = block.timestamp;
            return b;
        } catch {
            if (cachedBackingAt != 0 && block.timestamp - cachedBackingAt <= maxBackingStaleness) {
                return cachedBacking;
            }
            return 0; // signal caller to use base fee
        }
    }

    function _forwardFee(address sender, bool isSell, uint256 feeBps, uint256 amount) internal {
        try this.depositToTreasury(amount) {
            emit SwapFeeTaken(sender, isSell, feeBps, amount);
        } catch {
            emit FeeDepositFailed(sender, isSell, feeBps, amount);
        }
    }

    /// @notice External so try/catch can catch deposit reverts. Only callable by this contract.
    function depositToTreasury(uint256 amount) external {
        if (msg.sender != address(this)) revert Unauthorized();
        _depositToTreasury(amount);
    }

    function _depositToTreasury(uint256 amount) internal {
        // ensure allowance (etch deploys / partial resets)
        if (usdg.allowance(address(this), address(treasury)) < amount) {
            usdg.forceApprove(address(treasury), type(uint256).max);
        }
        treasury.deposit(address(usdg), amount);
    }

    function _spotWadFromSqrtPrice(uint160 sqrtPriceX96) internal view returns (uint256) {
        if (sqrtPriceX96 == 0) return 0;
        // priceX96 = token1/token0 in Q96
        uint256 priceX96 = FullMath.mulDiv(uint256(sqrtPriceX96), uint256(sqrtPriceX96), uint256(1) << 96);
        uint256 scale = 10 ** (36 - uint256(usdgDecimals));
        if (woodIsCurrency0) {
            // R = usdg/wood raw; spotWad = R * 10^(36-d)
            return FullMath.mulDiv(priceX96, scale, uint256(1) << 96);
        } else {
            // invert: spotWad = 10^(36-d) / R
            if (priceX96 == 0) return 0;
            return FullMath.mulDiv(uint256(1) << 96, scale, priceX96);
        }
    }

    function _spotWadFromTick(int24 tick) internal view returns (uint256) {
        uint160 sqrtP = TickMath.getSqrtPriceAtTick(tick);
        return _spotWadFromSqrtPrice(sqrtP);
    }

    function _writeObservation(int24 tick) internal {
        uint32 nowTs = uint32(block.timestamp);

        if (!oracleBootstrapped) {
            lastTick = tick;
            lastObservationTimestamp = nowTs;
            lastTickCumulative = 0;
            observations[0] = Observation({blockTimestamp: nowTs, tickCumulative: 0, initialized: true});
            observationIndex = 0;
            observationCount = 1;
            oracleBootstrapped = true;
            return;
        }

        if (nowTs == lastObservationTimestamp) {
            lastTick = tick;
            return;
        }

        int56 newCumul =
            lastTickCumulative + int56(int256(lastTick)) * int56(uint56(nowTs - lastObservationTimestamp));
        uint16 next = uint16((uint256(observationIndex) + 1) % OBSERVATION_CARDINALITY);
        observations[next] =
            Observation({blockTimestamp: nowTs, tickCumulative: newCumul, initialized: true});
        observationIndex = next;
        if (observationCount < OBSERVATION_CARDINALITY) {
            observationCount += 1;
        }

        lastTickCumulative = newCumul;
        lastObservationTimestamp = nowTs;
        lastTick = tick;
    }

    /// @dev Binary-search style walk for the latest observation at or before `target`.
    function _observeAt(uint32 target)
        internal
        view
        returns (bool found, int56 tickCumulative, uint32 ts)
    {
        uint16 count = observationCount;
        if (count == 0) return (false, 0, 0);

        // Walk from newest to oldest (bounded by cardinality).
        for (uint16 i = 0; i < count; i++) {
            uint16 idx = uint16(
                (uint256(observationIndex) + OBSERVATION_CARDINALITY - i) % OBSERVATION_CARDINALITY
            );
            Observation memory o = observations[idx];
            if (!o.initialized) continue;
            if (o.blockTimestamp <= target) {
                return (true, o.tickCumulative, o.blockTimestamp);
            }
        }
        // Oldest observation is still after target — not enough history.
        return (false, 0, 0);
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {PoolModifyLiquidityTest} from "v4-core/src/test/PoolModifyLiquidityTest.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {HookMiner} from "v4-periphery/test/shared/HookMiner.sol";

import {Authority} from "../src/Authority.sol";
import {WOOD} from "../src/WOOD.sol";
import {Treasury} from "../src/Treasury.sol";
import {MockOracle} from "../src/oracles/MockOracle.sol";
import {SherwoodHook} from "../src/SherwoodHook.sol";

/// @dev USDG stand-in with PRODUCTION decimals. This is the entire point of this script: the
///      existing 46630 `tUSDG` is a plain 18-decimal mock, so a run against it exercises
///      `scale = 10**(36-18)` and never touches the 18/6 path the hook will actually see on
///      mainnet. Testing decimal-sensitive money code against the wrong decimals proves nothing.
contract MockUSD6 is ERC20 {
    constructor() ERC20("Sherwood Test USDG (6dp)", "tUSDG6") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @notice Self-contained SherwoodHook test deployment on Robinhood testnet 46630.
///
/// Deploys a FRESH, ISOLATED stack owned by the broadcasting key, so it needs nothing from the
/// existing 46630 deployment and cannot touch it. Deliberately minimal — the hook only reads
/// `Treasury.backingPerWood()` and calls `Treasury.deposit()`, so Camp/Heist/Vault/RangeBound/
/// Redeem are not deployed. Less gas, less surface, same coverage of the hook.
///
/// Uses the LIVE PoolManager at 0x8366a39CC670B4001A1121B8F6A443A643e40951 (verified on 46630,
/// same address as mainnet 4663). v4 PositionManager is NOT deployed on 46630, so liquidity and
/// swaps go through v4-core's own PoolModifyLiquidityTest / PoolSwapTest helpers — the same ones
/// the unit test drives.
///
/// Dry-run:
///   PRIVATE_KEY=0x… POOL_MANAGER=0x8366a39CC670B4001A1121B8F6A443A643e40951 \
///     forge script script/DeployHookTestnet.s.sol --tc DeployHookTestnet \
///       --rpc-url https://rpc.testnet.chain.robinhood.com
///
/// Submit: same, plus --broadcast
contract DeployHookTestnet is Script {
    uint256 internal constant WAD = 1e18;
    /// @dev Backing target $1.00/WOOD — puts spot at the centre of the band so the in-band branch
    ///      is what a first swap exercises. Below/above-band branches are driven by later swaps.
    uint256 internal constant WOOD_SUPPLY = 1_000_000 ether; // 1e18 dp
    uint256 internal constant USDG_RESERVES = 1_000_000 * 1e6; // 6dp -> backing = $1.00

    /// @dev Struct rather than locals: `run()` overflowed the stack otherwise, and enabling
    ///      via_ir project-wide to satisfy one script would change every deployed contract's
    ///      bytecode. Same pattern DeployTestnet.s.sol already uses.
    struct Deployed {
        address auth;
        address wood;
        address usdg;
        address treasury;
        address hook;
        address lpRouter;
        address swapRouter;
        bool woodIsC0;
    }

    function run() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        IPoolManager poolManager = IPoolManager(vm.envAddress("POOL_MANAGER"));

        vm.startBroadcast(pk);
        Deployed memory d = _deployStack(vm.addr(pk));
        d.hook = _deployHook(poolManager, d);
        _initPoolAndSeed(poolManager, d);
        vm.stopBroadcast();

        _report(d, poolManager);
    }

    function _deployStack(address deployer) internal returns (Deployed memory d) {
        Authority auth = new Authority(deployer);
        WOOD wood = new WOOD(address(auth));
        Treasury treasury = new Treasury(address(auth), address(wood));
        MockUSD6 usdg = new MockUSD6();

        auth.grantRole(auth.WOOD_MINTER(), address(treasury));
        auth.grantRole(auth.WOOD_MINTER(), deployer);
        auth.grantRole(auth.RESERVE_DEPOSITOR(), deployer);

        // Backing = reserves / supply = $1,000,000 / 1,000,000 WOOD = $1.00
        wood.mint(deployer, WOOD_SUPPLY);
        treasury.registerAsset(address(usdg), address(new MockOracle(WAD)), WAD, 6);
        usdg.mint(deployer, USDG_RESERVES * 3); // reserves + liquidity + swap headroom
        usdg.approve(address(treasury), type(uint256).max);
        treasury.deposit(address(usdg), USDG_RESERVES);

        d.auth = address(auth);
        d.wood = address(wood);
        d.usdg = address(usdg);
        d.treasury = address(treasury);
        d.woodIsC0 = address(wood) < address(usdg);
    }

    function _deployHook(IPoolManager poolManager, Deployed memory d) internal returns (address) {
        uint160 flags = uint160(
            Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
                | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
        );
        bytes memory ctorArgs = abi.encode(poolManager, d.auth, d.treasury, d.wood, d.usdg);
        (address predicted, bytes32 salt) = HookMiner.find(
            0x4e59b44847b379578588920cA78FbF26c0B4956C, flags, type(SherwoodHook).creationCode, ctorArgs
        );
        SherwoodHook hook =
            new SherwoodHook{salt: salt}(poolManager, d.auth, d.treasury, d.wood, d.usdg);
        require(address(hook) == predicted, "hook address != predicted");

        // Without this every skim silently lands in FeeDepositFailed and strands USDG on the hook.
        Authority(d.auth).grantRole(Authority(d.auth).RESERVE_DEPOSITOR(), address(hook));
        return address(hook);
    }

    function _poolKey(Deployed memory d) internal pure returns (PoolKey memory) {
        Currency cWood = Currency.wrap(d.wood);
        Currency cUsdg = Currency.wrap(d.usdg);
        (Currency c0, Currency c1) = d.woodIsC0 ? (cWood, cUsdg) : (cUsdg, cWood);
        // LP fee 0 on purpose: the band schedule is PROTOCOL revenue taken via hook deltas. A
        // non-zero LP fee here would pay LPs on top and double-charge the trader.
        return PoolKey({currency0: c0, currency1: c1, fee: 0, tickSpacing: int24(60), hooks: IHooks(d.hook)});
    }

    function _initPoolAndSeed(IPoolManager poolManager, Deployed memory d) internal {
        // Economic 1:1 at 18/6 decimals. wood c0 -> R = 1e6/1e18; wood c1 -> R = 1e18/1e6.
        uint160 sqrtPrice = d.woodIsC0
            ? uint160(FullMath.mulDiv(uint256(1) << 96, 1, 1e6))
            : uint160(FullMath.mulDiv(uint256(1) << 96, 1e6, 1));

        poolManager.initialize(_poolKey(d), sqrtPrice);

        d.lpRouter = address(new PoolModifyLiquidityTest(poolManager));
        d.swapRouter = address(new PoolSwapTest(poolManager));

        WOOD(d.wood).approve(d.lpRouter, type(uint256).max);
        MockUSD6(d.usdg).approve(d.lpRouter, type(uint256).max);
        WOOD(d.wood).approve(d.swapRouter, type(uint256).max);
        MockUSD6(d.usdg).approve(d.swapRouter, type(uint256).max);

        // RANGE MUST BE BUILT FROM THE ACTUAL TICK, NOT HARDCODED AROUND 0.
        //
        // With 18dp WOOD against 6dp USDG, economic parity is a RAW ratio of 1e12 — tick ~276,324,
        // not 0. The first live run seeded [-6000, 6000], put the whole position out of range,
        // deposited WOOD only, and left the PoolManager holding ZERO USDG; the hook then correctly
        // reverted trying to take its fee. Unit tests never caught it because the mock there is
        // decimal-matched. Derive the centre, always.
        int24 centre = TickMath.getTickAtSqrtPrice(sqrtPrice);
        centre = (centre / int24(60)) * int24(60);
        if (centre < 0 && centre % int24(60) != 0) centre -= int24(60);

        PoolModifyLiquidityTest(d.lpRouter).modifyLiquidity(
            _poolKey(d),
            IPoolManager.ModifyLiquidityParams({
                tickLower: centre - int24(6000),
                tickUpper: centre + int24(6000),
                liquidityDelta: int256(5e15),
                salt: bytes32(0)
            }),
            ""
        );
    }

    function _report(Deployed memory d, IPoolManager) internal view {
        console2.log("== isolated stack (46630) ==");
        console2.log("authority  ", d.auth);
        console2.log("wood       ", d.wood);
        console2.log("usdg(6dp)  ", d.usdg);
        console2.log("treasury   ", d.treasury);
        console2.log("hook       ", d.hook);
        console2.log("lpRouter   ", d.lpRouter);
        console2.log("swapRouter ", d.swapRouter);
        console2.log("");
        console2.log("usdgDecimals   ", SherwoodHook(d.hook).usdgDecimals());
        console2.log("woodIsCurrency0", SherwoodHook(d.hook).woodIsCurrency0());
        console2.log("backingPerWood ", Treasury(d.treasury).backingPerWood());
        console2.log("treasury USDG  ", MockUSD6(d.usdg).balanceOf(d.treasury));
        console2.log("");
        console2.log("VERIFY: swap through swapRouter, then re-read treasury USDG.");
        console2.log("  in-band buy should raise it by exactly 5% of USDG in.");
    }
}

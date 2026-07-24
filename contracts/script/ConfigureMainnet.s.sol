// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {WOOD} from "../src/WOOD.sol";
import {Treasury} from "../src/Treasury.sol";
import {Heist} from "../src/Heist.sol";
import {RangeBound} from "../src/RangeBound.sol";
import {TaxCollector} from "../src/TaxCollector.sol";
import {EthHeistRouter} from "../src/EthHeistRouter.sol";
import {ManualOracle} from "../src/oracles/ManualOracle.sol";

/**
 * @title ConfigureMainnet
 * @notice Post-deploy follow-ups for SherwoodDAO on Robinhood Chain mainnet (4663).
 *         Run after DeployMainnet with the printed addresses. Each step is opt-in via env —
 *         omit a var to skip that step. Idempotent where possible.
 *
 * Required env:
 *   PRIVATE_KEY          - governor EOA (Authority owner from DeployMainnet)
 *   WOOD / TREASURY / HEIST / RANGE_BOUND / TAX_COLLECTOR / USDG / USDG_ORACLE
 *
 * Optional follow-ups (set to enable):
 *   WOOD_PAIR            - Uni V2-style pair; enables WOOD.setTaxedPair(pair, true) so 5% tax fires
 *   V2_ROUTER            - TaxCollector router for convert()
 *   TAX_POOL             - optional pool address recorded on TaxCollector (info only)
 *   WOOD_SPOT_ORACLE     - existing WOOD/USD oracle for RangeBound + TaxCollector
 *   WOOD_SPOT_PRICE_WAD  - if set (and no WOOD_SPOT_ORACLE), deploys ManualOracle at this price
 *                          (18-dec WAD, e.g. 1e18 = $1). Used for RangeBound + TaxCollector.
 *   TAX_MAX_SLIPPAGE_BPS - TaxCollector maxSlippageBps (default 100 = 1%)
 *   HEIST_ENABLE=1       - open USDG bond market (uses USDG already registered on Treasury)
 *   HEIST_CAPACITY       - max WOOD capacity (18-dec). Default: 1000e18
 *   HEIST_VESTING_SEC    - vest window. Default: 5 days
 *   HEIST_CV_MULT_BPS    - controlVariable = rfvFloor * (1+protocolMint) * mult / 10000.
 *                          Default 20000 = 2x min price (same shape as testnet).
 *   SGOV_ADDRESS         - register SGOV as second reserve asset
 *   SGOV_ORACLE          - existing oracle for SGOV; or
 *   SGOV_PRICE_WAD       - deploy ManualOracle at this price if SGOV_ORACLE unset
 *   SGOV_UI_MULT_WAD     - haircut (default 1e18 = full RFV; e.g. 0.9e18 for equities-style)
 *   SGOV_DECIMALS        - if unset, read IERC20Metadata.decimals()
 *   ETH_HEIST_ROUTER     - EthHeistRouter from DeployMainnet (if WETH was set)
 *   V2_ROUTER            - also wires EthHeistRouter.setRouter for ETH → USDG → bond
 *                          (same V2 router as TaxCollector when path includes WETH/USDG)
 *
 * Usage:
 *   cd contracts && set -a && source .env && set +a
 *   # export addresses from DeployMainnet logs...
 *   forge script script/ConfigureMainnet.s.sol --tc ConfigureMainnet \
 *     --rpc-url https://rpc.mainnet.chain.robinhood.com --broadcast -vvvv
 */
contract ConfigureMainnet is Script {
    uint256 internal constant CHAIN_ID = 4663;
    uint256 internal constant WAD = 1e18;
    uint256 internal constant BPS = 10_000;
    uint256 internal constant DEFAULT_HEIST_CAPACITY = 1_000 ether;
    uint256 internal constant DEFAULT_HEIST_VESTING = 5 days;
    uint256 internal constant DEFAULT_HEIST_CV_MULT_BPS = 20_000; // 2x floor
    uint256 internal constant DEFAULT_TAX_SLIPPAGE_BPS = 100; // 1%

    function run() external {
        if (block.chainid != CHAIN_ID) {
            revert(string.concat("wrong chain: expected 4663, got ", vm.toString(block.chainid)));
        }

        uint256 pk = vm.envUint("PRIVATE_KEY");
        address wood = vm.envAddress("WOOD");
        address treasury = vm.envAddress("TREASURY");
        address heist = vm.envAddress("HEIST");
        address rangeBound = vm.envAddress("RANGE_BOUND");
        address taxCollector = vm.envAddress("TAX_COLLECTOR");
        address usdg = vm.envAddress("USDG");
        address usdgOracle = vm.envAddress("USDG_ORACLE");

        console2.log("=== ConfigureMainnet (4663) ===");
        console2.log("WOOD          ", wood);
        console2.log("TREASURY      ", treasury);
        console2.log("HEIST         ", heist);
        console2.log("RANGE_BOUND   ", rangeBound);
        console2.log("TAX_COLLECTOR ", taxCollector);
        console2.log("USDG          ", usdg);
        console2.log("USDG_ORACLE   ", usdgOracle);

        vm.startBroadcast(pk);

        // 1) Spot oracle (shared by RangeBound + TaxCollector convert floor)
        address woodSpot = _resolveWoodSpotOracle(WOOD(wood));

        // 2) Activate transfer tax on the live pair
        _maybeSetTaxedPair(wood);

        // 3) TaxCollector convert path (router + oracle + slippage)
        _maybeConfigureTaxCollector(taxCollector, woodSpot);

        // 4) EthHeistRouter: same V2_ROUTER for ETH → USDG → Heist.depositFor
        _maybeConfigureEthHeistRouter();

        // 5) RangeBound spot feed
        if (woodSpot != address(0)) {
            RangeBound(rangeBound).setSpotOracle(woodSpot);
            console2.log("RangeBound.spotOracle", woodSpot);
        } else {
            console2.log("RangeBound spot: SKIP (set WOOD_SPOT_ORACLE or WOOD_SPOT_PRICE_WAD)");
        }

        // 6) Heist USDG bond market
        _maybeSetHeistMarket(heist, treasury, usdg, usdgOracle);

        // 7) Optional second reserve (SGOV / equities-style)
        _maybeRegisterSgov(treasury);

        vm.stopBroadcast();
        console2.log("=== ConfigureMainnet done ===");
    }

    // ── helpers ───────────────────────────────────────────────────────────────

    function _envAddrOptional(string memory key) internal view returns (address) {
        try vm.envAddress(key) returns (address a) {
            return a;
        } catch {
            return address(0);
        }
    }

    function _envUintOptional(string memory key, uint256 fallback_) internal view returns (uint256) {
        try vm.envUint(key) returns (uint256 v) {
            return v;
        } catch {
            return fallback_;
        }
    }

    function _envBool(string memory key) internal view returns (bool) {
        try vm.envString(key) returns (string memory v) {
            bytes32 h = keccak256(bytes(v));
            return h == keccak256("1") || h == keccak256("true") || h == keccak256("TRUE") || h == keccak256("yes");
        } catch {
            return false;
        }
    }

    function _resolveWoodSpotOracle(WOOD woodToken) internal returns (address spot) {
        spot = _envAddrOptional("WOOD_SPOT_ORACLE");
        if (spot != address(0)) {
            console2.log("WOOD spot oracle (existing)", spot);
            return spot;
        }
        try vm.envUint("WOOD_SPOT_PRICE_WAD") returns (uint256 priceWad) {
            if (priceWad == 0) return address(0);
            address auth = address(woodToken.authority());
            spot = address(new ManualOracle(auth, priceWad));
            console2.log("WOOD spot ManualOracle deployed", spot);
            console2.log("WOOD_SPOT_PRICE_WAD", priceWad);
            return spot;
        } catch {
            return address(0);
        }
    }

    function _maybeSetTaxedPair(address wood) internal {
        address pair = _envAddrOptional("WOOD_PAIR");
        if (pair == address(0)) {
            console2.log("setTaxedPair: SKIP (set WOOD_PAIR)");
            return;
        }
        WOOD(wood).setTaxedPair(pair, true);
        require(WOOD(wood).isTaxedPair(pair), "pair not taxed");
        console2.log("setTaxedPair", pair, true);
    }

    function _maybeConfigureEthHeistRouter() internal {
        address ethRouter = _envAddrOptional("ETH_HEIST_ROUTER");
        address v2 = _envAddrOptional("V2_ROUTER");
        if (ethRouter == address(0)) {
            console2.log("EthHeistRouter: SKIP (set ETH_HEIST_ROUTER from DeployMainnet)");
            return;
        }
        if (v2 == address(0)) {
            console2.log("EthHeistRouter.router: SKIP (set V2_ROUTER for WETH/USDG path)");
            return;
        }
        EthHeistRouter(payable(ethRouter)).setRouter(v2);
        console2.log("EthHeistRouter.router", v2);
        console2.log("Buyers: ethRouter.bondWithEth{value: eth}(minUsdgOut, deadline)");
    }

    function _maybeConfigureTaxCollector(address taxCollector, address woodSpot) internal {
        address router = _envAddrOptional("V2_ROUTER");
        if (router == address(0) && woodSpot == address(0)) {
            console2.log("TaxCollector convert: SKIP (need V2_ROUTER and WOOD spot oracle)");
            return;
        }
        TaxCollector c = TaxCollector(taxCollector);
        if (router != address(0)) {
            address pool = _envAddrOptional("TAX_POOL");
            c.setRouter(router, pool);
            console2.log("TaxCollector.router", router);
            if (pool != address(0)) console2.log("TaxCollector.pool  ", pool);
        } else {
            console2.log("TaxCollector.router: SKIP (set V2_ROUTER)");
        }
        if (woodSpot != address(0)) {
            c.setWoodOracle(woodSpot);
            console2.log("TaxCollector.woodOracle", woodSpot);
        } else {
            console2.log("TaxCollector.woodOracle: SKIP (set WOOD_SPOT_*)");
        }
        uint256 slip = _envUintOptional("TAX_MAX_SLIPPAGE_BPS", DEFAULT_TAX_SLIPPAGE_BPS);
        c.setMaxSlippageBps(slip);
        console2.log("TaxCollector.maxSlippageBps", slip);
    }

    function _maybeSetHeistMarket(address heist, address treasury, address usdg, address usdgOracle) internal {
        if (!_envBool("HEIST_ENABLE")) {
            console2.log("Heist market: SKIP (set HEIST_ENABLE=1)");
            return;
        }
        // USDG must already be a full-RFV reserve with matching oracle+decimals (DeployMainnet did this).
        (bool enabled, address tOracle, uint256 tMult, uint8 tDecimals) = Treasury(treasury).assets(usdg);
        require(enabled, "USDG not enabled on Treasury");
        require(tOracle == usdgOracle, "USDG oracle mismatch");
        require(tMult == WAD, "USDG not full RFV (uiMult != 1e18)");
        require(tDecimals == 6, "USDG decimals != 6");

        uint256 floor = Heist(heist).rfvFloor();
        uint256 protocolMintBps = Heist(heist).protocolMintBps();
        uint256 minPrice = floor * (BPS + protocolMintBps) / BPS;
        uint256 multBps = _envUintOptional("HEIST_CV_MULT_BPS", DEFAULT_HEIST_CV_MULT_BPS);
        uint256 controlVariable = minPrice * multBps / BPS;
        if (controlVariable < minPrice) controlVariable = minPrice;

        uint256 capacity = _envUintOptional("HEIST_CAPACITY", DEFAULT_HEIST_CAPACITY);
        uint256 vesting = _envUintOptional("HEIST_VESTING_SEC", DEFAULT_HEIST_VESTING);

        Heist(heist).setMarket(usdg, usdgOracle, 6, capacity, controlVariable, vesting);
        console2.log("Heist market USDG enabled");
        console2.log("  capacity        ", capacity);
        console2.log("  controlVariable ", controlVariable);
        console2.log("  vestingSec      ", vesting);
        console2.log("  rfvFloor        ", floor);
        console2.log("  minBondPrice    ", minPrice);
    }

    function _maybeRegisterSgov(address treasury) internal {
        address sgov = _envAddrOptional("SGOV_ADDRESS");
        if (sgov == address(0)) {
            console2.log("SGOV register: SKIP (set SGOV_ADDRESS)");
            return;
        }
        address oracle = _envAddrOptional("SGOV_ORACLE");
        if (oracle == address(0)) {
            uint256 priceWad = _envUintOptional("SGOV_PRICE_WAD", 0);
            if (priceWad == 0) {
                console2.log("SGOV register: SKIP (need SGOV_ORACLE or SGOV_PRICE_WAD)");
                return;
            }
            address auth = address(WOOD(vm.envAddress("WOOD")).authority());
            oracle = address(new ManualOracle(auth, priceWad));
            console2.log("SGOV ManualOracle deployed", oracle);
        }
        uint256 uiMult = _envUintOptional("SGOV_UI_MULT_WAD", WAD);
        uint8 dec;
        try vm.envUint("SGOV_DECIMALS") returns (uint256 d) {
            dec = uint8(d);
        } catch {
            dec = IERC20Metadata(sgov).decimals();
        }
        Treasury(treasury).registerAsset(sgov, oracle, uiMult, dec);
        console2.log("SGOV registered", sgov);
        console2.log("  oracle ", oracle);
        console2.log("  uiMult ", uiMult);
        console2.log("  dec    ", dec);
    }
}

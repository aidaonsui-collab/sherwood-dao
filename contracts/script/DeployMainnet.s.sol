// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Authority} from "../src/Authority.sol";
import {WOOD} from "../src/WOOD.sol";
import {Treasury} from "../src/Treasury.sol";
import {Camp} from "../src/Camp.sol";
import {Heist} from "../src/Heist.sol";
import {Vault} from "../src/Vault.sol";
import {RangeBound} from "../src/RangeBound.sol";
import {Redeem} from "../src/Redeem.sol";
import {TaxCollector} from "../src/TaxCollector.sol";
import {EthHeistRouter} from "../src/EthHeistRouter.sol";
import {ManualOracle} from "../src/oracles/ManualOracle.sol";

/**
 * @title DeployMainnet
 * @notice Small-scale mainnet deploy of SherwoodDAO on Robinhood Chain (chain ID 4663).
 *
 * Required env:
 *   PRIVATE_KEY      - deployer EOA (becomes Authority owner / governor). Never commit.
 *   USDG_ADDRESS     - real USDG on 4663 (sanity-checked: decimals==6, symbol=="USDG").
 *   SEED_USDG_RAW    - raw 6-decimal USDG amount to deposit as the sole initial reserve
 *                      (small disposable seed, e.g. 1000000 = 1.000000 USDG).
 *
 * Optional env:
 *   PLATFORM_WALLET  - team/platform recipient for TaxCollector USDG split + WOOD.setTax
 *                      snapshot. Defaults to deployer.
 *   WETH_ADDRESS     - WETH on 4663. If set, deploys EthHeistRouter (ETH → USDG → Heist bond).
 *                      Router swap path still needs ConfigureMainnet V2_ROUTER once a WETH/USDG
 *                      market exists.
 *
 * Tax is permanently locked at deploy (taxLocked=true) — same as testnet live proof.
 * setTaxedPair remains open so the real WOOD market can still be listed after deploy.
 *
 * Dry-run (simulate only, no txs sent):
 *   cd contracts && set -a && source .env && set +a
 *   export USDG_ADDRESS=0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168
 *   export SEED_USDG_RAW=1000000
 *   forge script script/DeployMainnet.s.sol --tc DeployMainnet \
 *     --rpc-url https://rpc.mainnet.chain.robinhood.com -vvvv
 *
 * Broadcast (you run this yourself with real funds):
 *   forge script script/DeployMainnet.s.sol --tc DeployMainnet \
 *     --rpc-url https://rpc.mainnet.chain.robinhood.com --broadcast -vvvv
 *
 * Transfer tax (adopted from testnet redeploy 3 live config):
 *   - taxBps = 500 (5%) on registered isTaxedPair transfers only
 *   - platformFeeBps = 6660 / treasury share 3340 (NET-style 66.6% / 33.4% snapshot)
 *   - Full WOOD skim → TaxCollector; convert() splits USDG same ratio to
 *     Treasury (reserves) vs platform wallet
 *
 * Explicitly NOT done here — run ConfigureMainnet.s.sol after pool/router exist:
 *   - WOOD.setTaxedPair(pool)
 *   - TaxCollector.setRouter / setWoodOracle
 *   - Heist.setMarket, RangeBound.setSpotOracle, optional SGOV register
 *
 * Post-deploy: script/ConfigureMainnet.s.sol + script/MAINNET_POST_DEPLOY.md
 */
contract DeployMainnet is Script {
    uint256 internal constant CHAIN_ID = 4663;
    uint256 internal constant WAD = 1e18;
    uint256 internal constant BPS = 10_000;
    /// @dev Testnet live tax: 5% of buy/sell against a registered pair.
    uint256 internal constant TAX_BPS = 500;
    /// @dev Of the tax, config snapshot + TaxCollector USDG split: 66.6% platform / 33.4% treasury.
    uint256 internal constant PLATFORM_FEE_BPS = 6_660;
    uint256 internal constant TREASURY_TAX_BPS = BPS - PLATFORM_FEE_BPS; // 3_340

    struct Deployed {
        address auth;
        address wood;
        address sWood;
        address treasury;
        address camp;
        address heist;
        address vault;
        address rangeBound;
        address redeem;
        address taxCollector;
        address ethHeistRouter;
        address usdg;
        address usdgOracle;
        address platform;
        address weth;
        uint256 seedRaw;
        uint256 reserves;
        uint256 excess;
        uint256 backing;
        bool taxLocked;
    }

    function run() external {
        if (block.chainid != CHAIN_ID) {
            revert(string.concat("wrong chain: expected 4663, got ", vm.toString(block.chainid)));
        }

        address usdg = vm.envAddress("USDG_ADDRESS");
        uint256 seedRaw = vm.envUint("SEED_USDG_RAW");
        if (seedRaw == 0) revert("SEED_USDG_RAW must be > 0");

        // Sanity checks against the real USDG token (not hardcoded beyond this verify).
        if (IERC20Metadata(usdg).decimals() != 6) revert("USDG_ADDRESS decimals != 6");
        {
            string memory sym = IERC20Metadata(usdg).symbol();
            if (keccak256(bytes(sym)) != keccak256(bytes("USDG"))) revert("USDG_ADDRESS symbol != USDG");
        }

        uint256 pk = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(pk);
        address platform = vm.envOr("PLATFORM_WALLET", deployer);
        address weth = address(0);
        try vm.envAddress("WETH_ADDRESS") returns (address w) {
            weth = w;
        } catch {}

        console2.log("Deployer       ", deployer);
        console2.log("Chain ID       ", block.chainid);
        console2.log("USDG           ", usdg);
        console2.log("WETH           ", weth);
        console2.log("SEED_USDG_RAW  ", seedRaw);
        console2.log("PLATFORM_WALLET", platform);
        console2.log("TAX_LOCK       ", true);
        console2.log("Deployer ETH   ", deployer.balance);
        console2.log("Deployer USDG  ", IERC20(usdg).balanceOf(deployer));

        if (IERC20(usdg).balanceOf(deployer) < seedRaw) {
            revert("deployer USDG balance < SEED_USDG_RAW");
        }

        vm.startBroadcast(pk);
        Deployed memory d = _deployAll(deployer, platform, usdg, weth, seedRaw);
        vm.stopBroadcast();

        console2.log("");
        console2.log("=== SherwoodDAO :: Robinhood Chain mainnet (4663) ===");
        console2.log("Authority      ", d.auth);
        console2.log("WOOD           ", d.wood);
        console2.log("sWOOD          ", d.sWood);
        console2.log("Treasury       ", d.treasury);
        console2.log("Camp           ", d.camp);
        console2.log("Heist          ", d.heist);
        console2.log("Vault          ", d.vault);
        console2.log("RangeBound     ", d.rangeBound);
        console2.log("Redeem         ", d.redeem);
        console2.log("TaxCollector   ", d.taxCollector);
        console2.log("EthHeistRouter ", d.ethHeistRouter);
        console2.log("USDG           ", d.usdg);
        console2.log("WETH           ", d.weth);
        console2.log("USDG oracle    ", d.usdgOracle);
        console2.log("Platform       ", d.platform);
        console2.log("seed raw       ", d.seedRaw);
        console2.log("reserves (WAD) ", d.reserves);
        console2.log("excess  (WAD)  ", d.excess);
        console2.log("backing/WOOD   ", d.backing);
        console2.log("");
        console2.log("Transfer tax: 5% (500 bps) on registered pairs (testnet parity).");
        console2.log("TaxCollector USDG split: 33.4% Treasury / 66.6% platform.");
        console2.log("taxLocked      ", d.taxLocked, "(permanent - setTax disabled)");
        console2.log("Follow-ups (pair, convert, Heist, spot, SGOV): ConfigureMainnet.s.sol");
        console2.log("Docs: script/MAINNET_POST_DEPLOY.md");
    }

    function _deployAll(
        address deployer,
        address platform,
        address usdg,
        address weth,
        uint256 seedRaw
    ) internal returns (Deployed memory d) {
        d.usdg = usdg;
        d.weth = weth;
        d.seedRaw = seedRaw;
        d.platform = platform;

        d.auth = address(new Authority(deployer));
        d.wood = address(new WOOD(d.auth));
        d.treasury = address(new Treasury(d.auth, d.wood));
        d.camp = address(new Camp(d.auth, d.wood, d.treasury));
        d.heist = address(new Heist(d.auth, d.wood, d.treasury));
        d.sWood = address(Camp(d.camp).sWood());

        // ManualOracle at $1 - deployer is Authority owner/governor and can update later.
        // Oracle-manipulation risk is explicit until a real RH feed exists.
        d.usdgOracle = address(new ManualOracle(d.auth, WAD));

        d.vault = address(new Vault(d.auth, d.camp, d.treasury, d.usdg));
        d.rangeBound = address(new RangeBound(d.auth, d.wood, d.treasury, d.usdg));
        d.redeem = address(new Redeem(d.auth, d.wood, d.treasury, d.usdg));
        d.taxCollector = address(new TaxCollector(d.auth, d.wood, d.usdg));
        if (weth != address(0)) {
            d.ethHeistRouter = address(new EthHeistRouter(d.auth, d.heist, weth, usdg));
        }

        _grantRoles(d, deployer);
        _wireTax(d);
        _seedUsdg(d, deployer, seedRaw);
        _bootstrapWood(d, deployer);

        d.reserves = Treasury(d.treasury).totalReserves();
        d.excess = Treasury(d.treasury).excessReserves();
        d.backing = Treasury(d.treasury).backingPerWood();
        d.taxLocked = WOOD(d.wood).taxLocked();
        require(d.taxLocked, "wiring: tax not locked");
    }

    function _grantRoles(Deployed memory d, address deployer) internal {
        Authority auth = Authority(d.auth);
        auth.grantRole(auth.WOOD_MINTER(), d.treasury);
        auth.grantRole(auth.REWARD_MANAGER(), d.camp);
        auth.grantRole(auth.BOND_MANAGER(), d.heist);
        auth.grantRole(auth.RESERVE_DEPOSITOR(), deployer);
        auth.grantRole(auth.RESERVE_SPENDER(), d.vault);
        auth.grantRole(auth.RESERVE_SPENDER(), d.rangeBound);
        auth.grantRole(auth.RESERVE_SPENDER(), d.redeem);
        auth.grantRole(auth.WOOD_MINTER(), d.redeem);
        auth.grantRole(auth.GUARDIAN(), deployer);
        auth.grantRole(auth.REWARD_MANAGER(), deployer);

        require(auth.hasRole(auth.WOOD_MINTER(), d.treasury), "wiring: treasury !WOOD_MINTER");
        require(!auth.hasRole(auth.WOOD_MINTER(), d.camp), "wiring: camp has WOOD_MINTER");
        require(!auth.hasRole(auth.WOOD_MINTER(), d.heist), "wiring: heist has WOOD_MINTER");
        require(auth.hasRole(auth.WOOD_MINTER(), d.redeem), "wiring: redeem !WOOD_MINTER");
        require(auth.hasRole(auth.RESERVE_SPENDER(), d.redeem), "wiring: redeem !RESERVE_SPENDER");
        require(auth.hasRole(auth.REWARD_MANAGER(), d.camp), "wiring: camp !REWARD_MANAGER");
        require(auth.hasRole(auth.BOND_MANAGER(), d.heist), "wiring: heist !BOND_MANAGER");
    }

    /// @dev Enable the testnet-proven 5% pair tax, permanently lock it, and wire TaxCollector.
    ///      Tax is inert until governor calls WOOD.setTaxedPair(pool, true).
    ///      setTaxedPair is intentionally NOT covered by the lock.
    function _wireTax(Deployed memory d) internal {
        WOOD wood = WOOD(d.wood);
        TaxCollector collector = TaxCollector(d.taxCollector);

        // Collector must be exempt so convert() sells into a taxed pair don't re-skim.
        wood.setTaxExempt(d.taxCollector, true);

        // Full WOOD tax → TaxCollector. platformFeeBps/wallet are the locked config snapshot
        // (same 66.6% platform surface as testnet); raw WOOD does not split here.
        // lock=true freezes rate/split/wallets forever (TaxLocked on any later setTax).
        wood.setTax(TAX_BPS, PLATFORM_FEE_BPS, d.platform, d.taxCollector, true);

        // After convert(WOOD→USDG): 33.4% to Treasury reserves path, 66.6% to platform.
        // Treasury receives USDG as an EOA-style transfer — governor may later deposit into RFV.
        collector.setRecipients(d.treasury, d.platform);
        collector.setSplit(TREASURY_TAX_BPS, PLATFORM_FEE_BPS);

        require(wood.taxBps() == TAX_BPS, "wiring: taxBps != 500");
        require(wood.treasuryWallet() == d.taxCollector, "wiring: tax !TaxCollector");
        require(wood.isTaxExempt(d.taxCollector), "wiring: collector !exempt");
        require(wood.taxLocked(), "wiring: tax not locked");
        require(collector.treasuryBps() == TREASURY_TAX_BPS, "wiring: collector treasuryBps");
        require(collector.teamBps() == PLATFORM_FEE_BPS, "wiring: collector teamBps");
    }

    function _seedUsdg(Deployed memory d, address /* deployer */, uint256 seedRaw) internal {
        // ManualOracle already constructed at $1. Register real USDG as the only reserve asset.
        Treasury(d.treasury).registerAsset(d.usdg, d.usdgOracle, 1e18, 6);
        IERC20(d.usdg).approve(d.treasury, seedRaw);
        Treasury(d.treasury).deposit(d.usdg, seedRaw);
    }

    /// @dev Mint a tiny amount of WOOD from excess so post-deploy stake/unstake can run.
    function _bootstrapWood(Deployed memory d, address deployer) internal {
        uint256 excess = Treasury(d.treasury).excessReserves();
        if (excess == 0) return;
        uint256 mintAmt = excess >= 1 ether ? 1 ether : excess;
        Treasury(d.treasury).mintWoodFromExcess(deployer, mintAmt);
    }
}

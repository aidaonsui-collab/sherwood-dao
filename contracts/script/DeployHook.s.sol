// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {HookMiner} from "v4-periphery/test/shared/HookMiner.sol";
import {SherwoodHook} from "../src/SherwoodHook.sol";

/// @notice Mine a CREATE2 salt and deploy `SherwoodHook` at an address whose low bits carry the
///         four permissions the hook actually implements.
///
/// WHY MINING IS MANDATORY. v4 reads a hook's permissions from its ADDRESS, not from the contract.
/// Deploy to an unmined address and one of two things happens: the pool refuses to initialize, or —
/// worse — a hook you implemented is simply never called. Missing AFTER_SWAP_RETURNS_DELTA, for
/// instance, silently stops charging the fee on sells while buys keep working. The constructor's
/// `Hooks.validateHookPermissions` turns that into a deploy-time revert instead of a live revenue
/// leak, and this script exists so the address is right in the first place.
///
/// The address is the identity: a re-mined hook is a NEW address, which is a new PoolKey, which is
/// a new pool with new liquidity. There is no upgrade path. Get this right before seeding.
///
/// Dry-run (mines + prints, broadcasts nothing — forge's default):
///   PRIVATE_KEY=0x… AUTHORITY=0x… TREASURY=0x… WOOD=0x… USDG=0x… POOL_MANAGER=0x… \
///     forge script script/DeployHook.s.sol --tc DeployHook \
///       --rpc-url https://rpc.testnet.chain.robinhood.com
///
/// Submit:
///   … same env … --broadcast
///
/// Testnet 46630 and mainnet 4663 share PoolManager 0x8366a39CC670B4001A1121B8F6A443A643e40951 and
/// the canonical CREATE2 deployer below, so a salt mined for one chain is valid on the other.
contract DeployHook is Script {
    /// @dev Arachnid deterministic deployer. Verified present on 46630 (140 bytes) — forge routes
    ///      `new X{salt: …}` through it, so the mined address must be derived from THIS deployer.
    address internal constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;

    function run() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address authority = vm.envAddress("AUTHORITY");
        address treasury = vm.envAddress("TREASURY");
        address wood = vm.envAddress("WOOD");
        address usdg = vm.envAddress("USDG");
        address poolManager = vm.envAddress("POOL_MANAGER");

        // Exactly the set SherwoodHook implements. Kept in lockstep with the constructor's
        // validateHookPermissions call — if they ever disagree, the deploy reverts rather than
        // producing a hook that is quietly half-wired.
        uint160 flags = uint160(
            Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
                | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
        );

        bytes memory ctorArgs = abi.encode(IPoolManager(poolManager), authority, treasury, wood, usdg);

        (address predicted, bytes32 salt) =
            HookMiner.find(CREATE2_DEPLOYER, flags, type(SherwoodHook).creationCode, ctorArgs);

        console2.log("deployer      ", vm.addr(pk));
        console2.log("poolManager   ", poolManager);
        console2.log("predicted hook", predicted);
        console2.log("salt");
        console2.logBytes32(salt);

        vm.startBroadcast(pk);
        SherwoodHook hook =
            new SherwoodHook{salt: salt}(IPoolManager(poolManager), authority, treasury, wood, usdg);
        vm.stopBroadcast();

        // Belt and braces: HookMiner and forge must agree on the CREATE2 inputs. A mismatch here
        // means the salt was mined against a different deployer or different creation code, and the
        // deployed hook's permission bits are not what we think they are.
        require(address(hook) == predicted, "DeployHook: address != predicted");

        console2.log("deployed hook ", address(hook));
        console2.log("usdgDecimals  ", hook.usdgDecimals());
        console2.log("woodIsCurrency0", hook.woodIsCurrency0());

        console2.log("");
        console2.log("NEXT (governor key, not this one):");
        console2.log("  1. Authority.grantRole(RESERVE_DEPOSITOR, hook)  <- fees cannot reach Treasury without it");
        console2.log("  2. initialize the WOOD/USDG v4 pool with this hook, LP fee 0");
        console2.log("  3. seed liquidity, then swap and check Treasury USDG rose");
    }
}

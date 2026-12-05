// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {VusdPsm} from "../src/VusdPsm.sol";

/// @notice Deploys VusdPsm on Arbitrum One between vUSD and USDC or USD₮0.
///
/// Environment (all optional):
///   GEM              - "USDC" (default) or "USDT0"
///   OWNER            - final owner, normally the treasury Safe. Gets a pending two-step
///                      transfer it must accept. Defaults to the deployer (no transfer).
///   GUARDIAN         - may pause either direction. Defaults to the deployer.
///   DAILY_SELL_LIMIT - max vUSD the PSM buys per day, in whole vUSD. Defaults to 100.
///
/// Usage:
///   forge script script/Deploy.s.sol --rpc-url arbitrum --sender <deployer>             # simulate
///   forge script script/Deploy.s.sol --rpc-url arbitrum --account deployer \
///     --sender <deployer> --broadcast --verify
contract Deploy is Script {
    address public constant VUSD = 0xA07E235ed334e7ac3B1B1950496A6A45b68f780f;
    address public constant USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831; // native USDC
    address public constant USDT0 = 0xFd086bC7CD5C481DCC9C85ebE478A1C0b69FCbb9; // USD₮0
    uint256 public constant DEFAULT_DAILY_SELL_LIMIT = 100e18;

    struct Params {
        address gem;
        address owner;
        address guardian;
        uint256 dailySellLimit; // vUSD units (18 decimals)
    }

    function run() external returns (VusdPsm) {
        return deploy(msg.sender, paramsFromEnv(msg.sender));
    }

    /// @notice Tests pass Params directly: environment variables are process-wide and tests
    /// run in parallel.
    function paramsFromEnv(address deployer) public view returns (Params memory p) {
        string memory gem = vm.envOr("GEM", string("USDC"));
        if (keccak256(bytes(gem)) == keccak256("USDC")) p.gem = USDC;
        else if (keccak256(bytes(gem)) == keccak256("USDT0")) p.gem = USDT0;
        else revert("Deploy: GEM must be USDC or USDT0");
        p.owner = vm.envOr("OWNER", deployer);
        p.guardian = vm.envOr("GUARDIAN", deployer);
        p.dailySellLimit = vm.envOr("DAILY_SELL_LIMIT", DEFAULT_DAILY_SELL_LIMIT / 1e18) * 1e18;
    }

    function deploy(address deployer, Params memory p) public returns (VusdPsm psm) {
        require(block.chainid == 42161, "Deploy: Arbitrum One only");
        require(p.gem == USDC || p.gem == USDT0, "Deploy: unsupported gem");
        // A typo in OWNER must not hand the PSM to an address without a Safe behind it.
        if (p.owner != deployer) require(p.owner.code.length > 0, "Deploy: OWNER is not a contract (Safe)");

        vm.startBroadcast(deployer);
        psm = new VusdPsm(IERC20(VUSD), IERC20(p.gem), deployer, p.guardian, p.dailySellLimit);
        if (p.owner != deployer) psm.transferOwnership(p.owner);
        vm.stopBroadcast();

        _check(psm, deployer, p);
        _log(psm, deployer, p);
        if (vm.isContext(VmSafe.ForgeContext.ScriptBroadcast)) _writeDeployment(psm, p);
    }

    function _check(VusdPsm psm, address deployer, Params memory p) internal view {
        require(address(psm.VUSD()) == VUSD, "wrong vUSD");
        require(address(psm.GEM()) == p.gem, "wrong gem");
        require(psm.GEM_TO_VUSD() == 1e12, "gem must have 6 decimals");
        require(psm.guardian() == p.guardian, "wrong guardian");
        require(psm.dailySellLimit() == p.dailySellLimit, "wrong limit");
        require(psm.buyFeeBps() == 0 && psm.sellFeeBps() == 0, "fees must start at 0");
        require(psm.owner() == deployer, "owner changed before acceptance");
        if (p.owner != deployer) require(psm.pendingOwner() == p.owner, "transfer not started");
    }

    function _log(VusdPsm psm, address deployer, Params memory p) internal view {
        console.log("Chain id:           ", block.chainid);
        console.log("Deployer:           ", deployer);
        console.log("VusdPsm:            ", address(psm));
        console.log("Gem:                ", IERC20Metadata(p.gem).symbol(), p.gem);
        console.log("Owner (pending):    ", p.owner);
        console.log("Guardian:           ", p.guardian);
        console.log("Daily sell limit:   ", p.dailySellLimit / 1e18);
        if (p.owner != deployer) {
            console.log("NEXT STEP: call acceptOwnership() on VusdPsm from the owner (Safe).");
        }
    }

    /// @dev Arbitrum's block.number inside the EVM is the L1 block: ask the node for the L2 one.
    function _l2BlockNumber() internal returns (uint256 n) {
        bytes memory raw = vm.rpc("eth_blockNumber", "[]");
        for (uint256 i = 0; i < raw.length; i++) {
            n = (n << 8) | uint8(raw[i]);
        }
    }

    function _writeDeployment(VusdPsm psm, Params memory p) internal {
        string memory key = "deployment";
        vm.serializeUint(key, "chainId", block.chainid);
        vm.serializeUint(key, "l1BlockNumber", block.number);
        vm.serializeUint(key, "l2BlockNumber", _l2BlockNumber());
        vm.serializeAddress(key, "vusdPsm", address(psm));
        vm.serializeAddress(key, "vaultUSD", VUSD);
        vm.serializeAddress(key, "gem", p.gem);
        vm.serializeAddress(key, "guardian", p.guardian);
        vm.serializeUint(key, "dailySellLimit", p.dailySellLimit);
        string memory json = vm.serializeAddress(key, "owner", p.owner);
        string memory path = string.concat(vm.projectRoot(), "/deployments/", vm.toString(block.chainid), ".json");
        vm.writeJson(json, path);
        console.log("Saved to:           ", path);
    }
}

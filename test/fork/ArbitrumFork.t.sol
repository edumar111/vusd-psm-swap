// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {VusdPsm} from "../../src/VusdPsm.sol";
import {Deploy} from "../../script/Deploy.s.sol";

/// @notice Rehearses the PSM on an Arbitrum One fork with the real vUSD, USDC, USD₮0 and the
/// treasury Safe. Skipped unless ARBITRUM_RPC_URL is set.
contract ArbitrumForkTest is Test {
    address internal constant SAFE = 0x14aAD59c9451e179fbe1c9537655E6157424b051;
    address internal constant DEPLOYER = 0x5A685864f789f24d81a8a98D3629B1FaeD820cdB;

    Deploy internal script;
    address internal alice = makeAddr("alice");

    function setUp() public {
        string memory rpc = vm.envOr("ARBITRUM_RPC_URL", string(""));
        if (bytes(rpc).length == 0) vm.skip(true);
        vm.createSelectFork(rpc);
        script = new Deploy();
    }

    function _deployAndFund(address gem) internal returns (VusdPsm psm, IERC20 vusd, IERC20 g) {
        psm =
            script.deploy(DEPLOYER, Deploy.Params({gem: gem, owner: SAFE, guardian: DEPLOYER, dailySellLimit: 100e18}));
        vm.prank(SAFE);
        psm.acceptOwnership();
        vusd = IERC20(script.VUSD());
        g = IERC20(gem);
        // The Safe funds the reserves by plain transfers.
        deal(address(vusd), SAFE, 50e18);
        deal(gem, SAFE, 50e6);
        vm.startPrank(SAFE);
        vusd.transfer(address(psm), 50e18);
        g.transfer(address(psm), 50e6);
        vm.stopPrank();
    }

    function _roundTrip(address gem) internal {
        (VusdPsm psm, IERC20 vusd, IERC20 g) = _deployAndFund(gem);
        vm.prank(SAFE);
        psm.setFees(0, 10); // 0.10% when selling vUSD

        deal(gem, alice, 20e6);
        vm.startPrank(alice);
        g.approve(address(psm), 20e6);
        uint256 vusdOut = psm.buyVusd(20e6, 20e18, alice);
        assertEq(vusdOut, 20e18);

        vusd.approve(address(psm), 20e18);
        uint256 gemOut = psm.sellVusd(20e18, 19.98e6, alice);
        vm.stopPrank();
        assertEq(gemOut, 19.98e6);
        assertEq(psm.reserveValue(), 100e18 + 0.02e18); // the fee stays in the reserves
    }

    function test_Fork_RoundTripWithUsdc() public {
        _roundTrip(script.USDC());
    }

    function test_Fork_RoundTripWithUsdt0() public {
        _roundTrip(script.USDT0());
    }

    function test_Fork_DeployerHasNoPowerAfterAcceptance() public {
        (VusdPsm psm,,) = _deployAndFund(script.USDC());
        assertEq(psm.owner(), SAFE);
        vm.prank(DEPLOYER);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, DEPLOYER));
        psm.setFees(1, 1);
        // The deployer, as guardian, can still pause in an emergency but not unpause.
        vm.startPrank(DEPLOYER);
        psm.setSellPaused(true);
        vm.expectRevert(VusdPsm.Unauthorized.selector);
        psm.setSellPaused(false);
        vm.stopPrank();
    }

    function test_Fork_SafeCanWithdrawReserves() public {
        (VusdPsm psm,, IERC20 g) = _deployAndFund(script.USDC());
        uint256 before = g.balanceOf(SAFE);
        vm.prank(SAFE);
        psm.withdrawReserves(g, SAFE, 50e6);
        assertEq(g.balanceOf(SAFE), before + 50e6);
    }

    function test_Fork_DeployRejectsOwnerWithoutCode() public {
        // Read the gem first: a call inside the arguments would consume expectRevert.
        Deploy.Params memory p =
            Deploy.Params({gem: script.USDC(), owner: makeAddr("typo"), guardian: DEPLOYER, dailySellLimit: 1e18});
        vm.expectRevert("Deploy: OWNER is not a contract (Safe)");
        script.deploy(DEPLOYER, p);
    }
}

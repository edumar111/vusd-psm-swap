// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {VusdPsm} from "../../src/VusdPsm.sol";
import {MockStable} from "../mocks/MockStable.sol";

/// @notice Formal verification with Halmos (symbolic execution). Each `check_` function is
/// proven for ALL values of its parameters, not sampled. Run:
///   FOUNDRY_DYNAMIC_TEST_LINKING=false halmos --contract SymbolicPsmTest --solver z3
/// Fees are concrete (0.10% buy, 0.20% sell) so the arithmetic stays linear; amounts, callers
/// and times are symbolic.
contract SymbolicPsmTest is Test {
    uint256 internal constant RESERVE_VUSD = 1_000_000e18;
    uint256 internal constant RESERVE_GEM = 1_000_000e6;
    uint256 internal constant LIMIT = 500_000e18;

    MockStable internal vusd;
    MockStable internal gem;
    VusdPsm internal psm;
    address internal owner;
    address internal guardian = address(0x6A2D);
    address internal user = address(0xA11CE);

    function setUp() public {
        owner = address(this);
        vm.warp(1_000 days);
        vusd = new MockStable("vUSD", 18);
        gem = new MockStable("USDC", 6);
        psm = new VusdPsm(IERC20(address(vusd)), IERC20(address(gem)), owner, guardian, LIMIT);
        psm.setFees(10, 20);
        vusd.mint(address(psm), RESERVE_VUSD);
        gem.mint(address(psm), RESERVE_GEM);
        vusd.mint(user, 10_000_000e18);
        gem.mint(user, 10_000_000e6);
        vm.startPrank(user);
        vusd.approve(address(psm), type(uint256).max);
        gem.approve(address(psm), type(uint256).max);
        vm.stopPrank();
    }

    /// @notice buyVusd never pays more than 1:1 and never lowers the reserves' value.
    function check_BuyNeverLosesValue(uint256 gemIn) public {
        uint256 before = psm.reserveValue();
        vm.prank(user);
        try psm.buyVusd(gemIn, 0, user) returns (uint256 out) {
            assert(out <= gemIn * 1e12);
            assert(psm.reserveValue() >= before);
        } catch {}
    }

    /// @notice sellVusd never pays more than 1:1 and never lowers the reserves' value.
    function check_SellNeverLosesValue(uint256 vusdIn) public {
        uint256 before = psm.reserveValue();
        vm.prank(user);
        try psm.sellVusd(vusdIn, 0, user) returns (uint256 out) {
            assert(out * 1e12 <= vusdIn);
            assert(psm.reserveValue() >= before);
        } catch {}
    }

    /// @notice Two sales in the same day never exceed the daily limit together.
    function check_DailyLimitHolds(uint256 a, uint256 b, uint256 dt) public {
        vm.assume(dt < 1 days);
        vm.warp(1_000 days + dt / 2);
        vm.prank(user);
        try psm.sellVusd(a, 0, user) {} catch {}
        vm.warp(1_000 days + dt);
        vm.prank(user);
        try psm.sellVusd(b, 0, user) {} catch {}
        assert(psm.netSoldToday() <= LIMIT);
    }

    /// @notice No address other than the owner can call an admin function.
    function check_AdminIsOwnerOnly(address caller, uint256 value, uint8 which) public {
        vm.assume(caller != owner);
        bytes memory data;
        uint256 w = which % 5;
        if (w == 0) data = abi.encodeCall(VusdPsm.setFees, (value, value));
        else if (w == 1) data = abi.encodeCall(VusdPsm.setDailySellLimit, (value));
        else if (w == 2) data = abi.encodeCall(VusdPsm.setGuardian, (address(uint160(value))));
        else if (w == 3) data = abi.encodeCall(VusdPsm.withdrawReserves, (IERC20(address(gem)), caller, value));
        else data = abi.encodeCall(VusdPsm.recoverToken, (IERC20(address(uint160(value))), caller, 1));
        vm.prank(caller);
        (bool ok,) = address(psm).call(data);
        assert(!ok);
    }

    /// @notice Only the owner and the guardian can pause, and only the owner can unpause.
    function check_PauseRoles(address caller, bool paused, bool buySide) public {
        vm.prank(owner);
        if (buySide) psm.setBuyPaused(!paused);
        else psm.setSellPaused(!paused);

        vm.prank(caller);
        (bool ok,) = address(psm)
            .call(
                buySide
                    ? abi.encodeCall(VusdPsm.setBuyPaused, (paused))
                    : abi.encodeCall(VusdPsm.setSellPaused, (paused))
            );
        bool allowed = caller == owner || (paused && caller == guardian);
        assert(ok == allowed);
    }

    /// @notice Fees can be set exactly within [0, 1%].
    function check_FeeBounds(uint256 buyBps, uint256 sellBps) public {
        (bool ok,) = address(psm).call(abi.encodeCall(VusdPsm.setFees, (buyBps, sellBps)));
        assert(ok == (buyBps <= 100 && sellBps <= 100));
    }

    /// @notice recoverToken can never move the reserves.
    function check_RecoverNeverTouchesReserves(bool vusdSide, uint256 amount) public {
        IERC20 token = vusdSide ? IERC20(address(vusd)) : IERC20(address(gem));
        (bool ok,) = address(psm).call(abi.encodeCall(VusdPsm.recoverToken, (token, owner, amount)));
        assert(!ok);
    }

    /// @notice Ownership can never be renounced.
    function check_RenounceAlwaysReverts(address caller) public {
        vm.prank(caller);
        (bool ok,) = address(psm).call(abi.encodeCall(VusdPsm.renounceOwnership, ()));
        assert(!ok);
        assert(psm.owner() == owner);
    }
}

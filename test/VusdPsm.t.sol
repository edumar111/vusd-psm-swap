// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {VusdPsm} from "../src/VusdPsm.sol";
import {MockStable} from "./mocks/MockStable.sol";

contract VusdPsmTest is Test {
    uint256 internal constant LIMIT = 10_000e18;

    MockStable internal vusd;
    MockStable internal usdc;
    VusdPsm internal psm;
    address internal safe = makeAddr("safe");
    address internal guardian = makeAddr("guardian");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    event VusdBought(address indexed caller, address indexed to, uint256 gemIn, uint256 vusdOut, uint256 fee);
    event VusdSold(address indexed caller, address indexed to, uint256 vusdIn, uint256 gemOut, uint256 fee);
    event FeesUpdated(uint256 buyFeeBps, uint256 sellFeeBps);
    event DailySellLimitUpdated(uint256 oldLimit, uint256 newLimit);
    event GuardianUpdated(address indexed oldGuardian, address indexed newGuardian);
    event BuyPausedSet(bool paused);
    event SellPausedSet(bool paused);
    event ReservesWithdrawn(address indexed token, address indexed to, uint256 amount);
    event TokenRecovered(address indexed token, address indexed to, uint256 amount);

    function setUp() public {
        vm.warp(1_000 days + 12 hours);
        vusd = new MockStable("vUSD", 18);
        usdc = new MockStable("USDC", 6);
        psm = new VusdPsm(IERC20(address(vusd)), IERC20(address(usdc)), safe, guardian, LIMIT);
        // Treasury reserves: 1,000 of each.
        vusd.mint(address(psm), 1_000e18);
        usdc.mint(address(psm), 1_000e6);
        // Users
        vusd.mint(alice, 1_000_000e18);
        usdc.mint(alice, 1_000_000e6);
        vm.startPrank(alice);
        vusd.approve(address(psm), type(uint256).max);
        usdc.approve(address(psm), type(uint256).max);
        vm.stopPrank();
    }

    function _setFees(uint256 buyBps, uint256 sellBps) internal {
        vm.prank(safe);
        psm.setFees(buyBps, sellBps);
    }

    // ---------- constructor ----------

    function test_Constructor() public view {
        assertEq(address(psm.VUSD()), address(vusd));
        assertEq(address(psm.GEM()), address(usdc));
        assertEq(psm.GEM_TO_VUSD(), 1e12);
        assertEq(psm.owner(), safe);
        assertEq(psm.guardian(), guardian);
        assertEq(psm.dailySellLimit(), LIMIT);
        assertEq(psm.buyFeeBps(), 0);
        assertEq(psm.sellFeeBps(), 0);
    }

    function test_Constructor_RejectsBadTokens() public {
        MockStable wide = new MockStable("WIDE", 19);
        vm.expectRevert(VusdPsm.InvalidGem.selector);
        new VusdPsm(IERC20(address(vusd)), IERC20(address(wide)), safe, guardian, LIMIT);
        vm.expectRevert(VusdPsm.InvalidGem.selector);
        new VusdPsm(IERC20(address(vusd)), IERC20(address(vusd)), safe, guardian, LIMIT);
        vm.expectRevert(VusdPsm.ZeroAddress.selector);
        new VusdPsm(IERC20(address(0)), IERC20(address(usdc)), safe, guardian, LIMIT);
        vm.expectRevert(VusdPsm.ZeroAddress.selector);
        new VusdPsm(IERC20(address(vusd)), IERC20(address(0)), safe, guardian, LIMIT);
    }

    function test_Constructor_EighteenDecimalGem() public {
        MockStable dai = new MockStable("DAI", 18);
        VusdPsm p = new VusdPsm(IERC20(address(vusd)), IERC20(address(dai)), safe, guardian, LIMIT);
        assertEq(p.GEM_TO_VUSD(), 1);
    }

    // ---------- buyVusd (gem -> vUSD) ----------

    function test_BuyVusd_OneToOne() public {
        vm.expectEmit(address(psm));
        emit VusdBought(alice, bob, 100e6, 100e18, 0);
        vm.prank(alice);
        uint256 out = psm.buyVusd(100e6, 100e18, bob);
        assertEq(out, 100e18);
        assertEq(vusd.balanceOf(bob), 100e18);
        assertEq(usdc.balanceOf(address(psm)), 1_100e6);
        assertEq(vusd.balanceOf(address(psm)), 900e18);
    }

    function test_BuyVusd_WithFee() public {
        _setFees(10, 0); // 0.10%
        vm.prank(alice);
        uint256 out = psm.buyVusd(100e6, 0, alice);
        assertEq(out, 99.9e18);
        assertEq(vusd.balanceOf(address(psm)), 1_000e18 - 99.9e18); // fee stays as reserve
    }

    function test_BuyVusd_FeeRoundsUp() public {
        _setFees(1, 0); // 0.01%
        (uint256 out, uint256 fee) = psm.previewBuyVusd(1); // 1 gem unit = 1e12 vUSD wei
        assertEq(fee, 1e8); // 1e12 * 1 / 10_000
        assertEq(out, 1e12 - 1e8);
        (, fee) = psm.previewBuyVusd(3); // 3e12 * 1 / 10_000 = 3e8 exactly
        assertEq(fee, 3e8);
    }

    function test_BuyVusd_Reverts() public {
        vm.startPrank(alice);
        vm.expectRevert(VusdPsm.ZeroAmount.selector);
        psm.buyVusd(0, 0, alice);
        vm.expectRevert(VusdPsm.ZeroAddress.selector);
        psm.buyVusd(1e6, 0, address(0));
        vm.expectRevert(VusdPsm.InsufficientReserve.selector);
        psm.buyVusd(1_001e6, 0, alice);
        vm.expectRevert(abi.encodeWithSelector(VusdPsm.SlippageExceeded.selector, 100e18, 100e18 + 1));
        psm.buyVusd(100e6, 100e18 + 1, alice);
        vm.stopPrank();
    }

    function test_BuyVusd_ExactReserveWorks() public {
        vm.prank(alice);
        psm.buyVusd(1_000e6, 0, alice);
        assertEq(vusd.balanceOf(address(psm)), 0);
    }

    // ---------- sellVusd (vUSD -> gem) ----------

    function test_SellVusd_OneToOne() public {
        vm.expectEmit(address(psm));
        emit VusdSold(alice, bob, 100e18, 100e6, 0);
        vm.prank(alice);
        uint256 out = psm.sellVusd(100e18, 100e6, bob);
        assertEq(out, 100e6);
        assertEq(usdc.balanceOf(bob), 100e6);
        assertEq(vusd.balanceOf(address(psm)), 1_100e18);
        assertEq(psm.netSoldToday(), 100e18);
        assertEq(psm.sellCapacityToday(), LIMIT - 100e18);
    }

    function test_SellVusd_WithFee() public {
        _setFees(0, 20); // 0.20%
        vm.prank(alice);
        uint256 out = psm.sellVusd(100e18, 0, alice);
        assertEq(out, 99.8e6);
    }

    /// @dev vUSD has 12 more decimals than the gem: the remainder stays in the PSM.
    function test_SellVusd_DustRoundsDownForThePsm() public {
        (uint256 out, uint256 fee) = psm.previewSellVusd(1.5e12);
        assertEq(out, 1);
        assertEq(fee, 0.5e12);
        vm.prank(alice);
        vm.expectRevert(VusdPsm.ZeroAmount.selector);
        psm.sellVusd(1e12 - 1, 0, alice); // worth less than one gem unit
    }

    function test_SellVusd_Reverts() public {
        vm.startPrank(alice);
        vm.expectRevert(VusdPsm.ZeroAmount.selector);
        psm.sellVusd(0, 0, alice);
        vm.expectRevert(VusdPsm.ZeroAddress.selector);
        psm.sellVusd(1e18, 0, address(0));
        vm.expectRevert(VusdPsm.InsufficientReserve.selector);
        psm.sellVusd(1_001e18, 0, alice);
        vm.expectRevert(abi.encodeWithSelector(VusdPsm.SlippageExceeded.selector, 100e6, 100e6 + 1));
        psm.sellVusd(100e18, 100e6 + 1, alice);
        vm.stopPrank();
    }

    // ---------- daily sell limit ----------

    function test_DailyLimit_BlocksThenResetsNextDay() public {
        usdc.mint(address(psm), 20_000e6);
        vm.startPrank(alice);
        psm.sellVusd(LIMIT - 1e18, 0, alice);
        vm.expectRevert(abi.encodeWithSelector(VusdPsm.DailyLimitExceeded.selector, 1e18));
        psm.sellVusd(2e18, 0, alice);
        psm.sellVusd(1e18, 0, alice); // exactly up to the limit
        assertEq(psm.sellCapacityToday(), 0);
        vm.expectRevert(abi.encodeWithSelector(VusdPsm.DailyLimitExceeded.selector, 0));
        psm.sellVusd(1e18, 0, alice);

        vm.warp(block.timestamp + 12 hours); // next UTC day
        assertEq(psm.sellCapacityToday(), LIMIT);
        psm.sellVusd(LIMIT, 0, alice);
        vm.stopPrank();
    }

    function test_DailyLimit_BuyingFreesCapacity() public {
        usdc.mint(address(psm), 20_000e6);
        vm.startPrank(alice);
        psm.sellVusd(LIMIT, 0, alice); // limit used up
        assertEq(psm.sellCapacityToday(), 0);
        psm.buyVusd(300e6, 0, alice); // 300 vUSD leave the PSM
        assertEq(psm.netSoldToday(), LIMIT - 300e18);
        assertEq(psm.sellCapacityToday(), 300e18);
        psm.sellVusd(300e18, 0, alice);
        vm.stopPrank();
    }

    function test_DailyLimit_NetFlowNeverBelowZero() public {
        vm.prank(alice);
        psm.buyVusd(500e6, 0, alice); // buying first leaves nothing to net against
        assertEq(psm.netSoldToday(), 0);
        assertEq(psm.sellCapacityToday(), LIMIT);
    }

    /// @dev Griefing check: round trips (buy then sell) cannot use up the daily limit.
    function test_DailyLimit_RoundTripsCannotExhaustIt() public {
        vm.startPrank(alice);
        for (uint256 i = 0; i < 30; i++) {
            psm.sellVusd(500e18, 0, alice);
            psm.buyVusd(500e6, 0, alice);
        }
        vm.stopPrank();
        assertEq(psm.sellCapacityToday(), LIMIT);
    }

    function test_DailyLimit_BuyOnANewDayResetsTheCounter() public {
        vm.prank(alice);
        psm.sellVusd(400e18, 0, alice);
        uint256 tomorrow = vm.getBlockTimestamp() + 1 days;
        vm.warp(tomorrow);
        vm.prank(alice);
        psm.buyVusd(100e6, 0, alice);
        assertEq(psm.netSoldToday(), 0); // yesterday's sales do not carry over
        assertEq(psm.currentDay(), tomorrow / 1 days);
    }

    function test_DailyLimit_ZeroDisablesSelling() public {
        vm.prank(safe);
        psm.setDailySellLimit(0);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(VusdPsm.DailyLimitExceeded.selector, 0));
        psm.sellVusd(1e18, 0, alice);
    }

    function test_DailyLimit_LoweredBelowSoldToday() public {
        vm.prank(alice);
        psm.sellVusd(500e18, 0, alice);
        vm.prank(safe);
        psm.setDailySellLimit(100e18);
        assertEq(psm.sellCapacityToday(), 0);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(VusdPsm.DailyLimitExceeded.selector, 0));
        psm.sellVusd(1e18, 0, alice);
    }

    // ---------- pauses ----------

    function test_Pause_DirectionsAreIndependent() public {
        vm.prank(guardian);
        psm.setSellPaused(true);
        vm.prank(alice);
        vm.expectRevert(VusdPsm.DirectionPaused.selector);
        psm.sellVusd(1e18, 0, alice);
        vm.prank(alice);
        psm.buyVusd(1e6, 0, alice); // buying still works

        vm.prank(guardian);
        psm.setBuyPaused(true);
        vm.prank(alice);
        vm.expectRevert(VusdPsm.DirectionPaused.selector);
        psm.buyVusd(1e6, 0, alice);
    }

    function test_Pause_GuardianCannotUnpause() public {
        vm.startPrank(guardian);
        psm.setBuyPaused(true);
        vm.expectRevert(VusdPsm.Unauthorized.selector);
        psm.setBuyPaused(false);
        psm.setSellPaused(true);
        vm.expectRevert(VusdPsm.Unauthorized.selector);
        psm.setSellPaused(false);
        vm.stopPrank();

        vm.startPrank(safe);
        vm.expectEmit(address(psm));
        emit BuyPausedSet(false);
        psm.setBuyPaused(false);
        vm.expectEmit(address(psm));
        emit SellPausedSet(false);
        psm.setSellPaused(false);
        vm.stopPrank();
        assertFalse(psm.buyPaused());
        assertFalse(psm.sellPaused());
    }

    function test_Pause_OthersCannotPause() public {
        vm.startPrank(alice);
        vm.expectRevert(VusdPsm.Unauthorized.selector);
        psm.setBuyPaused(true);
        vm.expectRevert(VusdPsm.Unauthorized.selector);
        psm.setSellPaused(true);
        vm.expectRevert(VusdPsm.Unauthorized.selector);
        psm.setBuyPaused(false);
        vm.stopPrank();
    }

    function test_Pause_OwnerCanPause() public {
        vm.startPrank(safe);
        psm.setBuyPaused(true);
        psm.setSellPaused(true);
        vm.stopPrank();
        assertTrue(psm.buyPaused());
        assertTrue(psm.sellPaused());
    }

    // ---------- admin ----------

    function test_SetFees() public {
        vm.expectEmit(address(psm));
        emit FeesUpdated(100, 50);
        _setFees(100, 50);
        assertEq(psm.buyFeeBps(), 100);
        assertEq(psm.sellFeeBps(), 50);
    }

    function test_SetFees_CappedAtOnePercent() public {
        vm.startPrank(safe);
        vm.expectRevert(VusdPsm.InvalidFee.selector);
        psm.setFees(101, 0);
        vm.expectRevert(VusdPsm.InvalidFee.selector);
        psm.setFees(0, 101);
        vm.stopPrank();
    }

    function test_SetDailySellLimitAndGuardian() public {
        vm.startPrank(safe);
        vm.expectEmit(address(psm));
        emit DailySellLimitUpdated(LIMIT, 5e18);
        psm.setDailySellLimit(5e18);
        vm.expectEmit(address(psm));
        emit GuardianUpdated(guardian, bob);
        psm.setGuardian(bob);
        vm.stopPrank();
        assertEq(psm.dailySellLimit(), 5e18);
        assertEq(psm.guardian(), bob);
    }

    function test_Admin_OnlyOwner() public {
        bytes memory unauthorized = abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice);
        vm.startPrank(alice);
        vm.expectRevert(unauthorized);
        psm.setFees(1, 1);
        vm.expectRevert(unauthorized);
        psm.setDailySellLimit(1);
        vm.expectRevert(unauthorized);
        psm.setGuardian(alice);
        vm.expectRevert(unauthorized);
        psm.withdrawReserves(IERC20(address(usdc)), alice, 1);
        vm.expectRevert(unauthorized);
        psm.recoverToken(IERC20(address(usdc)), alice, 1);
        vm.expectRevert(unauthorized);
        psm.renounceOwnership();
        vm.stopPrank();
    }

    function test_WithdrawReserves() public {
        vm.startPrank(safe);
        vm.expectEmit(address(psm));
        emit ReservesWithdrawn(address(usdc), safe, 400e6);
        psm.withdrawReserves(IERC20(address(usdc)), safe, 400e6);
        psm.withdrawReserves(IERC20(address(vusd)), safe, 1_000e18);
        vm.expectRevert(VusdPsm.ZeroAddress.selector);
        psm.withdrawReserves(IERC20(address(usdc)), address(0), 1);
        MockStable other = new MockStable("OTHER", 18);
        vm.expectRevert(VusdPsm.InvalidGem.selector);
        psm.withdrawReserves(IERC20(address(other)), safe, 1);
        vm.stopPrank();
        assertEq(usdc.balanceOf(safe), 400e6);
        assertEq(vusd.balanceOf(safe), 1_000e18);
    }

    function test_RecoverToken() public {
        MockStable other = new MockStable("OTHER", 18);
        other.mint(address(psm), 5e18);
        vm.startPrank(safe);
        vm.expectEmit(address(psm));
        emit TokenRecovered(address(other), bob, 5e18);
        psm.recoverToken(IERC20(address(other)), bob, 5e18);
        vm.expectRevert(VusdPsm.UseWithdrawReserves.selector);
        psm.recoverToken(IERC20(address(usdc)), bob, 1);
        vm.expectRevert(VusdPsm.UseWithdrawReserves.selector);
        psm.recoverToken(IERC20(address(vusd)), bob, 1);
        vm.expectRevert(VusdPsm.ZeroAddress.selector);
        psm.recoverToken(IERC20(address(other)), address(0), 1);
        vm.stopPrank();
        assertEq(other.balanceOf(bob), 5e18);
    }

    function test_RenounceDisabled() public {
        vm.prank(safe);
        vm.expectRevert(VusdPsm.RenounceDisabled.selector);
        psm.renounceOwnership();
    }

    function test_TwoStepOwnership() public {
        vm.prank(safe);
        psm.transferOwnership(bob);
        assertEq(psm.owner(), safe);
        vm.prank(bob);
        psm.acceptOwnership();
        assertEq(psm.owner(), bob);
    }

    function test_ReserveValue() public view {
        assertEq(psm.reserveValue(), 2_000e18);
    }

    // ---------- fuzz ----------

    /// @dev Round trip gem -> vUSD -> gem never returns more than was paid.
    function testFuzz_RoundTripNeverProfits(uint256 gemIn, uint256 buyBps, uint256 sellBps) public {
        gemIn = bound(gemIn, 1, 500e6);
        _setFees(bound(buyBps, 0, 100), bound(sellBps, 0, 100));
        vm.startPrank(alice);
        uint256 vusdOut = psm.buyVusd(gemIn, 0, alice);
        (uint256 gemBack,) = psm.previewSellVusd(vusdOut);
        if (gemBack > 0) psm.sellVusd(vusdOut, 0, alice);
        vm.stopPrank();
        assertLe(gemBack, gemIn);
    }

    /// @dev Neither swap ever lowers the value of the reserves.
    function testFuzz_SwapsNeverLowerReserveValue(uint256 amount, bool buy, uint256 buyBps, uint256 sellBps) public {
        _setFees(bound(buyBps, 0, 100), bound(sellBps, 0, 100));
        uint256 before = psm.reserveValue();
        vm.startPrank(alice);
        if (buy) {
            amount = bound(amount, 1, 1_000e6);
            psm.buyVusd(amount, 0, alice);
        } else {
            amount = bound(amount, 2e12, 1_000e18); // at least one gem unit after a 1% fee
            psm.sellVusd(amount, 0, alice);
        }
        vm.stopPrank();
        assertGe(psm.reserveValue(), before);
    }

    /// @dev The user receives exactly the input value minus the fee, never more than 1:1.
    function testFuzz_OutputMatchesFee(uint256 amount, uint256 feeBps) public {
        feeBps = bound(feeBps, 0, 100);
        amount = bound(amount, 1, 1e30);
        _setFees(feeBps, feeBps);
        (uint256 vusdOut, uint256 buyFee) = psm.previewBuyVusd(amount);
        assertEq(vusdOut + buyFee, amount * 1e12);
        assertLe(buyFee, amount * 1e12 * feeBps / 10_000 + 1);
        (uint256 gemOut, uint256 sellFee) = psm.previewSellVusd(amount * 1e12);
        assertEq(gemOut * 1e12 + sellFee, amount * 1e12);
        assertLe(gemOut, amount);
    }
}

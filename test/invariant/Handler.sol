// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {VusdPsm} from "../../src/VusdPsm.sol";
import {MockStable} from "../mocks/MockStable.sol";

/// @notice Random but valid swaps, fee changes, time jumps and donations on the PSM.
contract Handler is Test {
    VusdPsm public immutable psm;
    MockStable public immutable vusd;
    MockStable public immutable gem;
    address public immutable owner;
    address[] public actors;

    // Ghost accounting of the PSM's balances.
    uint256 public ghostVusdIn;
    uint256 public ghostVusdOut;
    uint256 public ghostGemIn;
    uint256 public ghostGemOut;
    uint256 public ghostDonatedValue; // in vUSD units
    bool public ghostSwapLostValue;
    uint256 public calls;

    constructor(VusdPsm psm_, MockStable vusd_, MockStable gem_, address owner_) {
        psm = psm_;
        vusd = vusd_;
        gem = gem_;
        owner = owner_;
        for (uint256 i = 0; i < 4; i++) {
            address a = makeAddr(string.concat("actor", vm.toString(i)));
            actors.push(a);
            vusd.mint(a, 1_000_000e18);
            gem.mint(a, 1_000_000e6);
            vm.startPrank(a);
            vusd.approve(address(psm), type(uint256).max);
            gem.approve(address(psm), type(uint256).max);
            vm.stopPrank();
        }
    }

    function actorCount() external view returns (uint256) {
        return actors.length;
    }

    function buyVusd(uint256 seed, uint256 gemIn) external {
        address a = _actor(seed);
        uint256 reserve = vusd.balanceOf(address(psm)) / 1e12;
        if (reserve == 0) return;
        gemIn = bound(gemIn, 1, reserve < 50_000e6 ? reserve : 50_000e6);
        (uint256 out,) = psm.previewBuyVusd(gemIn);
        if (out == 0) return;
        uint256 before = psm.reserveValue();
        vm.prank(a);
        psm.buyVusd(gemIn, out, a);
        ghostGemIn += gemIn;
        ghostVusdOut += out;
        if (psm.reserveValue() < before) ghostSwapLostValue = true;
        calls++;
    }

    function sellVusd(uint256 seed, uint256 vusdIn) external {
        address a = _actor(seed);
        uint256 cap = psm.sellCapacityToday();
        uint256 byReserve = gem.balanceOf(address(psm)) * 1e12;
        uint256 max = cap < byReserve ? cap : byReserve;
        if (max < 2e12) return;
        vusdIn = bound(vusdIn, 2e12, max < 50_000e18 ? max : 50_000e18);
        (uint256 out,) = psm.previewSellVusd(vusdIn);
        if (out == 0) return;
        uint256 before = psm.reserveValue();
        vm.prank(a);
        psm.sellVusd(vusdIn, out, a);
        ghostVusdIn += vusdIn;
        ghostGemOut += out;
        if (psm.reserveValue() < before) ghostSwapLostValue = true;
        calls++;
    }

    function setFees(uint256 buyBps, uint256 sellBps) external {
        vm.prank(owner);
        psm.setFees(bound(buyBps, 0, 100), bound(sellBps, 0, 100));
    }

    function donate(uint256 amount, bool toVusd) external {
        if (toVusd) {
            amount = bound(amount, 1, 1_000e18);
            vusd.mint(address(psm), amount);
            ghostDonatedValue += amount;
        } else {
            amount = bound(amount, 1, 1_000e6);
            gem.mint(address(psm), amount);
            ghostDonatedValue += amount * 1e12;
        }
    }

    function skipTime(uint256 seconds_) external {
        vm.warp(block.timestamp + bound(seconds_, 1, 2 days));
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[bound(seed, 0, actors.length - 1)];
    }
}

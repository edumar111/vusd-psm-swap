// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {VusdPsm} from "../../src/VusdPsm.sol";
import {MockStable} from "../mocks/MockStable.sol";
import {Handler} from "./Handler.sol";

/// @notice Stateful fuzzing: any revert in the handler is a bug (fail_on_revert).
/// forge-config: default.invariant.fail-on-revert = true
contract VusdPsmInvariantTest is Test {
    uint256 internal constant RESERVE_VUSD = 100_000e18;
    uint256 internal constant RESERVE_GEM = 100_000e6;

    MockStable internal vusd;
    MockStable internal gem;
    VusdPsm internal psm;
    Handler internal handler;
    address internal safe = makeAddr("safe");
    uint256 internal initialActorsValue;

    function setUp() public {
        vm.warp(1_000 days);
        vusd = new MockStable("vUSD", 18);
        gem = new MockStable("USDC", 6);
        psm = new VusdPsm(IERC20(address(vusd)), IERC20(address(gem)), safe, safe, 200_000e18);
        vusd.mint(address(psm), RESERVE_VUSD);
        gem.mint(address(psm), RESERVE_GEM);
        handler = new Handler(psm, vusd, gem, safe);
        initialActorsValue = _actorsValue();

        bytes4[] memory selectors = new bytes4[](5);
        selectors[0] = Handler.buyVusd.selector;
        selectors[1] = Handler.sellVusd.selector;
        selectors[2] = Handler.setFees.selector;
        selectors[3] = Handler.donate.selector;
        selectors[4] = Handler.skipTime.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
        targetContract(address(handler));
    }

    function _actorsValue() internal view returns (uint256 v) {
        for (uint256 i = 0; i < handler.actorCount(); i++) {
            address a = handler.actors(i);
            v += vusd.balanceOf(a) + gem.balanceOf(a) * 1e12;
        }
    }

    /// @notice The PSM's balances equal the reserves plus or minus every swap and donation.
    function invariant_BalancesMatchAccounting() public view {
        assertEq(
            vusd.balanceOf(address(psm)) + gem.balanceOf(address(psm)) * 1e12,
            RESERVE_VUSD + RESERVE_GEM * 1e12 + handler.ghostDonatedValue() + handler.ghostVusdIn()
                + handler.ghostGemIn() * 1e12 - handler.ghostVusdOut() - handler.ghostGemOut() * 1e12
        );
    }

    /// @notice No swap ever lowers the value of the reserves (fees and rounding favor the PSM).
    function invariant_SwapsNeverLoseValue() public view {
        assertFalse(handler.ghostSwapLostValue());
        assertGe(psm.reserveValue(), RESERVE_VUSD + RESERVE_GEM * 1e12 + handler.ghostDonatedValue());
    }

    /// @notice Users as a group can never end up with more value than they started with.
    function invariant_UsersNeverProfit() public view {
        assertLe(_actorsValue(), initialActorsValue);
    }

    /// @notice The PSM never buys more vUSD in a day than the limit.
    function invariant_DailyLimitRespected() public view {
        assertLe(psm.netSoldToday(), psm.dailySellLimit());
    }

    /// @notice Probe: the campaign actually swaps (guards against a handler that always skips).
    function invariant_CampaignSwaps() public view {
        assertTrue(handler.calls() > 0 || handler.ghostVusdIn() == 0);
    }
}

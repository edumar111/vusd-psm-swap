// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title VusdPsm: vUSD Peg Stability Module
/// @notice Swaps vUSD and a reference stablecoin (USDC or USDT, the "gem") at exactly 1:1 minus a
/// small fee, from reserves of both tokens that the protocol treasury provides. Holding vUSD
/// close to $1 this way is what MakerDAO's PSM does for DAI.
/// @dev Design choices:
/// - Inventory model: vUSD can only be minted by CollateralVault, so the PSM cannot mint it like
///   MakerDAO's does. The treasury funds both reserves; every swap is atomic and users never
///   leave funds here, so the reserves belong to the protocol.
/// - Rounding always favors the PSM: fees round up, the gem amount paid out rounds down.
/// - Exposure limit: a daily cap on the NET vUSD the PSM buys (vUSD sold to it minus vUSD bought
///   from it), so a vUSD depeg elsewhere cannot drain the gem reserve in one go. Netting means
///   round trips cannot use up the limit and block other users.
/// - Each direction can be paused on its own: in a crisis, stop buying vUSD without blocking
///   people who want to buy it.
contract VusdPsm is Ownable2Step, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    uint256 public constant BPS = 10_000;
    /// @notice Fee cap for each direction: 1%.
    uint256 public constant MAX_FEE_BPS = 100;

    // Immutables use SCREAMING_CASE (Foundry's convention), which Slither flags.
    /// @notice vUSD (18 decimals).
    // slither-disable-next-line naming-convention
    IERC20 public immutable VUSD;
    /// @notice Reference stablecoin (USDC or USDT, 6 decimals on Arbitrum).
    // slither-disable-next-line naming-convention
    IERC20 public immutable GEM;
    /// @notice Multiplier from gem units to vUSD units (1e12 for a 6-decimal gem).
    // slither-disable-next-line naming-convention
    uint256 public immutable GEM_TO_VUSD;

    /// @notice Fee when buying vUSD with the gem, in basis points.
    uint16 public buyFeeBps;
    /// @notice Fee when selling vUSD for the gem, in basis points.
    uint16 public sellFeeBps;
    bool public buyPaused;
    bool public sellPaused;
    /// @notice May pause either direction (not unpause).
    address public guardian;

    /// @notice Max net vUSD the PSM buys (vUSD -> gem, minus gem -> vUSD) per UTC day.
    uint256 public dailySellLimit;
    /// @notice Net vUSD bought by the PSM so far in `currentDay` (never below zero).
    uint256 public netSoldToday;
    uint256 public currentDay;

    event VusdBought(address indexed caller, address indexed to, uint256 gemIn, uint256 vusdOut, uint256 fee);
    event VusdSold(address indexed caller, address indexed to, uint256 vusdIn, uint256 gemOut, uint256 fee);
    event FeesUpdated(uint256 buyFeeBps, uint256 sellFeeBps);
    event DailySellLimitUpdated(uint256 oldLimit, uint256 newLimit);
    event GuardianUpdated(address indexed oldGuardian, address indexed newGuardian);
    event BuyPausedSet(bool paused);
    event SellPausedSet(bool paused);
    event ReservesWithdrawn(address indexed token, address indexed to, uint256 amount);
    event TokenRecovered(address indexed token, address indexed to, uint256 amount);

    error ZeroAddress();
    error ZeroAmount();
    error InvalidFee();
    error InvalidGem();
    error DirectionPaused();
    error InsufficientReserve();
    error DailyLimitExceeded(uint256 available);
    error SlippageExceeded(uint256 out, uint256 minOut);
    error Unauthorized();
    error UseWithdrawReserves();
    error RenounceDisabled();

    /// @param vusd vUSD token
    /// @param gem Reference stablecoin; must have at most 18 decimals
    /// @param initialOwner Owner (the treasury Safe), set directly or via a two-step transfer
    /// @param initialGuardian Account that may pause in an emergency
    /// @param initialDailySellLimit Max vUSD bought per day, in vUSD units (18 decimals)
    constructor(IERC20 vusd, IERC20 gem, address initialOwner, address initialGuardian, uint256 initialDailySellLimit)
        Ownable(initialOwner)
    {
        if (address(vusd) == address(0) || address(gem) == address(0)) revert ZeroAddress();
        if (address(vusd) == address(gem)) revert InvalidGem();
        uint8 gemDecimals = IERC20Metadata(address(gem)).decimals();
        if (gemDecimals > 18) revert InvalidGem();
        VUSD = vusd;
        GEM = gem;
        GEM_TO_VUSD = 10 ** (18 - gemDecimals);
        _setGuardian(initialGuardian);
        _setDailySellLimit(initialDailySellLimit);
    }

    // ---------------------------------------------------------------------
    // Swaps
    // ---------------------------------------------------------------------

    /// @notice Pays `gemIn` of the gem and receives the same value in vUSD, minus the buy fee.
    /// @param minVusdOut Reverts if less would be received (protects against fee changes).
    function buyVusd(uint256 gemIn, uint256 minVusdOut, address to) external nonReentrant returns (uint256 vusdOut) {
        if (buyPaused) revert DirectionPaused();
        if (to == address(0)) revert ZeroAddress();
        uint256 fee;
        (vusdOut, fee) = previewBuyVusd(gemIn);
        if (vusdOut == 0) revert ZeroAmount();
        if (vusdOut < minVusdOut) revert SlippageExceeded(vusdOut, minVusdOut);
        if (VUSD.balanceOf(address(this)) < vusdOut) revert InsufficientReserve();

        // Selling vUSD out of the PSM frees daily capacity (floored at zero).
        uint256 sold = _netSoldToday();
        currentDay = block.timestamp / 1 days;
        // forge-lint: disable-next-line(block-timestamp)
        netSoldToday = sold > vusdOut ? sold - vusdOut : 0;

        emit VusdBought(msg.sender, to, gemIn, vusdOut, fee);
        GEM.safeTransferFrom(msg.sender, address(this), gemIn);
        VUSD.safeTransfer(to, vusdOut);
    }

    /// @notice Pays `vusdIn` vUSD and receives the same value in the gem, minus the sell fee.
    /// @param minGemOut Reverts if less would be received (protects against fee changes).
    function sellVusd(uint256 vusdIn, uint256 minGemOut, address to) external nonReentrant returns (uint256 gemOut) {
        if (sellPaused) revert DirectionPaused();
        if (to == address(0)) revert ZeroAddress();
        uint256 fee;
        (gemOut, fee) = previewSellVusd(vusdIn);
        if (gemOut == 0) revert ZeroAmount();
        if (gemOut < minGemOut) revert SlippageExceeded(gemOut, minGemOut);
        if (GEM.balanceOf(address(this)) < gemOut) revert InsufficientReserve();

        uint256 sold = _netSoldToday();
        // `sold` depends on the day bucket; see _netSoldToday().
        // forge-lint: disable-next-line(block-timestamp)
        if (sold + vusdIn > dailySellLimit) revert DailyLimitExceeded(_remaining(sold));
        currentDay = block.timestamp / 1 days;
        netSoldToday = sold + vusdIn;

        emit VusdSold(msg.sender, to, vusdIn, gemOut, fee);
        VUSD.safeTransferFrom(msg.sender, address(this), vusdIn);
        GEM.safeTransfer(to, gemOut);
    }

    /// @notice vUSD received for `gemIn`, and the fee kept (in vUSD). Ignores reserves and pauses.
    function previewBuyVusd(uint256 gemIn) public view returns (uint256 vusdOut, uint256 fee) {
        uint256 gross = gemIn * GEM_TO_VUSD;
        fee = Math.mulDiv(gross, buyFeeBps, BPS, Math.Rounding.Ceil);
        vusdOut = gross - fee;
    }

    /// @notice Gem received for `vusdIn`, and the fee kept (in vUSD, including the sub-unit
    /// remainder that the gem's fewer decimals cannot pay out). Ignores reserves, pauses and limits.
    function previewSellVusd(uint256 vusdIn) public view returns (uint256 gemOut, uint256 fee) {
        uint256 bpsFee = Math.mulDiv(vusdIn, sellFeeBps, BPS, Math.Rounding.Ceil);
        gemOut = (vusdIn - bpsFee) / GEM_TO_VUSD;
        // Dividing first is the point: what the gem's fewer decimals cannot pay stays as fee.
        // slither-disable-start divide-before-multiply
        // forge-lint: disable-next-line(divide-before-multiply)
        fee = vusdIn - gemOut * GEM_TO_VUSD;
        // slither-disable-end divide-before-multiply
    }

    /// @notice Net vUSD the PSM can still buy today.
    function sellCapacityToday() external view returns (uint256) {
        return _remaining(_netSoldToday());
    }

    /// @notice Reserves valued in vUSD units: vUSD balance + gem balance scaled to 18 decimals.
    function reserveValue() external view returns (uint256) {
        return VUSD.balanceOf(address(this)) + GEM.balanceOf(address(this)) * GEM_TO_VUSD;
    }

    // ---------------------------------------------------------------------
    // Admin
    // ---------------------------------------------------------------------

    function setFees(uint256 newBuyFeeBps, uint256 newSellFeeBps) external onlyOwner {
        if (newBuyFeeBps > MAX_FEE_BPS || newSellFeeBps > MAX_FEE_BPS) revert InvalidFee();
        // Both fit in uint16: they are at most MAX_FEE_BPS.
        // forge-lint: disable-next-line(unsafe-typecast)
        buyFeeBps = uint16(newBuyFeeBps);
        // forge-lint: disable-next-line(unsafe-typecast)
        sellFeeBps = uint16(newSellFeeBps);
        emit FeesUpdated(newBuyFeeBps, newSellFeeBps);
    }

    function setDailySellLimit(uint256 newLimit) external onlyOwner {
        _setDailySellLimit(newLimit);
    }

    function setGuardian(address newGuardian) external onlyOwner {
        _setGuardian(newGuardian);
    }

    /// @notice Owner or guardian may pause; only the owner may unpause.
    function setBuyPaused(bool paused) external {
        _checkPauser(paused);
        buyPaused = paused;
        emit BuyPausedSet(paused);
    }

    function setSellPaused(bool paused) external {
        _checkPauser(paused);
        sellPaused = paused;
        emit SellPausedSet(paused);
    }

    /// @notice Moves reserves (vUSD or the gem) out, e.g. back to the treasury. The reserves are
    /// the protocol's own capital: users never leave funds in the PSM between transactions.
    /// To fund the reserves, transfer the tokens to this contract.
    function withdrawReserves(IERC20 token, address to, uint256 amount) external onlyOwner {
        if (token != VUSD && token != GEM) revert InvalidGem();
        if (to == address(0)) revert ZeroAddress();
        emit ReservesWithdrawn(address(token), to, amount);
        token.safeTransfer(to, amount);
    }

    /// @notice Sends any other token sent here by mistake to `to`.
    function recoverToken(IERC20 token, address to, uint256 amount) external onlyOwner {
        if (token == VUSD || token == GEM) revert UseWithdrawReserves();
        if (to == address(0)) revert ZeroAddress();
        emit TokenRecovered(address(token), to, amount);
        token.safeTransfer(to, amount);
    }

    /// @notice Disabled: without an owner, the reserves could never be managed again.
    function renounceOwnership() public view override onlyOwner {
        revert RenounceDisabled();
    }

    function _checkPauser(bool pausing) private view {
        bool isOwner = msg.sender == owner();
        bool guardianPausing = pausing && msg.sender == guardian;
        if (!isOwner && !guardianPausing) revert Unauthorized();
    }

    /// @dev Net vUSD bought today; the counter resets when a new UTC day starts.
    function _netSoldToday() private view returns (uint256) {
        // Daily buckets: a few seconds of timestamp drift only shifts a limit window slightly.
        // slither-disable-start incorrect-equality
        // forge-lint: disable-next-line(block-timestamp)
        return block.timestamp / 1 days == currentDay ? netSoldToday : 0;
        // slither-disable-end incorrect-equality
    }

    function _remaining(uint256 sold) private view returns (uint256) {
        return dailySellLimit > sold ? dailySellLimit - sold : 0;
    }

    function _setGuardian(address newGuardian) private {
        address oldGuardian = guardian;
        guardian = newGuardian;
        emit GuardianUpdated(oldGuardian, newGuardian);
    }

    function _setDailySellLimit(uint256 newLimit) private {
        uint256 oldLimit = dailySellLimit;
        dailySellLimit = newLimit;
        emit DailySellLimitUpdated(oldLimit, newLimit);
    }
}

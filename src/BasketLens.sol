// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {BasketVault} from "./BasketVault.sol";

interface AggregatorV3Interface {
    function decimals() external view returns (uint8);

    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound);
}

/// @title BasketLens
/// @notice Read-only pricing for the app: NAV of a basket and the conversion from % weights to the
///         fixed `units` a basket is pressed with. Mint and redeem never read these prices.
/// @dev    Robinhood Chain publishes one Chainlink feed per Stock Token; its price includes a dividend
///         multiplier, so NAV follows total return. Stock feeds may not update while markets are shut,
///         so each feed has its own `maxAge` (allow for weekends).
contract BasketLens is Ownable2Step {
    struct FeedConfig {
        AggregatorV3Interface feed;
        uint32 maxAge;
    }

    uint256 public constant BPS = 10_000;
    uint256 public constant SEQUENCER_GRACE_PERIOD = 1 hours;

    BasketVault public immutable vault;
    mapping(address => FeedConfig) public feedOf;
    /// @notice Optional Chainlink L2 sequencer uptime feed. Zero address disables the check.
    AggregatorV3Interface public sequencerUptimeFeed;

    event FeedSet(address indexed asset, address indexed feed, uint32 maxAge);
    event SequencerUptimeFeedSet(address indexed feed);

    error ZeroAddress();
    error InvalidMaxAge();
    error FeedNotSet(address asset);
    error InvalidPrice(address asset, int256 answer);
    error StalePrice(address asset, uint256 updatedAt);
    error SequencerDown();
    error LengthMismatch();
    error InvalidWeights();
    error ZeroUnits(address asset);
    error RenounceDisabled();

    constructor(BasketVault vault_, address initialOwner) Ownable(initialOwner) {
        if (address(vault_) == address(0)) revert ZeroAddress();
        vault = vault_;
    }

    // ---------------------------------------------------------------- prices

    /// @notice USD price of one whole `asset` token, with 18 decimals.
    function priceUSD(address asset) public view returns (uint256) {
        _checkSequencer();
        FeedConfig memory cfg = feedOf[asset];
        if (address(cfg.feed) == address(0)) revert FeedNotSet(asset);
        (, int256 answer,, uint256 updatedAt,) = cfg.feed.latestRoundData();
        if (answer <= 0) revert InvalidPrice(asset, answer);
        // Staleness is measured in hours or days, so validator timestamp drift does not matter here.
        // forge-lint: disable-next-line(block-timestamp)
        if (updatedAt == 0 || (block.timestamp > updatedAt && block.timestamp - updatedAt > cfg.maxAge)) {
            revert StalePrice(asset, updatedAt);
        }
        uint8 d = cfg.feed.decimals();
        // casting to 'uint256' is safe because answer > 0 was checked above
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 p = uint256(answer);
        return d <= 18 ? p * 10 ** (18 - d) : p / 10 ** (d - 18);
    }

    /// @notice USD value (18 decimals) behind one whole share of `basketId`.
    function navUSD(uint256 basketId) public view returns (uint256 nav) {
        (address[] memory assets, uint256[] memory units) = vault.basketAssets(basketId);
        for (uint256 i; i < assets.length; ++i) {
            nav += _value(assets[i], units[i]);
        }
    }

    /// @notice Current weight of each asset in `basketId`, in basis points of its NAV.
    function weightsBps(uint256 basketId) external view returns (uint256[] memory weights) {
        (address[] memory assets, uint256[] memory units) = vault.basketAssets(basketId);
        uint256 n = assets.length;
        uint256[] memory values = new uint256[](n);
        uint256 nav;
        for (uint256 i; i < n; ++i) {
            values[i] = _value(assets[i], units[i]);
            nav += values[i];
        }
        weights = new uint256[](n);
        for (uint256 i; i < n; ++i) {
            weights[i] = Math.mulDiv(values[i], BPS, nav);
        }
    }

    /// @notice Turn % weights into the `units` to press a basket with, so one share is worth
    ///         `navPerShareUSD` (18 decimals; the app starts baskets at 10e18, i.e. $10) at current prices.
    /// @param weights Basis points per asset, each above zero, summing to 10 000.
    function unitsForWeights(address[] calldata assets, uint256[] calldata weights, uint256 navPerShareUSD)
        external
        view
        returns (uint256[] memory units)
    {
        uint256 n = assets.length;
        if (n == 0 || weights.length != n) revert LengthMismatch();
        units = new uint256[](n);
        uint256 sum;
        for (uint256 i; i < n; ++i) {
            uint256 w = weights[i];
            if (w == 0) revert InvalidWeights();
            sum += w;
            uint256 valueUSD = Math.mulDiv(navPerShareUSD, w, BPS);
            units[i] = Math.mulDiv(valueUSD, 10 ** IERC20Metadata(assets[i]).decimals(), priceUSD(assets[i]));
            if (units[i] == 0) revert ZeroUnits(assets[i]);
        }
        if (sum != BPS) revert InvalidWeights();
    }

    // ---------------------------------------------------------------- admin

    /// @param feed Chainlink aggregator for `asset`; zero address removes it.
    /// @param maxAge Seconds a price may age before it counts as stale.
    function setFeed(address asset, address feed, uint32 maxAge) external onlyOwner {
        if (asset == address(0)) revert ZeroAddress();
        if (feed != address(0) && maxAge == 0) revert InvalidMaxAge();
        feedOf[asset] = FeedConfig(AggregatorV3Interface(feed), maxAge);
        emit FeedSet(asset, feed, maxAge);
    }

    function setSequencerUptimeFeed(address feed) external onlyOwner {
        sequencerUptimeFeed = AggregatorV3Interface(feed);
        emit SequencerUptimeFeedSet(feed);
    }

    function renounceOwnership() public view override onlyOwner {
        revert RenounceDisabled();
    }

    // ---------------------------------------------------------------- internal

    function _value(address asset, uint256 amount) internal view returns (uint256) {
        return Math.mulDiv(amount, priceUSD(asset), 10 ** IERC20Metadata(asset).decimals());
    }

    /// @dev Chainlink's L2 pattern: answer 0 means up; wait a grace period after it comes back.
    function _checkSequencer() internal view {
        AggregatorV3Interface f = sequencerUptimeFeed;
        if (address(f) == address(0)) return;
        (, int256 answer, uint256 startedAt,,) = f.latestRoundData();
        // forge-lint: disable-next-line(block-timestamp)
        if (answer != 0 || startedAt == 0 || block.timestamp <= startedAt + SEQUENCER_GRACE_PERIOD) {
            revert SequencerDown();
        }
    }
}

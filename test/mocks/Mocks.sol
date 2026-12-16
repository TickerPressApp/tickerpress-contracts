// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// Plain mintable token standing in for a stock token or USDG.
contract MockERC20 is ERC20 {
    uint8 private immutable _decimals;

    constructor(string memory name_, string memory symbol_, uint8 decimals_) ERC20(name_, symbol_) {
        _decimals = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return _decimals;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// Burns 1% of every transfer, to check the vault refuses fee-on-transfer assets.
contract MockFeeOnTransferToken is MockERC20 {
    constructor() MockERC20("Fee Token", "FEE", 18) {}

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            uint256 fee = value / 100;
            super._update(from, address(0), fee);
            super._update(from, to, value - fee);
        } else {
            super._update(from, to, value);
        }
    }
}

/// Simulates a stock token that only moves to approved wallets and can block a recipient.
contract MockRestrictedToken is MockERC20 {
    error Restricted(address to);

    bool public whitelistOnly;
    mapping(address => bool) public approved;
    mapping(address => bool) public blocked;

    constructor() MockERC20("Restricted Stock", "RSTK", 18) {}

    function setWhitelistOnly(bool on) external {
        whitelistOnly = on;
    }

    function setApproved(address who, bool on) external {
        approved[who] = on;
    }

    function setBlocked(address who, bool on) external {
        blocked[who] = on;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (to != address(0) && (blocked[to] || (whitelistOnly && !approved[to]))) revert Restricted(to);
        super._update(from, to, value);
    }
}

/// Chainlink AggregatorV3 stand-in.
contract MockAggregator {
    uint8 public decimals;
    int256 public answer;
    uint256 public startedAt;
    uint256 public updatedAt;

    constructor(uint8 decimals_, int256 answer_) {
        decimals = decimals_;
        answer = answer_;
        startedAt = block.timestamp;
        updatedAt = block.timestamp;
    }

    function set(int256 answer_, uint256 updatedAt_) external {
        answer = answer_;
        updatedAt = updatedAt_;
    }

    function setStartedAt(uint256 startedAt_) external {
        startedAt = startedAt_;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, answer, startedAt, updatedAt, 1);
    }
}

/// Toy DEX with fixed rates and unlimited liquidity (mints the output token).
contract MockDex {
    using SafeERC20 for IERC20;

    /// tokenIn => tokenOut => amountOut per 1e18 amountIn (raw units)
    mapping(address => mapping(address => uint256)) public rate;

    function setRate(address tokenIn, address tokenOut, uint256 rate_) external {
        rate[tokenIn][tokenOut] = rate_;
    }

    function swapExactIn(address tokenIn, address tokenOut, uint256 amountIn, uint256 minOut, address to)
        external
        returns (uint256 amountOut)
    {
        amountOut = Math.mulDiv(amountIn, rate[tokenIn][tokenOut], 1e18);
        require(amountOut >= minOut, "MockDex: slippage");
        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
        MockERC20(tokenOut).mint(to, amountOut);
    }

    function swapExactOut(address tokenIn, address tokenOut, uint256 amountOut, uint256 maxIn, address to)
        external
        returns (uint256 amountIn)
    {
        amountIn = Math.mulDiv(amountOut, 1e18, rate[tokenIn][tokenOut], Math.Rounding.Ceil);
        require(amountIn <= maxIn, "MockDex: slippage");
        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
        MockERC20(tokenOut).mint(to, amountOut);
    }
}

/// Fee recipient that refuses ETH, to check the press fee transfer failure path.
contract RejectEth {
    receive() external payable {
        revert("no eth");
    }
}

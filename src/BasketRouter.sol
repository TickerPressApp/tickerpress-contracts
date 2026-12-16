// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {BasketVault} from "./BasketVault.sol";

/// @title BasketRouter
/// @notice Mint a basket with one token (for example USDG) or redeem a basket into one token.
///         The caller supplies the swap calls, built off-chain from DEX quotes; the router only runs
///         them against owner-approved DEX routers, then mints or redeems through the vault in kind.
/// @dev    The router keeps no balance between transactions: every leftover is sent back in the same
///         call. Never allow-list a token contract as a target.
contract BasketRouter is Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;

    struct Swap {
        address target; // allow-listed DEX router
        address tokenIn; // token the router approves to `target` for this call
        uint256 amountIn; // exact approval; reset to zero after the call
        bytes data; // calldata for `target`; outputs must be sent to this router
    }

    BasketVault public immutable vault;
    mapping(address => bool) public isTargetAllowed;

    event TargetAllowed(address indexed target, bool allowed);
    event MintedWithToken(
        uint256 indexed basketId,
        address indexed caller,
        address indexed to,
        address inputToken,
        uint256 spent,
        uint256 sharesOut
    );
    event RedeemedToToken(
        uint256 indexed basketId,
        address indexed caller,
        address indexed to,
        address outputToken,
        uint256 shares,
        uint256 amountOut
    );

    error ZeroAddress();
    error InvalidTarget(address target);
    error TargetNotAllowed(address target);
    error ForbiddenCall(address target);
    error SwapFailed(uint256 index, bytes reason);
    error InsufficientOutput(uint256 amountOut, uint256 minOut);
    error RedeemTransferDeferred(address asset);
    error RenounceDisabled();

    constructor(BasketVault vault_, address initialOwner) Ownable(initialOwner) {
        if (address(vault_) == address(0)) revert ZeroAddress();
        vault = vault_;
    }

    // ---------------------------------------------------------------- user

    /// @notice Pull `maxIn` of `inputToken`, run `swaps` to buy the stock tokens behind `shares`, mint
    ///         `shares` to `to` (minus fees), and refund every leftover to the caller.
    function mintWithToken(
        uint256 basketId,
        uint256 shares,
        IERC20 inputToken,
        uint256 maxIn,
        Swap[] calldata swaps,
        address to
    ) external nonReentrant returns (uint256 sharesOut, uint256 spent) {
        if (to == address(0)) revert ZeroAddress();
        inputToken.safeTransferFrom(msg.sender, address(this), maxIn);
        _runSwaps(swaps, address(inputToken));

        (address[] memory assets,) = vault.basketAssets(basketId);
        (uint256[] memory amountsIn,,,) = vault.previewMint(basketId, shares);
        uint256 n = assets.length;
        for (uint256 i; i < n; ++i) {
            IERC20(assets[i]).forceApprove(address(vault), amountsIn[i]);
        }
        sharesOut = vault.mint(basketId, shares, to);
        // Refund the input first so `spent` stays right even when the input is one of the assets.
        uint256 refund = _sweep(address(inputToken), msg.sender);
        spent = maxIn > refund ? maxIn - refund : 0;
        for (uint256 i; i < n; ++i) {
            IERC20(assets[i]).forceApprove(address(vault), 0);
            _sweep(assets[i], msg.sender);
        }

        emit MintedWithToken(basketId, msg.sender, to, address(inputToken), spent, sharesOut);
    }

    /// @notice Pull `shares`, redeem them in kind, run `swaps` to sell the stock tokens into
    ///         `outputToken`, and send at least `minOut` of it plus any unsold stock tokens to `to`.
    function redeemToToken(
        uint256 basketId,
        uint256 shares,
        IERC20 outputToken,
        uint256 minOut,
        Swap[] calldata swaps,
        address to
    ) external nonReentrant returns (uint256 amountOut) {
        if (to == address(0)) revert ZeroAddress();
        address shareToken = vault.basketToken(basketId);
        IERC20(shareToken).safeTransferFrom(msg.sender, address(this), shares);
        vault.redeem(basketId, shares, address(this));

        (address[] memory assets,) = vault.basketAssets(basketId);
        uint256 n = assets.length;
        for (uint256 i; i < n; ++i) {
            if (vault.owed(address(this), assets[i]) != 0) revert RedeemTransferDeferred(assets[i]);
        }

        _runSwaps(swaps, address(outputToken));

        amountOut = outputToken.balanceOf(address(this));
        if (amountOut < minOut) revert InsufficientOutput(amountOut, minOut);
        if (amountOut != 0) outputToken.safeTransfer(to, amountOut);
        for (uint256 i; i < n; ++i) {
            _sweep(assets[i], to);
        }

        emit RedeemedToToken(basketId, msg.sender, to, address(outputToken), shares, amountOut);
    }

    // ---------------------------------------------------------------- admin

    /// @notice Allow or remove a DEX router as a swap target. Token contracts, the vault, basket
    ///         tokens and allow-listed stock tokens are refused.
    function setTargetAllowed(address target, bool allowed) external onlyOwner {
        if (allowed) _checkTarget(target);
        isTargetAllowed[target] = allowed;
        emit TargetAllowed(target, allowed);
    }

    /// @dev Renouncing would freeze the target list.
    function renounceOwnership() public view override onlyOwner {
        revert RenounceDisabled();
    }

    // ---------------------------------------------------------------- internal

    function _runSwaps(Swap[] calldata swaps, address userToken) internal {
        uint256 count = swaps.length;
        for (uint256 i; i < count; ++i) {
            Swap calldata s = swaps[i];
            address target = s.target;
            if (!isTargetAllowed[target]) revert TargetNotAllowed(target);
            // Checked again per call: an asset may have been allow-listed after the target was.
            _checkTarget(target);
            // Users approve this router for `userToken`; a call to that token could spend their allowance.
            if (target == userToken || target == s.tokenIn) revert ForbiddenCall(target);
            if (s.data.length >= 4 && bytes4(s.data[:4]) == IERC20.transferFrom.selector) revert ForbiddenCall(target);

            if (s.amountIn != 0) IERC20(s.tokenIn).forceApprove(target, s.amountIn);
            (bool ok, bytes memory reason) = target.call(s.data);
            if (!ok) revert SwapFailed(i, reason);
            if (s.amountIn != 0) IERC20(s.tokenIn).forceApprove(target, 0);
        }
    }

    function _checkTarget(address target) internal view {
        if (
            target == address(0) || target == address(this) || target == address(vault) || target.code.length == 0
                || vault.isAssetAllowed(target) || vault.isBasketToken(target)
        ) revert InvalidTarget(target);
    }

    function _sweep(address token, address to) internal returns (uint256 balance) {
        balance = IERC20(token).balanceOf(address(this));
        if (balance != 0) IERC20(token).safeTransfer(to, balance);
    }
}

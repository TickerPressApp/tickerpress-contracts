// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @title BasketToken
/// @notice ERC-20 share of one Tickerpress basket. Only the vault that deployed it can mint, burn
///         or move shares on a holder's behalf (to collect redeem fees). 18 decimals.
contract BasketToken is ERC20 {
    error OnlyVault();

    /// @notice The BasketVault that holds this basket's stock tokens.
    address public immutable vault;
    /// @notice Index of this basket inside the vault.
    uint256 public immutable basketId;

    constructor(string memory name_, string memory symbol_, uint256 basketId_) ERC20(name_, symbol_) {
        vault = msg.sender;
        basketId = basketId_;
    }

    modifier onlyVault() {
        if (msg.sender != vault) revert OnlyVault();
        _;
    }

    function mint(address to, uint256 amount) external onlyVault {
        _mint(to, amount);
    }

    function burn(address from, uint256 amount) external onlyVault {
        _burn(from, amount);
    }

    /// @dev Used by the vault to move the redeem fee from the redeemer to the fee receivers.
    function vaultTransfer(address from, address to, uint256 amount) external onlyVault {
        _transfer(from, to, amount);
    }
}

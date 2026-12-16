// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {BasketVault} from "../src/BasketVault.sol";
import {BasketToken} from "../src/BasketToken.sol";
import {MockERC20} from "./mocks/Mocks.sol";

abstract contract BaseTest is Test {
    BasketVault internal vault;
    MockERC20 internal nvda; // 18 decimals
    MockERC20 internal tsla; // 18 decimals
    MockERC20 internal uber; // 6 decimals, to exercise mixed decimals
    MockERC20 internal usdg; // 6 decimals, the quote token

    address internal owner = makeAddr("owner");
    address internal treasury = makeAddr("treasury");
    address internal creator = makeAddr("creator");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    uint256 internal constant PRESS_FEE = 0.001 ether;

    function setUp() public virtual {
        nvda = new MockERC20("Nvidia Stock Token", "NVDA", 18);
        tsla = new MockERC20("Tesla Stock Token", "TSLA", 18);
        uber = new MockERC20("Uber Stock Token", "UBER", 6);
        usdg = new MockERC20("Global Dollar", "USDG", 6);

        vault = new BasketVault(owner, treasury);
        vm.startPrank(owner);
        vault.setAssetAllowed(address(nvda), true);
        vault.setAssetAllowed(address(tsla), true);
        vault.setAssetAllowed(address(uber), true);
        vm.stopPrank();

        vm.deal(creator, 10 ether);
        vm.deal(alice, 10 ether);
    }

    function _assets3() internal view returns (address[] memory a) {
        a = new address[](3);
        a[0] = address(nvda);
        a[1] = address(tsla);
        a[2] = address(uber);
    }

    /// One whole share holds 0.02 NVDA, 0.01 TSLA and 0.035 UBER.
    function _units3() internal pure returns (uint256[] memory u) {
        u = new uint256[](3);
        u[0] = 0.02e18;
        u[1] = 0.01e18;
        u[2] = 0.035e6;
    }

    function _create(uint256 creatorFeeBps) internal returns (uint256 id, BasketToken token) {
        vm.prank(creator);
        (uint256 basketId, address t) =
            vault.createBasket{value: PRESS_FEE}("Robotaxi Basket", "robotx", _assets3(), _units3(), creatorFeeBps);
        return (basketId, BasketToken(t));
    }

    function _create(string memory symbol, address[] memory assets, uint256[] memory units, uint256 creatorFeeBps)
        internal
        returns (uint256 id, BasketToken token)
    {
        vm.prank(creator);
        (uint256 basketId, address t) =
            vault.createBasket{value: PRESS_FEE}("Test Basket", symbol, assets, units, creatorFeeBps);
        return (basketId, BasketToken(t));
    }

    /// Give `who` exactly the stock tokens needed for `shares` and approve the vault for them.
    function _fund(address who, uint256 id, uint256 shares) internal returns (uint256[] memory amounts) {
        (amounts,,,) = vault.previewMint(id, shares);
        (address[] memory assets,) = vault.basketAssets(id);
        for (uint256 i; i < assets.length; ++i) {
            MockERC20(assets[i]).mint(who, amounts[i]);
            vm.prank(who);
            IERC20(assets[i]).approve(address(vault), amounts[i]);
        }
    }

    function _mint(address who, uint256 id, uint256 shares) internal returns (uint256 sharesOut) {
        _fund(who, id, shares);
        vm.prank(who);
        sharesOut = vault.mint(id, shares, who);
    }

    function _pair(address a, address b) internal pure returns (address[] memory arr) {
        arr = new address[](2);
        arr[0] = a;
        arr[1] = b;
    }

    function _two(uint256 a, uint256 b) internal pure returns (uint256[] memory arr) {
        arr = new uint256[](2);
        arr[0] = a;
        arr[1] = b;
    }
}

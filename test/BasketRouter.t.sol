// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {BasketRouter} from "../src/BasketRouter.sol";
import {BasketToken} from "../src/BasketToken.sol";
import {BaseTest} from "./Base.t.sol";
import {MockDex, MockERC20, MockRestrictedToken} from "./mocks/Mocks.sol";

contract BasketRouterTest is BaseTest {
    BasketRouter internal router;
    MockDex internal dex;
    uint256 internal id;
    BasketToken internal share;

    // USD prices used by the toy DEX: NVDA $200, TSLA $400, UBER $100, USDG $1.
    function setUp() public override {
        super.setUp();
        router = new BasketRouter(vault, owner);
        dex = new MockDex();
        vm.prank(owner);
        router.setTargetAllowed(address(dex), true);

        _quote(address(nvda), 18, 200);
        _quote(address(tsla), 18, 400);
        _quote(address(uber), 6, 100);

        (id, share) = _create(30);
    }

    /// Set both directions between USDG and `stock` at `priceUSD`.
    function _quote(address stock, uint8 decimals, uint256 priceUSD) internal {
        dex.setRate(address(usdg), stock, Math.mulDiv(1e18, 10 ** decimals, priceUSD * 1e6));
        dex.setRate(stock, address(usdg), Math.mulDiv(1e18, priceUSD * 1e6, 10 ** decimals));
    }

    /// Exact-output buys of every asset needed to mint `shares`.
    function _buySwaps(uint256 shares) internal view returns (BasketRouter.Swap[] memory swaps, uint256 cost) {
        (uint256[] memory amounts,,,) = vault.previewMint(id, shares);
        (address[] memory assets,) = vault.basketAssets(id);
        swaps = new BasketRouter.Swap[](assets.length);
        for (uint256 i; i < assets.length; ++i) {
            uint256 maxIn = Math.mulDiv(amounts[i], 1e18, dex.rate(address(usdg), assets[i]), Math.Rounding.Ceil);
            cost += maxIn;
            swaps[i] = BasketRouter.Swap({
                target: address(dex),
                tokenIn: address(usdg),
                amountIn: maxIn,
                data: abi.encodeCall(
                    MockDex.swapExactOut, (address(usdg), assets[i], amounts[i], maxIn, address(router))
                )
            });
        }
    }

    /// Exact-input sells of the redeemed assets; `keep` wei of the first asset is left unsold.
    function _sellSwaps(uint256 shares, uint256 keep) internal view returns (BasketRouter.Swap[] memory swaps) {
        (uint256[] memory amounts,,) = vault.previewRedeem(id, shares);
        (address[] memory assets,) = vault.basketAssets(id);
        swaps = new BasketRouter.Swap[](assets.length);
        for (uint256 i; i < assets.length; ++i) {
            uint256 amount = i == 0 ? amounts[i] - keep : amounts[i];
            swaps[i] = BasketRouter.Swap({
                target: address(dex),
                tokenIn: assets[i],
                amountIn: amount,
                data: abi.encodeCall(MockDex.swapExactIn, (assets[i], address(usdg), amount, 0, address(router)))
            });
        }
    }

    function _assertRouterEmpty() internal view {
        assertEq(usdg.balanceOf(address(router)), 0);
        assertEq(nvda.balanceOf(address(router)), 0);
        assertEq(tsla.balanceOf(address(router)), 0);
        assertEq(uber.balanceOf(address(router)), 0);
        assertEq(share.balanceOf(address(router)), 0);
        assertEq(usdg.allowance(address(router), address(dex)), 0);
        assertEq(nvda.allowance(address(router), address(vault)), 0);
        assertEq(nvda.allowance(address(router), address(dex)), 0);
    }

    function _mintWithUsdg(address who, uint256 shares, uint256 maxIn) internal returns (uint256 out, uint256 spent) {
        (BasketRouter.Swap[] memory swaps,) = _buySwaps(shares);
        usdg.mint(who, maxIn);
        vm.startPrank(who);
        usdg.approve(address(router), maxIn);
        (out, spent) = router.mintWithToken(id, shares, usdg, maxIn, swaps, who);
        vm.stopPrank();
    }

    // ------------------------------------------------------------ mint

    function test_mintWithToken_buysMintsAndRefunds() public {
        (, uint256 cost) = _buySwaps(100e18);
        assertEq(cost, 1150e6); // 2 NVDA + 1 TSLA + 3.5 UBER

        (uint256 out, uint256 spent) = _mintWithUsdg(alice, 100e18, 1200e6);

        assertEq(out, 99.6e18);
        assertEq(spent, 1150e6);
        assertEq(share.balanceOf(alice), 99.6e18);
        assertEq(share.balanceOf(creator), 0.3e18);
        assertEq(usdg.balanceOf(alice), 50e6); // refund
        assertEq(vault.holdings(id, address(nvda)), 2e18);
        _assertRouterEmpty();
    }

    function test_mintWithToken_refundsExtraAssetsBought() public {
        (BasketRouter.Swap[] memory swaps,) = _buySwaps(10e18);
        // Overbuy NVDA by 1e15 in an extra swap.
        BasketRouter.Swap[] memory more = new BasketRouter.Swap[](swaps.length + 1);
        for (uint256 i; i < swaps.length; ++i) {
            more[i] = swaps[i];
        }
        more[swaps.length] = BasketRouter.Swap({
            target: address(dex),
            tokenIn: address(usdg),
            amountIn: 1e6,
            data: abi.encodeCall(MockDex.swapExactOut, (address(usdg), address(nvda), 1e15, 1e6, address(router)))
        });
        usdg.mint(alice, 200e6);
        vm.startPrank(alice);
        usdg.approve(address(router), 200e6);
        router.mintWithToken(id, 10e18, usdg, 200e6, more, alice);
        vm.stopPrank();

        assertEq(nvda.balanceOf(alice), 1e15);
        _assertRouterEmpty();
    }

    function test_mintWithToken_revertsWhenSwapsBuyTooLittle() public {
        (BasketRouter.Swap[] memory swaps,) = _buySwaps(100e18);
        BasketRouter.Swap[] memory someSwaps = new BasketRouter.Swap[](2);
        someSwaps[0] = swaps[0];
        someSwaps[1] = swaps[1]; // no UBER bought
        usdg.mint(alice, 1200e6);
        vm.startPrank(alice);
        usdg.approve(address(router), 1200e6);
        vm.expectRevert();
        router.mintWithToken(id, 100e18, usdg, 1200e6, someSwaps, alice);
        vm.stopPrank();
    }

    function test_mintWithToken_bubblesSwapFailure() public {
        (BasketRouter.Swap[] memory swaps,) = _buySwaps(100e18);
        // Cap NVDA input below the price so the DEX reverts.
        swaps[0].data = abi.encodeCall(MockDex.swapExactOut, (address(usdg), address(nvda), 2e18, 1e6, address(router)));
        usdg.mint(alice, 1200e6);
        vm.startPrank(alice);
        usdg.approve(address(router), 1200e6);
        vm.expectRevert(
            abi.encodeWithSelector(
                BasketRouter.SwapFailed.selector, 0, abi.encodeWithSignature("Error(string)", "MockDex: slippage")
            )
        );
        router.mintWithToken(id, 100e18, usdg, 1200e6, swaps, alice);
        vm.stopPrank();
    }

    // ------------------------------------------------------------ redeem

    function test_redeemToToken_sellsAndSendsOutput() public {
        _mintWithUsdg(alice, 100e18, 1200e6);
        uint256 usdgBefore = usdg.balanceOf(alice);
        BasketRouter.Swap[] memory swaps = _sellSwaps(50e18, 0);

        vm.startPrank(alice);
        share.approve(address(router), 50e18);
        uint256 out = router.redeemToToken(id, 50e18, usdg, 570e6, swaps, alice);
        vm.stopPrank();

        // 49.8 shares burned after 0.4% fees, each worth $11.50 at the DEX prices.
        assertEq(out, 572.7e6);
        assertEq(usdg.balanceOf(alice), usdgBefore + 572.7e6);
        assertEq(share.balanceOf(alice), 49.6e18);
        _assertRouterEmpty();
    }

    function test_redeemToToken_returnsUnsoldDust() public {
        _mintWithUsdg(alice, 100e18, 1200e6);
        BasketRouter.Swap[] memory swaps = _sellSwaps(50e18, 7);
        vm.startPrank(alice);
        share.approve(address(router), 50e18);
        router.redeemToToken(id, 50e18, usdg, 0, swaps, bob);
        vm.stopPrank();
        assertEq(nvda.balanceOf(bob), 7);
        _assertRouterEmpty();
    }

    function test_redeemToToken_revertsBelowMinOut() public {
        _mintWithUsdg(alice, 100e18, 1200e6);
        BasketRouter.Swap[] memory swaps = _sellSwaps(50e18, 0);
        vm.startPrank(alice);
        share.approve(address(router), 50e18);
        vm.expectRevert(abi.encodeWithSelector(BasketRouter.InsufficientOutput.selector, 572.7e6, 600e6));
        router.redeemToToken(id, 50e18, usdg, 600e6, swaps, alice);
        vm.stopPrank();
    }

    function test_redeemToToken_revertsIfVaultCouldNotPayRouter() public {
        MockRestrictedToken rstk = new MockRestrictedToken();
        vm.prank(owner);
        vault.setAssetAllowed(address(rstk), true);
        (uint256 rid, BasketToken rshare) = _create("RSTK", _pair(address(nvda), address(rstk)), _two(1e18, 1e18), 0);
        _mint(alice, rid, 1e18);
        rstk.setBlocked(address(router), true);

        uint256 bal = rshare.balanceOf(alice);
        vm.startPrank(alice);
        rshare.approve(address(router), bal);
        vm.expectRevert(abi.encodeWithSelector(BasketRouter.RedeemTransferDeferred.selector, address(rstk)));
        router.redeemToToken(rid, bal, usdg, 0, new BasketRouter.Swap[](0), alice);
        vm.stopPrank();
    }

    // ------------------------------------------------------------ targets and abuse

    function test_setTargetAllowed_refusesNonRouters() public {
        vm.startPrank(owner);
        address[5] memory bad = [address(nvda), address(vault), address(share), address(router), makeAddr("eoa")];
        for (uint256 i; i < bad.length; ++i) {
            vm.expectRevert(abi.encodeWithSelector(BasketRouter.InvalidTarget.selector, bad[i]));
            router.setTargetAllowed(bad[i], true);
        }
        router.setTargetAllowed(address(dex), false);
        assertFalse(router.isTargetAllowed(address(dex)));
        vm.expectRevert(BasketRouter.RenounceDisabled.selector);
        router.renounceOwnership();
        vm.stopPrank();

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        router.setTargetAllowed(address(dex), true);
    }

    function test_swapToUnlistedTargetReverts() public {
        MockDex other = new MockDex();
        BasketRouter.Swap[] memory swaps = new BasketRouter.Swap[](1);
        swaps[0] = BasketRouter.Swap({target: address(other), tokenIn: address(0), amountIn: 0, data: ""});
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(BasketRouter.TargetNotAllowed.selector, address(other)));
        router.mintWithToken(id, 1e18, usdg, 0, swaps, alice);
    }

    function test_targetLaterListedAsAssetIsRefused() public {
        vm.prank(owner);
        vault.setAssetAllowed(address(dex), true); // misconfiguration on the vault side
        BasketRouter.Swap[] memory swaps = new BasketRouter.Swap[](1);
        swaps[0] = BasketRouter.Swap({target: address(dex), tokenIn: address(0), amountIn: 0, data: ""});
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(BasketRouter.InvalidTarget.selector, address(dex)));
        router.mintWithToken(id, 1e18, usdg, 0, swaps, alice);
    }

    /// If the owner ever lists a token contract as a target by mistake, a caller must still not be
    /// able to spend another user's allowance to the router.
    function test_cannotSpendOtherUsersAllowance() public {
        usdg.mint(bob, 1000e6);
        vm.prank(bob);
        usdg.approve(address(router), type(uint256).max);
        vm.prank(owner);
        router.setTargetAllowed(address(usdg), true);

        bytes memory steal = abi.encodeCall(IERC20.transferFrom, (bob, alice, 1000e6));
        BasketRouter.Swap[] memory swaps = new BasketRouter.Swap[](1);
        swaps[0] = BasketRouter.Swap({target: address(usdg), tokenIn: address(0), amountIn: 0, data: steal});

        // Target equals the input token.
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(BasketRouter.ForbiddenCall.selector, address(usdg)));
        router.mintWithToken(id, 1e18, usdg, 0, swaps, alice);

        // Different input token: the transferFrom selector is still refused.
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(BasketRouter.ForbiddenCall.selector, address(usdg)));
        router.mintWithToken(id, 1e18, IERC20(address(nvda)), 0, swaps, alice);

        assertEq(usdg.balanceOf(bob), 1000e6);
    }

    function test_zeroRecipientReverts() public {
        BasketRouter.Swap[] memory none = new BasketRouter.Swap[](0);
        vm.expectRevert(BasketRouter.ZeroAddress.selector);
        router.mintWithToken(id, 1e18, usdg, 0, none, address(0));
        vm.expectRevert(BasketRouter.ZeroAddress.selector);
        router.redeemToToken(id, 1e18, usdg, 0, none, address(0));
    }
}

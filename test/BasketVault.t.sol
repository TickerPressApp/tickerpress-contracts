// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {BasketVault} from "../src/BasketVault.sol";
import {BasketToken} from "../src/BasketToken.sol";
import {BaseTest} from "./Base.t.sol";
import {MockERC20, MockFeeOnTransferToken, MockRestrictedToken, RejectEth} from "./mocks/Mocks.sol";

contract BasketVaultTest is BaseTest {
    // ------------------------------------------------------------ create

    function test_createBasket_storesBasketAndTakesPressFee() public {
        address predicted = vm.computeCreateAddress(address(vault), vm.getNonce(address(vault)));
        vm.expectEmit(true, true, true, true, address(vault));
        emit BasketVault.BasketCreated(0, predicted, creator, "Robotaxi Basket", "ROBOTX", 30);
        vm.expectEmit(true, false, false, true, address(vault));
        emit BasketVault.BasketComposition(0, _assets3(), _units3());

        (uint256 id, BasketToken token) = _create(30);

        assertEq(id, 0);
        assertEq(address(token), predicted);
        assertEq(token.symbol(), "ROBOTX");
        assertEq(token.name(), "Robotaxi Basket");
        assertEq(token.decimals(), 18);
        assertEq(token.vault(), address(vault));
        assertEq(token.basketId(), 0);
        assertEq(vault.basketCount(), 1);
        assertEq(treasury.balance, PRESS_FEE);
        assertEq(address(vault).balance, 0);
        assertTrue(vault.isBasketToken(address(token)));
        assertEq(vault.basketIdOf(address(token)), 0);
        assertTrue(vault.symbolTaken(keccak256("ROBOTX")));

        (address t, address c, uint256 fee, uint256 createdAt, address[] memory assets, uint256[] memory units) =
            vault.getBasket(id);
        assertEq(t, address(token));
        assertEq(c, creator);
        assertEq(fee, 30);
        assertEq(createdAt, block.timestamp);
        assertEq(assets, _assets3());
        assertEq(units, _units3());
    }

    function test_createBasket_revertsOnWrongPressFee() public {
        vm.prank(creator);
        vm.expectRevert(abi.encodeWithSelector(BasketVault.WrongPressFee.selector, 0, PRESS_FEE));
        vault.createBasket("A basket", "ABC", _assets3(), _units3(), 0);

        vm.prank(creator);
        vm.expectRevert(abi.encodeWithSelector(BasketVault.WrongPressFee.selector, 0.002 ether, PRESS_FEE));
        vault.createBasket{value: 0.002 ether}("A basket", "ABC", _assets3(), _units3(), 0);
    }

    function test_createBasket_zeroPressFeeAndFailingRecipient() public {
        vm.prank(owner);
        vault.setPressFee(0);
        vm.prank(creator);
        vault.createBasket("Free basket", "FREE", _assets3(), _units3(), 0);
        assertEq(treasury.balance, 0);

        RejectEth rejecter = new RejectEth();
        vm.startPrank(owner);
        vault.setPressFee(PRESS_FEE);
        vault.setFeeRecipient(address(rejecter));
        vm.stopPrank();
        vm.prank(creator);
        vm.expectRevert(BasketVault.PressFeeTransferFailed.selector);
        vault.createBasket{value: PRESS_FEE}("Paid basket", "PAID", _assets3(), _units3(), 0);
    }

    function test_createBasket_revertsOnBadAssetCount() public {
        address[] memory one = new address[](1);
        one[0] = address(nvda);
        uint256[] memory oneUnit = new uint256[](1);
        oneUnit[0] = 1;
        vm.prank(creator);
        vm.expectRevert(abi.encodeWithSelector(BasketVault.InvalidAssetCount.selector, 1));
        vault.createBasket{value: PRESS_FEE}("Solo", "SOLO", one, oneUnit, 0);

        address[] memory nine = new address[](9);
        uint256[] memory nineUnits = new uint256[](9);
        for (uint256 i; i < 9; ++i) {
            MockERC20 t = new MockERC20("S", "S", 18);
            vm.prank(owner);
            vault.setAssetAllowed(address(t), true);
            nine[i] = address(t);
            nineUnits[i] = 1e18;
        }
        vm.prank(creator);
        vm.expectRevert(abi.encodeWithSelector(BasketVault.InvalidAssetCount.selector, 9));
        vault.createBasket{value: PRESS_FEE}("Nine", "NINE", nine, nineUnits, 0);
    }

    function test_createBasket_revertsOnBadComposition() public {
        vm.startPrank(creator);

        vm.expectRevert(BasketVault.LengthMismatch.selector);
        vault.createBasket{value: PRESS_FEE}("X", "XX", _pair(address(nvda), address(tsla)), _units3(), 0);

        vm.expectRevert(abi.encodeWithSelector(BasketVault.DuplicateAsset.selector, address(nvda)));
        vault.createBasket{value: PRESS_FEE}("X", "XX", _pair(address(nvda), address(nvda)), _two(1, 1), 0);

        vm.expectRevert(abi.encodeWithSelector(BasketVault.ZeroUnits.selector, address(tsla)));
        vault.createBasket{value: PRESS_FEE}("X", "XX", _pair(address(nvda), address(tsla)), _two(1, 0), 0);

        vm.expectRevert(abi.encodeWithSelector(BasketVault.AssetNotAllowed.selector, address(usdg)));
        vault.createBasket{value: PRESS_FEE}("X", "XX", _pair(address(nvda), address(usdg)), _two(1, 1), 0);

        vm.expectRevert(abi.encodeWithSelector(BasketVault.FeeTooHigh.selector, 101));
        vault.createBasket{value: PRESS_FEE}("X", "XX", _assets3(), _units3(), 101);

        vm.expectRevert(BasketVault.InvalidName.selector);
        vault.createBasket{value: PRESS_FEE}("", "XX", _assets3(), _units3(), 0);

        vm.expectRevert(BasketVault.InvalidName.selector);
        vault.createBasket{value: PRESS_FEE}(
            "A name that is far too long for any certificate", "XX", _assets3(), _units3(), 0
        );

        vm.stopPrank();
    }

    function test_createBasket_symbolRules() public {
        string[5] memory bad = ["A", "ABCDEFG", "1AB", "AB-C", "A B"];
        for (uint256 i; i < bad.length; ++i) {
            vm.prank(creator);
            vm.expectRevert(BasketVault.InvalidSymbol.selector);
            vault.createBasket{value: PRESS_FEE}("Bad", bad[i], _assets3(), _units3(), 0);
        }
        (, BasketToken token) = _create("mag7", _assets3(), _units3(), 0);
        assertEq(token.symbol(), "MAG7");
    }

    function test_createBasket_symbolIsUniqueIgnoringCase() public {
        _create(0);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(BasketVault.SymbolTaken.selector, "ROBOTX"));
        vault.createBasket{value: PRESS_FEE}("Copy", "RoBoTx", _assets3(), _units3(), 0);
    }

    // ------------------------------------------------------------ mint

    function test_mint_pullsAssetsAndSplitsFees() public {
        (uint256 id, BasketToken token) = _create(30);
        _fund(alice, id, 100e18);

        vm.expectEmit(true, true, true, true, address(vault));
        emit BasketVault.Minted(id, alice, alice, 100e18, 99.6e18, 0.3e18, 0.1e18);
        vm.prank(alice);
        uint256 out = vault.mint(id, 100e18, alice);

        assertEq(out, 99.6e18);
        assertEq(token.balanceOf(alice), 99.6e18);
        assertEq(token.balanceOf(creator), 0.3e18);
        assertEq(token.balanceOf(treasury), 0.1e18);
        assertEq(token.totalSupply(), 100e18);

        assertEq(nvda.balanceOf(address(vault)), 2e18);
        assertEq(tsla.balanceOf(address(vault)), 1e18);
        assertEq(uber.balanceOf(address(vault)), 3.5e6);
        assertEq(vault.holdings(id, address(nvda)), 2e18);
        assertEq(vault.holdings(id, address(uber)), 3.5e6);
        assertEq(vault.accounted(address(tsla)), 1e18);
        assertEq(nvda.balanceOf(alice), 0);
    }

    function test_mint_roundsAmountsUp() public {
        (uint256 id,) = _create("TINY", _pair(address(nvda), address(tsla)), _two(3, 7), 0);
        (uint256[] memory amounts,,,) = vault.previewMint(id, 0.1e18);
        assertEq(amounts[0], 1); // ceil(0.3)
        assertEq(amounts[1], 1); // ceil(0.7)
        _mint(alice, id, 0.1e18);
        assertEq(vault.holdings(id, address(nvda)), 1);
    }

    function test_mint_revertsOnBadInput() public {
        (uint256 id,) = _create(0);
        vm.startPrank(alice);
        vm.expectRevert(BasketVault.ZeroShares.selector);
        vault.mint(id, 0, alice);
        vm.expectRevert(BasketVault.ZeroAddress.selector);
        vault.mint(id, 1e18, address(0));
        vm.expectRevert(abi.encodeWithSelector(BasketVault.UnknownBasket.selector, 7));
        vault.mint(7, 1e18, alice);
        vm.stopPrank();
    }

    function test_mint_rejectsFeeOnTransferAsset() public {
        MockFeeOnTransferToken fot = new MockFeeOnTransferToken();
        vm.prank(owner);
        vault.setAssetAllowed(address(fot), true);
        (uint256 id,) = _create("FOT", _pair(address(nvda), address(fot)), _two(1e18, 1e18), 0);
        _fund(alice, id, 1e18);
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(BasketVault.TransferAmountMismatch.selector, address(fot), 1e18, 0.99e18)
        );
        vault.mint(id, 1e18, alice);
    }

    // ------------------------------------------------------------ redeem

    function test_redeem_paysOutAndSplitsFees() public {
        (uint256 id, BasketToken token) = _create(30);
        _mint(alice, id, 100e18);

        (uint256[] memory preview, uint256 cFee, uint256 pFee) = vault.previewRedeem(id, 50e18);
        assertEq(cFee, 0.15e18);
        assertEq(pFee, 0.05e18);

        vm.prank(alice);
        uint256[] memory amounts = vault.redeem(id, 50e18, bob);

        assertEq(amounts, preview);
        assertEq(amounts[0], 0.996e18); // 0.02 * 49.8
        assertEq(amounts[1], 0.498e18);
        assertEq(amounts[2], 1.743e6); // 0.035 * 49.8
        assertEq(nvda.balanceOf(bob), 0.996e18);
        assertEq(uber.balanceOf(bob), 1.743e6);

        assertEq(token.balanceOf(alice), 49.6e18);
        assertEq(token.balanceOf(creator), 0.3e18 + 0.15e18);
        assertEq(token.balanceOf(treasury), 0.1e18 + 0.05e18);
        assertEq(token.totalSupply(), 100e18 - 49.8e18);
        assertEq(vault.holdings(id, address(nvda)), 2e18 - 0.996e18);
        assertEq(vault.accounted(address(nvda)), 2e18 - 0.996e18);
    }

    function test_redeem_roundsAmountsDown() public {
        (uint256 id,) = _create("TINY", _pair(address(nvda), address(tsla)), _two(3, 7), 0);
        _mint(alice, id, 1e18); // deposits 3 and 7
        vm.prank(alice);
        uint256[] memory amounts = vault.redeem(id, 0.5e18, alice);
        assertEq(amounts[0], 1); // floor(1.5)
        assertEq(amounts[1], 3); // floor(3.5)
        assertEq(vault.holdings(id, address(nvda)), 2);
        assertEq(vault.holdings(id, address(tsla)), 4);
    }

    function test_redeem_revertsWhenNothingWouldBePaid() public {
        (uint256 id,) = _create("TINY", _pair(address(nvda), address(tsla)), _two(3, 7), 0);
        _mint(alice, id, 1e18);
        vm.prank(alice);
        vm.expectRevert(BasketVault.NothingToRedeem.selector);
        vault.redeem(id, 1, alice);
    }

    function test_redeem_revertsWithoutEnoughShares() public {
        (uint256 id,) = _create(0);
        _mint(alice, id, 1e18);
        vm.prank(bob);
        vm.expectRevert();
        vault.redeem(id, 1e18, bob);
    }

    function test_pauseStopsMintButNotRedeem() public {
        (uint256 id, BasketToken token) = _create(0);
        _mint(alice, id, 10e18);

        vm.prank(owner);
        vault.setMintPaused(true);

        _fund(bob, id, 1e18);
        vm.prank(bob);
        vm.expectRevert(BasketVault.MintIsPaused.selector);
        vault.mint(id, 1e18, bob);

        uint256 bal = token.balanceOf(alice);
        (uint256[] memory expected,,) = vault.previewRedeem(id, bal);
        vm.prank(alice);
        vault.redeem(id, bal, alice);
        assertEq(token.balanceOf(alice), 0);
        assertEq(nvda.balanceOf(alice), expected[0]);
        assertGt(expected[0], 0);
    }

    function test_disallowedAssetStopsMintButNotRedeem() public {
        (uint256 id,) = _create(0);
        _mint(alice, id, 10e18);
        vm.prank(owner);
        vault.setAssetAllowed(address(tsla), false);

        _fund(bob, id, 1e18);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(BasketVault.AssetNotAllowed.selector, address(tsla)));
        vault.mint(id, 1e18, bob);

        BasketToken token = BasketToken(vault.basketToken(id));
        uint256 bal = token.balanceOf(alice);
        (uint256[] memory expected,,) = vault.previewRedeem(id, bal);
        vm.prank(alice);
        vault.redeem(id, bal, alice);
        assertEq(tsla.balanceOf(alice), expected[1]);
        assertGt(expected[1], 0);
    }

    // ------------------------------------------------------------ restricted stock tokens

    function test_whitelistedToken_needsVaultApproved() public {
        MockRestrictedToken rstk = new MockRestrictedToken();
        rstk.setWhitelistOnly(true);
        vm.prank(owner);
        vault.setAssetAllowed(address(rstk), true);
        (uint256 id,) = _create("RSTK", _pair(address(nvda), address(rstk)), _two(1e18, 1e18), 0);

        rstk.setApproved(alice, true);
        _fund(alice, id, 1e18);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(MockRestrictedToken.Restricted.selector, address(vault)));
        vault.mint(id, 1e18, alice);

        rstk.setApproved(address(vault), true);
        vm.prank(alice);
        vault.mint(id, 1e18, alice);
        assertEq(rstk.balanceOf(address(vault)), 1e18);
    }

    function test_redeem_defersBlockedTransferThenClaim() public {
        MockRestrictedToken rstk = new MockRestrictedToken();
        vm.prank(owner);
        vault.setAssetAllowed(address(rstk), true);
        vm.prank(owner);
        vault.setProtocolFeeBps(0); // round numbers below
        (uint256 id,) = _create("RSTK", _pair(address(nvda), address(rstk)), _two(1e18, 2e18), 0);
        _mint(alice, id, 1e18);

        rstk.setBlocked(alice, true);
        vm.expectEmit(true, true, false, true, address(vault));
        emit BasketVault.TransferDeferred(alice, address(rstk), 2e18);
        vm.prank(alice);
        vault.redeem(id, 1e18, alice);

        assertEq(nvda.balanceOf(alice), 1e18); // the unblocked asset still arrives
        assertEq(rstk.balanceOf(alice), 0);
        assertEq(vault.owed(alice, address(rstk)), 2e18);
        assertEq(vault.holdings(id, address(rstk)), 0);
        assertEq(vault.accounted(address(rstk)), 2e18);

        vm.prank(alice);
        vault.claim(address(rstk), bob);
        assertEq(rstk.balanceOf(bob), 2e18);
        assertEq(vault.owed(alice, address(rstk)), 0);
        assertEq(vault.accounted(address(rstk)), 0);

        vm.prank(alice);
        vm.expectRevert(BasketVault.NothingOwed.selector);
        vault.claim(address(rstk), bob);
    }

    // ------------------------------------------------------------ admin

    function test_admin_onlyOwner() public {
        bytes memory unauthorized = abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice);
        vm.startPrank(alice);
        vm.expectRevert(unauthorized);
        vault.setAssetAllowed(address(usdg), true);
        vm.expectRevert(unauthorized);
        vault.setFeeRecipient(alice);
        vm.expectRevert(unauthorized);
        vault.setProtocolFeeBps(20);
        vm.expectRevert(unauthorized);
        vault.setPressFee(0);
        vm.expectRevert(unauthorized);
        vault.setMintPaused(true);
        vm.expectRevert(unauthorized);
        vault.skim(address(nvda), alice);
        vm.stopPrank();
    }

    function test_admin_limits() public {
        (, BasketToken token) = _create(0);
        vm.startPrank(owner);
        vm.expectRevert(abi.encodeWithSelector(BasketVault.FeeTooHigh.selector, 51));
        vault.setProtocolFeeBps(51);
        vault.setProtocolFeeBps(50);
        assertEq(vault.protocolFeeBps(), 50);
        vm.expectRevert(abi.encodeWithSelector(BasketVault.CannotAllowBasketToken.selector, address(token)));
        vault.setAssetAllowed(address(token), true);
        vm.expectRevert(BasketVault.ZeroAddress.selector);
        vault.setFeeRecipient(address(0));
        vm.expectRevert(BasketVault.RenounceDisabled.selector);
        vault.renounceOwnership();
        vm.stopPrank();
    }

    function test_protocolFeeChangeApplies() public {
        (uint256 id, BasketToken token) = _create(0);
        vm.prank(owner);
        vault.setProtocolFeeBps(0);
        _mint(alice, id, 10e18);
        assertEq(token.balanceOf(alice), 10e18);
        assertEq(token.balanceOf(treasury), 0);
    }

    function test_ownershipIsTwoStep() public {
        vm.prank(owner);
        vault.transferOwnership(alice);
        assertEq(vault.owner(), owner);
        assertEq(vault.pendingOwner(), alice);
        vm.prank(alice);
        vault.acceptOwnership();
        assertEq(vault.owner(), alice);
    }

    function test_skim_onlyTakesExcess() public {
        (uint256 id,) = _create(0);
        _mint(alice, id, 10e18);
        nvda.mint(address(vault), 5e18); // sent by mistake

        vm.prank(owner);
        uint256 got = vault.skim(address(nvda), owner);
        assertEq(got, 5e18);
        assertEq(nvda.balanceOf(address(vault)), vault.holdings(id, address(nvda)));

        vm.prank(owner);
        vm.expectRevert(BasketVault.NothingToSkim.selector);
        vault.skim(address(nvda), owner);
    }

    function test_basketToken_onlyVault() public {
        (, BasketToken token) = _create(0);
        vm.startPrank(alice);
        vm.expectRevert(BasketToken.OnlyVault.selector);
        token.mint(alice, 1);
        vm.expectRevert(BasketToken.OnlyVault.selector);
        token.burn(alice, 1);
        vm.expectRevert(BasketToken.OnlyVault.selector);
        token.vaultTransfer(alice, bob, 1);
        vm.stopPrank();
    }

    function test_reserveSymbol_blocksStockTickers() public {
        assertTrue(vault.isSymbolAvailable("nvda"));
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        vault.reserveSymbol("NVDA");

        vm.expectEmit(false, false, false, true, address(vault));
        emit BasketVault.SymbolReserved("NVDA");
        vm.prank(owner);
        vault.reserveSymbol("nvda");
        assertFalse(vault.isSymbolAvailable("Nvda"));

        vm.prank(creator);
        vm.expectRevert(abi.encodeWithSelector(BasketVault.SymbolTaken.selector, "NVDA"));
        vault.createBasket{value: PRESS_FEE}("Fake Nvidia", "NVDA", _assets3(), _units3(), 0);

        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(BasketVault.SymbolTaken.selector, "NVDA"));
        vault.reserveSymbol("NVDA");

        assertFalse(vault.isSymbolAvailable("BRK.B"));
        assertFalse(vault.isSymbolAvailable("X"));
    }

    function test_basketIdOf_unknownTokenReverts() public {
        vm.expectRevert(abi.encodeWithSelector(BasketVault.NotABasketToken.selector, address(nvda)));
        vault.basketIdOf(address(nvda));
    }
}

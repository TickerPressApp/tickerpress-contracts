// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {BaseTest} from "./Base.t.sol";
import {BasketVault} from "../src/BasketVault.sol";
import {BasketToken} from "../src/BasketToken.sol";
import {SocialLauncher} from "../src/SocialLauncher.sol";
import {RejectEth} from "./mocks/Mocks.sol";

contract SocialLauncherTest is BaseTest {
    SocialLauncher internal launcher;

    address internal bot = makeAddr("bot");
    uint256 internal attesterPk = 0xA77E57;
    address internal attesterAddr;
    address internal wallet = makeAddr("wallet");
    address internal wallet2 = makeAddr("wallet2");

    uint8 internal constant X = 1;
    uint8 internal constant TG = 2;
    uint64 internal constant ALICE_X = 1_234_567_890_123_456_789;

    function setUp() public override {
        super.setUp();
        attesterAddr = vm.addr(attesterPk);
        launcher = new SocialLauncher(vault, owner, attesterAddr);
        vm.prank(owner);
        launcher.setOperator(bot, true);
        vm.deal(address(launcher), 1 ether);
        vm.warp(30 days);
    }

    // ---------------------------------------------------------------- helpers

    function _press(string memory symbol) internal pure returns (SocialLauncher.Press memory p) {
        p.name = "Robotaxi by @alice";
        p.symbol = symbol;
        p.assets = new address[](0);
        p.units = new uint256[](0);
        p.creatorFeeBps = 50;
    }

    function _pressFull(string memory symbol) internal view returns (SocialLauncher.Press memory p) {
        p = _press(symbol);
        p.assets = _assets3();
        p.units = _units3();
    }

    function _launch(uint8 platform, uint64 id, string memory symbol) internal returns (uint256 basketId) {
        vm.prank(bot);
        (basketId,) = launcher.launchFor(platform, id, "@alice", _pressFull(symbol));
    }

    function _sign(uint8 platform, uint64 id, address to, uint256 deadline) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(attesterPk, launcher.hashLink(platform, id, to, deadline));
        return abi.encodePacked(r, s, v);
    }

    function _link(uint8 platform, uint64 id, address to) internal {
        uint256 deadline = block.timestamp + 1 hours;
        launcher.link(platform, id, to, deadline, _sign(platform, id, to, deadline));
    }

    // ---------------------------------------------------------------- launch

    function test_launchFor_pressesWithLauncherAsCreator() public {
        uint256 ethBefore = address(launcher).balance;
        bytes32 account = launcher.accountKey(X, ALICE_X);

        vm.expectEmit(true, false, true, true, address(launcher));
        emit SocialLauncher.Launched(0, address(0), account, X, ALICE_X, "@alice");
        uint256 id = _launch(X, ALICE_X, "rbtx");

        assertEq(vault.creatorOf(id), address(launcher));
        assertEq(address(launcher).balance, ethBefore - PRESS_FEE);
        assertEq(treasury.balance, PRESS_FEE);
        (uint8 platform, uint64 accountId) = launcher.originOf(id);
        assertEq(platform, X);
        assertEq(accountId, ALICE_X);
        uint256[] memory ids = launcher.basketsOf(X, ALICE_X);
        assertEq(ids.length, 1);
        assertEq(ids[0], id);
        (, address creator, uint256 fee,,,) = vault.getBasket(id);
        assertEq(creator, address(launcher));
        assertEq(fee, 50);
    }

    function test_launchFor_onlyOperator() public {
        SocialLauncher.Press memory p = _pressFull("RBTX");
        vm.expectRevert(SocialLauncher.NotOperator.selector);
        vm.prank(alice);
        launcher.launchFor(X, ALICE_X, "@alice", p);

        vm.prank(owner);
        launcher.setOperator(bot, false);
        vm.expectRevert(SocialLauncher.NotOperator.selector);
        vm.prank(bot);
        launcher.launchFor(X, ALICE_X, "@alice", p);
    }

    function test_launchFor_validatesAccountAndHandle() public {
        SocialLauncher.Press memory p = _pressFull("RBTX");
        vm.startPrank(bot);
        vm.expectRevert(abi.encodeWithSelector(SocialLauncher.InvalidPlatform.selector, uint8(3)));
        launcher.launchFor(3, ALICE_X, "@alice", p);
        vm.expectRevert(abi.encodeWithSelector(SocialLauncher.InvalidPlatform.selector, uint8(0)));
        launcher.launchFor(0, ALICE_X, "@alice", p);
        vm.expectRevert(SocialLauncher.InvalidAccount.selector);
        launcher.launchFor(X, 0, "@alice", p);
        vm.expectRevert(SocialLauncher.InvalidHandle.selector);
        launcher.launchFor(X, ALICE_X, "@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", p);
        vm.stopPrank();
    }

    function test_launchFor_passesVaultValidation() public {
        vm.expectRevert(abi.encodeWithSelector(BasketVault.InvalidAssetCount.selector, 0));
        vm.prank(bot);
        launcher.launchFor(X, ALICE_X, "@alice", _press("RBTX"));

        _launch(X, ALICE_X, "RBTX");
        vm.expectRevert(abi.encodeWithSelector(BasketVault.SymbolTaken.selector, "RBTX"));
        vm.prank(bot);
        launcher.launchFor(TG, 7, "@bob", _pressFull("rbtx"));
    }

    function test_launchFor_paused() public {
        vm.prank(owner);
        launcher.setLaunchPaused(true);
        SocialLauncher.Press memory p = _pressFull("RBTX");
        vm.expectRevert(SocialLauncher.LaunchIsPaused.selector);
        vm.prank(bot);
        launcher.launchFor(X, ALICE_X, "@alice", p);

        vm.prank(owner);
        launcher.setLaunchPaused(false);
        _launch(X, ALICE_X, "RBTX");
    }

    function test_launchFor_perAccountDailyCap() public {
        _launch(X, ALICE_X, "AA");
        _launch(X, ALICE_X, "BB");
        _launch(X, ALICE_X, "CC");
        SocialLauncher.Press memory p = _pressFull("DD");
        vm.expectRevert(SocialLauncher.AccountLimitReached.selector);
        vm.prank(bot);
        launcher.launchFor(X, ALICE_X, "@alice", p);

        // Same id on another platform is another account.
        _launch(TG, ALICE_X, "DD");
        // Next day the cap resets.
        vm.warp(block.timestamp + 1 days);
        _launch(X, ALICE_X, "EE");
        assertEq(launcher.basketsOf(X, ALICE_X).length, 4);
        assertEq(launcher.basketsOf(TG, ALICE_X).length, 1);
    }

    function test_launchFor_globalDailyCap() public {
        vm.prank(owner);
        launcher.setLimits(3, 2);
        _launch(X, 1, "AA");
        _launch(X, 2, "BB");
        SocialLauncher.Press memory p = _pressFull("CC");
        vm.expectRevert(SocialLauncher.DailyLimitReached.selector);
        vm.prank(bot);
        launcher.launchFor(X, 3, "@carol", p);
    }

    function test_launchFor_needsEthForPressFee() public {
        vm.prank(owner);
        launcher.withdrawEth(payable(owner), 1 ether);
        SocialLauncher.Press memory p = _pressFull("RBTX");
        vm.expectRevert(abi.encodeWithSelector(SocialLauncher.InsufficientEth.selector, 0, PRESS_FEE));
        vm.prank(bot);
        launcher.launchFor(X, ALICE_X, "@alice", p);
    }

    // ---------------------------------------------------------------- fees, link, claim

    function test_feesWaitThenClaimMovesSharesAndCreator() public {
        uint256 id = _launch(X, ALICE_X, "RBTX");
        BasketToken token = BasketToken(vault.basketToken(id));

        _mint(alice, id, 100e18); // 0.5% creator fee = 0.5 shares
        assertEq(token.balanceOf(address(launcher)), 0.5e18);
        assertEq(launcher.pendingFees(id), 0.5e18);

        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        vm.expectRevert(SocialLauncher.NotLinked.selector);
        launcher.claim(ids);

        _link(X, ALICE_X, wallet);
        assertEq(launcher.walletOf(launcher.accountKey(X, ALICE_X)), wallet);

        // Anyone can push the claim; shares only go to the linked wallet.
        vm.prank(bob);
        launcher.claim(ids);
        assertEq(token.balanceOf(wallet), 0.5e18);
        assertEq(token.balanceOf(address(launcher)), 0);
        assertEq(vault.creatorOf(id), wallet);
        assertEq(launcher.pendingFees(id), 0);

        // Later fees skip the launcher.
        _mint(bob, id, 10e18);
        assertEq(token.balanceOf(wallet), 0.55e18);
        assertEq(token.balanceOf(address(launcher)), 0);

        // Claiming again is harmless.
        launcher.claim(ids);
        assertEq(token.balanceOf(wallet), 0.55e18);
    }

    function test_redeemFeesAlsoWaitForTheAccount() public {
        uint256 id = _launch(X, ALICE_X, "RBTX");
        BasketToken token = BasketToken(vault.basketToken(id));
        uint256 out = _mint(alice, id, 100e18);
        vm.prank(alice);
        vault.redeem(id, out, alice);
        // 0.5 shares on mint, 0.5% of the redeemed shares on redeem.
        assertEq(token.balanceOf(address(launcher)), 0.5e18 + (out * 50) / 10_000);
    }

    function test_linkAndClaim_claimsEveryBasket() public {
        uint256 a = _launch(X, ALICE_X, "AA");
        uint256 b = _launch(X, ALICE_X, "BB");
        _launch(TG, ALICE_X, "CC"); // another account, untouched
        _mint(alice, a, 100e18);
        _mint(alice, b, 20e18);

        uint256 deadline = block.timestamp + 1 hours;
        bytes memory sig = _sign(X, ALICE_X, wallet, deadline);
        vm.prank(bob); // a relayer
        uint256 n = launcher.linkAndClaim(X, ALICE_X, wallet, deadline, sig);

        assertEq(n, 2);
        assertEq(BasketToken(vault.basketToken(a)).balanceOf(wallet), 0.5e18);
        assertEq(BasketToken(vault.basketToken(b)).balanceOf(wallet), 0.1e18);
        assertEq(vault.creatorOf(a), wallet);
        assertEq(vault.creatorOf(b), wallet);
        assertEq(vault.creatorOf(2), address(launcher));
    }

    function test_launchAfterLink_walletIsCreatorAtOnce() public {
        _link(TG, 42, wallet);
        vm.prank(bot);
        (uint256 id,) = launcher.launchFor(TG, 42, "@dave", _pressFull("RBTX"));
        assertEq(vault.creatorOf(id), wallet);
        _mint(alice, id, 100e18);
        assertEq(BasketToken(vault.basketToken(id)).balanceOf(wallet), 0.5e18);
    }

    function test_link_rejectsBadSignatures() public {
        uint256 deadline = block.timestamp + 1 hours;

        // Signed by someone else.
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(0xBAD, launcher.hashLink(X, ALICE_X, wallet, deadline));
        vm.expectRevert(SocialLauncher.BadSignature.selector);
        launcher.link(X, ALICE_X, wallet, deadline, abi.encodePacked(r, s, v));

        // A good signature only fits the exact account, platform, wallet and deadline.
        bytes memory sig = _sign(X, ALICE_X, wallet, deadline);
        vm.expectRevert(SocialLauncher.BadSignature.selector);
        launcher.link(X, ALICE_X + 1, wallet, deadline, sig);
        vm.expectRevert(SocialLauncher.BadSignature.selector);
        launcher.link(TG, ALICE_X, wallet, deadline, sig);
        vm.expectRevert(SocialLauncher.BadSignature.selector);
        launcher.link(X, ALICE_X, wallet2, deadline, sig);
        vm.expectRevert(SocialLauncher.BadSignature.selector);
        launcher.link(X, ALICE_X, wallet, deadline + 1, sig);

        // Expired.
        vm.warp(deadline + 1);
        vm.expectRevert(SocialLauncher.SignatureExpired.selector);
        launcher.link(X, ALICE_X, wallet, deadline, sig);
    }

    function test_link_isFinal() public {
        _link(X, ALICE_X, wallet);
        uint256 deadline = block.timestamp + 1 hours;
        bytes memory sig = _sign(X, ALICE_X, wallet2, deadline);
        vm.expectRevert(abi.encodeWithSelector(SocialLauncher.AlreadyLinked.selector, wallet));
        launcher.link(X, ALICE_X, wallet2, deadline, sig);
    }

    function test_link_afterAttesterRotation() public {
        uint256 deadline = block.timestamp + 1 hours;
        bytes memory oldSig = _sign(X, ALICE_X, wallet, deadline);
        uint256 newPk = 0xC0FFEE;
        vm.prank(owner);
        launcher.setAttester(vm.addr(newPk));

        vm.expectRevert(SocialLauncher.BadSignature.selector);
        launcher.link(X, ALICE_X, wallet, deadline, oldSig);

        (uint8 v, bytes32 r, bytes32 s) = vm.sign(newPk, launcher.hashLink(X, ALICE_X, wallet, deadline));
        launcher.link(X, ALICE_X, wallet, deadline, abi.encodePacked(r, s, v));
        assertEq(launcher.walletOf(launcher.accountKey(X, ALICE_X)), wallet);
    }

    function test_setWallet_onlyByLinkedWallet() public {
        uint256 id = _launch(X, ALICE_X, "RBTX");
        _mint(alice, id, 100e18);

        vm.expectRevert(SocialLauncher.NotLinked.selector);
        vm.prank(wallet);
        launcher.setWallet(X, ALICE_X, wallet2);

        _link(X, ALICE_X, wallet);
        vm.expectRevert(SocialLauncher.NotWallet.selector);
        vm.prank(bot);
        launcher.setWallet(X, ALICE_X, bot);
        vm.expectRevert(SocialLauncher.ZeroAddress.selector);
        vm.prank(wallet);
        launcher.setWallet(X, ALICE_X, address(0));

        vm.prank(wallet);
        launcher.setWallet(X, ALICE_X, wallet2);
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        launcher.claim(ids);
        assertEq(BasketToken(vault.basketToken(id)).balanceOf(wallet2), 0.5e18);
        assertEq(vault.creatorOf(id), wallet2);
    }

    function test_claim_rejectsBasketsPressedElsewhere() public {
        (uint256 id,) = _create(50);
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        vm.expectRevert(abi.encodeWithSelector(SocialLauncher.NotLaunchedHere.selector, id));
        launcher.claim(ids);
        assertEq(launcher.pendingFees(id), 0);
    }

    // ---------------------------------------------------------------- vault creator transfer

    function test_vaultTransferCreator() public {
        (uint256 id, BasketToken token) = _create(100);
        vm.expectRevert(BasketVault.NotCreator.selector);
        vm.prank(alice);
        vault.transferCreator(id, alice);
        vm.expectRevert(BasketVault.ZeroAddress.selector);
        vm.prank(creator);
        vault.transferCreator(id, address(0));
        vm.expectRevert(abi.encodeWithSelector(BasketVault.UnknownBasket.selector, 9));
        vm.prank(creator);
        vault.transferCreator(9, alice);

        vm.expectEmit(true, true, true, true, address(vault));
        emit BasketVault.CreatorTransferred(id, creator, bob);
        vm.prank(creator);
        vault.transferCreator(id, bob);
        assertEq(vault.creatorOf(id), bob);

        _mint(alice, id, 10e18);
        assertEq(token.balanceOf(bob), 0.1e18);
        assertEq(token.balanceOf(creator), 0);
    }

    // ---------------------------------------------------------------- admin

    function test_adminIsOwnerOnly() public {
        bytes memory err = abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice);
        vm.startPrank(alice);
        vm.expectRevert(err);
        launcher.setOperator(alice, true);
        vm.expectRevert(err);
        launcher.setAttester(alice);
        vm.expectRevert(err);
        launcher.setLaunchPaused(true);
        vm.expectRevert(err);
        launcher.setLimits(1, 1);
        vm.expectRevert(err);
        launcher.withdrawEth(payable(alice), 1);
        vm.expectRevert(err);
        launcher.renounceOwnership();
        vm.stopPrank();

        vm.startPrank(owner);
        vm.expectRevert(SocialLauncher.RenounceDisabled.selector);
        launcher.renounceOwnership();
        vm.expectRevert(SocialLauncher.ZeroAddress.selector);
        launcher.setAttester(address(0));
        vm.expectRevert(SocialLauncher.ZeroAddress.selector);
        launcher.setOperator(address(0), true);
        vm.expectRevert(SocialLauncher.ZeroAddress.selector);
        launcher.withdrawEth(payable(address(0)), 1);
        address rejector = address(new RejectEth());
        vm.expectRevert(SocialLauncher.EthTransferFailed.selector);
        launcher.withdrawEth(payable(rejector), 1);
        vm.stopPrank();
    }

    function test_constructorChecks() public {
        vm.expectRevert(SocialLauncher.ZeroAddress.selector);
        new SocialLauncher(BasketVault(address(0)), owner, attesterAddr);
        vm.expectRevert(SocialLauncher.ZeroAddress.selector);
        new SocialLauncher(vault, owner, address(0));
    }

    function test_receivesEth() public {
        (bool ok,) = address(launcher).call{value: 0.5 ether}("");
        assertTrue(ok);
        assertEq(address(launcher).balance, 1.5 ether);
    }
}

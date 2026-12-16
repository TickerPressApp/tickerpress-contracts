// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Deploy} from "../../script/Deploy.s.sol";
import {BasketVault} from "../../src/BasketVault.sol";
import {BasketLens} from "../../src/BasketLens.sol";
import {SocialLauncher} from "../../src/SocialLauncher.sol";

/// @notice Runs the real deployment against a fork of Robinhood Chain mainnet, with the real stock
///         tokens and Chainlink feeds. Skipped unless ROBINHOOD_FORK_RPC is set:
///         ROBINHOOD_FORK_RPC=https://robinhood.drpc.org forge test --match-path test/fork/*
contract RobinhoodForkTest is Test {
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address constant NVDA = 0xd0601CE157Db5bdC3162BbaC2a2C8aF5320D9EEC;
    address constant MSFT = 0xe93237C50D904957Cf27E7B1133b510C669c2e74;
    address constant TSLA = 0x322F0929c4625eD5bAd873c95208D54E1c003b2d;

    Deploy internal script;
    Deploy.Deployment internal d;
    address internal owner = makeAddr("owner");
    address internal treasury = makeAddr("treasury");
    address internal attester = makeAddr("attester");
    address internal bot = makeAddr("bot");
    address internal alice = makeAddr("alice");
    bool internal live;

    function setUp() public {
        string memory rpc = vm.envOr("ROBINHOOD_FORK_RPC", string(""));
        if (bytes(rpc).length == 0) return;
        vm.createSelectFork(rpc);
        assertEq(block.chainid, 4663, "not Robinhood Chain mainnet");
        live = true;

        script = new Deploy();
        Deploy.Config memory cfg;
        cfg.owner = owner;
        cfg.feeRecipient = treasury;
        cfg.usdg = USDG;
        (cfg.assets, cfg.feeds) = _list();
        cfg.feedMaxAge = 4 days;
        cfg.attester = attester;
        cfg.operators = new address[](1);
        cfg.operators[0] = bot;
        d = script.deploy(cfg, address(script));
        vm.deal(address(d.launcher), 1 ether);
    }

    function _list() internal pure returns (address[] memory a, address[] memory f) {
        a = new address[](16);
        f = new address[](16);
        (a[0], f[0]) = (NVDA, 0x379EC4f7C378F34a1B47E4F3cbeBCbAC3E8E9F15);
        (a[1], f[1]) = (0x86923f96303D656E4aa86D9d42D1e57ad2023fdC, 0x943A29E7ae51A4798823ca9eEd2ed533B2A22C72); // AMD
        (a[2], f[2]) = (0x58FfE4a942d3885bAa22D7520691F611EF09e7AA, 0x874cF94aa8eC88Fd9560094dD065f2fB3E41Fc2F); // TSM
        (a[3], f[3]) = (0x894E1EC2D74FFE5AEF8Dc8A9e84686acCB964F2A, 0x820ABedFF239034956B7A9d2F0a331f9F075eB4c); // PLTR
        (a[4], f[4]) = (0x47F93d52cBeC7C6D2CfC080e154002370a60dAEA, 0xB4106147E8cce40b7d46124090d373A71b70f87D); // ASML
        (a[5], f[5]) = (0xaF3D76f1834A1d425780943C99Ea8A608f8a93f9, 0x6B22A786bAa607d76728168703a39Ea9C99f2cD0); // AAPL
        (a[6], f[6]) = (MSFT, 0x45C3C877C15E6BA2EBB19eA114Ea508d14C1Af2E);
        (a[7], f[7]) = (0x2e0847E8910a9732eB3fb1bb4b70a580ADAD4FE3, 0xF6f373a037c30F0e5010d854385cA89185AE638b); // GOOGL
        (a[8], f[8]) = (0x12f190a9F9d7D37a250758b26824B97CE941bF54, 0xD5a1508ceD74c084eBf3cBe853e2C968fB2a651C); // AMZN
        (a[9], f[9]) = (0xc0D6457C16Cc70d6790Dd43521C899C87ce02f35, 0x7C38C00C30BEe9378381E7B6135d7283356D71b1); // META
        (a[10], f[10]) = (0x6330D8C3178a418788dF01a47479c0ce7CCF450b, 0xA3a468A452940B7D6b69991207B508c609a98Ef2); // COIN
        (a[11], f[11]) = (0xec262a75e413fAfD0dF80480274532C79D42da09, 0x396118bdFB181e6240E74D243F266B061c0edc3D); // MSTR
        (a[12], f[12]) = (TSLA, 0x4A1166a659A55625345e9515b32adECea5547C38);
        (a[13], f[13]) = (0x1b0E319c6A659F002271B69dB8A7df2F911c153E, 0x27C71df6A64fB476468EdF256CF72c038baB5B67); // GME
        (a[14], f[14]) = (0x117cc2133c37B721F49dE2A7a74833232B3B4C0C, 0x319724394D3A0e3669269846abE664Cd621f9f6A); // SPY
        (a[15], f[15]) = (0xD5f3879160bc7c32ebb4dC785F8a4F505888de68, 0x80901d846d5D7B030F26B480776EE3b29374C2ae); // QQQ
    }

    function test_fork_realTokensPressMintRedeem() public {
        if (!live) return;
        BasketVault vault = d.vault;
        BasketLens lens = d.lens;

        // Every feed answers and every stock ticker is reserved.
        (address[] memory a,) = _list();
        for (uint256 i; i < a.length; ++i) {
            uint256 price = lens.priceUSD(a[i]);
            assertGt(price, 1e18, "price below $1");
            assertLt(price, 100_000e18, "price above $100k");
        }
        assertFalse(vault.isSymbolAvailable("NVDA"));

        // The bot presses a basket for an X account.
        address[] memory assets = new address[](3);
        (assets[0], assets[1], assets[2]) = (NVDA, MSFT, TSLA);
        uint256[] memory weights = new uint256[](3);
        (weights[0], weights[1], weights[2]) = (4000, 3000, 3000);
        uint256[] memory units = lens.unitsForWeights(assets, weights, 10e18);
        SocialLauncher.Press memory p = SocialLauncher.Press("Fork Test", "FORKT", assets, units, 50);
        vm.prank(bot);
        (uint256 id, address token) = d.launcher.launchFor(1, 4242, "@forktest", p);
        assertApproxEqRel(lens.navUSD(id), 10e18, 1e15, "NAV per share not $10");

        // Alice mints 10 shares in kind with the real stock tokens.
        (uint256[] memory need,,,) = vault.previewMint(id, 10e18);
        for (uint256 i; i < 3; ++i) {
            deal(assets[i], alice, need[i]);
            assertEq(IERC20(assets[i]).balanceOf(alice), need[i], "deal did not set the balance");
            vm.prank(alice);
            IERC20(assets[i]).approve(address(vault), need[i]);
        }
        vm.prank(alice);
        uint256 out = vault.mint(id, 10e18, alice);
        assertEq(IERC20(token).balanceOf(alice), out);
        assertEq(IERC20(token).balanceOf(address(d.launcher)), 10e18 * 50 / 10_000, "creator fee not held");
        console2.log("minted", out, "NAV per share USD", lens.navUSD(id));

        // Alice redeems half back to herself and gets the stock tokens.
        uint256 before = IERC20(NVDA).balanceOf(alice);
        vm.prank(alice);
        vault.redeem(id, out / 2, alice);
        assertGt(IERC20(NVDA).balanceOf(alice), before, "no NVDA back");
        assertEq(vault.owed(alice, NVDA), 0, "transfer to alice was refused");
    }
}

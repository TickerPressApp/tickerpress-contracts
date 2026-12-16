// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Deploy} from "../script/Deploy.s.sol";
import {BasketVault} from "../src/BasketVault.sol";
import {BasketRouter} from "../src/BasketRouter.sol";
import {BasketLens} from "../src/BasketLens.sol";
import {SocialLauncher} from "../src/SocialLauncher.sol";
import {MockAggregator, MockDex, MockERC20} from "./mocks/Mocks.sol";

contract DeployTest is Test {
    Deploy internal script;
    MockERC20 internal usdg;
    MockERC20 internal nvda;
    MockERC20 internal tsla;
    MockAggregator internal nvdaFeed;
    MockAggregator internal tslaFeed;
    MockDex internal dex;
    address internal multisig = makeAddr("multisig");
    address internal treasury = makeAddr("treasury");
    address internal attester = makeAddr("attester");
    address internal bot = makeAddr("bot");

    function setUp() public {
        script = new Deploy();
        usdg = new MockERC20("Global Dollar", "USDG", 6);
        nvda = new MockERC20("Nvidia Stock Token", "NVDA", 18);
        tsla = new MockERC20("Tesla Stock Token", "TSLA", 18);
        nvdaFeed = new MockAggregator(8, 200e8);
        tslaFeed = new MockAggregator(8, 400e8);
        dex = new MockDex();
    }

    function _cfg() internal view returns (Deploy.Config memory cfg) {
        cfg.owner = multisig;
        cfg.feeRecipient = treasury;
        cfg.usdg = address(usdg);
        cfg.assets = new address[](2);
        cfg.assets[0] = address(nvda);
        cfg.assets[1] = address(tsla);
        cfg.feeds = new address[](2);
        cfg.feeds[0] = address(nvdaFeed);
        cfg.feeds[1] = address(tslaFeed);
        cfg.feedMaxAge = 4 days;
        cfg.swapTargets = new address[](1);
        cfg.swapTargets[0] = address(dex);
        cfg.attester = attester;
        cfg.operators = new address[](1);
        cfg.operators[0] = bot;
    }

    function test_deployConfiguresEverything() public {
        Deploy.Deployment memory d = script.deploy(_cfg(), address(script));
        (BasketVault vault, BasketRouter router, BasketLens lens, SocialLauncher launcher) =
            (d.vault, d.router, d.lens, d.launcher);

        assertTrue(vault.isAssetAllowed(address(nvda)));
        assertTrue(vault.isAssetAllowed(address(tsla)));
        assertEq(vault.feeRecipient(), treasury);
        assertTrue(router.isTargetAllowed(address(dex)));
        assertEq(address(router.vault()), address(vault));
        assertEq(address(lens.vault()), address(vault));
        assertEq(lens.priceUSD(address(tsla)), 400e18);
        (, uint32 maxAge) = lens.feedOf(address(nvda));
        assertEq(maxAge, 4 days);
        assertFalse(vault.isSymbolAvailable("NVDA"));
        assertFalse(vault.isSymbolAvailable("tsla"));
        assertTrue(vault.isSymbolAvailable("MAG7"));
        assertEq(address(launcher.vault()), address(vault));
        assertEq(launcher.attester(), attester);
        assertTrue(launcher.isOperator(bot));

        // Two-step handover: the multisig must accept.
        assertEq(vault.owner(), address(script));
        assertEq(vault.pendingOwner(), multisig);
        assertEq(router.pendingOwner(), multisig);
        assertEq(lens.pendingOwner(), multisig);
        assertEq(launcher.pendingOwner(), multisig);
        vm.startPrank(multisig);
        vault.acceptOwnership();
        router.acceptOwnership();
        lens.acceptOwnership();
        launcher.acceptOwnership();
        vm.stopPrank();
        assertEq(vault.owner(), multisig);
        assertEq(router.owner(), multisig);
        assertEq(lens.owner(), multisig);
        assertEq(launcher.owner(), multisig);
    }

    function test_deployRejectsBadConfig() public {
        Deploy.Config memory cfg = _cfg();
        cfg.feeds = new address[](1);
        cfg.feeds[0] = address(nvdaFeed);
        vm.expectRevert(abi.encodeWithSelector(Deploy.BadConfig.selector, "ASSETS and FEEDS differ"));
        script.deploy(cfg, address(script));

        cfg = _cfg();
        cfg.usdg = makeAddr("not a contract");
        vm.expectRevert(abi.encodeWithSelector(Deploy.BadConfig.selector, "USDG has no code"));
        script.deploy(cfg, address(script));

        cfg = _cfg();
        cfg.attester = address(0);
        vm.expectRevert(abi.encodeWithSelector(Deploy.BadConfig.selector, "ATTESTER is zero"));
        script.deploy(cfg, address(script));
    }

    function test_configFromEnv() public {
        vm.setEnv("OWNER", vm.toString(multisig));
        vm.setEnv("FEE_RECIPIENT", vm.toString(treasury));
        vm.setEnv("USDG", vm.toString(address(usdg)));
        vm.setEnv("ASSETS", string.concat(vm.toString(address(nvda)), ",", vm.toString(address(tsla))));
        vm.setEnv("FEEDS", string.concat(vm.toString(address(nvdaFeed)), ",", vm.toString(address(tslaFeed))));
        vm.setEnv("SWAP_TARGETS", vm.toString(address(dex)));
        vm.setEnv("FEED_MAX_AGE", "172800");
        vm.setEnv("ATTESTER", vm.toString(attester));
        vm.setEnv("OPERATORS", vm.toString(bot));

        Deploy.Config memory cfg = script.configFromEnv();
        assertEq(cfg.owner, multisig);
        assertEq(cfg.assets.length, 2);
        assertEq(cfg.feeds[1], address(tslaFeed));
        assertEq(cfg.swapTargets[0], address(dex));
        assertEq(cfg.feedMaxAge, 2 days);
        assertEq(cfg.sequencerUptimeFeed, address(0));
        assertEq(cfg.attester, attester);
        assertEq(cfg.operators.length, 1);
        assertEq(cfg.operators[0], bot);
    }
}

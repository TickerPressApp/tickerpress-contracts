// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {BasketVault} from "../src/BasketVault.sol";
import {BasketRouter} from "../src/BasketRouter.sol";
import {BasketLens} from "../src/BasketLens.sol";
import {SocialLauncher} from "../src/SocialLauncher.sol";

/// @notice Deploys BasketVault, BasketRouter, BasketLens and SocialLauncher, allow-lists the stock
///         tokens, sets their Chainlink feeds, swap targets and bot operators, then starts the two-step
///         ownership handover to OWNER.
///
/// Environment:
///   OWNER                   final owner (a multisig); must call acceptOwnership() on all three
///   FEE_RECIPIENT           receives press fees and protocol fee shares
///   USDG                    USDG address on the chain (checked to have code, logged for the app)
///   ASSETS                  comma-separated stock token addresses
///   FEEDS                   comma-separated Chainlink feeds, same order as ASSETS
///   FEED_MAX_AGE            optional, seconds before a price is stale (default 4 days, for weekends)
///   SWAP_TARGETS            optional, comma-separated DEX routers the BasketRouter may call
///   SEQUENCER_UPTIME_FEED   optional, Chainlink L2 sequencer uptime feed
///   ATTESTER                key that signs social account links for SocialLauncher (keep it apart
///                           from the operator keys)
///   OPERATORS               optional, comma-separated bot keys allowed to press for social accounts
///   LAUNCHER_ETH            optional, wei sent to SocialLauncher for press fees (default 0)
///
/// forge script script/Deploy.s.sol --rpc-url robinhood --account <keystore> --broadcast
contract Deploy is Script {
    struct Config {
        address owner;
        address feeRecipient;
        address usdg;
        address[] assets;
        address[] feeds;
        uint32 feedMaxAge;
        address[] swapTargets;
        address sequencerUptimeFeed;
        address attester;
        address[] operators;
    }

    struct Deployment {
        BasketVault vault;
        BasketRouter router;
        BasketLens lens;
        SocialLauncher launcher;
    }

    error BadConfig(string reason);

    function run() external virtual returns (Deployment memory d) {
        Config memory cfg = configFromEnv();
        uint256 launcherEth = vm.envOr("LAUNCHER_ETH", uint256(0));
        vm.startBroadcast();
        (, address deployer,) = vm.readCallers();
        d = deploy(cfg, deployer);
        if (launcherEth != 0) {
            (bool ok,) = address(d.launcher).call{value: launcherEth}("");
            if (!ok) revert BadConfig("funding SocialLauncher failed");
        }
        vm.stopBroadcast();

        console2.log("BasketVault   ", address(d.vault));
        console2.log("BasketRouter  ", address(d.router));
        console2.log("BasketLens    ", address(d.lens));
        console2.log("SocialLauncher", address(d.launcher));
        console2.log("USDG          ", cfg.usdg);
        if (cfg.owner == deployer) {
            console2.log("Owner (the deployer):", cfg.owner);
        } else {
            console2.log("Pending owner (must acceptOwnership on all four):", cfg.owner);
        }
    }

    function configFromEnv() public view returns (Config memory cfg) {
        cfg.owner = vm.envAddress("OWNER");
        cfg.feeRecipient = vm.envAddress("FEE_RECIPIENT");
        cfg.usdg = vm.envAddress("USDG");
        cfg.assets = vm.envAddress("ASSETS", ",");
        cfg.feeds = vm.envAddress("FEEDS", ",");
        uint256 maxAge = vm.envOr("FEED_MAX_AGE", uint256(4 days));
        if (maxAge == 0 || maxAge > type(uint32).max) revert BadConfig("FEED_MAX_AGE out of range");
        // casting to 'uint32' is safe because the range was checked on the line above
        // forge-lint: disable-next-line(unsafe-typecast)
        cfg.feedMaxAge = uint32(maxAge);
        cfg.swapTargets = vm.envOr("SWAP_TARGETS", ",", new address[](0));
        cfg.sequencerUptimeFeed = vm.envOr("SEQUENCER_UPTIME_FEED", address(0));
        cfg.attester = vm.envAddress("ATTESTER");
        cfg.operators = vm.envOr("OPERATORS", ",", new address[](0));
    }

    /// @param admin The account that sends the configuration calls (the broadcaster in `run`).
    function deploy(Config memory cfg, address admin) public returns (Deployment memory d) {
        _validate(cfg);

        BasketVault vault = new BasketVault(admin, cfg.feeRecipient);
        BasketRouter router = new BasketRouter(vault, admin);
        BasketLens lens = new BasketLens(vault, admin);
        SocialLauncher launcher = new SocialLauncher(vault, admin, cfg.attester);
        d = Deployment(vault, router, lens, launcher);

        for (uint256 i; i < cfg.assets.length; ++i) {
            vault.setAssetAllowed(cfg.assets[i], true);
            lens.setFeed(cfg.assets[i], cfg.feeds[i], cfg.feedMaxAge);
            // Reserve the stock's own ticker so no basket can pose as it.
            try IERC20Metadata(cfg.assets[i]).symbol() returns (string memory ticker) {
                if (vault.isSymbolAvailable(ticker)) vault.reserveSymbol(ticker);
            } catch {}
        }
        for (uint256 i; i < cfg.swapTargets.length; ++i) {
            router.setTargetAllowed(cfg.swapTargets[i], true);
        }
        if (cfg.sequencerUptimeFeed != address(0)) lens.setSequencerUptimeFeed(cfg.sequencerUptimeFeed);
        for (uint256 i; i < cfg.operators.length; ++i) {
            launcher.setOperator(cfg.operators[i], true);
        }

        if (cfg.owner != admin) {
            vault.transferOwnership(cfg.owner);
            router.transferOwnership(cfg.owner);
            lens.transferOwnership(cfg.owner);
            launcher.transferOwnership(cfg.owner);
        }
    }

    function _validate(Config memory cfg) internal view {
        if (cfg.owner == address(0) || cfg.feeRecipient == address(0)) {
            revert BadConfig("owner or fee recipient is zero");
        }
        if (cfg.usdg.code.length == 0) revert BadConfig("USDG has no code");
        if (cfg.attester == address(0)) revert BadConfig("ATTESTER is zero");
        if (cfg.assets.length == 0 || cfg.assets.length != cfg.feeds.length) {
            revert BadConfig("ASSETS and FEEDS differ");
        }
        if (cfg.feedMaxAge == 0) revert BadConfig("FEED_MAX_AGE is zero");
        for (uint256 i; i < cfg.assets.length; ++i) {
            if (cfg.assets[i].code.length == 0) revert BadConfig("an asset has no code");
            if (cfg.feeds[i].code.length == 0) revert BadConfig("a feed has no code");
        }
    }
}

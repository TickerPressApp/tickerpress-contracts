// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {BasketVault} from "../src/BasketVault.sol";
import {BasketLens} from "../src/BasketLens.sol";

/// Presses the first twenty baskets on the live vault, each starting at $10.00 a token.
/// The sender becomes the creator of every basket and pays the press fee for each one.
/// A ticker that is already taken is skipped, so the script can be run again after a partial run.
///
/// forge script script/PressBaskets.s.sol --rpc-url robinhood --account <keystore> --broadcast
/// Env: VAULT, LENS, TICKERS (comma list), ASSETS (comma list, same order as TICKERS)
contract PressBaskets is Script {
    uint256 internal constant START_NAV = 10e18;

    BasketVault internal vault;
    BasketLens internal lens;
    string[] internal tickers;
    address[] internal assets;
    uint256 internal pressed;
    uint256 internal skipped;

    function run() external {
        vault = BasketVault(payable(vm.envAddress("VAULT")));
        lens = BasketLens(vm.envAddress("LENS"));
        tickers = vm.envString("TICKERS", ",");
        assets = vm.envAddress("ASSETS", ",");
        require(tickers.length == assets.length, "TICKERS and ASSETS differ in length");

        vm.startBroadcast();
        _press("GPU", "The Compute Basket", "NVDA:35,AMD:25,TSM:25,ASML:15", 30);
        _press("MAG7", "Magnificent Seven", "AAPL:15,MSFT:15,NVDA:14,GOOGL:14,AMZN:14,META:14,TSLA:14", 20);
        _press("TRSRY", "Bitcoin on the Books", "MSTR:60,COIN:40", 50);
        _press("SHOVEL", "Picks and Shovels", "TSM:40,ASML:40,AMD:20", 35);
        _press("RETAIL", "Retail Favorites", "PLTR:30,TSLA:30,GME:25,COIN:15", 69);
        _press("AIONLY", "AI or Nothing", "NVDA:30,PLTR:30,MSFT:20,META:20", 45);
        _press("CHIPS", "Silicon Only", "NVDA:30,AMD:25,TSM:25,ASML:20", 30);
        _press("CLOUD", "Cloud Landlords", "MSFT:35,AMZN:35,GOOGL:30", 25);
        _press("ADS", "Attention Economy", "GOOGL:50,META:50", 20);
        _press("MEME", "Diamond Hands", "GME:40,TSLA:30,PLTR:30", 80);
        _press("SAFE", "Index Hugger", "SPY:60,QQQ:40", 10);
        _press("ROBOT", "Robotaxi Race", "TSLA:60,NVDA:25,GOOGL:15", 40);
        _press("DEGEN", "Crypto Proxy", "COIN:45,MSTR:45,TSLA:10", 60);
        _press("FAANG", "Old Guard", "META:25,AAPL:25,AMZN:25,GOOGL:25", 15);
        _press("ABROAD", "Beyond the US", "TSM:50,ASML:50", 25);
        _press("BARBEL", "The Barbell", "SPY:50,NVDA:25,MSTR:25", 30);
        _press("PHONE", "In Your Pocket", "AAPL:40,GOOGL:30,TSM:30", 20);
        _press("INTEL", "Data and Defense", "PLTR:50,MSFT:30,AMZN:20", 35);
        _press("SHOP", "Checkout Line", "AMZN:60,META:20,GOOGL:20", 25);
        _press("ELON", "One-Man Index", "TSLA:70,NVDA:30", 50);
        vm.stopBroadcast();

        console2.log("pressed", pressed, "skipped", skipped);
    }

    /// `mix` is "TICKER:percent,TICKER:percent"; the percents must add up to 100.
    function _press(string memory symbol, string memory name, string memory mix, uint256 feeBps) internal {
        if (!vault.isSymbolAvailable(symbol)) {
            console2.log("skip, ticker taken:", symbol);
            ++skipped;
            return;
        }
        string[] memory parts = vm.split(mix, ",");
        address[] memory a = new address[](parts.length);
        uint256[] memory w = new uint256[](parts.length);
        uint256 total;
        for (uint256 i; i < parts.length; ++i) {
            string[] memory kv = vm.split(parts[i], ":");
            a[i] = _asset(kv[0]);
            w[i] = vm.parseUint(kv[1]) * 100;
            total += w[i];
        }
        require(total == 10_000, string.concat(symbol, ": weights do not add up to 100"));
        uint256[] memory units = lens.unitsForWeights(a, w, START_NAV);
        (uint256 id, address token) = vault.createBasket{value: vault.pressFee()}(name, symbol, a, units, feeBps);
        console2.log(symbol, id, token);
        ++pressed;
    }

    function _asset(string memory ticker) internal view returns (address) {
        bytes32 k = keccak256(bytes(ticker));
        for (uint256 i; i < tickers.length; ++i) {
            if (keccak256(bytes(tickers[i])) == k) return assets[i];
        }
        revert(string.concat(ticker, " is not in TICKERS"));
    }
}

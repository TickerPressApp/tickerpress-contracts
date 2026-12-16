// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {BasketLens} from "../src/BasketLens.sol";
import {BaseTest} from "./Base.t.sol";
import {MockAggregator} from "./mocks/Mocks.sol";

contract BasketLensTest is BaseTest {
    BasketLens internal lens;
    MockAggregator internal nvdaFeed; // 8 decimals, like most Chainlink USD feeds
    MockAggregator internal tslaFeed; // 8 decimals
    MockAggregator internal uberFeed; // 20 decimals, to exercise the scale-down path
    uint256 internal id;

    function setUp() public override {
        super.setUp();
        vm.warp(1_800_000_000);
        lens = new BasketLens(vault, owner);
        nvdaFeed = new MockAggregator(8, 200e8);
        tslaFeed = new MockAggregator(8, 400e8);
        uberFeed = new MockAggregator(20, 100e20);
        vm.startPrank(owner);
        lens.setFeed(address(nvda), address(nvdaFeed), 1 days);
        lens.setFeed(address(tsla), address(tslaFeed), 1 days);
        lens.setFeed(address(uber), address(uberFeed), 1 days);
        vm.stopPrank();
        (id,) = _create(0);
    }

    function test_priceUSD_scalesTo18Decimals() public view {
        assertEq(lens.priceUSD(address(nvda)), 200e18);
        assertEq(lens.priceUSD(address(uber)), 100e18);
    }

    function test_navUSD_sumsHoldingsPerShare() public view {
        // 0.02 * 200 + 0.01 * 400 + 0.035 * 100
        assertEq(lens.navUSD(id), 11.5e18);
    }

    function test_weightsBps() public view {
        uint256[] memory w = lens.weightsBps(id);
        assertEq(w[0], 3478); // 4 / 11.5
        assertEq(w[1], 3478);
        assertEq(w[2], 3043); // 3.5 / 11.5
    }

    function test_unitsForWeights_matchesAppConvention() public view {
        uint256[] memory weights = new uint256[](3);
        weights[0] = 4000;
        weights[1] = 3500;
        weights[2] = 2500;
        uint256[] memory units = lens.unitsForWeights(_assets3(), weights, 10e18); // $10 per share
        assertEq(units[0], 0.02e18); // $4 of NVDA
        assertEq(units[1], 0.00875e18); // $3.50 of TSLA
        assertEq(units[2], 0.025e6); // $2.50 of UBER, 6 decimals
    }

    function test_unitsForWeights_rejectsBadWeights() public {
        uint256[] memory weights = new uint256[](3);
        weights[0] = 5000;
        weights[1] = 3000;
        weights[2] = 1000;
        vm.expectRevert(BasketLens.InvalidWeights.selector);
        lens.unitsForWeights(_assets3(), weights, 10e18);

        weights[0] = 7000;
        weights[2] = 0;
        vm.expectRevert(BasketLens.InvalidWeights.selector);
        lens.unitsForWeights(_assets3(), weights, 10e18);

        vm.expectRevert(BasketLens.LengthMismatch.selector);
        lens.unitsForWeights(_assets3(), new uint256[](2), 10e18);
    }

    function test_unitsForWeights_rejectsZeroUnits() public {
        uint256[] memory weights = new uint256[](3);
        weights[0] = 9998;
        weights[1] = 1;
        weights[2] = 1;
        // With a tiny NAV, 1 bp of UBER is worth less than one raw unit (6 decimals).
        vm.expectRevert(abi.encodeWithSelector(BasketLens.ZeroUnits.selector, address(uber)));
        lens.unitsForWeights(_assets3(), weights, 1e9);
    }

    function test_stalePriceReverts() public {
        vm.warp(block.timestamp + 1 days + 1);
        vm.expectRevert(
            abi.encodeWithSelector(BasketLens.StalePrice.selector, address(nvda), block.timestamp - 1 days - 1)
        );
        lens.priceUSD(address(nvda));
        vm.expectRevert();
        lens.navUSD(id);
    }

    function test_badPriceReverts() public {
        nvdaFeed.set(0, block.timestamp);
        vm.expectRevert(abi.encodeWithSelector(BasketLens.InvalidPrice.selector, address(nvda), int256(0)));
        lens.priceUSD(address(nvda));
        nvdaFeed.set(-1, block.timestamp);
        vm.expectRevert(abi.encodeWithSelector(BasketLens.InvalidPrice.selector, address(nvda), int256(-1)));
        lens.priceUSD(address(nvda));
        nvdaFeed.set(200e8, 0);
        vm.expectRevert(abi.encodeWithSelector(BasketLens.StalePrice.selector, address(nvda), 0));
        lens.priceUSD(address(nvda));
    }

    function test_missingFeedReverts() public {
        vm.expectRevert(abi.encodeWithSelector(BasketLens.FeedNotSet.selector, address(usdg)));
        lens.priceUSD(address(usdg));
    }

    function test_sequencerCheck() public {
        MockAggregator seq = new MockAggregator(0, 0); // 0 = sequencer up, started now
        vm.prank(owner);
        lens.setSequencerUptimeFeed(address(seq));

        vm.expectRevert(BasketLens.SequencerDown.selector); // still inside the grace period
        lens.priceUSD(address(nvda));

        vm.warp(block.timestamp + 2 hours);
        nvdaFeed.set(200e8, block.timestamp);
        assertEq(lens.priceUSD(address(nvda)), 200e18);

        seq.set(1, block.timestamp); // 1 = down
        vm.expectRevert(BasketLens.SequencerDown.selector);
        lens.priceUSD(address(nvda));
    }

    function test_admin() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        lens.setFeed(address(nvda), address(nvdaFeed), 1 days);

        vm.startPrank(owner);
        vm.expectRevert(BasketLens.InvalidMaxAge.selector);
        lens.setFeed(address(nvda), address(nvdaFeed), 0);
        vm.expectRevert(BasketLens.ZeroAddress.selector);
        lens.setFeed(address(0), address(nvdaFeed), 1 days);
        lens.setFeed(address(nvda), address(0), 0); // removal
        vm.expectRevert(BasketLens.RenounceDisabled.selector);
        lens.renounceOwnership();
        vm.stopPrank();

        vm.expectRevert(abi.encodeWithSelector(BasketLens.FeedNotSet.selector, address(nvda)));
        lens.priceUSD(address(nvda));
    }
}

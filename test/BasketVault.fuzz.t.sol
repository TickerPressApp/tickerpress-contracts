// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {BasketVault} from "../src/BasketVault.sol";
import {BasketToken} from "../src/BasketToken.sol";
import {BaseTest} from "./Base.t.sol";

/// Random sequences of mints and redeems by several holders. After every step each asset the vault
/// holds for the basket must cover what all outstanding shares can claim, and the vault's real
/// balances must cover everything it has accounted for.
contract BasketVaultFuzzTest is BaseTest {
    address[3] internal actors;

    function setUp() public override {
        super.setUp();
        actors = [alice, bob, makeAddr("carol")];
    }

    function testFuzz_holdingsAlwaysCoverSupply(
        uint256 seed,
        uint256 creatorFeeBps,
        uint256 protocolFeeBps,
        uint256 unitsNvda,
        uint256 unitsUber
    ) public {
        creatorFeeBps = bound(creatorFeeBps, 0, 100);
        protocolFeeBps = bound(protocolFeeBps, 0, 50);
        uint256[] memory units = new uint256[](3);
        units[0] = bound(unitsNvda, 1, 1e24); // 18 decimals, from 1 wei
        units[1] = 3; // a deliberately awkward tiny unit
        units[2] = bound(unitsUber, 1, 1e12); // 6 decimals

        vm.prank(owner);
        vault.setProtocolFeeBps(protocolFeeBps);
        (uint256 id, BasketToken token) = _create("FUZZ", _assets3(), units, creatorFeeBps);

        uint256[3] memory paidIn;
        uint256[3] memory paidOut;
        address[] memory assets = _assets3();

        for (uint256 step; step < 24; ++step) {
            uint256 r = uint256(keccak256(abi.encode(seed, step)));
            address actor = actors[r % 3];
            if ((r >> 8) % 3 != 0) {
                uint256 shares = bound(r >> 16, 1, 1e24);
                uint256[] memory amounts = _fund(actor, id, shares);
                vm.prank(actor);
                vault.mint(id, shares, actor);
                for (uint256 i; i < 3; ++i) {
                    paidIn[i] += amounts[i];
                }
            } else {
                // Holders include the creator and treasury, who also redeem fee shares sometimes.
                address holder = (r >> 200) % 4 == 0 ? ((r >> 210) % 2 == 0 ? creator : treasury) : actor;
                uint256 bal = token.balanceOf(holder);
                if (bal == 0) continue;
                uint256 shares = bound(r >> 16, 1, bal);
                uint256[] memory before = new uint256[](3);
                for (uint256 i; i < 3; ++i) {
                    before[i] = IERC20(assets[i]).balanceOf(holder);
                }
                vm.prank(holder);
                try vault.redeem(id, shares, holder) returns (uint256[] memory amounts) {
                    for (uint256 i; i < 3; ++i) {
                        paidOut[i] += amounts[i];
                        assertEq(IERC20(assets[i]).balanceOf(holder) - before[i], amounts[i]);
                    }
                } catch (bytes memory reason) {
                    // forge-lint: disable-next-line(unsafe-typecast)
                    assertEq(bytes4(reason), BasketVault.NothingToRedeem.selector);
                }
            }
            _checkInvariants(id, token, units, assets);
        }

        for (uint256 i; i < 3; ++i) {
            assertEq(vault.holdings(id, assets[i]), paidIn[i] - paidOut[i]);
        }
    }

    function _checkInvariants(uint256 id, BasketToken token, uint256[] memory units, address[] memory assets)
        internal
        view
    {
        uint256 supply = token.totalSupply();
        for (uint256 i; i < 3; ++i) {
            uint256 held = vault.holdings(id, assets[i]);
            uint256 claimable = Math.mulDiv(units[i], supply, 1e18, Math.Rounding.Ceil);
            assertGe(held, claimable, "holdings below what outstanding shares can claim");
            assertEq(vault.accounted(assets[i]), held, "accounted out of sync");
            assertGe(IERC20(assets[i]).balanceOf(address(vault)), vault.accounted(assets[i]), "vault short");
        }
    }
}

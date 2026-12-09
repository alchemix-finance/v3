// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.28;

import {HardenedInvariantsTest} from "./HardenedInvariantsTest.sol";

/// @dev Exercise the existing stateful accounting properties with nonzero rebates,
/// including repayment-funded claims, vault price changes, and borrower synchronization.
/// Uses the baseline interval-average collateral tolerance; it does not assert
/// that per-account costs are independent of synchronization timing.
/// Isolate external calls so VaultV2's transient asset cache observes injected losses.
/// forge-config: default.isolate = true
contract BorrowerRebateInvariantsTest is HardenedInvariantsTest {
    function setUp() public override {
        super.setUp();
        vm.prank(alOwner);
        transmuterLogic.setTransmutationFee(100);
        _seedRebateCriticalPaths();
    }

    /// @dev Random handlers need not produce an unhealthy borrower. Seed a real
    /// liquidation and inventory-funded rebate before exploring the random suffix.
    function _seedRebateCriticalPaths() internal {
        handler.simulateYield(100);
        handler.depositCollateral(1000e18, 0);
        uint256 tokenId = _tokenId(handler.actorAt(0));
        assertGt(tokenId, 0, "seed deposit skipped");
        handler.borrowCollateral(alchemist.getMaxBorrowable(tokenId) * 999 / 1000, 0);
        handler.repayDebtViaBurn(1e18, 0);
        assertGt(handler.ghostBurnRepays(), 0, "seed burn repayment skipped");
        _assertSeedAccounting();

        // Four bounded 2% losses push this near-limit borrower below the
        // liquidation threshold while leaving enough backing for a real claim.
        for (uint256 i; i < 4; ++i) {
            handler.simulateValueLoss(200);
        }
        handler.triggerLiquidation(0);
        assertGt(handler.ghostLiquidationSuccesses(), 0, "seed liquidation made no progress");
        _assertSeedAccounting();

        handler.transmuterStake(10e18, 0);
        handler.transmuterClaim(0);
        handler.pokeAll();
        assertGt(handler.ghostClaims(), 0, "seed claim skipped");
        assertGt(alchemist.pendingRebateShares(), 0, "seed claim must fund rebate carry");
        assertGt(vault.balanceOf(vault.performanceFeeRecipient()), 0, "seed yield must crystallize performance fees");
        _assertSeedAccounting();
    }

    function _assertSeedAccounting() internal {
        invariantStorageDebtConsistency();
        invariantMYTTokenAccounting();
        invariantNoOrphanedEarmarks();
        invariantGhostMirrorsProtocolTotals();
    }
}

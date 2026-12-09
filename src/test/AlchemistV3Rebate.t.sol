// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.28;

import {AlchemistV3TestBase} from "./AlchemistV3.t.sol";
import {AlchemistNFTHelper} from "./libraries/AlchemistNFTHelper.sol";
import {ITransmuter} from "../interfaces/ITransmuter.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Unauthorized, IllegalArgument} from "../base/Errors.sol";

/// @dev Unit-level earmark control; integration tests use the real staking graph.
contract AlchemistV3RebateTest is AlchemistV3TestBase {
    address internal constant ALICE = address(0xbeef);
    address internal constant BOB = address(0xdad);
    address internal constant CLAIMANT = address(0xC1A1);

    function test_Rebate_DonationIsFundedAndDoesNotAssignCollateral() external {
        uint256 id = _open(ALICE, 100e18);
        uint256 physicalBefore = vault.balanceOf(address(alchemist));
        uint256 ownedBefore = alchemist.getTotalDeposited();
        _donate(20e18);
        assertEq(vault.balanceOf(address(alchemist)), physicalBefore + 20e18);
        assertEq(alchemist.pendingRebateShares(), 20e18);
        assertEq(alchemist.getTotalDeposited(), ownedBefore);
        (uint256 collateral, uint256 debt,) = alchemist.getCDP(id);
        assertEq(collateral, 1000e18);
        assertEq(debt, 100e18);
        _assertPhysicalAccounting();
    }

    function test_Rebate_OnlyTransmuterCanDonateOrRedeem() external {
        vm.expectRevert(Unauthorized.selector);
        alchemist.donateRebate(1);
        vm.expectRevert(Unauthorized.selector);
        alchemist.redeemWithRebate(1, 0);
        vm.expectRevert(Unauthorized.selector);
        alchemist.releaseRebateCover(1);
        vm.expectRevert(IllegalArgument.selector);
        vm.prank(address(transmuterLogic));
        alchemist.redeemWithRebate(0, 1e18 + 1);
    }

    function test_Rebate_DonationWithoutFundingReverts() external {
        vm.expectRevert();
        vm.prank(address(transmuterLogic));
        alchemist.donateRebate(1e18);
        assertEq(alchemist.pendingRebateShares(), 0);
    }

    function test_Rebate_ResidualCoverCannotSpendBorrowerCollateral() external {
        uint256 id = _open(ALICE, 100e18);
        _donate(20e18);
        vm.prank(address(transmuterLogic));
        uint256 released = alchemist.releaseRebateCover(100e18);
        assertEq(released, 20e18);
        assertEq(alchemist.pendingRebateShares(), 0);
        assertEq(vault.balanceOf(address(transmuterLogic)), 20e18);
        (uint256 collateral, uint256 debt,) = alchemist.getCDP(id);
        assertEq(collateral, 1000e18);
        assertEq(debt, 100e18);
        _assertPhysicalAccounting();
    }

    function test_Rebate_ZeroRatioMatchesLegacy() external {
        uint256 id = _open(ALICE, 100e18);
        _earmarkAll(id);
        uint256 snapshot = vm.snapshotState();
        vm.prank(address(transmuterLogic));
        uint256 legacySent = alchemist.redeem(40e18);
        (uint256 legacyCollateral, uint256 legacyDebt,) = alchemist.getCDP(id);
        uint256 legacyPhysical = vault.balanceOf(address(alchemist));
        assertTrue(vm.revertToState(snapshot));
        vm.prank(address(transmuterLogic));
        (uint256 sent, uint256 retained, uint256 debtRetired) = alchemist.redeemWithRebate(40e18, 0);
        (uint256 collateral, uint256 debt,) = alchemist.getCDP(id);
        assertEq(sent, legacySent);
        assertEq(retained, 0);
        assertEq(debtRetired, 100e18 - legacyDebt);
        assertEq(collateral, legacyCollateral);
        assertEq(debt, legacyDebt);
        assertEq(vault.balanceOf(address(alchemist)), legacyPhysical);
    }

    function test_Rebate_AppliesToActualClampedDebt() external {
        uint256 id = _open(ALICE, 100e18);
        _earmarkAll(id);
        (uint256 sent, uint256 retained, uint256 retired) = _redeem(250e18, 0.2e18);
        assertEq(retired, 100e18);
        assertEq(retained, 20e18);
        assertEq(sent, 80e18);
        (uint256 collateral, uint256 debt,) = alchemist.getCDP(id);
        assertApproxEqAbs(collateral, 920e18, 1);
        assertEq(debt, 0);
        _assertPhysicalAccounting();
    }

    function test_Rebate_CarryOffsetsPrincipalAndDaoFeeUsesNetPayout() external {
        uint256 id = _open(ALICE, 100e18);
        _earmarkAll(id);
        _donate(20e18);
        vm.prank(alOwner);
        alchemist.setProtocolFee(250);
        uint256 receiverBefore = vault.balanceOf(protocolFeeReceiver);
        (uint256 sent, uint256 retained, uint256 retired) = _redeem(100e18, 0.1e18);
        assertEq(sent, 90e18);
        assertEq(retained, 10e18);
        assertEq(retired, 100e18);
        assertEq(vault.balanceOf(protocolFeeReceiver) - receiverBefore, 2.25e18);
        assertEq(alchemist.pendingRebateShares(), 0);
        (uint256 collateral, uint256 debt,) = alchemist.getCDP(id);
        assertApproxEqAbs(collateral, 927.75e18, 1);
        assertEq(debt, 0);
        _assertPhysicalAccounting();
    }

    function testFuzz_Rebate_CarryIsBoundedAndDoesNotFundDao(uint96 rawCarry, uint64 rawRatio) external {
        uint256 carry = bound(rawCarry, 0, 200e18);
        uint256 ratio = bound(rawRatio, 0, 1e18);
        uint256 id = _open(ALICE, 100e18);
        _earmarkAll(id);
        _donate(carry);
        vm.prank(alOwner);
        alchemist.setProtocolFee(250);
        uint256 physicalBefore = vault.balanceOf(address(alchemist));
        (uint256 sent, uint256 retained, uint256 retired) = _redeem(100e18, ratio);
        uint256 used = carry < sent ? carry : sent;
        uint256 dao = sent * 250 / BPS;
        assertEq(retired, 100e18);
        assertEq(retained + sent, 100e18);
        assertEq(alchemist.pendingRebateShares(), carry - used);
        assertEq(physicalBefore - vault.balanceOf(address(alchemist)), sent + dao);
        (uint256 collateral, uint256 debt,) = alchemist.getCDP(id);
        assertApproxEqAbs(collateral, 1000e18 - sent + used - dao, 1);
        assertEq(debt, 0);
        _assertPhysicalAccounting();
    }

    function test_Rebate_ZeroCollateralCostStillRetiresDebtAcrossEpoch() external {
        uint256 id = _open(ALICE, 100e18);
        _earmarkAll(id);
        _donate(150e18);
        _redeem(100e18, 0);
        (uint256 collateral, uint256 debt,) = alchemist.getCDP(id);
        assertEq(collateral, 1000e18);
        assertEq(debt, 0);
        assertEq(alchemist.pendingRebateShares(), 50e18);

        // Legacy average accounting needs a checkpoint before later redemptions
        // with a different cost; this test does not assume poke independence.
        alchemist.poke(id);

        uint256 secondId = _open(BOB, 100e18);
        _earmarkAll(secondId);
        _redeem(100e18, 0);
        (uint256 secondCollateral, uint256 secondDebt,) = alchemist.getCDP(secondId);
        assertApproxEqAbs(secondCollateral, 950e18, 1);
        assertEq(secondDebt, 0);
        assertEq(alchemist.pendingRebateShares(), 0);
        (collateral, debt,) = alchemist.getCDP(id);
        assertEq(collateral, 1000e18);
        assertEq(debt, 0);
        _assertPhysicalAccounting();
    }

    function test_Rebate_NoActualRedemptionLeavesCarryUntouched() external {
        _open(ALICE, 100e18);
        _donate(20e18);
        uint256 beforeShares = vault.balanceOf(address(alchemist));
        (uint256 sent, uint256 retained, uint256 retired) = _redeem(100e18, 0.1e18);
        assertEq(sent + retained + retired, 0);
        assertEq(alchemist.pendingRebateShares(), 20e18);
        assertEq(vault.balanceOf(address(alchemist)), beforeShares);
        _assertPhysicalAccounting();
    }

    function test_Rebate_LegacyAverageDocumentsPokeTimingLimitation() external {
        uint256 snapshot = vm.snapshotState();
        (uint256 eagerAlice, uint256 eagerBob) = _replay(true);
        assertTrue(vm.revertToState(snapshot));
        (uint256 staleAlice, uint256 staleBob) = _replay(false);
        // A stale Alice pays 75/125 of the combined 90-MYT cost, rather than
        // 45 for the first event plus 15 for the second. This inherited timing
        // dependence is not corrected by the borrower-rebate feature.
        assertApproxEqAbs(staleAlice - eagerAlice, 6e18, 3);
        assertApproxEqAbs(staleBob, eagerBob, 2);
    }

    function _replay(bool eager) internal returns (uint256 aliceCollateral, uint256 bobCollateral) {
        uint256 alice = _open(ALICE, 100e18);
        _earmarkAll(alice);
        _redeem(50e18, 0.1e18); // Alice funds 45, retaining 50 earmarked debt.
        if (eager) alchemist.poke(alice);
        uint256 bob = _open(BOB, 100e18);
        _earmarkAll(bob);
        _donate(15e18);
        _redeem(75e18, 0.2e18); // 60 sent less 15 carry: 45 net borrower cost.
        (aliceCollateral,,) = alchemist.getCDP(alice);
        (bobCollateral,,) = alchemist.getCDP(bob);
        assertApproxEqAbs(aliceCollateral, eager ? 940e18 : 946e18, 3);
        assertApproxEqAbs(bobCollateral, 970e18, 3);
        // Global borrower cost is still exactly 90 MYT in both histories.
        // Stale per-account projections can differ from that global total.
        assertEq(alchemist.getTotalDeposited(), 1910e18);
        _assertPhysicalAccounting();
    }

    function _open(address user, uint256 debt) internal returns (uint256 id) {
        vm.startPrank(user);
        IERC20(address(vault)).approve(address(alchemist), type(uint256).max);
        alchemist.deposit(1000e18, user, 0);
        id = AlchemistNFTHelper.getFirstTokenId(user, address(alchemistNFT));
        alchemist.mint(id, debt, user);
        vm.stopPrank();
    }

    function _earmarkAll(uint256 id) internal {
        vm.mockCall(address(transmuterLogic), abi.encodeWithSelector(ITransmuter.queryGraph.selector), abi.encode(type(uint256).max));
        vm.warp(vm.getBlockTimestamp() + 1);
        alchemist.poke(id);
    }

    function _donate(uint256 shares) internal {
        vm.prank(ALICE);
        IERC20(address(vault)).transfer(address(transmuterLogic), shares);
        vm.startPrank(address(transmuterLogic));
        IERC20(address(vault)).approve(address(alchemist), shares);
        alchemist.donateRebate(shares);
        alchemist.setTransmuterTokenBalance(vault.balanceOf(address(transmuterLogic)));
        vm.stopPrank();
    }

    function _redeem(uint256 amount, uint256 ratio) internal returns (uint256 sent, uint256 retained, uint256 retired) {
        vm.startPrank(address(transmuterLogic));
        (sent, retained, retired) = alchemist.redeemWithRebate(amount, ratio);
        alchemist.reduceSyntheticsIssued(retired);
        IERC20(address(vault)).transfer(CLAIMANT, sent);
        alchemist.setTransmuterTokenBalance(vault.balanceOf(address(transmuterLogic)));
        vm.stopPrank();
    }

    function _assertPhysicalAccounting() internal view {
        assertEq(vault.balanceOf(address(alchemist)), alchemist.getTotalDeposited() + alchemist.pendingRebateShares());
    }
}

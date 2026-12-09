// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {AlchemistV3} from "../AlchemistV3.sol";
import {AlchemistV3Position} from "../AlchemistV3Position.sol";
import {Transmuter} from "../Transmuter.sol";
import {AlchemistInitializationParams} from "../interfaces/IAlchemistV3.sol";
import {ITransmuter} from "../interfaces/ITransmuter.sol";
import {AlchemicTokenV3} from "./mocks/AlchemicTokenV3.sol";

contract RebateIntegrationToken is ERC20 {
    uint8 private immutable tokenDecimals;

    constructor(uint8 decimals_) ERC20("Collateral", "COL") {
        tokenDecimals = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return tokenDecimals;
    }
}

/// @dev Native collateral units per whole share; shares always have 18 decimals.
contract RebateIntegrationVault is ERC20 {
    address public immutable asset;
    uint256 public assetsPerShare;

    constructor(address asset_, uint256 rate_) ERC20("Rebate test MYT", "MYT") {
        asset = asset_;
        assetsPerShare = rate_;
    }

    function setAssetsPerShare(uint256 value) external {
        require(value != 0);
        assetsPerShare = value;
    }

    function mint(address recipient, uint256 amount) external {
        _mint(recipient, amount);
    }

    function convertToAssets(uint256 shares) external view returns (uint256) {
        return shares * assetsPerShare / 1e18;
    }

    function convertToShares(uint256 assets) external view returns (uint256) {
        return assets * 1e18 / assetsPerShare;
    }
}

/// @dev Both protocol contracts are real. Only the MYT conversion surface is controlled.
contract AlchemistV3RebateIntegrationTest is Test {
    address private constant ALICE = address(0xa11ce);
    address private constant DAO = address(0xfee);
    uint256 private constant DURATION = 100 seconds;

    RebateIntegrationVault private vault;
    AlchemicTokenV3 private synthetic;
    AlchemistV3 private alchemist;
    Transmuter private transmuter;
    uint256 private positionId;

    function setUp() public {
        vm.roll(1000);
        vm.warp(1000);
        _deploy(18);
        positionId = _open(2000e18, 1000e18);
    }

    function test_RebateIntegration_FreshClaimRetiresGrossDebtAndChargesNetCollateral() public {
        _claimFunding(0);
    }

    function test_RebateIntegration_MixedClaimDonatesOnlyInventoryFee() public {
        _claimFunding(40e18);
    }

    function test_RebateIntegration_InventoryClaimFundsSeparateReserve() public {
        _claimFunding(100e18);
    }

    function testFuzz_RebateIntegration_FundingConservation(uint8 repaidWholeDebt) public {
        _claimFunding(bound(repaidWholeDebt, 0, 100) * 1e18);
    }

    function test_RebateIntegration_SixDecimalCollateralUsesDebtUnits() public {
        _deploy(6);
        positionId = _open(2000e18, 1000e18);
        _claimFunding(40e18);
    }

    function test_RebateIntegration_BorrowerAndDaoFeeSplit() public {
        transmuter.setRebateBps(8000);
        _stake(100e18);
        _advance(DURATION);
        vm.prank(ALICE);
        (uint256 payout, uint256 fee, uint256 returned,) = transmuter.claimRedemption(1);
        assertEq(payout, 99e18);
        assertEq(fee, 1e18);
        assertEq(returned, 0);
        assertEq(vault.balanceOf(DAO), 2e17);
        _assertBorrower(19_008e17, 900e18);
        _assertConservation();
    }

    function test_RebateIntegration_ProtocolFeeUsesNetFreshPayout() public {
        alchemist.setProtocolFee(25);
        _stake(100e18);
        _advance(DURATION);
        vm.prank(ALICE);
        (uint256 payout, uint256 fee,,) = transmuter.claimRedemption(1);
        uint256 protocolFee = 99e18 * 25 / 10_000;
        assertEq(payout, 99e18);
        assertEq(fee, 1e18);
        assertEq(vault.balanceOf(DAO), protocolFee);
        _assertBorrower(2000e18 - payout - protocolFee, 900e18);
        _assertConservation();
    }

    function test_RebateIntegration_SpentCoverStaysFixedWhileReserveReprices() public {
        _claimFunding(100e18);
        vault.setAssetsPerShare(5e17);
        _stake(100e18);
        _advance(DURATION);
        vm.prank(ALICE);
        (uint256 payout, uint256 fee, uint256 returned,) = transmuter.claimRedemption(2);
        assertEq(payout, 198e18);
        assertEq(fee, 2e18);
        assertEq(returned, 0);
        // Prior inventory covered 100 debt, independent of its later price. Its fee
        // funded one reserve share, now worth 0.5 debt, which pays one payout share.
        _assertBorrower(1803e18, 800e18);
        assertEq(alchemist.pendingRebateShares(), 0);
        assertEq(alchemist.totalSyntheticsIssued(), 800e18);
        _assertConservation();
    }

    function test_RebateIntegration_CarryDoesNotPayProtocolFee() public {
        _claimFunding(100e18);
        alchemist.setProtocolFee(25);
        _stake(100e18);
        _advance(DURATION);
        vm.prank(ALICE);
        (uint256 payout,,,) = transmuter.claimRedemption(2);
        uint256 protocolFee = 99e18 * 25 / 10_000;
        assertEq(payout, 99e18);
        assertEq(vault.balanceOf(DAO), protocolFee);
        _assertBorrower(2000e18 - 98e18 - protocolFee, 800e18);
        assertEq(alchemist.pendingRebateShares(), 0);
        _assertConservation();
    }

    function test_RebateIntegration_EarlyExitReturnsUnvestedPrincipal() public {
        _stake(100e18);
        _advance(DURATION / 2);
        vm.prank(ALICE);
        (uint256 payout, uint256 fee, uint256 returned, uint256 exitFee) = transmuter.claimRedemption(1);
        assertEq(payout, 495e17);
        assertEq(fee, 5e17);
        assertEq(returned, 50e18);
        assertEq(exitFee, 0);
        assertEq(alchemist.totalSyntheticsIssued(), 950e18);
        _assertBorrower(19_505e17, 950e18);
        _assertConservation();
    }

    function test_RebateIntegration_EarmarkClampReturnsUncoveredSynthetics() public {
        _stake(100e18);
        _advance(DURATION);
        // Restrict this dependency to reproduce a claim exceeding live earmarked
        // debt; redemption and claim settlement still execute on the real contracts.
        vm.mockCall(address(transmuter), abi.encodeWithSelector(ITransmuter.queryGraph.selector), abi.encode(40e18));
        vm.prank(ALICE);
        (uint256 payout, uint256 fee, uint256 returned,) = transmuter.claimRedemption(1);
        vm.clearMockedCalls();
        assertApproxEqAbs(payout, 396e17, 2);
        assertApproxEqAbs(fee, 4e17, 1);
        assertApproxEqAbs(returned, 60e18, 1);
        assertApproxEqAbs(alchemist.totalSyntheticsIssued(), 960e18, 1);
        _assertBorrower(19_604e17, 960e18);
        _assertConservation();
    }

    function test_RebateIntegration_InsolvencyBurnsHaircutAndFeesOnlyCoveredValue() public {
        _deploy(18);
        positionId = _open(200e18, 100e18);
        _stake(100e18);
        vault.setAssetsPerShare(25e16);
        _advance(DURATION);
        vm.prank(ALICE);
        (uint256 payout, uint256 fee, uint256 returned,) = transmuter.claimRedemption(1);
        // Backing is 50 debt, or 200 shares: the fee is two shares, not four.
        assertEq(payout, 198e18);
        assertEq(fee, 2e18);
        assertEq(returned, 0);
        assertEq(alchemist.totalSyntheticsIssued(), 0);
        assertEq(synthetic.totalSupply(), 0);
        _assertBorrower(2e18, 50e18);
        _assertConservation();
    }

    function test_RebateIntegration_ReserveCountsOnceInInsolventBacking() public {
        _deploy(18);
        positionId = _open(200e18, 100e18);
        _donate(20e18);
        _stake(100e18);
        vault.setAssetsPerShare(25e16);
        _advance(DURATION);
        vm.prank(ALICE);
        (uint256 payout, uint256 fee, uint256 returned,) = transmuter.claimRedemption(1);
        // 220 total shares back 55 debt. Counting reserve zero or twice would
        // instead pay 198 or 237.6 shares, respectively, before availability clamps.
        assertApproxEqAbs(payout, 2178e17, 32);
        assertApproxEqAbs(fee, 22e17, 1);
        assertEq(returned, 0);
        assertEq(alchemist.pendingRebateShares(), 0);
        assertApproxEqAbs(alchemist.getTotalDeposited(), 22e17, 32);
        assertApproxEqAbs(alchemist.totalDebt(), 45e18, 8);
        assertEq(alchemist.totalSyntheticsIssued(), 0);
        _assertConservation();
    }

    function test_RebateIntegration_FullWipeSurplusBacksRemainingSynthetics() public {
        _assertFullWipeSurplus(100);
    }

    function test_RebateIntegration_FullFeeDoesNotRetainFullWipeSurplus() public {
        _assertFullWipeSurplus(10_000);
    }

    function test_RebateIntegration_ReserveCoversClaimsAfterAllBorrowerDebtIsRepaid() public {
        _repay(1000e18);
        assertEq(alchemist.totalDebt(), 0);
        _stake(100e18);
        _advance(DURATION);
        vm.prank(ALICE);
        (uint256 firstPayout,,,) = transmuter.claimRedemption(1);
        assertEq(firstPayout, 99e18);
        assertEq(alchemist.pendingRebateShares(), 1e18);
        assertEq(vault.balanceOf(address(transmuter)), 900e18);
        assertEq(alchemist.totalSyntheticsIssued(), 900e18);
        assertEq(alchemist.totalDebt(), 0);

        vault.setAssetsPerShare(5e17);
        _stake(900e18);
        _advance(DURATION);
        vm.prank(ALICE);
        (uint256 secondPayout, uint256 fee, uint256 returned,) = transmuter.claimRedemption(2);

        // Backing is 450.5 debt: all 900 inventory shares plus the one reserve
        // share. No borrower debt remains for redeemWithRebate to retire.
        // The rounded insolvency ratio may leave sub-1024-wei share dust.
        assertApproxEqAbs(secondPayout, 89_199e16, 1024);
        assertApproxEqAbs(fee, 901e16, 16);
        assertEq(returned, 0, "funded reserve must not strand outstanding synthetics");
        assertEq(alchemist.totalDebt(), 0);
        assertEq(alchemist.cumulativeEarmarked(), 0);
        assertEq(alchemist.totalSyntheticsIssued(), 0);
        assertEq(transmuter.totalLocked(), 0);
        assertEq(vault.balanceOf(address(transmuter)), 0);
        assertApproxEqAbs(alchemist.pendingRebateShares(), 901e16, 1024);
        _assertBorrower(2000e18, 0);
        // Moving reserve out and donating the fee back must not create cover twice.
        assertEq(vault.balanceOf(ALICE) + vault.balanceOf(DAO) + alchemist.pendingRebateShares(), 1000e18);
        _assertConservation();
    }

    function _assertFullWipeSurplus(uint256 feeBps) private {
        transmuter.setTransmutationFee(feeBps);
        uint256 claimAmount = 1000e18 - 200;
        _stake(claimAmount);
        _advance(DURATION);
        vm.prank(ALICE);
        (uint256 payout, uint256 fee, uint256 returned,) = transmuter.claimRedemption(1);
        uint256 expectedFee = claimAmount * feeBps / 10_000;
        assertEq(payout, claimAmount - expectedFee, "rounding surplus is not claimant profit");
        assertEq(fee, expectedFee, "surplus is outside the claim fee base");
        assertEq(returned, 0);
        assertEq(alchemist.totalDebt(), 0, "dust threshold retires the entire loan");
        assertEq(alchemist.totalSyntheticsIssued(), 200);
        assertEq(synthetic.balanceOf(ALICE), 200);
        assertEq(vault.balanceOf(address(transmuter)), 200, "remaining tokens retain their backing");
        assertEq(alchemist.pendingRebateShares(), 0);
        assertEq(vault.balanceOf(DAO), 0);
        _assertBorrower(1000e18 + expectedFee, 0);
        _assertConservation();

        // The still-circulating 200 wei must not put the pair into bad debt or
        // prevent a subsequent account from depositing and borrowing.
        _advance(1);
        uint256 nextId = _open(2e18, 1e18);
        (, uint256 nextDebt,) = alchemist.getCDP(nextId);
        assertEq(nextDebt, 1e18);
        assertEq(alchemist.totalSyntheticsIssued(), 1e18 + 200);
        assertEq(vault.balanceOf(address(transmuter)), 200);
        _assertConservation();
    }

    function _claimFunding(uint256 repaidDebt) private {
        if (repaidDebt != 0) _repay(repaidDebt);
        _stake(100e18);
        _advance(DURATION);
        vm.prank(ALICE);
        (uint256 payout, uint256 fee, uint256 returned, uint256 exitFee) = transmuter.claimRedemption(1);
        assertApproxEqAbs(payout, 99e18, 1);
        assertApproxEqAbs(fee, 1e18, 1);
        assertEq(returned, 0);
        assertEq(exitFee, 0);
        assertEq(vault.balanceOf(ALICE), payout);
        // Matching upward rounding assigns the entire fee to borrowers at 100%.
        assertEq(vault.balanceOf(DAO), 0);
        assertApproxEqAbs(alchemist.pendingRebateShares(), repaidDebt / 100, 1);
        assertEq(alchemist.totalSyntheticsIssued(), 900e18);
        assertEq(transmuter.totalLocked(), 0);
        assertEq(vault.balanceOf(address(transmuter)), 0);
        _assertBorrower(2000e18 - (100e18 - repaidDebt) * 99 / 100, 900e18);
        _assertConservation();
    }

    function _assertBorrower(uint256 shares, uint256 debt) private view {
        (uint256 actualShares, uint256 actualDebt,) = alchemist.getCDP(positionId);
        assertApproxEqAbs(actualShares, shares, 2);
        assertApproxEqAbs(actualDebt, debt, 1);
        assertApproxEqAbs(alchemist.totalDebt(), debt, 1);
        assertApproxEqAbs(alchemist.getTotalDeposited(), shares, 2);
    }

    function _assertConservation() private view {
        assertEq(vault.balanceOf(address(alchemist)), alchemist.getTotalDeposited() + alchemist.pendingRebateShares());
        assertEq(synthetic.totalSupply(), alchemist.totalSyntheticsIssued());
    }

    function _donate(uint256 shares) private {
        vault.mint(address(transmuter), shares);
        vm.startPrank(address(transmuter));
        vault.approve(address(alchemist), shares);
        alchemist.donateRebate(shares);
        vm.stopPrank();
    }

    function _repay(uint256 debt) private {
        vault.mint(ALICE, debt);
        // Mint/repay guards still use block numbers, independently of scheduling.
        vm.roll(vm.getBlockNumber() + 1);
        _advance(1);
        vm.prank(ALICE);
        alchemist.repay(debt, positionId);
    }

    function _stake(uint256 debt) private {
        vm.startPrank(ALICE);
        synthetic.approve(address(transmuter), debt);
        transmuter.createRedemption(debt, ALICE);
        vm.stopPrank();
    }

    function _open(uint256 shares, uint256 debt) private returns (uint256 id) {
        vault.mint(ALICE, shares);
        vm.startPrank(ALICE);
        vault.approve(address(alchemist), type(uint256).max);
        (id,) = alchemist.deposit(shares, ALICE, 0);
        alchemist.mint(id, debt, ALICE);
        vm.stopPrank();
    }

    function _advance(uint256 secondsElapsed) private {
        vm.warp(vm.getBlockTimestamp() + secondsElapsed);
    }

    function _deploy(uint8 collateralDecimals) private {
        RebateIntegrationToken collateral = new RebateIntegrationToken(collateralDecimals);
        vault = new RebateIntegrationVault(address(collateral), 10 ** collateralDecimals);
        synthetic = new AlchemicTokenV3("Synthetic reference", "alREF", 0);
        transmuter = new Transmuter(
            ITransmuter.TransmuterInitializationParams({
                syntheticToken: address(synthetic), feeReceiver: DAO, timeToTransmute: DURATION, transmutationFee: 100, exitFee: 0, graphSize: 100_000
            })
        );
        AlchemistInitializationParams memory params = AlchemistInitializationParams({
            admin: address(this),
            debtToken: address(synthetic),
            underlyingToken: address(collateral),
            depositCap: type(uint128).max,
            minimumCollateralization: 2e18,
            globalMinimumCollateralization: 2e18,
            collateralizationLowerBound: 15e17,
            liquidationTargetCollateralization: 22e17,
            transmuter: address(transmuter),
            protocolFee: 0,
            protocolFeeReceiver: DAO,
            liquidatorFee: 300,
            repaymentFee: 0,
            myt: address(vault),
            debtReferenceToken: address(collateral),
            collateralPriceOracle: address(0)
        });
        alchemist = AlchemistV3(
            address(new TransparentUpgradeableProxy(address(new AlchemistV3()), address(this), abi.encodeWithSelector(AlchemistV3.initialize.selector, params)))
        );
        synthetic.setWhitelist(address(alchemist), true);
        transmuter.setAlchemist(address(alchemist));
        transmuter.setDepositCap(type(uint128).max);
        alchemist.setAlchemistPositionNFT(address(new AlchemistV3Position(address(alchemist), address(this))));
    }
}

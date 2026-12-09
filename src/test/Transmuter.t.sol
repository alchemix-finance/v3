// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {StdCheats} from "forge-std/StdCheats.sol";

import {AlchemistV3} from "../AlchemistV3.sol";
import {AlEth} from "../external/AlEth.sol";
import {Transmuter} from "../Transmuter.sol";
import {StakingGraph} from "../libraries/StakingGraph.sol";
import {FixedPointMath} from "../libraries/FixedPointMath.sol";
import {console} from "../../lib/forge-std/src/console.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "../interfaces/ITransmuter.sol";

import "../base/Errors.sol";
import "../base/TransmuterErrors.sol";

contract MockAlchemist {
    uint256 public constant FIXED_POINT_SCALAR = 1e18;
    uint256 public underlyingValue;
    uint256 public syntheticsIssued;
    address public myt;
    uint256 public pendingRebateShares;
    uint256 public retainedSharesTotal;
    uint256 public carryUsedTotal;
    uint256 public releasedSharesTotal;
    uint256 public issuedReductionTotal;
    uint256 public lastTransmuterTokenBalance;
    uint256 public redemptionLimit = type(uint256).max;
    uint256 public redemptionOvershoot;
    uint256 public donationShortfall;
    address public callbackTarget;
    uint256 public callbackPosition;
    bytes4 public callbackError;

    constructor(address _myt) {
        myt = _myt;
    }

    function setUnderlyingValue(uint256 amount) public {
        underlyingValue = amount;
    }

    function setSyntheticsIssued(uint256 amount) public {
        syntheticsIssued = amount;
    }

    function convertYieldTokensToUnderlying(uint256 amount) external pure returns (uint256) {
        return (amount * 2 * FIXED_POINT_SCALAR) / FIXED_POINT_SCALAR;
    }

    function convertUnderlyingTokensToYield(uint256 amount) public pure returns (uint256) {
        return amount * FIXED_POINT_SCALAR / (2 * FIXED_POINT_SCALAR);
    }

    function normalizeUnderlyingTokensToDebt(uint256 amount) external pure returns (uint256) {
        return amount;
    }

    function convertYieldTokensToDebt(uint256 amount) public pure returns (uint256) {
        return (amount * 2 * FIXED_POINT_SCALAR) / FIXED_POINT_SCALAR;
    }

    function convertDebtTokensToYield(uint256 amount) public pure returns (uint256) {
        return amount * FIXED_POINT_SCALAR / (2 * FIXED_POINT_SCALAR);
    }

    function redeem(uint256 underlying) external returns (uint256 sharesSent) {
        sharesSent = convertUnderlyingTokensToYield(underlying);
        IERC20(myt).transfer(msg.sender, sharesSent);
    }

    function setRedemptionLimit(uint256 amount) external {
        redemptionLimit = amount;
    }

    function setRedemptionOvershoot(uint256 amount) external {
        redemptionOvershoot = amount;
    }

    function setDonationShortfall(uint256 amount) external {
        donationShortfall = amount;
    }

    function setClaimCallback(address target, uint256 position) external {
        callbackTarget = target;
        callbackPosition = position;
    }

    function redeemWithRebate(uint256 amount, uint256 rebateWad)
        external
        returns (uint256 sharesSent, uint256 retainedShares, uint256 effectiveRedeemed)
    {
        effectiveRedeemed = (amount < redemptionLimit ? amount : redemptionLimit) + redemptionOvershoot;
        uint256 grossShares = convertDebtTokensToYield(effectiveRedeemed);
        uint256 rebateBase = convertDebtTokensToYield(effectiveRedeemed < amount ? effectiveRedeemed : amount);
        retainedShares = FixedPointMath.mulDivUp(rebateBase, rebateWad, FIXED_POINT_SCALAR);
        sharesSent = grossShares - retainedShares;
        retainedSharesTotal += retainedShares;
        uint256 carryUsed = pendingRebateShares < sharesSent ? pendingRebateShares : sharesSent;
        pendingRebateShares -= carryUsed;
        carryUsedTotal += carryUsed;
        IERC20(myt).transfer(msg.sender, sharesSent);
    }

    function releaseRebateCover(uint256 shares) external returns (uint256 released) {
        released = shares < pendingRebateShares ? shares : pendingRebateShares;
        pendingRebateShares -= released;
        releasedSharesTotal += released;
        IERC20(myt).transfer(msg.sender, released);
    }

    function donateRebate(uint256 shares) external {
        if (callbackTarget != address(0)) {
            (bool succeeded, bytes memory reason) = callbackTarget.call(abi.encodeCall(ITransmuter.claimRedemption, (callbackPosition)));
            require(!succeeded, "claim callback unexpectedly succeeded");
            callbackError = bytes4(reason);
        }
        uint256 received = shares - donationShortfall;
        IERC20(myt).transferFrom(msg.sender, address(this), received);
        pendingRebateShares += received;
    }
    
    function totalDebt() external pure returns (uint256) {
        return type(uint256).max;
    }

    function totalSyntheticsIssued() external returns (uint256) {
        if (syntheticsIssued > 0) {
            return syntheticsIssued;
        } else {
            return type(uint256).max / 1e20;
        }
    }

    function reduceSyntheticsIssued(uint256 amount) external {
        issuedReductionTotal += amount;
    }

    function setTransmuterTokenBalance(uint256 amount) external {
        lastTransmuterTokenBalance = amount;
    }

    function yieldToken() external view returns (address) {
        return address(myt);
    }

    function underlyingToken() external view returns (address) {
        return address(myt);
    }

    function getTotalLockedUnderlyingValue() external view returns (uint256) {
        if (underlyingValue > 0) {
            return underlyingValue;
        } else {
            return type(uint256).max / 1e20;
        }
    }
}

contract MockMorphoV2Vault is ERC20 {
    // Simplied vault for testing
    // Shares are still treated as 18 decimal erc20 tokens
    // regardless of the underlying token decimals
    constructor() ERC20("Mock Myt Vault", "MMV") {}
}

contract TransmuterTest is Test {
    using StakingGraph for StakingGraph.Graph;

    AlEth public alETH;
    ERC20 public collateralToken; // morpho vault 2 shares
    AlEth public underlyingToken;
    Transmuter public transmuter;

    MockAlchemist public alchemist;

    StakingGraph.Graph private graph;
    MockMorphoV2Vault public vault;
    address public admin;
    address public curator;

    event TransmuterLog(string message, uint256 value);
    event RedemptionFeeDistributed(uint256 indexed id, uint256 feeYield, uint256 borrowerRebate, uint256 daoFeeYield);

    function setUp() public {
        vm.warp(1_794_450_000);
        alETH = new AlEth();
        underlyingToken = new AlEth();
        vault = new MockMorphoV2Vault();
        collateralToken = ERC20(address(vault));
        alchemist = new MockAlchemist(address(collateralToken));
        transmuter = new Transmuter(ITransmuter.TransmuterInitializationParams(address(alETH), address(this), 5_256_000, 0, 0, 52_560_000 / 2));

        transmuter.setAlchemist(address(alchemist));

        transmuter.setDepositCap(uint256(type(int256).max));

        // Leave room for inventory-funded rebates pulled back into the Alchemist.
        deal(alchemist.myt(), address(alchemist), type(uint256).max / 4);
        deal(address(alETH), address(0xbeef), type(uint256).max);

        vm.prank(address(alchemist));
        IERC20(alchemist.myt()).approve(address(transmuter), type(uint256).max);

        vm.prank(address(0xbeef));
        alETH.approve(address(transmuter), type(uint256).max);
    }

    function testSetAdmin() public {
        transmuter.setPendingAdmin(address(0xbeef));

        vm.prank(address(0xbeef));
        transmuter.acceptAdmin();

        assertEq(address(0xbeef), transmuter.admin());
    }

    function testSetAdminWrongAddress() public {
        transmuter.setPendingAdmin(address(0xbeef));

        vm.startPrank(address(0xbeef123));
        vm.expectRevert();
        transmuter.acceptAdmin();
        vm.stopPrank();
    }

    function testURI() public {
        vm.prank(address(0xbeef));
        transmuter.createRedemption(100e18, address(0xbeef));

        Transmuter.StakingPosition memory position = transmuter.getPosition(1);

        transmuter.tokenURI(1);
    }

    function testSetTransmutaitonFeeTooHigh() public {
        vm.expectRevert();
        transmuter.setTransmutationFee(10_001);
    }

    function testSetExitFeeTooHigh() public {
        vm.expectRevert();
        transmuter.setExitFee(10_001);
    }

    function testSetTransmutationTime() public {
        transmuter.setTransmutationTime(20 days);

        assertEq(transmuter.timeToTransmute(), 20 days);
    }

    function testSetTransmutationTimeZeroReverts() public {
        vm.expectRevert();
        transmuter.setTransmutationTime(0);
    }

    function testSetTransmutationTimeTooHighReverts() public {
        vm.expectRevert();
        transmuter.setTransmutationTime(uint256(type(int256).max) + 1);
    }

    function testConstructorFeeReceiverZeroReverts() public {
        vm.expectRevert();
        new Transmuter(
            ITransmuter.TransmuterInitializationParams(address(alETH), address(0), 5_256_000, 0, 0, 52_560_000 / 2)
        );
    }

    function testConstructorTransmutationFeeTooHighReverts() public {
        vm.expectRevert();
        new Transmuter(
            ITransmuter.TransmuterInitializationParams(address(alETH), address(this), 5_256_000, 10_001, 0, 52_560_000 / 2)
        );
    }

    function testConstructorExitFeeTooHighReverts() public {
        vm.expectRevert();
        new Transmuter(
            ITransmuter.TransmuterInitializationParams(address(alETH), address(this), 5_256_000, 0, 10_001, 52_560_000 / 2)
        );
    }

    function testConstructorTransmutationTimeZeroReverts() public {
        vm.expectRevert();
        new Transmuter(ITransmuter.TransmuterInitializationParams(address(alETH), address(this), 0, 0, 0, 52_560_000 / 2));
    }

    function testConstructorTransmutationTimeTooHighReverts() public {
        vm.expectRevert();
        new Transmuter(
            ITransmuter.TransmuterInitializationParams(
                address(alETH), address(this), uint256(type(int256).max) + 1, 0, 0, 52_560_000 / 2
            )
        );
    }

    function testCreateRedemption() public {
        vm.prank(address(0xbeef));
        transmuter.createRedemption(100e18, address(0xbeef));
        Transmuter.StakingPosition memory position = transmuter.getPosition(1);
        assertEq(position.amount, 100e18);
        assertEq(position.startBlock, vm.getBlockTimestamp());
        assertEq(position.maturationBlock, vm.getBlockTimestamp() + transmuter.timeToTransmute());
        assertEq(transmuter.totalLocked(), 100e18);
    }

    function testCreateRedemptionForRecipient() public {
        address recipient = address(0xcafe);

        vm.prank(address(0xbeef));
        transmuter.createRedemption(100e18, recipient);

        Transmuter.StakingPosition memory position = transmuter.getPosition(1);

        assertEq(position.amount, 100e18);
        assertEq(transmuter.ownerOf(1), recipient);
        assertEq(transmuter.totalLocked(), 100e18);
    }

    function testCreateRedemptionTooLarge() public {
        vm.startPrank(address(0xbeef));
        vm.expectRevert(DepositCapReached.selector);
        transmuter.createRedemption(uint256(type(int256).max) + 1, address(0xbeef));
        vm.stopPrank();
    }

    function testFuzzCreateRedemption(uint256 amount) public {
        vm.assume(amount > 0);
        vm.assume(amount < uint256(type(int256).max) / 1e50);

        vm.prank(address(0xbeef));
        transmuter.createRedemption(amount, address(0xbeef));

        Transmuter.StakingPosition memory position = transmuter.getPosition(1);

        assertEq(position.amount, amount);
        assertEq(transmuter.totalLocked(), amount);
    }

    function testCreateRedemptionNoTokens() public {
        vm.expectRevert(DepositZeroAmount.selector);
        transmuter.createRedemption(0, address(this));
    }

    function testCreateRedemptionZeroRecipientReverts() public {
        vm.prank(address(0xbeef));
        vm.expectRevert(IllegalArgument.selector);
        transmuter.createRedemption(100e18, address(0));
    }

    function testCreateRedemptionDepositCapReached() public {
        transmuter.setDepositCap(90e18);

        vm.expectRevert(DepositCapReached.selector);
        transmuter.createRedemption(100e18, address(this));
    }

    function testCreateRedemptionDepositCapReachedSynthetic() public {
        transmuter.setDepositCap(110e18);
        alchemist.setSyntheticsIssued(90e18);

        vm.expectRevert(DepositCapReached.selector);
        transmuter.createRedemption(100e18, address(this));
    }

    function testClaimRedemptionNoPosition() public {
        vm.expectRevert(PositionNotFound.selector);
        vm.prank(address(0xbeef));
        transmuter.claimRedemption(1);
    }

    function test_target_ClaimRedemption() public {
        deal(address(collateralToken), address(transmuter), uint256(type(int256).max) / 1e20);

        vm.prank(address(0xbeef));
        transmuter.createRedemption(100e18, address(0xbeef));

        vm.warp(vm.getBlockTimestamp() + 5_256_000);
        assertEq(collateralToken.balanceOf(address(0xbeef)), 0);
        assertEq(alETH.balanceOf(address(transmuter)), 100e18);

        vm.prank(address(0xbeef));
        transmuter.claimRedemption(1);

        assertEq(collateralToken.balanceOf(address(0xbeef)), alchemist.convertUnderlyingTokensToYield(100e18));
        assertEq(alETH.balanceOf(address(transmuter)), 0);
    }

    function testClaimRedemptionBadDebt() public {
        deal(address(collateralToken), address(transmuter), 200e18);
        alchemist.setSyntheticsIssued(1200e18);
        vm.prank(address(0xbeef));
        transmuter.createRedemption(100e18, address(0xbeef));

        vm.warp(vm.getBlockTimestamp() + 5_256_000);

        assertEq(collateralToken.balanceOf(address(0xbeef)), 0);
        assertEq(alETH.balanceOf(address(transmuter)), 100e18);

        alchemist.setUnderlyingValue(200e18);

        vm.prank(address(0xbeef));
        transmuter.claimRedemption(1);

        assertEq(collateralToken.balanceOf(address(0xbeef)), alchemist.convertUnderlyingTokensToYield(100e18) / 2);
        assertEq(alETH.balanceOf(address(transmuter)), 0);
    }

    function testClaimRedemptionNotOwner() public {
        deal(address(collateralToken), address(transmuter), uint256(type(int256).max) / 1e20);

        vm.prank(address(0xbeef));
        transmuter.createRedemption(100e18, address(0xbeef));

        vm.warp(vm.getBlockTimestamp() + 5_256_000);

        assertEq(collateralToken.balanceOf(address(0xbeef)), 0);
        assertEq(alETH.balanceOf(address(transmuter)), 100e18);

        vm.startPrank(address(0xbeef123));
        vm.expectRevert(CallerNotOwner.selector);
        transmuter.claimRedemption(1);

        vm.stopPrank();
    }

    function testClaimRedemptionFromAlchemist() public {
        vm.prank(address(0xbeef));
        transmuter.createRedemption(100e18, address(0xbeef));

        vm.warp(vm.getBlockTimestamp() + 5_256_000);

        assertEq(collateralToken.balanceOf(address(0xbeef)), 0);
        assertEq(alETH.balanceOf(address(transmuter)), 100e18);

        uint256 startingBalance = collateralToken.balanceOf(address(alchemist));

        vm.prank(address(0xbeef));
        transmuter.claimRedemption(1);

        assertEq(collateralToken.balanceOf(address(0xbeef)), alchemist.convertUnderlyingTokensToYield(100e18));
        assertEq(alETH.balanceOf(address(transmuter)), 0);

        assertEq(collateralToken.balanceOf(address(alchemist)), startingBalance - alchemist.convertUnderlyingTokensToYield(100e18));
    }

    function testFuzzClaimRedemption(uint256 amount) public {
        deal(address(collateralToken), address(transmuter), uint256(type(int256).max) / 1e20);

        vm.assume(amount > 0);
        vm.assume(amount < uint256(type(int256).max) / 1e50);

        vm.prank(address(0xbeef));
        transmuter.createRedemption(amount, address(0xbeef));

        vm.warp(vm.getBlockTimestamp() + 5_256_000);

        assertEq(collateralToken.balanceOf(address(0xbeef)), 0);

        vm.prank(address(0xbeef));
        transmuter.claimRedemption(1);

        assertEq(collateralToken.balanceOf(address(0xbeef)), alchemist.convertUnderlyingTokensToYield(amount));
        assertEq(alETH.balanceOf(address(transmuter)), 0);
    }

    function testClaimRedemptionWithTransmuterFee() public {
        deal(address(collateralToken), address(transmuter), uint256(type(int256).max) / 1e20);

        // 1% fee
        transmuter.setTransmutationFee(100);
        transmuter.setProtocolFeeReceiver(address(this));

        vm.prank(address(0xbeef));
        transmuter.createRedemption(100e18, address(0xbeef));

        vm.warp(vm.getBlockTimestamp() + 5_256_000);

        assertEq(collateralToken.balanceOf(address(0xbeef)), 0);

        vm.prank(address(0xbeef));
        transmuter.claimRedemption(1);

        assertEq(collateralToken.balanceOf(address(0xbeef)), alchemist.convertUnderlyingTokensToYield(100e18) * 9900 / 10_000);
        assertEq(collateralToken.balanceOf(address(this)), 0);
        assertEq(alchemist.pendingRebateShares(), alchemist.convertUnderlyingTokensToYield(100e18) * 100 / 10_000);
        assertEq(alETH.balanceOf(address(transmuter)), 0);
    }

    function testFuzzClaimRedemptionWithTransmuterFee(uint256 fee) public {
        deal(address(collateralToken), address(transmuter), uint256(type(int256).max) / 1e20);

        vm.assume(fee <= 10_000);

        transmuter.setTransmutationFee(fee);
        transmuter.setProtocolFeeReceiver(address(this));

        vm.prank(address(0xbeef));
        transmuter.createRedemption(100e18, address(0xbeef));

        vm.warp(vm.getBlockTimestamp() + 5_256_000);

        assertEq(collateralToken.balanceOf(address(0xbeef)), 0);

        vm.prank(address(0xbeef));
        transmuter.claimRedemption(1);

        assertEq(collateralToken.balanceOf(address(0xbeef)), alchemist.convertUnderlyingTokensToYield(100e18) * (10_000 - fee) / 10_000);
        assertEq(collateralToken.balanceOf(address(this)), 0);
        assertEq(alchemist.pendingRebateShares(), alchemist.convertUnderlyingTokensToYield(100e18) * fee / 10_000);
        assertEq(alETH.balanceOf(address(transmuter)), 0);
    }

    function testRebateBpsDefaultsToFullBorrowerShare() public view {
        assertEq(transmuter.rebateBps(), 10_000);
    }

    function testTransmuterRuntimeFitsEip170() public view {
        assertLe(address(transmuter).code.length, 24_576, "Transmuter runtime exceeds EIP-170");
    }

    function testSetRebateBpsBoundsAndAuthorization() public {
        vm.expectRevert(IllegalArgument.selector);
        transmuter.setRebateBps(7_999);
        vm.expectRevert(IllegalArgument.selector);
        transmuter.setRebateBps(10_001);
        vm.prank(address(0xbeef));
        vm.expectRevert(IllegalArgument.selector);
        transmuter.setRebateBps(8_000);
        transmuter.setRebateBps(8_000);
        assertEq(transmuter.rebateBps(), 8_000);
        transmuter.setRebateBps(10_000);
        assertEq(transmuter.rebateBps(), 10_000);
    }

    function testClaimRebateFreshRedemptionBurnsGrossDebt() public {
        transmuter.setTransmutationFee(100);
        _createMaturedRebatePosition(100e18);

        vm.prank(address(0xbeef));
        (uint256 claim, uint256 fee, uint256 returned, uint256 exitCharge) = transmuter.claimRedemption(1);

        assertEq(claim, 49.5e18);
        assertEq(fee, 0.5e18);
        assertEq(returned, 0);
        assertEq(exitCharge, 0);
        assertEq(alchemist.retainedSharesTotal(), 0.5e18);
        assertEq(alchemist.pendingRebateShares(), 0);
        assertEq(alchemist.issuedReductionTotal(), 100e18);
        assertEq(collateralToken.balanceOf(address(this)), 0);
        assertEq(collateralToken.balanceOf(address(transmuter)), 0);
    }

    function testClaimRebateInventoryUsesExactPullAndFinalBalanceSync() public {
        deal(address(collateralToken), address(transmuter), 60e18);
        transmuter.setTransmutationFee(100);
        _createMaturedRebatePosition(100e18);

        vm.prank(address(0xbeef));
        (uint256 claim, uint256 fee, uint256 returned,) = transmuter.claimRedemption(1);

        assertEq(claim, 49.5e18);
        assertEq(fee, 0.5e18);
        assertEq(returned, 0);
        assertEq(alchemist.retainedSharesTotal(), 0);
        assertEq(alchemist.pendingRebateShares(), 0.5e18);
        assertEq(collateralToken.allowance(address(transmuter), address(alchemist)), 0);
        assertEq(collateralToken.balanceOf(address(transmuter)), 10e18);
        assertEq(alchemist.lastTransmuterTokenBalance(), 10e18);
        assertEq(alchemist.issuedReductionTotal(), 100e18);
    }

    function testClaimRebateMixedFundingDoesNotDoubleRebate() public {
        deal(address(collateralToken), address(transmuter), 20e18);
        transmuter.setTransmutationFee(100);
        _createMaturedRebatePosition(100e18);

        vm.prank(address(0xbeef));
        (uint256 claim, uint256 fee, uint256 returned,) = transmuter.claimRedemption(1);

        assertEq(claim, 49.5e18);
        assertEq(fee, 0.5e18);
        assertEq(returned, 0);
        assertEq(alchemist.retainedSharesTotal(), 0.3e18);
        assertEq(alchemist.pendingRebateShares(), 0.2e18);
        assertEq(alchemist.issuedReductionTotal(), 100e18);
        assertEq(collateralToken.balanceOf(address(transmuter)), 0);
        assertEq(collateralToken.allowance(address(transmuter), address(alchemist)), 0);
    }

    function testClaimRebateCurrentEightyPercentShareAndFeeEvent() public {
        deal(address(collateralToken), address(transmuter), 20e18);
        transmuter.setTransmutationFee(100);
        _createMaturedRebatePosition(100e18);
        // Existing positions use the current split, while their claimant fee is unchanged.
        transmuter.setRebateBps(8_000);

        vm.expectEmit(true, false, false, true, address(transmuter));
        emit RedemptionFeeDistributed(1, 0.5e18, 0.4e18, 0.1e18);
        vm.prank(address(0xbeef));
        (uint256 claim, uint256 fee,,) = transmuter.claimRedemption(1);

        assertEq(claim, 49.5e18);
        assertEq(fee, 0.5e18);
        assertEq(alchemist.retainedSharesTotal(), 0.24e18);
        assertEq(alchemist.pendingRebateShares(), 0.16e18);
        assertEq(collateralToken.balanceOf(address(this)), 0.1e18);
    }

    function testClaimRebateClampReturnsOnlyUncoveredDebt() public {
        deal(address(collateralToken), address(transmuter), 20e18);
        alchemist.setRedemptionLimit(30e18);
        transmuter.setTransmutationFee(100);
        _createMaturedRebatePosition(100e18);

        vm.prank(address(0xbeef));
        (uint256 claim, uint256 fee, uint256 returned,) = transmuter.claimRedemption(1);

        assertEq(claim, 34.65e18);
        assertEq(fee, 0.35e18);
        assertEq(returned, 30e18);
        assertEq(alchemist.retainedSharesTotal(), 0.15e18);
        assertEq(alchemist.pendingRebateShares(), 0.2e18);
        assertEq(alchemist.issuedReductionTotal(), 70e18);
    }

    function testClaimRebateZeroCoverageReturnsAllDebtWithoutFee() public {
        alchemist.setRedemptionLimit(0);
        transmuter.setTransmutationFee(100);
        _createMaturedRebatePosition(100e18);

        vm.prank(address(0xbeef));
        (uint256 claim, uint256 fee, uint256 returned,) = transmuter.claimRedemption(1);

        assertEq(claim, 0);
        assertEq(fee, 0);
        assertEq(returned, 100e18);
        assertEq(alchemist.issuedReductionTotal(), 0);
        assertEq(alchemist.pendingRebateShares(), 0);
    }

    function testClaimRebateFullFeeMixedFundingStillBurnsGrossDebt() public {
        deal(address(collateralToken), address(transmuter), 20e18);
        transmuter.setTransmutationFee(10_000);
        _createMaturedRebatePosition(100e18);

        vm.prank(address(0xbeef));
        (uint256 claim, uint256 fee, uint256 returned,) = transmuter.claimRedemption(1);

        assertEq(claim, 0);
        assertEq(fee, 50e18);
        assertEq(returned, 0);
        assertEq(alchemist.retainedSharesTotal(), 30e18);
        assertEq(alchemist.pendingRebateShares(), 20e18);
        assertEq(alchemist.issuedReductionTotal(), 100e18);
        assertEq(collateralToken.balanceOf(address(transmuter)), 0);
        assertEq(collateralToken.balanceOf(address(this)), 0);
    }

    function testClaimRebateTinyFeeDoesNotDoubleRoundBorrowerAllocation() public {
        transmuter.setTransmutationFee(100);
        transmuter.setRebateBps(8_000);
        _createMaturedRebatePosition(398);

        vm.prank(address(0xbeef));
        (uint256 claim, uint256 fee, uint256 returned,) = transmuter.claimRedemption(1);

        assertEq(claim, 197);
        assertEq(fee, 2);
        assertEq(returned, 0);
        assertEq(alchemist.retainedSharesTotal(), 2);
        assertEq(alchemist.pendingRebateShares(), 0);
        assertEq(collateralToken.balanceOf(address(this)), 0);
        assertEq(alchemist.issuedReductionTotal(), 398);
    }

    function testClaimRebateShareRoundingUsesEffectiveDebtForBurn() public {
        transmuter.setTransmutationFee(100);
        _createMaturedRebatePosition(3);

        vm.prank(address(0xbeef));
        (uint256 claim, uint256 fee, uint256 returned,) = transmuter.claimRedemption(1);

        assertEq(claim, 0);
        assertEq(fee, 1);
        assertEq(returned, 0);
        assertEq(alchemist.issuedReductionTotal(), 3);
        assertEq(alchemist.retainedSharesTotal(), 1);
        assertEq(collateralToken.balanceOf(address(this)), 0);
    }

    function testClaimRebateEffectiveOvershootRemainsAsTransmuterCover() public {
        alchemist.setRedemptionOvershoot(200);
        transmuter.setTransmutationFee(100);
        _createMaturedRebatePosition(100e18);

        vm.prank(address(0xbeef));
        (uint256 claim, uint256 fee, uint256 returned,) = transmuter.claimRedemption(1);

        // Without a capped rebate base, retention would exceed the quote by one
        // share-wei. Both the fee and retention instead use the capped quote.
        assertEq(claim, 49.5e18);
        assertEq(fee, 0.5e18);
        assertEq(alchemist.retainedSharesTotal(), 0.5e18);
        assertEq(alchemist.pendingRebateShares(), 0);
        assertEq(returned, 0);
        assertEq(alchemist.issuedReductionTotal(), 100e18);
        assertEq(collateralToken.balanceOf(address(transmuter)), 100);
        assertEq(alchemist.lastTransmuterTokenBalance(), 100);
    }

    function testClaimRebateMixedOvershootPreservesSurplusAndDonation() public {
        deal(address(collateralToken), address(transmuter), 20e18);
        alchemist.setRedemptionOvershoot(200);
        transmuter.setTransmutationFee(100);
        _createMaturedRebatePosition(100e18);

        vm.prank(address(0xbeef));
        (uint256 claim, uint256 fee, uint256 returned,) = transmuter.claimRedemption(1);

        assertEq(claim, 49.5e18);
        assertEq(fee, 0.5e18);
        assertEq(returned, 0);
        assertEq(alchemist.retainedSharesTotal(), 0.3e18);
        assertEq(alchemist.pendingRebateShares(), 0.2e18);
        assertEq(alchemist.issuedReductionTotal(), 100e18);
        assertEq(collateralToken.balanceOf(address(transmuter)), 100);
        assertEq(alchemist.lastTransmuterTokenBalance(), 100);
        assertEq(collateralToken.allowance(address(transmuter), address(alchemist)), 0);
    }

    function testClaimRebateFullFeeOvershootStillLeavesBacking() public {
        alchemist.setRedemptionOvershoot(200);
        transmuter.setTransmutationFee(10_000);
        _createMaturedRebatePosition(100e18);

        vm.prank(address(0xbeef));
        (uint256 claim, uint256 fee, uint256 returned,) = transmuter.claimRedemption(1);

        assertEq(claim, 0);
        assertEq(fee, 50e18);
        assertEq(returned, 0);
        assertEq(alchemist.retainedSharesTotal(), 50e18);
        assertEq(alchemist.pendingRebateShares(), 0);
        assertEq(alchemist.issuedReductionTotal(), 100e18);
        assertEq(collateralToken.balanceOf(address(transmuter)), 100);
        assertEq(alchemist.lastTransmuterTokenBalance(), 100);
    }

    function testClaimRebateReserveCountsExactlyOnceAsBacking() public {
        deal(address(collateralToken), address(this), 50e18);
        collateralToken.approve(address(alchemist), 50e18);
        alchemist.donateRebate(50e18);
        deal(address(collateralToken), address(transmuter), 100e18);
        alchemist.setUnderlyingValue(100e18);
        alchemist.setSyntheticsIssued(500e18);
        _createMaturedRebatePosition(100e18);

        vm.prank(address(0xbeef));
        (uint256 claim, uint256 fee, uint256 returned,) = transmuter.claimRedemption(1);

        // Backing = 100 borrower collateral + 200 inventory + 100 reserve = 400.
        assertEq(claim, 40e18);
        assertEq(fee, 0);
        assertEq(returned, 0);
        assertEq(alchemist.issuedReductionTotal(), 100e18);
        assertEq(alchemist.lastTransmuterTokenBalance(), 60e18);
    }

    function testClaimRebateReserveCoversClaimWithNoRedeemableDebt() public {
        _seedRebateReserve(50e18);
        alchemist.setRedemptionLimit(0);
        transmuter.setTransmutationFee(100);
        _createMaturedRebatePosition(100e18);

        vm.prank(address(0xbeef));
        (uint256 claim, uint256 fee, uint256 returned,) = transmuter.claimRedemption(1);

        assertEq(claim, 49.5e18);
        assertEq(fee, 0.5e18);
        assertEq(returned, 0);
        assertEq(alchemist.releasedSharesTotal(), 50e18);
        assertEq(alchemist.carryUsedTotal(), 0);
        assertEq(alchemist.pendingRebateShares(), 0.5e18);
        assertEq(alchemist.issuedReductionTotal(), 100e18);
        assertEq(alchemist.lastTransmuterTokenBalance(), 0);
        assertEq(collateralToken.allowance(address(transmuter), address(alchemist)), 0);
    }

    function testClaimRebatePartialReserveReturnsOnlyUnfundedDebt() public {
        _seedRebateReserve(10e18);
        alchemist.setRedemptionLimit(0);
        transmuter.setTransmutationFee(100);
        _createMaturedRebatePosition(100e18);

        vm.prank(address(0xbeef));
        (uint256 claim, uint256 fee, uint256 returned,) = transmuter.claimRedemption(1);

        assertEq(claim, 9.9e18);
        assertEq(fee, 0.1e18);
        assertEq(returned, 80e18);
        assertEq(alchemist.releasedSharesTotal(), 10e18);
        assertEq(alchemist.pendingRebateShares(), 0.1e18);
        assertEq(alchemist.issuedReductionTotal(), 20e18);
    }

    function testClaimRebateFreshRedemptionUsesCarryBeforeFallbackCover() public {
        _seedRebateReserve(25e18);
        deal(address(collateralToken), address(transmuter), 20e18);
        alchemist.setRedemptionLimit(20e18);
        transmuter.setTransmutationFee(100);
        _createMaturedRebatePosition(100e18);

        vm.prank(address(0xbeef));
        (uint256 claim, uint256 fee, uint256 returned,) = transmuter.claimRedemption(1);

        assertEq(alchemist.carryUsedTotal(), 9.9e18);
        assertEq(alchemist.releasedSharesTotal(), 15.1e18);
        assertEq(claim, 44.649e18);
        assertEq(fee, 0.451e18);
        assertEq(returned, 9.8e18);
        assertEq(alchemist.retainedSharesTotal(), 0.1e18);
        assertEq(alchemist.pendingRebateShares(), 0.351e18);
        assertEq(alchemist.issuedReductionTotal(), 90.2e18);
        assertEq(alchemist.lastTransmuterTokenBalance(), 0);
    }

    function testClaimRebateReleasedShareRoundingReturnsResidualDebt() public {
        _seedRebateReserve(1);
        alchemist.setRedemptionLimit(0);
        _createMaturedRebatePosition(3);

        vm.prank(address(0xbeef));
        (uint256 claim, uint256 fee, uint256 returned,) = transmuter.claimRedemption(1);

        assertEq(claim, 1);
        assertEq(fee, 0);
        assertEq(returned, 1);
        assertEq(alchemist.releasedSharesTotal(), 1);
        assertEq(alchemist.issuedReductionTotal(), 2);
    }

    function _seedRebateReserve(uint256 shares) internal {
        deal(address(collateralToken), address(this), shares);
        collateralToken.approve(address(alchemist), shares);
        alchemist.donateRebate(shares);
    }

    function testClaimRebateRejectsIncompleteDonationPull() public {
        deal(address(collateralToken), address(transmuter), 50e18);
        transmuter.setTransmutationFee(100);
        alchemist.setDonationShortfall(1);
        _createMaturedRebatePosition(100e18);

        vm.prank(address(0xbeef));
        vm.expectRevert(IllegalState.selector);
        transmuter.claimRedemption(1);

        assertEq(transmuter.ownerOf(1), address(0xbeef));
        assertEq(alchemist.pendingRebateShares(), 0);
        assertEq(collateralToken.allowance(address(transmuter), address(alchemist)), 0);
    }

    function testClaimRebateDonationCannotReenterAnotherPosition() public {
        deal(address(collateralToken), address(transmuter), 100e18);
        transmuter.setTransmutationFee(100);
        vm.startPrank(address(0xbeef));
        transmuter.createRedemption(100e18, address(0xbeef));
        transmuter.createRedemption(20e18, address(alchemist));
        vm.stopPrank();
        alchemist.setClaimCallback(address(transmuter), 2);
        vm.warp(vm.getBlockTimestamp() + transmuter.timeToTransmute());

        vm.prank(address(0xbeef));
        transmuter.claimRedemption(1);

        assertEq(alchemist.callbackError(), bytes4(keccak256("ReentrancyGuardReentrantCall()")));
        assertEq(transmuter.ownerOf(2), address(alchemist));
        assertEq(alchemist.issuedReductionTotal(), 100e18);
    }

    function testFuzzClaimRebateConservesGrossFunding(uint96 rawAmount, uint96 rawInventory, uint16 rawFee, uint16 rawShare) public {
        uint256 amount = bound(uint256(rawAmount), 2, 1e24) & ~uint256(1);
        uint256 grossShares = amount / 2;
        uint256 inventory = bound(uint256(rawInventory), 0, grossShares);
        uint256 feeBps = bound(uint256(rawFee), 0, 10_000);
        uint256 shareBps = bound(uint256(rawShare), 8_000, 10_000);
        deal(address(collateralToken), address(transmuter), inventory);
        transmuter.setTransmutationFee(feeBps);
        transmuter.setRebateBps(shareBps);
        _createMaturedRebatePosition(amount);

        vm.prank(address(0xbeef));
        (uint256 claim, uint256 fee, uint256 returned,) = transmuter.claimRedemption(1);

        assertEq(claim + fee, grossShares);
        assertEq(fee, (grossShares * feeBps + 9_999) / 10_000);
        assertEq(alchemist.retainedSharesTotal() + alchemist.pendingRebateShares(), (grossShares * feeBps * shareBps + 99_999_999) / 100_000_000);
        assertEq(fee, collateralToken.balanceOf(address(this)) + alchemist.retainedSharesTotal() + alchemist.pendingRebateShares());
        assertEq(returned, 0);
        assertEq(alchemist.issuedReductionTotal(), amount);
        assertEq(collateralToken.balanceOf(address(transmuter)), 0);
        assertEq(collateralToken.allowance(address(transmuter), address(alchemist)), 0);
    }

    function _createMaturedRebatePosition(uint256 amount) internal {
        vm.prank(address(0xbeef));
        transmuter.createRedemption(amount, address(0xbeef));
        vm.warp(vm.getBlockTimestamp() + transmuter.timeToTransmute());
    }

    function testClaimRedemptionPremature() public {
        deal(address(collateralToken), address(transmuter), uint256(type(int256).max) / 1e20);

        uint256 balanceBefore = alETH.balanceOf(address(0xbeef));

        vm.prank(address(0xbeef));
        transmuter.createRedemption(100e18, address(0xbeef));

        vm.warp(vm.getBlockTimestamp() + (5_256_000 / 2));

        vm.prank(address(0xbeef));
        transmuter.claimRedemption(1);

        uint256 balanceAfter = alETH.balanceOf(address(0xbeef));

        assertEq(collateralToken.balanceOf(address(0xbeef)), alchemist.convertUnderlyingTokensToYield(50e18));
        assertEq(balanceBefore - balanceAfter, 50e18);
        assertEq(alETH.balanceOf(address(transmuter)), 0);

        // Make sure remaining graph is cleared
        uint256 query2 = transmuter.queryGraph(vm.getBlockTimestamp() + 1, vm.getBlockTimestamp() + (5_256_000 / 2));

        assertApproxEqAbs(query2, 0, 1);
    }

    function testFuzzClaimRedemptionPremature(uint256 time) public {
        vm.assume(time > 0);
        vm.assume(time < 5_256_000);

        uint256 balanceBefore = alETH.balanceOf(address(0xbeef));

        vm.prank(address(0xbeef));
        transmuter.createRedemption(100e18, address(0xbeef));

        uint256 query = transmuter.queryGraph(vm.getBlockTimestamp() + 1, vm.getBlockTimestamp() + 5_256_000);
        assertEq(query, 100e18);

        vm.warp(vm.getBlockTimestamp() + time);

        vm.prank(address(0xbeef));
        transmuter.claimRedemption(1);

        uint256 balanceAfter = alETH.balanceOf(address(0xbeef));

        assertApproxEqAbs(collateralToken.balanceOf(address(0xbeef)), alchemist.convertUnderlyingTokensToYield((100e18 * time) / 5_256_000), 1);
        assertApproxEqAbs(balanceBefore - balanceAfter, (100e18 * time) / 5_256_000, 1);
        assertEq(alETH.balanceOf(address(transmuter)), 0);

        // Make sure remaining graph is cleared
        uint256 query2 = transmuter.queryGraph(vm.getBlockTimestamp() + 1, vm.getBlockTimestamp() + (5_256_000 - time));
        assertEq(query2, 0);
    }

    function testClaimRedemptionPrematureWithFee() public {
        // 1%
        transmuter.setExitFee(100);

        vm.prank(address(0xbeef));
        transmuter.createRedemption(100e18, address(0xbeef));

        uint256 balanceBefore = alETH.balanceOf(address(0xbeef));

        vm.warp(vm.getBlockTimestamp() + (5_256_000 / 2));

        vm.prank(address(0xbeef));
        transmuter.claimRedemption(1);

        uint256 balanceAfter = alETH.balanceOf(address(0xbeef));

        assertEq(collateralToken.balanceOf(address(0xbeef)), alchemist.convertUnderlyingTokensToYield(50e18));
        assertEq(balanceAfter - balanceBefore, 50e18 - (50e18 * 100 / 10_000));
        assertEq(alETH.balanceOf(address(transmuter)), 0);
        assertEq(alETH.balanceOf(address(this)), 50e18 * 100 / 10_000);
    }

    function testQueryGraph() external {
        vm.prank(address(0xbeef));
        transmuter.createRedemption(100e18, address(0xbeef));

        vm.warp(vm.getBlockTimestamp() + 5_256_000);

        uint256 treeQuery = transmuter.queryGraph(vm.getBlockTimestamp() - 5_256_000 + 1, vm.getBlockTimestamp());

        assertApproxEqAbs(treeQuery, 100e18, 1);
    }

    function testQueryGraphPartial() external {
        vm.prank(address(0xbeef));
        transmuter.createRedemption(100e18, address(0xbeef));

        vm.warp(vm.getBlockTimestamp() + (5_256_000 / 2));

        uint256 treeQuery = transmuter.queryGraph(vm.getBlockTimestamp() - (5_256_000 / 2) + 1, vm.getBlockTimestamp());

        assertApproxEqAbs(treeQuery, 50e18, 1);
    }

    function testClaimRedemption_division() public {
        deal(address(collateralToken), address(transmuter), uint256(type(int256).max) / 1e20);
        vm.prank(address(0xbeef));
        transmuter.createRedemption(100e18, address(0xbeef));
        vm.warp(vm.getBlockTimestamp() + 5_256_000); // Mature the staking position
        alchemist.setUnderlyingValue(0); // Simulate all users exiting with 0 underlying left
        emit log_named_uint("total token there", alchemist.getTotalLockedUnderlyingValue());
        vm.prank(address(0xbeef));
        transmuter.claimRedemption(1);
    }

    function test_delta_overflow() public {
        int256 amount = (2 ** 111) - 1;
        uint32 start = 1000;
        uint32 duration = 10;

        graph.addStake(amount / 10, start, duration);

        int256 result = graph.queryStake(start, start + duration);

        assertApproxEqAbs(result, amount, 10);
    }

    function test_negative_stake() public {
        // Add stake of 100 wei from second 25 to second 28.
        graph.addStake(100, 25, 3);
        assertEq(graph.size, 32, "Graph size should be 32 after stake");
        // Query beyond the last initialized timestamp in the Fenwick tree.
        // Check that the graph queries only to its max size and does not return negative number
        int256 result = graph.queryStake(63, 63);
        assertEq(result, 0);
    }

    function test_queryStake_OutOfBoundsStartBeyondDoubleSize_ReturnsZero() public {
        // Build a small tree and then query far beyond its right boundary.
        // Without clamping the left prefix index, Fenwick traversal can miss the terminal node
        // and return a non-zero historical amount for an empty range.
        graph.addStake(100, 25, 3);
        assertEq(graph.size, 32, "Graph size should be 32 after stake");

        int256 result = graph.queryStake(70, 70);
        assertEq(result, 0);
    }

    function testStakingGraph_Bounds_AcceptsDeltaMax() public {
        int256 deltaMax = (int256(1) << 111) - 1;

        this._addStakeExternal(deltaMax, 1, 1);

        int256 result = this._queryStakeExternal(1, 2);
        assertEq(result, deltaMax);
    }

    function testStakingGraph_Bounds_AcceptsDeltaMin() public {
        int256 deltaMin = -(int256(1) << 111);

        this._addStakeExternal(deltaMin, 1, 1);

        int256 result = this._queryStakeExternal(1, 2);
        assertEq(result, deltaMin);
    }

    function testStakingGraph_Bounds_RevertsAboveDeltaMax() public {
        // DELTA_BITS = 112 => max signed delta is 2^111 - 1
        // so 2^111 must revert.
        int256 aboveMax = (int256(1) << 111);

        vm.expectRevert(); // hits require(amount <= DELTA_MAX && amount >= DELTA_MIN)
        this._addStakeExternal(aboveMax, 1, 1);
    }

    function testStakingGraph_Bounds_RevertsBelowDeltaMin() public {
        // min signed delta is -2^111, so -2^111 - 1 must revert.
        int256 deltaMin = -(int256(1) << 111);
        int256 belowMin = deltaMin - 1;

        vm.expectRevert();
        this._addStakeExternal(belowMin, 1, 1);
    }

    function testStakingGraph_Bounds_MaxDelta_WithLargeStart_DoesNotRevert() public {
        int256 deltaMax = (int256(1) << 111) - 1;

        // GRAPH_MAX is intended to be 2^32 for the 112/144 split design.
        // start must satisfy start < GRAPH_MAX - 1, so pick something comfortably < 2^32 - 1.
        uint256 start = uint256(type(uint32).max) - 3; // ~ 2^32 - 4
        uint256 duration = 1;

        // Should NOT revert
        graph.addStake(deltaMax, start, duration);

        int256 result = graph.queryStake(start, start + duration);
        assertEq(result, deltaMax, "deltaMax should work at large start without corruption/revert");
    }

    // External wrappers so vm.expectRevert can catch internal/library reverts.
    function _addStakeExternal(int256 amount, uint256 start, uint256 duration) external {
        graph.addStake(amount, start, duration);
    }

    function _queryStakeExternal(uint256 start, uint256 end) external view returns (int256) {
        return graph.queryStake(start, end);
    }

    function testPokeMatured_FreesDepositCap() public {
        // cap only allows 100e18 in-flight
        transmuter.setDepositCap(100e18);

        vm.prank(address(0xbeef));
        transmuter.createRedemption(100e18, address(0xbeef));

        // should fail before poke (still in-flight, not matured)
        vm.prank(address(0xbeef));
        vm.expectRevert(DepositCapReached.selector);
        transmuter.createRedemption(1e18, address(0xbeef));

        // mature it
        vm.warp(vm.getBlockTimestamp() + transmuter.timeToTransmute());

        // poke by anyone
        transmuter.pokeMatured(1);

        // now cap should be freed, deposit succeeds
        vm.prank(address(0xbeef));
        transmuter.createRedemption(1e18, address(0xbeef));
    }

    function testPokeMatured_RevertsIfNotMatured() public {
        vm.prank(address(0xbeef));
        transmuter.createRedemption(100e18, address(0xbeef));

        vm.expectRevert(); // PositionNotMatured (custom error)
        transmuter.pokeMatured(1);
    }

    function testMaturityDependsOnTimestampNotBlockNumber() public {
        vm.prank(address(0xbeef));
        transmuter.createRedemption(100e18, address(0xbeef));

        uint256 start = vm.getBlockTimestamp();
        uint256 maturity = start + transmuter.timeToTransmute();
        vm.roll(vm.getBlockNumber() + transmuter.timeToTransmute());

        vm.expectRevert(abi.encodeWithSelector(PositionNotMatured.selector, 1, maturity, start));
        transmuter.pokeMatured(1);
        vm.prank(address(0xbeef));
        vm.expectRevert(PrematureClaim.selector);
        transmuter.claimRedemption(1);
        assertEq(transmuter.totalActiveLocked(), 100e18);

        vm.warp(maturity - 1);
        vm.expectRevert(abi.encodeWithSelector(PositionNotMatured.selector, 1, maturity, maturity - 1));
        transmuter.pokeMatured(1);

        // Maturity needs no additional blocks once the required seconds have passed.
        vm.warp(maturity);
        transmuter.pokeMatured(1);
        assertEq(transmuter.totalActiveLocked(), 0);
    }

    function testPokeMatured_RevertsIfAlreadyPoked() public {
        vm.prank(address(0xbeef));
        transmuter.createRedemption(100e18, address(0xbeef));

        vm.warp(vm.getBlockTimestamp() + transmuter.timeToTransmute());

        transmuter.pokeMatured(1);

        vm.expectRevert(); // PositionAlreadyPoked
        transmuter.pokeMatured(1);
    }
}

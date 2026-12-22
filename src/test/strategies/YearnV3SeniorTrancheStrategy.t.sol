// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {IVaultV2} from "lib/vault-v2/src/interfaces/IVaultV2.sol";

import {IAllocator} from "../../interfaces/IAllocator.sol";
import {IMYTStrategy} from "../../interfaces/IMYTStrategy.sol";
import {IYearnV3Tranche, YearnV3SeniorTrancheStrategy} from "../../strategies/YearnV3SeniorTrancheStrategy.sol";
import {ERC4626Candidate, ERC4626StrategyInvariantTestBase, ERC4626StrategyUnitTestBase} from "./base/ERC4626StrategyTestBase.sol";
import {ERC4626Candidates} from "./base/ERC4626Candidates.sol";

interface ITrancheMetadata is IYearnV3Tranche {
    function apiVersion() external view returns (string memory);
    function isShutdown() external view returns (bool);
    function open() external view returns (bool);
    function VAULT() external view returns (address);
    function junior() external view returns (address);
    function premium() external view returns (uint256);
}

contract YearnV3SeniorTrancheStrategyTest is ERC4626StrategyUnitTestBase {
    address internal constant YV_USD_VAULT = 0x696d02Db93291651ED510704c9b286841d506987;
    address internal constant YV_USD_JUNIOR = 0x7c31B025d8DaFE1b1034b270E83FC039299A4a46;

    function _candidate() internal pure override returns (ERC4626Candidate memory) {
        return ERC4626Candidates.yearnSeniorUSD();
    }

    function createStrategy(address vault_, IMYTStrategy.StrategyParams memory params)
        internal
        virtual
        override
        returns (address)
    {
        return address(new YearnV3SeniorTrancheStrategy(vault_, params, _candidate().targetVault));
    }

    function test_yvUSDs_metadataAndTrancheConfig() public view {
        ERC4626Candidate memory candidate = _candidate();
        ITrancheMetadata tranche = ITrancheMetadata(candidate.targetVault);

        assertEq(IERC20Metadata(candidate.asset).decimals(), candidate.assetDecimals, "unexpected asset decimals");
        assertEq(IERC4626(candidate.targetVault).asset(), candidate.asset, "tranche asset is not USDC");
        assertEq(tranche.apiVersion(), "3.0.4", "unexpected TokenizedStrategy API version");
        assertEq(tranche.SENIOR(), address(0), "senior tranche must have zero SENIOR");
        assertEq(tranche.COOLDOWN_DURATION(), 0, "senior tranche must have zero cooldown");
        assertEq(tranche.VAULT(), YV_USD_VAULT, "unexpected underlying yvUSD vault");
        assertEq(tranche.junior(), YV_USD_JUNIOR, "unexpected junior tranche");
        assertFalse(tranche.isShutdown(), "tranche is shut down");
        assertTrue(tranche.open(), "tranche is closed to deposits");
        assertGt(IERC4626(candidate.targetVault).maxDeposit(strategy), 0, "tranche has no deposit capacity");
    }

    function test_yvUSDs_constructorRejectsLiveJuniorTranche() public {
        vm.expectRevert("Not senior tranche");
        new YearnV3SeniorTrancheStrategy(vault, getStrategyConfig(), YV_USD_JUNIOR);
    }

    function test_yvUSDs_allocateAndPartiallyDeallocate() public {
        ERC4626Candidate memory candidate = _candidate();
        uint256 allocationAmount = 50_000e6;
        uint256 requestedDeallocation = 20_000e6;
        bytes32 allocationId = IMYTStrategy(strategy).adapterId();

        _magicDepositToVault(vault, vaultDepositor, allocationAmount);

        vm.prank(allocator);
        IVaultV2(vault).allocate(strategy, getVaultParams(), allocationAmount);

        uint256 realAssetsAfterAllocation = IMYTStrategy(strategy).realAssets();
        assertApproxEqAbs(realAssetsAfterAllocation, allocationAmount, 10, "strategy should track allocation");
        assertGt(IERC20(candidate.targetVault).balanceOf(strategy), 0, "strategy should hold yvUSDs shares");
        assertGe(IERC4626(candidate.targetVault).maxWithdraw(strategy), requestedDeallocation, "insufficient yvUSDs liquidity");
        assertApproxEqAbs(IVaultV2(vault).allocation(allocationId), realAssetsAfterAllocation, 10, "MYT allocation mismatch");

        uint256 deallocationAmount = IMYTStrategy(strategy).previewAdjustedWithdraw(requestedDeallocation);
        assertGt(deallocationAmount, 0, "preview should be positive");
        assertLt(deallocationAmount, requestedDeallocation, "preview should include configured slippage");

        uint256 mytUsdcBefore = IERC20(candidate.asset).balanceOf(vault);
        vm.prank(allocator);
        IVaultV2(vault).deallocate(strategy, getVaultParams(), deallocationAmount);

        assertEq(IERC20(candidate.asset).balanceOf(vault), mytUsdcBefore + deallocationAmount, "MYT should receive USDC");
        assertLt(IMYTStrategy(strategy).realAssets(), realAssetsAfterAllocation, "strategy value should decrease");
        assertGt(IERC20(candidate.targetVault).balanceOf(strategy), 0, "strategy should retain shares after partial exit");
    }

    function test_yvUSDs_liquidityAdapter_depositAndWithdraw() public {
        ERC4626Candidate memory candidate = _candidate();
        uint256 depositAmount = 25_000e6;
        address depositor = makeAddr("yvUSDsDepositor");

        vm.prank(admin);
        IAllocator(allocator).setLiquidityAdapter(strategy, getVaultParams());
        assertEq(IVaultV2(vault).liquidityAdapter(), strategy, "yvUSDs should be the liquidity adapter");

        uint256 realAssetsBefore = IMYTStrategy(strategy).realAssets();

        deal(candidate.asset, depositor, depositAmount);
        vm.startPrank(depositor);
        IERC20(candidate.asset).approve(vault, depositAmount);
        IVaultV2(vault).deposit(depositAmount, depositor);
        vm.stopPrank();

        uint256 realAssetsAfterDeposit = IMYTStrategy(strategy).realAssets();
        assertApproxEqAbs(realAssetsAfterDeposit - realAssetsBefore, depositAmount, 10, "liquidity adapter should receive deposit");

        uint256 idleUsdc = IERC20(candidate.asset).balanceOf(vault);
        if (idleUsdc > 0) {
            vm.prank(allocator);
            IVaultV2(vault).allocate(strategy, getVaultParams(), idleUsdc);
        }

        uint256 userUsdcBefore = IERC20(candidate.asset).balanceOf(depositor);
        uint256 realAssetsBeforeWithdraw = IMYTStrategy(strategy).realAssets();

        vm.prank(depositor);
        IVaultV2(vault).withdraw(depositAmount, depositor, depositor);

        assertEq(IERC20(candidate.asset).balanceOf(depositor), userUsdcBefore + depositAmount, "depositor should receive USDC");
        assertLt(IMYTStrategy(strategy).realAssets(), realAssetsBeforeWithdraw, "withdraw should deallocate from yvUSDs");
    }

    function test_yvUSDs_previewAdjustedWithdrawCapsToMaxWithdraw() public {
        ERC4626Candidate memory candidate = _candidate();
        uint256 allocationAmount = 50_000e6;

        _magicDepositToVault(vault, vaultDepositor, allocationAmount);
        vm.prank(allocator);
        IVaultV2(vault).allocate(strategy, getVaultParams(), allocationAmount);

        uint256 cappedWithdraw = 15_000e6;
        vm.mockCall(
            candidate.targetVault,
            abi.encodeWithSelector(bytes4(keccak256("maxWithdraw(address)")), strategy),
            abi.encode(cappedWithdraw)
        );

        uint256 preview = IMYTStrategy(strategy).previewAdjustedWithdraw(allocationAmount);
        assertLe(preview, cappedWithdraw * (10_000 - candidate.slippageBPS) / 10_000, "preview must cap to maxWithdraw");

        vm.mockCall(
            candidate.targetVault,
            abi.encodeWithSelector(bytes4(keccak256("maxWithdraw(address)")), strategy),
            abi.encode(uint256(0))
        );
        assertEq(IMYTStrategy(strategy).previewAdjustedWithdraw(allocationAmount), 0, "preview must return 0 when illiquid");
        vm.clearMockedCalls();
    }
}

contract YearnV3SeniorTrancheInvariantTest is ERC4626StrategyInvariantTestBase {
    function _candidate() internal pure override returns (ERC4626Candidate memory) {
        return ERC4626Candidates.yearnSeniorUSD();
    }

    function createStrategy(address vault_, IMYTStrategy.StrategyParams memory params)
        internal
        virtual
        override
        returns (address)
    {
        return address(new YearnV3SeniorTrancheStrategy(vault_, params, _candidate().targetVault));
    }
}

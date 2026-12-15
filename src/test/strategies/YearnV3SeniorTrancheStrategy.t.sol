// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IMYTStrategy} from "../../interfaces/IMYTStrategy.sol";
import {YearnV3SeniorTrancheStrategy} from "../../strategies/YearnV3SeniorTrancheStrategy.sol";

contract MockUnderlying is ERC20 {
    constructor() ERC20("Mock USDC", "mUSDC") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract MockMYT {
    address public immutable asset;
    mapping(bytes32 => uint256) public allocation;

    constructor(address _asset) {
        asset = _asset;
    }

    function allocate(address strategy, bytes memory data, uint256 assets) external returns (int256 change) {
        IERC20(asset).transfer(strategy, assets);
        (, change) = IMYTStrategy(strategy).allocate(data, assets, this.allocate.selector, msg.sender);
        bytes32 id = IMYTStrategy(strategy).adapterId();
        allocation[id] = uint256(int256(allocation[id]) + change);
    }

    function deallocate(address strategy, bytes memory data, uint256 assets) external returns (int256 change) {
        (, change) = IMYTStrategy(strategy).deallocate(data, assets, this.deallocate.selector, msg.sender);
        IERC20(asset).transferFrom(strategy, address(this), assets);
        bytes32 id = IMYTStrategy(strategy).adapterId();
        allocation[id] = uint256(int256(allocation[id]) + change);
    }
}

contract MockTrancheVault is ERC4626 {
    address public immutable SENIOR;
    uint256 public withdrawCap = type(uint256).max;
    uint256 public simulatedShortfall;

    constructor(IERC20 _asset, address _senior) ERC4626(_asset) ERC20("Tranche", "yvT") {
        SENIOR = _senior;
    }

    function setWithdrawCap(uint256 cap) external {
        withdrawCap = cap;
    }

    function setSimulatedShortfall(uint256 shortfall) external {
        simulatedShortfall = shortfall;
    }

    function maxWithdraw(address owner) public view override returns (uint256) {
        return Math.min(super.maxWithdraw(owner), withdrawCap);
    }

    function maxRedeem(address owner) public view override returns (uint256) {
        if (withdrawCap == type(uint256).max) return super.maxRedeem(owner);
        return Math.min(super.maxRedeem(owner), convertToShares(withdrawCap));
    }

    function withdraw(uint256 assets, address receiver, address owner, uint256 maxLoss) external returns (uint256 shares) {
        require(assets <= maxWithdraw(owner), "ERC4626: withdraw more than max");
        shares = previewWithdraw(assets);
        uint256 loss = simulatedShortfall > assets ? assets : simulatedShortfall;
        simulatedShortfall = 0;
        if (maxLoss < 10_000) {
            require(loss <= (assets * maxLoss) / 10_000, "too much loss");
        }
        _burn(owner, shares);
        uint256 out = assets - loss;
        if (withdrawCap != type(uint256).max) {
            withdrawCap = withdrawCap > out ? withdrawCap - out : 0;
        }
        IERC20(asset()).transfer(receiver, out);
    }

    function redeem(uint256 shares, address receiver, address owner, uint256) external returns (uint256 assets) {
        require(shares <= maxRedeem(owner), "ERC4626: redeem more than max");
        assets = previewRedeem(shares);
        _burn(owner, shares);
        IERC20(asset()).transfer(receiver, assets);
    }
}

contract YearnV3SeniorTrancheStrategyTest is Test {
    MockUnderlying internal asset;
    MockMYT internal myt;
    MockTrancheVault internal seniorTranche;
    YearnV3SeniorTrancheStrategy internal strategy;

    address internal owner = makeAddr("owner");

    function setUp() public {
        asset = new MockUnderlying();
        myt = new MockMYT(address(asset));
        seniorTranche = new MockTrancheVault(asset, address(0));
        strategy = new YearnV3SeniorTrancheStrategy(address(myt), _params(), address(seniorTranche));

        asset.mint(address(myt), 1_000_000e6);
    }

    function _params() internal view returns (IMYTStrategy.StrategyParams memory) {
        return IMYTStrategy.StrategyParams({
            owner: owner,
            name: "YearnV3SeniorTranche",
            protocol: "YearnV3",
            riskClass: IMYTStrategy.RiskClass.LOW,
            cap: 10_000_000e6,
            globalCap: 1e18,
            estimatedYield: 100e6,
            additionalIncentives: false,
            slippageBPS: 50
        });
    }

    function _directData() internal pure returns (bytes memory) {
        return abi.encode(
            IMYTStrategy.VaultAdapterParams({
                action: IMYTStrategy.ActionType.direct,
                swapParams: IMYTStrategy.SwapParams({txData: "", minIntermediateOut: 0})
            })
        );
    }

    function test_constructorRejectsJuniorTranche() public {
        MockTrancheVault juniorTranche = new MockTrancheVault(asset, address(seniorTranche));

        vm.expectRevert("Not senior tranche");
        new YearnV3SeniorTrancheStrategy(address(myt), _params(), address(juniorTranche));
    }

    function test_allocateAndDeallocate() public {
        uint256 amount = 100_000e6;
        myt.allocate(address(strategy), _directData(), amount);
        assertEq(strategy.realAssets(), amount);

        uint256 mytBefore = asset.balanceOf(address(myt));
        myt.deallocate(address(strategy), _directData(), 40_000e6);
        assertEq(asset.balanceOf(address(myt)), mytBefore + 40_000e6);
        assertEq(strategy.realAssets(), 60_000e6);
    }

    function test_deallocateCoversDustShortfallWithinSlippage() public {
        uint256 amount = 100_000e6;
        myt.allocate(address(strategy), _directData(), amount);

        seniorTranche.setSimulatedShortfall(2);

        uint256 mytBefore = asset.balanceOf(address(myt));
        myt.deallocate(address(strategy), _directData(), 50_000e6);
        assertEq(asset.balanceOf(address(myt)), mytBefore + 50_000e6);
    }

    function test_deallocateClampsDustRedeemToMaxRedeem() public {
        uint256 amount = 100_000e6;
        myt.allocate(address(strategy), _directData(), amount);

        // Pre-cover limit is 50_000e6 + 1 while the strategy holds 100_000e6 shares.
        // First withdraw delivers 50_000e6 - 2, leaving withdrawCap == 3 (maxRedeem == 2 < gapShares == 4).
        // Clamping to maxRedeem redeems 2 shares and delivers the exact 50_000e6 instead of
        // reverting with "ERC4626: redeem more than max".
        seniorTranche.setWithdrawCap(50_000e6 + 1);
        seniorTranche.setSimulatedShortfall(2);

        uint256 mytBefore = asset.balanceOf(address(myt));
        myt.deallocate(address(strategy), _directData(), 50_000e6);
        assertEq(asset.balanceOf(address(myt)), mytBefore + 50_000e6);
    }

    function test_deallocateRevertsWhenShortfallExceedsMaxLoss() public {
        uint256 amount = 100_000e6;
        myt.allocate(address(strategy), _directData(), amount);

        // 1% loss exceeds slippageBPS (0.5%)
        seniorTranche.setSimulatedShortfall(1_000e6);

        vm.expectRevert("too much loss");
        myt.deallocate(address(strategy), _directData(), 50_000e6);
    }

    function test_previewAdjustedWithdrawCapsByMaxWithdrawAndIdle() public {
        uint256 amount = 100_000e6;
        myt.allocate(address(strategy), _directData(), amount);

        // Simulate pre-cover limit: only 30k withdrawable from tranche
        seniorTranche.setWithdrawCap(30_000e6);
        uint256 preview = strategy.previewAdjustedWithdraw(80_000e6);
        assertEq(preview, 30_000e6 * (10_000 - 50) / 10_000);

        // When tranche maxWithdraw is 0 and no idle, preview returns 0
        seniorTranche.setWithdrawCap(0);
        assertEq(strategy.previewAdjustedWithdraw(80_000e6), 0);

        // With idle assets held by strategy, preview includes idle
        asset.mint(address(strategy), 10_000e6);
        assertEq(strategy.previewAdjustedWithdraw(80_000e6), 10_000e6 * (10_000 - 50) / 10_000);
    }
}

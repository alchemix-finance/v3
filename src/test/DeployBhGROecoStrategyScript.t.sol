// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {ERC4626Mock} from "@openzeppelin/contracts/mocks/token/ERC4626Mock.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {BaseERC4626DeploymentScript} from "../../script/BaseERC4626Deployment.s.sol";
import {StrategyDeploymentHelper} from "../../script/StrategyDeploymentHelper.sol";
import {DeployBhGROecoStrategyScript} from "../../script/DeployBhGROecoStrategy.s.sol";
import {IMYTStrategy} from "../interfaces/IMYTStrategy.sol";
import {ERC4626Strategy} from "../strategies/ERC4626Strategy.sol";
import {TestERC20} from "./mocks/TestERC20.sol";
import {MockMYTVault} from "./mocks/MockMYTVault.sol";

contract DeployBhGROecoStrategyScriptTest is Test {
    address internal constant DEPLOYER = 0xf456A36B04B0951Cd19d6D8aA0c0b3b0a07f9fF2;
    address internal constant BASE_NEW_OWNER = 0x24E9cbB9DdDa1247ae4b4eEEE3C569A2190ac401;
    address internal constant BASE_USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address internal constant BH_GRO_ECO_VAULT = 0xb038cF3e233b78225F6D350AC8319bEC8457db4A;
    address internal constant BASE_USDC_MYT = 0xb8BeFE5a6941ca4022a52042075ff269C3C67467;
    uint256 internal constant BASE_FORK_BLOCK = 70_861_318;

    DeployBhGROecoStrategyScript internal deployScript;
    TestERC20 internal assetToken;
    ERC4626Mock internal targetVault;
    MockMYTVault internal myt;
    address internal newOwner;

    function setUp() public {
        vm.chainId(8453);
        deployScript = new DeployBhGROecoStrategyScript();
        assetToken = new TestERC20(1_000_000e6, 6);
        targetVault = new ERC4626Mock(address(assetToken));
        myt = new MockMYTVault(address(this), address(assetToken));
        newOwner = makeAddr("newOwner");
    }

    function test_deployBhGROecoStrategy_setsCoreAddressesAndSafetyDefaults() public {
        DeployBhGROecoStrategyScript.BhGROecoDeployConfig memory config = _config(address(myt), address(targetVault));
        bytes32 expectedSalt = deployScript.deploymentSalt(config.params.owner, config.strategyName);
        address expectedAddress = deployScript.predictERC4626StrategyAddress(
            address(deployScript), expectedSalt, config.myt, config.params, config.targetVault
        );

        ERC4626Strategy strategy = ERC4626Strategy(deployScript.deployBhGROecoStrategy(newOwner, config));

        assertEq(address(strategy), expectedAddress, "unexpected CREATE2 address");
        assertEq(address(strategy.MYT()), address(myt), "unexpected MYT");
        assertEq(address(strategy.mytAsset()), address(assetToken), "unexpected MYT asset");
        assertEq(address(strategy.vault()), address(targetVault), "unexpected target vault");
        assertEq(strategy.owner(), newOwner, "unexpected owner");
        assertTrue(strategy.killSwitch(), "kill switch should be enabled");
        assertFalse(strategy.canForceDeallocate(), "force deallocation should default disabled");

        (, string memory name, string memory protocol, IMYTStrategy.RiskClass riskClass,,,,,) = strategy.params();
        assertEq(name, "Birch Hill Groma Ecosystem USDC", "unexpected name");
        assertEq(protocol, "Morpho V2", "unexpected protocol");
        assertEq(uint256(riskClass), uint256(IMYTStrategy.RiskClass.HIGH), "unexpected risk class");
    }

    function test_deployBhGROecoStrategy_distinctStrategyNamesProduceUniqueAddresses() public {
        DeployBhGROecoStrategyScript.BhGROecoDeployConfig memory configV1 = _config(address(myt), address(targetVault));
        DeployBhGROecoStrategyScript.BhGROecoDeployConfig memory configV2 = _config(address(myt), address(targetVault));
        configV2.strategyName = "bhGROeco-v2";

        address addrV1 = deployScript.deployBhGROecoStrategy(newOwner, configV1);
        address addrV2 = deployScript.deployBhGROecoStrategy(newOwner, configV2);

        assertTrue(addrV1 != addrV2, "different strategy names should deploy to distinct addresses");
    }

    function test_deployBhGROecoStrategy_revertsForEmptyStrategyName() public {
        DeployBhGROecoStrategyScript.BhGROecoDeployConfig memory config = _config(address(myt), address(targetVault));
        config.strategyName = "";

        vm.expectRevert(StrategyDeploymentHelper.EmptyStrategyName.selector);
        deployScript.deployBhGROecoStrategy(newOwner, config);
    }

    function test_deployBhGROecoStrategy_revertsOffBase() public {
        DeployBhGROecoStrategyScript.BhGROecoDeployConfig memory config = _config(address(myt), address(targetVault));
        vm.chainId(1);

        vm.expectRevert(abi.encodeWithSelector(BaseERC4626DeploymentScript.InvalidBaseChain.selector, 1));
        deployScript.deployBhGROecoStrategy(newOwner, config);
    }

    function test_deployBhGROecoStrategy_revertsForMissingMYTCode() public {
        address missingMYT = makeAddr("missingMYT");
        DeployBhGROecoStrategyScript.BhGROecoDeployConfig memory config = _config(missingMYT, address(targetVault));

        vm.expectRevert(abi.encodeWithSelector(BaseERC4626DeploymentScript.DeploymentTargetHasNoCode.selector, missingMYT));
        deployScript.deployBhGROecoStrategy(newOwner, config);
    }

    function test_run_fork_deploysAgainstLiveBaseBhGROecoVault() public {
        vm.createSelectFork(vm.envOr("BASE_RPC_URL", string("https://base.gateway.tenderly.co")), BASE_FORK_BLOCK);

        vm.deal(DEPLOYER, 10 ether);

        DeployBhGROecoStrategyScript forkDeployScript = new DeployBhGROecoStrategyScript();
        bytes32 expectedSalt = forkDeployScript.deploymentSalt(DEPLOYER, forkDeployScript.strategyName());
        address expectedAddress = forkDeployScript.predictERC4626StrategyAddress(
            forkDeployScript.CREATE2_DEPLOYER(), expectedSalt, BASE_USDC_MYT, forkDeployScript.defaultParams(), BH_GRO_ECO_VAULT
        );

        ERC4626Strategy strategy = ERC4626Strategy(forkDeployScript.run());

        assertEq(address(strategy), expectedAddress, "unexpected broadcasted CREATE2 address");
        assertEq(address(strategy.MYT()), BASE_USDC_MYT, "unexpected MYT");
        assertEq(address(strategy.mytAsset()), BASE_USDC, "unexpected MYT asset");
        assertEq(address(strategy.vault()), BH_GRO_ECO_VAULT, "unexpected target vault");
        assertEq(IERC4626(BH_GRO_ECO_VAULT).asset(), BASE_USDC, "target vault asset mismatch");
        assertEq(IERC20Metadata(BH_GRO_ECO_VAULT).symbol(), "bhGROeco", "unexpected vault symbol");
        assertEq(strategy.owner(), BASE_NEW_OWNER, "unexpected owner");
        assertTrue(strategy.killSwitch(), "kill switch should be enabled");
        assertFalse(strategy.canForceDeallocate(), "force deallocation should default disabled");
        assertEq(strategy.realAssets(), 0, "new strategy should have no assets");
    }

    function test_defaultParams_usesBaseBhGROecoDefaults() public view {
        IMYTStrategy.StrategyParams memory params = deployScript.defaultParams();

        assertEq(params.owner, DEPLOYER, "unexpected owner");
        assertEq(deployScript.newOwner(), BASE_NEW_OWNER, "unexpected final owner");
        assertEq(deployScript.strategyName(), "bhGROeco-v1", "unexpected strategy name");
        assertEq(deployScript.USDC(), BASE_USDC, "unexpected USDC");
        assertEq(deployScript.BH_GRO_ECO_VAULT(), BH_GRO_ECO_VAULT, "unexpected target vault");
        assertEq(params.name, "Birch Hill Groma Ecosystem USDC", "unexpected name");
        assertEq(params.protocol, "Morpho V2", "unexpected protocol");
        assertEq(uint256(params.riskClass), uint256(IMYTStrategy.RiskClass.HIGH), "unexpected risk class");
        assertEq(params.cap, 10_000e6, "unexpected cap");
        assertEq(params.globalCap, 0.1e18, "unexpected global cap");
        assertEq(params.estimatedYield, 512, "unexpected estimated yield");
        assertFalse(params.additionalIncentives, "unexpected incentives flag");
        assertEq(params.slippageBPS, 50, "unexpected slippage");
    }

    function _config(address testMYT, address vault) internal view returns (DeployBhGROecoStrategyScript.BhGROecoDeployConfig memory config) {
        IMYTStrategy.StrategyParams memory params = deployScript.defaultParams();
        params.owner = address(deployScript);
        config = DeployBhGROecoStrategyScript.BhGROecoDeployConfig({
            myt: testMYT,
            targetVault: vault,
            strategyName: deployScript.strategyName(),
            params: params
        });
    }
}

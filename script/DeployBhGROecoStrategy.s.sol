// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {console} from "forge-std/Script.sol";
import {IMYTStrategy} from "../src/interfaces/IMYTStrategy.sol";
import {ERC4626Strategy} from "../src/strategies/ERC4626Strategy.sol";
import {BaseERC4626DeploymentScript} from "./BaseERC4626Deployment.s.sol";

/// @notice Deploys the Birch Hill Groma Ecosystem USDC Morpho Vault V2 strategy on Base via CREATE2.
contract DeployBhGROecoStrategyScript is BaseERC4626DeploymentScript {
    address public deployerAddr = 0xf456A36B04B0951Cd19d6D8aA0c0b3b0a07f9fF2;
    address public newOwner = 0x24E9cbB9DdDa1247ae4b4eEEE3C569A2190ac401;
    string public strategyName = "bhGROeco-v1";

    address public constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address public constant BH_GRO_ECO_VAULT = 0xb038cF3e233b78225F6D350AC8319bEC8457db4A;
    address public constant BASE_USDC_MYT = 0xb8BeFE5a6941ca4022a52042075ff269C3C67467;

    struct BhGROecoDeployConfig {
        address myt;
        address targetVault;
        string strategyName;
        IMYTStrategy.StrategyParams params;
    }

    function defaultParams() public view returns (IMYTStrategy.StrategyParams memory) {
        return IMYTStrategy.StrategyParams({
            owner: deployerAddr,
            name: "Birch Hill Groma Ecosystem USDC",
            protocol: "Morpho V2",
            riskClass: IMYTStrategy.RiskClass.HIGH,
            cap: 10_000e6,
            globalCap: 0.1e18,
            estimatedYield: 512,
            additionalIncentives: false,
            slippageBPS: 50
        });
    }

    function deploymentSalt(address deployer, string memory strategyName_) public pure returns (bytes32) {
        return computeStrategySalt(deployer, strategyName_);
    }

    function deployBhGROecoStrategy(address targetOwner, BhGROecoDeployConfig memory config) public returns (address strategyAddr) {
        _validateERC4626Deployment(targetOwner, config.myt, config.targetVault, config.params.owner);
        bytes32 salt = computeStrategySalt(config.params.owner, config.strategyName);

        ERC4626Strategy strategy = new ERC4626Strategy{salt: salt}(config.myt, config.params, config.targetVault);
        strategyAddr = address(strategy);

        // Keep allocation disabled until curator configuration and smoke tests are complete.
        strategy.setKillSwitch(true);
        strategy.transferOwnership(targetOwner);
    }

    function run() public returns (address strategyAddr) {
        BhGROecoDeployConfig memory config = BhGROecoDeployConfig({
            myt: BASE_USDC_MYT,
            targetVault: BH_GRO_ECO_VAULT,
            strategyName: strategyName,
            params: defaultParams()
        });

        _validateBaseAsset(newOwner, config.myt, config.targetVault, config.params.owner, USDC);
        bytes32 salt = deploymentSalt(config.params.owner, config.strategyName);

        vm.startBroadcast(deployerAddr);
        strategyAddr = deployBhGROecoStrategy(newOwner, config);
        vm.stopBroadcast();

        console.log("bhGROeco deployment salt:");
        console.logBytes32(salt);
        console.log("bhGROeco ERC4626Strategy deployed at:", strategyAddr);
    }
}

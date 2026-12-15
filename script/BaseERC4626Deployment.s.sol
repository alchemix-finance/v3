// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script} from "forge-std/Script.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {IMYTStrategy} from "../src/interfaces/IMYTStrategy.sol";
import {ERC4626Strategy} from "../src/strategies/ERC4626Strategy.sol";
import {StrategyDeploymentHelper} from "./StrategyDeploymentHelper.sol";

/// @notice Shared validation and deterministic CREATE2 helpers for Base ERC4626 strategy deployments.
abstract contract BaseERC4626DeploymentScript is Script {
    uint256 public constant BASE_CHAIN_ID = 8453;
    address public constant CREATE2_DEPLOYER = StrategyDeploymentHelper.CREATE2_DEPLOYER;

    error InvalidBaseChain(uint256 actualChainId);
    error ZeroDeploymentAddress();
    error DeploymentTargetHasNoCode(address target);
    error DeploymentAssetMismatch(address target, address expectedAsset, address actualAsset);

    /// @notice Derive a domain separated CREATE2 salt from the deployer address and strategy name.
    function computeStrategySalt(address deployer, string memory strategyName) public pure returns (bytes32) {
        return StrategyDeploymentHelper.computeSalt(deployer, strategyName);
    }

    /// @notice Predict the CREATE2 address of an ERC4626Strategy for a given factory and salt.
    function predictERC4626StrategyAddress(
        address create2Deployer,
        bytes32 salt,
        address myt,
        IMYTStrategy.StrategyParams memory params,
        address targetVault
    ) public pure returns (address) {
        return StrategyDeploymentHelper.predictAddress(
            create2Deployer, salt, type(ERC4626Strategy).creationCode, abi.encode(myt, params, targetVault)
        );
    }

    function _validateERC4626Deployment(address targetOwner, address myt, address targetVault, address paramsOwner) internal view returns (address asset) {
        if (block.chainid != BASE_CHAIN_ID) revert InvalidBaseChain(block.chainid);
        if (targetOwner == address(0) || myt == address(0) || targetVault == address(0) || paramsOwner == address(0)) {
            revert ZeroDeploymentAddress();
        }
        if (myt.code.length == 0) revert DeploymentTargetHasNoCode(myt);
        if (targetVault.code.length == 0) revert DeploymentTargetHasNoCode(targetVault);

        asset = IERC4626(myt).asset();
        if (asset == address(0)) revert ZeroDeploymentAddress();
        if (asset.code.length == 0) revert DeploymentTargetHasNoCode(asset);

        address targetAsset = IERC4626(targetVault).asset();
        if (targetAsset != asset) revert DeploymentAssetMismatch(targetVault, asset, targetAsset);
    }

    function _validateBaseAsset(address targetOwner, address myt, address targetVault, address paramsOwner, address expectedAsset) internal view {
        address actualAsset = _validateERC4626Deployment(targetOwner, myt, targetVault, paramsOwner);
        if (actualAsset != expectedAsset) revert DeploymentAssetMismatch(myt, expectedAsset, actualAsset);
    }
}

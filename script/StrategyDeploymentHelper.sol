// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice Shared CREATE2 salt and address prediction helpers for strategy deploy scripts.
library StrategyDeploymentHelper {
    address internal constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    string internal constant SALT_DOMAIN = "ALCHEMIX_V3_STRATEGY";

    error ZeroDeployer();
    error EmptyStrategyName();

    /// @notice Derive a domain separated CREATE2 salt from the deployer address and strategy name.
    function computeSalt(address deployer, string memory strategyName) internal pure returns (bytes32) {
        if (deployer == address(0)) revert ZeroDeployer();
        if (bytes(strategyName).length == 0) revert EmptyStrategyName();
        return keccak256(abi.encode(SALT_DOMAIN, deployer, strategyName));
    }

    /// @notice Predict the CREATE2 address for any strategy given its factory, salt, creation code, and constructor args.
    function predictAddress(address create2Deployer, bytes32 salt, bytes memory creationCode, bytes memory encodedArgs)
        internal
        pure
        returns (address)
    {
        bytes32 initCodeHash = keccak256(abi.encodePacked(creationCode, encodedArgs));
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), create2Deployer, salt, initCodeHash)))));
    }
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TokenUtils} from "../../libraries/TokenUtils.sol";
import {IStrategyRoute} from "../interfaces/IStrategyRoute.sol";

interface IEtherfiDepositAdapter {
    function depositWETHForWeETH(uint256 amount, address referral) external returns (uint256);
}

/// @title WeETHDepositRoute
/// @notice Example deposit route: WETH into weETH at Ether.fi's own rate, through the DepositAdapter that
/// `EtherfiEETHMYTStrategy` already calls. It shows the size of a route. It holds nothing between calls.
/// @dev Deposit only. A withdraw route (instant redemption or the withdrawal queue) is a separate contract.
contract WeETHDepositRoute is IStrategyRoute {
    address public immutable asset; // WETH
    address public immutable token; // weETH
    IEtherfiDepositAdapter public immutable depositAdapter;

    error WithdrawNotSupported();

    constructor(address _weth, address _weETH, address _depositAdapter) {
        asset = _weth;
        token = _weETH;
        depositAdapter = IEtherfiDepositAdapter(_depositAdapter);
    }

    function deposit(uint256 assets) external returns (uint256 tokensOut) {
        TokenUtils.safeTransferFrom(asset, msg.sender, address(this), assets);
        TokenUtils.safeApprove(asset, address(depositAdapter), assets);
        depositAdapter.depositWETHForWeETH(assets, address(0));
        TokenUtils.safeApprove(asset, address(depositAdapter), 0);
        tokensOut = IERC20(token).balanceOf(address(this));
        TokenUtils.safeTransfer(token, msg.sender, tokensOut);
    }

    function withdraw(uint256) external pure returns (uint256) {
        revert WithdrawNotSupported();
    }
}

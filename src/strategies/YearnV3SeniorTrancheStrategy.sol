// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ERC4626Strategy} from "./ERC4626Strategy.sol";
import {TokenUtils} from "../libraries/TokenUtils.sol";

interface IYearnV3Tranche {
    function SENIOR() external view returns (address);
    function COOLDOWN_DURATION() external view returns (uint256);
    function withdraw(uint256 assets, address receiver, address owner, uint256 maxLoss) external returns (uint256);
    function redeem(uint256 shares, address receiver, address owner, uint256 maxLoss) external returns (uint256);
}

/**
 * @title YearnV3SeniorTrancheStrategy
 * @notice ERC4626Strategy for Yearn V3 senior tranche strategies, which never carry a withdrawal cooldown.
 */
contract YearnV3SeniorTrancheStrategy is ERC4626Strategy {
    constructor(address _myt, StrategyParams memory _params, address _vault)
        ERC4626Strategy(_myt, _params, _vault)
    {
        require(IYearnV3Tranche(_vault).SENIOR() == address(0), "Not senior tranche");
        require(IYearnV3Tranche(_vault).COOLDOWN_DURATION() == 0, "Tranche has cooldown");
    }

    function _deallocate(uint256 amount) internal virtual override returns (uint256) {
        uint256 idleBalance = _idleAssets();

        if (idleBalance < amount) {
            IYearnV3Tranche(address(vault)).withdraw(
                amount - idleBalance, address(this), address(this), params.slippageBPS
            );

            uint256 dustGap = amount > _idleAssets() ? amount - _idleAssets() : 0;
            uint256 redeemable = vault.maxRedeem(address(this));
            if (dustGap > 0 && redeemable > 0) {
                uint256 gapShares = vault.convertToShares(dustGap) + 3;
                IYearnV3Tranche(address(vault)).redeem(
                    gapShares < redeemable ? gapShares : redeemable, address(this), address(this), 10_000
                );
            }
        }

        _ensureIdleBalance(address(mytAsset), amount);
        TokenUtils.safeApprove(address(mytAsset), msg.sender, amount);
        return amount;
    }

    function _previewAdjustedWithdraw(uint256 amount) internal view virtual override returns (uint256) {
        uint256 available = _idleAssets() + vault.maxWithdraw(address(this));
        uint256 capped = amount < available ? amount : available;
        if (capped == 0) return 0;
        return super._previewAdjustedWithdraw(capped);
    }
}

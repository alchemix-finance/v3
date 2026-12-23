// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice A deposit or withdraw path that an AuctionRouteStrategy can plug in after launch.
/// @dev The strategy approves the route for exactly the amount of one call, calls it, and measures its own
/// balances before and after. It ignores the return value and checks what it received against its price feed.
/// A route therefore holds no funds between calls and needs no trust beyond the strategy's slippage bound.
interface IStrategyRoute {
    /// @notice The vault asset the route takes on deposit and pays on withdraw (WETH, USDC).
    function asset() external view returns (address);

    /// @notice The position token the route pays on deposit and takes on withdraw.
    function token() external view returns (address);

    /// @notice Pull `assets` of the vault asset from the caller and send it the position token.
    function deposit(uint256 assets) external returns (uint256 tokensOut);

    /// @notice Pull `tokens` of the position token from the caller and send it the vault asset.
    function withdraw(uint256 tokens) external returns (uint256 assetsOut);
}

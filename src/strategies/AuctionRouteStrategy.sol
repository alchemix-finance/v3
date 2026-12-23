// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {OraclePricedSwapStrategy} from "./OraclePricedSwapStrategy.sol";
import {TokenUtils} from "../libraries/TokenUtils.sol";
import {IStrategyRoute} from "./interfaces/IStrategyRoute.sol";

interface IGPv2Settlement {
    function domainSeparator() external view returns (bytes32);
    function vaultRelayer() external view returns (address);
}

/// @title AuctionRouteStrategy
/// @notice A generic MYT strategy for one ERC20 with a price feed in the vault asset. It launches with no
/// protocol-specific code and gains direct routes later, without a redeploy.
///
/// Three ways in and out, all valued and floored by the same feed, and all held to the owner's absolute
/// price limits (`maxEnterPrice`, `minExitPrice`), which no feed reading can loosen:
///
/// 1. Auction orders (launch route). An operator posts a CoW Protocol order from this contract. The contract
///    signs by ERC-1271: `isValidSignature` accepts only the one live order per side, and checks the feed
///    floor and the kill switch again at settlement. Fills are delayed, so entry is two steps (allocate
///    parks the asset here, an order converts it) and exit is two steps (an order sells the token for the
///    asset, deallocate returns it).
/// 2. Direct routes (added later). The owner plugs in an `IStrategyRoute` for deposit, for withdraw, or for
///    both, behind a timelock. `allocate` and `deallocate` with the direct action then convert in the same
///    call, bounded by the feed floor.
/// 3. 0x swaps, inherited unchanged from `OraclePricedSwapStrategy` (the swap action).
///
/// `realAssets` is the parent's: idle asset plus token balance at the feed price. Tokens under an open order
/// stay here until settlement, so they count throughout.
contract AuctionRouteStrategy is OraclePricedSwapStrategy {
    enum Side {
        Enter, // sell the vault asset, buy the token
        Exit // sell the token, buy the vault asset
    }

    enum RouteKind {
        Deposit,
        Withdraw
    }

    struct Order {
        bytes32 digest; // EIP-712 digest GPv2Settlement passes to isValidSignature
        uint256 sellAmount;
        uint256 buyAmount;
        uint32 validTo;
    }

    struct PendingRoute {
        address route;
        uint64 executableAt;
    }

    uint256 internal constant BPS = 10_000;
    bytes4 internal constant ERC1271_MAGIC = 0x1626ba7e;
    bytes4 internal constant ERC1271_INVALID = 0xffffffff;

    /// @dev GPv2Order.TYPE_HASH, KIND_SELL and BALANCE_ERC20. The fork test recomputes all three.
    bytes32 internal constant ORDER_TYPE_HASH = 0xd5a25ba2e97094ad7d83dc28a6572da797d6b3e7fc6663bd93efb789fc17e489;
    bytes32 internal constant KIND_SELL = 0xf3b277728b3fee749481eb3e0b3b48980dbbab78658fc419025cb16eee346775;
    bytes32 internal constant BALANCE_ERC20 = 0x5a28e9363bb942b639270062aa6bb295f434bcdfc42c97267bf003f272060dc9;

    /// @notice The position token.
    address public immutable token;
    address public immutable settlement;
    address public immutable vaultRelayer;
    bytes32 public immutable settlementDomainSeparator;
    /// @notice Longest delay the owner may set, so a mistake cannot lock routes out for good.
    uint256 public constant MAX_ROUTE_TIMELOCK = 30 days;
    /// @notice Delay between submitRoute and acceptRoute. The owner adjusts it: a longer delay applies at
    /// once, a shorter one must first wait out the current delay.
    uint256 public routeTimelock;
    /// @notice A shorter delay waiting to take effect. `executableAt` is zero when none is pending.
    uint256 public pendingRouteTimelock;
    uint256 public pendingRouteTimelockExecutableAt;
    uint256 internal immutable assetUnit; // 10 ** asset decimals
    uint256 internal immutable tokenUnit; // 10 ** token decimals

    /// @notice Absolute price limits, in vault asset per one token, WAD (1e18 = one asset per token).
    /// No path buys the token above `maxEnterPrice` or sells it below `minExitPrice`, whatever the feed
    /// reads. They bind orders (at post and at settlement), direct routes and 0x swaps. A side whose
    /// limit is zero is closed: it starts closed, and no order, route or swap trades on it until the
    /// owner sets its limit. Moving the asset with no trade (parking it, returning idle asset) stays open.
    uint256 public maxEnterPrice;
    uint256 public minExitPrice;

    /// @notice Accounts that may post and cancel orders. The owner always may.
    mapping(address => bool) public isOperator;
    /// @notice Largest sellAmount one order may carry, per side. Zero closes the side.
    mapping(Side => uint256) public maxOrderSell;
    /// @notice Longest life of an order, in seconds.
    uint32 public maxOrderDuration;
    /// @notice Shortest time between two posts on one side, in seconds.
    uint32 public minOrderInterval;
    mapping(Side => uint256) public lastPostAt;
    /// @notice The one live order per side. A new post replaces it.
    mapping(Side => Order) public orders;

    address public depositRoute;
    address public withdrawRoute;
    mapping(RouteKind => PendingRoute) public pendingRoute;
    /// @notice True once the owner has locked a route kind for good. No route of that kind can be
    /// submitted or accepted again. The live route can still be revoked, and then stays empty.
    mapping(RouteKind => bool) public routeLocked;
    /// @notice Whether VaultV2.forceDeallocate may use this strategy (idle asset, plus the withdraw route).
    bool public forceDeallocateEnabled = true;

    event OperatorSet(address indexed operator, bool allowed);
    event OrderLimitsSet(uint256 maxEnterSell, uint256 maxExitSell, uint32 maxOrderDuration, uint32 minOrderInterval);
    event OrderPosted(Side indexed side, bytes32 indexed digest, uint256 sellAmount, uint256 buyAmount, uint32 validTo, bytes32 appData, bytes orderUid);
    event OrderCancelled(Side indexed side, bytes32 indexed digest);
    event RouteSubmitted(RouteKind indexed kind, address indexed route, uint256 executableAt);
    event RouteSet(RouteKind indexed kind, address indexed route);
    event ForceDeallocateEnabledSet(bool enabled);
    event RouteLocked(RouteKind indexed kind, address indexed route);
    event RouteTimelockSubmitted(uint256 newTimelock, uint256 executableAt);
    event RouteTimelockSet(uint256 newTimelock);
    event PriceLimitsSet(uint256 maxEnterPrice, uint256 minExitPrice);

    error NotOperator(address caller);
    error SideClosed(Side side);
    error OrderTooLarge(uint256 sellAmount, uint256 maxSell);
    error OrderTooLong(uint32 validTo, uint256 maxValidTo);
    error OrderTooSoon(uint256 nextPostAt);
    error BelowFloor(uint256 buyAmount, uint256 floor);
    error WorseThanPriceLimit(Side side, uint256 received, uint256 required);
    error PriceLimitNotSet(Side side);
    error RouteMismatch(address route);
    error RouteNotReady(uint256 executableAt);
    error NoPendingRoute();
    error RouteIsLocked(RouteKind kind);
    error RouteTimelockTooLong(uint256 timelock, uint256 maxTimelock);
    error NoPendingRouteTimelock();

    modifier onlyOperator() {
        if (!isOperator[msg.sender] && msg.sender != owner()) revert NotOperator(msg.sender);
        _;
    }

    constructor(
        address _myt,
        StrategyParams memory _params,
        address _token,
        address _tokenOracle,
        uint256 _maxOracleStaleness,
        address _settlement,
        uint256 _routeTimelock
    ) OraclePricedSwapStrategy(_myt, _params, _tokenOracle, _maxOracleStaleness) {
        require(_token != address(0) && _token != MYT.asset(), "Bad token");
        token = _token;
        settlement = _settlement;
        vaultRelayer = IGPv2Settlement(_settlement).vaultRelayer();
        settlementDomainSeparator = IGPv2Settlement(_settlement).domainSeparator();
        if (_routeTimelock > MAX_ROUTE_TIMELOCK) revert RouteTimelockTooLong(_routeTimelock, MAX_ROUTE_TIMELOCK);
        routeTimelock = _routeTimelock;
        assetUnit = 10 ** IERC20Metadata(MYT.asset()).decimals();
        tokenUnit = 10 ** IERC20Metadata(_token).decimals();
    }

    /* ========== AUCTION ORDERS ========== */

    /// @notice Post a fill-or-kill CoW sell order from this contract. It replaces the side's live order.
    /// @dev The caller then sends the same order to the CoW order book with `signingScheme: eip1271` and
    /// `from` = this contract. `appData` must match the hash the order book derives for that submission.
    /// It cannot weaken the order: the receiver is this contract, the fee is zero, and `buyAmount` is the
    /// least this contract accepts for the whole `sellAmount`.
    /// @return digest The order digest, which `isValidSignature` will accept.
    /// @return orderUid The CoW order uid (digest, owner, validTo).
    function postOrder(Side side, uint256 sellAmount, uint256 buyAmount, uint32 validTo, bytes32 appData)
        external
        onlyOperator
        returns (bytes32 digest, bytes memory orderUid)
    {
        if (side == Side.Enter && killSwitch) revert StrategyAllocationPaused(address(this));
        uint256 maxSell = maxOrderSell[side];
        if (maxSell == 0) revert SideClosed(side);
        if (sellAmount == 0) revert InvalidAmount(1, 0);
        if (sellAmount > maxSell) revert OrderTooLarge(sellAmount, maxSell);
        if (validTo <= block.timestamp || validTo > block.timestamp + maxOrderDuration) {
            revert OrderTooLong(validTo, block.timestamp + maxOrderDuration);
        }
        uint256 nextPostAt = lastPostAt[side] + minOrderInterval;
        if (lastPostAt[side] != 0 && block.timestamp < nextPostAt) revert OrderTooSoon(nextPostAt);

        (address sellToken, address buyToken) = _pair(side);
        _ensureIdleBalance(sellToken, sellAmount);
        uint256 floor = _floor(side, sellAmount);
        if (buyAmount < floor) revert BelowFloor(buyAmount, floor);

        digest = _orderDigest(sellToken, buyToken, sellAmount, buyAmount, validTo, appData);
        orders[side] = Order({digest: digest, sellAmount: sellAmount, buyAmount: buyAmount, validTo: validTo});
        lastPostAt[side] = block.timestamp;
        TokenUtils.safeApprove(sellToken, vaultRelayer, 0);
        TokenUtils.safeApprove(sellToken, vaultRelayer, sellAmount);

        orderUid = abi.encodePacked(digest, address(this), validTo);
        emit OrderPosted(side, digest, sellAmount, buyAmount, validTo, appData, orderUid);
    }

    /// @notice Withdraw the side's live order and its relayer approval.
    function cancelOrder(Side side) external onlyOperator {
        bytes32 digest = orders[side].digest;
        delete orders[side];
        (address sellToken,) = _pair(side);
        TokenUtils.safeApprove(sellToken, vaultRelayer, 0);
        emit OrderCancelled(side, digest);
    }

    /// @notice ERC-1271. GPv2Settlement calls this inside `settle` with the order digest.
    /// @dev Valid only for the live order of a side, before its expiry, while it still clears the feed
    /// floor. An Enter order is also invalid while the kill switch is on. A stale feed reverts, which fails
    /// the settlement. GPv2Settlement itself stops a filled order from filling twice.
    function isValidSignature(bytes32 hash, bytes calldata) external view returns (bytes4) {
        if (hash == bytes32(0)) return ERC1271_INVALID;
        Side side;
        if (hash == orders[Side.Enter].digest) {
            if (killSwitch) return ERC1271_INVALID;
            side = Side.Enter;
        } else if (hash == orders[Side.Exit].digest) {
            side = Side.Exit;
        } else {
            return ERC1271_INVALID;
        }
        Order memory order = orders[side];
        if (block.timestamp > order.validTo) return ERC1271_INVALID;
        if ((side == Side.Enter ? maxEnterPrice : minExitPrice) == 0) return ERC1271_INVALID;
        if (order.buyAmount < _floor(side, order.sellAmount)) return ERC1271_INVALID;
        return ERC1271_MAGIC;
    }

    /// @notice The least `buyAmount` an order selling `sellAmount` may ask for right now.
    function orderFloor(Side side, uint256 sellAmount) external view returns (uint256) {
        return _floor(side, sellAmount);
    }

    function _pair(Side side) internal view returns (address sellToken, address buyToken) {
        return side == Side.Enter ? (_asset(), token) : (token, _asset());
    }

    /// @dev The larger of two floors: the feed value of `sellAmount` in the buy token less the slippage
    /// allowance, and the owner's absolute price limit.
    function _floor(Side side, uint256 sellAmount) internal view returns (uint256 floor) {
        if (side == Side.Enter) {
            floor = _assetToOracleTokenDown((sellAmount * (BPS - params.slippageBPS)) / BPS);
        } else {
            floor = _roundUpMulDiv(_oracleTokenToAsset(sellAmount), BPS - params.slippageBPS, BPS);
        }
        uint256 limitFloor = _priceLimitFloor(side, sellAmount);
        if (limitFloor > floor) floor = limitFloor;
        if (floor == 0) floor = 1;
    }

    /// @dev The least buy amount the absolute price limit allows for `sellAmount`, rounded up. Reverts
    /// while the side's limit is unset, so every trading path is closed until the owner sets it.
    function _priceLimitFloor(Side side, uint256 sellAmount) internal view returns (uint256) {
        if (side == Side.Enter) {
            uint256 maxPrice = maxEnterPrice;
            if (maxPrice == 0) revert PriceLimitNotSet(side);
            // tokens = assets / price
            return _roundUpMulDiv(sellAmount * tokenUnit, 1e18, maxPrice * assetUnit);
        }
        uint256 minPrice = minExitPrice;
        if (minPrice == 0) revert PriceLimitNotSet(side);
        // assets = tokens * price
        return _roundUpMulDiv(sellAmount * minPrice, assetUnit, 1e18 * tokenUnit);
    }

    function _checkPriceLimit(Side side, uint256 sold, uint256 received) internal view {
        uint256 required = _priceLimitFloor(side, sold);
        if (received < required) revert WorseThanPriceLimit(side, received, required);
    }

    /// @dev GPv2Order.hash for a fill-or-kill sell order paid to this contract, with a zero fee and plain
    /// ERC20 balances on both sides.
    function _orderDigest(
        address sellToken,
        address buyToken,
        uint256 sellAmount,
        uint256 buyAmount,
        uint32 validTo,
        bytes32 appData
    ) internal view returns (bytes32) {
        bytes32 structHash = keccak256(
            abi.encode(
                ORDER_TYPE_HASH,
                sellToken,
                buyToken,
                address(this), // receiver
                sellAmount,
                buyAmount,
                validTo,
                appData,
                uint256(0), // feeAmount
                KIND_SELL,
                false, // partiallyFillable
                BALANCE_ERC20,
                BALANCE_ERC20
            )
        );
        return keccak256(abi.encodePacked("\x19\x01", settlementDomainSeparator, structHash));
    }

    /* ========== DIRECT ROUTES ========== */

    /// @dev Direct allocate. With no deposit route the asset parks here, counted at par, until an Enter
    /// order converts it. With a route it converts now, floored by the feed.
    function _allocate(uint256 amount) internal override returns (uint256) {
        _ensureIdleBalance(_asset(), amount);
        address route = depositRoute;
        if (route == address(0)) return amount;

        uint256 minTokenOut = _floor(Side.Enter, amount);
        uint256 tokenBefore = IERC20(token).balanceOf(address(this));
        TokenUtils.safeApprove(_asset(), route, amount);
        IStrategyRoute(route).deposit(amount);
        TokenUtils.safeApprove(_asset(), route, 0);
        uint256 tokenReceived = IERC20(token).balanceOf(address(this)) - tokenBefore;
        if (tokenReceived < minTokenOut) revert InvalidAmount(minTokenOut, tokenReceived);
        return amount;
    }

    /// @dev Direct deallocate. Idle asset first. A shortfall goes through the withdraw route when one is
    /// set: the route receives at most the feed value of the shortfall plus the slippage allowance, and
    /// must return at least the shortfall.
    function _deallocate(uint256 amount) internal override returns (uint256) {
        uint256 idleBalance = _idleAssets();
        if (idleBalance < amount) {
            address route = withdrawRoute;
            if (route == address(0)) revert InsufficientBalance(amount, idleBalance);

            uint256 shortfall = amount - idleBalance;
            uint256 maxAssetIn = _roundUpMulDiv(shortfall, BPS, BPS - params.slippageBPS);
            uint256 tokenIn = _prepareOracleTokenForSwap(_assetToOracleTokenUp(maxAssetIn));
            require(tokenIn > 0, "No token to withdraw");

            uint256 tokenBefore = IERC20(token).balanceOf(address(this));
            TokenUtils.safeApprove(token, route, tokenIn);
            IStrategyRoute(route).withdraw(tokenIn);
            TokenUtils.safeApprove(token, route, 0);
            uint256 idleAfter = _idleAssets();
            if (idleAfter < amount) revert InsufficientBalance(amount, idleAfter);
            _checkPriceLimit(Side.Exit, tokenBefore - IERC20(token).balanceOf(address(this)), idleAfter - idleBalance);
        }
        TokenUtils.safeApprove(_asset(), msg.sender, amount);
        return amount;
    }

    /* ========== 0x SWAPS (inherited), held to the absolute price limits ========== */

    function _allocationSwapGuard(uint256 assetAmountIn, uint256, uint256 oracleTokenReceived) internal view override {
        _checkPriceLimit(Side.Enter, assetAmountIn, oracleTokenReceived);
    }

    function _deallocate(uint256 amount, bytes memory callData) internal override returns (uint256 out) {
        uint256 idleBefore = _idleAssets();
        uint256 tokenBefore = IERC20(token).balanceOf(address(this));
        out = super._deallocate(amount, callData);
        uint256 tokenAfter = IERC20(token).balanceOf(address(this));
        if (tokenAfter < tokenBefore) {
            _checkPriceLimit(Side.Exit, tokenBefore - tokenAfter, _idleAssets() - idleBefore);
        }
    }

    /* ========== ROUTE ADMIN ========== */

    /// @notice Propose a route. It can be accepted after `routeTimelock`.
    function submitRoute(RouteKind kind, address route) external onlyOwner {
        if (routeLocked[kind]) revert RouteIsLocked(kind);
        if (route == address(0) || IStrategyRoute(route).asset() != _asset() || IStrategyRoute(route).token() != token) {
            revert RouteMismatch(route);
        }
        uint256 executableAt = block.timestamp + routeTimelock;
        pendingRoute[kind] = PendingRoute({route: route, executableAt: uint64(executableAt)});
        emit RouteSubmitted(kind, route, executableAt);
    }

    /// @notice Put a submitted route into use once its delay has passed.
    function acceptRoute(RouteKind kind) external onlyOwner {
        if (routeLocked[kind]) revert RouteIsLocked(kind);
        PendingRoute memory pending = pendingRoute[kind];
        if (pending.route == address(0)) revert NoPendingRoute();
        if (block.timestamp < pending.executableAt) revert RouteNotReady(pending.executableAt);
        delete pendingRoute[kind];
        _setRoute(kind, pending.route);
    }

    /// @notice Remove the live route and any pending one, at once. The auction and 0x paths remain.
    function revokeRoute(RouteKind kind) external onlyOwner {
        delete pendingRoute[kind];
        _setRoute(kind, address(0));
    }

    /// @notice End upgradeability for one route kind, for good. The live route stays as it is, any
    /// pending route is dropped, and no route of this kind can be submitted or accepted again.
    /// @dev There is no unlock. `revokeRoute` still works, as the emergency stop for a route whose venue
    /// fails; a revoked locked route cannot be replaced, and the auction and 0x paths remain.
    function lockRoute(RouteKind kind) external onlyOwner {
        delete pendingRoute[kind];
        routeLocked[kind] = true;
        emit RouteLocked(kind, kind == RouteKind.Deposit ? depositRoute : withdrawRoute);
    }

    /// @notice Change the route delay. A longer (or equal) delay applies at once and drops any pending
    /// shorter one. A shorter delay becomes pending and can be accepted after the current delay.
    /// @dev A route already submitted keeps the wait it was given.
    function submitRouteTimelock(uint256 newTimelock) external onlyOwner {
        if (newTimelock > MAX_ROUTE_TIMELOCK) revert RouteTimelockTooLong(newTimelock, MAX_ROUTE_TIMELOCK);
        if (newTimelock >= routeTimelock) {
            pendingRouteTimelock = 0;
            pendingRouteTimelockExecutableAt = 0;
            routeTimelock = newTimelock;
            emit RouteTimelockSet(newTimelock);
            return;
        }
        uint256 executableAt = block.timestamp + routeTimelock;
        pendingRouteTimelock = newTimelock;
        pendingRouteTimelockExecutableAt = executableAt;
        emit RouteTimelockSubmitted(newTimelock, executableAt);
    }

    /// @notice Put a submitted shorter delay into use once the current delay has passed.
    function acceptRouteTimelock() external onlyOwner {
        uint256 executableAt = pendingRouteTimelockExecutableAt;
        if (executableAt == 0) revert NoPendingRouteTimelock();
        if (block.timestamp < executableAt) revert RouteNotReady(executableAt);
        uint256 newTimelock = pendingRouteTimelock;
        pendingRouteTimelock = 0;
        pendingRouteTimelockExecutableAt = 0;
        routeTimelock = newTimelock;
        emit RouteTimelockSet(newTimelock);
    }

    function _setRoute(RouteKind kind, address route) internal {
        if (kind == RouteKind.Deposit) depositRoute = route;
        else withdrawRoute = route;
        emit RouteSet(kind, route);
    }

    /* ========== OWNER SETTINGS ========== */

    function setOperator(address operator, bool allowed) external onlyOwner {
        isOperator[operator] = allowed;
        emit OperatorSet(operator, allowed);
    }

    /// @notice Set the order controls. A zero max sell closes that side.
    function setOrderLimits(uint256 maxEnterSell, uint256 maxExitSell, uint32 _maxOrderDuration, uint32 _minOrderInterval)
        external
        onlyOwner
    {
        maxOrderSell[Side.Enter] = maxEnterSell;
        maxOrderSell[Side.Exit] = maxExitSell;
        maxOrderDuration = _maxOrderDuration;
        minOrderInterval = _minOrderInterval;
        emit OrderLimitsSet(maxEnterSell, maxExitSell, _maxOrderDuration, _minOrderInterval);
    }

    /// @notice Set the absolute price limits, in vault asset per one token, WAD. Zero closes that side.
    /// @dev Takes effect at once, on open orders too: an order that no longer clears the limit stops
    /// being valid at settlement.
    function setPriceLimits(uint256 _maxEnterPrice, uint256 _minExitPrice) external onlyOwner {
        maxEnterPrice = _maxEnterPrice;
        minExitPrice = _minExitPrice;
        emit PriceLimitsSet(_maxEnterPrice, _minExitPrice);
    }

    function setForceDeallocateEnabled(bool enabled) external onlyOwner {
        forceDeallocateEnabled = enabled;
        emit ForceDeallocateEnabledSet(enabled);
    }

    /* ========== OraclePricedSwapStrategy HOOKS ========== */

    function _canForceDeallocate() internal view override returns (bool) {
        return forceDeallocateEnabled;
    }

    function _isProtectedToken(address _token) internal view override returns (bool) {
        return _token == MYT.asset() || _token == token;
    }

    function _oracleToken() internal view override returns (address) {
        return token;
    }

    function _positionBalance() internal view override returns (uint256) {
        return IERC20(token).balanceOf(address(this));
    }

    function _prepareOracleTokenForSwap(uint256 maxOracleTokenIn) internal view override returns (uint256) {
        uint256 balance = IERC20(token).balanceOf(address(this));
        return maxOracleTokenIn > balance ? balance : maxOracleTokenIn;
    }
}

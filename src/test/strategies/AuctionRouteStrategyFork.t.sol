// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {VaultV2} from "../../../lib/vault-v2/src/VaultV2.sol";
import {IVaultV2} from "../../../lib/vault-v2/src/interfaces/IVaultV2.sol";
import {IMYTStrategy} from "../../interfaces/IMYTStrategy.sol";
import {AuctionRouteStrategy} from "../../strategies/AuctionRouteStrategy.sol";
import {IStrategyRoute} from "../../strategies/interfaces/IStrategyRoute.sol";
import {WeETHDepositRoute} from "../../strategies/routes/WeETHDepositRoute.sol";

interface IGPv2Auth {
    function manager() external view returns (address);
    function addSolver(address solver) external;
}

interface IGPv2SettlementFull {
    struct Trade {
        uint256 sellTokenIndex;
        uint256 buyTokenIndex;
        address receiver;
        uint256 sellAmount;
        uint256 buyAmount;
        uint32 validTo;
        bytes32 appData;
        uint256 feeAmount;
        uint256 flags;
        uint256 executedAmount;
        bytes signature;
    }

    struct Interaction {
        address target;
        uint256 value;
        bytes callData;
    }

    function settle(
        IERC20[] calldata tokens,
        uint256[] calldata clearingPrices,
        Trade[] calldata trades,
        Interaction[][3] calldata interactions
    ) external;
    function authenticator() external view returns (address);
}

interface IFeed {
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
}

/// A withdraw route for the test. It pays WETH from its own stock at a fixed WETH-per-token rate.
contract FixedRateRoute is IStrategyRoute {
    address public immutable asset;
    address public immutable token;
    uint256 public rate; // asset per token, 1e18

    constructor(address _asset, address _token, uint256 _rate) {
        asset = _asset;
        token = _token;
        rate = _rate;
    }

    function setRate(uint256 _rate) external {
        rate = _rate;
    }

    function deposit(uint256 assets) external returns (uint256 tokensOut) {
        IERC20(asset).transferFrom(msg.sender, address(this), assets);
        tokensOut = assets * 1e18 / rate;
        IERC20(token).transfer(msg.sender, tokensOut);
    }

    function withdraw(uint256 tokens) external returns (uint256 assetsOut) {
        IERC20(token).transferFrom(msg.sender, address(this), tokens);
        assetsOut = tokens * rate / 1e18;
        IERC20(asset).transfer(msg.sender, assetsOut);
    }
}

/// Stands in for the 0x AllowanceHolder: pulls the sell token and pays the buy token from its own stock.
contract MockSwapper {
    function swap(address sell, address buy, uint256 sellAmount, uint256 buyAmount) external {
        IERC20(sell).transferFrom(msg.sender, address(this), sellAmount);
        IERC20(buy).transfer(msg.sender, buyAmount);
    }
}

/// Mainnet fork. A fresh VaultV2 on WETH holds the strategy, so no live vault timelock is in the way.
/// Orders settle through the real GPv2Settlement: the test adds itself as a solver (the allow-list manager
/// is impersonated) and pays the buy side from the settlement contract's own balance.
contract AuctionRouteStrategyForkTest is Test {
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant WEETH = 0xCd5fE23C85820F7B72D0926FC9b05b43E359b7ee;
    address constant WEETH_ETH_FEED = 0x5c9C449BbC9a6075A2c061dF312a35fd1E05fF22; // Chainlink weETH / ETH
    address constant SETTLEMENT = 0x9008D19f58AAbD9eD0D60971565AA8510560ab41;
    address constant ETHERFI_DEPOSIT_ADAPTER = 0xcfC6d9Bd7411962Bfe7145451A7EF71A24b6A7A2;
    uint256 constant FORK_BLOCK = 26580144;
    uint256 constant ROUTE_TIMELOCK = 1 days;
    // Limits far from the ~1.1057 feed price: they open both sides without binding.
    uint256 constant LOOSE_MAX_ENTER = 2e18;
    uint256 constant LOOSE_MIN_EXIT = 0.5e18;
    uint256 constant EIP1271_FLAGS = 2 << 5; // sell, fill-or-kill, erc20 balances, eip1271

    VaultV2 vault;
    AuctionRouteStrategy strategy;
    address allocator = makeAddr("allocator");
    address operator = makeAddr("operator");
    address solver = makeAddr("solver");
    address eve = makeAddr("eve");

    function setUp() public {
        vm.createSelectFork(vm.envString("ETH_RPC_URL"), vm.envOr("ETH_FORK_BLOCK", FORK_BLOCK));

        vault = new VaultV2(address(this), WETH);
        vault.setCurator(address(this));
        _curate(abi.encodeCall(IVaultV2.setIsAllocator, (allocator, true)));

        IMYTStrategy.StrategyParams memory p = IMYTStrategy.StrategyParams({
            owner: address(this),
            name: "weETH by auction",
            protocol: "Ether.fi",
            riskClass: IMYTStrategy.RiskClass.MEDIUM,
            cap: 0,
            globalCap: 0,
            estimatedYield: 0,
            additionalIncentives: false,
            slippageBPS: 100
        });
        strategy = new AuctionRouteStrategy(address(vault), p, WEETH, WEETH_ETH_FEED, 3 days, SETTLEMENT, ROUTE_TIMELOCK);
        strategy.setOperator(operator, true);
        strategy.setOrderLimits(60 ether, 60e18, 30 minutes, 0);
        strategy.setPriceLimits(LOOSE_MAX_ENTER, LOOSE_MIN_EXIT);

        bytes memory idData = abi.encode("this", address(strategy));
        _curate(abi.encodeCall(IVaultV2.addAdapter, (address(strategy))));
        _curate(abi.encodeCall(IVaultV2.increaseAbsoluteCap, (idData, 1000 ether)));
        _curate(abi.encodeCall(IVaultV2.increaseRelativeCap, (idData, 1e18)));

        deal(WETH, address(this), 100 ether);
        IERC20(WETH).approve(address(vault), 100 ether);
        vault.deposit(100 ether, address(this));

        IGPv2Auth auth = IGPv2Auth(IGPv2SettlementFull(SETTLEMENT).authenticator());
        vm.prank(auth.manager());
        auth.addSolver(solver);
    }

    /* ---------------------------------------------------------------- constants */

    function test_orderConstantsMatchGPv2() public view {
        assertEq(
            keccak256(
                "Order(address sellToken,address buyToken,address receiver,uint256 sellAmount,uint256 buyAmount,uint32 validTo,bytes32 appData,uint256 feeAmount,string kind,bool partiallyFillable,string sellTokenBalance,string buyTokenBalance)"
            ),
            0xd5a25ba2e97094ad7d83dc28a6572da797d6b3e7fc6663bd93efb789fc17e489
        );
        assertEq(keccak256("sell"), 0xf3b277728b3fee749481eb3e0b3b48980dbbab78658fc419025cb16eee346775);
        assertEq(keccak256("erc20"), 0x5a28e9363bb942b639270062aa6bb295f434bcdfc42c97267bf003f272060dc9);
        assertEq(strategy.vaultRelayer(), 0xC92E8bdf79f0507f65a392b0ab4667716BFE0110);
    }

    /* ---------------------------------------------------------------- auction entry and exit */

    function test_enterByAuction_thenExitByAuction() public {
        // 1. Allocate parks WETH in the strategy, counted at par.
        _allocate(50 ether);
        assertEq(IERC20(WETH).balanceOf(address(strategy)), 50 ether);
        assertEq(strategy.realAssets(), 50 ether);
        assertEq(vault.totalAssets(), 100 ether);

        // 2. The operator posts the Enter order a little above the floor.
        uint256 floor = strategy.orderFloor(AuctionRouteStrategy.Side.Enter, 50 ether);
        uint256 buyAmount = floor * 10_050 / 10_000;
        uint32 validTo = uint32(block.timestamp + 20 minutes);
        vm.prank(operator);
        (bytes32 digest, bytes memory uid) =
            strategy.postOrder(AuctionRouteStrategy.Side.Enter, 50 ether, buyAmount, validTo, bytes32(0));
        assertEq(uid.length, 56);
        assertEq(strategy.isValidSignature(digest, ""), bytes4(0x1626ba7e));
        assertEq(IERC20(WETH).allowance(address(strategy), strategy.vaultRelayer()), 50 ether);

        // 3. A solver settles it on the real settlement contract.
        _settle(WETH, WEETH, 50 ether, buyAmount, validTo, buyAmount);
        assertEq(IERC20(WETH).balanceOf(address(strategy)), 0);
        assertEq(IERC20(WEETH).balanceOf(address(strategy)), buyAmount);
        assertEq(IERC20(WETH).allowance(address(strategy), strategy.vaultRelayer()), 0);
        // Bought within 1% of the feed, so the book moves by less than 1%.
        assertApproxEqRel(strategy.realAssets(), 50 ether, 0.01e18);
        assertGe(strategy.realAssets(), 49.5 ether);

        // 4. The same order cannot fill twice.
        deal(WETH, address(strategy), 50 ether);
        vm.prank(address(strategy));
        IERC20(WETH).approve(strategy.vaultRelayer(), 50 ether);
        vm.expectRevert(bytes("GPv2: order filled"));
        this.settleExternal(WETH, WEETH, 50 ether, buyAmount, validTo, buyAmount);
        deal(WETH, address(strategy), 0);

        // 5. Exit: sell 20 weETH for WETH by auction. A direct deallocate cannot serve it before the fill.
        vm.expectRevert();
        _deallocate(10 ether);

        uint256 exitFloor = strategy.orderFloor(AuctionRouteStrategy.Side.Exit, 20e18);
        uint256 exitBuy = exitFloor * 10_050 / 10_000;
        vm.prank(operator);
        strategy.postOrder(AuctionRouteStrategy.Side.Exit, 20e18, exitBuy, validTo, bytes32(0));
        _settle(WEETH, WETH, 20e18, exitBuy, validTo, exitBuy);
        assertEq(IERC20(WETH).balanceOf(address(strategy)), exitBuy);

        // 6. The allocator returns the proceeds to the vault.
        uint256 vaultIdle = IERC20(WETH).balanceOf(address(vault));
        _deallocate(exitBuy);
        assertEq(IERC20(WETH).balanceOf(address(vault)), vaultIdle + exitBuy);
        assertEq(IERC20(WETH).balanceOf(address(strategy)), 0);
        assertApproxEqAbs(vault.allocation(strategy.adapterId()), strategy.realAssets(), 1);
    }

    /* ---------------------------------------------------------------- settle-time checks */

    function test_settleRejects_killSwitch_cancel_expiry_priceMove_tamper() public {
        _allocate(50 ether);
        uint256 floor = strategy.orderFloor(AuctionRouteStrategy.Side.Enter, 50 ether);
        uint256 buyAmount = floor * 10_010 / 10_000; // 0.1% above the floor
        uint32 validTo = uint32(block.timestamp + 20 minutes);
        vm.prank(operator);
        (bytes32 digest,) = strategy.postOrder(AuctionRouteStrategy.Side.Enter, 50 ether, buyAmount, validTo, bytes32(0));

        // a different order (lower buyAmount) is not the signed one
        vm.expectRevert(bytes("GPv2: invalid eip1271 signature"));
        this.settleExternal(WETH, WEETH, 50 ether, buyAmount - 1e15, validTo, buyAmount - 1e15);

        // kill switch
        strategy.setKillSwitch(true);
        assertEq(strategy.isValidSignature(digest, ""), bytes4(0xffffffff));
        vm.expectRevert(bytes("GPv2: invalid eip1271 signature"));
        this.settleExternal(WETH, WEETH, 50 ether, buyAmount, validTo, buyAmount);
        strategy.setKillSwitch(false);

        // the feed moves 0.5% in the token's favour: the posted price now sits under the floor
        (uint80 r, int256 px, uint256 s, uint256 u, uint80 a) = IFeed(WEETH_ETH_FEED).latestRoundData();
        vm.mockCall(WEETH_ETH_FEED, abi.encodeCall(IFeed.latestRoundData, ()), abi.encode(r, px * 995 / 1000, s, u, a));
        assertEq(strategy.isValidSignature(digest, ""), bytes4(0xffffffff));
        vm.expectRevert(bytes("GPv2: invalid eip1271 signature"));
        this.settleExternal(WETH, WEETH, 50 ether, buyAmount, validTo, buyAmount);
        vm.clearMockedCalls();
        assertEq(strategy.isValidSignature(digest, ""), bytes4(0x1626ba7e));

        // cancel
        vm.prank(operator);
        strategy.cancelOrder(AuctionRouteStrategy.Side.Enter);
        assertEq(IERC20(WETH).allowance(address(strategy), strategy.vaultRelayer()), 0);
        vm.expectRevert(bytes("GPv2: invalid eip1271 signature"));
        this.settleExternal(WETH, WEETH, 50 ether, buyAmount, validTo, buyAmount);

        // expiry
        vm.prank(operator);
        (digest,) = strategy.postOrder(AuctionRouteStrategy.Side.Enter, 50 ether, buyAmount, validTo, bytes32(0));
        vm.warp(uint256(validTo) + 1);
        assertEq(strategy.isValidSignature(digest, ""), bytes4(0xffffffff));

        // the parked WETH is still whole and can go back to the vault
        _deallocate(50 ether);
        assertEq(vault.totalAssets(), 100 ether);
        assertEq(strategy.realAssets(), 0);
    }

    function test_postGuards() public {
        _allocate(50 ether);
        AuctionRouteStrategy.Side enter = AuctionRouteStrategy.Side.Enter;
        uint256 floor = strategy.orderFloor(enter, 50 ether);
        uint32 validTo = uint32(block.timestamp + 20 minutes);

        vm.prank(eve);
        vm.expectRevert(abi.encodeWithSelector(AuctionRouteStrategy.NotOperator.selector, eve));
        strategy.postOrder(enter, 50 ether, floor, validTo, bytes32(0));

        vm.startPrank(operator);
        vm.expectRevert(abi.encodeWithSelector(AuctionRouteStrategy.BelowFloor.selector, floor - 1, floor));
        strategy.postOrder(enter, 50 ether, floor - 1, validTo, bytes32(0));

        vm.expectRevert(abi.encodeWithSelector(AuctionRouteStrategy.OrderTooLarge.selector, 61 ether, 60 ether));
        strategy.postOrder(enter, 61 ether, floor * 2, validTo, bytes32(0));

        vm.expectRevert(); // more than the strategy holds
        strategy.postOrder(enter, 55 ether, floor * 2, validTo, bytes32(0));

        vm.expectRevert();
        strategy.postOrder(enter, 50 ether, floor, uint32(block.timestamp + 31 minutes), bytes32(0));
        vm.stopPrank();

        // spacing between posts
        strategy.setOrderLimits(60 ether, 60e18, 30 minutes, 10 minutes);
        uint256 floor10 = strategy.orderFloor(enter, 10 ether);
        vm.prank(operator);
        strategy.postOrder(enter, 10 ether, floor10, validTo, bytes32(0));
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(AuctionRouteStrategy.OrderTooSoon.selector, block.timestamp + 10 minutes));
        strategy.postOrder(enter, 10 ether, floor10, validTo, bytes32(0));

        // a closed side, and no entry under the kill switch
        strategy.setOrderLimits(0, 60e18, 30 minutes, 0);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(AuctionRouteStrategy.SideClosed.selector, enter));
        strategy.postOrder(enter, 10 ether, floor, validTo, bytes32(0));
        strategy.setOrderLimits(60 ether, 60e18, 30 minutes, 0);
        strategy.setKillSwitch(true);
        vm.prank(operator);
        vm.expectRevert();
        strategy.postOrder(enter, 10 ether, floor, validTo, bytes32(0));
    }

    /* ---------------------------------------------------------------- direct routes, added later */

    function test_routes_timelock_deposit_withdraw_revoke() public {
        WeETHDepositRoute depositRoute = new WeETHDepositRoute(WETH, WEETH, ETHERFI_DEPOSIT_ADAPTER);
        AuctionRouteStrategy.RouteKind dep = AuctionRouteStrategy.RouteKind.Deposit;
        AuctionRouteStrategy.RouteKind wd = AuctionRouteStrategy.RouteKind.Withdraw;

        vm.prank(eve);
        vm.expectRevert();
        strategy.submitRoute(dep, address(depositRoute));

        strategy.submitRoute(dep, address(depositRoute));
        vm.expectRevert();
        strategy.acceptRoute(dep);
        vm.warp(block.timestamp + ROUTE_TIMELOCK);
        strategy.acceptRoute(dep);
        assertEq(strategy.depositRoute(), address(depositRoute));

        // Allocate now mints weETH through Ether.fi in the same call.
        _allocate(40 ether);
        assertEq(IERC20(WETH).balanceOf(address(strategy)), 0);
        uint256 weETHHeld = IERC20(WEETH).balanceOf(address(strategy));
        assertGe(weETHHeld, strategy.orderFloor(AuctionRouteStrategy.Side.Enter, 40 ether));
        assertEq(IERC20(WEETH).balanceOf(address(depositRoute)), 0);
        assertEq(IERC20(WETH).balanceOf(address(depositRoute)), 0);
        emit log_named_uint("book after a 40 WETH mint at Ether.fi's rate", strategy.realAssets());

        // A withdraw route that pays the feed price: deallocate converts in the same call.
        (, int256 px,,,) = IFeed(WEETH_ETH_FEED).latestRoundData();
        FixedRateRoute withdrawRoute = new FixedRateRoute(WETH, WEETH, uint256(px));
        deal(WETH, address(withdrawRoute), 100 ether);
        strategy.submitRoute(wd, address(withdrawRoute));
        vm.warp(block.timestamp + ROUTE_TIMELOCK);
        strategy.acceptRoute(wd);

        uint256 vaultIdle = IERC20(WETH).balanceOf(address(vault));
        _deallocate(10 ether);
        assertEq(IERC20(WETH).balanceOf(address(vault)), vaultIdle + 10 ether);
        assertLt(IERC20(WEETH).balanceOf(address(strategy)), weETHHeld);

        // A route that pays 2% under the feed cannot take more than the slippage allowance: it reverts.
        withdrawRoute.setRate(uint256(px) * 98 / 100);
        vm.expectRevert();
        _deallocate(10 ether);

        // Revoke is immediate. Without a route, deallocate serves idle WETH only.
        strategy.revokeRoute(wd);
        assertEq(strategy.withdrawRoute(), address(0));
        uint256 idle = IERC20(WETH).balanceOf(address(strategy));
        vm.expectRevert();
        _deallocate(idle + 1 ether);

        // A route for another token is refused.
        FixedRateRoute wrong = new FixedRateRoute(WETH, WETH, 1e18);
        vm.expectRevert(abi.encodeWithSelector(AuctionRouteStrategy.RouteMismatch.selector, address(wrong)));
        strategy.submitRoute(wd, address(wrong));
    }

    /* ---------------------------------------------------------------- absolute price limits */

    function test_priceLimits_bindOrders() public {
        _allocate(50 ether);
        AuctionRouteStrategy.Side enter = AuctionRouteStrategy.Side.Enter;
        AuctionRouteStrategy.Side exit = AuctionRouteStrategy.Side.Exit;
        (, int256 px,,,) = IFeed(WEETH_ETH_FEED).latestRoundData(); // ~1.1057 WETH per weETH
        uint32 validTo = uint32(block.timestamp + 20 minutes);

        // A limit looser than the feed floor changes nothing: the floor is the feed floor.
        uint256 feedFloor = strategy.orderFloor(enter, 50 ether);
        strategy.setPriceLimits(uint256(px) * 105 / 100, 0);
        assertEq(strategy.orderFloor(enter, 50 ether), feedFloor);

        // Never pay more than 1.10 WETH per weETH: tighter than the feed floor, so it binds.
        strategy.setPriceLimits(1.10e18, 0);
        uint256 limitFloor = strategy.orderFloor(enter, 50 ether);
        assertEq(limitFloor, (uint256(50 ether) * 1e18 + 1.10e18 - 1) / 1.10e18);
        assertGt(limitFloor, feedFloor);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(AuctionRouteStrategy.BelowFloor.selector, limitFloor - 1, limitFloor));
        strategy.postOrder(enter, 50 ether, limitFloor - 1, validTo, bytes32(0));

        // An order posted under a loose limit dies at settlement when the owner tightens it.
        strategy.setPriceLimits(LOOSE_MAX_ENTER, 0);
        vm.prank(operator);
        (bytes32 digest,) = strategy.postOrder(enter, 50 ether, feedFloor, validTo, bytes32(0));
        assertEq(strategy.isValidSignature(digest, ""), bytes4(0x1626ba7e));
        strategy.setPriceLimits(1.10e18, 0);
        assertEq(strategy.isValidSignature(digest, ""), bytes4(0xffffffff));
        vm.expectRevert(bytes("GPv2: invalid eip1271 signature"));
        this.settleExternal(WETH, WEETH, 50 ether, feedFloor, validTo, feedFloor);

        // At the limit it fills, and the price paid is never above 1.10.
        vm.prank(operator);
        strategy.postOrder(enter, 50 ether, limitFloor, validTo, bytes32(0));
        _settle(WETH, WEETH, 50 ether, limitFloor, validTo, limitFloor);
        assertLe(uint256(50 ether) * 1e18 / IERC20(WEETH).balanceOf(address(strategy)), 1.10e18);

        // Exit: never sell below 1.11 WETH per weETH, although the feed floor is about 1.0947.
        strategy.setPriceLimits(0, 1.11e18);
        uint256 exitFloor = strategy.orderFloor(exit, 20e18);
        assertEq(exitFloor, 22.2 ether);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(AuctionRouteStrategy.BelowFloor.selector, 22.2 ether - 1, 22.2 ether));
        strategy.postOrder(exit, 20e18, 22.2 ether - 1, validTo, bytes32(0));
        vm.prank(operator);
        strategy.postOrder(exit, 20e18, 22.2 ether, validTo, bytes32(0));
        _settle(WEETH, WETH, 20e18, 22.2 ether, validTo, 22.2 ether);

        vm.prank(eve);
        vm.expectRevert();
        strategy.setPriceLimits(0, 0);
    }

    function test_priceLimits_unsetLimitClosesTheSide() public {
        AuctionRouteStrategy.Side enter = AuctionRouteStrategy.Side.Enter;
        AuctionRouteStrategy.Side exit = AuctionRouteStrategy.Side.Exit;
        uint32 validTo = uint32(block.timestamp + 1 days + 20 minutes);
        bytes memory enterClosed = abi.encodeWithSelector(AuctionRouteStrategy.PriceLimitNotSet.selector, enter);
        bytes memory exitClosed = abi.encodeWithSelector(AuctionRouteStrategy.PriceLimitNotSet.selector, exit);
        (, int256 px,,,) = IFeed(WEETH_ETH_FEED).latestRoundData();

        // A fresh strategy starts with both limits unset, so both sides start closed.
        AuctionRouteStrategy fresh = new AuctionRouteStrategy(
            address(vault), _params("fresh"), WEETH, WEETH_ETH_FEED, 3 days, SETTLEMENT, ROUTE_TIMELOCK
        );
        assertEq(fresh.maxEnterPrice(), 0);
        assertEq(fresh.minExitPrice(), 0);
        vm.expectRevert(enterClosed);
        fresh.orderFloor(enter, 1 ether);
        vm.expectRevert(exitClosed);
        fresh.orderFloor(exit, 1e18);

        // Routes are accepted up front, while both sides are still open.
        WeETHDepositRoute depositRoute = new WeETHDepositRoute(WETH, WEETH, ETHERFI_DEPOSIT_ADAPTER);
        FixedRateRoute withdrawRoute = new FixedRateRoute(WETH, WEETH, uint256(px));
        deal(WETH, address(withdrawRoute), 100 ether);
        strategy.submitRoute(AuctionRouteStrategy.RouteKind.Withdraw, address(withdrawRoute));
        vm.warp(block.timestamp + ROUTE_TIMELOCK);
        strategy.acceptRoute(AuctionRouteStrategy.RouteKind.Withdraw);

        // Moving the asset with no trade stays open: parking it and taking it back.
        strategy.setPriceLimits(0, 0);
        _allocate(50 ether);
        _deallocate(10 ether);
        deal(WEETH, address(strategy), 10e18);

        // Orders: closed on both sides.
        vm.prank(operator);
        vm.expectRevert(enterClosed);
        strategy.postOrder(enter, 40 ether, 40e18, validTo, bytes32(0));
        vm.prank(operator);
        vm.expectRevert(exitClosed);
        strategy.postOrder(exit, 10e18, 20 ether, validTo, bytes32(0));

        // Setting only the enter limit opens only the enter side.
        strategy.setPriceLimits(LOOSE_MAX_ENTER, 0);
        uint256 floor = strategy.orderFloor(enter, 40 ether);
        vm.prank(operator);
        (bytes32 digest,) = strategy.postOrder(enter, 40 ether, floor, validTo, bytes32(0));
        assertEq(strategy.isValidSignature(digest, ""), bytes4(0x1626ba7e));
        vm.prank(operator);
        vm.expectRevert(exitClosed);
        strategy.postOrder(exit, 10e18, 20 ether, validTo, bytes32(0));

        // Clearing the limit kills the live order at settlement.
        strategy.setPriceLimits(0, 0);
        assertEq(strategy.isValidSignature(digest, ""), bytes4(0xffffffff));
        vm.expectRevert(bytes("GPv2: invalid eip1271 signature"));
        this.settleExternal(WETH, WEETH, 40 ether, floor, validTo, floor);
        vm.prank(operator);
        strategy.cancelOrder(enter);

        // Withdraw route: closed, though it pays the full feed price. Idle asset alone still serves.
        vm.expectRevert(exitClosed);
        _deallocate(41 ether); // 40 idle, so 1 must come through the route
        _deallocate(5 ether);

        // Deposit route: closed.
        strategy.submitRoute(AuctionRouteStrategy.RouteKind.Deposit, address(depositRoute));
        vm.warp(block.timestamp + ROUTE_TIMELOCK);
        strategy.acceptRoute(AuctionRouteStrategy.RouteKind.Deposit);
        vm.expectRevert(enterClosed);
        _allocate(10 ether);
        strategy.revokeRoute(AuctionRouteStrategy.RouteKind.Deposit);
        strategy.revokeRoute(AuctionRouteStrategy.RouteKind.Withdraw);

        // 0x swaps: closed, at the feed price.
        MockSwapper swapper = new MockSwapper();
        strategy.setAllowanceHolder(address(swapper));
        deal(WETH, address(swapper), 100 ether);
        deal(WEETH, address(swapper), 100e18);
        bytes memory buyCall =
            abi.encodeCall(MockSwapper.swap, (WETH, WEETH, 10 ether, uint256(10 ether) * 1e18 / uint256(px)));
        vm.prank(allocator);
        vm.expectRevert(enterClosed);
        vault.allocate(address(strategy), _swapData(buyCall), 10 ether);
        bytes memory sellCall = abi.encodeCall(MockSwapper.swap, (WEETH, WETH, 5e18, 5 * uint256(px)));
        // 35 WETH sits idle, so asking for more forces the swap.
        vm.prank(allocator);
        vm.expectRevert(exitClosed);
        vault.deallocate(address(strategy), _swapData(sellCall), 35 ether + 5 * uint256(px));
    }

    function _params(string memory name) internal view returns (IMYTStrategy.StrategyParams memory) {
        return IMYTStrategy.StrategyParams({
            owner: address(this),
            name: name,
            protocol: "Ether.fi",
            riskClass: IMYTStrategy.RiskClass.MEDIUM,
            cap: 0,
            globalCap: 0,
            estimatedYield: 0,
            additionalIncentives: false,
            slippageBPS: 100
        });
    }

    function test_priceLimits_bindRoutesAndSwaps() public {
        (, int256 px,,,) = IFeed(WEETH_ETH_FEED).latestRoundData();
        AuctionRouteStrategy.RouteKind dep = AuctionRouteStrategy.RouteKind.Deposit;
        AuctionRouteStrategy.RouteKind wd = AuctionRouteStrategy.RouteKind.Withdraw;

        // Deposit route: Ether.fi mints at about 1.10999 WETH per weETH. A 1.108 ceiling refuses it,
        // although it clears the feed floor.
        WeETHDepositRoute depositRoute = new WeETHDepositRoute(WETH, WEETH, ETHERFI_DEPOSIT_ADAPTER);
        strategy.submitRoute(dep, address(depositRoute));
        vm.warp(block.timestamp + ROUTE_TIMELOCK);
        strategy.acceptRoute(dep);
        strategy.setPriceLimits(1.108e18, 0);
        vm.expectRevert();
        _allocate(40 ether);
        strategy.setPriceLimits(1.111e18, 0);
        _allocate(40 ether);
        strategy.revokeRoute(dep);

        // Withdraw route paying 0.5% under the feed: inside the 1% slippage allowance, refused by a floor
        // set at the feed price.
        FixedRateRoute withdrawRoute = new FixedRateRoute(WETH, WEETH, uint256(px) * 995 / 1000);
        deal(WETH, address(withdrawRoute), 100 ether);
        strategy.submitRoute(wd, address(withdrawRoute));
        vm.warp(block.timestamp + ROUTE_TIMELOCK);
        strategy.acceptRoute(wd);
        strategy.setPriceLimits(0, uint256(px));
        vm.expectRevert();
        _deallocate(5 ether);
        strategy.setPriceLimits(0, uint256(px) * 99 / 100);
        _deallocate(5 ether);
        strategy.revokeRoute(wd);

        // 0x swap path, with a stand-in for the AllowanceHolder.
        MockSwapper swapper = new MockSwapper();
        strategy.setAllowanceHolder(address(swapper));
        deal(WETH, address(swapper), 100 ether);
        deal(WEETH, address(swapper), 100e18);

        // Entry swap of 10 WETH at 1.11 per weETH (inside the feed's 1%): a 1.108 ceiling refuses it.
        uint256 tokensOut = uint256(10 ether) * 1e18 / 1.11e18;
        bytes memory buyCall = abi.encodeCall(MockSwapper.swap, (WETH, WEETH, 10 ether, tokensOut));
        strategy.setPriceLimits(1.108e18, 0);
        vm.prank(allocator);
        vm.expectRevert();
        vault.allocate(address(strategy), _swapData(buyCall), 10 ether);
        strategy.setPriceLimits(1.111e18, 0);
        vm.prank(allocator);
        vault.allocate(address(strategy), _swapData(buyCall), 10 ether);

        // Exit swap: 5 weETH for 5.5 WETH is 1.10 per weETH. A 1.105 floor refuses it.
        bytes memory sellCall = abi.encodeCall(MockSwapper.swap, (WEETH, WETH, 5e18, 5.5 ether));
        strategy.setPriceLimits(0, 1.105e18);
        vm.prank(allocator);
        vm.expectRevert();
        vault.deallocate(address(strategy), _swapData(sellCall), 5.5 ether);
        strategy.setPriceLimits(0, 1.10e18);
        vm.prank(allocator);
        vault.deallocate(address(strategy), _swapData(sellCall), 5.5 ether);
    }

    function test_lockRoute_endsUpgradeabilityForGood() public {
        AuctionRouteStrategy.RouteKind dep = AuctionRouteStrategy.RouteKind.Deposit;
        AuctionRouteStrategy.RouteKind wd = AuctionRouteStrategy.RouteKind.Withdraw;
        WeETHDepositRoute depositRoute = new WeETHDepositRoute(WETH, WEETH, ETHERFI_DEPOSIT_ADAPTER);
        FixedRateRoute other = new FixedRateRoute(WETH, WEETH, 1.1e18);

        strategy.submitRoute(dep, address(depositRoute));
        vm.warp(block.timestamp + ROUTE_TIMELOCK);
        strategy.acceptRoute(dep);

        // A replacement is pending when the owner locks: it is dropped.
        strategy.submitRoute(dep, address(other));
        vm.prank(eve);
        vm.expectRevert();
        strategy.lockRoute(dep);
        strategy.lockRoute(dep);
        assertTrue(strategy.routeLocked(dep));
        (address pending,) = strategy.pendingRoute(dep);
        assertEq(pending, address(0));

        vm.warp(block.timestamp + ROUTE_TIMELOCK);
        vm.expectRevert(abi.encodeWithSelector(AuctionRouteStrategy.RouteIsLocked.selector, dep));
        strategy.acceptRoute(dep);
        vm.expectRevert(abi.encodeWithSelector(AuctionRouteStrategy.RouteIsLocked.selector, dep));
        strategy.submitRoute(dep, address(other));

        // The locked route keeps working, and the other kind is still open.
        assertEq(strategy.depositRoute(), address(depositRoute));
        _allocate(10 ether);
        assertGt(IERC20(WEETH).balanceOf(address(strategy)), 0);
        strategy.submitRoute(wd, address(other));

        // Revoke still works as the emergency stop, and nothing can take the route's place.
        strategy.revokeRoute(dep);
        assertEq(strategy.depositRoute(), address(0));
        vm.expectRevert(abi.encodeWithSelector(AuctionRouteStrategy.RouteIsLocked.selector, dep));
        strategy.submitRoute(dep, address(depositRoute));
        _allocate(10 ether); // parks WETH again, for an auction entry
        assertEq(IERC20(WETH).balanceOf(address(strategy)), 10 ether);
    }

    function test_routeTimelock_isAdjustableByTheOwner() public {
        assertEq(strategy.routeTimelock(), 1 days);

        vm.prank(eve);
        vm.expectRevert();
        strategy.submitRouteTimelock(2 days);

        // Longer: at once.
        strategy.submitRouteTimelock(2 days);
        assertEq(strategy.routeTimelock(), 2 days);

        // Shorter: pending, and it must wait out the current 2 days.
        strategy.submitRouteTimelock(6 hours);
        assertEq(strategy.routeTimelock(), 2 days);
        assertEq(strategy.pendingRouteTimelock(), 6 hours);
        vm.expectRevert();
        strategy.acceptRouteTimelock();

        // A route submitted meanwhile still waits the full 2 days.
        FixedRateRoute route = new FixedRateRoute(WETH, WEETH, 1.1e18);
        strategy.submitRoute(AuctionRouteStrategy.RouteKind.Withdraw, address(route));
        vm.warp(block.timestamp + 2 days - 1);
        vm.expectRevert();
        strategy.acceptRoute(AuctionRouteStrategy.RouteKind.Withdraw);
        vm.expectRevert();
        strategy.acceptRouteTimelock();
        vm.warp(block.timestamp + 1);
        strategy.acceptRouteTimelock();
        assertEq(strategy.routeTimelock(), 6 hours);
        assertEq(strategy.pendingRouteTimelockExecutableAt(), 0);
        strategy.acceptRoute(AuctionRouteStrategy.RouteKind.Withdraw);

        // Raising the delay drops a pending shorter one.
        strategy.submitRouteTimelock(1 hours);
        strategy.submitRouteTimelock(12 hours);
        assertEq(strategy.routeTimelock(), 12 hours);
        vm.expectRevert(AuctionRouteStrategy.NoPendingRouteTimelock.selector);
        strategy.acceptRouteTimelock();

        // The cap.
        vm.expectRevert(abi.encodeWithSelector(AuctionRouteStrategy.RouteTimelockTooLong.selector, 31 days, 30 days));
        strategy.submitRouteTimelock(31 days);
    }

    function test_forceDeallocate_followsTheFlag() public {
        _allocate(20 ether);
        bytes memory direct = _directData();
        vault.forceDeallocate(address(strategy), direct, 5 ether, address(this));
        assertEq(IERC20(WETH).balanceOf(address(strategy)), 15 ether);

        strategy.setForceDeallocateEnabled(false);
        vm.expectRevert(IMYTStrategy.ForceDeallocateSwapNotAllowed.selector);
        vault.forceDeallocate(address(strategy), direct, 5 ether, address(this));
    }

    /* ---------------------------------------------------------------- helpers */

    function _curate(bytes memory data) internal {
        vault.submit(data);
        (bool ok,) = address(vault).call(data);
        require(ok, "curate failed");
    }

    function _directData() internal pure returns (bytes memory) {
        return abi.encode(
            IMYTStrategy.VaultAdapterParams({
                action: IMYTStrategy.ActionType.direct,
                swapParams: IMYTStrategy.SwapParams({txData: "", minIntermediateOut: 0})
            })
        );
    }

    function _swapData(bytes memory txData) internal pure returns (bytes memory) {
        return abi.encode(
            IMYTStrategy.VaultAdapterParams({
                action: IMYTStrategy.ActionType.swap,
                swapParams: IMYTStrategy.SwapParams({txData: txData, minIntermediateOut: 0})
            })
        );
    }

    function _allocate(uint256 amount) internal {
        vm.prank(allocator);
        vault.allocate(address(strategy), _directData(), amount);
    }

    function _deallocate(uint256 amount) internal {
        vm.prank(allocator);
        vault.deallocate(address(strategy), _directData(), amount);
    }

    function _settle(address sell, address buy, uint256 sellAmount, uint256 buyAmount, uint32 validTo, uint256 paid)
        internal
    {
        this.settleExternal(sell, buy, sellAmount, buyAmount, validTo, paid);
    }

    /// One trade, no interactions. The settlement contract pays `paid` of the buy token from its own balance.
    function settleExternal(address sell, address buy, uint256 sellAmount, uint256 buyAmount, uint32 validTo, uint256 paid)
        external
    {
        deal(buy, SETTLEMENT, IERC20(buy).balanceOf(SETTLEMENT) + paid);

        IERC20[] memory tokens = new IERC20[](2);
        tokens[0] = IERC20(sell);
        tokens[1] = IERC20(buy);
        uint256[] memory prices = new uint256[](2);
        prices[0] = paid;
        prices[1] = sellAmount;
        IGPv2SettlementFull.Trade[] memory trades = new IGPv2SettlementFull.Trade[](1);
        trades[0] = IGPv2SettlementFull.Trade({
            sellTokenIndex: 0,
            buyTokenIndex: 1,
            receiver: address(strategy),
            sellAmount: sellAmount,
            buyAmount: buyAmount,
            validTo: validTo,
            appData: bytes32(0),
            feeAmount: 0,
            flags: EIP1271_FLAGS,
            executedAmount: 0,
            signature: abi.encodePacked(address(strategy))
        });
        IGPv2SettlementFull.Interaction[][3] memory interactions;
        vm.prank(solver);
        IGPv2SettlementFull(SETTLEMENT).settle(tokens, prices, trades, interactions);
    }
}

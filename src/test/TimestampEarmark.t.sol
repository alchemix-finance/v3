// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import "./AlchemistV3.t.sol";
import {StakingGraph} from "../libraries/StakingGraph.sol";
import {PrematureClaim} from "../base/TransmuterErrors.sol";

/// Tests for the timestamp-indexed earmark/redemption schedule.
contract TimestampEarmarkTest is AlchemistV3TestBase {
    uint256 internal tokenId;
    uint256 internal term;

    function setUp() public override {
        vm.warp(1_794_450_000);
        vm.roll(24_600_000);
        super.setUp();
    }

    function _open() internal {
        vm.startPrank(address(0xbeef));
        SafeERC20.safeApprove(address(vault), address(alchemist), 200e18);
        alchemist.deposit(100e18, address(0xbeef), 0);
        tokenId = AlchemistNFTHelper.getFirstTokenId(address(0xbeef), address(alchemistNFT));
        alchemist.mint(tokenId, 50e18, address(0xbeef));
        vm.stopPrank();

        vm.startPrank(address(0xdad));
        SafeERC20.safeApprove(address(alToken), address(transmuterLogic), 50e18);
        transmuterLogic.createRedemption(50e18, address(0xdad));
        vm.stopPrank();

        term = transmuterLogic.timeToTransmute();
    }

    function test_previewMatchesPokeAfterElapsedSeconds() external {
        assertEq(alchemist.lastEarmarkBlock(), vm.getBlockTimestamp());
        assertEq(alchemist.lastRedemptionBlock(), vm.getBlockTimestamp());
        _open();
        uint256 start = vm.getBlockTimestamp();
        vm.warp(start + term / 2);

        (, uint256 debtBefore, uint256 preview) = alchemist.getCDP(tokenId);
        assertApproxEqAbs(preview, 25e18, 1, "preview follows seconds without a block advance");
        assertEq(alchemist.cumulativeEarmarked(), 0, "preview does not commit earmarks");
        alchemist.poke(tokenId);
        (, uint256 debtAfter, uint256 committed) = alchemist.getCDP(tokenId);
        assertEq(debtAfter, debtBefore);
        assertEq(committed, preview);
        assertEq(alchemist.lastEarmarkBlock(), vm.getBlockTimestamp());
    }

    function test_blockAdvanceWithoutTimeDoesNotEarmark() external {
        _open();
        uint256 start = vm.getBlockTimestamp();
        vm.roll(vm.getBlockNumber() + term);
        alchemist.poke(tokenId);
        (, uint256 debt, uint256 earmarked) = alchemist.getCDP(tokenId);
        assertEq(debt, 50e18);
        assertEq(earmarked, 0);
        assertEq(alchemist.cumulativeEarmarked(), 0);
        assertEq(alchemist.lastEarmarkBlock(), start);
    }

    /// The schedule must depend on elapsed seconds only, whatever the block cadence.
    function testFuzz_scheduleIndependentOfBlockCadence(uint256 blocksPerStep, uint256 steps) external {
        blocksPerStep = bound(blocksPerStep, 1, 1_000_000);
        steps = bound(steps, 1, 40);
        _open();

        uint256 elapsed = term / 2;
        uint256 dt = elapsed / steps;
        uint256 t0 = vm.getBlockTimestamp();
        for (uint256 i = 1; i <= steps; i++) {
            vm.roll(vm.getBlockNumber() + blocksPerStep);
            vm.warp(i == steps ? t0 + elapsed : t0 + i * dt);
            alchemist.poke(tokenId);
        }

        (, uint256 debt, uint256 earmarked) = alchemist.getCDP(tokenId);
        // one mulDivUp wei per earmark window at most
        assertApproxEqAbs(earmarked, 50e18 * elapsed / term, steps + 1, "earmarked follows seconds");
        assertEq(debt, 50e18);

        // early claim pays exactly the time-elapsed fraction
        uint256 before = IERC20(address(vault)).balanceOf(address(0xdad));
        vm.prank(address(0xdad));
        transmuterLogic.claimRedemption(1);
        uint256 got = IERC20(address(vault)).balanceOf(address(0xdad)) - before;
        uint256 gross = alchemist.convertDebtTokensToYield(50e18 * elapsed / term);
        assertApproxEqAbs(got, gross - gross * transmuterLogic.transmutationFee() / 10_000, 16, "claim follows seconds");
        assertEq(transmuterLogic.queryGraph(t0 + elapsed + 1, t0 + term), 0, "early exit clears future seconds");
    }

    /// Chains with sub-second blocks: several blocks share one timestamp.
    function test_manyBlocksPerSecond() external {
        _open();
        uint256 t0 = vm.getBlockTimestamp();

        // 1000 seconds pass, 5 blocks per second
        vm.warp(t0 + 1000);
        vm.roll(vm.getBlockNumber() + 5000);
        alchemist.poke(tokenId);
        uint256 e1 = alchemist.cumulativeEarmarked();
        assertApproxEqAbs(e1, 50e18 * 1000 / term, 1);

        // 4 more blocks inside the same second: nothing more may be earmarked
        for (uint256 i; i < 4; i++) {
            vm.roll(vm.getBlockNumber() + 1);
            alchemist.poke(tokenId);
            assertEq(alchemist.cumulativeEarmarked(), e1, "no double earmark inside one second");
        }

        // a second redemption created in a later block of that same second
        vm.startPrank(address(0xbeef));
        alchemist.mint(tokenId, 20e18, address(0xbeef));
        IERC20(address(alToken)).transfer(address(0xdad), 20e18);
        vm.stopPrank();
        vm.startPrank(address(0xdad));
        SafeERC20.safeApprove(address(alToken), address(transmuterLogic), 20e18);
        transmuterLogic.createRedemption(20e18, address(0xdad));
        vm.stopPrank();

        // still the same second, next block: claim is "premature" (start timestamp == now)
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(address(0xdad));
        vm.expectRevert(PrematureClaim.selector);
        transmuterLogic.claimRedemption(2);
        assertEq(alchemist.cumulativeEarmarked(), e1);

        // one second later both positions accrue exactly one second each
        vm.warp(t0 + 1001);
        vm.roll(vm.getBlockNumber() + 5);
        alchemist.poke(tokenId);
        uint256 e2 = alchemist.cumulativeEarmarked();
        assertApproxEqAbs(e2 - e1, (50e18 + 20e18) / term, 2, "exactly one second of both stakes");

        // mint/repay flash guards still key off block.number
        vm.startPrank(address(0xbeef));
        alchemist.mint(tokenId, 1e18, address(0xbeef));
        SafeERC20.safeApprove(address(alToken), address(alchemist), 1e18);
        vm.expectRevert(IAlchemistV3Errors.CannotRepayOnMintBlock.selector);
        alchemist.burn(1e18, tokenId);
        vm.stopPrank();

        // A later block at the same timestamp permits repayment, then blocks minting in that block.
        vm.roll(vm.getBlockNumber() + 1);
        vm.startPrank(address(0xbeef));
        alchemist.burn(1e18, tokenId);
        vm.expectRevert(IAlchemistV3Errors.CannotMintOnRepayBlock.selector);
        alchemist.mint(tokenId, 1e18, address(0xbeef));
        vm.stopPrank();
    }

    /// Full maturity over a term expressed in seconds, with a slow block cadence (12s).
    function test_fullTermMaturesOnWallClock() external {
        _open();
        vm.warp(vm.getBlockTimestamp() + term);
        vm.roll(vm.getBlockNumber() + term / 12);
        vm.prank(address(0xdad));
        transmuterLogic.claimRedemption(1);
        assertEq(alchemist.lastRedemptionBlock(), vm.getBlockTimestamp());
        (, uint256 debt, uint256 earmarked) = alchemist.getCDP(tokenId);
        assertApproxEqAbs(debt, 0, 1);
        assertApproxEqAbs(earmarked, 0, 1);
    }
}

contract GraphHarness {
    using StakingGraph for StakingGraph.Graph;

    StakingGraph.Graph private g;

    function add(int256 amount, uint256 start, uint256 duration) external {
        g.addStake(amount, start, duration);
    }

    function query(uint256 a, uint256 b) external view returns (int256) {
        return g.queryStake(a, b);
    }
}

/// Gas of the Fenwick graph when indexed by block numbers vs unix seconds.
contract GraphGasTest is Test {
    function _run(string memory label, uint256 start0, uint256 step, uint256 jitter, uint256 duration) internal {
        GraphHarness h = new GraphHarness();
        uint256 n = 300;
        uint256 addGas;
        uint256 queryGas;
        uint256 t = start0;
        uint256 last = start0;
        for (uint256 i; i < n; i++) {
            t += step + (uint256(keccak256(abi.encode(i))) % jitter);
            vm.cool(address(h));
            uint256 g0 = gasleft();
            h.add(int256(1e26), t, duration);
            addGas += g0 - gasleft();

            vm.cool(address(h));
            g0 = gasleft();
            h.query(last + 1, t);
            queryGas += g0 - gasleft();
            last = t;
        }
        emit log_named_uint(string.concat(label, " avg addStake gas"), addGas / n);
        emit log_named_uint(string.concat(label, " avg queryStake gas"), queryGas / n);
    }

    // one new redemption roughly every hour, 84 day term
    function test_gas_mainnet_blocks() external {
        _run("mainnet/blocks(12s)", 24_600_000, 300, 25, 604_800);
    }

    function test_gas_base_blocks_200ms() external {
        _run("base/blocks(200ms)", 56_300_000, 18_000, 1500, 36_288_000);
    }

    function test_gas_seconds() external {
        _run("any chain/seconds", 1_794_450_000, 3600, 300, 7_257_600);
    }

    // seconds since a deployment-time origin instead of the unix epoch
    function test_gas_seconds_rebased() external {
        _run("any chain/seconds-since-deploy", 1, 3600, 300, 7_257_600);
    }
}

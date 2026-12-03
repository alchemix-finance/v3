# `AlchemistAllocator` Runbook

This note documents the practical caller rules for every allocation and deallocation entrypoint on `AlchemistAllocator`:

1. `deallocate()`
2. `deallocateWithSwap()`
3. `deallocateWithUnwrapAndSwap()`
4. `allocate()`
5. `allocateWithSwap()`

## Shared Rules

1. `amount` is always the vault asset amount you want back from the strategy.
  For the ETH strategies in this repo, that means the requested `WETH` out.
2. The allocator only wraps parameters and forwards the request to the vault.
  The real path taken after that depends on the strategy and the `ActionType` encoded into the allocator call.
3. `deallocate()` should only be used when the strategy supports a direct unwind into the vault asset without DEX calldata.
  Example: a strategy that can redeem or withdraw back into `WETH` directly.
4. `deallocateWithSwap()` should only be used when the strategy can sell its oracle token directly into the vault asset.
  Example: `WstethStrategy` can sell `wstETH -> WETH` in one swap.
5. `deallocateWithUnwrapAndSwap()` should be used when the held position token is not the same token that must be sold to the DEX.
  Example: `SFraxETHStrategy` holds `sfrxETH`, unwraps to `frxETH`, then sells `frxETH -> WETH`.
6. For any swap-based deallocation, `txData` must be a 0x allowance-holder quote built for the strategy address as the taker.
  The strategy approves the allowance holder and then executes `allowanceHolder.call(txData)`.
7. For any swap-based allocation, `txData` must also be a 0x allowance-holder quote built for the strategy address as the taker.
  The strategy receives vault assets first, approves the allowance holder, and then executes the quote inside the strategy.



## `allocate()`



### What the caller provides

- `adapter`
- `amount`



### What the allocator encodes

- `action = IMYTStrategy.ActionType.direct`
- no swap calldata
- no intermediate output requirement



### End-to-end flow

1. `AlchemistAllocator.allocate(adapter, amount)`
2. Allocator validates vault caps and strategy classifier caps
3. `vault.allocate(adapter, data, amount)`
4. `MYTStrategy.allocate(...)`
5. Strategy handles the direct path in `_allocate(uint256 amount)`



### Practical rule

Use this only when the strategy can deploy the vault asset directly into its target position without needing a DEX quote.

## `allocateWithSwap()`



### What the caller provides

- `adapter`
- `amount`
- `txData`



### What the allocator encodes

- `action = IMYTStrategy.ActionType.swap`
- `swapParams.txData = txData`
- `swapParams.minIntermediateOut = 0`



### End-to-end flow

1. `AlchemistAllocator.allocateWithSwap(adapter, amount, txData)`
2. Allocator validates vault caps and strategy classifier caps
3. `vault.allocate(adapter, data, amount)`
4. `MYTStrategy.allocate(...)`
5. Strategy handles the swap path in `_allocate(uint256 amount, bytes memory txData)`
6. Strategy executes the DEX quote and continues any post-swap position setup



### Practical rules

1. `txData` must describe the swap from the vault asset into the token the strategy expects on its swap path.
2. This path should be used when the strategy either cannot allocate directly or when market execution is intentionally preferred over protocol-native minting.



## `deallocate()`



### What the caller provides

- `adapter`
- `amount`



### What the allocator encodes

- `action = IMYTStrategy.ActionType.direct`
- no swap calldata
- no intermediate output requirement



### End-to-end flow

1. `AlchemistAllocator.deallocate(adapter, amount)`
2. `vault.deallocate(adapter, data, amount)`
3. `MYTStrategy.deallocate(...)`
4. Strategy handles the direct path in `_deallocate(uint256 amount)`
5. Strategy approves the vault asset back to the vault
6. The vault pulls the asset



### Practical rule

Use this only when the strategy itself can unwind back into the vault asset with no swap quote.

## `deallocateWithSwap()`



### What the caller provides

- `adapter`
- `amount`
- `txData`



### What the allocator encodes

- `action = IMYTStrategy.ActionType.swap`
- `swapParams.txData = txData`
- `swapParams.minIntermediateOut = 0`



### End-to-end flow

1. `AlchemistAllocator.deallocateWithSwap(adapter, amount, txData)`
2. `vault.deallocate(adapter, data, amount)`
3. `MYTStrategy.deallocate(...)`
4. `OraclePricedSwapStrategy._deallocateViaOracleTokenSwap(...)`
5. Strategy prepares how much oracle token can be sold
6. Strategy executes one swap from oracle token into the vault asset
7. Strategy approves the vault asset back to the vault
8. The vault pulls the asset



### Practical rules

1. `txData` must describe the oracle token swap.
  For `WstethStrategy`, that means `wstETH -> WETH`.
2. This path only works when the token the strategy sells to the DEX is the same token used by the strategy's oracle math.
3. Do not use this path for `SFraxETHStrategy`.
  `SFraxETHStrategy` intentionally rejects the plain swap route so callers do not accidentally skip the unwrap step.



## `deallocateWithUnwrapAndSwap()`



### What the caller provides

- `adapter`
- `amount`
- `txData`
- `minIntermediateOut`



### What the allocator encodes

- `action = IMYTStrategy.ActionType.unwrapAndSwap`
- `swapParams.txData = txData`
- `swapParams.minIntermediateOut = minIntermediateOut`



### End-to-end flow

For `SFraxETHStrategy`, the call path is:

1. `AlchemistAllocator.deallocateWithUnwrapAndSwap(adapter, amount, txData, minIntermediateOut)`
2. `vault.deallocate(adapter, data, amount)`
3. `MYTStrategy.deallocate(...)`
4. `OraclePricedSwapStrategy._deallocateViaUnwrapAndSwap(...)`
5. `SFraxETHStrategy._prepareIntermediateForSwap(maxOracleTokenIn, minIntermediateOut)`
6. `sfrxETH.withdraw(minIntermediateOut, strategy, strategy)`
7. `dexSwap(WETH, frxETH, minIntermediateOut, shortfall, txData)`
8. The strategy approves `WETH` back to the vault and the vault pulls it



### Practical rules

1. `txData` must describe the intermediate token swap, not the held position token swap.
  For `SFraxETHStrategy`, the swap is `frxETH -> WETH`, not `sfrxETH -> WETH`.
2. `minIntermediateOut` should match the quote `sellAmount`.
  For `SFraxETHStrategy`, this is the exact `frxETH` amount the strategy must unwrap before it calls 0x.
3. `minIntermediateOut` must be fundable by the strategy's oracle-token amount after oracle and slippage checks.
  For `SFraxETHStrategy`, the oracle prices `frxETH`, and the strategy converts `sfrxETH` shares into `frxETH` via ERC-4626 math before swapping.



### Example scenario

Assume:

- The vault wants `4 WETH` back
- The strategy already holds `10 sfrxETH`
- The oracle prices `1 frxETH = 1 ETH`
- Strategy slippage is `1%`
- A 0x quote says selling `4 frxETH` returns at least `4 WETH`

The caller should prepare:

- `adapter = address(sfraxEthStrategy)`
- `amount = 4e18`
- `minIntermediateOut = 4e18`
- `txData = 0x allowance-holder quote for frxETH -> WETH with taker = address(sfraxEthStrategy)`

The strategy then:

1. Computes the `WETH` shortfall that must be covered.
2. Converts that shortfall into a maximum permitted `frxETH` input using the oracle and slippage math.
3. Calls `sfrxETH.withdraw(4e18, address(this), address(this))` to unwrap exactly `4 frxETH`.
4. Executes the DEX swap from `4 frxETH` into `WETH`.
5. Approves `4 WETH` to the vault so the vault can pull the assets.

If the quote requires more intermediate output than the oracle-priced position can support, the transaction reverts instead of partially deallocating.

## Strategy Notes

This section collects the allocator-facing examples for specific strategies so operators can quickly choose the correct entrypoint.

### `WstETHEthereumStrategy`

Supported allocator paths:

- `allocate()`
- `allocateWithSwap()`
- `deallocateWithSwap()`

Notes:

1. `allocate()` uses the native Lido mint path.
  The strategy unwraps `WETH` into native `ETH` and deposits directly into `wstETH`.
2. `allocateWithSwap()` buys `wstETH` on the market and enforces an oracle-based minimum output.
3. The direct path mints at protocol par, but the strategy values the position using the `stETH / ETH` oracle.
  If the oracle reports `stETH < ETH`, the freshly minted `wstETH` can be marked below the `WETH` spent immediately after allocation.
4. When the market already reflects a `stETH` discount, `allocateWithSwap()` can acquire more `wstETH` per `WETH` than the direct mint path and avoid the same entry markdown.
5. Operationally:
  direct allocation is simpler under normal conditions,
   `allocateWithSwap()` is usually preferable when `stETH` is materially below par,
   and direct allocation is generally better when `stETH` trades at a premium.
6. On exit, use `deallocateWithSwap()` with `txData` for `wstETH -> WETH`.



### `WstETHL2Strategy`

Supported allocator paths:

- `allocateWithSwap()`
- `deallocateWithSwap()`

Notes:

1. Direct allocation is not supported.
  The strategy cannot mint `wstETH` natively on L2, so `allocate()` reverts.
2. `allocateWithSwap()` should use a quote for `WETH -> wstETH`.
3. `deallocateWithSwap()` should use a quote for `wstETH -> WETH`.
4. Because the oracle already prices `wstETH` directly on L2, there is no mainnet-style mint-versus-oracle mismatch to manage here.



### `SFraxETHStrategy`

Supported allocator paths:

- `allocate()`
- `allocateWithSwap()`
- `deallocateWithUnwrapAndSwap()`

Notes:

1. `allocate()` uses Frax's native path.
  The strategy unwraps `WETH`, mints into the Frax flow, and receives `sfrxETH`.
2. `allocateWithSwap()` first acquires `frxETH` on the market, then deposits that `frxETH` into `sfrxETH`.
  The quote should therefore be for `WETH -> frxETH`, not `WETH -> sfrxETH`.
3. `deallocateWithSwap()` is intentionally unsupported.
  The strategy holds `sfrxETH`, but the sell token for the DEX leg is `frxETH`.
4. `deallocateWithUnwrapAndSwap()` is the correct exit path.
  Use `minIntermediateOut` as the exact `frxETH` amount that must be produced before the `frxETH -> WETH` swap executes.



### `SiUSDStrategy`

Supported allocator paths:

- `allocate()`
- `deallocate()`
- `deallocateWithUnwrapAndSwap()`

Notes:

1. `allocate()` is the only allocation path.
  The strategy mints and stakes directly through the InfiniFi gateway, so `allocateWithSwap()` is not supported.
2. `deallocate()` is the preferred direct exit when the strategy can unstake `siUSD`, receive `iUSD`, and redeem back to `USDC` through the gateway.
3. `deallocateWithSwap()` is not supported.
  The swap-based fallback is the unwrap path because the strategy must first move from `siUSD` into `iUSD`.
4. `deallocateWithUnwrapAndSwap()` should use a quote for `iUSD -> USDC`, not `siUSD -> USDC`.
  `minIntermediateOut` is the `iUSD` amount the strategy must have available before calling the DEX.



### `StakeDAOWETHStrategy`

Supported allocator paths:

- `allocate()`
- `allocateWithSwap()`
- `deallocate()`
- `deallocateWithSwap()`

Notes:

1. `allocate()` uses the direct Curve path.
  The strategy deposits `WETH` single-sided into the ETH+/WETH Curve pool and stakes the LP into the StakeDAO RewardVault.
2. `allocateWithSwap()` and `deallocateWithSwap()` use Enso routes, not 0x quotes.
  `txData` must be Enso `tx.data` built for the strategy address (see `src/test/strategies/utils/offchain/STAKE_DAO_ENSO_NOTES.md`).
3. `deallocate()` exits directly via `remove_liquidity_one_coin` back into `WETH`.
  `deallocateWithUnwrapAndSwap()` is not supported.
4. Before any sizeable `allocate()` or `deallocate()`, check the current withdraw tolerance first ("withdraw buffer" in the Curve LP section of the control UI) and update it if needed.
  On-chain this maps to:
  - `params.slippageBPS` — the execution tolerance applied to the virtual price floor on both entry and exit (`setSlippageBPS`).
  - `withdrawBufferBps` — the extra LP sizing buffer used when exiting via `remove_liquidity_one_coin` (`setWithdrawBufferBps`).
  - `minCurveLpPerWeth` / `minWethPerCurveLp` — loose absolute circuit breakers on LP per WETH in (allocate) and WETH per LP out (deallocate). The virtual price bound from `slippageBPS` is the routine limit. Do not tighten these per transaction unless a revert is `CurveLpOutputBelowFloor` / `CurveLpPriceBelowFloor` after the VP check should have passed.
5. Updating these parameters is owner/multisig gated (strategy `onlyOwner`).
  A tightening must land in a prior transaction from the strategy owner before the allocator transaction executes. 



### `EtherfiEETHMYTStrategy`

Supported allocator paths:

- `allocate()`
- `allocateWithSwap()`
- `deallocate()`
- `deallocateWithSwap()`

Async unwind operations (keeper/owner, outside the allocator):

- `requestExits(uint256 wethAmount)` — unwrap `weETH` and enter the Ether.fi
  native withdrawal queue (`LiquidityPool.requestWithdraw`), holding the minted
  `WithdrawRequestNFT`. Callable by the owner or the configured `keeper`.
- `claimExits(uint256[] tokenIds)` — permissionless settlement of finalized
  requests; claimed ETH is wrapped into idle WETH for later deallocation or
  `withdrawToVault()`.
- `removeInvalidExits(uint256[] tokenIds)` — owner cleanup for requests the
  protocol has invalidated/seized; realizes the loss in `realAssets()`.

Notes:

1. `allocate()` uses the Ether.fi deposit adapter and directly mints into `weETH`.
2. `allocateWithSwap()` can be used when buying `weETH` on the market is preferable to the native mint path.
   The quote should be for `WETH -> weETH`. Pricing is oracle-free: minimum outputs are
   floored by the canonical `weETH -> eETH` rate (`getEETHByWeETH`), not a Chainlink feed.

3. `deallocate()` cascades through instant liquidity: idle WETH, then Ether.fi instant
   redemption, then a LiquidityPool instant withdraw (bounds-checked, permission failures
   tolerated). It reverts with "Insufficient WETH available" only when all instant legs
   are exhausted; the async queue refills idle WETH over subsequent days.

4. `deallocateWithSwap()` remains useful as the market exit path when the operator prefers to sell `weETH -> WETH` rather than rely on the redemption manager.

5. Pending queue exits are valued inside `realAssets()` (unfinalized: share value minus
   `pendingHaircutBps`; finalized: exact `getClaimableAmount`), so the vault never
   registers a phantom loss during the unwind window. `previewAdjustedWithdraw` counts
   instant capacity only.

6. A canonical-rate circuit breaker trips the kill switch when the eETH-per-weETH rate
   drops more than `maxRateDropBps` below the last allocation checkpoint. Allocation
   blocks; deallocation stays open.

7. Keeper runbook: monitor idle WETH + RedemptionManager capacity against the target
   buffer; when low, call `requestExits(refill)`. After Ether.fi finalizes (watch
   `lastFinalizedRequestId` on the WithdrawRequestNFT), anyone calls `claimExits`; the
   allocator then rebalances the recovered WETH.

### `IporFusionStrategy`

PlasmaVault (rETH Liquity LP Carry) on Ethereum. Synchronous deposit and redeem, plus a scheduled exit leg through the WithdrawManager for amounts beyond idle liquidity.

Notes:

1. The strategy deposits `WETH` into the PlasmaVault and exits with `redeem`. For exits larger than `availableSyncLiquidity()`, the keeper or owner calls `requestExit(amount, replace)`. IPOR's Alpha releases funds on its schedule. Anyone calls `claimExit()` inside the window, and `deallocate()` claims a released request on its own before touching sync liquidity. The claim pays no withdraw fee. Each request pays the WithdrawManager's request fee in shares (0.2% today). A claim realizes value, so it is floor checked like a redeem. `requestExit` moves no funds. It refuses to overwrite a claimable release (`ClaimableExitPending`), so claim first. With `replace` false it also refuses to overwrite a request still waiting inside its window (`ExitRequestPending`), so a retried transaction cannot pay the fee twice. Pass `replace` true to resize or restart a waiting request on purpose. A lapsed request is overwritten either way. `previewAdjustedWithdraw` only counts idle plus sync liquidity, so a release is visible to the allocator once claimed. Requested shares stay in the strategy until claimed, so `realAssets()` needs no adjustment. Views: `pendingExitShares()`, `claimableExit()`, `exitWindowEnd()`.
2. Share price room defaults: 5 bp minimum, 5 bp per day up and down, 50 bp maximum per update. The vault's expected carry is about 6% a year, about 1.6 bp per day. 5 bp per day is about 3 times that, so one week of carry fits in a single `poke()` without an owner snap. 50 bp is about 30 days of that carry. The 5 bp minimum covers rounding and fee dust. `priceBounds()` is that band. `allocate()` must sit inside it. `deallocate()` reverts `PriceOutsideRoom` only under the floor. One `poke()` books at most the accrued daily budget, excluding the 5 bp minimum, and a second poke in the same timestamp does nothing.
3. A redeem is grossed up by the live withdraw fee (0.2% today) plus 10 bp, and it must fit in `availableSyncLiquidity()`. `maxWithdrawFee` is 0.5%. Entry costs about 0.4%. Deploy cap is 100 `WETH`.
4. `previewRedeem` includes the withdraw fee and skips the unrealized 10% performance fee. The 10 bp buffer covers about two months of a 6% carry.
5. The PlasmaVault locks a fresh deposit for 1 second (`AccountIsLocked`) and can sit at its supply cap.
6. `allocate()` and `deallocate()` check the price after their deposit or redeem, which is when the PlasmaVault realizes fees and refreshes its booked balances. `acceptPrice(minPps, maxPps)` redeems a dust amount of the strategy's shares first for the same reason, so one snap books the price the next call will see. If that dust redeem cannot run (fresh deposit lock, no shares), the snap still books the current preview. Read `liveSharePrice()` right before the call and pass a band of about 1% around it. A print pushed in front of the call lands outside the band and the call reverts `PriceOutsideAcceptBounds` instead of booking it.

Scenarios:

1. No `allocate()` or `deallocate()` this week. Anyone: `poke()`.
2. Allocate. Allocator operator: `allocate(adapter, amount)`.
3. Deallocate. Allocator operator: `deallocate(adapter, amount)`, at least 1 second after this strategy's last deposit, sized to `availableSyncLiquidity()`.
4. `liveSharePrice()` above `priceBounds()`. Anyone: `poke()` when the gap is within 50 bp. Owner: `acceptPrice(minPps, maxPps)` with a band around the live price when it is not.
5. `liveSharePrice()` under the floor. Owner: `acceptPrice(minPps, maxPps)` with a band around the live price, then the allocator deallocates.
6. No poke for more than about 30 days. Anyone: `poke()` once. If the price is still outside `priceBounds()`, wait for the daily budget and `poke()` again, or the owner calls `acceptPrice(minPps, maxPps)` with a band around the live price.
7. `currentWithdrawFee()` above `maxWithdrawFee`. Owner: `setMaxWithdrawFee(newMax)`, then deallocate.
8. No PlasmaVault redeem for about two months. Any shareholder: dust `redeem` on the PlasmaVault, then deallocate.
9. PlasmaVault supply cap is full. Wait for IPOR before allocating.
10. Exit needed is larger than `availableSyncLiquidity()`. Keeper or owner: `requestExit(amount, false)`. Bot: poll `claimableExit()`, call `claimExit()` as soon as it is nonzero, and alert when `exitWindowEnd()` is within a day and nothing is claimable yet. Then the allocator deallocates from idle. If `claimExit()` reverts `PriceOutsideRoom`, the owner books the print with `acceptPrice(minPps, maxPps)` and the bot retries. If `requestExit()` reverts `ClaimableExitPending`, claim first. If it reverts `ExitRequestPending`, a request is already waiting. Leave it, or call `requestExit(amount, true)` to resize it and pay the request fee again.
11. Claim window lapsed with nothing claimed. Nothing is lost, the shares are still ours. Keeper: `requestExit(amount, false)` again. Expect `availableSyncLiquidity()` to read low until IPOR's next release overwrites the reservation counter.
12. `redeemFromRequest` reverts on access. IPOR has re-gated the claim path. Fall back to sync exits sized to `availableSyncLiquidity()`. This shares the access manager with `redeem`, so treat it as a signal that sync exits may be next. The bot watches that access manager's role updates for both selectors.

### `FluidLiteETHStrategy`

Instadapp Fluid Lite `iETHv2` (leveraged `stETH` vault) on Ethereum. Entry is by swap only. Exits are a market sale of `stETH`, or the Lido withdrawal queue for amounts the market or the vault's idle `stETH` cannot cover.

Supported allocator paths:

- `allocateWithSwap()`
- `deallocate()`
- `deallocateWithUnwrapAndSwap()`

`allocate()` reverts `ActionNotSupported`. `deallocateWithSwap()` is not used.

Notes:

1. `allocateWithSwap()` takes a `WETH -> stETH` quote, which must return at least `amount` less `slippageBPS` (50 at deploy). The share price must sit inside `priceBounds()` after the deposit, or the call reverts `PriceOutsideRoom`.
2. `deallocateWithUnwrapAndSwap(adapter, amount, txData, minIntermediateOut)` sells `stETH` for `WETH`. Size `amount` from `previewAdjustedWithdraw(target)` and quote `stETH -> WETH` for at least `amount` out. The strategy spends at most `ceil(amount * 10_000 / (10_000 - slippageBPS))` `stETH`, and `minIntermediateOut` must not exceed that. Loose `stETH` is used first, then `iETHv2` is redeemed (5 bp withdraw fee, floor checked). Unsold `stETH` stays in the strategy and counts in `realAssets()`.
3. `iETHv2` only pays out `stETH` idle in the vault. A low `previewAdjustedWithdraw` means the vault is fully deployed: exit in smaller pieces or wait for Instadapp to rebalance.
4. `deallocate()` only returns idle `WETH`, after claiming a finalized Lido request on its own.
5. Async exit, keeper or owner: `withdrawFromVault(x)`, `requestExits(x)`, wait for Lido, `claimExits()` (permissionless), then the allocator calls `deallocate()`. One request open at a time, between 100 wei and 1,000 `stETH`. The request counts in `realAssets()`: the lower of its face and current `stETH` value until finalized, then the exact claimable ETH. Views: `pendingExit()`, `claimableExits()`.
6. Share price room defaults: 50 bp minimum, 10 bp per day up, 2 bp per day down, 200 bp maximum up, 100 bp maximum down. Over about 360 days `iETHv2` averaged +1.2 bp per day, with a worst week of +16 bp and a worst drawdown of 2.2 bp. `realAssets()` values the `iETHv2` leg at the live price clamped into `priceBounds()`.
7. The price read is `iETHv2`'s stored `exchangePrice`, which only Instadapp's rebalancer updates. A loss in the vault is not visible until Instadapp posts it.
8. Owner only: `acceptPrice(minPps, maxPps)` (read `liveSharePrice()` first and pass about 1% around it), `setPriceGuard`, `setKeeper`, `setCanForceDeallocate`.

`poke()` cadence:

1. Anyone calls `poke()` once a week. `allocateWithSwap()`, `deallocateWithUnwrapAndSwap()` and `withdrawFromVault()` also move the anchor, so the weekly poke only matters in weeks without one.
2. Why weekly is enough: a week accrues 70 bp of upward budget against a worst observed week of +16 bp, so one poke always catches the anchor up. Reported value is exact in between, since the price stays far inside the ceiling.
3. Why not less often: the floor loosens the longer the anchor sits still. A drop of 50 bp from the live price trips it on a fresh anchor, about 75 bp after a week, and about 130 bp after 25 days. After about 165 days the price passes the ceiling, allocations revert and `realAssets()` under-reports.
4. Extra pokes are harmless. A poke with no accrued budget does nothing and does not restart the clock.

Scenarios:

1. No allocator or keeper activity this week. Anyone: `poke()`.
2. Allocate. Allocator operator: `allocateWithSwap(adapter, amount, txData)`.
3. Exit the market can absorb. Allocator operator: `deallocateWithUnwrapAndSwap(adapter, amount, txData, minIntermediateOut)`. If the swap returns less than `amount` it reverts `InvalidAmount`: requote or lower `amount`.
4. `stETH` below par by more than `slippageBPS`, or the exit is too large for the market. Keeper: `withdrawFromVault`, `requestExits`. Bot: call `claimExits()` when `claimableExits()` is nonzero. Allocator operator: `deallocate()`.
5. `liveSharePrice()` above the ceiling. Anyone: `poke()`. Owner: `acceptPrice(minPps, maxPps)` if one poke does not close the gap.
6. `liveSharePrice()` under the floor. Redeems revert `PriceOutsideRoom`. Stop and escalate. The owner checks the `iETHv2` position, then calls `acceptPrice(minPps, maxPps)`, which books the loss to the MYT. Exits covered by idle `WETH` or loose `stETH` still work.
7. No `LogUpdateExchangePrice` from `iETHv2` for more than a week. Bot alerts. The anchor cannot move while the price is flat, so the floor keeps loosening.

### `Re7ETHMidasStrategy`

Supported allocator paths:

- `allocate()`
- `deallocate()`

Allocator notes:

1. `allocate()` mints `Re7ETH` via the Midas deposit vault at posted NAV.
  Swap paths are not supported. Allocations below the Midas minimum mint (`depositVault.minAmount()`) revert.
2. `deallocate()` serves idle `WETH` first, then redeems instantly via the Midas redemption vault.
  Instant redemption charges 30 bps, shares a global 5,000 Re7ETH/day limit, and depends on the vault's own `WETH` balance.
3. Size `deallocate()` from `previewAdjustedWithdraw(amount)`.
  It nets fee and slippage and caps at liquidity, daily limit and allowance. `0` means nothing is instantly redeemable.
4. When the NAV feed is stale or out of band, `allocate()` reverts `NAV unhealthy`, and so does any `deallocate()` that must redeem `Re7ETH` (one covered by idle `WETH` still works).
  Try `pokeNav()`. If that reverts, stop and escalate to the owner.

Keeper notes:

1. `requestExit(wethAmount)` queues a Midas redemption when instant liquidity is short. One request open at a time.
2. Midas settles off-chain (~2 NAV updates) by sending `WETH` to the strategy. It lands as idle. a plain `deallocate()` then pulls it. Track with `pendingExitMTokens()`.
3. If Midas rejects, the keeper bot should call `clearExit()` once the strategy's `Re7ETH` balance shows the escrow has returned. The contract refuses any clear before then. a short or disputed return needs the owner's `writeOffExit()`.
4. Call `pokeNav()` at least as often as Midas posts NAV so the deviation band is not crossed by accrued yield.
5. Owner-only: `acceptNav`, `setMaxNavStaleness`, `setMaxNavDeviationBPS`, `setAggregator`, `setKeeper`, `writeOffExit`, `clearExit` on a processed request.

### `MorphoBlueMarketStrategy`

Lends `USDC` directly into one Morpho Blue market. Base deployment: savUSD/USDC 91.5% LLTV market (`0x4217fed6…2aba6`), strategy `0x688Af26Bb164FDA2C9c87FCb9066e38eF28Fc3eF`. No receipt token, no swaps.

Supported allocator paths:

- `allocate()`
- `deallocate()`

Swap paths revert `ActionNotSupported`.

Notes:

1. `allocate()` supplies `USDC` to the market. No minimum, no entry loss.
2. `deallocate()` serves idle `USDC` first, then withdraws from Morpho. It can only return what borrowers have not drawn, so it reverts `insufficient liquidity` above `availableLiquidity()`.
3. Size `deallocate()` from `previewAdjustedWithdraw(target)`. It caps at idle plus `min(position, availableLiquidity())` and takes a 1 bp buffer. A full exit of `realAssets()` works when liquidity covers it.
4. Check `availableLiquidity()` before planning a large exit.
5. `realAssets()` is the strategy's Morpho supply position plus interest accrued to the current block, plus any idle `USDC`.


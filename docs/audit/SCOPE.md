# Audit scope: Homelander singleton hooks

Two singleton hooks share one design:

- `HomelanderUniV4SingletonHook` is the Uniswap V4 hook.
- `HomelanderPancakeInfinitySingletonHook` is the PancakeSwap Infinity CL hook.

Each hook is a single non-upgradeable contract that serves every pool created with it. After every user swap it runs an atomic backrun through the MEV-X stack. It then splits the backrun profit between the pool's LPs and the Profit Distributor.

## In scope

| File | nSLOC | Notes |
| --- | ---: | --- |
| `contracts/singleton_hook/HomelanderUniV4SingletonHook.sol` | 419 | Uniswap V4 hook, inherits v4-periphery `BaseHook` |
| `contracts/singleton_hook/HomelanderPancakeInfinitySingletonHook.sol` | 424 | PancakeSwap Infinity CL hook, same logic as the V4 hook |
| `contracts/singleton_hook/SingletonHookFactory.sol` | 29 | CREATE2 factory that hands the constructor arguments to the hooks |
| `contracts/singleton_hook/interfaces/ISingletonHookFactory.sol` | 7 | |
| `contracts/singleton_hook/interfaces/IMevxDynamicFeeSource.sol` | 13 | |
| `contracts/singleton_hook/interfaces/IMevxExecutorWithStatus.sol` | 10 | |
| `contracts/interfaces/IMevxRouter.sol` | 24 | |
| `contracts/interfaces/IMevxExecutor.sol` | 16 | |
| `contracts/interfaces/IProfitDistributor.sol` | 10 | |
| `contracts/Constants.sol` | 14 | Pool type ids |
| **Total** | **966** | |

The two hooks differ only where the AMMs differ. A plain `diff` of the two files is about 140 lines:

- the base contract (`BaseHook` versus `CLBaseHook`) and how permissions are declared (address bits versus `getHooksRegistrationBitmap`);
- how the pool key is read (`tickSpacing` versus `parameters.getTickSpacing()`);
- the pool data sent to the router;
- settling the LP donation, with the `PoolManager` on V4 and the `Vault` on Infinity.

The Pancake hook inherits PancakeSwap's `CLBaseHook` unchanged from the `lib/infinity-hooks` submodule, pinned to [`pancakeswap/infinity-hooks@644c30f`](https://github.com/pancakeswap/infinity-hooks/blob/644c30f1cb09e4eee04becb6198da1414bdb0e77/src/pool-cl/CLBaseHook.sol).

## Out of scope

- **PancakeSwap `CLBaseHook`.** It comes from the `lib/infinity-hooks` submodule at `644c30f`.
- **Dependencies, pinned in `package.json`:**
  - `@uniswap/v4-core` 1.0.2;
  - `@uniswap/v4-periphery` 1.0.3;
  - `@openzeppelin/contracts` 4.9.6;
  - PancakeSwap `infinity-core` at [`8c8c34a`](https://github.com/pancakeswap/infinity-core/tree/8c8c34ad777ed7a3fb64c5b91a647e6f225a19da), the commit `infinity-hooks@644c30f` builds against.
- **The MEV-X Router, Executor and Profit Distributor.** These are not in this repository. The hooks reach them only through the interfaces listed above. Their expected behaviour is described under "External calls".
- **`HomelanderUniV4Plugin.sol` and `HomelanderAlgebraPlugin.sol`.** These are the earlier per-pool plugins, already audited (see the README).
- **`contracts/test/**`.** Mocks and test routers, used only by the tests.

## Build and tests

```
yarn install                               # also initialises the lib/infinity-hooks submodule
yarn compile
yarn test                                  # unit tests, local network
BASE_FORK_RPC=<archive RPC> yarn test:fork # Base mainnet fork against the live MEV-X stack
```

- **Compiler:** solc 0.8.26, `viaIR`, optimizer 1 run, EVM `cancun`.
- **OpenZeppelin versions:** PancakeSwap's `Vault` needs OpenZeppelin 5, while the hooks use 4.9.6. The `Vault` is compiled only for the local test stack, and `hardhat.config.ts` points `infinity-core` sources at an OpenZeppelin 5 alias. The hooks' own compilation unit uses only 4.9.6.
- **Unit tests (`test/unit`):** the same suite runs against both hooks. Each hook runs on a real PoolManager, or a real Vault plus CLPoolManager, deployed locally. The MEV-X side is replaced by mocks in `contracts/test`:
  - The router mock returns configurable answers, can revert or burn its gas on each call, and records its arguments.
  - The executor mock swaps back on the hook's pool from inside the user's unlock or lock, as the real executor does, and pays a configured profit.
  - The distributor mock records its calls and can revert.
- **Fork tests (`test/fork`):** they fork Base at a fixed block.
  1. Replace the code at the live hook addresses with the code built from this repository. Storage layout and immutables are unchanged.
  2. Create a WETH/USDC pool on each hook.
  3. Set a route book in the live router for the cycle through that pool and the Uniswap V3 WETH/USDC pool.
  4. Check that a user swap is backrun by the live router and executor: fee-free executor swap, `ProfitShared`, LP donation and distributor share.

## Call flow

1. **`beforeInitialize`.** Only dynamic-fee pools are accepted (`fee == 0x800000`). Pool creation is permissionless.
2. **`afterInitialize`.** The hook stores the pool key and creates the pool config from the defaults. The static fee comes from `feeByTickSpacing`, or the default fee. The hook then calls `router.initializePoolExternally(poolId, poolType, packedKey)` with `callGasBudget` gas and ignores the result.
3. **`beforeSwap`.** The hook returns `getFee(...) | OVERRIDE_FEE_FLAG`. `getFee` is checked in this order:
   1. The executor pays 0, but only while this hook's own backrun is running (a transient flag set by `runArbitrage` around `executeRouteWithStatus` and put back to its previous value afterwards, so a backrun nested in another one, started by third-party code inside the route, does not clear the outer one's flag). Outside it, a swap made by the executor pays like any other.
   2. A per-pool override for `tx.origin`, then one for the pool manager caller; then the same two lookups in the overrides for all pools (`setFeeOverrideAllPools`). Overrides are stored as `fee + 1`, and 0 means no override.
   3. If the pool enabled it, a dynamic fee from `router.getDynamicFee`. This is a `staticcall` with `callGasBudget` gas. The result is clamped to the pool's bounds, and any failure falls back to the static fee.
   4. The pool's static fee.

   Every LP fee the hook can return is capped at 10% (`MAX_LP_FEE = 100_000`). The cap applies to the static fee, the fee per tick spacing, the default fee, per-address overrides and the dynamic fee bounds (default 0–10%). Each setter, and the constructor for the default fee, rejects higher values, and the dynamic fee is clamped to bounds that cannot exceed the cap.
4. **`afterSwap` for the executor's swap inside this hook's backrun** (sender is the executor and the backrun flag is set). The hook calls `router.initialArbCheck(poolId, !zeroForOne)` with `callGasBudget` gas, so the router can cache the new price, and returns. No nested backrun runs.
5. **`afterSwap` for any other swap.** If the transaction's sender (`tx.origin`) or the pool manager caller (e.g. an aggregator router) is on the pool's backrun skip list (`setBackrunSkip`) or on the backrun skip list for all pools (`setBackrunSkipAllPools`), both under `BACKRUN_SKIP_ROLE`, the hook returns without a backrun. The pool's list is read only when it has entries (`backrunSkipCount != 0`); the list for all pools is read on every swap. Otherwise:
   - **A sync the caller left pending is set aside.** A caller may keep a currency synced across the swap (`sync`, transfer, swap, `settle` later). The settlements of the backrun and of the donation would consume or reset that sync, and the caller's later `settle()` would then credit nothing. So, if the pool manager (V4: `getSyncedCurrency`/`getSyncedReserves`) or the Vault (Infinity: `getVaultReserve`) has a non-native currency synced, the hook calls `settle()` for the amount already paid (balance above the synced reserve) before the backrun, or, if nothing has been paid yet, resets the sync (`sync` of the native currency). Either way the backrun never runs under the caller's sync: the Infinity executor's native `settle{value}` would revert under it, and the V4 executor's `settle()` would call the synced token's `balanceOf` inside the backrun budget. After the backrun, the hook calls `take` for that amount, `sync` for the currency and transfers the amount back. The currency is synced again, and the caller's `settle()` is credited exactly what it paid, plus whatever it pays afterwards. A native sync needs nothing: it is the pool manager's default state. Both steps run in `afterSwap` itself, outside the self-call, so a synced token that reverts or burns gas reverts the caller's own swap instead of skipping the backrun.
   - The hook calls `this.runArbitrage(...)` with `callGasBudget` gas. Inside the call:
   1. `router.initialArbCheck`. If there is no arbitrage, the hook stops. In hard mode, a swap that is `shortOfBudget` reverts here when the check reports an arbitrage or does not answer (see **Hard mode** below).
   2. `router.constructArbitrageRoute(poolId, zeroForOne, arbData, -delta.amount0, -delta.amount1)`. If it reports no route, the hook stops.
   3. `executor.executeRouteWithStatus(route, pools, amountIn, profitToken, hook)` inside try/catch.
   4. The profit is the hook's balance increase in `profitToken`.
   5. `profit * lpShareBps / 10000` is donated to the pool (`donate` followed by `sync`/`settle`, inside the swapper's unlock or lock). If the profit token is not one of the pool's currencies, or the donation fails, nothing is donated.
   6. The rest is transferred, or sent as native currency, to the distributor, and `distributeProfit(poolId, token, sender)` is called inside try/catch.
   7. The hook emits `ProfitShared(poolId, token, donatedToLps, sentToDistributor)`.
   8. `runArbitrage` returns `failed`. It is true when the router or executor failed after an arbitrage was found.
   9. If `runArbitrage` reverted or returned `failed`, the hook emits `BackrunFailed(poolId, reverted, shortOfBudget)` outside the self-call. `shortOfBudget` is measured before the self-call: 63/64 of the gas the hook had was less than `callGasBudget`, so the backrun got less than its budget (a call forwards at most 63/64 of the gas left).
6. **Hard mode** (per pool, off by default). The hook measures `shortOfBudget` before the self-call. Once `initialArbCheck` reports an arbitrage, or does not answer (it reverted or ran out of gas), a swap that is `shortOfBudget` reverts with `Insufficient gas for afterSwap hook`, before the route is built and before the executor runs. So:
   - a swap with an arbitrage must bring `callGasBudget` for its backrun: `eth_estimateGas` lands on swap + budget;
   - a swap that brought the budget is not reverted by the hook, whether the backrun succeeds or fails;
   - a swap without an arbitrage is not reverted, whatever its gas.

   Hard mode never reverts a swap whose `tx.origin` or pool manager caller is on the pool's hard mode skip list (`setHardModeSkip`) or on the hard mode skip list for all pools (`setHardModeSkipAllPools`), both under `HARD_MODE_SKIP_ROLE`. The pool's list is read only when it has entries (`hardModeSkipCount != 0`); the list for all pools is always read. Quoters belong on the list for all pools: a quote is a swap inside `eth_call`, and under hard mode it would revert when the call brings less gas than the budget.

   `callGasBudget` is what wallets see in the estimate of a swap with an arbitrage. Its default is 1,000,000 (`DEFAULT_CALL_GAS_BUDGET`, changed for new pools with `setDefaults`, per pool with `setCallGasBudget`, at most `MAX_CALL_GAS_BUDGET` = 5,000,000); it should be set per pool from the cost of the pool's routes, and revisited when gas costs change.

## Roles

The hooks use OpenZeppelin `AccessControlDefaultAdminRules` with a transfer delay of 0. The admin, `owner()`, holds every role.

| Role | Granted as | Can |
| --- | --- | --- |
| `DEFAULT_ADMIN_ROLE` | single account, two-step transfer | set router, executor and distributor; defaults; fee per tick spacing; everything below |
| `FEE_MANAGER_ROLE` | globally, or for one pool as `poolRole(role, poolId)` | static fee, dynamic fee on/off and bounds, fee overrides |
| `POOL_ADMIN_ROLE` | globally, or for one pool | LP share, hard mode, call gas budget |
| `BACKRUN_SKIP_ROLE` | globally, or for one pool | backrun skip list: wallets (`tx.origin`) and routers (pool manager caller) whose swaps are not backrun |
| `HARD_MODE_SKIP_ROLE` | globally, or for one pool | hard mode skip list: wallets (`tx.origin`) and routers (pool manager caller) whose swaps hard mode never reverts |

Fee overrides and both skip lists exist per pool (`setFeeOverride`, `setBackrunSkip`, `setHardModeSkip`, per-pool roles) and for all pools (`setFeeOverrideAllPools`, `setBackrunSkipAllPools`, `setHardModeSkipAllPools`, the role itself or the admin). An entry of the pool is looked up before the entry for all pools; the per-pool counters (`overriddenFeeCount`, `backrunSkipCount`, `hardModeSkipCount`) only decide whether the pool's own entries are read, the entries for all pools are read on every swap.

`SingletonHookFactory` is `Ownable2Step`. Only the owner deploys, and ownership cannot be renounced. The hook reads its parameters from `factory.parameters()` in its constructor, so its address depends only on the factory, the salt and the creation code. The factory deletes the parameters after the deployment.

## External calls and trust assumptions

- **Router, executor and distributor are trusted.** They are set by the admin. They are called with a gas cap, and their failures are swallowed. A misbehaving router can still waste up to `callGasBudget` of the swapper's gas per call, and in hard mode it can make swaps revert when the transaction is short of the budget.
- **The executor's zero fee is limited to the hook's own backrun.** Swaps the executor makes during `runArbitrage` pay no LP fee and do not start a nested backrun; any other swap through the executor is treated as a regular swap. MEV-X's own off-backrun flows (e.g. CEX-DEX rebalancing) get a zero fee through per-address fee overrides on their wallets and skip the backrun through the backrun skip list (`BACKRUN_SKIP_ROLE`). An AMM-level protocol fee still applies. On PancakeSwap Infinity on Base, for example, the executor's swap event shows `fee == protocolFee`.
- **Profit is measured as the hook's balance increase** during `executeRouteWithStatus`. Tokens or native currency sent to the hook outside a backrun stay in the hook, which has no sweep function. `receive()` is open because native profit and native donations pass through the hook.
- **`getDynamicFee` is optional.** The live MEV-X Router does not implement it, so pools that enable the dynamic fee keep paying the static fee. The call is a `staticcall`, so it cannot change state.
- **`distributeProfit` failures are swallowed.** The tokens have already been transferred to the distributor at that point.
- **The donation goes to the LPs in range at the current tick.** As with any `donate`, just-in-time liquidity can capture part of it.
- **Fee overrides look at `tx.origin` first.** This is a "wallet tier" that applies whatever router the wallet uses.
- **A caller that takes the currency it synced before settling** leaves the pool manager's balance below the synced reserve. The hook then settles nothing, resets the sync and, after the backrun, syncs the currency again at the current balance, so the caller's later `settle()` counts what it pays from that point on (the bare pool manager would count that minus what the caller took). No one else is credited.
- **Fee-on-transfer tokens kept synced across the swap.** If a caller keeps such a token synced and has paid part of it, the hook's `take` receives less than it has to send back, and the caller's swap reverts, also without an arbitrage. Only that caller's own swap is affected; standard periphery never keeps a sync pending.
- **Soft mode with a pending sync.** The sync is restored in `afterSwap` with the gas the backrun call leaves (at least 1/64 of the budget). If the backrun burns its whole budget and the transaction is short of gas, a caller with a pending sync can run out of gas where a plain swap would complete. Standard periphery is not affected.
- **Soft mode and a router that burns its whole budget.** If the router or executor burns all of its gas, and the transaction gave the backrun less than its budget, the 1/64 gas left may not be enough to finish the swap. The transaction then runs out of gas, which the EVM cannot prevent. The live router stops before using its whole budget. The unit test `hard mode / soft mode` shows both modes at different transaction gas limits.

## Deployments

The hooks and the factory are deployed at the same address on every chain:

| Contract | Address | Chains |
| --- | --- | --- |
| `SingletonHookFactory` | `0xB972d7effAe885202C0DE695108fd659fe0C7f40` | Ethereum, Base, BNB Chain, Robinhood |
| `HomelanderUniV4SingletonHook` | `0x4F0067581931d9205E848862a7042b5EBc11f0c0` | Ethereum, Base, BNB Chain, Robinhood |
| `HomelanderPancakeInfinitySingletonHook` | `0x5c9717DD21055c40b498F9F38CCe91FC3AAEf2B8` | Base, BNB Chain, Robinhood |

- **UniV4 hook:** deployed from the source in commit `8213de9`, which has no `BackrunFailed` event. The deployment was compiled from another repository layout, and source paths are part of the metadata, so the metadata hash differs too. It will be redeployed from the audited commit.
- **Pancake hook:** commit `90b640e` holds the deployed version at its original paths. Built from that commit, the creation and runtime bytecode equal the deployed ones on BNB Chain, Base and Robinhood. The next commit, `3b45e75`, is the change to the audited version: comments removed, `CLBaseHook` from the submodule, `BackrunFailed` added. It will be redeployed from the audited commit.

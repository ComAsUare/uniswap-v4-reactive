> English | [中文](single_leg_recovery.md)

# Single-leg fill recovery & link latency measurement

> Companion docs: [idempotency.md](idempotency.md) (duplicate-trigger protection), [inventory_management.md](inventory_management.md) (inventory). This doc answers two questions: **what to do when one leg succeeds and the other reverts**, and **how to measure each segment of the whole link's latency**.

## 1. Problem: cross-chain arbitrage is non-atomic

Reactive triggers both legs simultaneously (buy on chain A, sell on chain B), but the two legs execute on different chains, non-atomically. One may succeed while the other reverts (slippage, front-running, OOG, insufficient inventory). Result: the arbitrageur's position is unbalanced (e.g. bought token0 on A, but never sold on B).

## 2. Single-leg fill handling

Four steps: **slippage protection → record → timeout check → automatic recovery**.

### 1. Slippage protection

Reactive computes the expected output from the last observed `sqrtPriceX96` + `liquidity`, then discounts it by a slippage tolerance to produce `minOut`, passed to the callback:

```
expectedOut = full-range pool expected output (including 0.3% fee)
minOut      = expectedOut × (10000 - slippageBps) / 10000
```

- `slippageBps`: initial fill tolerance (default 100 = 1%).
- `retrySlippageBps`: **relaxed** tolerance for retry/reverse-restore (default 500 = 5%).
- The callback's `execute` has `require(amountOut >= minOut)` as a backstop; a front-run price will revert.

### 2. Record: `PartialExecuted` state

When `OrderExecuted` arrives, if only one leg is confirmed, the order state moves from `Active` to `PartialExecuted` (single-leg fill). Only when both legs are confirmed does it become `Executed`.

### 3. Timeout check

If the other leg isn't confirmed within `legTimeout` (seconds), a single-leg failure is declared. The check `_checkPartialTimeout()` runs **lazily at the end of each `react()`** (see §4 "lazy timeout").

### 4. Automatic recovery (three-stage timeout)

```
Active ──leg A confirmed──▶ PartialExecuted ──leg B confirmed──▶ Executed
                     │
                     │ stage 0 timeout
                     ▼
                retry the failed leg (original direction, relaxed slippage retrySlippageBps)
                     │
                     │ stage 1 timeout (retry also failed)
                     ▼
                reverse-restore the filled leg (opposite direction, sell back amountOut)
                     │
                     │ reverse receipt → restore complete
                     │ stage 2 timeout (reverse also failed) → give up
```

The reverse receipt is identified by **direction**: the reverse leg's `isBuy` is opposite to the original leg, so reactive can tell "this is a restore receipt, not the original leg fill".

### Key state variables (Reactive side)

| Variable | Meaning |
|---|---|
| `slippageBps` / `retrySlippageBps` | initial / relaxed slippage tolerance |
| `legTimeout` | timeout after single-leg confirmation (seconds), `0` = disabled |
| `partialActive` / `partialOrderId` | whether there is an in-flight single leg + order id |
| `partialLegIsA` | which leg was confirmed (true=A, false=B) |
| `recoveryStage` | 0=single leg waiting for the other 1=retried 2=reverse-restored |
| `partialAmountOut` | the confirmed leg's `amountOut` (the amount to sell back) |
| `legAExecuted[orderId]` / `legBExecuted[orderId]` | whether each leg has been confirmed |

### Direction derivation

At order creation the two chains' prices are recorded: `_aIsBuy = chainASqrtPriceX96 < chainBSqrtPriceX96` (A cheaper → buy on A). Retry uses the **original direction**, reverse-restore uses the **opposite direction**, and receipt identification uses "whether the direction is opposite to the original leg".

## 3. Link latency measurement

The reactive side uses **Lasna's `block.timestamp`** uniformly for all nodes (cross-chain clocks drift, so the reactive side is authoritative):

| Timestamp | Meaning |
|---|---|
| `lastChainATimestamp` | observed chain A's `Swap` |
| `lastChainBTimestamp` | observed chain B's `Swap` (the trigger point) |
| `lastTriggeredAt` | order-creation (trigger) time |
| `lastOrderExecutedAtA` | received chain A's `OrderExecuted` |
| `lastOrderExecutedAtB` | received chain B's `OrderExecuted` |

Segment latencies:

```
two-chain price arrival gap  = lastChainBTimestamp - lastChainATimestamp
A leg execution + receipt    = lastOrderExecutedAtA - lastTriggeredAt
B leg execution + receipt    = lastOrderExecutedAtB - lastTriggeredAt
receipt gap between legs     = lastOrderExecutedAtB - lastOrderExecutedAtA
```

> The callback side's `lastExecutedAt` is the **destination chain** clock, which drifts from the Lasna clock — reference only.

## 4. Lazy timeout (why not a timer)

Reactive Network's `react()` is **event-driven**: it is only called when a subscribed event arrives; the system has no "wake me in N seconds" timer API. So the timeout check can only be **hung at the end of each `react()`**, piggybacking on any new event (Swap / OrderExecuted) that arrives.

- This is not a "simplification", it's an inherent constraint of Reactive Network.
- As long as there is on-chain activity (price changes, callback receipts), the check keeps happening; only a genuinely quiet period (no events at all) delays the timeout — but then there is also no new arbitrage signal to process.
- For more timeliness, you could additionally subscribe to a chain's block events as a "heartbeat", but firing `react()` every block continuously consumes lREACT — not worth it for the demo.

## 5. Test coverage

| Test | Covers |
|---|---|
| `test_min_out_nonzero` | slippage: minOut > 0 and < input amount |
| `test_partial_executed_status` | single leg → `PartialExecuted` + state variable recording |
| `test_partial_both_legs_executed` | both legs → `Executed` |
| `test_partial_timeout_retry_then_reverse` | timeout → retry → reverse → reverse receipt restores |
| `test_latency_timestamps` | `lastOrderExecutedAtA/B` recording |

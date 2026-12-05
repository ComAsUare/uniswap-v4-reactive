> English | [中文](idempotency.md)

# Duplicate-trigger / idempotency protection

> Companion docs: [arbitrage_threshold.md](arbitrage_threshold.md) (when to trigger), [inventory_management.md](inventory_management.md) (how much, inventory management). This doc answers "**how to guarantee one arbitrage round executes at most once**".

## 1. Problem: where duplicates come from

Reactive Network's cross-chain delivery is **at-least-once** semantics: relays may retry due to timeout or lost receipts. Duplicates appear at three levels:

| Duplicate source | Consequence |
|---|---|
| Same source-chain log delivered twice | `react()` processes the same `Swap` twice, triggering arbitrage twice |
| Multiple distinct logs arriving fast (the `Swap` produced by arbitrage itself) | before the `OrderExecuted` receipt returns, re-trigger using **stale inventory** |
| Same callback instruction replayed | the destination-chain callback re-executes the swap, one leg fills twice |

The three sources are independent, so we need **three complementary layers** — missing one leaves the corresponding hole open.

## 2. Three-layer overview

| Layer | Where | Mechanism | Blocks |
|---|---|---|---|
| 1 Source-log dedup | `UniswapReactive.react` | `processedEvents[eventId]` | replay of the same log |
| 2 Cooldown | `UniswapReactive._maybeArbitrage` | `lastTriggeredAt + cooldown` | re-trigger before the receipt returns |
| 3 Instruction replay protection | `UniswapCallback.execute` | `executedOrders[orderId]` | replay of the same instruction |

## 3. Layer 1: source-log dedup (Reactive side)

Each source-chain log generates an `eventId` from its unique identifier:

```
eventId = keccak256(abi.encode(chainId, txHash, logIndex))
```

`react()` checks for duplicates at entry and ignores repeats:

```solidity
bytes32 eventId = keccak256(abi.encode(log_.chainId, log_.txHash, log_.logIndex));
if (processedEvents[eventId]) return;   // replay, ignore
processedEvents[eventId] = true;
```

- Use `txHash` rather than `blockNumber`: reorg-resistant (`blockNumber + logIndex` can be reused after a reorg).
- Observation variables: `lastProcessedEventId`, `lastReactTxHash`, `lastReactLogIndex` (for on-chain verification that the eventId is generated correctly).

## 4. Layer 2: cooldown (Reactive side)

At trigger, record `lastTriggeredAt = block.timestamp`; for `cooldown` seconds after, `_maybeArbitrage` returns immediately:

```solidity
if (lastTriggeredAt > 0 && block.timestamp < lastTriggeredAt + cooldown) return;
```

**Currently a simple version (pure time lock)**: unlocking does not depend on the receipt, it just waits a fixed duration. The precise version (receipt-based unlock + time fallback) will be upgraded after measuring cross-chain latency — see §7.

## 5. Layer 3: instruction replay protection (Callback side)

Reactive generates a globally unique `orderId` with an incrementing nonce (`nextOrderId++`) and passes it to the callback. The callback keeps a boolean mapping:

```solidity
mapping(uint256 => bool) public executedOrders;

function execute(address reactive_, uint256 orderId_, ...) ... {
    require(!executedOrders[orderId_], "replay");
    executedOrders[orderId_] = true;   // set before the swap
    // ... real swap ...
}
```

- **Set before the swap**: if it later reverts, the whole tx rolls back and the mark rolls back too — **retryable after failure, replay-protected after success**.
- `orderId` is globally unique with an incrementing nonce, no hashing needed; on redeploy the callback is redeployed together so the mapping is cleared and won't collide with old orders.

## 6. How the three layers complement (mind the boundaries)

Layer 3 only blocks **the same instruction (same `orderId`)** being replayed; it can't stop the reactive from triggering again **due to a new log** and generating a **new orderId** — those cases are handled by:

- Layer 1: same-log replay → never enters `_maybeArbitrage` again;
- Layer 2: distinct logs arriving within the cooldown → blocked by `cooldown`.

Each layer covers one segment; all three are required.

## 7. Demo simplifications

| Item | Simplified value | Notes |
|---|---|---|
| Layer 2 implementation | time lock `cooldown` (default 0 = off) | precise "receipt-unlock + time fallback" pending |
| `cooldown` value | 120 seconds (tentative) | must be > cross-chain latency, calibrate after measurement |
| Layer 3 | standalone `executedOrders` boolean mapping | not reusing `status` (avoids entanglement with Paused/Terminated) |

## 8. Test coverage

| Layer | Unit test | Manual test (DEPLOY.md) |
|---|---|---|
| 1 eventId generation | `test_processed_event_recorded` | scenario 9 |
| 1 dedup blocking | `test_duplicate_log_ignored` | — (needs log replay, not manually reproducible) |
| 2 cooldown | `test_cooldown_blocks_trigger` | scenario 8 |
| 3 replay protection | `test_execute_replay` | scenario 10 (check `executedOrders` boolean) |

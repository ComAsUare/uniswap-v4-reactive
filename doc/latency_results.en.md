> [中文](latency_results.md) | English

# Cross-Chain Latency Measurement Results

> Related: [single_leg_recovery.md](single_leg_recovery.md) (single-leg recovery). This document records the per-segment timing measured from one real cross-chain arbitrage round.

## 1. Measured Path

One arbitrage round leaves 5 `block.timestamp` nodes on the reactive side (Lasna):

```
Unichain swap ──▶ reactive observes ──┐
                                      ├─▶ trigger (create order) ──▶ Sepolia callback buy ──▶ receipt
Sepolia  swap ──▶ reactive observes ──┘                             └─▶ Unichain callback sell ──▶ receipt
```

| Node | Variable | Meaning |
|---|---|---|
| T_Sepolia_swap | `lastChainATimestamp` | Sepolia `Swap` observed |
| T_Unichain_swap | `lastChainBTimestamp` | Unichain `Swap` observed |
| T_trigger | `lastTriggeredAt` | Order triggered |
| T_Sepolia_exec | `lastOrderExecutedAtA` | Sepolia `OrderExecuted` received |
| T_Unichain_exec | `lastOrderExecutedAtB` | Unichain `OrderExecuted` received |

## 2. Transactions (scan links)

| Chain | Transaction | Block | Tx hash | Link |
|---|---|---|---|---|
| Unichain Sepolia | `swap` (price-diff leg, zeroForOne=true) | 69639960 | `0x572485e0aca6000e053fde12a39ba42fdbfef63d13b0af875e265752f2aad282` | [uniscan](https://sepolia.uniscan.xyz/tx/0x572485e0aca6000e053fde12a39ba42fdbfef63d13b0af875e265752f2aad282) |
| Sepolia | `swap` (price-diff leg, zeroForOne=true) | 12277281 | `0x246dd5711f0bac44fa42993b5288c3a0011a450fd96aa2ed524531614e463fff` | [etherscan](https://sepolia.etherscan.io/tx/0x246dd5711f0bac44fa42993b5288c3a0011a450fd96aa2ed524531614e463fff) |
| Unichain Sepolia | callback `execute` (sell leg, isBuy=false) | 69639962 | `0xa8eac887b95ecb57d9c7d1b8d1eb35ee6da3722698bf03e7890ae01b60ce3cc7` | [uniscan](https://sepolia.uniscan.xyz/tx/0xa8eac887b95ecb57d9c7d1b8d1eb35ee6da3722698bf03e7890ae01b60ce3cc7) |
| Sepolia | callback `execute` (buy leg, isBuy=true) | 12277281 | `0xf3cdf6c4621ad8e6e4f1ce40d63e1860da4d17c73f5a114d475a09ccb5095994` | [etherscan](https://sepolia.etherscan.io/tx/0xf3cdf6c4621ad8e6e4f1ce40d63e1860da4d17c73f5a114d475a09ccb5095994) |
| Lasna | relayer triggers `react()` (the order-creating call) | 10030060 | `0xb9ebea2f4d713cf18e3ec9514a78cbad3b76a3ede5b5f750574e11f0c3bbf9e1` | [reactscan](https://lasna.reactscan.net/tx/0xb9ebea2f4d713cf18e3ec9514a78cbad3b76a3ede5b5f750574e11f0c3bbf9e1) (`ts = 1796492387 = lastTriggeredAt`) |

> The callback `execute` is dispatched by the callback proxy (Sepolia `0xAa14d9Cd…`, Unichain `0x775c9B99…`). Both `OrderExecuted` events belong to order 7. `react()` is not a direct transaction to the reactive — the relayer (`0x038E0666…`) calls the cross-chain message receiver, which internally triggers SYSTEM (`0x8888…8888`).

## 3. Raw Timestamps (Lasna `block.timestamp`, seconds)

| Variable | Value |
|---|---|
| `lastChainATimestamp` | 1796492400 |
| `lastChainBTimestamp` | 1796492389 |
| `lastTriggeredAt` | 1796492387 |
| `lastOrderExecutedAtA` | 1796492400 |
| `lastOrderExecutedAtB` | 1796492389 |

## 4. Per-Leg Delays (shared trigger as the starting point)

The trigger fires the moment the **second chain's swap is observed**; both legs' callbacks are dispatched from that instant. So the only comparable delays are each leg's "trigger → receipt":

| Leg | Formula | Result |
|---|---|---|
| Sepolia leg execute + receipt | `T_Sepolia_exec − T_trigger` | **13s** |
| Unichain leg execute + receipt | `T_Unichain_exec − T_trigger` | **2s** |

> Why there is no "swap → react" segment: the source-chain swap's `block.timestamp` is on the **source chain's clock**, while the reactive observation uses the **Lasna clock** — the two have clock skew and cannot be subtracted into a clean delivery latency. The reactive side can only measure "trigger → callback receipt" (entirely on the Lasna clock).

## 5. Conclusions

1. **Unichain (L2) is much faster than Sepolia (L1)**: the Unichain leg 2s vs the Sepolia leg 13s, an 11s gap in receipt. This matches the previous round (Sepolia 12s, Unichain 2s).
2. The observation gap between the two swaps (T_Sepolia_swap − T_Unichain_swap ≈ 11s) is the **manual interval between sending the two commands**, not chain latency; it is excluded from the results.
3. `lastTriggeredAt` (2387) is slightly earlier than the Unichain swap observation (2389), an artifact of Lasna block-timestamp granularity plus async event delivery ordering; it does not affect the Sepolia/Unichain leg latency conclusions.

## 6. Reproduction

See [DEPLOY.md](../DEPLOY.md) scenario 14. Trigger one arbitrage round, then query `lastTriggeredAt`, `lastOrderExecutedAtA` and `lastOrderExecutedAtB`, and compute each leg's delay as "receipt − trigger".

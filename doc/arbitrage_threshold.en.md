> English | [中文](arbitrage_threshold.md)

# Arbitrage threshold model

Three layers: ① this doc (full cost model) ② an off-chain script (fetch gas live, compute cost) ③ the Reactive contract (O(1) spread check).

## 1. Full arbitrage path and cost mapping

The actual steps and cost items of one arbitrage round (from subscription to close-out):

| # | Step | Cost item |
|---|---|---|
| 1 | 12 `subscribe` (2 Swap + 10 callback events) | subscription fee (one-off/periodic, amortized per trade) |
| 2 | Chain A Swap → react() records price | `C_reactive` |
| 3 | Chain B Swap → react() records price + triggers (`requestCallback`×2, most expensive gas) | `C_reactive` |
| 4 | Callback Proxy executes buy on chain A | `C_callback` + `C_gas_A` |
| 5 | Callback Proxy executes sell on chain B | `C_callback` + `C_gas_B` |
| 6 | Chain A emits `OrderExecuted` → react() closes-out mirror | `C_reactive` |
| 7 | Chain B emits `OrderExecuted` → react() closes-out mirror | `C_reactive` |
| 8 | Cross-chain rebalance (once per N trades) | `C_bridge_per_tx` |
| 9 | Risk buffer | `C_risk` |

Key conclusions:

- **react() count `N_react` ≥ 4** (2 price signals + 2 close-out confirmations); conservatively 5–6.
- **callback count = 2** (one buy/sell per chain).
- **Subscription fee must be amortized** (even if the subscription itself isn't billed directly, it determines which events will trigger react).

## 2. Off-chain computation model (denominated in a common numeraire)

Assumed arbitrage path: buy Δx on chain A, sell Δx on chain B (swap A/B for the reverse).

### Input variables (fetched live off-chain)

| Variable | Meaning |
|---|---|
| `baseFee_A`, `priorityFee_A` | Sepolia (EIP-1559) baseFee and priorityFee |
| `baseFee_B`, `priorityFee_B` | Unichain Sepolia (OP Stack) baseFee and priorityFee |
| `l1DataFee_B` | Unichain's L1 data fee (GasPriceOracle `0x4200...000F` `getL1Fee`) |
| `gasprice_R`, `basefee_R` | Reactive Network's `tx.gasprice` and `block.basefee` |
| `reactPrice_R` | lREACT price converted to the numeraire |
| `coeff_R`, `extraGas_R` | Reactive system contract's `_gasPriceCoeffPer1000 / 1000` and `_extraGas` |
| `coeff_cb`, `extraGas_cb` | each chain's callback proxy pricing coefficient and extra gas (no default; read from the proxy) |
| `gasUsed_swap` | gas for the callback's V4 swap (proxy forwarding + unlock/settle/swap; conservatively 220000) |
| `gasUsed_react` | gas for react() execution (the triggering one is most expensive; must be < 900000 cap) |
| `gasUsed_cb` | gas delivered by the callback proxy |
| `fee_A`, `fee_B` | the two pools' fee (pips, 10^-6; fee=3000 = 0.3% = 30 bps) |
| `bridgeFee`, `bridgeGas_src`, `bridgeGas_dst` | cross-chain bridge fee and bridging gas |
| `p_success` | estimated probability both legs fill |
| `Q` | per-trade notional size (traded amount) |

### On-chain lookup commands for inputs (cast)

**Sepolia gas (EIP-1559)**

```bash
cast block latest -r $SEPOLIA_RPC_URL --field baseFeePerGas    # baseFee_A
cast rpc -r $SEPOLIA_RPC_URL eth_maxPriorityFeePerGas         # priorityFee_A
```

**Unichain gas (OP Stack)**

```bash
cast block latest -r $UNICHAIN_RPC_URL --field baseFeePerGas   # baseFee_B
cast rpc -r $UNICHAIN_RPC_URL eth_maxPriorityFeePerGas        # priorityFee_B
# l1DataFee_B (needs the encoded bytes of a real callback execute tx)
cast call -r $UNICHAIN_RPC_URL 0x420000000000000000000000000000000000000F 'getL1Fee(bytes)(uint256)' <tx bytes>
```

**Lasna (Reactive) base fee**

```bash
cast block latest -r $LASNA_RPC_URL --field baseFeePerGas      # basefee_R
```

**Reactive system contract pricing coefficient (`0x8888…8888`, confirmed on-chain)**

```bash
cast call -r $LASNA_RPC_URL 0x8888888888888888888888888888888888888888 '_gasPriceCoeffPer1000()(uint256)'  # = 1000 → coeff_R = 1.0
cast call -r $LASNA_RPC_URL 0x8888888888888888888888888888888888888888 '_extraGas()(uint256)'                # = 100000 → extraGas_R
```

**Callback Proxy pricing coefficient (confirmed on-chain)**

```bash
# Sepolia (0xAa14…)
cast call -r $SEPOLIA_RPC_URL 0xAa14d9Cd0f788Ca23d11805986C1d8bd035D23b4 '_gasPriceCoeffPer1000()(uint256)'  # = 1100 → coeff_cb = 1.1
cast call -r $SEPOLIA_RPC_URL 0xAa14d9Cd0f788Ca23d11805986C1d8bd035D23b4 '_extraGas()(uint256)'                # = 150000
# Unichain (0x775c…)
cast call -r $UNICHAIN_RPC_URL 0x775c9B990ADe401060B78D0e98684eEf8d2466C1 '_gasPriceCoeffPer1000()(uint256)'  # = 1100 → coeff_cb = 1.1
cast call -r $UNICHAIN_RPC_URL 0x775c9B990ADe401060B78D0e98684eEf8d2466C1 '_extraGas()(uint256)'                # = 80000
```

**gasUsed (measured values, not lookup commands)**

| Quantity | How to obtain |
|---|---|
| `gasUsed_react` | `gasUsed` of the react() tx on Lasna (the triggering one, seen on reactscan) |
| `gasUsed_swap` | `gasUsed` of the callback's swap tx on the destination chain |
| `gasUsed_cb` | gas delivered by the callback proxy (included in the callback tx's `gasUsed`) |

### Cost terms

```
C_gas_A = (baseFee_A + priorityFee_A) × gasUsed_swap × ethPrice_A

C_gas_B = [(baseFee_B + priorityFee_B) × gasUsed_swap + l1DataFee_B] × ethPrice_B

C_reactive_per = max(gasprice_R, basefee_R) × (coeff_R / 1000) × (gasUsed_react + extraGas_R) × reactPrice_R

C_reactive = C_reactive_per × N_react          # N_react ≥ 4, conservatively 5–6

C_callback_per = max(gasprice_dst, basefee_dst) × (coeff_cb / 1000) × (gasUsed_cb + extraGas_cb) × ethPrice_dst

C_callback = C_callback_per × 2               # one per chain

C_bridge_per_tx = (bridgeFee + bridgeGas_src × ethPrice_src + bridgeGas_dst × ethPrice_dst) / N

C_risk = (1 - p_success) / p_success × C_revert_avg + buffer_slippage + buffer_inventory
```

Notes:

- `C_revert_avg`: average gas + Reactive fee already consumed on a single failure/rollback (conservatively one react + one swap gas).
- `buffer_slippage`: extra slippage buffer for the price jump between Reactive trigger and destination-chain inclusion.
- `buffer_inventory`: risk margin for the temporary single-leg exposure under non-atomic execution (can be 0 for the demo).

### Total cost threshold

```
TotalCostThreshold = C_subscription_per_tx
                   + C_gas_A + C_gas_B
                   + C_reactive
                   + C_callback
                   + C_bridge_per_tx
                   + C_risk
                   + Π_min
```

where `Π_min` is the minimum desired net profit and `C_subscription_per_tx` is the amortized subscription fee (can be 0 for the demo).

### Back-solving the minimum spread (bps)

```
minSpreadBps = ⌈ TotalCostThreshold / NotionalValue(Q) × 10000 ⌉ + dexFeeBps_A + dexFeeBps_B
```

where `NotionalValue(Q) = Q × price` (demo initial price=1, NotionalValue=Q) and `dexFeeBps = fee(pips) / 100` (3000 → 30 bps).

## 3. In-contract simplified check (O(1) pure integer)

Reactive stores only `sqrtPriceX96` (Q64.96). Square it to `priceX192`:

```
priceX192 = sqrtPriceX96^2 = price × 2^192

spreadBps = |priceX192_A - priceX192_B| × 10000 / min(priceX192_A, priceX192_B)
```

When `spreadBps >= minSpreadBps` (and the state lock allows) it triggers the callback.

- `minSpreadBps` is set by the off-chain script via `setMinSpreadBps()`, default 0 = trigger on any spread.
- The destination-chain callback uses `amountOutMinimum` to enforce the final slippage floor on the V4 swap.

## 4. Demo simplification assumptions

| Parameter | Simplified value |
|---|---|
| `ethPrice_A`, `ethPrice_B` | fixed (computed in native token; numeraire cancels out) |
| `reactPrice_R` | fixed ratio |
| `p_success` | 0.9 |
| `bridgeFee` | 0 (no bridge) |
| `Q` | 10 tokens (fixed, = `capTrade`) |
| `Π_min` | 0 |
| `C_subscription_per_tx` | 0 |
| `buffer_inventory` | 0 (to make triggering easy to test) |

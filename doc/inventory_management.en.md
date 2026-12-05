> English | [中文](inventory_management.md)

# Inventory management (bilateral inventory & rebalancing)

> Companion doc: [arbitrage_threshold.md](arbitrage_threshold.md) (when to trigger). This doc answers "**how much to buy, how to manage inventory, when to rebalance**".

## 1. Problem

Arbitrage unbalances bilateral inventory: buying token0 on chain A (token1 decreases) and selling token0 on chain B (token0 decreases). If the imbalance accumulates until one side is exhausted, arbitrage halts. Therefore we need: **compute position size + hold the safety line + force rebalancing** to close the loop.

## 2. Two kinds of inventory (distinguish them)

| Name | Meaning | Use |
|---|---|---|
| **Pool depth** `x, y` | tradable depth of the pool | **input** to position sizing |
| **Bilateral inventory** `inventory` | tokens the arbitrageur (callback) holds on each chain | the **managed object** of this doc |

Pool depth (full-range V4, `L` liquidity, `sqrtPriceX96` price square root):

```
x = L × 2^96 / sqrtPriceX96     # token0
y = L × sqrtPriceX96 / 2^96     # token1
```

State variables: `inventory0_A`, `inventory1_A`, `inventory0_B`, `inventory1_B`.

## 3. Position size

Assume chain A is cheap and chain B is expensive: buy token0 on A, sell on B (reverse A/B for the opposite).

**Optimal size** (constant-product AMM, fees ignored):

```
Δy_A = y_A × Δx / (x_A - Δx)      # buy Δx on A, pay token1
Δy_B = y_B × Δx / (x_B + Δx)      # sell Δx on B, receive token1
Π = Δy_B - Δy_A

r = sqrt(k_A / k_B),  k_A = x_A·y_A, k_B = x_B·y_B
Δx* = (x_A - r·x_B) / (1 + r)     # maximizes Π
```

**Actual size** (bounded by the safety line + funding cap):

```
Δx_actual = min(Δx*, Δx_inventory, cap_trade)

avail1_A = inventory1_A - safety1_A
avail0_B = inventory0_B - safety0_B
Δx_inventory = min(avail1_A × x_A / (y_A + avail1_A), avail0_B)
```

## 4. Safety line

One minimum inventory per "chain × token": `safety0_A`, `safety1_A`, `safety0_B`, `safety1_B`.

- As an upper bound on size (§3): as inventory approaches the safety line, `Δx_actual` automatically shrinks toward 0.
- As a rebalance trigger (§5).

## 5. Batched cross-chain rebalancing

**Trigger**: any inventory falls below its safety line.

**Direction**: move the surplus token to the chain that is short (token0 from A→B, token1 from B→A).

**Batch**:

```
batch = max(shortfall × ratio, batch_min)
```

The cost is folded into the threshold's `C_bridge_per_tx` (amortized over N trades).

## 6. Closed loop

```
compute minSpreadBps + Δx_actual → dispatch → Reactive triggers → Callback buys/sells
→ inventory changes → approaching safety line shrinks Δx to 0 → falling below safety line triggers rebalancing → inventory restored → continue
```

## 7. Demo simplifications

| Parameter | Simplified value |
|---|---|
| Optimal size | fixed amount (`cap_trade = 10 tokens`), `Δx*` wired up later |
| Safety line | fixed (`safety = 10 tokens`) |
| Rebalance `ratio` | 1.0 (refill in one shot) |
| `bridgeFee` | 0 |

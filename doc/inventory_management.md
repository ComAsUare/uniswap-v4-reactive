> [English](inventory_management.en.md) | 中文

# inventory 管理（双边库存与再平衡）

> 姊妹篇：[arbitrage_threshold.md](arbitrage_threshold.md)（何时触发）。本文回答「**买多少、库存怎么管、何时再平衡**」。

## 一、问题

套利造成双边库存失衡：链 A 买 token0（token1 减少）、链 B 卖 token0（token0 减少）。失衡累积到某边耗尽，套利停摆。因此需要：**算头寸 + 守安全线 + 强制再平衡**，才能闭环。

## 二、两类库存（区分）

| 名称 | 含义 | 用途 |
|---|---|---|
| **池深度** `x, y` | 池子可交易深度 | 购买量的**输入** |
| **双边库存** `inventory` | 套利者（callback）在各链持有的代币 | 本文**管理对象** |

池深度（全区间 V4，`L` 流动性、`sqrtPriceX96` 价格平方根）：

```
x = L × 2^96 / sqrtPriceX96     # token0
y = L × sqrtPriceX96 / 2^96     # token1
```

状态变量：`inventory0_A`、`inventory1_A`、`inventory0_B`、`inventory1_B`。

## 三、购买量

设链 A 便宜、链 B 贵，买 token0 于 A、卖于 B（反向互换 A/B）。

**最优规模**（常数积 AMM，忽略费率）：

```
Δy_A = y_A × Δx / (x_A - Δx)      # 买 Δx 于 A，付 token1
Δy_B = y_B × Δx / (x_B + Δx)      # 卖 Δx 于 B，收 token1
Π = Δy_B - Δy_A

r = sqrt(k_A / k_B)，k_A = x_A·y_A，k_B = x_B·y_B
Δx* = (x_A - r·x_B) / (1 + r)     # 令 Π 最大
```

**实际购买量**（受安全线 + 资金上限约束）：

```
Δx_actual = min(Δx*, Δx_inventory, cap_trade)

avail1_A = inventory1_A - safety1_A
avail0_B = inventory0_B - safety0_B
Δx_inventory = min(avail1_A × x_A / (y_A + avail1_A), avail0_B)
```

## 四、安全线

每「链 × 代币」一个最小库存：`safety0_A`、`safety1_A`、`safety0_B`、`safety1_B`。

- 作为购买量上限（§三）：库存逼近安全线时，`Δx_actual` 自动趋 0。
- 作为再平衡触发器（§五）。

## 五、按批次跨链再平衡

**触发**：任一库存跌破安全线。

**方向**：把多的代币搬到缺的链（token0 从 A→B，token1 从 B→A）。

**批次**：

```
batch = max(缺口 × ratio, batch_min)
```

成本计入阈值的 `C_bridge_per_tx`（每 N 笔均摊）。

## 六、闭环

```
算 minSpreadBps + Δx_actual → 下发 → Reactive 触发 → Callback 买卖
→ 库存变化 → 逼近安全线 Δx 趋 0 → 跌破安全线触发再平衡 → 库存恢复 → 继续
```

## 七、demo 简化

| 参数 | 简化值 |
|---|---|
| 最优规模 | 固定量（`cap_trade = 10 枚 token`），`Δx*` 后续接入 |
| 安全线 | 固定（`safety = 10 枚 token`） |
| 再平衡 `ratio` | 1.0（一次回满） |
| `bridgeFee` | 0 |

> [English](single_leg_recovery.en.md) | 中文

# 单边成交恢复与链路测时

> 姊妹篇：[idempotency.md](idempotency.md)（防重复触发）、[inventory_management.md](inventory_management.md)（库存）。本文回答两个问题：**一条腿成功、另一条腿 revert 怎么办**，以及**怎么测整条链路的各段耗时**。

## 一、问题：跨链套利非原子

Reactive 同时触发两条腿（链 A 买、链 B 卖），但两条腿在不同链上、非原子执行。可能一条成功、另一条 revert（滑点、抢跑、OOG、库存不足）。结果：套利者持仓失衡（例如 A 买了 token0，B 却没卖出）。

## 二、单边成交处理

分四步：**滑点保护 → 记录 → 超时判定 → 自动恢复**。

### 1. 滑点保护

Reactive 根据最后观察到的 `sqrtPriceX96` + `liquidity` 算出预期输出，再按滑点容忍折扣出 `minOut`，随回调传给 callback：

```
expectedOut = 全区间池预期输出（含 0.3% 手续费）
minOut      = expectedOut × (10000 - slippageBps) / 10000
```

- `slippageBps`：初始成交容忍（默认 100 = 1%）。
- `retrySlippageBps`：重试/反向复原的**放宽**容忍（默认 500 = 5%）。
- callback 的 `execute` 里 `require(amountOut >= minOut)` 兜底，价格被抢跑就会 revert。

### 2. 记录：`PartialExecuted` 状态

`OrderExecuted` 到达时，若只有一条腿确认，订单状态从 `Active` 置为 `PartialExecuted`（单边成交）。两条腿都确认才置 `Executed`。

### 3. 超时判定

`legTimeout`（秒）内另一条腿未确认，判定单边失败。超时检查 `_checkPartialTimeout()` 在每次 `react()` 末尾**惰性执行**（见 §四「惰性超时」的说明）。

### 4. 自动恢复（三阶段超时）

```
Active ──腿A确认──▶ PartialExecuted ──腿B确认──▶ Executed
                     │
                     │ 阶段0 超时
                     ▼
                重试失败腿（原方向，放宽滑点 retrySlippageBps）
                     │
                     │ 阶段1 超时（重试也失败）
                     ▼
                反向复原已成交腿（反方向，卖回 amountOut）
                     │
                     │ 反向回执 → 复原完成
                     │ 阶段2 超时（反向也失败）→ 放弃
```

反向回执通过**方向**识别：反向腿的 `isBuy` 与原腿相反，reactive 据此判断「这是复原回执，不是原腿成交」。

### 关键状态变量（Reactive 端）

| 变量 | 含义 |
|---|---|
| `slippageBps` / `retrySlippageBps` | 初始 / 放宽滑点容忍 |
| `legTimeout` | 单边确认后的超时（秒），`0` = 不启用 |
| `partialActive` / `partialOrderId` | 是否有在途单边 + 订单 id |
| `partialLegIsA` | 已确认的腿（true=A，false=B） |
| `recoveryStage` | 0=单边待另一腿 1=已重试 2=已反向复原 |
| `partialAmountOut` | 已确认腿的 `amountOut`（反向卖回的量） |
| `legAExecuted[orderId]` / `legBExecuted[orderId]` | 每条腿是否已确认 |

### 方向推导

订单建单时记录了两链价格，`_aIsBuy = chainASqrtPriceX96 < chainBSqrtPriceX96`（A 便宜 → A 买）。重试用**原方向**，反向复原用**反方向**，回执识别用「方向是否与原腿相反」。

## 三、链路测时

reactive 侧统一用 **Lasna 的 `block.timestamp`** 记录各节点（跨链时钟有偏差，所以以 reactive 侧为准）：

| 时间戳 | 含义 |
|---|---|
| `lastChainATimestamp` | 观察到链 A 的 `Swap` |
| `lastChainBTimestamp` | 观察到链 B 的 `Swap`（触发点） |
| `lastTriggeredAt` | 建单（触发）时间 |
| `lastOrderExecutedAtA` | 收到链 A 的 `OrderExecuted` |
| `lastOrderExecutedAtB` | 收到链 B 的 `OrderExecuted` |

各段延迟：

```
两链价格到达差  = lastChainBTimestamp - lastChainATimestamp
A 腿执行+回执   = lastOrderExecutedAtA - lastTriggeredAt
B 腿执行+回执   = lastOrderExecutedAtB - lastTriggeredAt
双腿回执差     = lastOrderExecutedAtB - lastOrderExecutedAtA
```

> callback 侧的 `lastExecutedAt` 是**目标链**时钟，与 Lasna 时钟有偏差，仅作参考。

## 四、惰性超时（为什么不是定时器）

Reactive 网络的 `react()` 是**事件驱动**的：只有订阅的事件到达时才会被调用，系统没有「N 秒后唤醒」的定时器 API。所以超时检查只能**挂在每次 react() 末尾**，等任意新事件（Swap / OrderExecuted）到达时顺带检查一遍。

- 这不是「简化」，是 Reactive 网络的固有约束。
- 只要链上有活动（价格变化、回调回执），检查就会持续发生；真正冷场（无任何事件）时超时才会推迟，但那种情况也没有新套利信号需要处理。
- 想要更及时，可额外订阅一条链的区块事件当「心跳」，但每个区块都触发 react() 会持续消耗 lREACT，demo 不划算。

## 五、测试覆盖

| 用例 | 覆盖 |
|---|---|
| `test_min_out_nonzero` | 滑点：minOut > 0 且 < 输入量 |
| `test_partial_executed_status` | 单腿 → `PartialExecuted` + 状态变量记录 |
| `test_partial_both_legs_executed` | 双腿 → `Executed` |
| `test_partial_timeout_retry_then_reverse` | 超时 → 重试 → 反向 → 反向回执复原 |
| `test_latency_timestamps` | `lastOrderExecutedAtA/B` 记录 |

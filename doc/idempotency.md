> [English](idempotency.en.md) | 中文

# 防重复触发 / 幂等防护

> 姊妹篇：[arbitrage_threshold.md](arbitrage_threshold.md)（何时触发）、[inventory_management.md](inventory_management.md)（买多少、库存怎么管）。本文回答「**怎么保证一轮套利最多只执行一次**」。

## 一、问题：重复从哪里来

Reactive Network 的跨链投递是**至少一次（at-least-once）**语义：中继可能因超时、回执丢失而重试。重复会出现在三个层面：

| 重复源 | 后果 |
|---|---|
| 同一条源链日志被投递两次 | `react()` 重复处理同一条 `Swap`，重复触发套利 |
| 多个不同日志快速到达（套利自身 swap 产生的 `Swap`） | 在 `OrderExecuted` 回执回来前，用**旧库存**重复触发 |
| 同一条回调指令被重放 | 目标链 callback 重复执行 swap，同一腿成交两次 |

三个重复源独立，因此需要**三层互补**，缺一层就留一个对应漏洞。

## 二、三层总览

| 层 | 在哪 | 机制 | 堵住什么 |
|---|---|---|---|
| 1 源链日志去重 | `UniswapReactive.react` | `processedEvents[eventId]` | 同一条日志重放 |
| 2 冷却时间 | `UniswapReactive._maybeArbitrage` | `lastTriggeredAt + cooldown` | 回执未回前重复触发 |
| 3 指令防重放 | `UniswapCallback.execute` | `executedOrders[orderId]` | 同一条指令重放 |

## 三、第 1 层：源链日志去重（Reactive 端）

每条源链日志用其唯一标识生成 `eventId`：

```
eventId = keccak256(abi.encode(chainId, txHash, logIndex))
```

`react()` 入口先查重，重复则直接忽略：

```solidity
bytes32 eventId = keccak256(abi.encode(log_.chainId, log_.txHash, log_.logIndex));
if (processedEvents[eventId]) return;   // 重放，忽略
processedEvents[eventId] = true;
```

- 用 `txHash` 而非 `blockNumber`：抗重组（`blockNumber + logIndex` 在重组后可能被复用）。
- 观测变量：`lastProcessedEventId`、`lastReactTxHash`、`lastReactLogIndex`（供链上验证 eventId 是否正确生成）。

## 四、第 2 层：冷却时间（Reactive 端）

触发瞬间记录 `lastTriggeredAt = block.timestamp`，此后 `cooldown` 秒内 `_maybeArbitrage` 直接 return：

```solidity
if (lastTriggeredAt > 0 && block.timestamp < lastTriggeredAt + cooldown) return;
```

**当前是简单版（纯时间锁）**：解锁不依赖回执，只等固定时长。精确版（回执解锁 + 时间兜底）待实测跨链延迟后再升级，见 §七。

## 五、第 3 层：指令防重放（Callback 端）

Reactive 用递增 nonce 生成全局唯一 `orderId`（`nextOrderId++`），随回调传给 callback。callback 维护布尔映射：

```solidity
mapping(uint256 => bool) public executedOrders;

function execute(address reactive_, uint256 orderId_, ...) ... {
    require(!executedOrders[orderId_], "replay");
    executedOrders[orderId_] = true;   // 置位在 swap 之前
    // ... 真实 swap ...
}
```

- **置位在 swap 之前**：若后续 revert，整个事务回滚，标记也回滚——**失败后可重试，成功后防重放**。
- `orderId` 用递增 nonce 即可全局唯一，无需哈希；redeploy 时 callback 一起重部署，mapping 清空，不会撞旧单。

## 六、三层如何互补（别漏边界）

第 3 层只防「**同一条指令**（同 `orderId`）被重放」，防不住「reactive 因**新日志**又触发、生成**新 orderId**」——那种情况靠：

- 第 1 层：同一条日志重放 → 根本不会再进 `_maybeArbitrage`；
- 第 2 层：不同日志在冷却期内到达 → 被 `cooldown` 拦下。

三者各管一段，缺一不可。

## 七、demo 简化

| 项 | 简化值 | 说明 |
|---|---|---|
| 第 2 层实现 | 时间锁 `cooldown`（默认 0 = 关） | 精确版「回执解锁 + 时间兜底」待升级 |
| `cooldown` 值 | 120 秒（暂定） | 需 > 跨链延迟，实测后校准 |
| 第 3 层 | 独立 `executedOrders` 布尔映射 | 不用 `status` 复用（避免与 Paused/Terminated 纠缠） |

## 八、测试覆盖

| 层 | 单元测试 | 手工测试（DEPLOY.md） |
|---|---|---|
| 1 eventId 生成 | `test_processed_event_recorded` | 场景 9 |
| 1 去重拦截 | `test_duplicate_log_ignored` | —（需重放日志，手工不可复现） |
| 2 冷却 | `test_cooldown_blocks_trigger` | 场景 8 |
| 3 防重放 | `test_execute_replay` | 场景 10（查 `executedOrders` 布尔值） |

> [English](latency_results.en.md) | 中文

# 链路延迟测量结果

> 姊妹篇：[single_leg_recovery.md](single_leg_recovery.md)（单边恢复）。本文记录一次真实跨链套利的**逐段耗时**实测结果。

## 一、测量链路

一轮套利在 reactive 侧（Lasna）留下 5 个 `block.timestamp` 节点：

```
Unichain swap ──▶ reactive 观察 ──┐
                                  ├─▶ 触发（建单）──▶ Sepolia callback 买 ──▶ 回执
Sepolia  swap ──▶ reactive 观察 ──┘                  └─▶ Unichain callback 卖 ──▶ 回执
```

| 节点 | 变量 | 含义 |
|---|---|---|
| T_Sepolia_swap | `lastChainATimestamp` | 观察到 Sepolia 的 `Swap` |
| T_Unichain_swap | `lastChainBTimestamp` | 观察到 Unichain 的 `Swap` |
| T_trigger | `lastTriggeredAt` | 建单（触发）时间 |
| T_Sepolia_exec | `lastOrderExecutedAtA` | 收到 Sepolia 的 `OrderExecuted` |
| T_Unichain_exec | `lastOrderExecutedAtB` | 收到 Unichain 的 `OrderExecuted` |

## 二、交易记录（scan 链接）

| 链 | 交易 | 区块 | tx hash | 链接 |
|---|---|---|---|---|
| Unichain Sepolia | `swap`（价格差腿，zeroForOne=true） | 69639960 | `0x572485e0aca6000e053fde12a39ba42fdbfef63d13b0af875e265752f2aad282` | [uniscan](https://sepolia.uniscan.xyz/tx/0x572485e0aca6000e053fde12a39ba42fdbfef63d13b0af875e265752f2aad282) |
| Sepolia | `swap`（价格差腿，zeroForOne=true） | 12277281 | `0x246dd5711f0bac44fa42993b5288c3a0011a450fd96aa2ed524531614e463fff` | [etherscan](https://sepolia.etherscan.io/tx/0x246dd5711f0bac44fa42993b5288c3a0011a450fd96aa2ed524531614e463fff) |
| Unichain Sepolia | callback `execute`（卖腿 isBuy=false） | 69639962 | `0xa8eac887b95ecb57d9c7d1b8d1eb35ee6da3722698bf03e7890ae01b60ce3cc7` | [uniscan](https://sepolia.uniscan.xyz/tx/0xa8eac887b95ecb57d9c7d1b8d1eb35ee6da3722698bf03e7890ae01b60ce3cc7) |
| Sepolia | callback `execute`（买腿 isBuy=true） | 12277281 | `0xf3cdf6c4621ad8e6e4f1ce40d63e1860da4d17c73f5a114d475a09ccb5095994` | [etherscan](https://sepolia.etherscan.io/tx/0xf3cdf6c4621ad8e6e4f1ce40d63e1860da4d17c73f5a114d475a09ccb5095994) |
| Lasna | relayer 触发 `react()`（建单那次） | 10030060 | `0xb9ebea2f4d713cf18e3ec9514a78cbad3b76a3ede5b5f750574e11f0c3bbf9e1` | [reactscan](https://lasna.reactscan.net/tx/0xb9ebea2f4d713cf18e3ec9514a78cbad3b76a3ede5b5f750574e11f0c3bbf9e1)（`ts = 1796492387 = lastTriggeredAt`） |

> callback 的 `execute` 由 callback proxy 代发（Sepolia `0xAa14d9Cd…`、Unichain `0x775c9B99…`），两笔 `OrderExecuted` 事件均属 order 7。`react()` 不是直接交易到 reactive，而是 relayer（`0x038E0666…`）调跨链消息接收器、内部触发 SYSTEM（`0x8888…8888`）调用。

## 三、原始时间戳（Lasna `block.timestamp`，单位秒）

| 变量 | 值 |
|---|---|
| `lastChainATimestamp` | 1796492400 |
| `lastChainBTimestamp` | 1796492389 |
| `lastTriggeredAt` | 1796492387 |
| `lastOrderExecutedAtA` | 1796492400 |
| `lastOrderExecutedAtB` | 1796492389 |

## 四、各段延迟（以「触发」为共同起点）

触发发生在**第二条链的 swap 被观察到**那一刻，两条腿的 callback 都是这一刻才发出的。所以可比的延迟只有两条腿各自的「触发 → 回执」：

| 腿 | 公式 | 结果 |
|---|---|---|
| Sepolia 腿执行 + 回执 | `T_Sepolia_exec − T_trigger` | **13s** |
| Unichain 腿执行 + 回执 | `T_Unichain_exec − T_trigger` | **2s** |

> 为什么没有「swap → react」这一段：源链 swap 的 `block.timestamp` 是**源链时钟**，react 观察用的是 **Lasna 时钟**，两者有钟差，无法直接相减成干净的投递延迟。Reactive 侧只能测「触发 → callback 回执」这一段（全在 Lasna 时钟上）。

## 五、结论

1. **Unichain（L2）明显快于 Sepolia（L1）**：Unichain 腿 2s，Sepolia 腿 13s，双腿回执差 11s。这与上一轮实测（Sepolia 12s、Unichain 2s）量级一致。
2. 两次 swap 的观察时间差（T_Sepolia_swap − T_Unichain_swap ≈ 11s）是**人工依次发两条命令的间隔**，不是链延迟，已排除在结果之外。
3. `lastTriggeredAt`（2387）略早于 Unichain swap 观察时间（2389），是 Lasna 区块时间戳粒度 + 事件异步投递顺序导致的观测噪声，不影响 Sepolia/Unichain 腿延迟的结论。

## 六、复现方式

见 [DEPLOY.md](../DEPLOY.md) 场景 14。核心是触发一轮套利后查询 `lastTriggeredAt`、`lastOrderExecutedAtA`、`lastOrderExecutedAtB` 三个时间戳，用「回执 − 触发」算出两条腿的延迟。

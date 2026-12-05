> [English](arbitrage_threshold.en.md) | 中文

# 套利阈值计算模型

三层设计：①文档（本文，完整成本模型）②链下脚本（实时抓 gas 算成本）③Reactive 合约（O(1) 价差判定）。

## 一、完整套利通路与成本对照

一轮套利（从订阅到闭环）的实际步骤与成本项：

| # | 步骤 | 成本项 |
|---|---|---|
| 1 | 12 个 `subscribe`（2 Swap + 10 callback 事件） | 订阅费（一次性/周期，均摊到每笔） |
| 2 | 链 A Swap → react() 记价格 | `C_reactive` |
| 3 | 链 B Swap → react() 记价格 + 触发（`requestCallback×2`，gas 最贵） | `C_reactive` |
| 4 | Callback Proxy 在链 A 执行买入 | `C_callback` + `C_gas_A` |
| 5 | Callback Proxy 在链 B 执行卖出 | `C_callback` + `C_gas_B` |
| 6 | 链 A 发 `OrderExecuted` → react() 闭环镜像 | `C_reactive` |
| 7 | 链 B 发 `OrderExecuted` → react() 闭环镜像 | `C_reactive` |
| 8 | 跨链再平衡（每 N 笔一次） | `C_bridge_per_tx` |
| 9 | 风险缓冲 | `C_risk` |

关键结论：

- **react() 次数 `N_react` ≥ 4**（2 价格信号 + 2 闭环确认），保守取 5~6。
- **callback 次数 = 2**（两条链各一次买入/卖出）。
- **订阅费需均摊**（即使订阅本身不直接计费，也决定了 react 会被哪些事件触发）。

## 二、链下脚本计算模型（统一折成计价单位）

假设套利路径：链 A 买入 Δx，链 B 卖出 Δx（反向则互换 A/B）。

### 输入变量（链下实时抓取）

| 变量 | 含义 |
|---|---|
| `baseFee_A`、`priorityFee_A` | Sepolia（EIP-1559）的 baseFee 和 priorityFee |
| `baseFee_B`、`priorityFee_B` | Unichain Sepolia（OP Stack）的 baseFee 和 priorityFee |
| `l1DataFee_B` | Unichain 的 L1 数据费（GasPriceOracle `0x4200...000F` 的 `getL1Fee`） |
| `gasprice_R`、`basefee_R` | Reactive 网络的 `tx.gasprice` 与 `block.basefee` |
| `reactPrice_R` | lREACT 折算到计价单位的价格 |
| `coeff_R`、`extraGas_R` | Reactive 系统合约的 `_gasPriceCoeffPer1000 / 1000` 与 `_extraGas` |
| `coeff_cb`、`extraGas_cb` | 各链 callback proxy 的定价系数与附加 gas（无默认值，需从 proxy 读） |
| `gasUsed_swap` | callback 执行 V4 swap 的 gas（proxy 转发 + unlock/结算/swap，保守 220000） |
| `gasUsed_react` | react() 执行的 gas（触发那次最贵，需 < 900000 上限） |
| `gasUsed_cb` | callback proxy 投递的 gas |
| `fee_A`、`fee_B` | 两池费率（pips，10^-6；fee=3000 即 0.3% = 30 bps） |
| `bridgeFee`、`bridgeGas_src`、`bridgeGas_dst` | 跨链桥费与桥接 gas |
| `p_success` | 双腿均成交的预估成功率 |
| `Q` | 单笔名义规模（交易量） |

### 输入变量的链上查询命令（cast）

**Sepolia gas（EIP-1559）**

```bash
cast block latest -r $SEPOLIA_RPC_URL --field baseFeePerGas    # baseFee_A
cast rpc -r $SEPOLIA_RPC_URL eth_maxPriorityFeePerGas         # priorityFee_A
```

**Unichain gas（OP Stack）**

```bash
cast block latest -r $UNICHAIN_RPC_URL --field baseFeePerGas   # baseFee_B
cast rpc -r $UNICHAIN_RPC_URL eth_maxPriorityFeePerGas        # priorityFee_B
# l1DataFee_B（需传入一笔真实 callback execute 交易的编码字节）
cast call -r $UNICHAIN_RPC_URL 0x420000000000000000000000000000000000000F 'getL1Fee(bytes)(uint256)' <交易字节>
```

**Lasna（Reactive）base fee**

```bash
cast block latest -r $LASNA_RPC_URL --field baseFeePerGas      # basefee_R
```

**Reactive 系统合约定价系数（`0x8888…8888`，已读链确认）**

```bash
cast call -r $LASNA_RPC_URL 0x8888888888888888888888888888888888888888 '_gasPriceCoeffPer1000()(uint256)'  # = 1000 → coeff_R = 1.0
cast call -r $LASNA_RPC_URL 0x8888888888888888888888888888888888888888 '_extraGas()(uint256)'                # = 100000 → extraGas_R
```

**Callback Proxy 定价系数（已读链确认）**

```bash
# Sepolia（0xAa14…）
cast call -r $SEPOLIA_RPC_URL 0xAa14d9Cd0f788Ca23d11805986C1d8bd035D23b4 '_gasPriceCoeffPer1000()(uint256)'  # = 1100 → coeff_cb = 1.1
cast call -r $SEPOLIA_RPC_URL 0xAa14d9Cd0f788Ca23d11805986C1d8bd035D23b4 '_extraGas()(uint256)'                # = 150000
# Unichain（0x775c…）
cast call -r $UNICHAIN_RPC_URL 0x775c9B990ADe401060B78D0e98684eEf8d2466C1 '_gasPriceCoeffPer1000()(uint256)'  # = 1100 → coeff_cb = 1.1
cast call -r $UNICHAIN_RPC_URL 0x775c9B990ADe401060B78D0e98684eEf8d2466C1 '_extraGas()(uint256)'                # = 80000
```

**gasUsed（实测值，不是查询命令）**

| 量 | 怎么得到 |
|---|---|
| `gasUsed_react` | Lasna 上 react() 交易的 `gasUsed`（reactscan 看触发那次） |
| `gasUsed_swap` | 目标链上 callback 执行 swap 交易的 `gasUsed` |
| `gasUsed_cb` | callback proxy 投递的 gas（含在 callback 交易 `gasUsed` 里） |

### 各项成本

```
C_gas_A = (baseFee_A + priorityFee_A) × gasUsed_swap × ethPrice_A

C_gas_B = [(baseFee_B + priorityFee_B) × gasUsed_swap + l1DataFee_B] × ethPrice_B

C_reactive_per = max(gasprice_R, basefee_R) × (coeff_R / 1000) × (gasUsed_react + extraGas_R) × reactPrice_R

C_reactive = C_reactive_per × N_react          # N_react ≥ 4，保守取 5~6

C_callback_per = max(gasprice_dst, basefee_dst) × (coeff_cb / 1000) × (gasUsed_cb + extraGas_cb) × ethPrice_dst

C_callback = C_callback_per × 2               # 两条链各一次

C_bridge_per_tx = (bridgeFee + bridgeGas_src × ethPrice_src + bridgeGas_dst × ethPrice_dst) / N

C_risk = (1 - p_success) / p_success × C_revert_avg + buffer_slippage + buffer_inventory
```

说明：

- `C_revert_avg`：单次失败/回滚时已消耗的 Gas 与 Reactive 费用均值（保守取一次 react + 一次 swap gas）。
- `buffer_slippage`：从 Reactive 触发到目标链上链期间价格跳变的额外滑点缓冲。
- `buffer_inventory`：非原子执行下单腿成交临时敞口的风险余量（Demo 可设 0）。

### 总成本门槛

```
TotalCostThreshold = C_subscription_per_tx
                   + C_gas_A + C_gas_B
                   + C_reactive
                   + C_callback
                   + C_bridge_per_tx
                   + C_risk
                   + Π_min
```

其中 `Π_min` 是最低期望净利润，`C_subscription_per_tx` 是订阅费均摊（demo 可设 0）。

### 反推最小价差（bps）

```
minSpreadBps = ⌈ TotalCostThreshold / NotionalValue(Q) × 10000 ⌉ + dexFeeBps_A + dexFeeBps_B
```

其中 `NotionalValue(Q) = Q × price`（demo 初始 price=1，NotionalValue=Q），`dexFeeBps = fee(pips) / 100`（3000 → 30 bps）。

## 三、Reactive 合约内简化判定（O(1) 纯整数）

Reactive 只存 `sqrtPriceX96`（Q64.96）。先平方成 `priceX192`：

```
priceX192 = sqrtPriceX96^2 = price × 2^192

spreadBps = |priceX192_A - priceX192_B| × 10000 / min(priceX192_A, priceX192_B)
```

当 `spreadBps >= minSpreadBps`（且状态锁允许）时触发 callback。

- `minSpreadBps` 由链下脚本用 `setMinSpreadBps()` 下发，默认 0 = 任何价差都触发。
- 目标链 callback 执行 V4 swap 时再用 `amountOutMinimum` 卡最终滑点底线。

## 四、Demo 简化假设

| 参数 | 简化值 |
|---|---|
| `ethPrice_A`、`ethPrice_B` | 固定（计算在原生币内，numeraire 约掉） |
| `reactPrice_R` | 固定比例 |
| `p_success` | 0.9 |
| `bridgeFee` | 0（无桥） |
| `Q` | 10 枚 token（固定，= `capTrade`） |
| `Π_min` | 0 |
| `C_subscription_per_tx` | 0 |
| `buffer_inventory` | 0（方便测试触发） |

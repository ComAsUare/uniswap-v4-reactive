# 部署步骤：Uniswap V4 双链套利

两条链（Sepolia / Unichain Sepolia）各建一套 token + V4 池 + 回调；Lasna 上的 Reactive 同时监听两条链的 `Swap` 价格与回调状态，出现价差时建单并触发两条链分别买入/卖出。callback 做真实 V4 swap，Reactive 按价差阈值 + 安全线 + 购买量决策并镜像双边库存。

## 拓扑

| 链 | 合约 | 干什么 |
|---|---|---|
| Sepolia (11155111) | `DemoPool` + PoolManager + `UniswapCallback` | 建池加流动性；swap 制造价差；callback 真实买入/卖出 |
| Unichain Sepolia (1301) | `DemoPool` + PoolManager + `UniswapCallback` | 同上 |
| Lasna | `UniswapReactive` | 监听两链 Swap、价差阈值触发、镜像订单状态与双边库存 |

## 前置条件

1. 测试专用钱包（同一私钥在三链都有余额）。
2. 三链余额：Sepolia ETH、Unichain ETH、Lasna lREACT（`REACTIVE_FUND=2 lREACT`）。

3. 配置 `.env`：

```bash
cp .env.example .env   # 填 PRIVATE_KEY
set -a; source .env; set +a
```

## 部署步骤

脚本分两类：**按链执行**的（①-③、⑤、⑦，每次只操作一条链，用 `CHAIN=SEPOLIA` / `CHAIN=UNICHAIN` 区分，两条链各跑一遍）；**跨链配置**的（④⑥⑧⑨，在 Lasna 上一次性配置两条链）。顺序：两条链各跑 ①-③，再 ④-⑥，再喂库存/设参数，最后 ⑦ 制造价差。

### ① 两条链：建 DemoPool

```bash
CHAIN=SEPOLIA  forge script script/DeployUniswap.s.sol:DeployPool --rpc-url $SEPOLIA_RPC_URL  --private-key $PRIVATE_KEY --broadcast --gas-estimate-multiplier 800
CHAIN=UNICHAIN forge script script/DeployUniswap.s.sol:DeployPool --rpc-url $UNICHAIN_RPC_URL --private-key $PRIVATE_KEY --broadcast
```

分别把输出 `POOL_ADDR` / `POOL_ID` 填回 `SEPOLIA_POOL_ADDR` / `SEPOLIA_POOL_ID` 和 `UNICHAIN_POOL_ADDR` / `UNICHAIN_POOL_ID`，重新 source。

### ② 两条链：初始化池子（初始价格=1）

```bash
CHAIN=SEPOLIA  forge script script/DeployUniswap.s.sol:InitPool --rpc-url $SEPOLIA_RPC_URL  --private-key $PRIVATE_KEY --broadcast --gas-estimate-multiplier 800
CHAIN=UNICHAIN forge script script/DeployUniswap.s.sol:InitPool --rpc-url $UNICHAIN_RPC_URL --private-key $PRIVATE_KEY --broadcast
```

> 报 `0x7983c051`（PoolAlreadyInitialized）= 已初始化过，跳过。

### ③ 两条链：全区间加流动性

```bash
CHAIN=SEPOLIA  forge script script/DeployUniswap.s.sol:AddLiquidity --rpc-url $SEPOLIA_RPC_URL  --private-key $PRIVATE_KEY --broadcast --gas-estimate-multiplier 800
CHAIN=UNICHAIN forge script script/DeployUniswap.s.sol:AddLiquidity --rpc-url $UNICHAIN_RPC_URL --private-key $PRIVATE_KEY --broadcast
```

> ⚠️ `AddLiquidity` 是**累加**的：在同一个池子上反复跑会不断叠加流动性（L 只增不减），把 ⑩ 制造出的价差压小到阈值以下。要复位到 `LIQUIDITY=1e22` 请重新走 ①-③，不要对旧池重复跑 ③。

### ④ Lasna：部署 Reactive

```bash
forge script script/DeployUniswap.s.sol:DeployReactive --rpc-url $LASNA_RPC_URL --private-key $PRIVATE_KEY --broadcast
# → REACTIVE_ADDR 填回 .env，重新 source
```

### ⑤ 两条链：部署回调（带池配置）

```bash
CHAIN=SEPOLIA  forge script script/DeployUniswap.s.sol:DeployCallback --rpc-url $SEPOLIA_RPC_URL  --private-key $PRIVATE_KEY --broadcast --gas-estimate-multiplier 800
CHAIN=UNICHAIN forge script script/DeployUniswap.s.sol:DeployCallback --rpc-url $UNICHAIN_RPC_URL --private-key $PRIVATE_KEY --broadcast
# → 分别填回 SEPOLIA_CALLBACK_ADDR / UNICHAIN_CALLBACK_ADDR
```

> ⚠️ 重新部署 reactive 后必须重新部署 callback（callback 的 `_CALLBACK_SENDER` 是写死的 reactive 地址）。

### ⑥ Lasna：绑定两条链回调

```bash
forge script script/DeployUniswap.s.sol:SetCallback --rpc-url $LASNA_RPC_URL --private-key $PRIVATE_KEY --broadcast
```

### ⑦ 两条链：给 callback 喂库存（DemoPool 提现）

DemoPool 持有 token，用 `withdraw` 转给 callback（callback 用这些 token 做真实 swap）。

> 单位：DemoToken 是 18 位小数的 ERC20，`1 枚 = 1e18 wei`。下面命令参数都是 wei 值（`100000000000000000000` = 100 枚）。

```bash
# Sepolia：给 callback 转 token0/token1（各 100 枚 token）
cast send -r $SEPOLIA_RPC_URL $SEPOLIA_POOL_ADDR 'withdraw(address,uint256,uint256)' $SEPOLIA_CALLBACK_ADDR 100000000000000000000 100000000000000000000 --private-key $PRIVATE_KEY

# Unichain：同上
cast send -r $UNICHAIN_RPC_URL $UNICHAIN_POOL_ADDR 'withdraw(address,uint256,uint256)' $UNICHAIN_CALLBACK_ADDR 100000000000000000000 100000000000000000000 --private-key $PRIVATE_KEY
```

**验证喂库存成功（callback 真实余额，必须和 ⑧ 的镜像一致，否则 A 腿会 `insufficient inventory` 静默失败）**

```bash
# Sepolia：token 地址从池子读，callback 余额应各 = 100000000000000000000（100 枚）
T0=$(cast call -r $SEPOLIA_RPC_URL $SEPOLIA_POOL_ADDR 'token0()(address)')
T1=$(cast call -r $SEPOLIA_RPC_URL $SEPOLIA_POOL_ADDR 'token1()(address)')
cast call -r $SEPOLIA_RPC_URL $T0 'balanceOf(address)(uint256)' $SEPOLIA_CALLBACK_ADDR
cast call -r $SEPOLIA_RPC_URL $T1 'balanceOf(address)(uint256)' $SEPOLIA_CALLBACK_ADDR

# Unichain：同上
T0=$(cast call -r $UNICHAIN_RPC_URL $UNICHAIN_POOL_ADDR 'token0()(address)')
T1=$(cast call -r $UNICHAIN_RPC_URL $UNICHAIN_POOL_ADDR 'token1()(address)')
cast call -r $UNICHAIN_RPC_URL $T0 'balanceOf(address)(uint256)' $UNICHAIN_CALLBACK_ADDR
cast call -r $UNICHAIN_RPC_URL $T1 'balanceOf(address)(uint256)' $UNICHAIN_CALLBACK_ADDR
```

### ⑧ Lasna：设置库存镜像 + 购买量 + 安全线

```bash
# 库存镜像：与 callback 实际持仓一致（各 100 枚 token）
cast send -r $LASNA_RPC_URL $REACTIVE_ADDR 'setInventory(uint256,uint256,uint256,uint256)' 100000000000000000000 100000000000000000000 100000000000000000000 100000000000000000000 --private-key $PRIVATE_KEY

# 购买量（demo 固定）
cast send -r $LASNA_RPC_URL $REACTIVE_ADDR 'setCapTrade(uint256)' 10000000000000000000 --private-key $PRIVATE_KEY   # 10 枚 token

# 安全线（每条链每代币最小库存）
cast send -r $LASNA_RPC_URL $REACTIVE_ADDR 'setSafetyLine(uint256)' 10000000000000000000 --private-key $PRIVATE_KEY   # 10 枚 token
```

### ⑨ Lasna：链下脚本算价差阈值并下发

```bash
python3 offchain/arbitrage_threshold.py          # 看计算结果（minSpreadBps）
python3 offchain/arbitrage_threshold.py --send   # 下发 setMinSpreadBps
```

### ⑩ 两条链各 swap 一次，制造价差

```bash
CHAIN=UNICHAIN AMOUNT_SPECIFIED=-10000000000000000000 \
  forge script script/DeployUniswap.s.sol:Swap --rpc-url $UNICHAIN_RPC_URL --private-key $PRIVATE_KEY --broadcast

CHAIN=SEPOLIA AMOUNT_SPECIFIED=-200000000000000000000 \
  forge script script/DeployUniswap.s.sol:Swap --rpc-url $SEPOLIA_RPC_URL --private-key $PRIVATE_KEY --broadcast --gas-estimate-multiplier 800
```

> 第二次 swap 到达时两条链价格都已记录，若价差 ≥ 阈值即触发。

## 测试场景（等 10–60 秒后查）

### 1. 链下算阈值 + 下发

```bash
python3 offchain/arbitrage_threshold.py            # 输出 TotalCostThreshold / minSpreadBps
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'minSpreadBps()(uint256)'   # 合约里的值，应等于脚本结果
```

### 2. 价差低于 / 到达阈值

```bash
# 当前价差
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'spreadBps()(uint256)'
# 低于阈值 → 不触发（nextOrderId 不变）
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'nextOrderId()(uint256)'
# 到达阈值 → 触发（nextOrderId 增加），用不同量 swap 制造更大价差
```

### 3. 购买量 + 安全线查询

```bash
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'capTrade()(uint256)'
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'safetyLine()(uint256)'
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'inventory0_A()(uint256)'
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'inventory1_A()(uint256)'
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'inventory0_B()(uint256)'
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'inventory1_B()(uint256)'
```

> demo 购买量 = 固定 `capTrade`；文档里的最优规模 `Δx*`（sqrt 公式）后续接入。

### 4. 是否按购买量执行

```bash
cast call -r $SEPOLIA_RPC_URL  $SEPOLIA_CALLBACK_ADDR  'lastAmountIn()(uint256)'
cast call -r $SEPOLIA_RPC_URL  $SEPOLIA_CALLBACK_ADDR  'lastAmountOut()(uint256)'
cast call -r $UNICHAIN_RPC_URL $UNICHAIN_CALLBACK_ADDR 'lastAmountIn()(uint256)'
cast call -r $UNICHAIN_RPC_URL $UNICHAIN_CALLBACK_ADDR 'lastAmountOut()(uint256)'
```

> `lastAmountIn` 应 ≈ `capTrade`（价格≈1，输入≈购买量）。

### 5. 安全线触及 → 再平衡标志

```bash
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'rebalanceNeeded()(bool)'   # true = 某边库存跌破安全线
```

> true 时 operator 跨链调拨（Demo 手动）后，重新 `setInventory` 重置标志并回补库存。

### 6. order status 切换

```bash
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'nextOrderId()(uint256)'
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'tradeOrders(uint256)(uint256,uint8,uint256,uint256,uint256,uint256,uint256,uint256)' 0
# 第 2 个值 status：0=Active, 2=Executed（回调确认后）
```

### 7. 库存不足不触发

触发条件里付钱那条腿的库存必须 ≥ `safetyLine + capTrade`（安全线 10 + 购买量 10 = 20）。把付钱腿设到 20 以下，再制造达到阈值的价差，应该**不建新单**。

```bash
# ① 把链 A 的 token1 库存设到 15（< 20）——当前方向是 A 便宜、A 买腿要付 token1
#    注：若方向反了（B 便宜），则改成把 inventory1_B 设低
cast send -r $LASNA_RPC_URL $REACTIVE_ADDR 'setInventory(uint256,uint256,uint256,uint256)' 100000000000000000000 15000000000000000000 100000000000000000000 100000000000000000000 --private-key $PRIVATE_KEY

# ② 记下当前单号
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'nextOrderId()(uint256)'   # 记作 N

# ③ 制造达到阈值的价差（链 B 再 swap 一次，把价差拉到 ≥ minSpreadBps）
CHAIN=UNICHAIN AMOUNT_SPECIFIED=-10000000000000000000 \
  forge script script/DeployUniswap.s.sol:Swap --rpc-url $UNICHAIN_RPC_URL --private-key $PRIVATE_KEY --broadcast

# ④ 观察：价差已达阈值，但 nextOrderId 仍 = N（被安全线拦下，没建新单）
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'spreadBps()(uint256)'      # ≥ minSpreadBps
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'nextOrderId()(uint256)'    # 仍 = N

# ⑤ 恢复库存，重新 setInventory 复位（顺带复位 rebalanceNeeded）
cast send -r $LASNA_RPC_URL $REACTIVE_ADDR 'setInventory(uint256,uint256,uint256,uint256)' 100000000000000000000 100000000000000000000 100000000000000000000 100000000000000000000 --private-key $PRIVATE_KEY
```

## 常见问题

| 现象 | 原因 | 处理 |
|---|---|---|
| 价格一直是 0 | lREACT 耗尽、订阅暂停 | 查 `lastReactBlockNumber`；充值 + `recover()` |
| 建单但 callback 没执行 | callback 的 `_CALLBACK_SENDER` 是旧 reactive 地址 | 重新部署 callback（⑤）再 ⑥ |
| callback execute 报 `insufficient inventory` | callback 没喂库存 | ⑦ 用 DemoPool `withdraw` 喂 |
| 触发被拦 | 安全线不足 / 价差低于阈值 | 查 ⑧ 参数 + 场景 2/7 |
| 链 A 买（zeroForOne=false）一直 revert | `MAX_PRICE_LIMIT` 用了开区间上界 `MAX_SQRT_RATIO`（含它越界） | 用 `MAX_SQRT_RATIO - 1`（已修），重新部署 callback |
| 链 A（Sepolia）买腿 out-of-gas 回滚 | `gasLimit:1M` 盖不住 Sepolia 社区 PoolManager 每笔 swap ~1.1M | 改为 3M（`setCallbackGasLimit` 可调），重新部署 reactive |
| 加流动性 revert | v4-core 版本结算接口 | 已适配 `sync`→`transfer`→`settle()` |

## 余额恢复（不用重新部署）

```bash
cast send -r $LASNA_RPC_URL $REACTIVE_ADDR 'recover()' --value 2000000000000000000 --private-key $PRIVATE_KEY
```

## 本地测试

```bash
forge test   # 25 个测试（24 单元 + 1 fork）
```

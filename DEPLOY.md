# 部署步骤：Uniswap V4 双链套利

两条链（Sepolia / Unichain Sepolia）各建一套 token + V4 池 + 回调；Lasna 上的 Reactive 同时监听两条链的 `Swap` 价格与回调状态，出现价差时建单并触发两条链分别买入/卖出。

## 拓扑

| 链 | 合约 | 干什么 |
|---|---|---|
| Sepolia (11155111) | `DemoPool` + PoolManager + `UniswapCallback` | 建池加流动性；swap 制造价差；回调执行买入/卖出 |
| Unichain Sepolia (1301) | `DemoPool` + PoolManager + `UniswapCallback` | 同上 |
| Lasna | `UniswapReactive` | 监听两条链 Swap、价差触发、镜像订单状态 |

## 前置条件

1. 测试专用钱包（同一私钥在三链都有余额）。
2. 三链余额：

| 链 | 币 | 用途 |
|---|---|---|
| Sepolia | ETH | DemoPool + Callback 部署 + swap gas |
| Unichain Sepolia | ETH | DemoPool + Callback 部署 + swap gas |
| Lasna | lREACT | Reactive 部署（`REACTIVE_FUND=2 lREACT`）+ react() 扣费 |

> lREACT 要给够（默认 2），因为 reactive 有 12 个订阅（2 Swap + 10 callback 事件）+ react() 扣费。余额不足时订阅会被暂停、事件不再投递。充值后可调 `recover()` 恢复。

3. 配置 `.env`：

```bash
cp .env.example .env   # 填 PRIVATE_KEY
set -a; source .env; set +a
```

## 部署步骤

单链脚本（①-③、⑤、⑦）用 `CHAIN=SEPOLIA` / `CHAIN=UNICHAIN` 区分目标链。两条链先各跑 ①-③，再 ④-⑥，最后 ⑦ 制造价差。

> 顺序很重要：④ 部署 reactive 依赖 ① 产出的 poolId；⑤ 部署 callback 依赖 ④ 产出的 REACTIVE_ADDR（callback 的 `_CALLBACK_SENDER` 是部署时写死的 reactive 地址）。

### ① 两条链：建 DemoPool

```bash
CHAIN=SEPOLIA  forge script script/DeployUniswap.s.sol:DeployPool --rpc-url $SEPOLIA_RPC_URL  --private-key $PRIVATE_KEY --broadcast --gas-estimate-multiplier 500
CHAIN=UNICHAIN forge script script/DeployUniswap.s.sol:DeployPool --rpc-url $UNICHAIN_RPC_URL --private-key $PRIVATE_KEY --broadcast --gas-estimate-multiplier 500
```

分别把输出 `POOL_ADDR` / `POOL_ID` 填回 `SEPOLIA_POOL_ADDR` / `SEPOLIA_POOL_ID` 和 `UNICHAIN_POOL_ADDR` / `UNICHAIN_POOL_ID`，重新 source。

### ② 两条链：初始化池子（初始价格=1）

```bash
CHAIN=SEPOLIA  forge script script/DeployUniswap.s.sol:InitPool --rpc-url $SEPOLIA_RPC_URL  --private-key $PRIVATE_KEY --broadcast --gas-estimate-multiplier 500
CHAIN=UNICHAIN forge script script/DeployUniswap.s.sol:InitPool --rpc-url $UNICHAIN_RPC_URL --private-key $PRIVATE_KEY --broadcast --gas-estimate-multiplier 500
```

> 若报 `0x7983c051`（PoolAlreadyInitialized），说明已初始化过，跳过即可。

### ③ 两条链：全区间加流动性（swap 前必须成功）

```bash
CHAIN=SEPOLIA  forge script script/DeployUniswap.s.sol:AddLiquidity --rpc-url $SEPOLIA_RPC_URL  --private-key $PRIVATE_KEY --broadcast --gas-estimate-multiplier 500
CHAIN=UNICHAIN forge script script/DeployUniswap.s.sol:AddLiquidity --rpc-url $UNICHAIN_RPC_URL --private-key $PRIVATE_KEY --broadcast --gas-estimate-multiplier 500
```

> 没加流动性就 swap 会 revert（空池），不会有 Swap 事件。

### ④ Lasna：部署 Reactive（监听两条链 Swap，按 poolId 精确订阅）

```bash
forge script script/DeployUniswap.s.sol:DeployReactive --rpc-url $LASNA_RPC_URL --private-key $PRIVATE_KEY --broadcast
# → REACTIVE_ADDR 填回 .env，重新 source
```

### ⑤ 两条链：部署回调（依赖 ④ 的 REACTIVE_ADDR）

```bash
CHAIN=SEPOLIA  forge script script/DeployUniswap.s.sol:DeployCallback --rpc-url $SEPOLIA_RPC_URL  --private-key $PRIVATE_KEY --broadcast
CHAIN=UNICHAIN forge script script/DeployUniswap.s.sol:DeployCallback --rpc-url $UNICHAIN_RPC_URL --private-key $PRIVATE_KEY --broadcast
# → 分别填回 SEPOLIA_CALLBACK_ADDR / UNICHAIN_CALLBACK_ADDR
```

> ⚠️ **如果重新部署了 reactive（REACTIVE_ADDR 变了），必须重新部署 callback**——callback 的 `_CALLBACK_SENDER` 是部署时写死的 reactive 地址，新 reactive 发来的 execute 会被旧 callback 拒绝（`CallbackNotAuthorized`）。

### ⑥ Lasna：绑定两条链回调并订阅状态事件

```bash
forge script script/DeployUniswap.s.sol:SetCallback --rpc-url $LASNA_RPC_URL --private-key $PRIVATE_KEY --broadcast
```

### ⑦ 两条链各 swap 一次，制造价差

> 关键：Reactive 只有在**两条链都收到过 `Swap` 事件**后才会比较价格。建池/加流动性不发 `Swap` 事件，所以必须两条链各 swap 一次；第二次 swap 到达时，两条链价格都已记录，若价格不同即触发。

```bash
CHAIN=UNICHAIN AMOUNT_SPECIFIED=-100000000000000000 \
  forge script script/DeployUniswap.s.sol:Swap --rpc-url $UNICHAIN_RPC_URL --private-key $PRIVATE_KEY --broadcast --gas-estimate-multiplier 500

CHAIN=SEPOLIA AMOUNT_SPECIFIED=-500000000000000000 \
  forge script script/DeployUniswap.s.sol:Swap --rpc-url $SEPOLIA_RPC_URL --private-key $PRIVATE_KEY --broadcast --gas-estimate-multiplier 500
```

## 验证（等 10–60 秒后）

### 1. 两条链价格（都应非 0）

```bash
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'lastChainASqrtPriceX96()(uint256)'
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'lastChainBSqrtPriceX96()(uint256)'
```

### 2. 建单 + 订单状态

```bash
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'nextOrderId()(uint256)'   # ≥ 1
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'tradeOrders(uint256)(uint256,uint8,uint256,uint256,uint256,uint256,uint256,uint256)' 1
# 8 个值：id, status, chainA价格, chainA流动性, chainA时间戳, chainB价格, chainB流动性, chainB时间戳
# status: 0=Active, 1=Paused, 2=Executed, 3=Terminated
```

### 3. 闭环确认（回调执行 → reactive 镜像）

```bash
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'executedCount()(uint256)'   # = 2（两链各确认一次）
cast call -r $SEPOLIA_RPC_URL  $SEPOLIA_CALLBACK_ADDR  'lastExecutedOrderId()(uint256)'
cast call -r $UNICHAIN_RPC_URL $UNICHAIN_CALLBACK_ADDR 'lastExecutedOrderId()(uint256)'
```

### 4. 买卖方向（便宜链买、贵链卖）

```bash
cast call -r $SEPOLIA_RPC_URL  $SEPOLIA_CALLBACK_ADDR  'lastIsBuy()(bool)'
cast call -r $UNICHAIN_RPC_URL $UNICHAIN_CALLBACK_ADDR 'lastIsBuy()(bool)'
```

### 5. react 观测（诊断用）

```bash
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'lastReactBlockNumber()(uint256)'   # >0 表示 react 被调
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'lastReactChainId()(uint256)'
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'lastReactTopic1()(uint256)'        # 应等于你的 poolId
```

## 常见问题

| 现象 | 原因 | 处理 |
|---|---|---|
| ④ 报 `OutOfFunds` | Lasna lREACT 不足 | 充值后调 `recover()`，或重新部署时提高 `REACTIVE_FUND` |
| 价格一直是 0 | 订阅被暂停（lREACT 耗尽） | 查 `lastReactBlockNumber`（0 表示没收到事件）；充值 + `recover()` |
| 建单但回调没触发 | callback 的 `_CALLBACK_SENDER` 是旧 reactive 地址 | 重新部署 callback（⑤）再 ⑥ |
| swap 没发出 Swap 事件 | 没加流动性 / swap revert | 先跑 ③，用 `-vvvv` 看 revert 原因 |
| 加流动性 revert | v4-core 版本结算接口 | 本项目已适配 `sync`→`transfer`→`settle()` |

## 余额不足恢复（不用重新部署）

reactive 余额不足导致订阅暂停时，充值并调 `recover()`（还债 + 重新按 poolId 精确订阅）：

```bash
cast send -r $LASNA_RPC_URL $REACTIVE_ADDR 'recover()' --value 2000000000000000000 --private-key $PRIVATE_KEY
```

## 本地测试

```bash
forge test   # 20 个测试（19 单元 + 1 fork）
```

`DemoPool.t.sol` 是 fork Sepolia，需本机能连 RPC。

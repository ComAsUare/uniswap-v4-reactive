# 部署步骤：Uniswap V4 Swap 监听

这个案例走 Reactive 的「三步走」：**源链触发 → 订阅监听 → 目标链回调**。

## 三步走概览

| 步 | 链 | 合约 | 干什么 |
|---|---|---|---|
| 源链触发 | Ethereum Sepolia | `DemoPool` + PoolManager | 建 demo token → 建 V4 池 → 加流动性 → swap 触发 `Swap` 事件 |
| 订阅监听 | Lasna | `UniswapReactive` | 订阅 PoolManager 的 `Swap`，按 PoolId 过滤、按价格阈值触发 |
| 目标链回调 | Unichain Sepolia | `UniswapCallback` | 校验来源，记录回调 |

一次完整的 swap 会产生**三笔交易**：

```
① Sepolia  swap 交易（DemoPool.swap → PoolManager emit Swap）
② Lasna    reactive 交易（验证者发到 0x8888，内部调 react()）
③ Unichain Sepolia 回调交易（Callback Proxy 调 onEvent()）
```

## 前置条件

1. 一个测试专用钱包（同一私钥地址在三链都有余额）。
2. 三链余额：

| 链 | 币 | 用途 | 默认所需 |
|---|---|---|---|
| Sepolia | ETH | DemoPool 部署 + swap gas | 少量 |
| Lasna | lREACT | Reactive 部署（`REACTIVE_FUND=0.5`）+ react() 扣费 | 0.5+ |
| Unichain Sepolia | ETH | Callback 部署（`CALLBACK_FUND=0.02`）+ 回调扣费 | 0.02+ |

余额不足会报 `OutOfFunds`。可以降 `REACTIVE_FUND`/`CALLBACK_FUND`，或充值。

3. 配置 `.env`：

```bash
cp .env.example .env   # 填 PRIVATE_KEY
set -a; source .env; set +a
```

## 部署步骤（7 步）

### ① Sepolia：建 DemoPool

```bash
forge script script/DeployUniswap.s.sol:DeployPool \
  --rpc-url $SEPOLIA_RPC_URL --private-key $PRIVATE_KEY --broadcast --gas-estimate-multiplier 500
```

输出里会打印 `POOL_ID`、`POOL_ADDR`、`TOKEN0`、`TOKEN1`。**把 `POOL_ID` 和 `POOL_ADDR` 填回 `.env`** 并重新 source。

> DemoPool 内部会 `new` 两个 DemoToken 并 mint 到自己账上，所以每次部署 POOL_ID 都不同。

### ② Sepolia：初始化池子

```bash
forge script script/DeployUniswap.s.sol:InitPool \
  --rpc-url $SEPOLIA_RPC_URL --private-key $PRIVATE_KEY --broadcast --gas-estimate-multiplier 500
```

默认初始价格 `SQRT_PRICE_X96 = 2^96`（价格 = 1）。同时 `approve` PoolManager（结算需要）。

### ③ Sepolia：全区间注入流动性

```bash
forge script script/DeployUniswap.s.sol:AddLiquidity \
  --rpc-url $SEPOLIA_RPC_URL --private-key $PRIVATE_KEY --broadcast --gas-estimate-multiplier 500
```

默认全区间（tickSpacing=60 的 [-887220, 887220]）、`LIQUIDITY=1e18`。

### ④ Lasna：部署 Reactive（订阅监听）

```bash
forge script script/DeployUniswap.s.sol:DeployReactive \
  --rpc-url $LASNA_RPC_URL --private-key $PRIVATE_KEY --broadcast
```

订阅 PoolManager 的 `Swap`（Sepolia），按 `POOL_ID` 过滤。**把 `REACTIVE_ADDR` 填回 `.env`**。

### ⑤ Unichain Sepolia：部署回调

```bash
forge script script/DeployUniswap.s.sol:DeployCallback \
  --rpc-url $UNICHAIN_RPC_URL --private-key $PRIVATE_KEY --broadcast
```

**把 `CALLBACK_ADDR` 填回 `.env`**。

### ⑥ Lasna：绑定回调地址

```bash
forge script script/DeployUniswap.s.sol:SetRecipient \
  --rpc-url $LASNA_RPC_URL --private-key $PRIVATE_KEY --broadcast
```

把 `CALLBACK_ADDR` 告诉 Reactive 合约（`recipient`）。

### ⑦ Sepolia：swap 触发价格波动

```bash
forge script script/DeployUniswap.s.sol:Swap \
  --rpc-url $SEPOLIA_RPC_URL --private-key $PRIVATE_KEY --broadcast --gas-estimate-multiplier 500
```

默认 `zeroForOne=true`、精确输入 `-0.1 ether`、价格下限 `MIN_SQRT_PRICE + 1`。

## 验证（等 10–60 秒后）

### 回调是否到账（最关键的证据）

```bash
cast call -r $UNICHAIN_RPC_URL $CALLBACK_ADDR 'count()(uint256)'
# 返回 1 = 三步走跑通
```

### 三笔交易 hash 怎么找

**① 源链 swap（Sepolia）**：上面 ⑦ 广播输出的 `Hash`，或：

```bash
cast logs -r $SEPOLIA_RPC_URL --address $POOL_MANAGER \
  "Swap(bytes32,address,int128,int128,uint160,uint128,int24,uint24)" \
  --from-block <起始块> --to-block <当前块>
# topic1 是 POOL_ID 的那条，transactionHash 就是 swap 交易
```

**② react()（Lasna）**：查 Reactive 的 `lastTxHash()`（存的是源链 tx hash，不是 react 交易本身）：

```bash
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'lastTxHash()(uint256)'
```

要拿 react() 这笔 Lasna 交易的 hash，去 https://lasna.reactscan.net/address/$REACTIVE_ADDR 看事件（`Seen`/`CallbackRequested`）的 `transactionHash`，或用 `cast run` 追踪。

**③ 回调（Unichain Sepolia）**：查 Callback 的 `Handled` 事件：

```bash
cast logs -r $UNICHAIN_RPC_URL --address $CALLBACK_ADDR \
  "Handled(address,uint256,uint256,uint256,uint256)" \
  --from-block <起始块> --to-block <当前块>
```

## 常见问题

| 现象 | 原因 | 处理 |
|---|---|---|
| ④⑤ 报 `OutOfFunds` | Lasna/Unichain 余额不足 | 充值，或降 `REACTIVE_FUND`/`CALLBACK_FUND` |
| ①-③ 报 OOG | Sepolia gas 估算问题 | 加 `--gas-estimate-multiplier 500`（已包含） |
| ⑦ 后 `count()` 一直是 0 | PoolId 不匹配 / 阈值太高 / recipient 没设 | 核对 `POOL_ID`、`PRICE_THRESHOLD=0`、⑥ 是否执行 |
| ③ 加流动性 revert | 版本/结算接口问题 | 本项目已适配新版 v4-core（`sync`→`transfer`→`settle()`） |

## 本地测试（不上链）

```bash
forge test -vv
```

三个测试分别 fork Sepolia / Lasna / Unichain Sepolia，验证完整流程和合约参数，无需真实资金。

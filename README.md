# uniswap-v4-reactive

用 Reactive Network 监听 Uniswap V4 `Swap` 事件，按 PoolId + 价格阈值触发跨链回调。

## 三链拓扑

```
源链 Ethereum Sepolia (11155111)
    DemoPool：建 demo token → 建 V4 池 → 加流动性 → swap 触发 Swap 事件
        │  Reactive 网络按订阅匹配
        ▼
Lasna (5318007)
    UniswapReactive：监听 PoolManager 的 Swap，按 PoolId 过滤，按价格阈值请求回调
        │  Callback Proxy 投递
        ▼
目标链 Unichain Sepolia (1301)
    UniswapCallback：校验来源，跑通回路（具体逻辑后续再加）
```

## 合约

| 文件 | 角色 |
|---|---|
| `src/DemoToken.sol` | 最小 ERC20，mint 100 万给部署者 |
| `src/DemoPool.sol` | 部署 2 个 token、`initialize` 建池、`addLiquidity`、`swap`；实现 v4 的 lock/settle/take |
| `src/UniswapReactive.sol` | 订阅 PoolManager 的 Swap，`topic1`（PoolId）过滤，`sqrtPriceX96²` 比价，请求回调 |
| `src/UniswapCallback.sol` | `onlyServiceProvider` + `onlyCallbackSender` 校验，记录回调 |

## 关键技术点

- **PoolManager**（Sepolia，社区部署）：`0xE03A1074c86CFeDd5C142C4F04F1a1536e203543`
  - 官方 Uniswap V4 部署页无 Sepolia，此地址为第三方部署，已验证接口（`initialize`/`modifyLiquidity`/`swap`/`unlock`/`settle()`/`take`/`sync`）。
- **Swap 事件**：`Swap(bytes32,address,int128,int128,uint160,uint128,int24,uint24)`，topic0 = `0x40e9cecb9f5f1f1c5b9c97dec2917b7ee92e57ba5563708daca94dd84ad7112f`。PoolId 在 `topic1`。
- **PoolId** = `keccak256(abi.encode(PoolKey))`，与 `PoolManager.toId()` 一致。
- **结算（新版 v4-core）**：`sync(token)` → 直接 `transfer` → `settle()`（无参，测量余额增量）。
- **BalanceDelta 解码**：`amount0 = int128(delta >> 128)`（高 128 位），`amount1 = int128(int256(delta << 128) >> 128)`（低 128 位）。
- **价格**：`sqrtPriceX96` 为 Q64.96，价格 = `sqrtPriceX96² / 2^192`；过滤时直接比 `sqrtPriceX96²`。
- **swap 价格下限**必须严格大于 `MIN_SQRT_PRICE`，用 `MIN_SQRT_PRICE + 1 = 4295128740`。

## 环境变量

见 `.env.example`。核心：

| 变量 | 值 |
|---|---|
| `POOL_MANAGER` | `0xE03A1074c86CFeDd5C142C4F04F1a1536e203543` |
| `DEST_CHAIN_ID` | `1301`（Unichain Sepolia） |
| `CALLBACK_PROXY` | `0x775c9B990ADe401060B78D0e98684eEf8d2466C1` |
| `SEPOLIA_RPC_URL` | Alchemy / publicnode |
| `LASNA_RPC_URL` | `https://lasna-rpc.rnk.dev/` |
| `UNICHAIN_RPC_URL` | `https://sepolia.unichain.org` |

## 部署步骤

```bash
cp .env.example .env   # 填 PRIVATE_KEY
set -a; source .env; set +a

# ① Sepolia 建 DemoPool，输出 POOL_ID / POOL_ADDR
forge script script/DeployUniswap.s.sol:DeployPool \
  --rpc-url $SEPOLIA_RPC_URL --private-key $PRIVATE_KEY --broadcast --gas-estimate-multiplier 500
#   → POOL_ID、POOL_ADDR 填回 .env

# ② 初始化池子（默认价格=1）
forge script script/DeployUniswap.s.sol:InitPool \
  --rpc-url $SEPOLIA_RPC_URL --private-key $PRIVATE_KEY --broadcast --gas-estimate-multiplier 500

# ③ 全区间加流动性
forge script script/DeployUniswap.s.sol:AddLiquidity \
  --rpc-url $SEPOLIA_RPC_URL --private-key $PRIVATE_KEY --broadcast --gas-estimate-multiplier 500

# ④ Lasna 部署 Reactive（订阅 PoolManager + POOL_ID）
forge script script/DeployUniswap.s.sol:DeployReactive \
  --rpc-url $LASNA_RPC_URL --private-key $PRIVATE_KEY --broadcast
#   → REACTIVE_ADDR 填回 .env

# ⑤ Unichain Sepolia 部署回调
forge script script/DeployUniswap.s.sol:DeployCallback \
  --rpc-url $UNICHAIN_RPC_URL --private-key $PRIVATE_KEY --broadcast
#   → CALLBACK_ADDR 填回 .env

# ⑥ 回 Lasna 绑定回调
forge script script/DeployUniswap.s.sol:SetRecipient \
  --rpc-url $LASNA_RPC_URL --private-key $PRIVATE_KEY --broadcast

# ⑦ Sepolia swap 触发价格波动
forge script script/DeployUniswap.s.sol:Swap \
  --rpc-url $SEPOLIA_RPC_URL --private-key $PRIVATE_KEY --broadcast --gas-estimate-multiplier 500
```

## 验证（等 10–60 秒后）

```bash
cast call -r $UNICHAIN_RPC_URL $CALLBACK_ADDR 'count()(uint256)'   # = 1 说明跑通
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'lastTxHash()(uint256)'  # 非 0 说明 react() 被调
```

## 资金要求

| 链 | 币 | 用途 |
|---|---|---|
| Sepolia | ETH | 部署 DemoPool + swap |
| Lasna | lREACT | 部署 Reactive（`REACTIVE_FUND`，默认 0.5）+ react() 扣费 |
| Unichain Sepolia | ETH | 部署 Callback（`CALLBACK_FUND`，默认 0.02）+ 回调扣费 |

余额不足会 `OutOfFunds`。可降 `REACTIVE_FUND`/`CALLBACK_FUND` 快速绕过，或充值。

## 本地测试（fork 三链，不上链）

```bash
forge test -vv
```

- `DemoPool.t.sol`：fork Sepolia，完整跑 deploy → initialize → addLiquidity → swap，断言 Swap 事件。
- `UniswapReactive.t.sol`：fork Lasna，部署 reactive 并校验订阅参数。
- `UniswapCallback.t.sol`：fork Unichain Sepolia，部署 callback 并校验来源校验参数。

## License

MIT

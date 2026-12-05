# uniswap-v4-reactive

用 Reactive Network 同时监听两条链（Sepolia / Unichain Sepolia）的 Uniswap V4 `Swap` 事件，出现价格差时触发两条链分别买入/卖出，实现跨链套利。

## 拓扑

```
Sepolia (11155111)              Lasna                Unichain Sepolia (1301)
  DemoPool + PoolManager ──Swap──▶  ◀──Swap── DemoPool + PoolManager
  UniswapCallback（买/卖）◀──回调── UniswapReactive ──回调──▶ UniswapCallback（买/卖）
                                        （价差触发 + 订单状态镜像 + 闭环确认）
```

- Reactive 同时订阅两条链 PoolManager 的 `Swap`（价格信号，**topic1 精确到目标 poolId**）和两个回调合约的订单状态事件。
- 两条链价格不一致时建 `TradeOrder`，便宜链触发买入、贵链触发卖出。
- 回调执行后发 `OrderExecuted`，Reactive 订阅并镜像状态（闭环确认）。

## 合约

| 文件 | 角色 |
|---|---|
| `src/interfaces/ITradeOrder.sol` | 共享 `OrderStatus` 枚举 + `TradeOrder` 结构（Reactive / Callback 同一份） |
| `src/DemoToken.sol` | 最小 ERC20，mint 100 万给部署者 |
| `src/DemoPool.sol` | 部署 2 个 token、`initialize` 建池、`addLiquidity`、`swap`；实现 v4 的 lock/settle/take |
| `src/UniswapReactive.sol` | 双链监听 + 分流 + 快照记录 + 价差阈值触发 + 购买量/安全线 + 双边库存镜像 + 再平衡标志 + 订单状态镜像 + 观测变量 |
| `src/UniswapCallback.sol` | 共享 TradeOrder；owner 改状态（activate/pause/resume/terminate）发事件；reactive 触发 execute 执行真实 V4 买入/卖出 |

## 订单状态机

```solidity
enum OrderStatus { Active, Paused, Executed, Terminated }
```

| 状态 | 进入方式 |
|---|---|
| Active | 价差触发建单 / owner `activate` / `resume` |
| Paused | owner `pause` |
| Executed | 回调 `execute` 执行后，Reactive 收到 `OrderExecuted` 镜像 |
| Terminated | owner `terminate` |

触发条件（`_maybeArbitrage`）：**两条链价格都已记录 && 价格不同 && 最近一单不是 Paused/Terminated && 冷却已过**。

## 关键技术点

- **PoolManager**：Sepolia `0xE03A1074c86CFeDd5C142C4F04F1a1536e203543`（社区部署）、Unichain Sepolia `0x00b036b58a818b1bc34d502d3fe730db729e62ac`（官方）。
- **Swap 事件**：`Swap(bytes32,address,int128,int128,uint160,uint128,int24,uint24)`，topic0 = `0x40e9cecb9f5f1f1c5b9c97dec2917b7ee92e57ba5563708daca94dd84ad7112f`。PoolId 在 `topic1`。
- **订阅必须按 poolId 精确过滤**：`SYSTEM.subscribe(chainId, poolManager, SWAP_TOPIC_0, uint256(poolId), ...)`。**不要用 `REACTIVE_IGNORE` 做 topic1 通配**——否则会收到该 PoolManager 上所有池子的 Swap 事件，lREACT 很快被耗尽、订阅被暂停。
- **价格/流动性**：从 Swap 事件取 `sqrtPriceX96`(uint160) 和 `liquidity`(uint128)，两者决定全区间池的可买卖量。
- **PoolId** = `keccak256(abi.encode(poolKey))`。
- **结算（新版 v4-core）**：`sync(token)` → 直接 `transfer` → `settle()`（无参，测量余额增量）。
- **BalanceDelta 解码**：`amount0 = int128(delta >> 128)`、`amount1 = int128(int256(delta << 128) >> 128)`。
- **swap 价格下限**必须严格大于 `MIN_SQRT_PRICE`，用 `MIN_SQRT_PRICE + 1 = 4295128740`。

## 环境变量

见 `.env.example`。核心：

| 变量 | 值 |
|---|---|
| `SEPOLIA_POOL_MANAGER` / `UNICHAIN_POOL_MANAGER` | 两条链的 PoolManager |
| `SEPOLIA_CHAIN_ID` / `UNICHAIN_CHAIN_ID` | `11155111` / `1301` |
| `SEPOLIA_CALLBACK_PROXY` / `UNICHAIN_CALLBACK_PROXY` | 两条链的回调代理 |
| `REACTIVE_FUND` | `2 lREACT`（12 个订阅 + react 扣费，0.5 不够） |
| `SEPOLIA_RPC_URL` / `UNICHAIN_RPC_URL` / `LASNA_RPC_URL` | 三条链 RPC |

## 部署与验证

见 [DEPLOY.md](DEPLOY.md)。

## 本地测试

```bash
forge test   # 20 个测试（19 单元 + 1 fork）
```

- `UniswapReactive.t.sol`：双链分流、快照记录、价差触发、状态筛选（暂停/终止/冷却）、状态镜像、订阅 topic0 一致性（12 个）。
- `UniswapCallback.t.sol`：订单状态函数 + 访问控制 + execute（7 个）。
- `DemoPool.t.sol`：fork Sepolia 完整建池 + swap（需 RPC）。

## License

MIT

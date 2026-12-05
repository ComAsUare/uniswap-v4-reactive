> [English](README.en.md) | 中文

# uniswap-v4-arbitrage

用 Reactive Network 上reactive合约同时监听两条链（Sepolia / Unichain Sepolia）的 Uniswap V4 `Swap` 事件，两条链上价格出现差值达到阈值时，触发两条链分别买入/卖出，reactive合约订阅callback操作事件，在inventory达到安全线时触发按批次跨链，实现跨链套利闭环。

# 套利阈值
链下动态获取gas成本并计算，reactive由链下结果简化计算触发阈值
[doc/arbitrage_threshold.md](doc/arbitrage_threshold.md)

# inventory管理
套利购买数量由两条链的池深度（算最优规模）、库存与安全线（算可用量）、单笔硬上限 cap_trade 三者取最小决定。安全线可设置：库存逼近它时购买量趋 0，跌破它时触发按批次跨链再平衡。
[doc/inventory_management.md](doc/inventory_management.md)

# 防重复/幂等保护
reactive合约源链事件去重，冷却时间，回调合约订单防止重复。三个幂等措施
[doc/idempotency.md](doc/idempotency.md)

# 单边revert处理方案
四步措施：1) 滑点放宽重新执行，2）记录单边revert状态，3）超时判定，4)已经执行成功的链，反向恢复
[doc/single_leg_recovery.md](doc/single_leg_recovery.md)

# 链路延迟测量
记录一次真实跨链套利的逐段耗时（两条链 swap → react → 两条链 callback → 回执）
[doc/latency_results.md](doc/latency_results.md) | [English](doc/latency_results.en.md)

# 部署及测试场景

[DEPLOY.md](DEPLOY.md)

## 本地测试

```bash
forge test   # 38 个测试（35 单元 + 3 fork）
```


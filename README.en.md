> English | [中文](README.md)

# uniswap-v4-arbitrage

A reactive contract on Reactive Network listens to Uniswap V4 `Swap` events on two chains (Sepolia / Unichain Sepolia) simultaneously. When the price spread between the two chains reaches a threshold, it triggers a buy on one chain and a sell on the other. The reactive contract subscribes to callback events and triggers cross-chain rebalancing in batches when inventory hits the safety line, closing the cross-chain arbitrage loop.

# Arbitrage threshold
Gas costs are fetched off-chain and used to compute the trigger threshold; the reactive contract computes the trigger threshold from the off-chain result in simplified form.
[doc/arbitrage_threshold.en.md](doc/arbitrage_threshold.en.md)

# Inventory management
The arbitrage size is the minimum of three quantities: the optimal size from the two pools' depths, the usable amount from inventory and safety lines, and the per-trade hard cap `cap_trade`. Safety lines are configurable: as inventory approaches them the size shrinks to 0, and falling below them triggers batched cross-chain rebalancing.
[doc/inventory_management.en.md](doc/inventory_management.en.md)

# Duplicate-trigger / idempotency protection
Three complementary measures: source-chain event dedup in the reactive contract, a cooldown, and order replay protection in the callback contract.
[doc/idempotency.en.md](doc/idempotency.en.md)

# Single-leg revert handling
Four steps: 1) retry with relaxed slippage, 2) record the single-leg revert state, 3) timeout check, 4) reverse-restore the already-executed leg.
[doc/single_leg_recovery.en.md](doc/single_leg_recovery.en.md)

# Deployment & test scenarios

[DEPLOY.md](DEPLOY.md)

## Local tests

```bash
forge test   # 37 tests (34 unit + 3 fork)
```

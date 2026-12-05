> [中文](DEPLOY.md) | English

# Deployment Steps: Uniswap V4 Cross-Chain Arbitrage

Each of the two chains (Sepolia / Unichain Sepolia) gets its own tokens + a V4 pool + a callback. The Reactive contract on Lasna watches both chains' `Swap` prices and callback states; when a price spread appears, it creates an order and triggers a buy on one chain and a sell on the other. The callbacks perform real V4 swaps; the Reactive makes decisions using a spread threshold + safety line + trade size and mirrors the two-sided inventory.

## Topology

| Chain | Contracts | Purpose |
|---|---|---|
| Sepolia (11155111) | `DemoPool` + PoolManager + `UniswapCallback` | Create pool & add liquidity; swap to create a spread; callback does the real buy/sell |
| Unichain Sepolia (1301) | `DemoPool` + PoolManager + `UniswapCallback` | Same as above |
| Lasna | `UniswapReactive` | Watch both chains' Swap, threshold trigger, mirror order status & two-sided inventory |

## Prerequisites

1. A test wallet (the same private key has a balance on all three chains).
2. Balances on all three chains: Sepolia ETH, Unichain ETH, Lasna lREACT (`REACTIVE_FUND=2 lREACT`).
3. Configure `.env`:

```bash
cp .env.example .env   # fill in PRIVATE_KEY
set -a; source .env; set +a
```

## Deployment Steps

Scripts fall into two categories: **per-chain** (①-③, ⑤, ⑦ — operate on one chain at a time, selected via `CHAIN=SEPOLIA` / `CHAIN=UNICHAIN`, run once per chain); **cross-chain config** (④⑥⑧⑨ — configure both chains at once on Lasna). Order: run ①-③ on each chain, then ④-⑥, then fund inventory / set parameters, and finally ⑦ to create a price spread.

### ① Both chains: create DemoPool

```bash
CHAIN=SEPOLIA  forge script script/DeployUniswap.s.sol:DeployPool --rpc-url $SEPOLIA_RPC_URL  --private-key $PRIVATE_KEY --broadcast --gas-estimate-multiplier 800
CHAIN=UNICHAIN forge script script/DeployUniswap.s.sol:DeployPool --rpc-url $UNICHAIN_RPC_URL --private-key $PRIVATE_KEY --broadcast
```

Fill the printed `POOL_ADDR` / `POOL_ID` back into `SEPOLIA_POOL_ADDR` / `SEPOLIA_POOL_ID` and `UNICHAIN_POOL_ADDR` / `UNICHAIN_POOL_ID`, then re-source.

### ② Both chains: initialize the pool (initial price = 1)

```bash
CHAIN=SEPOLIA  forge script script/DeployUniswap.s.sol:InitPool --rpc-url $SEPOLIA_RPC_URL  --private-key $PRIVATE_KEY --broadcast --gas-estimate-multiplier 800
CHAIN=UNICHAIN forge script script/DeployUniswap.s.sol:InitPool --rpc-url $UNICHAIN_RPC_URL --private-key $PRIVATE_KEY --broadcast
```

> `0x7983c051` (PoolAlreadyInitialized) = already initialized, skip.

### ③ Both chains: add full-range liquidity

```bash
CHAIN=SEPOLIA  forge script script/DeployUniswap.s.sol:AddLiquidity --rpc-url $SEPOLIA_RPC_URL  --private-key $PRIVATE_KEY --broadcast --gas-estimate-multiplier 800
CHAIN=UNICHAIN forge script script/DeployUniswap.s.sol:AddLiquidity --rpc-url $UNICHAIN_RPC_URL --private-key $PRIVATE_KEY --broadcast
```

> ⚠️ `AddLiquidity` is **cumulative**: re-running it on the same pool keeps stacking liquidity (L only grows), shrinking the spread that ⑩ can create below the threshold. To reset to `LIQUIDITY=1e22`, redo ①-③; don't re-run ③ on an old pool.

### ④ Lasna: deploy the Reactive

```bash
forge script script/DeployUniswap.s.sol:DeployReactive --rpc-url $LASNA_RPC_URL --private-key $PRIVATE_KEY --broadcast
# → write REACTIVE_ADDR back into .env, re-source
```

### ⑤ Both chains: deploy callbacks (with pool config)

```bash
CHAIN=SEPOLIA  forge script script/DeployUniswap.s.sol:DeployCallback --rpc-url $SEPOLIA_RPC_URL  --private-key $PRIVATE_KEY --broadcast --gas-estimate-multiplier 800
CHAIN=UNICHAIN forge script script/DeployUniswap.s.sol:DeployCallback --rpc-url $UNICHAIN_RPC_URL --private-key $PRIVATE_KEY --broadcast
# → write back into SEPOLIA_CALLBACK_ADDR / UNICHAIN_CALLBACK_ADDR
```

> ⚠️ After redeploying the reactive you must redeploy the callbacks (the callback's `_CALLBACK_SENDER` is the hardcoded reactive address).

### ⑥ Lasna: bind both callbacks

```bash
forge script script/DeployUniswap.s.sol:SetCallback --rpc-url $LASNA_RPC_URL --private-key $PRIVATE_KEY --broadcast
```

### ⑦ Both chains: fund callbacks (withdraw from DemoPool)

The DemoPool holds tokens; use `withdraw` to send them to the callback (the callback uses these tokens for real swaps).

> Units: DemoToken is an 18-decimal ERC20, `1 token = 1e18 wei`. All amounts below are wei (`100000000000000000000` = 100 tokens).

```bash
# Sepolia: send token0/token1 to the callback (100 tokens each)
cast send -r $SEPOLIA_RPC_URL $SEPOLIA_POOL_ADDR 'withdraw(address,uint256,uint256)' $SEPOLIA_CALLBACK_ADDR 100000000000000000000 100000000000000000000 --private-key $PRIVATE_KEY

# Unichain: same
cast send -r $UNICHAIN_RPC_URL $UNICHAIN_POOL_ADDR 'withdraw(address,uint256,uint256)' $UNICHAIN_CALLBACK_ADDR 100000000000000000000 100000000000000000000 --private-key $PRIVATE_KEY
```

**Verify funding (the callback's real balance must match the ⑧ mirror, otherwise leg A fails silently with `insufficient inventory`)**

```bash
# Sepolia: read token addresses from the pool; callback balance should be 100000000000000000000 (100) each
T0=$(cast call -r $SEPOLIA_RPC_URL $SEPOLIA_POOL_ADDR 'token0()(address)')
T1=$(cast call -r $SEPOLIA_RPC_URL $SEPOLIA_POOL_ADDR 'token1()(address)')
cast call -r $SEPOLIA_RPC_URL $T0 'balanceOf(address)(uint256)' $SEPOLIA_CALLBACK_ADDR
cast call -r $SEPOLIA_RPC_URL $T1 'balanceOf(address)(uint256)' $SEPOLIA_CALLBACK_ADDR

# Unichain: same
T0=$(cast call -r $UNICHAIN_RPC_URL $UNICHAIN_POOL_ADDR 'token0()(address)')
T1=$(cast call -r $UNICHAIN_RPC_URL $UNICHAIN_POOL_ADDR 'token1()(address)')
cast call -r $UNICHAIN_RPC_URL $T0 'balanceOf(address)(uint256)' $UNICHAIN_CALLBACK_ADDR
cast call -r $UNICHAIN_RPC_URL $T1 'balanceOf(address)(uint256)' $UNICHAIN_CALLBACK_ADDR
```

### ⑧ Lasna: set inventory mirror + trade size + safety line + cooldown

```bash
# Inventory mirror: match the callback's real holdings (100 tokens each)
cast send -r $LASNA_RPC_URL $REACTIVE_ADDR 'setInventory(uint256,uint256,uint256,uint256)' 100000000000000000000 100000000000000000000 100000000000000000000 100000000000000000000 --private-key $PRIVATE_KEY

# Trade size (fixed for the demo)
cast send -r $LASNA_RPC_URL $REACTIVE_ADDR 'setCapTrade(uint256)' 10000000000000000000 --private-key $PRIVATE_KEY   # 10 tokens

# Safety line (minimum inventory per chain per token)
cast send -r $LASNA_RPC_URL $REACTIVE_ADDR 'setSafetyLine(uint256)' 10000000000000000000 --private-key $PRIVATE_KEY   # 10 tokens

# Cooldown (idempotency layer 2: reject re-triggering within the cooldown after a trigger; must exceed cross-chain latency, start with 120s)
cast send -r $LASNA_RPC_URL $REACTIVE_ADDR 'setCooldown(uint256)' 120 --private-key $PRIVATE_KEY

# Slippage tolerance (initial 1% = 100 bps; retry/reverse relaxed to 5% = 500 bps)
cast send -r $LASNA_RPC_URL $REACTIVE_ADDR 'setSlippageBps(uint256)' 100 --private-key $PRIVATE_KEY
cast send -r $LASNA_RPC_URL $REACTIVE_ADDR 'setRetrySlippageBps(uint256)' 500 --private-key $PRIVATE_KEY

# Single-leg timeout (after one leg confirms, wait for the other; on timeout, retry / reverse; start with 60s)
cast send -r $LASNA_RPC_URL $REACTIVE_ADDR 'setLegTimeout(uint256)' 60 --private-key $PRIVATE_KEY
```

### ⑨ Lasna: compute & submit the spread threshold via the off-chain script

```bash
python3 offchain/arbitrage_threshold.py          # print the result (minSpreadBps)
python3 offchain/arbitrage_threshold.py --send   # submit setMinSpreadBps
```

### ⑩ Both chains: swap once each to create a spread

```bash
CHAIN=UNICHAIN AMOUNT_SPECIFIED=-10000000000000000000 \
  forge script script/DeployUniswap.s.sol:Swap --rpc-url $UNICHAIN_RPC_URL --private-key $PRIVATE_KEY --broadcast

CHAIN=SEPOLIA AMOUNT_SPECIFIED=-200000000000000000000 \
  forge script script/DeployUniswap.s.sol:Swap --rpc-url $SEPOLIA_RPC_URL --private-key $PRIVATE_KEY --broadcast --gas-estimate-multiplier 800
```

> When the second swap arrives, both chains' prices are recorded; if the spread ≥ threshold, it triggers.

## Test Scenarios (query after 10–60s)

### 1. Off-chain threshold + submit

```bash
python3 offchain/arbitrage_threshold.py            # prints TotalCostThreshold / minSpreadBps
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'minSpreadBps()(uint256)'   # on-chain value, should equal the script output
```

### 2. Spread below / at threshold

```bash
# Current spread
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'spreadBps()(uint256)'
# Below threshold → no trigger (nextOrderId unchanged)
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'nextOrderId()(uint256)'
# At threshold → trigger (nextOrderId increases); swap a different amount to create a larger spread
```

### 3. Trade size + safety line query

```bash
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'capTrade()(uint256)'
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'safetyLine()(uint256)'
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'inventory0_A()(uint256)'
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'inventory1_A()(uint256)'
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'inventory0_B()(uint256)'
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'inventory1_B()(uint256)'
```

> Demo trade size = fixed `capTrade`; the optimal size `Δx*` (sqrt formula) from the docs is a later integration.

### 4. Did it execute at the trade size?

```bash
cast call -r $SEPOLIA_RPC_URL  $SEPOLIA_CALLBACK_ADDR  'lastAmountIn()(uint256)'
cast call -r $SEPOLIA_RPC_URL  $SEPOLIA_CALLBACK_ADDR  'lastAmountOut()(uint256)'
cast call -r $UNICHAIN_RPC_URL $UNICHAIN_CALLBACK_ADDR 'lastAmountIn()(uint256)'
cast call -r $UNICHAIN_RPC_URL $UNICHAIN_CALLBACK_ADDR 'lastAmountOut()(uint256)'
```

> `lastAmountIn` should be ≈ `capTrade` (price ≈ 1, input ≈ trade size).

### 5. Safety line hit → rebalance flag

```bash
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'rebalanceNeeded()(bool)'   # true = some inventory dropped below the safety line
```

> When true, the operator rebalances cross-chain (manual in the demo), then re-runs `setInventory` to reset the flag and top up inventory.

### 6. Order status transition

```bash
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'nextOrderId()(uint256)'
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'tradeOrders(uint256)(uint256,uint8,uint256,uint256,uint256,uint256,uint256,uint256)' 0
# 2nd value is status: 0=Active, 2=Executed (after callback confirmation)
```

### 7. Insufficient inventory → no trigger

The paying leg must hold ≥ `safetyLine + capTrade` (safety 10 + size 10 = 20). Set the paying leg below 20, then create an at-threshold spread — it should **not** create a new order.

```bash
# ① Set chain A's token1 inventory to 15 (< 20) — current direction is A cheaper, A's buy leg pays token1
#    Note: if the direction is reversed (B cheaper), lower inventory1_B instead
cast send -r $LASNA_RPC_URL $REACTIVE_ADDR 'setInventory(uint256,uint256,uint256,uint256)' 100000000000000000000 15000000000000000000 100000000000000000000 100000000000000000000 --private-key $PRIVATE_KEY

# ② Record the current order id
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'nextOrderId()(uint256)'   # call it N

# ③ Create an at-threshold spread (swap once on chain B to push spread ≥ minSpreadBps)
CHAIN=UNICHAIN AMOUNT_SPECIFIED=-10000000000000000000 \
  forge script script/DeployUniswap.s.sol:Swap --rpc-url $UNICHAIN_RPC_URL --private-key $PRIVATE_KEY --broadcast

# ④ Observe: spread reached threshold but nextOrderId is still N (blocked by the safety line, no new order)
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'spreadBps()(uint256)'      # ≥ minSpreadBps
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'nextOrderId()(uint256)'    # still N

# ⑤ Restore inventory via setInventory (also resets rebalanceNeeded)
cast send -r $LASNA_RPC_URL $REACTIVE_ADDR 'setInventory(uint256,uint256,uint256,uint256)' 100000000000000000000 100000000000000000000 100000000000000000000 100000000000000000000 --private-key $PRIVATE_KEY
```

### 8. Cooldown (idempotency layer 2) prevents re-triggering

```bash
# Prereq: ⑧ already setCooldown(120)
# ① Create a spread to trigger one order, record nextOrderId = N
CHAIN=UNICHAIN AMOUNT_SPECIFIED=-10000000000000000000 \
  forge script script/DeployUniswap.s.sol:Swap --rpc-url $UNICHAIN_RPC_URL --private-key $PRIVATE_KEY --broadcast
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'nextOrderId()(uint256)'   # call it N

# ② Within the cooldown (within 120s), create another spread → blocked by cooldown, nextOrderId stays N
CHAIN=SEPOLIA AMOUNT_SPECIFIED=-200000000000000000000 \
  forge script script/DeployUniswap.s.sol:Swap --rpc-url $SEPOLIA_RPC_URL --private-key $PRIVATE_KEY --broadcast --gas-estimate-multiplier 800
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'nextOrderId()(uint256)'   # still N

# ③ After the cooldown ends (wait 120s), create another spread → new order, nextOrderId = N+1
sleep 120
CHAIN=UNICHAIN AMOUNT_SPECIFIED=-10000000000000000000 \
  forge script script/DeployUniswap.s.sol:Swap --rpc-url $UNICHAIN_RPC_URL --private-key $PRIVATE_KEY --broadcast
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'nextOrderId()(uint256)'   # N+1
```

### 9. Source-log dedup (idempotency layer 1) — eventId generation

```bash
# ① Fire one swap so react() processes one log
CHAIN=SEPOLIA AMOUNT_SPECIFIED=-200000000000000000000 \
  forge script script/DeployUniswap.s.sol:Swap --rpc-url $SEPOLIA_RPC_URL --private-key $PRIVATE_KEY --broadcast --gas-estimate-multiplier 800

# ② Query the last processed eventId and its components
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'lastProcessedEventId()(bytes32)'   # non-zero = generated
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'lastReactTxHash()(uint256)'       # = the swap tx hash from ①
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'lastReactLogIndex()(uint256)'     # the Swap log index in that tx

# ③ Verify the eventId is recorded (processedEvents[eventId] == true)
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'processedEvents(bytes32)(bool)' <the lastProcessedEventId above>
# → true
```

> The exact eventId algorithm (`keccak256(abi.encode(chainId, txHash, logIndex))`) is covered by the local unit test `test_processed_event_recorded`; "same eventId is blocked" requires relaying the same log twice (not manually reproducible) and is covered by `test_duplicate_log_ignored`.

### 10. orderId replay protection (idempotency layer 3) — callback executedOrders boolean

```bash
# All commands below are cast call (read-only) reading the callback's executedOrders flag, NOT "executing twice".
# execute is gated by onlyServiceProvider (only the callback proxy can call), so an EOA cannot manually fire a second execution;
# here we only verify the precondition "executed → flagged".
# Note: the flag is keyed by "orderId × direction(isBuy)", so the original leg and the reverse leg don't collide.
cast call -r $SEPOLIA_RPC_URL  $SEPOLIA_CALLBACK_ADDR  'executedOrders(uint256,bool)(bool)' 0 true   # Sepolia buy leg
cast call -r $UNICHAIN_RPC_URL $UNICHAIN_CALLBACK_ADDR 'executedOrders(uint256,bool)(bool)' 0 false  # Unichain sell leg
# → true = that order in that direction has executed & is flagged; a real same-orderId same-direction replay would be rejected by require(!executedOrders)
```

> "Replay rejected" is covered by the local unit tests `test_execute_replay` (second same-direction call `revert("replay")`) and `test_execute_reverse_not_replay` (reverse direction is NOT wrongly blocked).

### 11. Single-leg state (PartialExecuted) — buy leg fails

Create **buy leg fails, sell leg succeeds**: the Sepolia callback (leg A buy) has **token1 balance 0** (reverts `insufficient inventory`), while the mirror pretends it has enough (to pass the safety line).

```bash
# Prereq 0: the Sepolia callback must have "token1 balance = 0" for the buy leg to fail.
#   If it already paid token1 in a previous order (has a balance now), redeploy the Sepolia callback first:
#   CHAIN=SEPOLIA forge script script/DeployUniswap.s.sol:DeployCallback --rpc-url $SEPOLIA_RPC_URL --private-key $PRIVATE_KEY --broadcast --gas-estimate-multiplier 800
#   → write SEPOLIA_CALLBACK_ADDR back into .env, then ⑥ re-bind

# Prereq 1: fund the Sepolia callback with token0 only (no token1), fund Unichain normally
cast send -r $SEPOLIA_RPC_URL $SEPOLIA_POOL_ADDR 'withdraw(address,uint256,uint256)' $SEPOLIA_CALLBACK_ADDR 100000000000000000000 0 --private-key $PRIVATE_KEY
cast send -r $UNICHAIN_RPC_URL $UNICHAIN_POOL_ADDR 'withdraw(address,uint256,uint256)' $UNICHAIN_CALLBACK_ADDR 100000000000000000000 100000000000000000000 --private-key $PRIVATE_KEY

# ① Set the mirror to 100 on both sides (the safety-line check reads the mirror, not the real balance)
cast send -r $LASNA_RPC_URL $REACTIVE_ADDR 'setInventory(uint256,uint256,uint256,uint256)' 100000000000000000000 100000000000000000000 100000000000000000000 100000000000000000000 --private-key $PRIVATE_KEY

# ② Create a spread to trigger (Sepolia cheaper → A buys, Unichain more expensive → B sells)
CHAIN=UNICHAIN AMOUNT_SPECIFIED=-10000000000000000000 \
  forge script script/DeployUniswap.s.sol:Swap --rpc-url $UNICHAIN_RPC_URL --private-key $PRIVATE_KEY --broadcast
CHAIN=SEPOLIA AMOUNT_SPECIFIED=-200000000000000000000 \
  forge script script/DeployUniswap.s.sol:Swap --rpc-url $SEPOLIA_RPC_URL --private-key $PRIVATE_KEY --broadcast --gas-estimate-multiplier 800

# ③ Wait 10–30s, query state → A buy reverted, B sell succeeded, order is PartialExecuted
#   orderId = the just-triggered order = nextOrderId - 1
N=$(cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'nextOrderId()(uint256)')
ORDER=$((N - 1))
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'tradeOrders(uint256)(uint256,uint8,uint256,uint256,uint256,uint256,uint256,uint256)' $ORDER
#  2nd value = 4 (PartialExecuted)
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'partialActive()(bool)'   # true
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'partialLegIsA()(bool)'   # false (B sell confirmed, A buy failed)
```

### 12. Slippage-relaxed retry of the buy leg (recoveryStage 0 → 1)

Continue from scenario 11 (leg A buy failed); after the timeout, retry the buy leg. First compare the initial vs relaxed minOut, then observe the retry.

```bash
# Prereq: ⑧ already setLegTimeout(60), setSlippageBps(100), setRetrySlippageBps(500)
# ① Compare slippage: buy-leg minOut at initial 1% vs relaxed 5%
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'previewMinOut(uint256,bool,uint256,uint256)' $SEPOLIA_CHAIN_ID true 10000000000000000000 100
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'previewMinOut(uint256,bool,uint256,uint256)' $SEPOLIA_CHAIN_ID true 10000000000000000000 500
# → the second value is smaller (5% is looser than 1%, allowing more slippage)

# ② After 60s, any new event triggers the timeout check → retry the failed buy leg (A, relaxed 5%)
sleep 60
CHAIN=SEPOLIA AMOUNT_SPECIFIED=-200000000000000000000 \
  forge script script/DeployUniswap.s.sol:Swap --rpc-url $SEPOLIA_RPC_URL --private-key $PRIVATE_KEY --broadcast --gas-estimate-multiplier 800
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'recoveryStage()(uint256)'  # 1 (retried the buy leg)

# ③ If the retry succeeded (leg A executed) → order status becomes 2 (Executed)
#    If still failed (A still has no token1) → continue to scenario 13
sleep 30
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'tradeOrders(uint256)(uint256,uint8,uint256,uint256,uint256,uint256,uint256,uint256)' $ORDER
```

### 13. Reverse buy-back recovery (recoveryStage 1 → 2)

Continue from scenario 12 (retry still failed); on the next timeout, reverse the confirmed leg (B sell → B buy, buying token0 back to restore the position).

```bash
# ① Wait 60s, trigger again → reverse: the confirmed B sell leg is bought back
sleep 60
CHAIN=SEPOLIA AMOUNT_SPECIFIED=-200000000000000000000 \
  forge script script/DeployUniswap.s.sol:Swap --rpc-url $SEPOLIA_RPC_URL --private-key $PRIVATE_KEY --broadcast --gas-estimate-multiplier 800
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'recoveryStage()(uint256)'  # 2 (reversed)

# ② After the reverse buy-back executes, the Unichain callback's lastIsBuy flips to true (B was sell false)
sleep 30
cast call -r $UNICHAIN_RPC_URL $UNICHAIN_CALLBACK_ADDR 'lastIsBuy()(bool)'    # true (reverse buy-back)
cast call -r $UNICHAIN_RPC_URL $UNICHAIN_CALLBACK_ADDR 'lastAmountOut()(uint256)'  # the token0 amount bought back

# ③ After the reverse receipt arrives → partialActive becomes false (recovery done); if the reverse also failed, wait 60s → give up (also false)
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'partialActive()(bool)'    # false
```

### 14. Latency measurement

```bash
# Timestamps at each node (Lasna block.timestamp)
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'lastChainATimestamp()(uint256)'   # T1: observed A swap
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'lastChainBTimestamp()(uint256)'   # T2: observed B swap
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'lastTriggeredAt()(uint256)'       # Tt: order triggered
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'lastOrderExecutedAtA()(uint256)'  # T3: received A OrderExecuted
cast call -r $LASNA_RPC_URL $REACTIVE_ADDR 'lastOrderExecutedAtB()(uint256)'  # T4: received B OrderExecuted

# Per-leg delays (seconds, with "trigger Tt" as the shared start; both legs' callbacks are dispatched at that moment):
#   Leg A execute + receipt  = T3 - Tt
#   Leg B execute + receipt  = T4 - Tt
# Note: the difference between T1/T2 (the two swaps' observation times) is the manual interval between sending the commands, not chain latency — don't include it.

# Callback-side execution time (target-chain clock, reference only, not used in the above differences)
cast call -r $SEPOLIA_RPC_URL  $SEPOLIA_CALLBACK_ADDR  'lastExecutedAt()(uint256)'
cast call -r $UNICHAIN_RPC_URL $UNICHAIN_CALLBACK_ADDR 'lastExecutedAt()(uint256)'
```

> Full design: [doc/single_leg_recovery.md](doc/single_leg_recovery.md); one real measurement: [doc/latency_results.md](doc/latency_results.md).

## FAQ

| Symptom | Cause | Fix |
|---|---|---|
| Price stays 0 | lREACT exhausted, subscription paused | Check `lastReactBlockNumber`; top up + `recover()` |
| Order created but callback not executed | callback's `_CALLBACK_SENDER` is the old reactive address | Redeploy callback (⑤) then ⑥ |
| callback execute returns `insufficient inventory` | callback not funded | Fund via DemoPool `withdraw` in ⑦ |
| Trigger blocked | safety line insufficient / spread below threshold | Check ⑧ params + scenario 2/7 |
| Leg A buy (zeroForOne=false) keeps reverting | `MAX_PRICE_LIMIT` used the open-interval upper bound `MAX_SQRT_RATIO` (inclusive bound reverts) | Use `MAX_SQRT_RATIO - 1` (fixed), redeploy callback |
| Leg A (Sepolia) buy out-of-gas | `gasLimit:1M` can't cover Sepolia community PoolManager ~1.1M per swap | Use 3M (`setCallbackGasLimit` adjustable), redeploy reactive |
| Inventory drained to 0 (didn't stop at safety line 10) | async race: Swap arrives before OrderExecuted, re-triggers on stale inventory | Set `setCooldown` > cross-chain latency, no re-trigger within cooldown |
| addLiquidity reverts | v4-core settlement interface | Adapted to `sync`→`transfer`→`settle()` |

## Balance recovery (no redeploy)

```bash
cast send -r $LASNA_RPC_URL $REACTIVE_ADDR 'recover()' --value 2000000000000000000 --private-key $PRIVATE_KEY
```

## Local tests

```bash
forge test   # 38 tests (35 unit + 3 fork)
```

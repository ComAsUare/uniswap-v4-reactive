// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { ISystemContract } from "@reactive/src/interfaces/ISystemContract.sol";
import { AbstractReactive } from "@reactive/src/base/AbstractReactive.sol";
import { ITradeOrder } from "./interfaces/ITradeOrder.sol";

/// @notice 两条链（Sepolia / Unichain Sepolia）跨链套利：
///         同时监听两条链的 V4 Swap 价格信号与两个回调合约的订单状态事件。
///         价格差出现时创建 TradeOrder 并触发两条链分别买入（便宜链）/卖出（贵链）。
contract UniswapReactive is AbstractReactive {
    event OrderCreated(uint256 indexed orderId, uint256 chainAPrice, uint256 chainBPrice);
    event ArbitrageTriggered(uint256 indexed orderId, uint256 buyChainId, uint256 sellChainId);
    event OrderStatusMirrored(uint256 indexed orderId, ITradeOrder.OrderStatus status);

    /// Swap(bytes32,address,int128,int128,uint160,uint128,int24,uint24)
    uint256 private constant SWAP_TOPIC_0 =
        0x40e9cecb9f5f1f1c5b9c97dec2917b7ee92e57ba5563708daca94dd84ad7112f;
    uint256 private constant DEX_FEE_BPS = 30; // 池费率 3000 pips = 0.3% = 30 bps，用于预期输出
    uint256 public constant ORDER_ACTIVATED_TOPIC_0 = uint256(keccak256("OrderActivated(uint256)"));
    uint256 public constant ORDER_EXECUTED_TOPIC_0 = uint256(keccak256("OrderExecuted(uint256,bool,uint256,uint256)"));
    uint256 public constant ORDER_TERMINATED_TOPIC_0 = uint256(keccak256("OrderTerminated(uint256)"));
    uint256 public constant ORDER_PAUSED_TOPIC_0 = uint256(keccak256("OrderPaused(uint256)"));
    uint256 public constant ORDER_RESUMED_TOPIC_0 = uint256(keccak256("OrderResumed(uint256)"));

    address public immutable OWNER;
    uint256 public immutable CHAIN_A_ID;
    address public immutable POOL_MANAGER_A;
    bytes32 public immutable POOL_ID_A;
    uint256 public immutable CHAIN_B_ID;
    address public immutable POOL_MANAGER_B;
    bytes32 public immutable POOL_ID_B;

    address public callbackA;
    address public callbackB;

    mapping(uint256 => ITradeOrder.TradeOrder) public tradeOrders;
    uint256 public nextOrderId;
    mapping(bytes32 => bool) public processedEvents; // 源链日志去重（chainId + txHash + logIndex）

    uint256 public cooldown; // 冷却时长（秒），owner 可设；值暂搁置，默认 0 = 不冷却
    uint256 public minSpreadBps; // 触发套利所需的最小相对价差（bps，1=0.01%）；0=任何价差都触发
    uint256 public capTrade; // 单次购买量（demo 固定；后续由链下按 Δx* 下发）
    uint256 public safetyLine; // 每条链每代币的最小库存（demo 固定）
    // 双边库存（Reactive 镜像：owner 初始化，_onCallbackEvent 按成交额更新）
    uint256 public inventory0_A;
    uint256 public inventory1_A;
    uint256 public inventory0_B;
    uint256 public inventory1_B;
    bool public rebalanceNeeded; // 安全线触及后置 true；operator 跨链调拨后 setInventory 重置
    uint256 public lastTriggeredAt; // 上次触发时间（在途 + 冷却共用）
    uint256 public executedCount; // 收到 OrderExecuted 的次数（两条链各一次，一轮套利 = +2）
    uint256 public callbackGasLimit; // 投递 callback 的 gasLimit；Sepolia 社区 PoolManager swap ~1.1M，默认 3M

    // ---- 滑点保护 ----
    uint256 public slippageBps; // 初始成交的滑点容忍（bps，100 = 1%）
    uint256 public retrySlippageBps; // 重试/反向复原的放宽滑点（bps，500 = 5%）

    // ---- 单边成交处理（一条腿成功、另一条腿失败）----
    uint256 public legTimeout; // 单边确认后等待另一条腿的超时（秒），0 = 不启用
    mapping(uint256 => bool) public legAExecuted; // orderId → 链 A 腿是否成交
    mapping(uint256 => bool) public legBExecuted; // orderId → 链 B 腿是否成交
    bool public partialActive; // 是否有在途单边成交
    uint256 public partialOrderId; // 单边成交的订单 id
    uint256 public partialAt; // 上次恢复动作的时间戳
    bool public partialLegIsA; // 已确认的腿（true=A，false=B）
    uint256 public recoveryStage; // 0=单边待另一腿 1=已重试失败腿 2=已反向复原
    uint256 public partialAmountOut; // 已确认腿的 amountOut（反向复原卖回的量）

    // ---- 链路测时（reactive 侧，Lasna block.timestamp）----
    uint256 public lastOrderExecutedAtA; // 收到链 A OrderExecuted 的时间
    uint256 public lastOrderExecutedAtB; // 收到链 B OrderExecuted 的时间

    // react() 调用观测（诊断用）：lastReactBlockNumber==0 表示 react 从未被调
    uint256 public lastReactBlockNumber;
    uint256 public lastReactChainId;
    uint256 public lastReactTopic0;
    uint256 public lastReactTopic1;
    address public lastReactContract;
    uint256 public lastReactTxHash; // 源链日志 txHash（eventId 组成之一，观测用）
    uint256 public lastReactLogIndex; // 源链日志 logIndex（eventId 组成之一，观测用）
    bytes32 public lastProcessedEventId; // 最近处理的 eventId（观测用）

    // 两条链最新快照（记录 reserves 变化 + 时间戳）
    uint256 public lastChainASqrtPriceX96;
    uint256 public lastChainALiquidity;
    uint256 public lastChainATimestamp;
    uint256 public lastChainBSqrtPriceX96;
    uint256 public lastChainBLiquidity;
    uint256 public lastChainBTimestamp;

    modifier onlyOwner() {
        require(msg.sender == OWNER, "not owner");
        _;
    }

    constructor(
        uint256 chainAId_,
        address poolManagerA_,
        bytes32 poolIdA_,
        uint256 chainBId_,
        address poolManagerB_,
        bytes32 poolIdB_
    ) payable {
        OWNER = msg.sender;
        CHAIN_A_ID = chainAId_;
        POOL_MANAGER_A = poolManagerA_;
        POOL_ID_A = poolIdA_;
        CHAIN_B_ID = chainBId_;
        POOL_MANAGER_B = poolManagerB_;
        POOL_ID_B = poolIdB_;
        callbackGasLimit = 3_000_000;
        slippageBps = 100; // 1% 初始滑点容忍
        retrySlippageBps = 500; // 5% 重试/反向放宽滑点

        SYSTEM.subscribe(CHAIN_A_ID, POOL_MANAGER_A, SWAP_TOPIC_0, uint256(POOL_ID_A), REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(CHAIN_B_ID, POOL_MANAGER_B, SWAP_TOPIC_0, uint256(POOL_ID_B), REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    /// 绑定链 A 回调并订阅其订单状态事件
    function setCallbackA(address callbackA_) external onlyOwner {
        require(callbackA_ != address(0), "zero callback");
        callbackA = callbackA_;
        _subscribeCallback(CHAIN_A_ID, callbackA_);
    }

    /// 绑定链 B 回调并订阅其订单状态事件
    function setCallbackB(address callbackB_) external onlyOwner {
        require(callbackB_ != address(0), "zero callback");
        callbackB = callbackB_;
        _subscribeCallback(CHAIN_B_ID, callbackB_);
    }

    /// 设置冷却时长（秒）。值暂搁置，待实测跨链延迟后再定。
    function setCooldown(uint256 cooldown_) external onlyOwner {
        cooldown = cooldown_;
    }

    /// 设置触发套利所需的最小相对价差（bps，1=0.01%）。由链下脚本计算后下发。
    function setMinSpreadBps(uint256 minSpreadBps_) external onlyOwner {
        minSpreadBps = minSpreadBps_;
    }

    /// 设置单次购买量（token0 数量）。demo 固定，后续由链下按 Δx* 下发。
    function setCapTrade(uint256 capTrade_) external onlyOwner {
        capTrade = capTrade_;
    }

    /// 设置每条链每代币的最小库存（安全线）。
    function setSafetyLine(uint256 safetyLine_) external onlyOwner {
        safetyLine = safetyLine_;
    }

    /// 设置投递 callback 的 gasLimit（默认 3M；Sepolia 社区 PoolManager 每笔 swap ~1.1M）。
    function setCallbackGasLimit(uint256 gasLimit_) external onlyOwner {
        callbackGasLimit = gasLimit_;
    }

    /// 设置单边成交后的超时（秒）：超时后先重试失败腿，再超时则反向复原已成交腿。0 = 不启用。
    function setLegTimeout(uint256 legTimeout_) external onlyOwner {
        legTimeout = legTimeout_;
    }

    /// 设置初始成交的滑点容忍（bps，100 = 1%）。
    function setSlippageBps(uint256 slippageBps_) external onlyOwner {
        slippageBps = slippageBps_;
    }

    /// 设置重试/反向复原的放宽滑点（bps，500 = 5%）。
    function setRetrySlippageBps(uint256 retrySlippageBps_) external onlyOwner {
        retrySlippageBps = retrySlippageBps_;
    }

    /// 初始化双边库存（owner 设置，与 callback 实际持仓一致）。
    function setInventory(uint256 i0A, uint256 i1A, uint256 i0B, uint256 i1B) external onlyOwner {
        inventory0_A = i0A;
        inventory1_A = i1A;
        inventory0_B = i0B;
        inventory1_B = i1B;
        rebalanceNeeded = false;
    }

    /// 当前相对价差（bps）：|priceX192_A - priceX192_B| / min(...) × 10000
    function spreadBps() public view returns (uint256) {
        uint256 pa = uint256(lastChainASqrtPriceX96) * uint256(lastChainASqrtPriceX96);
        uint256 pb = uint256(lastChainBSqrtPriceX96) * uint256(lastChainBSqrtPriceX96);
        uint256 diff = pa > pb ? pa - pb : pb - pa;
        uint256 base = pa < pb ? pa : pb;
        return diff * 10000 / base;
    }

    /// 预览某条链、某方向、某输入量在当前价格 + 给定滑点下的 minOut（owner 调试用）。
    function previewMinOut(uint256 chainId_, bool isBuy_, uint256 amountIn_, uint256 slippageBps_)
        external
        view
        returns (uint256)
    {
        return _minOut(chainId_, isBuy_, amountIn_, slippageBps_);
    }

    /// 余额不足导致订阅暂停时，充值后调用：还清债务 + 重新订阅。
    function recover() external payable onlyOwner {
        _coverDebt();
        SYSTEM.subscribe(CHAIN_A_ID, POOL_MANAGER_A, SWAP_TOPIC_0, uint256(POOL_ID_A), REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(CHAIN_B_ID, POOL_MANAGER_B, SWAP_TOPIC_0, uint256(POOL_ID_B), REACTIVE_IGNORE, REACTIVE_IGNORE);
        if (callbackA != address(0)) _subscribeCallback(CHAIN_A_ID, callbackA);
        if (callbackB != address(0)) _subscribeCallback(CHAIN_B_ID, callbackB);
    }

    function _subscribeCallback(uint256 chainId_, address cb_) internal {
        SYSTEM.subscribe(chainId_, cb_, ORDER_ACTIVATED_TOPIC_0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(chainId_, cb_, ORDER_EXECUTED_TOPIC_0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(chainId_, cb_, ORDER_TERMINATED_TOPIC_0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(chainId_, cb_, ORDER_PAUSED_TOPIC_0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(chainId_, cb_, ORDER_RESUMED_TOPIC_0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    // ---- 分流：不同订阅走不同分支 ----

    function react(LogRecord calldata log_) external onlySystem {
        // 第 1 层幂等：源链日志去重。同一条日志被中继重放时直接忽略，不重复处理。
        bytes32 eventId = keccak256(abi.encode(log_.chainId, log_.txHash, log_.logIndex));
        if (processedEvents[eventId]) return;
        processedEvents[eventId] = true;

        lastReactBlockNumber = block.number;
        lastReactChainId = log_.chainId;
        lastReactTopic0 = log_.topic0;
        lastReactTopic1 = log_.topic1;
        lastReactContract = log_.contractAddress;
        lastReactTxHash = log_.txHash;
        lastReactLogIndex = log_.logIndex;
        lastProcessedEventId = eventId;

        if (log_.chainId == CHAIN_A_ID && log_.contractAddress == POOL_MANAGER_A && log_.topic0 == SWAP_TOPIC_0) {
            _onChainASwap(log_);
        } else if (
            log_.chainId == CHAIN_B_ID && log_.contractAddress == POOL_MANAGER_B && log_.topic0 == SWAP_TOPIC_0
        ) {
            _onChainBSwap(log_);
        } else if (log_.chainId == CHAIN_A_ID && log_.contractAddress == callbackA) {
            _onCallbackEvent(log_);
        } else if (log_.chainId == CHAIN_B_ID && log_.contractAddress == callbackB) {
            _onCallbackEvent(log_);
        }

        // 单边成交超时检查：在任意新事件到达时惰性触发（重试失败腿 / 反向复原）
        _checkPartialTimeout();
    }

    // ---- 价格监控 + 快照 ----

    function _onChainASwap(LogRecord calldata log_) internal {
        if (bytes32(log_.topic1) != POOL_ID_A) return;
        (, , uint160 sqrtPriceX96, uint128 liquidity, , ) =
            abi.decode(log_.data, (int128, int128, uint160, uint128, int24, uint24));
        lastChainASqrtPriceX96 = uint256(sqrtPriceX96);
        lastChainALiquidity = uint256(liquidity);
        lastChainATimestamp = block.timestamp;
        _maybeArbitrage();
    }

    function _onChainBSwap(LogRecord calldata log_) internal {
        if (bytes32(log_.topic1) != POOL_ID_B) return;
        (, , uint160 sqrtPriceX96, uint128 liquidity, , ) =
            abi.decode(log_.data, (int128, int128, uint160, uint128, int24, uint24));
        lastChainBSqrtPriceX96 = uint256(sqrtPriceX96);
        lastChainBLiquidity = uint256(liquidity);
        lastChainBTimestamp = block.timestamp;
        _maybeArbitrage();
    }

    function _maybeArbitrage() internal {
        if (callbackA == address(0) || callbackB == address(0)) return;
        if (lastChainASqrtPriceX96 == 0 || lastChainBSqrtPriceX96 == 0) return; // 两条链都观察到价格
        if (lastChainASqrtPriceX96 == lastChainBSqrtPriceX96) return; // 无价差
        if (spreadBps() < minSpreadBps) return; // 未达最小价差阈值
        // 最近一单被 owner Paused/Terminated → 不触发
        if (nextOrderId > 0) {
            ITradeOrder.OrderStatus s = tradeOrders[nextOrderId - 1].status;
            if (s == ITradeOrder.OrderStatus.Paused || s == ITradeOrder.OrderStatus.Terminated) return;
        }
        // 冷却中（在途 + 冷却）→ 不触发；首次触发 lastTriggeredAt==0 不拦
        if (lastTriggeredAt > 0 && block.timestamp < lastTriggeredAt + cooldown) return;

        // 库存安全线检查（demo 简化：价格≈1，所需 = capTrade）
        uint256 amount = capTrade;
        if (lastChainASqrtPriceX96 < lastChainBSqrtPriceX96) {
            if (inventory1_A < safetyLine + amount) return; // 链 A 买需付 token1
            if (inventory0_B < safetyLine + amount) return; // 链 B 卖需有 token0
        } else {
            if (inventory1_B < safetyLine + amount) return;
            if (inventory0_A < safetyLine + amount) return;
        }

        uint256 orderId = nextOrderId++;
        tradeOrders[orderId] = ITradeOrder.TradeOrder({
            id: orderId,
            status: ITradeOrder.OrderStatus.Active,
            chainASqrtPriceX96: lastChainASqrtPriceX96,
            chainALiquidity: lastChainALiquidity,
            chainATimestamp: lastChainATimestamp,
            chainBSqrtPriceX96: lastChainBSqrtPriceX96,
            chainBLiquidity: lastChainBLiquidity,
            chainBTimestamp: lastChainBTimestamp
        });
        lastTriggeredAt = block.timestamp;

        emit OrderCreated(orderId, lastChainASqrtPriceX96, lastChainBSqrtPriceX96);

        // 便宜链买入，贵链卖出
        if (lastChainASqrtPriceX96 < lastChainBSqrtPriceX96) {
            _fireExecute(orderId, CHAIN_A_ID, callbackA, true, amount, slippageBps);
            _fireExecute(orderId, CHAIN_B_ID, callbackB, false, amount, slippageBps);
            emit ArbitrageTriggered(orderId, CHAIN_A_ID, CHAIN_B_ID);
        } else {
            _fireExecute(orderId, CHAIN_B_ID, callbackB, true, amount, slippageBps);
            _fireExecute(orderId, CHAIN_A_ID, callbackA, false, amount, slippageBps);
            emit ArbitrageTriggered(orderId, CHAIN_B_ID, CHAIN_A_ID);
        }
    }

    /// 全区间池的预期输出（近似，含 0.3% 手续费）。
    function _expectedOut(uint256 sqrtPriceX96_, uint256 liquidity_, bool isBuy_, uint256 amountIn_)
        internal
        pure
        returns (uint256)
    {
        uint256 x = liquidity_ * (1 << 96) / sqrtPriceX96_; // token0 储备
        uint256 y = liquidity_ * sqrtPriceX96_ / (1 << 96); // token1 储备
        uint256 gross;
        if (isBuy_) {
            gross = x * amountIn_ / (y + amountIn_); // 买 token0：付 token1，收 token0
        } else {
            gross = y * amountIn_ / (x + amountIn_); // 卖 token0：付 token0，收 token1
        }
        return gross * (10000 - DEX_FEE_BPS) / 10000; // 扣 0.3% 手续费
    }

    /// 按链、方向、输入量 + 滑点容忍计算 minOut（预期输出 × (1 - 滑点)）。
    function _minOut(uint256 chainId_, bool isBuy_, uint256 amountIn_, uint256 slippageBps_)
        internal
        view
        returns (uint256)
    {
        (uint256 p, uint256 l) = chainId_ == CHAIN_A_ID
            ? (lastChainASqrtPriceX96, lastChainALiquidity)
            : (lastChainBSqrtPriceX96, lastChainBLiquidity);
        uint256 expected = _expectedOut(p, l, isBuy_, amountIn_);
        return expected * (10000 - slippageBps_) / 10000;
    }

    function _fireExecute(
        uint256 orderId_,
        uint256 chainId_,
        address cb_,
        bool isBuy_,
        uint256 amount_,
        uint256 slippageBps_
    ) internal {
        uint256 minOut = _minOut(chainId_, isBuy_, amount_, slippageBps_);
        bytes memory payload =
            abi.encodeWithSignature("execute(address,uint256,bool,uint256,uint256)", address(0), orderId_, isBuy_, amount_, minOut);
        // gasLimit 必须盖过目标链 callback 的 execute 实际 gas：Sepolia 社区 PoolManager 每笔 swap ~1.1M，
        // 实测 execute 约 1.04M~1.14M；Unichain 轻（~0.15M）。默认 3M 留余量（含冷存储 + proxy 转发）。
        SYSTEM.requestCallbackV_1_0(
            ISystemContract.CallbackConfiguration_V_1_0({
                chainId: chainId_,
                recipient: cb_,
                gasLimit: uint64(callbackGasLimit),
                payload: payload
            })
        );
    }

    // ---- 订单状态镜像 ----

    function _onCallbackEvent(LogRecord calldata log_) internal {
        uint256 orderId = uint256(log_.topic1);
        ITradeOrder.TradeOrder storage o = tradeOrders[orderId];
        o.id = orderId;

        ITradeOrder.OrderStatus s;
        if (log_.topic0 == ORDER_ACTIVATED_TOPIC_0) {
            s = ITradeOrder.OrderStatus.Active;
        } else if (log_.topic0 == ORDER_EXECUTED_TOPIC_0) {
            executedCount++;
            (bool isBuy, uint256 amountIn, uint256 amountOut) = abi.decode(log_.data, (bool, uint256, uint256));

            bool isA = log_.chainId == CHAIN_A_ID;
            // 链路测时：记录收到 OrderExecuted 的时间（Lasna block.timestamp）
            if (isA) lastOrderExecutedAtA = block.timestamp;
            else lastOrderExecutedAtB = block.timestamp;

            // 库存镜像
            if (isA) {
                if (isBuy) {
                    inventory0_A += amountOut;
                    inventory1_A -= amountIn;
                } else {
                    inventory0_A -= amountIn;
                    inventory1_A += amountOut;
                }
            } else {
                if (isBuy) {
                    inventory0_B += amountOut;
                    inventory1_B -= amountIn;
                } else {
                    inventory0_B -= amountIn;
                    inventory1_B += amountOut;
                }
            }

            // 判断是否为反向复原回执（方向与原腿相反）
            bool aIsBuy = _aIsBuy(orderId);
            bool isReverse = isA ? (isBuy != aIsBuy) : (isBuy == aIsBuy);

            if (isReverse) {
                // 反向复原回执 → 复原完成（库存已在上面的通用逻辑里更新）
                s = ITradeOrder.OrderStatus.PartialExecuted; // 从未完整成交
                if (partialActive && partialOrderId == orderId) partialActive = false;
            } else {
                // 原方向腿回执 → 腿确认 + 状态推进
                if (isA) legAExecuted[orderId] = true;
                else legBExecuted[orderId] = true;

                if (legAExecuted[orderId] && legBExecuted[orderId]) {
                    s = ITradeOrder.OrderStatus.Executed;
                    if (partialActive && partialOrderId == orderId) partialActive = false;
                } else {
                    s = ITradeOrder.OrderStatus.PartialExecuted;
                    if (!partialActive) {
                        partialActive = true;
                        partialOrderId = orderId;
                        partialAt = block.timestamp;
                        partialLegIsA = isA;
                        recoveryStage = 0;
                        partialAmountOut = amountOut;
                    }
                }
            }

            _checkRebalance();
        } else if (log_.topic0 == ORDER_TERMINATED_TOPIC_0) {
            s = ITradeOrder.OrderStatus.Terminated;
        } else if (log_.topic0 == ORDER_PAUSED_TOPIC_0) {
            s = ITradeOrder.OrderStatus.Paused;
        } else if (log_.topic0 == ORDER_RESUMED_TOPIC_0) {
            s = ITradeOrder.OrderStatus.Active;
        } else {
            return; // 未知 topic0，忽略
        }
        o.status = s;
        emit OrderStatusMirrored(orderId, s);
    }

    /// 库存跌破安全线时置 rebalanceNeeded（operator 跨链调拨后 setInventory 重置）。
    function _checkRebalance() internal {
        if (
            inventory0_A < safetyLine || inventory1_A < safetyLine || inventory0_B < safetyLine || inventory1_B < safetyLine
        ) {
            rebalanceNeeded = true;
        }
    }

    /// 单边成交超时处理（三阶段）：
    ///   阶段0 超时 → 重试失败腿（原方向，放宽滑点）
    ///   阶段1 超时 → 反向复原已成交腿（反方向，卖回 amountOut）
    ///   阶段2 超时 → 反向也失败，放弃（结束单边处理）
    function _checkPartialTimeout() internal {
        if (!partialActive) return;
        if (legTimeout == 0) return;
        if (block.timestamp <= partialAt + legTimeout) return;

        uint256 orderId = partialOrderId;
        bool aIsBuy = _aIsBuy(orderId);

        if (recoveryStage == 0) {
            // 第一次超时：重试失败腿（原方向，放宽滑点）
            if (partialLegIsA) {
                _fireExecute(orderId, CHAIN_B_ID, callbackB, !aIsBuy, capTrade, retrySlippageBps); // B 原方向
            } else {
                _fireExecute(orderId, CHAIN_A_ID, callbackA, aIsBuy, capTrade, retrySlippageBps); // A 原方向
            }
            recoveryStage = 1;
            partialAt = block.timestamp; // 重置超时，等重试结果
        } else if (recoveryStage == 1) {
            // 第二次超时：反向复原已成交腿（反方向，卖回 amountOut，承受交易摩擦）
            if (partialLegIsA) {
                _fireExecute(orderId, CHAIN_A_ID, callbackA, !aIsBuy, partialAmountOut, retrySlippageBps); // A 反向
            } else {
                _fireExecute(orderId, CHAIN_B_ID, callbackB, aIsBuy, partialAmountOut, retrySlippageBps); // B 反向
            }
            recoveryStage = 2;
            partialAt = block.timestamp; // 重置超时，等反向结果
        } else {
            // 第三次超时：反向也失败，放弃
            partialActive = false;
        }
    }

    /// 订单建单时链 A 是否为买腿（A 便宜 → A 买 token0）。
    function _aIsBuy(uint256 orderId_) internal view returns (bool) {
        ITradeOrder.TradeOrder storage o = tradeOrders[orderId_];
        return o.chainASqrtPriceX96 < o.chainBSqrtPriceX96;
    }
}

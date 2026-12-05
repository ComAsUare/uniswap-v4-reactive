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
    uint256 public constant ORDER_ACTIVATED_TOPIC_0 = uint256(keccak256("OrderActivated(uint256)"));
    uint256 public constant ORDER_EXECUTED_TOPIC_0 = uint256(keccak256("OrderExecuted(uint256)"));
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

    uint256 public cooldown; // 冷却时长（秒），owner 可设；值暂搁置，默认 0 = 不冷却
    uint256 public lastTriggeredAt; // 上次触发时间（在途 + 冷却共用）
    uint256 public executedCount; // 收到 OrderExecuted 的次数（两条链各一次，一轮套利 = +2）

    // react() 调用观测（诊断用）：lastReactBlockNumber==0 表示 react 从未被调
    uint256 public lastReactBlockNumber;
    uint256 public lastReactChainId;
    uint256 public lastReactTopic0;
    uint256 public lastReactTopic1;
    address public lastReactContract;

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
        lastReactBlockNumber = block.number;
        lastReactChainId = log_.chainId;
        lastReactTopic0 = log_.topic0;
        lastReactTopic1 = log_.topic1;
        lastReactContract = log_.contractAddress;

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
        // 最近一单被 owner Paused/Terminated → 不触发
        if (nextOrderId > 0) {
            ITradeOrder.OrderStatus s = tradeOrders[nextOrderId - 1].status;
            if (s == ITradeOrder.OrderStatus.Paused || s == ITradeOrder.OrderStatus.Terminated) return;
        }
        // 冷却中（在途 + 冷却）→ 不触发；首次触发 lastTriggeredAt==0 不拦
        if (lastTriggeredAt > 0 && block.timestamp < lastTriggeredAt + cooldown) return;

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
            _fireExecute(orderId, CHAIN_A_ID, callbackA, true);
            _fireExecute(orderId, CHAIN_B_ID, callbackB, false);
            emit ArbitrageTriggered(orderId, CHAIN_A_ID, CHAIN_B_ID);
        } else {
            _fireExecute(orderId, CHAIN_B_ID, callbackB, true);
            _fireExecute(orderId, CHAIN_A_ID, callbackA, false);
            emit ArbitrageTriggered(orderId, CHAIN_B_ID, CHAIN_A_ID);
        }
    }

    function _fireExecute(uint256 orderId_, uint256 chainId_, address cb_, bool isBuy_) internal {
        bytes memory payload = abi.encodeWithSignature("execute(address,uint256,bool)", address(0), orderId_, isBuy_);
        SYSTEM.requestCallbackV_1_0(
            ISystemContract.CallbackConfiguration_V_1_0({
                chainId: chainId_,
                recipient: cb_,
                gasLimit: 1_000_000,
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
            s = ITradeOrder.OrderStatus.Executed;
            executedCount++;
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
}

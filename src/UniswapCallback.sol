// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { AbstractCallback } from "@reactive/src/base/AbstractCallback.sol";
import { ITradeOrder } from "./interfaces/ITradeOrder.sol";

/// @notice 目标链回调：持有与 Reactive 一致的 TradeOrder 结构。
///         owner 调用 activate/pause/resume/terminate 修改状态并广播事件（Reactive 订阅镜像）；
///         Reactive 触发 execute 执行买入/卖出（真实 V4 交换后续加）。
contract UniswapCallback is AbstractCallback {
    event OrderActivated(uint256 indexed orderId);
    event OrderExecuted(uint256 indexed orderId);
    event OrderTerminated(uint256 indexed orderId);
    event OrderPaused(uint256 indexed orderId);
    event OrderResumed(uint256 indexed orderId);

    address public immutable OWNER;
    mapping(uint256 => ITradeOrder.TradeOrder) public tradeOrders;

    uint256 public lastExecutedOrderId;
    bool public lastIsBuy;
    uint256 public lastExecutedAt;

    modifier onlyOwner() {
        require(msg.sender == OWNER, "not owner");
        _;
    }

    constructor(IPayable proxy_, address reactive_) payable AbstractCallback(proxy_, reactive_) {
        OWNER = msg.sender;
    }

    function activateOrder(uint256 orderId_) external onlyOwner {
        tradeOrders[orderId_] = ITradeOrder.TradeOrder({
            id: orderId_,
            status: ITradeOrder.OrderStatus.Active,
            chainASqrtPriceX96: 0,
            chainALiquidity: 0,
            chainATimestamp: 0,
            chainBSqrtPriceX96: 0,
            chainBLiquidity: 0,
            chainBTimestamp: 0
        });
        emit OrderActivated(orderId_);
    }

    function pauseOrder(uint256 orderId_) external onlyOwner {
        tradeOrders[orderId_].id = orderId_;
        tradeOrders[orderId_].status = ITradeOrder.OrderStatus.Paused;
        emit OrderPaused(orderId_);
    }

    function resumeOrder(uint256 orderId_) external onlyOwner {
        tradeOrders[orderId_].id = orderId_;
        tradeOrders[orderId_].status = ITradeOrder.OrderStatus.Active;
        emit OrderResumed(orderId_);
    }

    function terminateOrder(uint256 orderId_) external onlyOwner {
        tradeOrders[orderId_].id = orderId_;
        tradeOrders[orderId_].status = ITradeOrder.OrderStatus.Terminated;
        emit OrderTerminated(orderId_);
    }

    /// Reactive 触发：执行套利（当前先记录并广播已执行，真实 V4 swap 后续加）。
    function execute(address reactive_, uint256 orderId_, bool isBuy_) external onlyServiceProvider onlyCallbackSender(reactive_) {
        tradeOrders[orderId_].id = orderId_;
        tradeOrders[orderId_].status = ITradeOrder.OrderStatus.Executed;
        lastExecutedOrderId = orderId_;
        lastIsBuy = isBuy_;
        lastExecutedAt = block.timestamp;

        // TODO: 真实 V4 买卖（unlock → swap → settle/take）加在这里。

        emit OrderExecuted(orderId_);
    }
}

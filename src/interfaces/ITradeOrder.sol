// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

/// @notice 跨链套利订单的共享数据结构：Reactive 与两个 Callback 各自持有同一份定义，
///         避免两处 struct 定义漂移。enum 必须放在 interface 内（Solidity 不允许文件级 enum）。
interface ITradeOrder {
    enum OrderStatus { Active, Paused, Executed, Terminated, PartialExecuted }

    /// 每条链记录最近一次 Swap 的 sqrtPriceX96 与 liquidity（决定可买卖量）+ 时间戳。
    struct TradeOrder {
        uint256 id;
        OrderStatus status;
        uint256 chainASqrtPriceX96;
        uint256 chainALiquidity;
        uint256 chainATimestamp;
        uint256 chainBSqrtPriceX96;
        uint256 chainBLiquidity;
        uint256 chainBTimestamp;
    }
}

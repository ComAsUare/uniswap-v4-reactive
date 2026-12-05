// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { AbstractCallback } from "@reactive/src/base/AbstractCallback.sol";
import { ITradeOrder } from "./interfaces/ITradeOrder.sol";

interface IPoolManager {
    struct PoolKey {
        address currency0;
        address currency1;
        uint24 fee;
        int24 tickSpacing;
        address hooks;
    }
    struct SwapParams {
        bool zeroForOne;
        int256 amountSpecified;
        uint160 sqrtPriceLimitX96;
    }

    function unlock(bytes calldata data) external returns (bytes memory);
    function swap(PoolKey calldata key, SwapParams calldata params, bytes calldata hookData)
        external
        returns (int256 swapDelta);
    function sync(address currency) external;
    function settle() external payable returns (uint256 paid);
    function take(address currency, address to, uint256 amount) external;
}

interface IERC20 {
    function balanceOf(address) external view returns (uint256);
    function transfer(address to, uint256 value) external returns (bool);
    function approve(address spender, uint256 value) external returns (bool);
}

/// @notice 目标链回调：持有与 Reactive 一致的 TradeOrder 结构。
///         owner 调用 activate/pause/resume/terminate 修改状态并广播事件（Reactive 订阅镜像）；
///         Reactive 触发 execute 执行真实 V4 买入/卖出，并把实际成交额放进 OrderExecuted（供 Reactive 镜像库存）。
contract UniswapCallback is AbstractCallback {
    event OrderActivated(uint256 indexed orderId);
    event OrderExecuted(uint256 indexed orderId, bool isBuy, uint256 amountIn, uint256 amountOut);
    event OrderTerminated(uint256 indexed orderId);
    event OrderPaused(uint256 indexed orderId);
    event OrderResumed(uint256 indexed orderId);

    uint160 private constant MIN_PRICE_LIMIT = 4295128740; // MIN_SQRT_PRICE + 1
    uint160 private constant MAX_PRICE_LIMIT = 1461446703485210103287273052203988822378723970341; // MAX_SQRT_PRICE - 1（上限开区间，含 MAX 会 revert）

    address public immutable OWNER;
    IPoolManager public immutable POOL_MANAGER;
    address public immutable TOKEN0;
    address public immutable TOKEN1;
    IPoolManager.PoolKey public poolKey;

    mapping(uint256 => ITradeOrder.TradeOrder) public tradeOrders;
    // 第 3 层幂等：按 orderId × 方向 防重放。原腿和反向腿是同一 orderId、相反方向，必须分开记，
    // 否则反向复原会被误判成重放而 revert("replay")。
    mapping(uint256 => mapping(bool => bool)) public executedOrders;

    uint256 public lastExecutedOrderId;
    bool public lastIsBuy;
    uint256 public lastAmountIn;
    uint256 public lastAmountOut;
    uint256 public lastExecutedAt;

    // swap 期间临时记录（unlockCallback 写，execute 读）
    uint256 private _pendingAmount;
    bool private _pendingZeroForOne;
    uint256 private _swapAmountIn;
    uint256 private _swapAmountOut;

    modifier onlyOwner() {
        require(msg.sender == OWNER, "not owner");
        _;
    }

    constructor(
        IPayable proxy_,
        address reactive_,
        address poolManager_,
        address token0_,
        address token1_,
        uint24 fee_,
        int24 tickSpacing_
    ) payable AbstractCallback(proxy_, reactive_) {
        OWNER = msg.sender;
        POOL_MANAGER = IPoolManager(poolManager_);
        (TOKEN0, TOKEN1) = token0_ < token1_ ? (token0_, token1_) : (token1_, token0_);
        poolKey = IPoolManager.PoolKey(TOKEN0, TOKEN1, fee_, tickSpacing_, address(0));
        IERC20(TOKEN0).approve(address(POOL_MANAGER), type(uint256).max);
        IERC20(TOKEN1).approve(address(POOL_MANAGER), type(uint256).max);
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

    /// Reactive 触发：执行真实 V4 买入/卖出。
    /// isBuy=true 买入 token0（付 token1，zeroForOne=false）；isBuy=false 卖出 token0（付 token0，zeroForOne=true）。
    function execute(address reactive_, uint256 orderId_, bool isBuy_, uint256 amount_, uint256 minOut_)
        external
        onlyServiceProvider
        onlyCallbackSender(reactive_)
    {
        // 第 3 层幂等：同一 orderId + 同一方向防重放（中继重试同一条指令时直接拒绝）。
        // 置位在 swap 之前；若后续 revert，整个事务回滚，标记也回滚，失败后仍可重试。
        require(!executedOrders[orderId_][isBuy_], "replay");
        executedOrders[orderId_][isBuy_] = true;

        // 本链库存校验（付出去的那条腿必须有库存）
        address payToken = isBuy_ ? TOKEN1 : TOKEN0;
        require(IERC20(payToken).balanceOf(address(this)) >= amount_, "insufficient inventory");

        bool zeroForOne = !isBuy_;
        _pendingAmount = amount_;
        _pendingZeroForOne = zeroForOne;
        _swapAmountIn = 0;
        _swapAmountOut = 0;

        uint160 limit = zeroForOne ? MIN_PRICE_LIMIT : MAX_PRICE_LIMIT;
        POOL_MANAGER.unlock(abi.encode(zeroForOne, limit));

        uint256 amountIn = _swapAmountIn;
        uint256 amountOut = _swapAmountOut;

        // 滑点保护（minOut 后续接入，当前 0 不校验）
        if (minOut_ > 0) require(amountOut >= minOut_, "slippage");

        tradeOrders[orderId_].id = orderId_;
        tradeOrders[orderId_].status = ITradeOrder.OrderStatus.Executed;
        lastExecutedOrderId = orderId_;
        lastIsBuy = isBuy_;
        lastAmountIn = amountIn;
        lastAmountOut = amountOut;
        lastExecutedAt = block.timestamp;

        emit OrderExecuted(orderId_, isBuy_, amountIn, amountOut);
    }

    /// PoolManager 回调：执行 swap 并结算。
    function unlockCallback(bytes calldata data_) external returns (bytes memory) {
        require(msg.sender == address(POOL_MANAGER), "not pm");
        (bool zfo, uint160 limit) = abi.decode(data_, (bool, uint160));

        int256 delta = POOL_MANAGER.swap(
            poolKey, IPoolManager.SwapParams(zfo, -int256(_pendingAmount), limit), ""
        );
        _settleTake(delta);

        int128 a0 = int128(delta >> 128);
        int128 a1 = int128(int256(delta << 128) >> 128);
        if (zfo) {
            // token0 → token1：付 token0、收 token1
            _swapAmountIn = uint256(-int256(a0));
            _swapAmountOut = uint256(int256(a1));
        } else {
            // token1 → token0：付 token1、收 token0
            _swapAmountIn = uint256(-int256(a1));
            _swapAmountOut = uint256(int256(a0));
        }
        return "";
    }

    function _settleTake(int256 delta_) internal {
        int128 amount0 = int128(delta_ >> 128);
        int128 amount1 = int128(int256(delta_ << 128) >> 128);
        if (amount0 < 0) {
            POOL_MANAGER.sync(TOKEN0);
            IERC20(TOKEN0).transfer(address(POOL_MANAGER), uint256(-int256(amount0)));
            POOL_MANAGER.settle();
        }
        if (amount1 < 0) {
            POOL_MANAGER.sync(TOKEN1);
            IERC20(TOKEN1).transfer(address(POOL_MANAGER), uint256(-int256(amount1)));
            POOL_MANAGER.settle();
        }
        if (amount0 > 0) POOL_MANAGER.take(TOKEN0, address(this), uint256(int256(amount0)));
        if (amount1 > 0) POOL_MANAGER.take(TOKEN1, address(this), uint256(int256(amount1)));
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test } from "forge-std/Test.sol";
import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { ITradeOrder } from "../src/interfaces/ITradeOrder.sol";
import { UniswapReactive } from "../src/UniswapReactive.sol";

contract UniswapReactiveTest is Test {
    address constant SYSTEM = 0x8888888888888888888888888888888888888888;
    uint256 constant CHAIN_A_ID = 11155111; // Sepolia
    uint256 constant CHAIN_B_ID = 1301; // Unichain Sepolia
    address constant PM_A = 0xE03A1074c86CFeDd5C142C4F04F1a1536e203543;
    address constant PM_B = address(0xB0B2);
    uint256 constant SWAP_TOPIC_0 = 0x40e9cecb9f5f1f1c5b9c97dec2917b7ee92e57ba5563708daca94dd84ad7112f;
    uint256 constant ORDER_EXECUTED_TOPIC_0 = uint256(keccak256("OrderExecuted(uint256,bool,uint256,uint256)"));
    uint256 constant ORDER_PAUSED_TOPIC_0 = uint256(keccak256("OrderPaused(uint256)"));
    uint256 constant ORDER_TERMINATED_TOPIC_0 = uint256(keccak256("OrderTerminated(uint256)"));
    uint160 constant SQRT_PRICE = 79228162514264337593543950336; // 2^96, price=1

    bytes32 poolIdA = keccak256("pool-a");
    bytes32 poolIdB = keccak256("pool-b");
    address callbackA = address(0xCA11A);
    address callbackB = address(0xCA11B);

    UniswapReactive r;

    function setUp() public {
        MockSystem mock = new MockSystem();
        vm.etch(SYSTEM, address(mock).code);
        r = new UniswapReactive(CHAIN_A_ID, PM_A, poolIdA, CHAIN_B_ID, PM_B, poolIdB);
    }

    function _status(uint256 id) internal view returns (uint256) {
        (, ITradeOrder.OrderStatus s, , , , , , ) = r.tradeOrders(id);
        return uint256(s);
    }

    function _chainAPrice(uint256 id) internal view returns (uint256) {
        (, , uint256 v, , , , , ) = r.tradeOrders(id);
        return v;
    }

    function _chainBPrice(uint256 id) internal view returns (uint256) {
        (, , , , , uint256 v, , ) = r.tradeOrders(id);
        return v;
    }

    function _orderId(uint256 id) internal view returns (uint256) {
        (uint256 v, , , , , , , ) = r.tradeOrders(id);
        return v;
    }

    function _swapLog(
        uint256 chainId,
        address pm,
        bytes32 poolId,
        uint160 sqrtPrice,
        uint256 txHash
    ) internal pure returns (IReactive.LogRecord memory) {
        return IReactive.LogRecord({
            chainId: chainId,
            contractAddress: pm,
            topic0: SWAP_TOPIC_0,
            topic1: uint256(poolId),
            topic2: 0,
            topic3: 0,
            data: abi.encode(int128(0), int128(0), sqrtPrice, uint128(1 ether), int24(0), uint24(3000)),
            blockNumber: 1,
            opCode: 0,
            blockHash: 0,
            txHash: txHash,
            logIndex: 0
        });
    }

    function _orderLog(uint256 chainId, address cb, uint256 topic0, uint256 orderId, uint256 txHash)
        internal
        pure
        returns (IReactive.LogRecord memory)
    {
        return IReactive.LogRecord({
            chainId: chainId,
            contractAddress: cb,
            topic0: topic0,
            topic1: orderId,
            topic2: 0,
            topic3: 0,
            data: "",
            blockNumber: 1,
            opCode: 0,
            blockHash: 0,
            txHash: txHash,
            logIndex: 0
        });
    }

    // 递增 txHash：react() 有源链日志去重，测试里多条日志必须用不同标识，否则被误去重
    uint256 private _tx;

    function _fireSwap(uint256 chainId, address pm, bytes32 poolId, uint160 sqrtPrice) internal {
        vm.prank(SYSTEM);
        r.react(_swapLog(chainId, pm, poolId, sqrtPrice, ++_tx));
    }

    function _fireOrderEvent(uint256 chainId, address cb, uint256 topic0, uint256 orderId) internal {
        vm.prank(SYSTEM);
        r.react(_orderLog(chainId, cb, topic0, orderId, ++_tx));
    }

    function _fireExecutedEvent(uint256 chainId, address cb, uint256 orderId, bool isBuy, uint256 amountIn, uint256 amountOut)
        internal
    {
        IReactive.LogRecord memory log = _orderLog(chainId, cb, ORDER_EXECUTED_TOPIC_0, orderId, ++_tx);
        log.data = abi.encode(isBuy, amountIn, amountOut);
        vm.prank(SYSTEM);
        r.react(log);
    }

    // ---- 快照记录 ----

    function test_swap_records_snapshot() public {
        vm.warp(100);
        _fireSwap(CHAIN_A_ID, PM_A, poolIdA, SQRT_PRICE);
        assertEq(r.lastChainASqrtPriceX96(), uint256(SQRT_PRICE));
        assertEq(r.lastChainALiquidity(), 1 ether);
        assertEq(r.lastChainATimestamp(), 100);
    }

    function test_wrong_pool_ignored() public {
        _fireSwap(CHAIN_A_ID, PM_A, keccak256("other"), SQRT_PRICE);
        assertEq(r.lastChainASqrtPriceX96(), 0);
    }

    // ---- 价差触发 ----

    function test_price_diff_creates_order_and_fires() public {
        r.setCallbackA(callbackA);
        r.setCallbackB(callbackB);

        _fireSwap(CHAIN_A_ID, PM_A, poolIdA, SQRT_PRICE); // 链A 价 P
        assertEq(r.nextOrderId(), 0); // 链B 还没价格

        _fireSwap(CHAIN_B_ID, PM_B, poolIdB, SQRT_PRICE + 1); // 链B 价 P+1
        assertEq(r.nextOrderId(), 1);
        assertEq(_status(0), uint256(ITradeOrder.OrderStatus.Active));
        assertEq(_chainAPrice(0), uint256(SQRT_PRICE));
        assertEq(_chainBPrice(0), uint256(SQRT_PRICE + 1));
    }

    function test_processed_event_recorded() public {
        _fireSwap(CHAIN_A_ID, PM_A, poolIdA, SQRT_PRICE); // 第一次 _fireSwap 用 ++_tx = 1，logIndex = 0
        bytes32 expected = keccak256(abi.encode(CHAIN_A_ID, uint256(1), uint256(0)));
        assertTrue(r.processedEvents(expected), "eventId should be recorded");
        assertEq(r.lastProcessedEventId(), expected);
        assertEq(r.lastReactTxHash(), 1);
        assertEq(r.lastReactLogIndex(), 0);
    }

    function test_duplicate_log_ignored() public {
        r.setCallbackA(callbackA);
        r.setCallbackB(callbackB);
        r.setInventory(100 ether, 100 ether, 100 ether, 100 ether);

        _fireSwap(CHAIN_A_ID, PM_A, poolIdA, SQRT_PRICE); // 链A 价 P

        // 同一条链 B 日志，投递两次：第一次触发，第二次被去重忽略
        IReactive.LogRecord memory bLog = _swapLog(CHAIN_B_ID, PM_B, poolIdB, SQRT_PRICE + 1, 0xBEEF);
        vm.prank(SYSTEM);
        r.react(bLog);
        assertEq(r.nextOrderId(), 1);

        vm.prank(SYSTEM);
        r.react(bLog); // 重放同一条日志
        assertEq(r.nextOrderId(), 1); // 仍 1，没有重复下单
    }

    function test_no_trigger_without_price_diff() public {
        r.setCallbackA(callbackA);
        r.setCallbackB(callbackB);
        _fireSwap(CHAIN_A_ID, PM_A, poolIdA, SQRT_PRICE);
        _fireSwap(CHAIN_B_ID, PM_B, poolIdB, SQRT_PRICE); // 同价
        assertEq(r.nextOrderId(), 0);
    }

    function test_no_trigger_without_callbacks() public {
        _fireSwap(CHAIN_A_ID, PM_A, poolIdA, SQRT_PRICE);
        _fireSwap(CHAIN_B_ID, PM_B, poolIdB, SQRT_PRICE + 1); // 有价差但没绑回调
        assertEq(r.nextOrderId(), 0);
    }

    // ---- 订单状态镜像 ----

    function test_callback_event_mirrors_executed() public {
        r.setCallbackA(callbackA);
        r.setCallbackB(callbackB);
        r.setInventory(10 ether, 10 ether, 10 ether, 10 ether);
        _fireSwap(CHAIN_A_ID, PM_A, poolIdA, SQRT_PRICE);
        _fireSwap(CHAIN_B_ID, PM_B, poolIdB, SQRT_PRICE + 1); // 创建 order 0

        _fireExecutedEvent(CHAIN_A_ID, callbackA, 0, true, 1 ether, 1 ether);
        assertEq(_status(0), uint256(ITradeOrder.OrderStatus.PartialExecuted)); // 单腿 = 部分成交

        _fireExecutedEvent(CHAIN_B_ID, callbackB, 0, false, 1 ether, 1 ether);
        assertEq(_status(0), uint256(ITradeOrder.OrderStatus.Executed)); // 双腿 = 成交
    }

    function test_callback_event_creates_order_if_unknown() public {
        r.setCallbackA(callbackA);
        r.setInventory(10 ether, 10 ether, 10 ether, 10 ether);
        _fireExecutedEvent(CHAIN_A_ID, callbackA, 7, true, 1 ether, 1 ether);
        assertEq(_status(7), uint256(ITradeOrder.OrderStatus.PartialExecuted));
        assertEq(_orderId(7), 7);
    }

    function test_paused_blocks_trigger() public {
        r.setCallbackA(callbackA);
        r.setCallbackB(callbackB);
        _fireSwap(CHAIN_A_ID, PM_A, poolIdA, SQRT_PRICE);
        _fireSwap(CHAIN_B_ID, PM_B, poolIdB, SQRT_PRICE + 1);
        assertEq(r.nextOrderId(), 1);

        _fireOrderEvent(CHAIN_A_ID, callbackA, ORDER_PAUSED_TOPIC_0, 0); // owner 暂停

        _fireSwap(CHAIN_A_ID, PM_A, poolIdA, SQRT_PRICE + 2);
        _fireSwap(CHAIN_B_ID, PM_B, poolIdB, SQRT_PRICE + 3);
        assertEq(r.nextOrderId(), 1); // 仍无新单
    }

    function test_terminated_blocks_trigger() public {
        r.setCallbackA(callbackA);
        r.setCallbackB(callbackB);
        _fireSwap(CHAIN_A_ID, PM_A, poolIdA, SQRT_PRICE);
        _fireSwap(CHAIN_B_ID, PM_B, poolIdB, SQRT_PRICE + 1);
        assertEq(r.nextOrderId(), 1);

        _fireOrderEvent(CHAIN_A_ID, callbackA, ORDER_TERMINATED_TOPIC_0, 0); // owner 终止

        _fireSwap(CHAIN_A_ID, PM_A, poolIdA, SQRT_PRICE + 2);
        _fireSwap(CHAIN_B_ID, PM_B, poolIdB, SQRT_PRICE + 3);
        assertEq(r.nextOrderId(), 1);
    }

    function test_cooldown_blocks_trigger() public {
        r.setCallbackA(callbackA);
        r.setCallbackB(callbackB);
        r.setCooldown(300);

        _fireSwap(CHAIN_A_ID, PM_A, poolIdA, SQRT_PRICE);
        _fireSwap(CHAIN_B_ID, PM_B, poolIdB, SQRT_PRICE + 1);
        assertEq(r.nextOrderId(), 1);

        _fireSwap(CHAIN_A_ID, PM_A, poolIdA, SQRT_PRICE + 2); // 冷却中
        _fireSwap(CHAIN_B_ID, PM_B, poolIdB, SQRT_PRICE + 3);
        assertEq(r.nextOrderId(), 1);

        vm.warp(block.timestamp + 301); // 冷却结束
        _fireSwap(CHAIN_A_ID, PM_A, poolIdA, SQRT_PRICE + 4);
        _fireSwap(CHAIN_B_ID, PM_B, poolIdB, SQRT_PRICE + 5);
        assertEq(r.nextOrderId(), 2);
    }

    function test_spread_bps_calculation() public {
        _fireSwap(CHAIN_A_ID, PM_A, poolIdA, SQRT_PRICE); // priceX192 = 2^192
        _fireSwap(CHAIN_B_ID, PM_B, poolIdB, SQRT_PRICE * 2); // priceX192 = 4 * 2^192
        assertEq(r.spreadBps(), 30000); // (4-1)/1 * 10000
    }

    function test_min_spread_bps_gating() public {
        r.setCallbackA(callbackA);
        r.setCallbackB(callbackB);

        r.setMinSpreadBps(30001);
        _fireSwap(CHAIN_A_ID, PM_A, poolIdA, SQRT_PRICE);
        _fireSwap(CHAIN_B_ID, PM_B, poolIdB, SQRT_PRICE * 2);
        assertEq(r.nextOrderId(), 0); // 阈值高于价差，不触发

        r.setMinSpreadBps(30000);
        _fireSwap(CHAIN_A_ID, PM_A, poolIdA, SQRT_PRICE); // 任一链 swap 即触发
        assertEq(r.nextOrderId(), 1); // 阈值等于价差，触发
    }

    function test_set_cap_trade_and_inventory() public {
        r.setCapTrade(1 ether);
        r.setInventory(1 ether, 2 ether, 3 ether, 4 ether);
        assertEq(r.capTrade(), 1 ether);
        assertEq(r.inventory0_A(), 1 ether);
        assertEq(r.inventory1_A(), 2 ether);
        assertEq(r.inventory0_B(), 3 ether);
        assertEq(r.inventory1_B(), 4 ether);
    }

    function test_callback_gas_limit_default() public {
        // Sepolia 社区 PoolManager 每笔 swap ~1M，默认必须 > 1M（回归：之前写死 1M 导致链 A 买腿 OOG）
        assertEq(r.callbackGasLimit(), 3_000_000);
    }

    function test_callback_gas_limit_setter() public {
        r.setCallbackGasLimit(5_000_000);
        assertEq(r.callbackGasLimit(), 5_000_000);
    }

    // ---- 滑点 ----

    function test_min_out_nonzero() public {
        _fireSwap(CHAIN_A_ID, PM_A, poolIdA, SQRT_PRICE); // 记录链 A 价格（price=1, L=1e18）
        uint256 minOut = r.previewMinOut(CHAIN_A_ID, true, 10 ether, 100);
        assertGt(minOut, 0, "minOut should be non-zero (slippage check active)");
        // 预期输出 < 输入量（扣手续费 + 滑点后），且 > 0
        assertLt(minOut, 10 ether, "minOut should be less than input");
    }

    // ---- 单边成交处理 ----

    function test_partial_executed_status() public {
        r.setCallbackA(callbackA);
        r.setCallbackB(callbackB);
        r.setInventory(100 ether, 100 ether, 100 ether, 100 ether);

        _fireSwap(CHAIN_A_ID, PM_A, poolIdA, SQRT_PRICE);
        _fireSwap(CHAIN_B_ID, PM_B, poolIdB, SQRT_PRICE + 1); // 建单 order 0，A 买 B 卖

        _fireExecutedEvent(CHAIN_A_ID, callbackA, 0, true, 1 ether, 2 ether); // A 腿确认

        assertEq(_status(0), uint256(ITradeOrder.OrderStatus.PartialExecuted));
        assertTrue(r.partialActive());
        assertEq(r.partialOrderId(), 0);
        assertTrue(r.partialLegIsA());
        assertEq(r.recoveryStage(), 0); // 单边待另一腿
        assertEq(r.partialAmountOut(), 2 ether); // 记录 A 腿 amountOut
        assertTrue(r.legAExecuted(0));
        assertFalse(r.legBExecuted(0));
    }

    function test_partial_both_legs_executed() public {
        r.setCallbackA(callbackA);
        r.setCallbackB(callbackB);
        r.setInventory(100 ether, 100 ether, 100 ether, 100 ether);

        _fireSwap(CHAIN_A_ID, PM_A, poolIdA, SQRT_PRICE);
        _fireSwap(CHAIN_B_ID, PM_B, poolIdB, SQRT_PRICE + 1);

        _fireExecutedEvent(CHAIN_A_ID, callbackA, 0, true, 1 ether, 2 ether);
        assertEq(_status(0), uint256(ITradeOrder.OrderStatus.PartialExecuted));

        _fireExecutedEvent(CHAIN_B_ID, callbackB, 0, false, 1 ether, 2 ether); // B 腿也确认
        assertEq(_status(0), uint256(ITradeOrder.OrderStatus.Executed));
        assertFalse(r.partialActive());
    }

    function test_partial_timeout_retry_then_reverse() public {
        r.setCallbackA(callbackA);
        r.setCallbackB(callbackB);
        r.setInventory(100 ether, 100 ether, 100 ether, 100 ether);
        r.setLegTimeout(100);

        vm.warp(1000);
        _fireSwap(CHAIN_A_ID, PM_A, poolIdA, SQRT_PRICE);
        _fireSwap(CHAIN_B_ID, PM_B, poolIdB, SQRT_PRICE + 1); // order 0，A 买 B 卖
        _fireExecutedEvent(CHAIN_A_ID, callbackA, 0, true, 1 ether, 2 ether); // A 确认 → partial

        // 第一次超时：重试失败腿（B）
        vm.warp(1101);
        _fireSwap(CHAIN_A_ID, PM_A, poolIdA, SQRT_PRICE + 2);
        assertEq(r.recoveryStage(), 1, "should retry failed leg");
        assertTrue(r.partialActive(), "still waiting for retry");

        // 第二次超时：反向复原已成交腿（A）
        vm.warp(1202);
        _fireSwap(CHAIN_A_ID, PM_A, poolIdA, SQRT_PRICE + 3);
        assertEq(r.recoveryStage(), 2, "should reverse confirmed leg");
        assertTrue(r.partialActive(), "still waiting for reverse confirmation");

        // 反向复原回执（A 卖，isBuy=false）→ 复原完成
        _fireExecutedEvent(CHAIN_A_ID, callbackA, 0, false, 2 ether, 1 ether);
        assertFalse(r.partialActive(), "reverse confirmed, partial cleared");
    }

    // ---- 链路测时 ----

    function test_latency_timestamps() public {
        r.setCallbackA(callbackA);
        r.setCallbackB(callbackB);
        r.setInventory(10 ether, 10 ether, 10 ether, 10 ether);

        vm.warp(1000);
        _fireSwap(CHAIN_A_ID, PM_A, poolIdA, SQRT_PRICE);
        _fireSwap(CHAIN_B_ID, PM_B, poolIdB, SQRT_PRICE + 1); // 触发建单

        vm.warp(1050);
        _fireExecutedEvent(CHAIN_A_ID, callbackA, 0, true, 1 ether, 1 ether);
        assertEq(r.lastOrderExecutedAtA(), 1050);

        vm.warp(1100);
        _fireExecutedEvent(CHAIN_B_ID, callbackB, 0, false, 1 ether, 1 ether);
        assertEq(r.lastOrderExecutedAtB(), 1100);
    }

    function test_safety_line_blocks_trigger() public {
        r.setCallbackA(callbackA);
        r.setCallbackB(callbackB);
        r.setCapTrade(1 ether);

        _fireSwap(CHAIN_A_ID, PM_A, poolIdA, SQRT_PRICE);
        _fireSwap(CHAIN_B_ID, PM_B, poolIdB, SQRT_PRICE + 1); // 价差存在，但库存不足
        assertEq(r.nextOrderId(), 0);

        r.setInventory(1 ether, 1 ether, 1 ether, 1 ether);
        _fireSwap(CHAIN_A_ID, PM_A, poolIdA, SQRT_PRICE);
        assertEq(r.nextOrderId(), 1);
    }

    function test_rebalance_needed_flag() public {
        r.setCallbackA(callbackA);
        r.setCallbackB(callbackB);
        r.setSafetyLine(1 ether);
        r.setInventory(1 ether, 1 ether, 1 ether, 1 ether);

        // 链 A 买（isBuy=true）：inventory1_A 1→0，跌破安全线 → 再平衡标志
        _fireExecutedEvent(CHAIN_A_ID, callbackA, 0, true, 1 ether, 1 ether);
        assertTrue(r.rebalanceNeeded());
    }

    function test_executed_count_increments() public {
        r.setCallbackA(callbackA);
        r.setCallbackB(callbackB);
        r.setInventory(10 ether, 10 ether, 10 ether, 10 ether);
        _fireExecutedEvent(CHAIN_A_ID, callbackA, 0, true, 1 ether, 1 ether);
        _fireExecutedEvent(CHAIN_B_ID, callbackB, 0, false, 1 ether, 1 ether);
        assertEq(r.executedCount(), 2); // 两条链各确认一次
    }

    function test_order_executed_topic0_constant() public {
        assertEq(r.ORDER_EXECUTED_TOPIC_0(), uint256(keccak256("OrderExecuted(uint256,bool,uint256,uint256)")));
    }
}

/// 无状态 mock，刻到 SYSTEM 地址，让 subscribe / requestCallbackV_1_0 变成 no-op。
contract MockSystem {
    struct CallbackConfig {
        uint256 chainId;
        address recipient;
        uint64 gasLimit;
        bytes payload;
    }

    function subscribe(uint256, address, uint256, uint256, uint256, uint256) external {}
    function unsubscribe(uint256, address, uint256, uint256, uint256, uint256) external {}
    function requestCallbackV_1_0(CallbackConfig calldata) external {}
    receive() external payable {}
}

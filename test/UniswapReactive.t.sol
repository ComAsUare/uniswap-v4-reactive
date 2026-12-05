// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test, Vm } from "forge-std/Test.sol";
import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { ITradeOrder } from "../src/interfaces/ITradeOrder.sol";
import { UniswapReactive } from "../src/UniswapReactive.sol";
import { UniswapCallback } from "../src/UniswapCallback.sol";

contract UniswapReactiveTest is Test {
    address constant SYSTEM = 0x8888888888888888888888888888888888888888;
    uint256 constant CHAIN_A_ID = 11155111; // Sepolia
    uint256 constant CHAIN_B_ID = 1301; // Unichain Sepolia
    address constant PM_A = 0xE03A1074c86CFeDd5C142C4F04F1a1536e203543;
    address constant PM_B = address(0xB0B2);
    uint256 constant SWAP_TOPIC_0 = 0x40e9cecb9f5f1f1c5b9c97dec2917b7ee92e57ba5563708daca94dd84ad7112f;
    uint256 constant ORDER_EXECUTED_TOPIC_0 = uint256(keccak256("OrderExecuted(uint256)"));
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

    function _orderLog(uint256 chainId, address cb, uint256 topic0, uint256 orderId)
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
            txHash: 0,
            logIndex: 0
        });
    }

    function _fireSwap(uint256 chainId, address pm, bytes32 poolId, uint160 sqrtPrice) internal {
        vm.prank(SYSTEM);
        r.react(_swapLog(chainId, pm, poolId, sqrtPrice, 0));
    }

    function _fireOrderEvent(uint256 chainId, address cb, uint256 topic0, uint256 orderId) internal {
        vm.prank(SYSTEM);
        r.react(_orderLog(chainId, cb, topic0, orderId));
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
        _fireSwap(CHAIN_A_ID, PM_A, poolIdA, SQRT_PRICE);
        _fireSwap(CHAIN_B_ID, PM_B, poolIdB, SQRT_PRICE + 1); // 创建 order 0

        _fireOrderEvent(CHAIN_A_ID, callbackA, ORDER_EXECUTED_TOPIC_0, 0);
        assertEq(_status(0), uint256(ITradeOrder.OrderStatus.Executed));
    }

    function test_callback_event_creates_order_if_unknown() public {
        r.setCallbackA(callbackA);
        _fireOrderEvent(CHAIN_A_ID, callbackA, ORDER_EXECUTED_TOPIC_0, 7);
        assertEq(_status(7), uint256(ITradeOrder.OrderStatus.Executed));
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

    function test_executed_count_increments() public {
        r.setCallbackA(callbackA);
        r.setCallbackB(callbackB);
        _fireOrderEvent(CHAIN_A_ID, callbackA, ORDER_EXECUTED_TOPIC_0, 0);
        _fireOrderEvent(CHAIN_B_ID, callbackB, ORDER_EXECUTED_TOPIC_0, 0);
        assertEq(r.executedCount(), 2); // 两条链各确认一次
    }

    function test_callback_topic0_matches_subscription() public {
        address proxy = address(0xCA11E);
        UniswapCallback cb = new UniswapCallback(IPayable(payable(proxy)), address(r));
        vm.recordLogs();
        vm.prank(proxy);
        cb.execute(address(r), 1, true);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(uint256(logs[0].topics[0]), r.ORDER_EXECUTED_TOPIC_0());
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

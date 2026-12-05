// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test, Vm, console } from "forge-std/Test.sol";
import { DemoPool } from "../src/DemoPool.sol";
import { UniswapCallback } from "../src/UniswapCallback.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";

contract DemoPoolTest is Test {
    address constant POOL_MANAGER = 0xE03A1074c86CFeDd5C142C4F04F1a1536e203543;
    uint160 constant SQRT_PRICE = 79228162514264337593543950336; // 2^96, price=1
    uint160 constant MAX_SQRT_RATIO = 1461446703485210103287273052203988822378723970342; // 上限开区间

    function setUp() public {
        vm.createSelectFork(vm.envOr("SEPOLIA_RPC_URL", string("https://rpc.sepolia.org")));
    }

    function test_fullFlow() public {
        DemoPool pool = new DemoPool(POOL_MANAGER, 3000, 60);
        pool.initialize(SQRT_PRICE);
        pool.addLiquidity(-887220, 887220, 1 ether);

        vm.recordLogs();
        pool.swap(true, -0.1 ether, 4295128740); // MIN_SQRT_PRICE + 1，zeroForOne 向下限
        Vm.Log[] memory logs = vm.getRecordedLogs();
        // 找 Swap 事件（topic0 = keccak256("Swap(bytes32,address,int128,int128,uint160,uint128,int24,uint24)")）
        uint256 swapTopic0 = 0x40e9cecb9f5f1f1c5b9c97dec2917b7ee92e57ba5563708daca94dd84ad7112f;
        bytes32 poolId = pool.poolId();
        bool found;
        bytes32 actualId;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] == bytes32(swapTopic0)) {
                found = true;
                actualId = logs[i].topics[1];
            }
        }
        console.log("DemoPool.poolId()=", vm.toString(poolId));
        console.log("Swap event topic1=", vm.toString(actualId));
        assertTrue(found, "Swap event not emitted");
        assertEq(actualId, poolId, "poolId mismatch!");
    }

    function test_swap_zeroForOne_false_limit() public {
        DemoPool pool = new DemoPool(POOL_MANAGER, 3000, 60);
        pool.initialize(SQRT_PRICE);
        pool.addLiquidity(-887220, 887220, 1 ether);

        // 上限开区间：zeroForOne=false 的 limit 必须用 MAX-1；用 MAX 会 revert（0x9e4d7cc7）
        vm.expectRevert();
        pool.swap(false, -0.1 ether, MAX_SQRT_RATIO);

        // MAX-1 成功（不 revert）
        pool.swap(false, -0.1 ether, MAX_SQRT_RATIO - 1);
    }

    /// 冒烟测试：verify callback execute 在 Sepolia fork 上能完成真实 swap 且 gas < 3M。
    /// 注意：本测试里 callback/池子是同交易新建（warm 存储），测得 ~245k；线上冷存储实测 ~1.1M
    /// （cast estimate 1140929，gasLimit 1M 下 OOG、1.2M 成功）。真正的回归护栏是
    /// UniswapReactiveTest.test_callback_gas_limit_default（断言 callbackGasLimit==3M）。
    function test_callback_execute_gas_within_limit() public {
        DemoPool pool = new DemoPool(POOL_MANAGER, 3000, 60);
        pool.initialize(SQRT_PRICE);
        pool.addLiquidity(-887220, 887220, 10000 ether); // L=1e22 ≈ 1 万枚/边
        pool.swap(true, -200 ether, 4295128740); // ⑩ 价格差 swap：token0→token1，把价格从 1 打到 ~0.96

        address proxy = address(0xAAAA);
        address reactive = address(0xBBBB);
        UniswapCallback cb = new UniswapCallback(
            IPayable(payable(proxy)), reactive, POOL_MANAGER,
            address(pool.token0()), address(pool.token1()), 3000, 60
        );
        pool.withdraw(address(cb), 100 ether, 100 ether);

        uint256 g0 = gasleft();
        vm.prank(proxy);
        cb.execute(reactive, 0, true, 10 ether, 0); // 买腿 zeroForOne=false
        uint256 buyGas = g0 - gasleft();

        uint256 g1 = gasleft();
        vm.prank(proxy);
        cb.execute(reactive, 1, false, 10 ether, 0); // 卖腿 zeroForOne=true
        uint256 sellGas = g1 - gasleft();

        console.log("Sepolia buyGas=", buyGas, "sellGas=", sellGas);
        console.log("lastAmountIn=", cb.lastAmountIn(), "lastAmountOut=", cb.lastAmountOut());
        assertLt(buyGas, 3_000_000, "buy leg exceeds callbackGasLimit");
        assertLt(sellGas, 3_000_000, "sell leg exceeds callbackGasLimit");
        assertGt(cb.lastAmountIn(), 0, "swap did not execute");
    }
}

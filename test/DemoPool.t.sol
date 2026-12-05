// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test, Vm, console } from "forge-std/Test.sol";
import { DemoPool } from "../src/DemoPool.sol";

contract DemoPoolTest is Test {
    address constant POOL_MANAGER = 0xE03A1074c86CFeDd5C142C4F04F1a1536e203543;
    uint160 constant SQRT_PRICE = 79228162514264337593543950336; // 2^96, price=1

    function setUp() public {
        vm.createSelectFork("https://ethereum-sepolia-rpc.publicnode.com");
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
}

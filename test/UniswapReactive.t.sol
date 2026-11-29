// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test } from "forge-std/Test.sol";
import { UniswapReactive } from "../src/UniswapReactive.sol";

contract UniswapReactiveTest is Test {
    address constant POOL_MANAGER = 0xE03A1074c86CFeDd5C142C4F04F1a1536e203543;

    function setUp() public {
        vm.createSelectFork("https://lasna-rpc.rnk.dev/");
    }

    function test_deploy() public {
        vm.deal(address(this), 1 ether); // 模拟有 lREACT
        bytes32 poolId = keccak256("demo-pool");
        UniswapReactive r = new UniswapReactive{ value: 0.5 ether }(POOL_MANAGER, poolId, 1301, 0);
        assertEq(r.POOL_ID(), poolId);
        assertEq(r.ORIGIN(), POOL_MANAGER);
        assertEq(r.DEST_CHAIN_ID(), 1301);
    }
}

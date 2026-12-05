// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test } from "forge-std/Test.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { ITradeOrder } from "../src/interfaces/ITradeOrder.sol";
import { UniswapCallback } from "../src/UniswapCallback.sol";

contract UniswapCallbackTest is Test {
    address constant PROXY = 0x775c9B990ADe401060B78D0e98684eEf8d2466C1;
    address constant REACTIVE = address(0x1234);

    UniswapCallback c;

    function setUp() public {
        c = new UniswapCallback(IPayable(payable(PROXY)), REACTIVE);
    }

    function _status(uint256 id) internal view returns (uint256) {
        (, ITradeOrder.OrderStatus s, , , , , , ) = c.tradeOrders(id);
        return uint256(s);
    }

    function test_activate() public {
        c.activateOrder(5);
        assertEq(_status(5), uint256(ITradeOrder.OrderStatus.Active));
    }

    function test_pause_resume() public {
        c.activateOrder(5);
        c.pauseOrder(5);
        assertEq(_status(5), uint256(ITradeOrder.OrderStatus.Paused));
        c.resumeOrder(5);
        assertEq(_status(5), uint256(ITradeOrder.OrderStatus.Active));
    }

    function test_terminate() public {
        c.activateOrder(5);
        c.terminateOrder(5);
        assertEq(_status(5), uint256(ITradeOrder.OrderStatus.Terminated));
    }

    function test_only_owner() public {
        vm.prank(address(0xB0B));
        vm.expectRevert("not owner");
        c.activateOrder(5);
    }

    function test_execute() public {
        vm.prank(PROXY);
        c.execute(REACTIVE, 5, true);
        assertEq(_status(5), uint256(ITradeOrder.OrderStatus.Executed));
        assertEq(c.lastExecutedOrderId(), 5);
        assertTrue(c.lastIsBuy());
    }

    function test_execute_wrong_proxy() public {
        vm.prank(address(0xBAD));
        vm.expectRevert();
        c.execute(REACTIVE, 5, true);
    }

    function test_execute_wrong_sender() public {
        vm.prank(PROXY);
        vm.expectRevert();
        c.execute(address(0xBAD), 5, true);
    }
}

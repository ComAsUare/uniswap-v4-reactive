// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test } from "forge-std/Test.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { ITradeOrder } from "../src/interfaces/ITradeOrder.sol";
import { UniswapCallback } from "../src/UniswapCallback.sol";

/// 最小 ERC20 mock，供 callback 构造时 approve + 库存检查
contract MockERC20 {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function approve(address spender, uint256 value) external returns (bool) {
        allowance[msg.sender][spender] = value;
        return true;
    }

    function transfer(address to, uint256 value) external returns (bool) {
        require(balanceOf[msg.sender] >= value, "balance");
        balanceOf[msg.sender] -= value;
        balanceOf[to] += value;
        return true;
    }

    function mint(address to, uint256 value) external {
        balanceOf[to] += value;
    }
}

contract UniswapCallbackTest is Test {
    address constant PROXY = 0x775c9B990ADe401060B78D0e98684eEf8d2466C1;
    address constant REACTIVE = address(0x1234);
    address constant PM = address(0xB0B1);

    MockERC20 token0;
    MockERC20 token1;
    UniswapCallback c;

    function setUp() public {
        token0 = new MockERC20();
        token1 = new MockERC20();
        c = new UniswapCallback(IPayable(payable(PROXY)), REACTIVE, PM, address(token0), address(token1), 3000, 60);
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

    function test_execute_wrong_proxy() public {
        vm.prank(address(0xBAD));
        vm.expectRevert();
        c.execute(REACTIVE, 5, true, 1, 0);
    }

    function test_execute_wrong_sender() public {
        vm.prank(PROXY);
        vm.expectRevert();
        c.execute(address(0xBAD), 5, true, 1, 0);
    }

    function test_execute_insufficient_inventory() public {
        vm.prank(PROXY);
        vm.expectRevert("insufficient inventory");
        c.execute(REACTIVE, 5, true, 1 ether, 0); // 无库存
    }
}

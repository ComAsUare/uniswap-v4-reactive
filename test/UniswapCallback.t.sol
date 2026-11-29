// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test } from "forge-std/Test.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { UniswapCallback } from "../src/UniswapCallback.sol";

contract UniswapCallbackTest is Test {
    address constant PROXY = 0x775c9B990ADe401060B78D0e98684eEf8d2466C1; // Unichain Sepolia

    function setUp() public {
        vm.createSelectFork("https://sepolia.unichain.org");
    }

    function test_deploy() public {
        vm.deal(address(this), 1 ether);
        address reactive = address(0x1234);
        UniswapCallback c = new UniswapCallback{ value: 0.02 ether }(IPayable(payable(PROXY)), reactive);
        assertTrue(c._CALLBACK_SENDER() == reactive);
        assertTrue(address(c._SERVICE_PROVIDER()) == PROXY);
        assertEq(c.count(), 0);
    }
}

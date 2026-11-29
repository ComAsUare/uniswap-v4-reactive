// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Script, console } from "forge-std/Script.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { DemoPool } from "../src/DemoPool.sol";
import { UniswapReactive } from "../src/UniswapReactive.sol";
import { UniswapCallback } from "../src/UniswapCallback.sol";

/// ① Sepolia：部署 DemoPool（内部创建两个 demo token），输出 poolId 和 token 地址
contract DeployPool is Script {
    function run() external {
        address pm = vm.envAddress("POOL_MANAGER");
        uint24 fee = uint24(vm.envOr("POOL_FEE", uint256(3000)));
        int24 tickSpacing = int24(int256(vm.envOr("TICK_SPACING", uint256(60))));

        vm.startBroadcast();
        DemoPool pool = new DemoPool(pm, fee, tickSpacing);
        vm.stopBroadcast();
        console.log("POOL_ADDR=", address(pool));
        console.log("POOL_ID=", vm.toString(pool.poolId()));
        console.log("TOKEN0=", address(pool.token0()));
        console.log("TOKEN1=", address(pool.token1()));
    }
}

/// ② Sepolia：初始化池子（初始价格，默认 2^96 即 price=1）
contract InitPool is Script {
    function run() external {
        uint160 sqrtPrice = uint160(vm.envOr("SQRT_PRICE_X96", uint256(79228162514264337593543950336)));
        vm.startBroadcast();
        DemoPool(vm.envAddress("POOL_ADDR")).initialize(sqrtPrice);
        vm.stopBroadcast();
        console.log("pool initialized");
    }
}

/// ③ Sepolia：全区间注入流动性（默认 tickSpacing=60 的 full-range）
contract AddLiquidity is Script {
    function run() external {
        int24 ts = int24(int256(vm.envOr("TICK_SPACING", uint256(60))));
        int24 tickLower = int24(vm.envOr("TICK_LOWER", int256((-887272 / int256(ts)) * int256(ts))));
        int24 tickUpper = int24(vm.envOr("TICK_UPPER", int256((887272 / int256(ts)) * int256(ts))));
        int256 liq = vm.envOr("LIQUIDITY", int256(1 ether));

        vm.startBroadcast();
        DemoPool(vm.envAddress("POOL_ADDR")).addLiquidity(tickLower, tickUpper, liq);
        vm.stopBroadcast();
        console.log("liquidity added");
    }
}

/// ④ Lasna：部署 Reactive，订阅 PoolManager 的 Swap，按 poolId + 价格过滤
contract DeployReactive is Script {
    function run() external {
        address pm = vm.envAddress("POOL_MANAGER");
        bytes32 poolId = vm.envBytes32("POOL_ID");
        uint256 destChain = vm.envUint("DEST_CHAIN_ID"); // Unichain Sepolia = 1301
        uint256 threshold = vm.envOr("PRICE_THRESHOLD", uint256(0));
        uint256 fund = vm.envOr("REACTIVE_FUND", uint256(0.5 ether)); // lREACT

        vm.startBroadcast();
        UniswapReactive r = new UniswapReactive{ value: fund }(pm, poolId, destChain, threshold);
        vm.stopBroadcast();
        console.log("REACTIVE_ADDR=", address(r));
    }
}

/// ⑤ Unichain Sepolia：部署回调
contract DeployCallback is Script {
    function run() external {
        address proxy = vm.envAddress("CALLBACK_PROXY"); // 0x775c9B990ADe401060B78D0e98684eEf8d2466C1
        address reactive = vm.envAddress("REACTIVE_ADDR");
        uint256 fund = vm.envOr("CALLBACK_FUND", uint256(0.02 ether));

        vm.startBroadcast();
        UniswapCallback c = new UniswapCallback{ value: fund }(IPayable(payable(proxy)), reactive);
        vm.stopBroadcast();
        console.log("CALLBACK_ADDR=", address(c));
    }
}

/// ⑥ Lasna：绑定回调地址
contract SetRecipient is Script {
    function run() external {
        vm.startBroadcast();
        UniswapReactive(payable(vm.envAddress("REACTIVE_ADDR"))).setRecipient(vm.envAddress("CALLBACK_ADDR"));
        vm.stopBroadcast();
        console.log("recipient set");
    }
}

/// ⑦ Sepolia：swap 触发 Swap 事件与价格波动（默认 zeroForOne，精确输入 0.1 token0）
contract Swap is Script {
    function run() external {
        bool zfo = vm.envOr("ZERO_FOR_ONE", true);
        int256 amount = vm.envOr("AMOUNT_SPECIFIED", int256(-0.1 ether)); // 负 = 精确输入
        uint160 limit = uint160(vm.envOr("SQRT_PRICE_LIMIT", uint256(4295128740))); // MIN_SQRT_PRICE + 1（下限必须严格大于 MIN_SQRT_PRICE）

        vm.startBroadcast();
        DemoPool(vm.envAddress("POOL_ADDR")).swap(zfo, amount, limit);
        vm.stopBroadcast();
        console.log("swapped");
    }
}

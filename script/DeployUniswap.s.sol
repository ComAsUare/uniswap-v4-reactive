// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Script, console } from "forge-std/Script.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { DemoPool } from "../src/DemoPool.sol";
import { UniswapReactive } from "../src/UniswapReactive.sol";
import { UniswapCallback } from "../src/UniswapCallback.sol";

/// 单链脚本基类：用 CHAIN=SEPOLIA|UNICHAIN 选择读取哪条链的变量。
abstract contract ChainScript is Script {
    function _chain() internal view returns (string memory) {
        return vm.envString("CHAIN");
    }

    function _envAddr(string memory suffix) internal view returns (address) {
        return vm.envAddress(string.concat(_chain(), suffix));
    }
}

/// ① 单链：部署 DemoPool（内部创建两个 demo token）
contract DeployPool is ChainScript {
    function run() external {
        address pm = _envAddr("_POOL_MANAGER");
        uint24 fee = uint24(vm.envOr("POOL_FEE", uint256(3000)));
        int24 tickSpacing = int24(int256(vm.envOr("TICK_SPACING", uint256(60))));

        vm.startBroadcast();
        DemoPool pool = new DemoPool(pm, fee, tickSpacing);
        vm.stopBroadcast();
        console.log("CHAIN", _chain());
        console.log("POOL_ADDR", address(pool));
        console.log("POOL_ID", vm.toString(pool.poolId()));
        console.log("TOKEN0", address(pool.token0()));
        console.log("TOKEN1", address(pool.token1()));
    }
}

/// ② 单链：初始化池子（初始价格，默认 2^96 即 price=1）
contract InitPool is ChainScript {
    function run() external {
        uint160 sqrtPrice = uint160(vm.envOr("SQRT_PRICE_X96", uint256(79228162514264337593543950336)));
        vm.startBroadcast();
        DemoPool(_envAddr("_POOL_ADDR")).initialize(sqrtPrice);
        vm.stopBroadcast();
        console.log("pool initialized");
    }
}

/// ③ 单链：全区间注入流动性（默认 tickSpacing=60 的 full-range）
contract AddLiquidity is ChainScript {
    function run() external {
        int24 ts = int24(int256(vm.envOr("TICK_SPACING", uint256(60))));
        int24 tickLower = int24(vm.envOr("TICK_LOWER", int256((-887272 / int256(ts)) * int256(ts))));
        int24 tickUpper = int24(vm.envOr("TICK_UPPER", int256((887272 / int256(ts)) * int256(ts))));
        int256 liq = vm.envOr("LIQUIDITY", int256(1 ether));

        vm.startBroadcast();
        DemoPool(_envAddr("_POOL_ADDR")).addLiquidity(tickLower, tickUpper, liq);
        vm.stopBroadcast();
        console.log("liquidity added");
    }
}

/// ④ Lasna：部署 Reactive，同时订阅两条链 PoolManager 的 Swap
contract DeployReactive is Script {
    function run() external {
        uint256 sepId = vm.envOr("SEPOLIA_CHAIN_ID", uint256(11155111));
        address sepPm = vm.envAddress("SEPOLIA_POOL_MANAGER");
        bytes32 sepPoolId = vm.envBytes32("SEPOLIA_POOL_ID");
        uint256 uniId = vm.envOr("UNICHAIN_CHAIN_ID", uint256(1301));
        address uniPm = vm.envAddress("UNICHAIN_POOL_MANAGER");
        bytes32 uniPoolId = vm.envBytes32("UNICHAIN_POOL_ID");
        uint256 fund = vm.envOr("REACTIVE_FUND", uint256(0.5 ether)); // lREACT

        vm.startBroadcast();
        UniswapReactive r = new UniswapReactive{ value: fund }(sepId, sepPm, sepPoolId, uniId, uniPm, uniPoolId);
        vm.stopBroadcast();
        console.log("REACTIVE_ADDR", address(r));
    }
}

/// ⑤ 单链：部署回调（用各自链的 CALLBACK_PROXY + 池配置）
contract DeployCallback is ChainScript {
    function run() external {
        address proxy = _envAddr("_CALLBACK_PROXY");
        address reactive = vm.envAddress("REACTIVE_ADDR");
        address pm = _envAddr("_POOL_MANAGER");
        DemoPool pool = DemoPool(_envAddr("_POOL_ADDR"));
        uint24 fee = uint24(vm.envOr("POOL_FEE", uint256(3000)));
        int24 tickSpacing = int24(int256(vm.envOr("TICK_SPACING", uint256(60))));
        uint256 fund = vm.envOr("CALLBACK_FUND", uint256(0.02 ether));

        vm.startBroadcast();
        UniswapCallback c = new UniswapCallback{ value: fund }(
            IPayable(payable(proxy)), reactive, pm, address(pool.token0()), address(pool.token1()), fee, tickSpacing
        );
        vm.stopBroadcast();
        console.log("CHAIN", _chain());
        console.log("CALLBACK_ADDR", address(c));
    }
}

/// ⑥ Lasna：绑定两条链的回调并订阅其订单状态事件
contract SetCallback is Script {
    function run() external {
        vm.startBroadcast();
        UniswapReactive r = UniswapReactive(payable(vm.envAddress("REACTIVE_ADDR")));
        r.setCallbackA(vm.envAddress("SEPOLIA_CALLBACK_ADDR"));
        r.setCallbackB(vm.envAddress("UNICHAIN_CALLBACK_ADDR"));
        vm.stopBroadcast();
        console.log("callbacks bound");
    }
}

/// ⑦ 单链：swap 触发价格波动（制造价差）
contract Swap is ChainScript {
    function run() external {
        bool zfo = vm.envOr("ZERO_FOR_ONE", true);
        int256 amount = vm.envOr("AMOUNT_SPECIFIED", int256(-0.1 ether)); // 负 = 精确输入
        uint160 limit = uint160(vm.envOr("SQRT_PRICE_LIMIT", uint256(4295128740))); // MIN_SQRT_PRICE + 1

        vm.startBroadcast();
        DemoPool(_envAddr("_POOL_ADDR")).swap(zfo, amount, limit);
        vm.stopBroadcast();
        console.log("swapped");
    }
}

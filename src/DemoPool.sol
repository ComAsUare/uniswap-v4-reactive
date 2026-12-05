// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { DemoToken } from "./DemoToken.sol";

interface IPoolManager {
    struct PoolKey {
        address currency0;
        address currency1;
        uint24 fee;
        int24 tickSpacing;
        address hooks;
    }
    struct ModifyLiquidityParams {
        int24 tickLower;
        int24 tickUpper;
        int256 liquidityDelta;
        bytes32 salt;
    }
    struct SwapParams {
        bool zeroForOne;
        int256 amountSpecified;
        uint160 sqrtPriceLimitX96;
    }

    function unlock(bytes calldata data) external returns (bytes memory);
    function initialize(PoolKey calldata key, uint160 sqrtPriceX96) external returns (int24);
    function modifyLiquidity(PoolKey calldata key, ModifyLiquidityParams calldata params, bytes calldata hookData)
        external
        returns (int256 callerDelta, int256 feesAccrued);
    function swap(PoolKey calldata key, SwapParams calldata params, bytes calldata hookData)
        external
        returns (int256 swapDelta);
    function sync(address currency) external;
    function settle() external payable returns (uint256 paid);
    function take(address currency, address to, uint256 amount) external;
}

/// @notice 源链准备：部署两个 demo token、建 V4 池、加流动性、swap 触发价格波动。
contract DemoPool {
    uint256 private constant ACTION_ADD = 1;
    uint256 private constant ACTION_SWAP = 2;

    IPoolManager public immutable poolManager;
    DemoToken public immutable token0;
    DemoToken public immutable token1;
    IPoolManager.PoolKey public poolKey;
    bytes32 public immutable poolId;
    address public immutable OWNER;

    event PoolReady(bytes32 indexed poolId, address indexed token0, address indexed token1);

    constructor(address poolManager_, uint24 fee_, int24 tickSpacing_) {
        OWNER = msg.sender;
        poolManager = IPoolManager(poolManager_);
        DemoToken a = new DemoToken("DemoToken0", "DT0");
        DemoToken b = new DemoToken("DemoToken1", "DT1");
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        poolKey = IPoolManager.PoolKey({
            currency0: address(token0),
            currency1: address(token1),
            fee: fee_,
            tickSpacing: tickSpacing_,
            hooks: address(0)
        });
        poolId = keccak256(abi.encode(poolKey));
    }

    function initialize(uint160 sqrtPriceX96_) external {
        poolManager.initialize(poolKey, sqrtPriceX96_);
        token0.approve(address(poolManager), type(uint256).max);
        token1.approve(address(poolManager), type(uint256).max);
        emit PoolReady(poolId, address(token0), address(token1));
    }

    /// 把 token0/token1 转给目标地址（用于给 callback 喂库存）。
    function withdraw(address to, uint256 amount0, uint256 amount1) external {
        require(msg.sender == OWNER, "not owner");
        token0.transfer(to, amount0);
        token1.transfer(to, amount1);
    }

    function addLiquidity(int24 tickLower_, int24 tickUpper_, int256 liquidityDelta_) external {
        poolManager.unlock(abi.encode(ACTION_ADD, abi.encode(tickLower_, tickUpper_, liquidityDelta_)));
    }

    function swap(bool zeroForOne_, int256 amountSpecified_, uint160 sqrtPriceLimitX96_) external {
        poolManager.unlock(abi.encode(ACTION_SWAP, abi.encode(zeroForOne_, amountSpecified_, sqrtPriceLimitX96_)));
    }

    function unlockCallback(bytes calldata data_) external returns (bytes memory) {
        require(msg.sender == address(poolManager), "not pm");
        (uint256 action, bytes memory payload) = abi.decode(data_, (uint256, bytes));
        if (action == ACTION_ADD) {
            (int24 tl, int24 tu, int256 ld) = abi.decode(payload, (int24, int24, int256));
            (int256 delta, ) = poolManager.modifyLiquidity(
                poolKey, IPoolManager.ModifyLiquidityParams(tl, tu, ld, bytes32(0)), ""
            );
            _settleTake(delta);
        } else {
            (bool zfo, int256 amt, uint160 limit) = abi.decode(payload, (bool, int256, uint160));
            int256 delta = poolManager.swap(poolKey, IPoolManager.SwapParams(zfo, amt, limit), "");
            _settleTake(delta);
        }
        return "";
    }

    function _settleTake(int256 delta_) internal {
        int128 amount0 = int128(delta_ >> 128); // 高 128 位 = amount0
        int128 amount1 = int128(int256(delta_ << 128) >> 128); // 低 128 位 = amount1
        if (amount0 < 0) {
            poolManager.sync(address(token0));
            token0.transfer(address(poolManager), uint256(-int256(amount0)));
            poolManager.settle();
        }
        if (amount1 < 0) {
            poolManager.sync(address(token1));
            token1.transfer(address(poolManager), uint256(-int256(amount1)));
            poolManager.settle();
        }
        if (amount0 > 0) poolManager.take(address(token0), address(this), uint256(int256(amount0)));
        if (amount1 > 0) poolManager.take(address(token1), address(this), uint256(int256(amount1)));
    }
}

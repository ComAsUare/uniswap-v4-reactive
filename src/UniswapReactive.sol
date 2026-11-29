// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { ISystemContract } from "@reactive/src/interfaces/ISystemContract.sol";
import { AbstractReactive } from "@reactive/src/base/AbstractReactive.sol";

/// @notice 监听 Uniswap V4 Swap：按 PoolId 过滤，按价格阈值触发回调到目标链。
contract UniswapReactive is AbstractReactive {
    uint256 private constant SEPOLIA_CHAIN_ID = 11155111;
    /// Swap(bytes32,address,int128,int128,uint160,uint128,int24,uint24)
    uint256 private constant SWAP_TOPIC_0 =
        0x40e9cecb9f5f1f1c5b9c97dec2917b7ee92e57ba5563708daca94dd84ad7112f;

    address public immutable OWNER;
    address public immutable ORIGIN; // PoolManager
    bytes32 public immutable POOL_ID;
    uint256 public immutable DEST_CHAIN_ID;
    uint256 public immutable PRICE_THRESHOLD; // priceX192 = sqrtPriceX96^2

    address public recipient;
    uint256 public lastTxHash;

    modifier onlyOwner() {
        require(msg.sender == OWNER, "not owner");
        _;
    }

    constructor(address origin_, bytes32 poolId_, uint256 destChainId_, uint256 priceThreshold_) payable {
        OWNER = msg.sender;
        ORIGIN = origin_;
        POOL_ID = poolId_;
        DEST_CHAIN_ID = destChainId_;
        PRICE_THRESHOLD = priceThreshold_;
        SYSTEM.subscribe(SEPOLIA_CHAIN_ID, origin_, SWAP_TOPIC_0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    function setRecipient(address recipient_) external onlyOwner {
        recipient = recipient_;
    }

    function react(LogRecord calldata log_) external onlySystem {
        if (bytes32(log_.topic1) != POOL_ID) return; // 过滤目标池子

        (, , uint160 sqrtPriceX96, , , ) =
            abi.decode(log_.data, (int128, int128, uint160, uint128, int24, uint24));

        // price = sqrtPriceX96^2 / 2^192，这里用未除法的 X192 整数比大小
        uint256 priceX192 = uint256(sqrtPriceX96) * uint256(sqrtPriceX96);
        if (priceX192 < PRICE_THRESHOLD || recipient == address(0)) return;

        lastTxHash = log_.txHash;

        bytes memory payload = abi.encodeWithSignature(
            "onEvent(address,uint256,uint256,uint256,uint256)",
            address(0),
            log_.chainId,
            log_.txHash,
            priceX192,
            uint256(sqrtPriceX96)
        );
        SYSTEM.requestCallbackV_1_0(
            ISystemContract.CallbackConfiguration_V_1_0({
                chainId: DEST_CHAIN_ID,
                recipient: recipient,
                gasLimit: 1_000_000,
                payload: payload
            })
        );
    }
}

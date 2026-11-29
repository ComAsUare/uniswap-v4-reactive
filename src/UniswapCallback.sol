// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { AbstractCallback } from "@reactive/src/base/AbstractCallback.sol";

/// @notice 目标链回调：校验来源，跑通回路；具体逻辑后续再加。
contract UniswapCallback is AbstractCallback {
    event Handled(
        address indexed reactive,
        uint256 indexed originChainId,
        uint256 originTxHash,
        uint256 priceX192,
        uint256 sqrtPriceX96
    );

    uint256 public count;
    uint256 public lastPriceX192;
    uint256 public lastSqrtPriceX96;

    constructor(IPayable proxy_, address reactive_) payable AbstractCallback(proxy_, reactive_) {}

    function onEvent(
        address reactive_,
        uint256 originChainId_,
        uint256 originTxHash_,
        uint256 priceX192_,
        uint256 sqrtPriceX96_
    ) external onlyServiceProvider onlyCallbackSender(reactive_) {
        count += 1;
        lastPriceX192 = priceX192_;
        lastSqrtPriceX96 = sqrtPriceX96_;
        emit Handled(reactive_, originChainId_, originTxHash_, priceX192_, sqrtPriceX96_);
    }
}

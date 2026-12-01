// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { ISystemContract } from "@reactive/src/interfaces/ISystemContract.sol";

/**
 * @title MockSystemContract
 * @notice Test double for the Reactive system contract at
 *         0x8888888888888888888888888888888888888888. Tests `vm.etch` this contract's
 *         code onto that address, so a SettleReactive deployed in Foundry talks to
 *         the mock exactly as it would talk to the real system contract on Lasna:
 *         subscriptions and callback requests are recorded for assertions, and
 *         `debt()` always reports zero.
 */
contract MockSystemContract {
    struct Subscription {
        uint256 chainId;
        address contractAddress;
        uint256 topic0;
        uint256 topic1;
        uint256 topic2;
        uint256 topic3;
    }

    Subscription[] public subscriptions;
    uint256 public unsubscribeCount;

    uint256 public callbackCount;
    uint256 public lastCallbackChainId;
    address public lastCallbackRecipient;
    uint64 public lastCallbackGasLimit;
    bytes public lastCallbackPayload;

    function subscribe(
        uint256 chainId_,
        address contract_,
        uint256 topic0_,
        uint256 topic1_,
        uint256 topic2_,
        uint256 topic3_
    ) external {
        subscriptions.push(Subscription(chainId_, contract_, topic0_, topic1_, topic2_, topic3_));
    }

    function unsubscribe(uint256, address, uint256, uint256, uint256, uint256) external {
        unsubscribeCount++;
    }

    function subscriptionCount() external view returns (uint256) {
        return subscriptions.length;
    }

    function requestCallbackV_1_0(ISystemContract.CallbackConfiguration_V_1_0 memory config_) external {
        callbackCount++;
        lastCallbackChainId = config_.chainId;
        lastCallbackRecipient = config_.recipient;
        lastCallbackGasLimit = config_.gasLimit;
        lastCallbackPayload = config_.payload;
    }

    function requestCallback(ISystemContract.CallbackVersion, bytes memory config_) external {
        ISystemContract.CallbackConfiguration_V_1_0 memory cfg =
            abi.decode(config_, (ISystemContract.CallbackConfiguration_V_1_0));
        callbackCount++;
        lastCallbackChainId = cfg.chainId;
        lastCallbackRecipient = cfg.recipient;
        lastCallbackGasLimit = cfg.gasLimit;
        lastCallbackPayload = cfg.payload;
    }

    /// @notice IPayable surface: the mock never puts anyone in debt.
    function debt(address) external pure returns (uint256) {
        return 0;
    }

    receive() external payable {}
}

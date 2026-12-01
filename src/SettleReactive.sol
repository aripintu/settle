// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { ISystemContract } from "@reactive/src/interfaces/ISystemContract.sol";
import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { AbstractReactive } from "@reactive/src/base/AbstractReactive.sol";

/**
 * @title SettleReactive
 * @notice The Reactive Lasna half of Settle. A set-and-forget scheduler for a
 *         recurring allowance vault on Base Sepolia:
 *
 *         1. It subscribes to the network's own Cron100 event (~every 100 Lasna
 *            blocks, ≈2 minutes) — no keeper, no cron job, no server.
 *         2. It subscribes to `ScheduleSet` on the vault. When the owner configures
 *            the vault, this contract mirrors the schedule from the event payload.
 *         3. On each cron tick, if a period has fallen due, it requests a callback
 *            to the vault's `release()`. The vault pays its next unpaid period
 *            exactly once.
 *
 *         The reactive contract does the deciding; the vault does the paying and
 *         keeps the books. `react()` never reverts on unmatched logs — a revert
 *         would still be billed by the network.
 */
contract SettleReactive is AbstractReactive {
    error NotOwner();

    /// @notice Destination chain: Base Sepolia (origin of the schedule, target of callbacks).
    uint256 public constant DEST_CHAIN_ID = 84532;

    /// @notice The legacy system contract that emits Cron events on Reactive Network.
    address internal constant LEGACY_SYSTEM_ADDR = 0x0000000000000000000000000000000000fffFfF;

    /// @notice Topic 0 of `Cron100` — fires every 100 blocks (~2 minutes on Lasna).
    uint256 internal constant CRON100_TOPIC_0 = 0xb49937fb8970e19fd46d48f7e3fb00d659deac0347f79cd7cb542f0fc1503c70;

    /// @notice Topic 0 of the vault's `ScheduleSet(address,uint256,uint256,uint256)`.
    uint256 internal constant SCHEDULE_SET_TOPIC_0 = uint256(keccak256("ScheduleSet(address,uint256,uint256,uint256)"));

    uint64 internal constant CALLBACK_GAS_LIMIT = 1_000_000;

    /// @notice The human who deployed this contract and links the vault.
    address public immutable owner;

    /// @notice The SettleVault on Base Sepolia (set once via `setVault`).
    address public vault;

    // Mirrored schedule (learned from the vault's ScheduleSet event).
    bool public configured;
    bool public paused;
    address public beneficiary;
    uint256 public amountPerPeriod;
    uint256 public periodSeconds;
    uint256 public nextDueAt;
    uint256 public payoutsRequested;

    event VaultSet(address indexed vault);
    event ScheduleMirrored(address beneficiary, uint256 amountPerPeriod, uint256 periodSeconds, uint256 firstDueAt);
    event PayoutRequested(uint256 indexed count, address indexed vault, uint256 dueAt);
    event PausedChanged(bool paused);

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    /// @notice Payable so the contract can be funded with lREACT at deployment —
    ///         reactive transactions and callback requests are billed to it.
    constructor() payable {
        owner = msg.sender;
        _subscribeCron();
    }

    function _subscribeCron() internal {
        SYSTEM.subscribe(
            block.chainid, LEGACY_SYSTEM_ADDR, CRON100_TOPIC_0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE
        );
    }

    function _unsubscribeCron() internal {
        SYSTEM.unsubscribe(
            block.chainid, LEGACY_SYSTEM_ADDR, CRON100_TOPIC_0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE
        );
    }

    /**
     * @notice Link the vault and subscribe to its `ScheduleSet` events. Breaks the
     *         deployment cycle: the vault needs this contract's address at
     *         construction (immutable callback sender), so the vault is deployed
     *         second and linked here. Subscribing at runtime is a first-class
     *         Reactive feature.
     */
    function setVault(address vault_) external onlyOwner {
        if (vault != address(0)) {
            SYSTEM.unsubscribe(
                DEST_CHAIN_ID, vault, SCHEDULE_SET_TOPIC_0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE
            );
        }
        vault = vault_;
        if (vault_ != address(0)) {
            SYSTEM.subscribe(
                DEST_CHAIN_ID, vault_, SCHEDULE_SET_TOPIC_0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE
            );
        }
        emit VaultSet(vault_);
    }

    /// @notice Pause: stop the cron subscription (stops billing per tick) and make
    ///         `react()` ignore any tick that still arrives. Resume re-subscribes.
    function setPaused(bool paused_) external onlyOwner {
        paused = paused_;
        if (paused_) {
            _unsubscribeCron();
        } else {
            _subscribeCron();
        }
        emit PausedChanged(paused_);
    }

    /// @notice Settles outstanding debt from this contract's own balance.
    function coverDebt() external {
        _coverDebt();
    }

    /// @inheritdoc IReactive
    function react(LogRecord calldata log_) external override onlySystem {
        if (log_.topic0 == SCHEDULE_SET_TOPIC_0) {
            if (vault == address(0) || log_.chainId != DEST_CHAIN_ID || log_.contractAddress != vault) {
                return;
            }
            (address beneficiary_, uint256 amount_, uint256 period_, uint256 firstDue_) =
                abi.decode(log_.data, (address, uint256, uint256, uint256));
            beneficiary = beneficiary_;
            amountPerPeriod = amount_;
            periodSeconds = period_;
            nextDueAt = firstDue_;
            configured = true;
            emit ScheduleMirrored(beneficiary_, amount_, period_, firstDue_);
            return;
        }

        if (log_.topic0 == CRON100_TOPIC_0) {
            if (!configured || paused || vault == address(0)) {
                return;
            }
            if (block.timestamp < nextDueAt) {
                return;
            }
            uint256 dueAt = nextDueAt;
            nextDueAt += periodSeconds;
            payoutsRequested += 1;
            emit PayoutRequested(payoutsRequested, vault, dueAt);
            // The payload's first argument is an `address` placeholder: the callback
            // proxy overwrites it with this contract's address on delivery, which is
            // how the vault authenticates the request.
            bytes memory payload = abi.encodeWithSignature("release(address)", address(0));
            SYSTEM.requestCallbackV_1_0(
                ISystemContract.CallbackConfiguration_V_1_0({
                    chainId: DEST_CHAIN_ID, recipient: vault, gasLimit: CALLBACK_GAS_LIMIT, payload: payload
                })
            );
        }
        // Any other log falls through silently — reverting would still be billed.
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { AbstractCallback } from "@reactive/src/base/AbstractCallback.sol";

/**
 * @title SettleVault
 * @notice The destination-chain half of Settle (Base Sepolia). Holds the funds for a
 *         recurring allowance and pays the beneficiary one period at a time — but only
 *         when the authorized SettleReactive contract on Reactive Lasna asks, through
 *         the chain's Reactive callback proxy.
 *
 *         Set it and forget it: the owner configures (beneficiary, amount, period) and
 *         funds the vault once. Scheduling decisions are made by the reactive contract;
 *         this vault is the single source of truth for what has actually been paid, so
 *         a period can never be paid twice and a missed period is paid as arrears by
 *         the next successful release instead of being lost or duplicated.
 *
 *         `release()` never reverts for ordinary "not yet / not possible" conditions:
 *         it emits `PayoutSkipped` with a reason and returns, so a mistimed callback
 *         stays a cheap, auditable no-op instead of a CallbackFailure.
 */
contract SettleVault is AbstractCallback {
    error NotOwner();
    error ZeroAddress();
    error InvalidSchedule();

    /// @notice PayoutSkipped reason codes.
    uint8 public constant SKIP_NOT_DUE = 1;
    uint8 public constant SKIP_INSUFFICIENT = 2;
    uint8 public constant SKIP_INACTIVE = 3;

    /// @notice A release may land this many seconds before the exact due time, to
    ///         absorb cross-chain clock skew between Lasna and the destination chain.
    ///         `nextDueAt` always advances on the original grid, so earliness can
    ///         never compound.
    uint256 public constant EARLY_TOLERANCE = 120;

    /// @notice The human who configured the schedule and can withdraw leftovers.
    address public immutable owner;

    address public beneficiary;
    uint256 public amountPerPeriod;
    uint256 public periodSeconds;
    uint256 public nextDueAt;
    uint256 public paidPeriods;
    bool public active;

    /// @notice Emitted on every (re)configuration. The reactive contract subscribes to
    ///         this event and mirrors the schedule from its payload.
    event ScheduleSet(address beneficiary, uint256 amountPerPeriod, uint256 periodSeconds, uint256 firstDueAt);
    event Funded(address indexed from, uint256 amount);
    event Paid(uint256 indexed period, address indexed beneficiary, uint256 amount, uint256 nextDueAt);
    event PayoutSkipped(uint256 indexed period, uint8 reason);
    event ActiveChanged(bool active);
    event Withdrawn(address indexed to, uint256 amount);

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    /**
     * @param callbackProxy_ The Reactive callback proxy on this chain (bills this
     *        contract for callback execution; the only address allowed to call
     *        `release()` / `pay()`).
     * @param callbackSender_ The SettleReactive contract on Lasna authorized to
     *        trigger releases. Immutable — a wrong value means redeploying.
     */
    constructor(IPayable callbackProxy_, address callbackSender_)
        payable
        AbstractCallback(callbackProxy_, callbackSender_)
    {
        owner = msg.sender;
    }

    /// @notice Anyone may top the vault up; in practice the owner funds it once.
    receive() external payable override {
        emit Funded(msg.sender, msg.value);
    }

    /**
     * @notice Set (or replace) the allowance schedule. Starts a fresh schedule:
     *         the first period falls due one period from now, and the period counter
     *         resets. Emits `ScheduleSet`, which is what the reactive contract
     *         mirrors — no off-chain wiring step is needed after this call.
     */
    function configure(address beneficiary_, uint256 amountPerPeriod_, uint256 periodSeconds_) external onlyOwner {
        if (beneficiary_ == address(0)) revert ZeroAddress();
        if (amountPerPeriod_ == 0 || periodSeconds_ == 0) revert InvalidSchedule();
        beneficiary = beneficiary_;
        amountPerPeriod = amountPerPeriod_;
        periodSeconds = periodSeconds_;
        paidPeriods = 0;
        nextDueAt = block.timestamp + periodSeconds_;
        active = true;
        emit ScheduleSet(beneficiary_, amountPerPeriod_, periodSeconds_, nextDueAt);
        emit ActiveChanged(true);
    }

    /// @notice Pause or resume payouts without touching the schedule grid.
    function setActive(bool active_) external onlyOwner {
        active = active_;
        emit ActiveChanged(active_);
    }

    /// @notice Withdraw leftover funds back to the owner.
    function withdraw(uint256 amount_) external onlyOwner {
        _pay(payable(owner), amount_);
        emit Withdrawn(owner, amount_);
    }

    /// @notice Settles any outstanding callback debt from this contract's balance.
    function coverDebt() external {
        _coverDebt();
    }

    /**
     * @notice Pay the next unpaid period. Callable only by the callback proxy, and
     *         only when the injected sender is the authorized reactive contract.
     *         The vault decides which period is next from its own state — the caller
     *         passes no period number, so schedules can never deadlock or double-pay.
     * @param reactive_ Injected by the proxy: the reactive contract that requested
     *        this callback (the payload's first argument is overwritten on delivery).
     */
    function release(address reactive_) external onlyServiceProvider onlyCallbackSender(reactive_) {
        uint256 period = paidPeriods + 1;
        if (!active) {
            emit PayoutSkipped(period, SKIP_INACTIVE);
            return;
        }
        if (block.timestamp + EARLY_TOLERANCE < nextDueAt) {
            emit PayoutSkipped(period, SKIP_NOT_DUE);
            return;
        }
        if (address(this).balance < amountPerPeriod) {
            emit PayoutSkipped(period, SKIP_INSUFFICIENT);
            return;
        }
        paidPeriods = period;
        nextDueAt += periodSeconds;
        _pay(payable(beneficiary), amountPerPeriod);
        emit Paid(period, beneficiary, amountPerPeriod, nextDueAt);
    }
}

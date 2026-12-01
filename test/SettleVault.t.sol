// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test } from "forge-std/Test.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { AbstractPayer } from "@reactive/src/base/AbstractPayer.sol";
import { AbstractCallback } from "@reactive/src/base/AbstractCallback.sol";
import { SettleVault } from "../src/SettleVault.sol";

contract SettleVaultTest is Test {
    address internal proxy = makeAddr("callbackProxy");
    address internal reactive = makeAddr("settleReactive");
    address internal beneficiary = makeAddr("beneficiary");
    address internal attacker = makeAddr("attacker");

    SettleVault internal vault;

    uint256 internal constant AMOUNT = 0.05 ether;
    uint256 internal constant PERIOD = 600;
    uint256 internal constant T0 = 10_000;

    function setUp() public {
        vm.warp(T0);
        vault = new SettleVault(IPayable(payable(proxy)), reactive);
        vm.deal(address(vault), 10 ether);
    }

    function _configure() internal {
        vault.configure(beneficiary, AMOUNT, PERIOD);
    }

    function test_ConfigureSetsSchedule() public {
        vm.expectEmit(false, false, false, true, address(vault));
        emit SettleVault.ScheduleSet(beneficiary, AMOUNT, PERIOD, T0 + PERIOD);
        _configure();
        assertEq(vault.beneficiary(), beneficiary);
        assertEq(vault.amountPerPeriod(), AMOUNT);
        assertEq(vault.periodSeconds(), PERIOD);
        assertEq(vault.nextDueAt(), T0 + PERIOD);
        assertEq(vault.paidPeriods(), 0);
        assertTrue(vault.active());
    }

    function test_ConfigureRejectsNonOwner() public {
        vm.prank(attacker);
        vm.expectRevert(SettleVault.NotOwner.selector);
        vault.configure(beneficiary, AMOUNT, PERIOD);
    }

    function test_ConfigureRejectsZeroBeneficiary() public {
        vm.expectRevert(SettleVault.ZeroAddress.selector);
        vault.configure(address(0), AMOUNT, PERIOD);
    }

    function test_ConfigureRejectsZeroAmountOrPeriod() public {
        vm.expectRevert(SettleVault.InvalidSchedule.selector);
        vault.configure(beneficiary, 0, PERIOD);
        vm.expectRevert(SettleVault.InvalidSchedule.selector);
        vault.configure(beneficiary, AMOUNT, 0);
    }

    function test_FundEmitsFunded() public {
        vm.deal(address(this), 1 ether);
        vm.expectEmit(true, false, false, true, address(vault));
        emit SettleVault.Funded(address(this), 0.25 ether);
        (bool ok,) = address(vault).call{ value: 0.25 ether }("");
        assertTrue(ok);
    }

    function test_ReleasePaysBeneficiaryAtDue() public {
        _configure();
        vm.warp(T0 + PERIOD);
        vm.expectEmit(true, true, false, true, address(vault));
        emit SettleVault.Paid(1, beneficiary, AMOUNT, T0 + 2 * PERIOD);
        vm.prank(proxy);
        vault.release(reactive);
        assertEq(beneficiary.balance, AMOUNT);
        assertEq(vault.paidPeriods(), 1);
        assertEq(vault.nextDueAt(), T0 + 2 * PERIOD);
    }

    function test_ReleaseWithinTolerancePays() public {
        _configure();
        vm.warp(T0 + PERIOD - 60); // 60s early, inside the 120s tolerance
        vm.prank(proxy);
        vault.release(reactive);
        assertEq(beneficiary.balance, AMOUNT);
        assertEq(vault.paidPeriods(), 1);
    }

    function test_ReleaseTooEarlySkips() public {
        _configure();
        vm.warp(T0 + PERIOD - 121); // outside tolerance
        vm.expectEmit(true, false, false, true, address(vault));
        emit SettleVault.PayoutSkipped(1, 1); // SKIP_NOT_DUE
        vm.prank(proxy);
        vault.release(reactive);
        assertEq(beneficiary.balance, 0);
        assertEq(vault.paidPeriods(), 0);
    }

    function test_ReleaseInsufficientBalanceSkips() public {
        _configure();
        vm.deal(address(vault), AMOUNT - 1);
        vm.warp(T0 + PERIOD);
        vm.expectEmit(true, false, false, true, address(vault));
        emit SettleVault.PayoutSkipped(1, 2); // SKIP_INSUFFICIENT
        vm.prank(proxy);
        vault.release(reactive);
        assertEq(beneficiary.balance, 0);
        assertEq(vault.paidPeriods(), 0);
    }

    function test_ReleaseInactiveSkips() public {
        _configure();
        vault.setActive(false);
        vm.warp(T0 + PERIOD);
        vm.expectEmit(true, false, false, true, address(vault));
        emit SettleVault.PayoutSkipped(1, 3); // SKIP_INACTIVE
        vm.prank(proxy);
        vault.release(reactive);
        assertEq(beneficiary.balance, 0);
    }

    function test_DoubleReleasePaysOnlyOnce() public {
        _configure();
        vm.warp(T0 + PERIOD);
        vm.prank(proxy);
        vault.release(reactive);
        vm.prank(proxy);
        vault.release(reactive); // same instant: next period is a full period away
        assertEq(beneficiary.balance, AMOUNT);
        assertEq(vault.paidPeriods(), 1);
    }

    function test_ReleaseRejectsDirectCaller() public {
        _configure();
        vm.warp(T0 + PERIOD);
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, attacker, proxy));
        vault.release(reactive);
    }

    function test_ReleaseRejectsWrongReactiveSender() public {
        _configure();
        vm.warp(T0 + PERIOD);
        vm.prank(proxy);
        vm.expectRevert(abi.encodeWithSelector(AbstractCallback.CallbackNotAuthorized.selector, attacker, reactive));
        vault.release(attacker);
    }

    function test_WithdrawReturnsFundsToOwner() public {
        uint256 before = address(this).balance;
        vault.withdraw(1 ether);
        assertEq(address(this).balance, before + 1 ether);
        assertEq(address(vault).balance, 9 ether);
    }

    function test_WithdrawRejectsNonOwner() public {
        vm.prank(attacker);
        vm.expectRevert(SettleVault.NotOwner.selector);
        vault.withdraw(1 ether);
    }

    // The test contract is the vault owner and must be able to receive withdrawals.
    receive() external payable {}
}

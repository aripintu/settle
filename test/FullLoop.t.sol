// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test } from "forge-std/Test.sol";
import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { SettleVault } from "../src/SettleVault.sol";
import { SettleReactive } from "../src/SettleReactive.sol";
import { MockSystemContract } from "./mocks/MockSystemContract.sol";

/**
 * @notice End-to-end simulation of the live loop, with the mock system contract
 *         etched at the real system address standing in for Reactive Network:
 *
 *         vault.configure() emits ScheduleSet (Base Sepolia)
 *           -> network delivers it to SettleReactive.react() (Lasna)
 *           -> Cron100 tick at/after the due time
 *           -> SettleReactive requests a callback through the system contract
 *           -> the callback proxy delivers release() to the vault
 *           -> the beneficiary is paid, exactly once per period.
 */
contract FullLoopTest is Test {
    address internal constant SYSTEM_ADDR = 0x8888888888888888888888888888888888888888;
    address internal constant LEGACY_SYSTEM = 0x0000000000000000000000000000000000fffFfF;
    uint256 internal constant CRON100_TOPIC = 0xb49937fb8970e19fd46d48f7e3fb00d659deac0347f79cd7cb542f0fc1503c70;
    uint256 internal constant SCHEDULE_SET_TOPIC = uint256(keccak256("ScheduleSet(address,uint256,uint256,uint256)"));
    uint256 internal constant BASE_SEPOLIA = 84532;

    address internal proxy = makeAddr("baseSepoliaCallbackProxy");
    address internal beneficiary = makeAddr("beneficiary");

    MockSystemContract internal sys;
    SettleReactive internal rsc;
    SettleVault internal vault;

    uint256 internal constant AMOUNT = 0.05 ether;
    uint256 internal constant PERIOD = 600;
    uint256 internal constant T0 = 1_000_000;

    function setUp() public {
        vm.warp(T0);
        MockSystemContract mock = new MockSystemContract();
        vm.etch(SYSTEM_ADDR, address(mock).code);
        sys = MockSystemContract(payable(SYSTEM_ADDR));

        rsc = new SettleReactive();
        vault = new SettleVault(IPayable(payable(proxy)), address(rsc));
        rsc.setVault(address(vault));
    }

    function _deliverSchedule() internal {
        IReactive.LogRecord memory r;
        r.chainId = BASE_SEPOLIA;
        r.contractAddress = address(vault);
        r.topic0 = SCHEDULE_SET_TOPIC;
        r.data = abi.encode(vault.beneficiary(), vault.amountPerPeriod(), vault.periodSeconds(), vault.nextDueAt());
        r.opCode = 1;
        vm.prank(SYSTEM_ADDR);
        rsc.react(r);
    }

    function _tick() internal {
        IReactive.LogRecord memory r;
        r.chainId = 5318007;
        r.contractAddress = LEGACY_SYSTEM;
        r.topic0 = CRON100_TOPIC;
        r.data = abi.encode(block.number);
        r.opCode = 1;
        vm.prank(SYSTEM_ADDR);
        rsc.react(r);
    }

    function _deliverCallback() internal {
        // The recorded payload must be exactly release(address) with the
        // zero-address placeholder the proxy overwrites with the RSC's address.
        bytes memory payload = sys.lastCallbackPayload();
        assertEq(payload, abi.encodeWithSignature("release(address)", address(0)));
        vm.prank(proxy);
        vault.release(address(rsc));
    }

    function _fund(uint256 amount_) internal {
        vm.deal(address(this), amount_);
        (bool ok,) = address(vault).call{ value: amount_ }("");
        assertTrue(ok);
    }

    function test_FullLoopPaysTwoConsecutivePeriods() public {
        _fund(0.5 ether);
        vault.configure(beneficiary, AMOUNT, PERIOD);
        _deliverSchedule();
        assertTrue(rsc.configured());
        assertEq(rsc.nextDueAt(), T0 + PERIOD);

        // Period 1.
        vm.warp(T0 + PERIOD);
        _tick();
        assertEq(sys.callbackCount(), 1);
        assertEq(sys.lastCallbackRecipient(), address(vault));
        _deliverCallback();
        assertEq(beneficiary.balance, AMOUNT);
        assertEq(vault.paidPeriods(), 1);
        assertEq(vault.nextDueAt(), T0 + 2 * PERIOD);

        // A stray duplicate delivery in the same period pays nothing more.
        vm.prank(proxy);
        vault.release(address(rsc));
        assertEq(beneficiary.balance, AMOUNT);

        // Period 2.
        vm.warp(T0 + 2 * PERIOD);
        _tick();
        assertEq(sys.callbackCount(), 2);
        _deliverCallback();
        assertEq(beneficiary.balance, 2 * AMOUNT);
        assertEq(vault.paidPeriods(), 2);
    }

    function test_FullLoopInsufficientFundsSkipsThenPaysArrears() public {
        _fund(AMOUNT - 0.01 ether); // not quite one period
        vault.configure(beneficiary, AMOUNT, PERIOD);
        _deliverSchedule();

        vm.warp(T0 + PERIOD);
        _tick();
        _deliverCallback(); // vault skips: insufficient balance
        assertEq(vault.paidPeriods(), 0);
        assertEq(beneficiary.balance, 0);

        // Owner tops up; the next scheduled request pays the missed period as
        // arrears — the vault still owes period 1 and pays exactly that one.
        _fund(0.1 ether);
        vm.warp(T0 + 2 * PERIOD);
        _tick();
        assertEq(sys.callbackCount(), 2);
        _deliverCallback();
        assertEq(vault.paidPeriods(), 1);
        assertEq(beneficiary.balance, AMOUNT);
    }

    receive() external payable {}
}

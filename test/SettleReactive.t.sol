// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test } from "forge-std/Test.sol";
import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { AbstractPayer } from "@reactive/src/base/AbstractPayer.sol";
import { SettleReactive } from "../src/SettleReactive.sol";
import { MockSystemContract } from "./mocks/MockSystemContract.sol";

contract SettleReactiveTest is Test {
    address internal constant SYSTEM_ADDR = 0x8888888888888888888888888888888888888888;
    address internal constant LEGACY_SYSTEM = 0x0000000000000000000000000000000000fffFfF;
    uint256 internal constant CRON100_TOPIC = 0xb49937fb8970e19fd46d48f7e3fb00d659deac0347f79cd7cb542f0fc1503c70;
    uint256 internal constant SCHEDULE_SET_TOPIC = uint256(keccak256("ScheduleSet(address,uint256,uint256,uint256)"));
    uint256 internal constant BASE_SEPOLIA = 84532;

    address internal vaultAddr = makeAddr("vault");
    address internal beneficiary = makeAddr("beneficiary");
    address internal attacker = makeAddr("attacker");

    MockSystemContract internal sys;
    SettleReactive internal rsc;

    uint256 internal constant AMOUNT = 0.05 ether;
    uint256 internal constant PERIOD = 600;
    uint256 internal constant T0 = 10_000;
    uint256 internal constant FIRST_DUE = T0 + PERIOD;

    function setUp() public {
        vm.warp(T0);
        MockSystemContract mock = new MockSystemContract();
        vm.etch(SYSTEM_ADDR, address(mock).code);
        sys = MockSystemContract(payable(SYSTEM_ADDR));
        rsc = new SettleReactive();
    }

    function _log(uint256 chainId_, address contract_, uint256 topic0_, bytes memory data_)
        internal
        pure
        returns (IReactive.LogRecord memory r)
    {
        r.chainId = chainId_;
        r.contractAddress = contract_;
        r.topic0 = topic0_;
        r.data = data_;
        r.opCode = 1;
    }

    function _scheduleLog(address from_) internal view returns (IReactive.LogRecord memory) {
        return _log(BASE_SEPOLIA, from_, SCHEDULE_SET_TOPIC, abi.encode(beneficiary, AMOUNT, PERIOD, FIRST_DUE));
    }

    function _cronLog() internal pure returns (IReactive.LogRecord memory) {
        return _log(5318007, LEGACY_SYSTEM, CRON100_TOPIC, abi.encode(uint256(0)));
    }

    function _mirror() internal {
        rsc.setVault(vaultAddr);
        vm.prank(SYSTEM_ADDR);
        rsc.react(_scheduleLog(vaultAddr));
    }

    function test_ConstructorSubscribesToCron100() public view {
        assertEq(sys.subscriptionCount(), 1);
        (uint256 chainId, address contractAddress, uint256 topic0,,,) = sys.subscriptions(0);
        assertEq(chainId, block.chainid);
        assertEq(contractAddress, LEGACY_SYSTEM);
        assertEq(topic0, CRON100_TOPIC);
    }

    function test_SetVaultSubscribesToScheduleSet() public {
        rsc.setVault(vaultAddr);
        assertEq(sys.subscriptionCount(), 2);
        (uint256 chainId, address contractAddress, uint256 topic0,,,) = sys.subscriptions(1);
        assertEq(chainId, BASE_SEPOLIA);
        assertEq(contractAddress, vaultAddr);
        assertEq(topic0, SCHEDULE_SET_TOPIC);
        assertEq(rsc.vault(), vaultAddr);
    }

    function test_SetVaultRejectsNonOwner() public {
        vm.prank(attacker);
        vm.expectRevert(SettleReactive.NotOwner.selector);
        rsc.setVault(vaultAddr);
    }

    function test_ReactMirrorsSchedule() public {
        rsc.setVault(vaultAddr);
        vm.expectEmit(false, false, false, true, address(rsc));
        emit SettleReactive.ScheduleMirrored(beneficiary, AMOUNT, PERIOD, FIRST_DUE);
        vm.prank(SYSTEM_ADDR);
        rsc.react(_scheduleLog(vaultAddr));
        assertTrue(rsc.configured());
        assertEq(rsc.beneficiary(), beneficiary);
        assertEq(rsc.amountPerPeriod(), AMOUNT);
        assertEq(rsc.periodSeconds(), PERIOD);
        assertEq(rsc.nextDueAt(), FIRST_DUE);
    }

    function test_ReactIgnoresScheduleFromOtherContract() public {
        rsc.setVault(vaultAddr);
        vm.prank(SYSTEM_ADDR);
        rsc.react(_scheduleLog(attacker));
        assertFalse(rsc.configured());
    }

    function test_ReactRejectsNonSystemCaller() public {
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, attacker, SYSTEM_ADDR));
        rsc.react(_cronLog());
    }

    function test_CronBeforeDueRequestsNothing() public {
        _mirror();
        vm.prank(SYSTEM_ADDR);
        rsc.react(_cronLog());
        assertEq(sys.callbackCount(), 0);
        assertEq(rsc.payoutsRequested(), 0);
    }

    function test_CronWhenDueRequestsCallback() public {
        _mirror();
        vm.warp(FIRST_DUE);
        vm.expectEmit(true, true, false, true, address(rsc));
        emit SettleReactive.PayoutRequested(1, vaultAddr, FIRST_DUE);
        vm.prank(SYSTEM_ADDR);
        rsc.react(_cronLog());
        assertEq(sys.callbackCount(), 1);
        assertEq(sys.lastCallbackChainId(), BASE_SEPOLIA);
        assertEq(sys.lastCallbackRecipient(), vaultAddr);
        assertEq(sys.lastCallbackGasLimit(), 1_000_000);
        assertEq(sys.lastCallbackPayload(), abi.encodeWithSignature("release(address)", address(0)));
        assertEq(rsc.payoutsRequested(), 1);
        assertEq(rsc.nextDueAt(), FIRST_DUE + PERIOD);
    }

    function test_CronUnconfiguredRequestsNothing() public {
        vm.warp(FIRST_DUE);
        vm.prank(SYSTEM_ADDR);
        rsc.react(_cronLog());
        assertEq(sys.callbackCount(), 0);
    }

    function test_PauseUnsubscribesAndBlocksCron() public {
        _mirror();
        vm.warp(FIRST_DUE);
        rsc.setPaused(true);
        assertEq(sys.unsubscribeCount(), 1);
        vm.prank(SYSTEM_ADDR);
        rsc.react(_cronLog());
        assertEq(sys.callbackCount(), 0);
        // Resume re-subscribes, and the still-due period fires on the next tick.
        rsc.setPaused(false);
        assertEq(sys.subscriptionCount(), 3); // cron (ctor) + vault + cron (resume)
        vm.prank(SYSTEM_ADDR);
        rsc.react(_cronLog());
        assertEq(sys.callbackCount(), 1);
    }

    function test_UnrelatedLogFallsThrough() public {
        _mirror();
        vm.warp(FIRST_DUE);
        vm.prank(SYSTEM_ADDR);
        rsc.react(_log(BASE_SEPOLIA, vaultAddr, uint256(keccak256("SomethingElse()")), bytes("")));
        assertEq(sys.callbackCount(), 0);
    }
}

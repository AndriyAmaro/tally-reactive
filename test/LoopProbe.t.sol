// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test } from "forge-std/Test.sol";
import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { ISystemContract } from "@reactive/src/interfaces/ISystemContract.sol";
import { AbstractPayer } from "@reactive/src/base/AbstractPayer.sol";
import { AbstractCallback } from "@reactive/src/base/AbstractCallback.sol";
import { LoopOrigin } from "../src/probe/LoopOrigin.sol";
import { LoopReactive } from "../src/probe/LoopReactive.sol";
import { LoopReceiver } from "../src/probe/LoopReceiver.sol";

/// @dev Stands in for the Reactive system contract at 0x8888...8888: records subscriptions and callback requests.
contract MockSystem {
    uint256 public subscriptions;
    uint256 public lastChainId;
    address public lastContract;
    uint256 public lastTopic0;
    ISystemContract.CallbackConfiguration_V_1_0 public lastCallback;

    receive() external payable {}

    function debt(address) external pure returns (uint256) {
        return 0;
    }

    function subscribe(uint256 chainId_, address contract_, uint256 topic0_, uint256, uint256, uint256) external {
        subscriptions++;
        (lastChainId, lastContract, lastTopic0) = (chainId_, contract_, topic0_);
    }

    function requestCallbackV_1_0(ISystemContract.CallbackConfiguration_V_1_0 memory config_) external {
        lastCallback = config_;
    }
}

contract LoopProbeTest is Test {
    address constant SYSTEM = 0x8888888888888888888888888888888888888888;
    uint256 constant ORIGIN_CHAIN = 11155111;
    uint256 constant DEST_CHAIN = 11155111;

    LoopOrigin origin;
    LoopReactive reactive;
    LoopReceiver receiver;
    address proxy = makeAddr("callbackProxy");

    function setUp() public {
        vm.etch(SYSTEM, address(new MockSystem()).code);
        origin = new LoopOrigin();
        reactive = new LoopReactive(ORIGIN_CHAIN, address(origin), DEST_CHAIN);
        receiver = new LoopReceiver(IPayable(payable(proxy)), address(reactive));
        reactive.setDestination(address(receiver));
    }

    function _pingLog(uint256 id, uint256 sentAt) internal view returns (IReactive.LogRecord memory log_) {
        log_.chainId = ORIGIN_CHAIN;
        log_.contractAddress = address(origin);
        log_.topic0 = reactive.PING_TOPIC();
        log_.topic1 = id;
        log_.data = abi.encode(sentAt);
        log_.blockNumber = 777;
    }

    function test_constructor_subscribes_to_ping_on_the_origin() public view {
        MockSystem s = MockSystem(payable(SYSTEM));
        assertEq(s.subscriptions(), 1);
        assertEq(s.lastChainId(), ORIGIN_CHAIN);
        assertEq(s.lastContract(), address(origin));
        assertEq(s.lastTopic0(), uint256(keccak256("Ping(uint256,uint256)")));
    }

    function test_ping_topic_matches_the_event_the_origin_emits() public {
        vm.recordLogs();
        origin.ping();
        assertEq(uint256(vm.getRecordedLogs()[0].topics[0]), reactive.PING_TOPIC());
    }

    function test_react_requests_a_pong_with_the_origin_time_and_block() public {
        IReactive.LogRecord memory log_ = _pingLog(5, 1_700_000_000);
        vm.prank(SYSTEM);
        reactive.react(log_);
        (uint256 chainId, address recipient, uint64 gasLimit, bytes memory payload) =
            MockSystem(payable(SYSTEM)).lastCallback();
        assertEq(chainId, DEST_CHAIN);
        assertEq(recipient, address(receiver));
        assertEq(gasLimit, reactive.CALLBACK_GAS());
        assertEq(payload, abi.encodeWithSignature(
            "pong(address,uint256,uint256,uint256)", address(0), uint256(5), uint256(1_700_000_000), uint256(777)
        ));
    }

    function test_only_the_system_contract_may_call_react() public {
        IReactive.LogRecord memory log_ = _pingLog(1, 1);
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, address(this), SYSTEM));
        reactive.react(log_);
    }

    function test_react_rejects_a_log_from_another_contract() public {
        IReactive.LogRecord memory log_ = _pingLog(1, 1);
        log_.contractAddress = makeAddr("impostor");
        vm.prank(SYSTEM);
        vm.expectRevert(LoopReactive.UnexpectedLog.selector);
        reactive.react(log_);
    }

    function test_react_refuses_before_the_destination_is_wired() public {
        LoopReactive fresh = new LoopReactive(ORIGIN_CHAIN, address(origin), DEST_CHAIN);
        IReactive.LogRecord memory log_ = _pingLog(1, 1);
        vm.prank(SYSTEM);
        vm.expectRevert(LoopReactive.NoDestination.selector);
        fresh.react(log_);
    }

    function test_only_the_owner_wires_the_destination() public {
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(LoopReactive.NotOwner.selector);
        reactive.setDestination(address(1));
    }

    function test_pong_from_the_proxy_on_behalf_of_our_reactive_is_recorded() public {
        vm.warp(1_700_000_003);
        vm.expectEmit(true, false, false, true, address(receiver));
        emit LoopReceiver.Pong(5, 1_700_000_000, 1_700_000_003, 777, block.number);
        vm.prank(proxy);
        receiver.pong(address(reactive), 5, 1_700_000_000, 777);
        assertEq(receiver.pongs(), 1);
    }

    function test_pong_from_anyone_but_the_proxy_is_refused() public {
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, address(this), proxy));
        receiver.pong(address(reactive), 1, 1, 1);
    }

    function test_pong_for_another_reactive_contract_is_refused() public {
        address other = makeAddr("otherReactive");
        vm.prank(proxy);
        vm.expectRevert(abi.encodeWithSelector(AbstractCallback.CallbackNotAuthorized.selector, other, address(reactive)));
        receiver.pong(other, 1, 1, 1);
    }
}

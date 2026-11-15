// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test, Vm } from "forge-std/Test.sol";
import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { ISystemContract } from "@reactive/src/interfaces/ISystemContract.sol";

/// @title SystemStub
/// @notice Etched at the Reactive system address in tests. Records subscriptions and queues callback requests,
///         the two things a reactive contract asks of the network.
contract SystemStub {
    struct Subscription {
        uint256 chainId;
        address origin;
        uint256 topic0;
    }

    Subscription[] public subscriptions;
    ISystemContract.CallbackConfiguration_V_1_0[] internal _queue;

    receive() external payable {}

    function debt(address) external pure returns (uint256) {
        return 0;
    }

    function subscribe(uint256 chainId_, address contract_, uint256 topic0_, uint256, uint256, uint256) external {
        subscriptions.push(Subscription(chainId_, contract_, topic0_));
    }

    function unsubscribe(uint256, address, uint256, uint256, uint256, uint256) external {}

    function requestCallbackV_1_0(ISystemContract.CallbackConfiguration_V_1_0 memory config_) external {
        _queue.push(config_);
    }

    function subscriptionCount() external view returns (uint256) {
        return subscriptions.length;
    }

    function isSubscribed(uint256 chainId_, address origin_, uint256 topic0_) external view returns (bool) {
        for (uint256 i; i < subscriptions.length; ++i) {
            Subscription memory s = subscriptions[i];
            if (s.chainId == chainId_ && s.origin == origin_ && s.topic0 == topic0_) return true;
        }
        return false;
    }

    function drain() external returns (ISystemContract.CallbackConfiguration_V_1_0[] memory out) {
        out = _queue;
        delete _queue;
    }
}

/// @title LoopSim
/// @notice A small stand-in for the Reactive network inside Foundry: events the reactive contract subscribed to are
///         delivered to react() with the chain their emitter lives on, and the callbacks it requests are delivered
///         through the proxy, with the first payload argument set to the reactive contract's address the way the
///         network does it, and only to a contract on the chain the callback names. Repeats until nothing moves.
abstract contract LoopSim is Test {
    address internal constant SYSTEM = 0x8888888888888888888888888888888888888888;
    uint256 internal constant CHAIN = 84532; // Base Sepolia: every contract, unless placed elsewhere
    uint256 internal constant DEST = 1301; // Unichain Sepolia
    mapping(address => uint256) internal chainOf; // where a contract lives, when not on CHAIN

    address internal proxy = makeAddr("callbackProxy");
    IReactive internal simReactive;
    uint256 internal reactsDelivered;
    uint256 internal callbacksDelivered;

    struct Seen {
        address emitter;
        bytes32[4] topics;
        bytes data;
    }

    Seen[] internal seen; // every log the loop went through, so a test can ask whether an event happened

    function _installSystem() internal {
        vm.etch(SYSTEM, address(new SystemStub()).code);
        vm.recordLogs();
    }

    function _system() internal pure returns (SystemStub) {
        return SystemStub(payable(SYSTEM));
    }

    /// @notice Runs the loop until no subscribed event and no queued callback is left.
    function _settle() internal {
        for (uint256 round; round < 16; ++round) {
            Vm.Log[] memory logs = vm.getRecordedLogs();
            uint256 reacted;
            for (uint256 i; i < logs.length; ++i) {
                if (logs[i].topics.length == 0) continue;
                _remember(logs[i]);
                if (!_system().isSubscribed(_chainOf(logs[i].emitter), logs[i].emitter, uint256(logs[i].topics[0]))) continue;
                vm.prank(SYSTEM);
                simReactive.react(_record(logs[i]));
                reacted++;
            }
            ISystemContract.CallbackConfiguration_V_1_0[] memory calls = _system().drain();
            for (uint256 i; i < calls.length; ++i) {
                require(calls[i].chainId == _chainOf(calls[i].recipient), "callback sent to the wrong chain");
                bytes memory payload = calls[i].payload;
                bytes32 sender = bytes32(uint256(uint160(address(simReactive))));
                assembly { mstore(add(payload, 36), sender) } // first argument: 32 (length) + 4 (selector)
                vm.prank(proxy);
                (bool ok, bytes memory err) = calls[i].recipient.call{ gas: calls[i].gasLimit }(payload);
                if (!ok) assembly { revert(add(err, 32), mload(err)) }
            }
            reactsDelivered += reacted;
            callbacksDelivered += calls.length;
            if (reacted == 0 && calls.length == 0) return;
        }
        revert("loop did not settle in 16 rounds");
    }

    function _chainOf(address a) internal view returns (uint256) {
        return chainOf[a] == 0 ? CHAIN : chainOf[a];
    }

    function _remember(Vm.Log memory l) internal {
        Seen storage s = seen.push();
        s.emitter = l.emitter;
        s.data = l.data;
        for (uint256 j; j < l.topics.length && j < 4; ++j) s.topics[j] = l.topics[j];
    }

    function _saw(address emitter, bytes32[4] memory topics) internal view returns (bool) {
        for (uint256 i; i < seen.length; ++i) {
            Seen storage s = seen[i];
            if (s.emitter != emitter) continue;
            bool same = true;
            for (uint256 j; j < 4; ++j) same = same && s.topics[j] == topics[j];
            if (same) return true;
        }
        return false;
    }

    function _record(Vm.Log memory l) internal view returns (IReactive.LogRecord memory r) {
        r.chainId = _chainOf(l.emitter);
        r.contractAddress = l.emitter;
        r.topic0 = uint256(l.topics[0]);
        if (l.topics.length > 1) r.topic1 = uint256(l.topics[1]);
        if (l.topics.length > 2) r.topic2 = uint256(l.topics[2]);
        if (l.topics.length > 3) r.topic3 = uint256(l.topics[3]);
        r.data = l.data;
        r.blockNumber = block.number;
        r.opCode = l.topics.length;
    }
}

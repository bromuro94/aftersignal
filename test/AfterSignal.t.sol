// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test} from "forge-std/Test.sol";
import {IPayable} from "@reactive/src/interfaces/IPayable.sol";
import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {ISystemContract} from "@reactive/src/interfaces/ISystemContract.sol";
import {InheritanceVault} from "../src/InheritanceVault.sol";
import {InheritanceReactive} from "../src/InheritanceReactive.sol";

/// @dev Stand-in for the Reactive system contract / callback proxy.
///      Etched at 0x8888... so AbstractReactive's SYSTEM points at it.
contract MockSystem {
    uint256 public subscribeCalls;
    uint256 public unsubscribeCalls;
    uint256 public callbackCalls;
    uint256 public lastCallbackChainId;
    address public lastCallbackRecipient;
    bytes public lastCallbackPayload;

    function subscribe(uint256, address, uint256, uint256, uint256, uint256) external {
        subscribeCalls++;
    }

    function unsubscribe(uint256, address, uint256, uint256, uint256, uint256) external {
        unsubscribeCalls++;
    }

    function requestCallbackV_1_0(ISystemContract.CallbackConfiguration_V_1_0 memory config_) external {
        callbackCalls++;
        lastCallbackChainId = config_.chainId;
        lastCallbackRecipient = config_.recipient;
        lastCallbackPayload = config_.payload;
    }

    function debt(address) external pure returns (uint256) {
        return 0;
    }

    receive() external payable {}
}

contract MockStock {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    function mint(address to, uint256 amount) external { balanceOf[to] += amount; }
    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount; return true;
    }
    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount; balanceOf[to] += amount; return true;
    }
    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount; balanceOf[to] += amount; return true;
    }
}

contract AfterSignalTest is Test {
    address internal constant SYSTEM_ADDR = 0x8888888888888888888888888888888888888888;
    address internal constant LEGACY_SYSTEM = 0x0000000000000000000000000000000000fffFfF;
    uint256 internal constant CRON100_TOPIC0 =
        0xb49937fb8970e19fd46d48f7e3fb00d659deac0347f79cd7cb542f0fc1503c70;
    uint256 internal constant BASE_SEPOLIA = 84532;
    uint256 internal constant PERIOD = 30 days;

    MockSystem internal system;
    InheritanceReactive internal reactive;
    InheritanceVault internal vault;
    address internal beneficiary = makeAddr("beneficiary");
    uint256 internal start;

    function setUp() public {
        vm.warp(1_800_000_000);
        start = block.timestamp;

        MockSystem impl = new MockSystem();
        vm.etch(SYSTEM_ADDR, address(impl).code);
        system = MockSystem(payable(SYSTEM_ADDR));

        reactive = new InheritanceReactive{value: 1 ether}(BASE_SEPOLIA, start, PERIOD);
        vault = new InheritanceVault{value: 0.05 ether}(
            IPayable(payable(SYSTEM_ADDR)), address(reactive), beneficiary, PERIOD
        );
        reactive.setVault(address(vault), vault.deadline());
    }

    function _log(uint256 chainId, address emitter, uint256 topic0, bytes memory data)
        internal
        pure
        returns (IReactive.LogRecord memory)
    {
        return IReactive.LogRecord({
            chainId: chainId,
            contractAddress: emitter,
            topic0: topic0,
            topic1: 0,
            topic2: 0,
            topic3: 0,
            data: data,
            blockNumber: 1,
            opCode: 2,
            blockHash: 0,
            txHash: 0,
            logIndex: 0
        });
    }

    function _cron() internal {
        vm.prank(SYSTEM_ADDR);
        reactive.react(_log(5318007, LEGACY_SYSTEM, CRON100_TOPIC0, abi.encode(block.number)));
    }

    function testSubscriptionsOnDeployAndLink() public view {
        // 1 CRON subscription in constructor + 6 vault event subscriptions.
        assertEq(system.subscribeCalls(), 7);
        assertEq(reactive.deadline(), start + PERIOD);
    }

    function testDepositCountsAsHeartbeatAndTracksBalance() public {
        vm.warp(start + 10 days);
        vault.deposit{value: 2 ether}();
        assertEq(vault.inheritanceBalance(), 2 ether);
        assertEq(vault.lastHeartbeat(), start + 10 days);
        assertEq(vault.deadline(), start + 10 days + PERIOD);
    }

    function testCronBeforeDeadlineDoesNothing() public {
        vm.warp(start + PERIOD - 1);
        _cron();
        assertEq(system.callbackCalls(), 0);
        assertFalse(reactive.releaseRequested());
    }

    function testCronAfterDeadlineRequestsReleaseCallback() public {
        vm.warp(start + PERIOD + 1);
        _cron();
        assertEq(system.callbackCalls(), 1);
        assertEq(system.lastCallbackChainId(), BASE_SEPOLIA);
        assertEq(system.lastCallbackRecipient(), address(vault));
        bytes memory expected =
            abi.encodeWithSignature("release(address,uint256)", address(0), start + PERIOD);
        assertEq(system.lastCallbackPayload(), expected);
        // Second tick must not double-request.
        _cron();
        assertEq(system.callbackCalls(), 1);
    }

    function testHeartbeatEventMirrorsNewDeadlineAndCancelsRelease() public {
        vm.warp(start + PERIOD + 1);
        _cron();
        assertTrue(reactive.releaseRequested());

        uint256 ts = start + PERIOD + 100;
        uint256 dl = ts + PERIOD;
        uint256 topic0 = uint256(keccak256("Heartbeat(address,uint256,uint256)"));
        vm.prank(SYSTEM_ADDR);
        reactive.react(_log(BASE_SEPOLIA, address(vault), topic0, abi.encode(ts, dl)));

        assertEq(reactive.deadline(), dl);
        assertFalse(reactive.releaseRequested());
    }

    function testReleasePaysBeneficiary() public {
        vault.deposit{value: 3 ether}();
        vm.warp(start + PERIOD + 1);
        uint256 before = beneficiary.balance;
        vm.prank(SYSTEM_ADDR);
        vault.release(address(reactive), start + PERIOD);
        assertEq(beneficiary.balance, before + 3 ether);
        assertTrue(vault.released());
        assertEq(vault.inheritanceBalance(), 0);
    }

    function testReleaseRejectsStaleDeadline() public {
        vault.deposit{value: 1 ether}();
        vm.warp(start + 5 days);
        vault.heartbeat(); // deadline moves forward
        vm.warp(start + PERIOD + 1); // past the OLD deadline only
        vm.prank(SYSTEM_ADDR);
        vm.expectRevert();
        vault.release(address(reactive), start + PERIOD);
    }

    function testReleaseRejectsDirectCallers() public {
        vm.warp(start + PERIOD + 1);
        vm.expectRevert(); // not the callback proxy
        vault.release(address(reactive), start + PERIOD);
    }

    function testReleaseRejectsWrongReactiveSender() public {
        vm.warp(start + PERIOD + 1);
        vm.prank(SYSTEM_ADDR);
        vm.expectRevert();
        vault.release(makeAddr("impostor"), start + PERIOD);
    }

    function testReactRejectsNonSystemCallers() public {
        vm.expectRevert();
        reactive.react(_log(5318007, LEGACY_SYSTEM, CRON100_TOPIC0, abi.encode(block.number)));
    }

    function testOwnerWithdrawWhileAlive() public {
        vault.deposit{value: 2 ether}();
        uint256 before = address(this).balance;
        vault.withdraw(0.5 ether);
        assertEq(address(this).balance, before + 0.5 ether);
        assertEq(vault.inheritanceBalance(), 1.5 ether);
    }

    function testPauseUnsubscribesEverything() public {
        reactive.setPaused(true);
        assertEq(system.unsubscribeCalls(), 7);
        vm.warp(start + PERIOD + 1);
        _cron();
        assertEq(system.callbackCalls(), 0);
    }

    function testTokenizedStockDepositAndRelease() public {
        MockStock stock = new MockStock();
        stock.mint(address(this), 100 ether);
        stock.approve(address(vault), 40 ether);
        vm.warp(start + 3 days);
        vault.depositToken(address(stock), 40 ether);
        assertEq(vault.tokenBalance(address(stock)), 40 ether);
        assertEq(vault.deadline(), start + 3 days + PERIOD);

        vm.warp(start + 3 days + PERIOD + 1);
        vm.prank(SYSTEM_ADDR);
        vault.release(address(reactive), start + 3 days + PERIOD);
        assertEq(stock.balanceOf(beneficiary), 40 ether);
        assertEq(vault.tokenBalance(address(stock)), 0);
    }

    receive() external payable {}
}

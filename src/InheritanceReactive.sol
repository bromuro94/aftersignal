// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {ISystemContract} from "@reactive/src/interfaces/ISystemContract.sol";
import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {AbstractReactive} from "@reactive/src/base/AbstractReactive.sol";

/// @title InheritanceReactive
/// @notice Reactive Smart Contract (RSC) for AfterSignal.
/// @dev Deployed on Reactive Lasna (testnet) or Reactive mainnet. It mirrors
///      the vault's heartbeat deadline by subscribing to vault events on the
///      destination chain, and subscribes to Reactive CRON ticks so it can
///      check the deadline on a schedule with no off-chain keeper. When the
///      deadline passes in silence, it requests a callback that releases the
///      vault to the beneficiary.
contract InheritanceReactive is AbstractReactive {
    error NotOwner(address caller);
    error VaultAlreadySet(address vault);
    error ZeroAddress();

    event VaultLinked(address indexed vault, uint256 destinationChainId);
    event DeadlineMirrored(uint256 lastHeartbeat, uint256 deadline);
    event ReleaseRequested(address indexed vault, uint256 deadline, uint256 timestamp);
    event PausedChanged(bool paused);

    /// @dev Legacy system contract emits Cron events on Reactive Network.
    address internal constant LEGACY_SYSTEM = 0x0000000000000000000000000000000000fffFfF;
    /// @dev Cron100: roughly every 100 blocks (~2 minutes on Omni).
    uint256 internal constant CRON100_TOPIC0 =
        0xb49937fb8970e19fd46d48f7e3fb00d659deac0347f79cd7cb542f0fc1503c70;

    // Vault event topic0 values.
    uint256 internal constant HEARTBEAT_TOPIC0 = uint256(keccak256("Heartbeat(address,uint256,uint256)"));
    uint256 internal constant DEPOSITED_TOPIC0 = uint256(keccak256("Deposited(address,uint256,uint256,uint256)"));
    uint256 internal constant WITHDRAWN_TOPIC0 = uint256(keccak256("Withdrawn(address,uint256,uint256,uint256)"));
    uint256 internal constant CONFIGURED_TOPIC0 =
        uint256(keccak256("Configured(address,address,uint256,uint256,uint256)"));
    uint256 internal constant RELEASED_TOPIC0 = uint256(keccak256("Released(address,uint256,uint256)"));
    uint256 internal constant TOKEN_DEPOSITED_TOPIC0 =
        uint256(keccak256("TokenDeposited(address,address,uint256,uint256,uint256)"));

    uint64 internal constant CALLBACK_GAS_LIMIT = 500_000;

    address public immutable owner;
    uint256 public immutable destinationChainId;

    address public vault;
    uint256 public lastHeartbeat;
    uint256 public deadline;
    bool public releaseRequested;
    bool public released;
    bool public paused;

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner(msg.sender);
        _;
    }

    /// @param destinationChainId_ Chain hosting the vault (84532 = Base Sepolia).
    /// @param initialHeartbeat_ Vault deployment timestamp (its first heartbeat).
    /// @param inactivityPeriod_ Vault inactivity period in seconds.
    constructor(uint256 destinationChainId_, uint256 initialHeartbeat_, uint256 inactivityPeriod_) payable {
        owner = msg.sender;
        destinationChainId = destinationChainId_;
        lastHeartbeat = initialHeartbeat_;
        deadline = initialHeartbeat_ + inactivityPeriod_;

        // Scheduled deadline checks, no keeper required.
        SYSTEM.subscribe(
            block.chainid, LEGACY_SYSTEM, CRON100_TOPIC0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE
        );
    }

    /// @notice Link the vault once it exists (it needs this contract's address
    ///         first) and subscribe to its liveness events.
    /// @param vaultDeadline_ The vault's current deadline, read on-chain after
    ///        deployment, so the mirror starts exactly in sync.
    function setVault(address vault_, uint256 vaultDeadline_) external onlyOwner {
        if (vault_ == address(0)) revert ZeroAddress();
        if (vault != address(0)) revert VaultAlreadySet(vault);
        vault = vault_;
        deadline = vaultDeadline_;
        releaseRequested = false;
        _subscribeVault();
        emit VaultLinked(vault_, destinationChainId);
        emit DeadlineMirrored(lastHeartbeat, deadline);
    }

    /// @notice Allow a fresh release request if a callback failed downstream
    ///         (e.g. vault fee balance was empty when the proxy called).
    function resetReleaseRequest() external onlyOwner {
        releaseRequested = false;
    }

    /// @notice Pause/resume all subscriptions (stops CRON billing while paused).
    function setPaused(bool paused_) external onlyOwner {
        if (paused_ == paused) return;
        paused = paused_;
        if (paused_) {
            SYSTEM.unsubscribe(
                block.chainid, LEGACY_SYSTEM, CRON100_TOPIC0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE
            );
            if (vault != address(0)) _unsubscribeVault();
        } else {
            _coverDebt();
            SYSTEM.subscribe(
                block.chainid, LEGACY_SYSTEM, CRON100_TOPIC0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE
            );
            if (vault != address(0)) _subscribeVault();
        }
        emit PausedChanged(paused_);
    }

    /// @notice Settle outstanding reactive-transaction debt from balance.
    function coverDebt() external {
        _coverDebt();
    }

    /// @notice Owner can reclaim surplus operating funds.
    function withdrawSurplus(uint256 amount_) external onlyOwner {
        (bool ok,) = payable(owner).call{value: amount_}("");
        require(ok, "transfer failed");
    }

    /// @inheritdoc IReactive
    function react(LogRecord calldata log_) external onlySystem {
        if (paused || released) return;

        if (log_.topic0 == CRON100_TOPIC0 && log_.contractAddress == LEGACY_SYSTEM) {
            _checkDeadline();
            return;
        }

        if (vault == address(0) || log_.chainId != destinationChainId || log_.contractAddress != vault) {
            return;
        }

        if (log_.topic0 == RELEASED_TOPIC0) {
            released = true;
            return;
        }

        // Heartbeat / Deposited / Withdrawn / Configured all carry
        // (..., timestamp, deadline) as their last two non-indexed fields.
        if (
            log_.topic0 == HEARTBEAT_TOPIC0 || log_.topic0 == DEPOSITED_TOPIC0 || log_.topic0 == WITHDRAWN_TOPIC0
                || log_.topic0 == CONFIGURED_TOPIC0 || log_.topic0 == TOKEN_DEPOSITED_TOPIC0
        ) {
            (uint256 ts, uint256 dl) = _decodeTimestampDeadline(log_.topic0, log_.data);
            if (dl > deadline) {
                lastHeartbeat = ts;
                deadline = dl;
                // A fresh heartbeat cancels any pending release request.
                releaseRequested = false;
                emit DeadlineMirrored(ts, dl);
            }
        }
    }

    function _checkDeadline() internal {
        if (vault == address(0) || releaseRequested || deadline == 0) return;
        if (block.timestamp < deadline) return;

        releaseRequested = true;
        bytes memory payload = abi.encodeWithSignature("release(address,uint256)", address(0), deadline);
        SYSTEM.requestCallbackV_1_0(
            ISystemContract.CallbackConfiguration_V_1_0({
                chainId: destinationChainId,
                recipient: vault,
                gasLimit: CALLBACK_GAS_LIMIT,
                payload: payload
            })
        );
        emit ReleaseRequested(vault, deadline, block.timestamp);
    }

    function _decodeTimestampDeadline(uint256 topic0_, bytes calldata data_)
        internal
        pure
        returns (uint256 ts, uint256 dl)
    {
        if (topic0_ == HEARTBEAT_TOPIC0) {
            (ts, dl) = abi.decode(data_, (uint256, uint256));
        } else if (topic0_ == CONFIGURED_TOPIC0) {
            (, , ts, dl) = abi.decode(data_, (address, uint256, uint256, uint256));
        } else {
            // Deposited / Withdrawn: (amount, timestamp, deadline)
            (, ts, dl) = abi.decode(data_, (uint256, uint256, uint256));
        }
    }

    function _subscribeVault() internal {
        uint256[6] memory topics = [
            HEARTBEAT_TOPIC0, DEPOSITED_TOPIC0, WITHDRAWN_TOPIC0, CONFIGURED_TOPIC0, RELEASED_TOPIC0, TOKEN_DEPOSITED_TOPIC0
        ];
        for (uint256 i = 0; i < topics.length; i++) {
            SYSTEM.subscribe(
                destinationChainId, vault, topics[i], REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE
            );
        }
    }

    function _unsubscribeVault() internal {
        uint256[6] memory topics = [
            HEARTBEAT_TOPIC0, DEPOSITED_TOPIC0, WITHDRAWN_TOPIC0, CONFIGURED_TOPIC0, RELEASED_TOPIC0, TOKEN_DEPOSITED_TOPIC0
        ];
        for (uint256 i = 0; i < topics.length; i++) {
            SYSTEM.unsubscribe(
                destinationChainId, vault, topics[i], REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE
            );
        }
    }
}

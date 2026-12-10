// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {IPayable} from "@reactive/src/interfaces/IPayable.sol";

interface IERC20Minimal {
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
}
import {AbstractCallback} from "@reactive/src/base/AbstractCallback.sol";

/// @title InheritanceVault
/// @notice Destination-chain vault for AfterSignal, a Reactive inheritance switch.
/// @dev The owner proves liveness with heartbeat(). If the deadline passes, the
///      authorized Reactive contract (on Reactive Lasna / mainnet) requests a
///      callback through the Reactive callback proxy and this vault releases the
///      inheritance balance to the beneficiary. No keeper bot is involved.
///
///      Funds accounting is deliberately split:
///      - `inheritanceBalance` is the money that will be released.
///      - plain ETH transfers (receive()) fund callback execution fees and are
///        never counted as inheritance.
contract InheritanceVault is AbstractCallback {
    error NotOwner(address caller);
    error ZeroAddress();
    error PeriodTooShort(uint256 period, uint256 minimum);
    error AlreadyReleased();
    error DeadlineNotReached(uint256 nowTs, uint256 deadline);
    error StaleDeadline(uint256 observed, uint256 current);
    error InsufficientInheritance(uint256 requested, uint256 available);

    event Heartbeat(address indexed owner, uint256 timestamp, uint256 deadline);
    event Deposited(address indexed owner, uint256 amount, uint256 timestamp, uint256 deadline);
    event Withdrawn(address indexed owner, uint256 amount, uint256 timestamp, uint256 deadline);
    event Configured(address indexed owner, address beneficiary, uint256 inactivityPeriod, uint256 timestamp, uint256 deadline);
    event Released(address indexed beneficiary, uint256 amount, uint256 timestamp);
    event TokenDeposited(address indexed owner, address indexed token, uint256 amount, uint256 timestamp, uint256 deadline);
    event TokenReleased(address indexed beneficiary, address indexed token, uint256 amount);

    // Low minimum so the full loop can be demoed on testnet in minutes.
    // A production deployment should use months, not minutes.
    uint256 public constant MIN_INACTIVITY_PERIOD = 60;

    address public immutable owner;
    address public beneficiary;
    uint256 public inactivityPeriod;
    uint256 public lastHeartbeat;
    uint256 public inheritanceBalance;
    bool public released;
    /// @notice Tokenized-stock (ERC20) balances held for the beneficiary.
    mapping(address => uint256) public tokenBalance;
    address[] public heldTokens;
    mapping(address => bool) private _tokenKnown;
    uint256 public constant MAX_HELD_TOKENS = 20;

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner(msg.sender);
        _;
    }

    modifier notReleased() {
        if (released) revert AlreadyReleased();
        _;
    }

    /// @param callbackProxy_ Reactive callback proxy on this chain.
    /// @param reactiveContract_ The InheritanceReactive contract authorized to release.
    /// @param beneficiary_ Who receives the inheritance balance after the deadline.
    /// @param inactivityPeriod_ Seconds of silence before release becomes possible.
    constructor(
        IPayable callbackProxy_,
        address reactiveContract_,
        address beneficiary_,
        uint256 inactivityPeriod_
    ) payable AbstractCallback(callbackProxy_, reactiveContract_) {
        if (beneficiary_ == address(0)) revert ZeroAddress();
        if (inactivityPeriod_ < MIN_INACTIVITY_PERIOD) {
            revert PeriodTooShort(inactivityPeriod_, MIN_INACTIVITY_PERIOD);
        }
        owner = msg.sender;
        beneficiary = beneficiary_;
        inactivityPeriod = inactivityPeriod_;
        lastHeartbeat = block.timestamp;
        emit Configured(owner, beneficiary_, inactivityPeriod_, block.timestamp, deadline());
        emit Heartbeat(owner, block.timestamp, deadline());
    }

    function deadline() public view returns (uint256) {
        return lastHeartbeat + inactivityPeriod;
    }

    /// @notice Prove liveness and push the deadline forward.
    function heartbeat() external onlyOwner notReleased {
        lastHeartbeat = block.timestamp;
        emit Heartbeat(owner, block.timestamp, deadline());
    }

    /// @notice Add inheritance funds. Depositing also counts as a heartbeat.
    function deposit() external payable onlyOwner notReleased {
        inheritanceBalance += msg.value;
        lastHeartbeat = block.timestamp;
        emit Deposited(owner, msg.value, block.timestamp, deadline());
    }

    /// @notice Deposit tokenized stocks (any ERC20). Counts as a heartbeat.
    function depositToken(address token_, uint256 amount_) external onlyOwner notReleased {
        if (token_ == address(0)) revert ZeroAddress();
        if (!_tokenKnown[token_]) {
            require(heldTokens.length < MAX_HELD_TOKENS, "too many tokens");
            _tokenKnown[token_] = true;
            heldTokens.push(token_);
        }
        tokenBalance[token_] += amount_;
        lastHeartbeat = block.timestamp;
        emit TokenDeposited(owner, token_, amount_, block.timestamp, deadline());
        bool ok = IERC20Minimal(token_).transferFrom(msg.sender, address(this), amount_);
        if (!ok) revert TransferFailed();
    }

    /// @notice Owner can always take inheritance funds back while alive.
    function withdraw(uint256 amount_) external onlyOwner notReleased {
        if (amount_ > inheritanceBalance) {
            revert InsufficientInheritance(amount_, inheritanceBalance);
        }
        inheritanceBalance -= amount_;
        lastHeartbeat = block.timestamp;
        emit Withdrawn(owner, amount_, block.timestamp, deadline());
        (bool ok,) = payable(owner).call{value: amount_}("");
        if (!ok) revert TransferFailed();
    }

    /// @notice Change beneficiary / inactivity period. Counts as a heartbeat.
    function configure(address beneficiary_, uint256 inactivityPeriod_) external onlyOwner notReleased {
        if (beneficiary_ == address(0)) revert ZeroAddress();
        if (inactivityPeriod_ < MIN_INACTIVITY_PERIOD) {
            revert PeriodTooShort(inactivityPeriod_, MIN_INACTIVITY_PERIOD);
        }
        beneficiary = beneficiary_;
        inactivityPeriod = inactivityPeriod_;
        lastHeartbeat = block.timestamp;
        emit Configured(owner, beneficiary_, inactivityPeriod_, block.timestamp, deadline());
    }

    /// @notice Callback entry point, invoked by the Reactive callback proxy.
    /// @dev First argument is overwritten by the proxy with the reactive
    ///      contract address; both guards are required (see Reactive docs).
    /// @param reactiveSender_ Injected address of the requesting reactive contract.
    /// @param observedDeadline_ Deadline the reactive contract observed. Must
    ///        still match, so a heartbeat that landed after the cron tick
    ///        invalidates a stale release request.
    function release(address reactiveSender_, uint256 observedDeadline_)
        external
        onlyServiceProvider
        onlyCallbackSender(reactiveSender_)
        notReleased
    {
        uint256 currentDeadline = deadline();
        if (observedDeadline_ != currentDeadline) {
            revert StaleDeadline(observedDeadline_, currentDeadline);
        }
        if (block.timestamp < currentDeadline) {
            revert DeadlineNotReached(block.timestamp, currentDeadline);
        }
        released = true;
        uint256 amount = inheritanceBalance;
        inheritanceBalance = 0;
        emit Released(beneficiary, amount, block.timestamp);
        for (uint256 i = 0; i < heldTokens.length; i++) {
            address token = heldTokens[i];
            uint256 tokenAmount = tokenBalance[token];
            if (tokenAmount == 0) continue;
            tokenBalance[token] = 0;
            emit TokenReleased(beneficiary, token, tokenAmount);
            bool tokenOk = IERC20Minimal(token).transfer(beneficiary, tokenAmount);
            if (!tokenOk) revert TransferFailed();
        }
        (bool ok,) = payable(beneficiary).call{value: amount}("");
        if (!ok) revert TransferFailed();
    }

    /// @notice Settle any callback debt from this contract's fee balance.
    function coverDebt() external {
        _coverDebt();
    }
}

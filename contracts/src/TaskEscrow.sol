// SPDX-License-Identifier: LicenseRef-Mnemonik-SRL-1.0
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {PolicyExecutionVault, IZkvmVerifier} from "./PolicyExecutionVault.sol";

/// @notice Fixed-price task agreements with explicit acceptance and proof-based settlement.
/// @dev One immutable verifier, interpreter and standard ERC-20 per deployment. No administrator.
/// @custom:upgrade-strategy Not upgradeable: no proxy, immutable token, verifier and image. A fix means deploying a new escrow for future tasks; active tasks settle or refund on this one.
contract TaskEscrow is ReentrancyGuard {
    using SafeERC20 for IERC20;

    enum State {
        Missing,
        Offered,
        Accepted,
        Paid,
        Refunded
    }

    struct Task {
        address customer;
        address recipient;
        bytes32 policyHash;
        uint64 policyVersion;
        uint64 amount;
        uint64 acceptBy;
        uint64 settleBy;
        State state;
    }

    IERC20 public immutable token;
    IZkvmVerifier public immutable verifier;
    bytes32 public immutable imageId;
    uint256 public totalReserved;
    mapping(bytes32 => Task) public tasks;

    error InvalidTerms(bytes32 taskId);
    error InvalidState(bytes32 taskId, State current);
    error Unauthorized(bytes32 taskId, address caller);
    error InvalidAuthorization(bytes32 taskId);
    error InvalidFunding(bytes32 taskId, uint256 received, uint64 expected);

    event Offered(
        bytes32 indexed taskId,
        address indexed customer,
        address indexed recipient,
        bytes32 policyHash,
        uint64 policyVersion,
        uint64 amount,
        uint64 acceptBy,
        uint64 settleBy
    );
    event Accepted(bytes32 indexed taskId);
    event Refunded(bytes32 indexed taskId);
    event Paid(bytes32 indexed taskId, bytes32 deliverableHash, bytes32 evidenceHash);

    constructor(address token_, address verifier_, bytes32 imageId_) {
        if (token_.code.length == 0 || verifier_.code.length == 0 || imageId_ == bytes32(0)) {
            revert InvalidTerms(bytes32(0));
        }
        token = IERC20(token_);
        verifier = IZkvmVerifier(verifier_);
        imageId = imageId_;
    }

    /// @notice Funds are reserved immediately. IDs include the customer to prevent cross-customer squatting.
    function taskIdFor(address customer, bytes32 salt) public view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, address(this), customer, salt));
    }

    function offer(
        bytes32 salt,
        address recipient,
        bytes32 policyHash,
        uint64 policyVersion,
        uint64 amount,
        uint64 acceptBy,
        uint64 settleBy
    ) external nonReentrant returns (bytes32 taskId) {
        taskId = taskIdFor(msg.sender, salt);
        if (tasks[taskId].state != State.Missing) revert InvalidState(taskId, tasks[taskId].state);
        if (
            recipient == address(0) || recipient == address(this) || policyHash == bytes32(0) || policyVersion == 0
                || amount == 0 || acceptBy < block.timestamp || settleBy <= acceptBy
        ) {
            revert InvalidTerms(taskId);
        }
        tasks[taskId] =
            Task(msg.sender, recipient, policyHash, policyVersion, amount, acceptBy, settleBy, State.Offered);
        totalReserved += amount;
        emit Offered(taskId, msg.sender, recipient, policyHash, policyVersion, amount, acceptBy, settleBy);
        uint256 beforeBalance = token.balanceOf(address(this));
        token.safeTransferFrom(msg.sender, address(this), amount);
        uint256 afterBalance = token.balanceOf(address(this));
        if (afterBalance != beforeBalance + amount) {
            revert InvalidFunding(taskId, afterBalance > beforeBalance ? afterBalance - beforeBalance : 0, amount);
        }
    }

    /// @notice Acceptance commits to all recorded terms, which have no update function.
    function accept(bytes32 taskId) external nonReentrant {
        Task storage t = tasks[taskId];
        if (t.state != State.Offered || block.timestamp > t.acceptBy) revert InvalidState(taskId, t.state);
        if (msg.sender != t.recipient) revert Unauthorized(taskId, msg.sender);
        t.state = State.Accepted;
        emit Accepted(taskId);
    }

    /// @notice Customer may cancel only an unaccepted offer. After acceptance, only timeout permits refund.
    /// @dev Anyone may trigger timeout; funds return to the recorded customer.
    function refund(bytes32 taskId) external nonReentrant {
        _refund(taskId, tasks[taskId].customer);
    }

    /// @notice Customer-only refund to a chosen address if `customer` cannot receive the token.
    function refundTo(bytes32 taskId, address to) external nonReentrant {
        if (msg.sender != tasks[taskId].customer) revert Unauthorized(taskId, msg.sender);
        if (to == address(0) || to == address(this)) revert InvalidTerms(taskId);
        _refund(taskId, to);
    }

    function _refund(bytes32 taskId, address to) internal {
        Task storage t = tasks[taskId];
        if (t.state == State.Offered) {
            if (block.timestamp <= t.acceptBy && msg.sender != t.customer) revert Unauthorized(taskId, msg.sender);
        } else if (t.state == State.Accepted) {
            if (block.timestamp <= t.settleBy) revert InvalidState(taskId, t.state);
        } else {
            revert InvalidState(taskId, t.state);
        }
        t.state = State.Refunded;
        totalReserved -= t.amount;
        emit Refunded(taskId);
        token.safeTransfer(to, t.amount);
    }

    /// @notice Anyone can relay, but only the accepted recipient receives the fixed, reserved amount.
    function settle(bytes calldata seal, bytes calldata journal) external virtual nonReentrant {
        if (journal.length != 384) revert InvalidAuthorization(bytes32(0));
        PolicyExecutionVault.Authorization memory a = abi.decode(journal, (PolicyExecutionVault.Authorization));
        _settle(seal, journal, a);
    }

    /// @dev Derived escrows must validate their full journal schema and enforce nonReentrant at entry.
    function _settle(bytes calldata seal, bytes calldata journal, PolicyExecutionVault.Authorization memory a)
        internal
    {
        Task storage t = tasks[a.taskId];
        if (t.state != State.Accepted || block.timestamp > t.settleBy) revert InvalidState(a.taskId, t.state);
        if (
            a.policyHash != t.policyHash || a.policyVersion != t.policyVersion || a.chainId != block.chainid
                || a.vault != address(this) || a.token != address(token) || a.recipient != t.recipient
                || a.amount != t.amount || a.deliverableHash == bytes32(0) || a.evidenceHash == bytes32(0)
                || a.validAfter > a.validUntil || block.timestamp < a.validAfter || block.timestamp > a.validUntil
        ) {
            revert InvalidAuthorization(a.taskId);
        }
        verifier.verify(seal, imageId, sha256(journal));
        t.state = State.Paid;
        totalReserved -= t.amount;
        emit Paid(a.taskId, a.deliverableHash, a.evidenceHash);
        token.safeTransfer(t.recipient, t.amount);
    }
}

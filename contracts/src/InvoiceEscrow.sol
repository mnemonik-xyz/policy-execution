// SPDX-License-Identifier: LicenseRef-Mnemonik-SRL-1.0
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {PolicyExecutionVault, IZkvmVerifier} from "./PolicyExecutionVault.sol";

/// @notice Purchase-order escrow settled by invoice authorizations: proven, signed
/// or approved by the buyer and accepted by the vendor.
/// @dev Same trust model as TaskEscrow: no administrator, one immutable verifier,
/// interpreter and standard ERC-20 per deployment. One funded order backs many
/// invoices; each customer pays an obligation ID to a vendor address at most once,
/// and cumulative payments never exceed the order's ceiling. Every path pays the
/// order's accepted vendor and nobody else.
///
/// Three authenticators:
/// - `settle`: a RISC Zero receipt for the pinned invoice interpreter image, any amount;
/// - `settleSigned`: a signature from the signer the buyer named for this order,
///   which runs that interpreter natively; only below the order's proof threshold
///   and within its signer allowance. The buyer can revoke it per order.
/// - `approveInvoice` then `settleApproved`: the buyer approves an invoice the
///   interpreter could not decide, on their own authority, and the vendor accepts
///   that exact approval. Both must agree; neither one alone consumes an obligation.
///   The same ceiling and replay protection apply. The contract does not require a
///   prior Ask result.
/// @custom:upgrade-strategy Not upgradeable: no proxy, immutable token, verifier and image. A fix means deploying a new escrow for future orders; open orders settle or close on this one.
contract InvoiceEscrow is ReentrancyGuard {
    using SafeERC20 for IERC20;

    enum State {
        Missing,
        Offered,
        Accepted,
        Closed
    }

    enum Authenticator {
        Proof,
        Signature,
        BuyerApproval
    }

    /// @notice Everything the buyer fixes at `offer`; the vendor accepts exactly this.
    struct Terms {
        bytes32 policyHash;
        uint64 policyVersion;
        bytes32 poId;
        address recipient;
        uint64 maxTotal;
        /// @dev Whose signatures settle sub-threshold invoices; zero means proofs and approvals only.
        address signer;
        /// @dev Ceiling on payments authorized by signature alone.
        uint64 signerAllowance;
        /// @dev Amounts at or above this need a proof or the buyer's approval.
        uint64 proofThreshold;
        uint64 acceptBy;
        uint64 settleBy;
    }

    struct Order {
        address customer;
        address recipient;
        bytes32 policyHash;
        uint64 policyVersion;
        uint64 maxTotal;
        uint64 spent;
        uint64 acceptBy;
        uint64 settleBy;
        State state;
        address signer;
        uint64 signerAllowance;
        uint64 signerSpent;
        uint64 proofThreshold;
        bool signerRevoked;
    }

    // Rust InvoiceAuthorization::journal(): the twelve Authorization words, then
    // poId, poMaxTotal and customer. Fifteen static ABI words.
    uint256 internal constant JOURNAL_LENGTH = 15 * 32;
    // Rust evidence::signer_digest(): sha256 over this tag, chain, escrow, sha256(journal).
    bytes internal constant SIGNER_TAG = "warrant/invoice-signer/v1";

    IERC20 public immutable token;
    IZkvmVerifier public immutable verifier;
    bytes32 public immutable imageId;
    uint256 public totalReserved;
    mapping(bytes32 => Order) internal orders;
    /// @notice customer => vendor => obligation: paid, across the customer's orders to
    /// that vendor address and every authenticator. An order to another address cannot
    /// consume this vendor's obligation.
    mapping(address => mapping(address => mapping(bytes32 => bool))) public consumed;
    /// @notice The customer's open approval per order and obligation:
    /// `keccak256(abi.encode(amount, documentHash))`, or zero for none.
    mapping(bytes32 => mapping(bytes32 => bytes32)) public approvals;

    error InvalidTerms(bytes32 orderId);
    error InvalidState(bytes32 orderId, State current);
    error Unauthorized(bytes32 orderId, address caller);
    error InvalidAuthorization(bytes32 orderId, bytes32 obligationId);
    error InvalidFunding(bytes32 orderId, uint256 received, uint64 expected);
    error AlreadyPaid(bytes32 orderId, bytes32 obligationId);
    error OrderExceeded(bytes32 orderId, uint64 amount, uint64 remaining);
    error ProofRequired(bytes32 orderId, uint64 amount, uint64 threshold);
    error SignerAllowanceExceeded(bytes32 orderId, uint64 amount, uint64 remaining);

    event Offered(bytes32 indexed orderId, address indexed customer, Terms terms);
    event Accepted(bytes32 indexed orderId);
    event Paid(
        bytes32 indexed orderId,
        bytes32 indexed taskId,
        uint64 amount,
        Authenticator authenticator,
        bytes32 deliverableHash,
        bytes32 evidenceHash
    );
    event InvoiceApproved(bytes32 indexed orderId, bytes32 indexed obligationId, uint64 amount, bytes32 documentHash);
    event SignerRevoked(bytes32 indexed orderId);
    event Closed(bytes32 indexed orderId, uint64 refunded);

    constructor(address token_, address verifier_, bytes32 imageId_) {
        if (token_.code.length == 0 || verifier_.code.length == 0 || imageId_ == bytes32(0)) {
            revert InvalidTerms(bytes32(0));
        }
        token = IERC20(token_);
        verifier = IZkvmVerifier(verifier_);
        imageId = imageId_;
    }

    /// @notice The funding customer owns the order namespace, even if another customer
    /// copies the policy commitment and PO identifier from a pending offer.
    function orderIdFor(address customer, bytes32 policyHash, bytes32 poId) public view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, address(this), customer, policyHash, poId));
    }

    function order(bytes32 orderId) external view returns (Order memory) {
        return orders[orderId];
    }

    function remaining(bytes32 orderId) external view returns (uint64) {
        Order storage o = orders[orderId];
        if (o.state == State.Closed) return 0;
        return o.maxTotal - o.spent;
    }

    /// @notice What a signer must sign for `journal` to settle here and nowhere else.
    function signerDigest(bytes calldata journal) public view returns (bytes32) {
        return sha256(abi.encodePacked(SIGNER_TAG, uint256(block.chainid), address(this), sha256(journal)));
    }

    /// @notice Reserves the full order ceiling immediately. The signer, its allowance
    /// and the proof threshold are the buyer's choice for this order alone.
    function offer(Terms calldata t) external nonReentrant returns (bytes32 orderId) {
        orderId = orderIdFor(msg.sender, t.policyHash, t.poId);
        if (orders[orderId].state != State.Missing) revert InvalidState(orderId, orders[orderId].state);
        if (
            t.recipient == address(0) || t.recipient == address(this) || t.policyHash == bytes32(0)
                || t.poId == bytes32(0) || t.policyVersion == 0 || t.maxTotal == 0 || t.signerAllowance > t.maxTotal
                || t.acceptBy < block.timestamp || t.settleBy <= t.acceptBy
        ) {
            revert InvalidTerms(orderId);
        }
        // A signer without room to act, or room without a signer, is a mistake; the
        // vendor cannot be the signer of its own invoices.
        if (t.signer == address(0)) {
            if (t.signerAllowance != 0 || t.proofThreshold != 0) revert InvalidTerms(orderId);
        } else if (t.signerAllowance == 0 || t.proofThreshold == 0 || t.signer == t.recipient) {
            revert InvalidTerms(orderId);
        }
        Order storage o = orders[orderId];
        o.customer = msg.sender;
        o.recipient = t.recipient;
        o.policyHash = t.policyHash;
        o.policyVersion = t.policyVersion;
        o.maxTotal = t.maxTotal;
        o.acceptBy = t.acceptBy;
        o.settleBy = t.settleBy;
        o.state = State.Offered;
        o.signer = t.signer;
        o.signerAllowance = t.signerAllowance;
        o.proofThreshold = t.proofThreshold;
        totalReserved += t.maxTotal;
        emit Offered(orderId, msg.sender, t);
        uint256 beforeBalance = token.balanceOf(address(this));
        token.safeTransferFrom(msg.sender, address(this), t.maxTotal);
        uint256 afterBalance = token.balanceOf(address(this));
        if (afterBalance != beforeBalance + t.maxTotal) {
            revert InvalidFunding(orderId, afterBalance > beforeBalance ? afterBalance - beforeBalance : 0, t.maxTotal);
        }
    }

    /// @notice The vendor accepts the order's recorded terms; they have no update function.
    function accept(bytes32 orderId) external nonReentrant {
        Order storage o = orders[orderId];
        if (o.state != State.Offered || block.timestamp > o.acceptBy) revert InvalidState(orderId, o.state);
        if (msg.sender != o.recipient) revert Unauthorized(orderId, msg.sender);
        o.state = State.Accepted;
        emit Accepted(orderId);
    }

    /// @notice The customer turns off signature settlement for one order, for
    /// example after a suspected signer compromise. It only tightens: proven and
    /// approved invoices remain available subject to evidence and settlement deadlines.
    function revokeSigner(bytes32 orderId) external {
        Order storage o = orders[orderId];
        if (o.state == State.Missing || o.state == State.Closed) revert InvalidState(orderId, o.state);
        if (msg.sender != o.customer) revert Unauthorized(orderId, msg.sender);
        o.signerRevoked = true;
        emit SignerRevoked(orderId);
    }

    /// @notice Closes an order and returns what was not paid. The customer may cancel
    /// an unaccepted order; after acceptance only the settlement deadline closes it.
    /// @dev Anyone may trigger a timeout; funds return to the recorded customer.
    function close(bytes32 orderId) external nonReentrant {
        _close(orderId, orders[orderId].customer);
    }

    /// @notice Customer-only close to a chosen address if `customer` cannot receive the token.
    function closeTo(bytes32 orderId, address to) external nonReentrant {
        if (msg.sender != orders[orderId].customer) revert Unauthorized(orderId, msg.sender);
        if (to == address(0) || to == address(this)) revert InvalidTerms(orderId);
        _close(orderId, to);
    }

    function _close(bytes32 orderId, address to) internal {
        Order storage o = orders[orderId];
        if (o.state == State.Offered) {
            if (block.timestamp <= o.acceptBy && msg.sender != o.customer) revert Unauthorized(orderId, msg.sender);
        } else if (o.state == State.Accepted) {
            if (block.timestamp <= o.settleBy) revert InvalidState(orderId, o.state);
        } else {
            revert InvalidState(orderId, o.state);
        }
        uint64 refund = o.maxTotal - o.spent;
        o.state = State.Closed;
        totalReserved -= refund;
        emit Closed(orderId, refund);
        if (refund != 0) token.safeTransfer(to, refund);
    }

    /// @notice Anyone can relay a proven authorization for any amount.
    function settle(bytes calldata seal, bytes calldata journal) external nonReentrant {
        (bytes32 orderId, Order storage o, PolicyExecutionVault.Authorization memory a) = _authorize(journal);
        verifier.verify(seal, imageId, sha256(journal));
        _pay(orderId, o, a.taskId, a.amount, Authenticator.Proof, a.deliverableHash, a.evidenceHash);
    }

    /// @notice Anyone can relay an authorization signed by the order's signer, below
    /// the order's proof threshold and within its signer allowance, unless the
    /// customer revoked signing.
    function settleSigned(bytes calldata journal, bytes calldata signature) external nonReentrant {
        (bytes32 orderId, Order storage o, PolicyExecutionVault.Authorization memory a) = _authorize(journal);
        if (o.signer == address(0) || a.amount >= o.proofThreshold) {
            revert ProofRequired(orderId, a.amount, o.proofThreshold);
        }
        if (o.signerRevoked) revert Unauthorized(orderId, o.signer);
        if (a.amount > o.signerAllowance - o.signerSpent) {
            revert SignerAllowanceExceeded(orderId, a.amount, o.signerAllowance - o.signerSpent);
        }
        address recovered = ECDSA.recover(signerDigest(journal), signature);
        if (recovered != o.signer) revert Unauthorized(orderId, recovered);
        o.signerSpent += a.amount;
        _pay(orderId, o, a.taskId, a.amount, Authenticator.Signature, a.deliverableHash, a.evidenceHash);
    }

    /// @notice The customer approves payment of an invoice the interpreter left
    /// undecided (Ask), on their own authority. This pays nothing and consumes
    /// nothing: the vendor must accept the approval with `settleApproved`. Until the
    /// vendor does, a proof or a signature can still pay the obligation in full. A new
    /// approval for the same order and obligation replaces the previous one.
    /// @param obligationId `evidence::obligation_id` of the invoice: seller tax ID and number.
    /// @param documentHash sha256 of the invoice bytes, for the record.
    function approveInvoice(bytes32 orderId, bytes32 obligationId, uint64 amount, bytes32 documentHash) external {
        Order storage o = orders[orderId];
        if (o.state != State.Accepted || block.timestamp > o.settleBy) revert InvalidState(orderId, o.state);
        if (msg.sender != o.customer) revert Unauthorized(orderId, msg.sender);
        if (amount == 0 || obligationId == bytes32(0) || documentHash == bytes32(0)) {
            revert InvalidAuthorization(orderId, obligationId);
        }
        if (consumed[o.customer][o.recipient][obligationId]) revert AlreadyPaid(orderId, obligationId);
        approvals[orderId][obligationId] = keccak256(abi.encode(amount, documentHash));
        emit InvoiceApproved(orderId, obligationId, amount, documentHash);
    }

    /// @notice The order's vendor accepts the customer's approval exactly as approved,
    /// for example a reduced amount, and is paid. This consumes the obligation across
    /// this customer's orders to this vendor and every path. The same bounds apply:
    /// the order's vendor, its ceiling and its deadline. No Ask result is required on chain.
    function settleApproved(bytes32 orderId, bytes32 obligationId, uint64 amount, bytes32 documentHash)
        external
        nonReentrant
    {
        Order storage o = orders[orderId];
        if (o.state != State.Accepted || block.timestamp > o.settleBy) revert InvalidState(orderId, o.state);
        if (msg.sender != o.recipient) revert Unauthorized(orderId, msg.sender);
        if (consumed[o.customer][o.recipient][obligationId]) revert AlreadyPaid(orderId, obligationId);
        if (
            amount == 0 || obligationId == bytes32(0) || documentHash == bytes32(0)
                || approvals[orderId][obligationId] != keccak256(abi.encode(amount, documentHash))
        ) revert InvalidAuthorization(orderId, obligationId);
        if (amount > o.maxTotal - o.spent) revert OrderExceeded(orderId, amount, o.maxTotal - o.spent);
        delete approvals[orderId][obligationId];
        _pay(orderId, o, obligationId, amount, Authenticator.BuyerApproval, documentHash, bytes32(0));
    }

    /// @dev Every check that does not depend on the authenticator.
    function _authorize(bytes calldata journal)
        internal
        view
        returns (bytes32 orderId, Order storage o, PolicyExecutionVault.Authorization memory a)
    {
        if (journal.length != JOURNAL_LENGTH) revert InvalidAuthorization(bytes32(0), bytes32(0));
        bytes32 poId;
        uint64 poMaxTotal;
        address customer;
        (a, poId, poMaxTotal, customer) =
            abi.decode(journal, (PolicyExecutionVault.Authorization, bytes32, uint64, address));
        orderId = orderIdFor(customer, a.policyHash, poId);
        o = orders[orderId];
        if (o.state != State.Accepted || block.timestamp > o.settleBy) revert InvalidState(orderId, o.state);
        if (
            a.policyVersion != o.policyVersion || a.chainId != block.chainid || a.vault != address(this)
                || a.token != address(token) || a.recipient != o.recipient || poMaxTotal != o.maxTotal || a.amount == 0
                || a.taskId == bytes32(0) || a.deliverableHash == bytes32(0) || a.evidenceHash == bytes32(0)
                || a.validAfter > a.validUntil || block.timestamp < a.validAfter || block.timestamp > a.validUntil
        ) {
            revert InvalidAuthorization(orderId, a.taskId);
        }
        if (consumed[o.customer][o.recipient][a.taskId]) revert AlreadyPaid(orderId, a.taskId);
        if (a.amount > o.maxTotal - o.spent) revert OrderExceeded(orderId, a.amount, o.maxTotal - o.spent);
    }

    function _pay(
        bytes32 orderId,
        Order storage o,
        bytes32 taskId,
        uint64 amount,
        Authenticator authenticator,
        bytes32 deliverableHash,
        bytes32 evidenceHash
    ) internal {
        consumed[o.customer][o.recipient][taskId] = true;
        o.spent += amount;
        totalReserved -= amount;
        emit Paid(orderId, taskId, amount, authenticator, deliverableHash, evidenceHash);
        token.safeTransfer(o.recipient, amount);
    }
}

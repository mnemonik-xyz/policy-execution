// SPDX-License-Identifier: LicenseRef-Mnemonik-SRL-1.0
pragma solidity ^0.8.24;

import {PolicyExecutionVault} from "../src/PolicyExecutionVault.sol";
import {TaskEscrow} from "../src/TaskEscrow.sol";
import {SolverBountyEscrow} from "../src/SolverBountyEscrow.sol";
import {InvoiceEscrow} from "../src/InvoiceEscrow.sol";
import {ReceiptClaimVerifier} from "../src/ReceiptClaimVerifier.sol";
import {JournalVerifier, TestToken} from "./PolicyExecutionVault.t.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

interface ReviewVm {
    function prank(address) external;
    function warp(uint256) external;
    function expectRevert() external;
    function expectRevert(bytes4) external;
    function expectRevert(bytes calldata) external;
    function sign(uint256, bytes32) external pure returns (uint8, bytes32, bytes32);
    function addr(uint256) external pure returns (address);
}

/// Token whose transfers revert for blocklisted accounts, like a compliance-blocklisted USDC.
contract BlockableToken is TestToken {
    mapping(address => bool) public blocked;

    function setBlocked(address account, bool value) external {
        blocked[account] = value;
    }

    function _update(address from, address to, uint256 value) internal override {
        require(!blocked[from] && !blocked[to], "blocked");
        super._update(from, to, value);
    }
}

/// Regression tests for the findings in OLYMPIX_SUBMISSION.md. Test names carry the finding ID.
contract OlympixReviewTest {
    ReviewVm constant vm = ReviewVm(address(uint160(uint256(keccak256("hevm cheat code")))));
    address constant CUSTOMER = address(0x1234);
    address constant VENDOR = address(0x5678);
    bytes32 constant POLICY = keccak256("review-policy");
    bytes32 constant PO = keccak256("review-po");

    // ------------------------------------------------------------------ helpers

    function newVault() internal returns (PolicyExecutionVault vault, TestToken token, JournalVerifier verifier) {
        verifier = new JournalVerifier();
        token = new TestToken();
        vault = new PolicyExecutionVault(CUSTOMER, address(verifier), bytes32(uint256(1)), address(token), 100, 150);
        token.mint(address(vault), 1000);
    }

    function vaultAuthorization(PolicyExecutionVault vault, TestToken token, address recipient)
        internal
        view
        returns (PolicyExecutionVault.Authorization memory)
    {
        return PolicyExecutionVault.Authorization(
            POLICY,
            uint64(block.chainid),
            address(vault),
            address(token),
            recipient,
            100,
            bytes32(uint256(1)),
            keccak256("work"),
            1,
            1200,
            4800,
            keccak256("evidence")
        );
    }

    // ------------------------------------------------------------------ F-01 (fixed): blocklisted customer refund

    function test_F01_taskEscrowRefundRevertsAtomicallyForBlockedCustomerAndRecoversWhenUnblocked() public {
        vm.warp(1000);
        BlockableToken token = new BlockableToken();
        JournalVerifier verifier = new JournalVerifier();
        TaskEscrow escrow = new TaskEscrow(address(token), address(verifier), bytes32(uint256(1)));
        token.mint(address(this), 100);
        token.approve(address(escrow), 100);
        bytes32 id = escrow.offer(bytes32(uint256(1)), VENDOR, POLICY, 1, 100, 1200, 2000);
        vm.prank(VENDOR);
        escrow.accept(id);
        vm.warp(2001);

        token.setBlocked(address(this), true);
        vm.expectRevert(bytes("blocked"));
        escrow.refund(id);
        (,,,,,,, TaskEscrow.State s) = escrow.tasks(id);
        require(s == TaskEscrow.State.Accepted, "state must not change");
        require(escrow.totalReserved() == 100 && token.balanceOf(address(escrow)) == 100, "reservation intact");

        token.setBlocked(address(this), false);
        escrow.refund(id);
        require(token.balanceOf(address(this)) == 100 && escrow.totalReserved() == 0, "refund after unblock");
    }

    function test_F01_blockedCustomerRecoversTaskViaRefundTo() public {
        vm.warp(1000);
        BlockableToken token = new BlockableToken();
        JournalVerifier verifier = new JournalVerifier();
        TaskEscrow escrow = new TaskEscrow(address(token), address(verifier), bytes32(uint256(1)));
        address fallbackAddr = address(0xCAFE);
        token.mint(address(this), 100);
        token.approve(address(escrow), 100);
        bytes32 id = escrow.offer(bytes32(uint256(1)), VENDOR, POLICY, 1, 100, 1200, 2000);
        vm.prank(VENDOR);
        escrow.accept(id);

        vm.expectRevert(abi.encodeWithSelector(TaskEscrow.InvalidState.selector, id, TaskEscrow.State.Accepted));
        escrow.refundTo(id, fallbackAddr);

        vm.warp(2001);
        token.setBlocked(address(this), true);

        vm.prank(VENDOR);
        vm.expectRevert(abi.encodeWithSelector(TaskEscrow.Unauthorized.selector, id, VENDOR));
        escrow.refundTo(id, fallbackAddr);

        vm.expectRevert(abi.encodeWithSelector(TaskEscrow.InvalidTerms.selector, id));
        escrow.refundTo(id, address(0));
        vm.expectRevert(abi.encodeWithSelector(TaskEscrow.InvalidTerms.selector, id));
        escrow.refundTo(id, address(escrow));

        escrow.refundTo(id, fallbackAddr);
        (,,,,,,, TaskEscrow.State s) = escrow.tasks(id);
        require(s == TaskEscrow.State.Refunded, "refunded");
        require(token.balanceOf(fallbackAddr) == 100 && escrow.totalReserved() == 0, "recovered to fallback");

        vm.expectRevert(abi.encodeWithSelector(TaskEscrow.InvalidState.selector, id, TaskEscrow.State.Refunded));
        escrow.refundTo(id, fallbackAddr);
    }

    function test_F01_solverBountyEscrowInheritsRefundTo() public {
        vm.warp(1000);
        BlockableToken token = new BlockableToken();
        JournalVerifier verifier = new JournalVerifier();
        SolverBountyEscrow escrow = new SolverBountyEscrow(address(token), address(verifier), bytes32(uint256(1)));
        address fallbackAddr = address(0xCAFE);
        token.mint(address(this), 100);
        token.approve(address(escrow), 100);
        bytes32 id = escrow.offer(bytes32(uint256(1)), VENDOR, POLICY, 1, 100, 1200, 2000);
        vm.prank(VENDOR);
        escrow.accept(id);
        vm.warp(2001);

        token.setBlocked(address(this), true);
        escrow.refundTo(id, fallbackAddr);
        require(token.balanceOf(fallbackAddr) == 100 && escrow.totalReserved() == 0, "solver bounty recovered");
    }

    function test_F01_invoiceEscrowCloseRevertsAtomicallyForBlockedCustomerAndRecoversWhenUnblocked() public {
        vm.warp(1000);
        BlockableToken token = new BlockableToken();
        JournalVerifier verifier = new JournalVerifier();
        InvoiceEscrow escrow = new InvoiceEscrow(address(token), address(verifier), bytes32(uint256(1)));
        token.mint(address(this), 3000);
        token.approve(address(escrow), 3000);
        bytes32 id = escrow.offer(InvoiceEscrow.Terms(POLICY, 1, PO, VENDOR, 3000, address(0), 0, 0, 1200, 5000));
        vm.prank(VENDOR);
        escrow.accept(id);
        vm.warp(5001);

        token.setBlocked(address(this), true);
        vm.expectRevert(bytes("blocked"));
        escrow.close(id);
        require(escrow.order(id).state == InvoiceEscrow.State.Accepted, "state must not change");
        require(escrow.totalReserved() == 3000, "reservation intact");

        token.setBlocked(address(this), false);
        escrow.close(id);
        require(token.balanceOf(address(this)) == 3000 && escrow.totalReserved() == 0, "close after unblock");
    }

    function test_F01_blockedCustomerRecoversOrderViaCloseTo() public {
        vm.warp(1000);
        BlockableToken token = new BlockableToken();
        JournalVerifier verifier = new JournalVerifier();
        InvoiceEscrow escrow = new InvoiceEscrow(address(token), address(verifier), bytes32(uint256(1)));
        address fallbackAddr = address(0xCAFE);
        token.mint(address(this), 3000);
        token.approve(address(escrow), 3000);
        bytes32 id = escrow.offer(InvoiceEscrow.Terms(POLICY, 1, PO, VENDOR, 3000, address(0), 0, 0, 1200, 5000));
        vm.prank(VENDOR);
        escrow.accept(id);

        vm.expectRevert(abi.encodeWithSelector(InvoiceEscrow.InvalidState.selector, id, InvoiceEscrow.State.Accepted));
        escrow.closeTo(id, fallbackAddr);

        vm.warp(5001);
        token.setBlocked(address(this), true);

        vm.prank(VENDOR);
        vm.expectRevert(abi.encodeWithSelector(InvoiceEscrow.Unauthorized.selector, id, VENDOR));
        escrow.closeTo(id, fallbackAddr);

        vm.expectRevert(abi.encodeWithSelector(InvoiceEscrow.InvalidTerms.selector, id));
        escrow.closeTo(id, address(0));
        vm.expectRevert(abi.encodeWithSelector(InvoiceEscrow.InvalidTerms.selector, id));
        escrow.closeTo(id, address(escrow));

        escrow.closeTo(id, fallbackAddr);
        require(escrow.order(id).state == InvoiceEscrow.State.Closed, "closed");
        require(escrow.remaining(id) == 0, "remaining zero after close");
        require(token.balanceOf(fallbackAddr) == 3000 && escrow.totalReserved() == 0, "recovered to fallback");

        vm.expectRevert(abi.encodeWithSelector(InvoiceEscrow.InvalidState.selector, id, InvoiceEscrow.State.Closed));
        escrow.closeTo(id, fallbackAddr);
    }

    function test_F01_fullySpentInvoiceOrderClosesEvenWhenCustomerBlocked() public {
        vm.warp(1000);
        BlockableToken token = new BlockableToken();
        JournalVerifier verifier = new JournalVerifier();
        InvoiceEscrow escrow = new InvoiceEscrow(address(token), address(verifier), bytes32(uint256(1)));
        token.mint(address(this), 3000);
        token.approve(address(escrow), 3000);
        bytes32 id = escrow.offer(InvoiceEscrow.Terms(POLICY, 1, PO, VENDOR, 3000, address(0), 0, 0, 1200, 5000));
        vm.prank(VENDOR);
        escrow.accept(id);
        escrow.approveInvoice(id, keccak256("full"), 3000, keccak256("doc"));
        vm.prank(VENDOR);
        escrow.settleApproved(id, keccak256("full"), 3000, keccak256("doc"));
        vm.warp(5001);

        token.setBlocked(address(this), true);
        vm.prank(VENDOR);
        escrow.close(id);
        require(escrow.order(id).state == InvoiceEscrow.State.Closed, "closed with zero refund");
    }

    // ------------------------------------------------------------------ F-02 (fixed): renounce cannot strand funds

    function test_F02_renounceRevertsWhileVaultHoldsTokens() public {
        (PolicyExecutionVault vault,,) = newVault();
        vm.prank(CUSTOMER);
        vm.expectRevert(abi.encodeWithSelector(PolicyExecutionVault.RenounceWouldLockFunds.selector, false, 1000));
        vault.renounceOwnership();
        require(vault.owner() == CUSTOMER, "owner kept");
    }

    function test_F02_renounceRevertsWhilePausedEvenWhenEmpty() public {
        (PolicyExecutionVault vault,,) = newVault();
        vm.prank(CUSTOMER);
        vault.withdraw(1000);
        vm.prank(CUSTOMER);
        vault.pause();
        vm.prank(CUSTOMER);
        vm.expectRevert(abi.encodeWithSelector(PolicyExecutionVault.RenounceWouldLockFunds.selector, true, 0));
        vault.renounceOwnership();
        require(vault.owner() == CUSTOMER, "owner kept");
    }

    function test_F02_renounceAllowedWhenEmptyAndUnpaused() public {
        (PolicyExecutionVault vault,,) = newVault();
        vm.prank(CUSTOMER);
        vault.withdraw(1000);
        vm.prank(CUSTOMER);
        vault.renounceOwnership();
        require(vault.owner() == address(0), "ownership renounced");
    }

    function test_F02_renounceStillOnlyOwner() public {
        (PolicyExecutionVault vault,,) = newVault();
        vm.prank(CUSTOMER);
        vault.withdraw(1000);
        vm.prank(VENDOR);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, VENDOR));
        vault.renounceOwnership();
    }

    // ------------------------------------------------------------------ F-03 (fixed): custom errors carry context

    function test_F03_customErrorsCarryContextParameters() public {
        // PolicyExecutionVault: BudgetExceeded carries requested amount and remaining budget.
        (PolicyExecutionVault vault, TestToken token, JournalVerifier verifier) = newVault();
        vm.prank(CUSTOMER);
        vault.setPolicy(POLICY);
        vm.prank(CUSTOMER);
        vault.setBudget(50);
        vm.warp(2000);
        bytes memory journal = abi.encode(vaultAuthorization(vault, token, VENDOR));
        verifier.approve(journal);
        vm.expectRevert(abi.encodeWithSelector(PolicyExecutionVault.BudgetExceeded.selector, uint64(100), uint256(50)));
        vault.pay(hex"abcd", journal);

        // SolverBountyEscrow: ResultRequired carries journal length.
        SolverBountyEscrow solver = new SolverBountyEscrow(address(token), address(verifier), bytes32(uint256(1)));
        vm.expectRevert(abi.encodeWithSelector(SolverBountyEscrow.ResultRequired.selector, journal.length));
        solver.settle(hex"abcd", journal);
    }

    // ------------------------------------------------------------------ F-05 (fixed): vault self payment rejected

    function test_F05_vaultRejectsItselfAsRecipient() public {
        (PolicyExecutionVault vault, TestToken token, JournalVerifier verifier) = newVault();
        vm.prank(CUSTOMER);
        vault.setPolicy(POLICY);
        vm.warp(2000);
        bytes memory journal = abi.encode(vaultAuthorization(vault, token, address(vault)));
        verifier.approve(journal);
        vm.expectRevert(
            abi.encodeWithSelector(
                PolicyExecutionVault.InvalidPayment.selector, bytes32(uint256(1)), address(vault), uint64(100)
            )
        );
        vault.pay(hex"abcd", journal);
        require(vault.totalSpent() == 0 && !vault.consumed(bytes32(uint256(1))), "budget untouched");
    }

    function test_F05_taskEscrowRejectsItselfAsRecipient() public {
        vm.warp(1000);
        TestToken token = new TestToken();
        JournalVerifier verifier = new JournalVerifier();
        TaskEscrow escrow = new TaskEscrow(address(token), address(verifier), bytes32(uint256(1)));
        token.mint(address(this), 100);
        token.approve(address(escrow), 100);
        bytes32 expectedId = escrow.taskIdFor(address(this), bytes32(uint256(1)));
        vm.expectRevert(abi.encodeWithSelector(TaskEscrow.InvalidTerms.selector, expectedId));
        escrow.offer(bytes32(uint256(1)), address(escrow), POLICY, 1, 100, 1200, 2000);
    }

    // ------------------------------------------------------------------ F-06 (fixed): dedicated constructor config error

    function test_F06_verifierConstructorRejectsZeroConfigWithInvalidConfiguration() public {
        vm.expectRevert(
            abi.encodeWithSelector(ReceiptClaimVerifier.InvalidConfiguration.selector, address(0), bytes32(uint256(7)))
        );
        new ReceiptClaimVerifier(address(0), bytes32(uint256(7)));
        vm.expectRevert(
            abi.encodeWithSelector(ReceiptClaimVerifier.InvalidConfiguration.selector, address(0xBEEF), bytes32(0))
        );
        new ReceiptClaimVerifier(address(0xBEEF), bytes32(0));
    }

    // ------------------------------------------------------------------ F-07 (accepted): single trusted prover

    function test_F07_onlyTheConfiguredProverKeyProducesAcceptedSeals() public {
        uint256 proverKey = 0xB0B;
        ReceiptClaimVerifier verifier = new ReceiptClaimVerifier(vm.addr(proverKey), bytes32(uint256(7)));
        bytes32 imageId = bytes32(uint256(1));
        bytes32 journalDigest = sha256("journal");
        bytes32 claim = verifier.claimDigest(imageId, journalDigest);
        bytes32 digest = verifier.receiptDigest(imageId, journalDigest);

        (uint8 v, bytes32 r, bytes32 s) = vm.sign(proverKey, digest);
        verifier.verify(abi.encodePacked(verifier.SELECTOR(), claim, r, s, v), imageId, journalDigest);

        (v, r, s) = vm.sign(0xBAD, digest);
        bytes memory forged = abi.encodePacked(verifier.SELECTOR(), claim, r, s, v);
        vm.expectRevert(
            abi.encodeWithSelector(ReceiptClaimVerifier.VerificationFailed.selector, imageId, journalDigest)
        );
        verifier.verify(forged, imageId, journalDigest);
    }

    // ------------------------------------------------------------------ F-08 (accepted): approval replacement

    function test_F08_newApprovalReplacesThePreviousOneBeforeVendorSettles() public {
        vm.warp(1000);
        TestToken token = new TestToken();
        JournalVerifier verifier = new JournalVerifier();
        InvoiceEscrow escrow = new InvoiceEscrow(address(token), address(verifier), bytes32(uint256(1)));
        token.mint(address(this), 3000);
        token.approve(address(escrow), 3000);
        bytes32 id = escrow.offer(InvoiceEscrow.Terms(POLICY, 1, PO, VENDOR, 3000, address(0), 0, 0, 1200, 5000));
        vm.prank(VENDOR);
        escrow.accept(id);

        bytes32 obligation = keccak256("obligation");
        bytes32 doc = keccak256("document");
        escrow.approveInvoice(id, obligation, 100, doc);
        escrow.approveInvoice(id, obligation, 50, doc);

        vm.prank(VENDOR);
        vm.expectRevert(abi.encodeWithSelector(InvoiceEscrow.InvalidAuthorization.selector, id, obligation));
        escrow.settleApproved(id, obligation, 100, doc);

        vm.prank(VENDOR);
        escrow.settleApproved(id, obligation, 50, doc);
        require(token.balanceOf(VENDOR) == 50, "vendor paid the replaced amount");
    }

    // ------------------------------------------------------------------ F-09 (false positive): timestamp boundaries

    function test_F09_taskEscrowDeadlinesAreExactAndNeverOverlap() public {
        vm.warp(1000);
        TestToken token = new TestToken();
        JournalVerifier verifier = new JournalVerifier();
        TaskEscrow escrow = new TaskEscrow(address(token), address(verifier), bytes32(uint256(1)));
        token.mint(address(this), 100);
        token.approve(address(escrow), 100);
        bytes32 id = escrow.offer(bytes32(uint256(1)), VENDOR, POLICY, 1, 100, 1200, 2000);

        vm.warp(1200);
        vm.prank(VENDOR);
        escrow.accept(id); // inclusive at acceptBy

        vm.warp(2000);
        vm.expectRevert(abi.encodeWithSelector(TaskEscrow.InvalidState.selector, id, TaskEscrow.State.Accepted));
        escrow.refund(id); // settlement window still open at settleBy

        vm.warp(2001);
        escrow.refund(id); // refund opens strictly after settleBy
        require(token.balanceOf(address(this)) == 100, "refunded");
    }

    function test_F09_invoiceEscrowCloseOpensStrictlyAfterSettleBy() public {
        vm.warp(1000);
        TestToken token = new TestToken();
        JournalVerifier verifier = new JournalVerifier();
        InvoiceEscrow escrow = new InvoiceEscrow(address(token), address(verifier), bytes32(uint256(1)));
        token.mint(address(this), 3000);
        token.approve(address(escrow), 3000);
        bytes32 id = escrow.offer(InvoiceEscrow.Terms(POLICY, 1, PO, VENDOR, 3000, address(0), 0, 0, 1200, 5000));
        vm.prank(VENDOR);
        escrow.accept(id);

        vm.warp(5000);
        vm.expectRevert(abi.encodeWithSelector(InvoiceEscrow.InvalidState.selector, id, InvoiceEscrow.State.Accepted));
        escrow.close(id);
        vm.warp(5001);
        escrow.close(id);
        require(token.balanceOf(address(this)) == 3000, "closed and refunded");
    }

    // ------------------------------------------------------------------ F-10 (accepted): public getter names are ABI

    function test_F10_verifierKeepsItsUppercaseImmutableGetters() public {
        ReceiptClaimVerifier verifier = new ReceiptClaimVerifier(address(0xBEEF), bytes32(uint256(7)));
        require(verifier.SYSTEM_STATE_ZERO_DIGEST() == bytes32(uint256(7)), "digest getter");
        require(verifier.SELECTOR() != bytes4(0), "selector getter");
    }
}

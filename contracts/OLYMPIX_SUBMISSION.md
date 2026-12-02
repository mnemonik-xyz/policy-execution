# Olympix Audit Preparation: Security Review

## 1. Summary

- **Project:** policy-execution (package `warrant-policy-vault`), Solidity contracts in `policy-execution/contracts/src`
- **Date:** 2026-12-02
- **Review level:** max (Critical, High, Medium, Low), plus Slither 0.11.6 static analysis and Foundry 1.7.1 unit tests
- **Solidity compiler version:** 0.8.28 (Cancun EVM, optimizer on, 200 runs), pinned in `foundry.toml` and now also in every in-scope source file
- **Scope:** every production contract in `policy-execution/contracts/src`. Tests, scripts, and dependencies (OpenZeppelin, `vendor/risc0`) were excluded.
- **Method:** two independent reviewers ran at max level in two rounds (before and after the fixes). Slither ran before and after the fixes. Findings F-04, F-05, F-06, F-07 and F-08 come from the reviewing agent's own read of the source and are not attributed to the two reviewers in section 5.

### Reviewed files

| File | SHA-256 before the review | SHA-256 after the fixes |
|---|---|---|
| `policy-execution/contracts/src/InvoiceEscrow.sol` | `d1a5560a392f2201ad9932ee5212b52898f6158c0a600752224058d472ab17ce` | `a54f4dce97ea53686970f9ca5dcee974ae41df3912ddfe1931c03fd94bcfec5c` |
| `policy-execution/contracts/src/PolicyExecutionVault.sol` | `34b91c7e12bbb729b36c73e7caf96e1d68ad4fd8d0446d3e488843bd5e01f043` | `f0d3dc8ae85704ed22face81458f665cafb14641c0b5b0bb5e17fb318e548c0f` |
| `policy-execution/contracts/src/ReceiptClaimVerifier.sol` | `9c9c01c90d9b9d910f3123b4859ec6030774b811b6ebacdff79e97d955eee575` | `4e2f16ec10ac1c9b5e7af9def051faa822fd76d775ed8a02300115fd4320ab5c` |
| `policy-execution/contracts/src/SolverBountyEscrow.sol` | `54d06449e06b5262a269cb390ff085dce4427966089e71ee0f3625d484886268` | `26d82e3f17123fe7e8d3d15dd33f3dedb6252a37e9d4b3f36d6f457f5d013334` |
| `policy-execution/contracts/src/TaskEscrow.sol` | `9b0f22b241639a2ca372568271a3ba03d07a8e08a02d1156956c5e3202927976` | `2135ee4c3848c682792d4781c1ace594117f601abc59d0ae4be52fa9d951eed5` |

### Behavior changes made by the fixes

- **`PolicyExecutionVault.renounceOwnership()` now reverts with `RenounceWouldLockFunds` while the vault is paused or still holds tokens (F-02).** Before, the owner could renounce in those states and permanently lock the funds. Renouncing an empty, unpaused vault still works. This is the only runtime change.
- **Compile-time and documentation only (F-04, F-12):** `pragma solidity 0.8.28;` replaces `^0.8.24` in all five files, and each contract gained a `@custom:upgrade-strategy` NatSpec tag. Runtime logic is unchanged, but the deployed bytecode and its metadata hash differ from the pre-review code.

## 2. Findings

Severity for F-01 to F-03 and F-11 to F-12 is as rated by the reviewers. F-09 and F-10 come from Slither.

| ID | Severity | Source | Title | File and line | Status | Fix or reason still open |
|---|---|---|---|---|---|---|
| F-01 | Critical | review | A funding customer blocklisted by the token issuer cannot receive a timeout refund, so the reservation stays stuck | `TaskEscrow.sol:109-122` (inherited by `SolverBountyEscrow`), `InvoiceEscrow.sol:210-224` | Open | The fix needs a new feature (customer-chosen refund address), which changes intended behavior. Needs your decision. |
| F-02 | Medium | review | `renounceOwnership` can permanently lock vault funds | `PolicyExecutionVault.sol:19` (inherited), override at `:113-117` | Fixed | Override reverts while paused or while the vault holds tokens. |
| F-03 | Low | review | Custom errors carry no context (task or order ID, amounts, state) | `InvoiceEscrow.sol:98-106`, `PolicyExecutionVault.sol:49-57`, `TaskEscrow.sol:40-44`, `ReceiptClaimVerifier.sol:21`, `SolverBountyEscrow.sol:13-14` | Open | Adding parameters changes every error selector, which breaks existing clients and the error-selector expectations in the existing tests. Needs your decision. |
| F-04 | Low | review | Floating pragma `^0.8.24` in all five contracts | line 2 of each file | Fixed | Pinned to `pragma solidity 0.8.28;`. The second reviewer round caught that the vault was still unpinned after the first edit, and it was corrected. |
| F-05 | Informational | review | `PolicyExecutionVault.pay` accepts a proven payment whose recipient is the vault itself, which spends budget without moving tokens | `PolicyExecutionVault.sol:142` | Open | Rejecting it (as `TaskEscrow` already does) would refuse payments that succeed today. Needs your decision. |
| F-06 | Informational | review | `ReceiptClaimVerifier` constructor reuses `VerificationFailed` for invalid configuration | `ReceiptClaimVerifier.sol:24` | Accepted risk | Diagnostic only, no security impact. A dedicated error would change the constructor revert selector. |
| F-07 | Informational | review | `ReceiptClaimVerifier` trusts a single immutable prover key and does not verify the zkVM proof itself | `ReceiptClaimVerifier.sol:57-69` | Accepted risk | Documented design (`docs/product/settlement.md`). The prover must be trusted not to sign false claims. |
| F-08 | Informational | review | A buyer can replace an invoice approval just before the vendor settles it, which makes the vendor's transaction revert | `InvoiceEscrow.sol:253-261` | Accepted risk | Documented in the contract's NatSpec. Funds are never lost, and a proof or signature can still pay the obligation. |
| F-09 | Low | Slither | `timestamp` detector: deadline comparisons use `block.timestamp` (11 results across `InvoiceEscrow`, `TaskEscrow`, `PolicyExecutionVault`) | `InvoiceEscrow.sol:151, 188, 210, 253, 267, 285`; `TaskEscrow.sol:72, 99, 109, 132`; `PolicyExecutionVault.sol:132` | False positive | Deadline semantics are the feature. Boundaries are inclusive or exclusive as documented, and accept, settle, and refund windows never overlap. |
| F-10 | Informational | Slither | `naming-convention` detector: `SELECTOR` and `SYSTEM_STATE_ZERO_DIGEST` are not mixedCase | `ReceiptClaimVerifier.sol:16, 18` | Accepted risk | They are public getters in the ABI. Renaming them breaks integrations. |
| F-11 | Low | review | Payment and refund events are emitted after the token transfer instead of before it | `InvoiceEscrow.sol:223, 324`; `PolicyExecutionVault.sol:128, 157`; `TaskEscrow.sol:121, 149`; `SolverBountyEscrow.sol:39` | Open | State is updated before transfers and every path is guarded against reentrancy, so there is no exploit. Reordering changes the log order that indexers see. Needs your decision. |
| F-12 | Low | review | No `@custom:upgrade-strategy` declaration on the contracts | contract header of each file | Fixed | Added a NatSpec tag to each contract stating it is not upgradeable and how a replacement works. |

After the fixes, the second round of the functional reviewer reported no material findings. Slither returned the same 13 results (11 `timestamp`, 2 `naming-convention`) before and after the fixes, and no new detector hits appeared.

## 3. Tests

**Command run:** `forge test`, from a copy of `policy-execution/contracts` at `/tmp/pe`. The repository has no `node_modules` installed in `policy-execution/contracts`, so the copy links `node_modules` to the workspace's OpenZeppelin 5.6.1. In a normal checkout, run `npm install` and then `forge test` from `policy-execution/contracts`. The copy is refreshed before each run and nothing was built inside the project.

**Result:** 97 passed, 0 failed, 0 skipped (9 test suites). Before any change, the existing suite was 83 passed, 0 failed. The 14 new tests are all in `OlympixReview.t.sol`.

**Test files:** `ArcProbe.t.sol`, `ArcSolverProbe.t.sol`, `EscrowToken.t.sol`, `InvoiceEscrow.t.sol`, `PolicyExecutionVault.t.sol`, `RealInvoiceSettlement.t.sol`, `RealVerifier.t.sol`, `ReceiptClaimVerifier.t.sol`, `SolverBountyEscrow.t.sol`, `TaskEscrow.t.sol`, and the new `OlympixReview.t.sol`.

| Test (all in `OlympixReview.t.sol`) | Finding | What it checks |
|---|---|---|
| `test_F01_taskEscrowRefundRevertsAtomicallyForBlockedCustomerAndRecoversWhenUnblocked` | F-01 | A blocked customer's refund reverts with no state change, and succeeds once unblocked |
| `test_F01_invoiceEscrowCloseRevertsAtomicallyForBlockedCustomerAndRecoversWhenUnblocked` | F-01 | Same for `InvoiceEscrow.close` |
| `test_F02_renounceRevertsWhileVaultHoldsTokens` | F-02 | Renounce is blocked while the vault holds tokens |
| `test_F02_renounceRevertsWhilePausedEvenWhenEmpty` | F-02 | Renounce is blocked while paused |
| `test_F02_renounceAllowedWhenEmptyAndUnpaused` | F-02 | Renounce still works for an empty, unpaused vault |
| `test_F02_renounceStillOnlyOwner` | F-02 | A non-owner still cannot renounce |
| `test_F05_vaultAcceptsAProvenPaymentToItselfAndBurnsBudget` | F-05 | Documents the current behavior |
| `test_F05_taskEscrowRejectsItselfAsRecipient` | F-05 | Documents the stricter `TaskEscrow` rule |
| `test_F06_verifierConstructorRejectsZeroConfigWithVerificationFailed` | F-06 | Documents the reused error |
| `test_F07_onlyTheConfiguredProverKeyProducesAcceptedSeals` | F-07 | Only the configured prover's signature is accepted |
| `test_F08_newApprovalReplacesThePreviousOneBeforeVendorSettles` | F-08 | A replaced approval makes the old amount revert and the new one settle |
| `test_F09_taskEscrowDeadlinesAreExactAndNeverOverlap` | F-09 | Accept, settle, and refund boundaries |
| `test_F09_invoiceEscrowCloseOpensStrictlyAfterSettleBy` | F-09 | `close` opens strictly after the settlement deadline |
| `test_F10_verifierKeepsItsUppercaseImmutableGetters` | F-10 | The public getter names stay in the ABI |

F-03, F-04, F-11, and F-12 have no dedicated test. F-04 and F-12 are verified by the build (exact pragma 0.8.28, all 97 tests compile and pass). F-03 and F-11 are open and have no fix to test.

## 4. Open items

| ID | Risk in plain language | What you need to decide |
|---|---|---|
| F-01 | If the token issuer blocklists the address that funded a task or order, the money reserved for it cannot be returned to that address. Nobody else can claim it. Funds are not stolen, and the refund works again once the address is unblocked. | Add a feature that lets the funding customer name a different refund address, or accept the risk. Accepting is reasonable if you trust the token issuer's blocklist policy. |
| F-03 | When a call fails, the error does not say which task or order, amount, or state was involved. This makes support and monitoring harder. It is not a security hole. | Add context to the errors, which changes the error selectors that clients and tests rely on, or keep them as they are. |
| F-05 | A vault payment to the vault itself would use up spending budget but move no tokens. It requires a valid proof for the customer's own policy, so only the customer's own policy can cause it. | Reject a recipient equal to the vault, as `TaskEscrow` does, or keep the current behavior. |
| F-06 | A badly configured verifier fails with a generic error that reads like a signature failure. It only matters at deployment. | Add a dedicated configuration error, which changes the constructor revert selector, or keep it. |
| F-07 | The verifier accepts any claim signed by one prover key. If that key is compromised or dishonest, it can approve false work. | Confirm this trust model is acceptable for deployment, and plan key custody and rotation (rotation means redeploying the verifier and escrows). |
| F-08 | A buyer can change an approval at the last moment, so a vendor's settlement transaction fails and must be retried at the new amount. | Confirm this is acceptable, since it is documented in the contract. |
| F-09 | Slither's timestamp warnings are expected here because deadlines are the feature. Miner or sequencer clock drift of a few seconds does not matter for deadlines in minutes or days. | Nothing, unless you want the false positive suppressed in the Olympix report. |
| F-10 | The uppercase getter names are only a style issue. | Keep them (recommended), or rename them and update every integration. |
| F-11 | Payment events appear after the token transfer log inside the same transaction. This is not exploitable, but a strict checker may flag it. | Move the events before the transfers, which changes the log order that indexers see, or keep the current order. |

## 5. Audit Provenance

Rows are copied as the reviewers produced them. Round 1 ran before the fixes and round 2 after them. The round 2 solidity reviewer's table had an extra separator column, which was dropped here so the table renders. Its content is unchanged.

**Round 1 (before the fixes)**

| Subagent | Dispatched | Files audited | Corpus rules cited |
|---|---|---|---|
| solidity-auditor | yes | 5 | ownership-renouncement-without-alternative-access-control-verification, custom-error-context-parameters |
| functional-auditor | yes | 18 | — |

**Round 2 (after the fixes)**

| Subagent | Dispatched | Files audited | Corpus rules cited |
|---|---|---|---|
| solidity-auditor | yes | 5 | specification-implementation-mismatch, custom-error-context-parameters, emit-events-before-external-calls, document-upgrade-strategy |
| functional-auditor | yes | 8 | — |

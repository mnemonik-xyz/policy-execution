// SPDX-License-Identifier: LicenseRef-Mnemonik-SRL-1.0
pragma solidity 0.8.28;

import {TaskEscrow} from "./TaskEscrow.sol";
import {PolicyExecutionVault} from "./PolicyExecutionVault.sol";

/// @notice Fixed-price solver tasks. A successful payment must publish the proven result.
/// @dev Pins a solver guest at deployment. No signer, reviewer, approval or hash-only settlement path.
/// @custom:upgrade-strategy Not upgradeable: no proxy, immutable token, verifier and image. A fix means deploying a new escrow for future tasks; active tasks settle or refund on this one.
contract SolverBountyEscrow is TaskEscrow {
    // ASCII "warrant/schedule/v1", u32 count, up to 128 (u32, u32, u64) assignments.
    uint256 public constant MAX_RESULT_BYTES = 19 + 4 + 128 * 16;
    event ResultPublished(bytes32 indexed taskId, bytes32 indexed resultHash, uint64 totalCost, bytes result);
    error ResultRequired(uint256 journalLength);
    error InvalidResult(bytes32 taskId, uint256 length, bytes32 actualHash, bytes32 expectedHash);

    constructor(address token_, address verifier_, bytes32 imageId_) TaskEscrow(token_, verifier_, imageId_) {}

    /// @notice Disable the inherited hash-only entry point, including calls through the TaskEscrow ABI.
    function settle(bytes calldata, bytes calldata journal) external pure override {
        revert ResultRequired(journal.length);
    }

    /// @notice Any relayer can deliver and settle. The accepted seller always receives the payment.
    /// Result bytes become public in calldata before finality; this is not confidential fair exchange.
    function settleWithResult(bytes calldata seal, bytes calldata journal, bytes calldata result)
        external
        nonReentrant
    {
        if (journal.length != 416) revert InvalidAuthorization(bytes32(0));
        (PolicyExecutionVault.Authorization memory a, uint64 totalCost) =
            abi.decode(journal, (PolicyExecutionVault.Authorization, uint64));
        if (result.length < 39 || result.length > MAX_RESULT_BYTES) {
            revert InvalidResult(a.taskId, result.length, bytes32(0), a.deliverableHash);
        }
        bytes32 actualHash = sha256(result);
        if (actualHash != a.deliverableHash) {
            revert InvalidResult(a.taskId, result.length, actualHash, a.deliverableHash);
        }
        // The proof authenticates the whole 13-word journal, including totalCost.
        // The guest checks canonical encoding, completeness and every scheduling constraint.
        _settle(seal, journal, a);
        emit ResultPublished(a.taskId, a.deliverableHash, totalCost, result);
    }
}

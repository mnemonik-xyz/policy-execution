Run a max-level security review of the Solidity contracts in this project to prepare them for an Olympix audit. This is a review of my existing code: do not add features, do not redesign, do not deploy anything, and do not build a UI. Only change the contracts, the test files, and OLYMPIX_SUBMISSION.md — create no other files.

Scope: every production Solidity contract in this project. Skip tests, mocks, deploy scripts, and dependencies (lib/, node_modules/).

Steps:
1. Before changing anything, record the SHA-256 hash of each in-scope file (run sha256sum).
2. Review at the max level (Critical, High, Medium and Low), run Slither static analysis, and write and run Foundry unit tests.
3. Number the findings F-01, F-02, ... as soon as the first review and Slither run finish, and use those same IDs everywhere afterwards, including in test names (for example test_F01_...).
4. Fix every finding you can fix without changing the contract's intended behavior, then re-review and re-run the tests. If a fix would change intended behavior or needs a decision from me, leave it open and say why.
5. Write the results to OLYMPIX_SUBMISSION.md at the project root, using exactly these sections:

## 1. Summary
Project name, date, review level, Solidity compiler version, a table of every reviewed file with its path, its SHA-256 hash before the review, and its SHA-256 hash after the fixes, and a short list of the behavior changes the fixes made.

## 2. Findings
One table row per finding from the review and from Slither: ID, severity (Critical/High/Medium/Low/Informational), source (review or Slither), title, file and line, status (Fixed, Open, Accepted risk, or False positive), and a one-line description of the fix or the reason it is still open.

## 3. Tests
The exact command run, the test files, the number of tests passed and failed, and which finding IDs each test covers.

## 4. Open items
Every finding not marked Fixed, with its risk in plain language and what I need to decide.

## 5. Audit Provenance
The Audit Provenance table exactly as the reviewers produced it.

When you finish, tell me the file path and paste the full contents of OLYMPIX_SUBMISSION.md in your reply.

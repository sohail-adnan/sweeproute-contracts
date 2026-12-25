# SweepRoute Contracts — Rattle Contract Specification

> **Governance rule:** Builders may **not** weaken or delete any clause below to make tests pass. Changes require explicit owner/architect approval and must be called out in the PR/commit message. Every clause maps 1:1 to a machine-checkable test or CI probe verified by `scripts/verify_contracts.py` on every push.

---

## C1. Immutable Zero-Admin / Zero-Oracle / Zero-Signer Factory
- **Path:** `SweepFactory.constructor`, `DepositForwarder` (`src/SweepFactory.sol`)
- **Requires:**
  - `C1.R1`: `platformFeeCollector_ != address(0)` and `pinnedToken_ != address(0)` → `test_FeeCapsAndValidationGuards`, `ci_static_no_admin_or_oracle`
  - `C1.R2`: `pinnedDecimals_ <= 36` and matches `IERC20Metadata(pinnedToken_).decimals()` → `test_ImmutableConstructorValuesCannotChange`
- **Ensures:**
  - `C1.E1`: `platformFeeCollector`, `pinnedToken`, `pinnedDecimals`, and `tokenScale` are `immutable` and never change post-deploy → `test_ImmutableConstructorValuesCannotChange`
  - `C1.E2`: `DepositForwarder` accepts flush calls **only** from its deploying `factory` → `test_DirectForwarderAccessBlocked`
- **Invariants:**
  - `C1.I1`: No owner, admin role, upgrade proxy, `selfdestruct`, `delegatecall`, policy signer, or price oracle exists in `src/SweepFactory.sol` → `ci_static_no_admin_or_oracle`
- **Forbidden Outcomes:**
  - No owner/signer can raise effective fees, swap `pinnedToken`, change `platformFeeCollector`, or confiscate deposited funds → `ci_static_no_admin_or_oracle`, `test_ImmutableConstructorValuesCannotChange`
- **Failure / Rollback:** Invalid constructor args revert deployment atomically; unauthorized `DepositForwarder` calls revert `OnlyFactory`.

---

## C2. Full-Terms CREATE2 Salt Binding & Recipient Non-Redirection
- **Path:** `validateTerms`, `deriveSalt`, `computeAddress` (`src/SweepFactory.sol`)
- **Requires:**
  - `C2.R1`: `recipient != address(0)` → `test_FeeCapsAndValidationGuards`
  - `C2.R2`: `token == pinnedToken` and `expectedDecimals == pinnedDecimals` → `test_FeeCapsAndValidationGuards`
  - `C2.R3`: `flatFeeUsdMicros <= 1_000_000`, `platformFeeBps <= 100`, `operatorFeeBps <= 1_500`, and `operatorFeeBps == 0` when `operatorCollector == address(0)` → `test_FeeCapsAndValidationGuards`
- **Ensures:**
  - `C2.E1`: Salt commits `block.chainid`, `address(this)`, `recipient`, `operatorCollector`, `orderId`, `token`, `expectedDecimals`, `flatFeeUsdMicros`, `platformFeeBps`, `operatorFeeBps`, `minGrossAmount` → `test_GoldenVector_CrossRepoParity`, `test_ChainIdChangesDerivedSalt`
  - `C2.E2`: Changing `recipient`, `operatorFeeBps`, or `chainId` derives a distinct CREATE2 address → `test_CannotRedirectFundsFromSaltCommittedRecipient`, `test_OperatorFeeCannotBeBypassedBySweeper`, `test_ChainIdChangesDerivedSalt`
- **Invariants:**
  - `C2.I1`: `INIT_CODE_HASH == 0xde355437c7d5e960673f06dfd1f11cddb3d1e384aae87d1fcdcdf08cad7c3d12` matches Rust repos byte-for-byte → `test_GoldenVector_CrossRepoParity`
- **Forbidden Outcomes:**
  - Funds can never be redirected away from the salt-committed `recipient` → `test_CannotRedirectFundsFromSaltCommittedRecipient`
  - A permissionless sweeper can never drop or lower the committed `operatorFeeBps` → `test_OperatorFeeCannotBeBypassedBySweeper`
- **Failure / Rollback:** Tampered terms target a different empty address and revert `EmptyBalance`, leaving original deposit untouched.

---

## C3. Dynamic-Decimal Two-Tier Fee Math & Non-Seizure Guarantee
- **Path:** `computeFlatFee`, `quoteSplit`, `_sweepInternal` (`src/SweepFactory.sol`)
- **Requires:**
  - `C3.R1`: Fee inputs satisfy immutable caps (`$1.00`, `1.00%`, `15.00%`) and operator collector rule → `test_FeeCapsAndValidationGuards`
  - `C3.R2`: Token `decimals()` at sweep time still equals `pinnedDecimals` → `test_FeeOnTransferAndMutableDecimalsSafety`
- **Ensures:**
  - `C3.E1`: For every sweepable quote, `netAmount > 0` and `platformFee + operatorFee + netAmount == amount` → `testFuzz_QuoteSplit_InvariantAndNeverSeizes`
  - `C3.E2`: On a successful sweep, `Swept.netAmount` reflects actual recipient balance delta (fee-on-transfer safe) and is strictly `> 0` → `test_FeeOnTransferAndMutableDecimalsSafety`
  - `C3.E3`: On any permissionless sweep with committed `operatorFeeBps > 0`, `operatorCollector` receives exact `operatorFee` → `test_OperatorFeeCannotBeBypassedBySweeper`
- **Invariants:**
  - `C3.I1`: When `amount == 0 || totalFees >= amount`, `sweepable == false` and `netAmount == 0` → `testFuzz_QuoteSplit_InvariantAndNeverSeizes`, `test_SmallPaymentsNeverSeized`
- **Forbidden Outcomes:**
  - Small payments (`$0.50`, `$1.01`) are never seized (merchant net is never zero on a successful sweep) → `test_SmallPaymentsNeverSeized`, `testFuzz_QuoteSplit_InvariantAndNeverSeizes`
  - Partial payments below `minGrossAmount` are never swept early (preventing double `$1` flat fee) → `test_PartialPaymentsBlockedUntilMinGrossReached`
- **Failure / Rollback:** `sweep()` reverts `InsufficientForFees`, `BelowMinGross`, `BelowMinNet`, or `TokenDecimalsChanged`; `sweepMany()` emits `SweepSkipped` and leaves deposit balance untouched.

---

## C4. Exact-Once Sweep & Fault-Isolated `sweepMany()`
- **Path:** `sweep`, `sweepMany`, `_executeSweepIsolated` (`src/SweepFactory.sol`)
- **Requires:**
  - `C4.R1`: `1 <= items.length <= MAX_BATCH_SIZE (50)` → `test_FeeCapsAndValidationGuards`, `test_SweepMany_BatchCapAndFaultIsolationAndDuplicates`
  - `C4.R2`: `_executeSweepIsolated` callable only by `address(this)` → `test_FeeCapsAndValidationGuards`
  - `C4.R3`: Optional caller `item.minNetAmount` must be met (`netAmount >= minNetAmount`) → `test_MinNetAmountFloorRevertsBelowMinNet`
- **Ensures:**
  - `C4.E1`: Once swept, forwarder balance of `pinnedToken` is `0`; a duplicate entry in the same batch yields `STATUS_EMPTY` and a second `sweep()` reverts `EmptyBalance` → `test_ExactOnceSweep_SecondSweepRevertsEmpty`, `test_SweepMany_BatchCapAndFaultIsolationAndDuplicates`
  - `C4.E2`: A reverting/invalid item inside `sweepMany()` yields `STATUS_FAILED` without reverting valid sibling items → `test_SweepMany_FaultIsolationOnInvalidItem`
- **Invariants:**
  - `C4.I1`: Non-reentrant (`ReentrancyGuard`) on `sweep`, `sweepMany`, `rescueWrongToken`, `rescueNative` → `test_ExactOnceSweep_SecondSweepRevertsEmpty`
- **Forbidden Outcomes:**
  - A confirmed deposit can never be double-charged fees in the same or subsequent sweep → `test_ExactOnceSweep_SecondSweepRevertsEmpty`, `test_SweepMany_BatchCapAndFaultIsolationAndDuplicates`
- **Failure / Rollback:** Empty/oversized batch reverts atomically; individual item failure rolls back only that item via `try this._executeSweepIsolated`.

---

## C5. Wrong-Token & Accidental Native Coin Rescue
- **Path:** `rescueWrongToken`, `rescueNative` (`src/SweepFactory.sol`)
- **Requires:**
  - `C5.R1`: `wrongToken != address(0)` and `wrongToken != pinnedToken` → `test_WrongTokenAndNativeRescueOnlyToMerchant_PinnedBlocked`
- **Ensures:**
  - `C5.E1`: 100% of wrong ERC-20/BEP-20 or accidental native ETH/BNB is flushed directly to `terms.recipient` → `test_WrongTokenAndNativeRescueOnlyToMerchant_PinnedBlocked`
  - `C5.E2`: `pinnedToken` balance at the forwarder remains untouched → `test_WrongTokenAndNativeRescueOnlyToMerchant_PinnedBlocked`
- **Forbidden Outcomes:**
  - Rescuing `pinnedToken` to bypass fee splits is forbidden (`CannotRescuePinnedToken`) → `test_WrongTokenAndNativeRescueOnlyToMerchant_PinnedBlocked`
- **Failure / Rollback:** Reverts `CannotRescuePinnedToken` or `EmptyBalance` with zero state mutation.

---

## C6. Reproducible Fresh-Clone Build & Evidence
- **Ensures:**
  - `C6.E1`: Fresh clone runs `forge build && forge test -vv` with zero manual dependency installation (vendored `lib/`) → `ci_fresh_clone_forge_test`
  - `C6.E2`: Every clause in `CONTRACTS.md` maps to a real existing test/CI probe → `ci_verify_contract_clauses`

---

## External / Out-of-Scope Pre-Production Gates (Not Claimed Done)
- Live Base Sepolia / BSC Testnet deployment & on-chain E2E balance verification.
- Independent third-party smart contract security audit before mainnet TVL.

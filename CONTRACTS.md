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
- **Failure / Rollback:** Invalid constructor args revert deployment atomically; unauthorized `DepositForwarder` calls revert `OnlyFactory`. → `test_C1_ConstructorAndForwarderFailureReverts`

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
  - `C2.E3`: Terms with `recipient == address(this)` (factory) or `recipient == address(0)` are refused at every creation/validation entry point (`validateTerms`, `computeAddress`, `getDepositInfo`, `deployForwarder`, `sweep`, `sweepMany`, `rescueWrongToken`, `rescueNative`) while a normal non-zero non-factory `recipient` succeeds → `test_RecipientCannotEqualFactoryOrZero`
- **Invariants:**
  - `C2.I1`: `INIT_CODE_HASH == 0x546f5b5cfb1555857b797e65f501e94e08a7437872a57de88f7156b3673493f2` is the single final contracts-repo pinned value after the DepositForwarder extraction (#27; extraction changed the solc CBOR metadata hash under the default `bytecode_hash=ipfs`, forwarder logic unchanged) and the blacklisted-payee escrow integration (#25; escrow changes are in `src/SweepFactory.sol` and do not change `DepositForwarder` creation code, so the hash did not move again); cross-repo byte-for-byte parity is proven at this pin by the merged sweeproute-cloud and sweeproute-node golden-vector tests consuming sweeproute-core (see C11 closed evidence); any hash move reopens C11 until both consumers re-pin and pass → `test_GoldenVector_CrossRepoParity`
- **Forbidden Outcomes:**
  - Funds can never be redirected away from the salt-committed `recipient` → `test_CannotRedirectFundsFromSaltCommittedRecipient`
  - A permissionless sweeper can never drop or lower the committed `operatorFeeBps` → `test_OperatorFeeCannotBeBypassedBySweeper`
- **Failure / Rollback:** Tampered terms target a different empty address and revert `EmptyBalance`, leaving original deposit untouched. → `test_C2_TamperedTermsRevertEmptyAndLeaveDepositUntouched`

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
  - `C3.E4`: On fee-on-transfer tokens (issue #7), every settled share (`platformFee`, `operatorFee`, and `netAmount` — both direct and escrow-deferred) is measured by actual payee or escrow balance delta. Returned `SweepResult` and emitted `Swept` values match exact received amounts for merchant, platform, and operator, sum exactly to the total actually-received balance delta (never accounting nominal pre-tax amounts that were not received), and never seize deposits: zero-arrival shares revert `InsufficientNetArrival(0)` and `arrivedNet < item.minNetAmount` reverts `BelowMinNet` → `test_FeeOnTransfer_DirectSplitMatchesReceivedDeltas`, `test_FeeOnTransfer_EscrowSplitMatchesReceivedDeltas`, `test_FeeOnTransfer_ZeroArrivalRevertsAndLeavesFundsInForwarder`, `test_FeeOnTransfer_ArrivedNetBelowMinNetReverts`
- **Invariants:**
  - `C3.I1`: When `amount == 0 || totalFees >= amount`, `sweepable == false` and `netAmount == 0` → `testFuzz_QuoteSplit_InvariantAndNeverSeizes`, `test_SmallPaymentsNeverSeized`
- **Forbidden Outcomes:**
  - Small payments (`$0.50`, `$1.01`) are never seized (merchant net is never zero on a successful sweep) → `test_SmallPaymentsNeverSeized`, `testFuzz_QuoteSplit_InvariantAndNeverSeizes`
  - Partial payments below `minGrossAmount` are never swept early (preventing double `$1` flat fee) → `test_PartialPaymentsBlockedUntilMinGrossReached`
- **Failure / Rollback:** `sweep()` reverts `InsufficientForFees`, `BelowMinGross`, `BelowMinNet`, or `TokenDecimalsChanged`; `sweepMany()` emits `SweepSkipped` and leaves deposit balance untouched. → `test_C3_FailureRevertsAndSweepManySkipped`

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
  - `C4.I2`: `sweepMany()` per-item gas stays within the 600,000 bound at batch sizes 1/10/25/50 up to `MAX_BATCH_SIZE (50)` (local EVM measurement; not a live-chain guarantee) and reverts `BatchTooLarge` above `50` → `test_SweepMany_GasMeasuredAndCapped`
- **Forbidden Outcomes:**
  - A confirmed deposit can never be double-charged fees in the same or subsequent sweep → `test_ExactOnceSweep_SecondSweepRevertsEmpty`, `test_SweepMany_BatchCapAndFaultIsolationAndDuplicates`
- **Failure / Rollback:** Empty/oversized batch reverts atomically; individual item failure rolls back only that item via `try this._executeSweepIsolated`. → `test_C4_BatchBoundsAndItemRollbackIsolation`

---

## C5. Wrong-Token & Accidental Native Coin Rescue
- **Path:** `rescueWrongToken`, `rescueNative` (`src/SweepFactory.sol`)
- **Requires:**
  - `C5.R1`: `wrongToken != address(0)` and `wrongToken != pinnedToken` → `test_WrongTokenAndNativeRescueOnlyToMerchant_PinnedBlocked`
  - `C5.R2`: Rescue validation requires only `terms.recipient != address(0)` and `terms.recipient != address(this)` (plus `C5.R1` for `rescueWrongToken`), separated from sweep `validateTerms` so non-recipient term invalidity cannot trap funds (issue #11) → `test_InvalidTerms_RescueWrongToken_SucceedsToFixedRecipient`, `test_InvalidTerms_RescueNative_SucceedsToFixedRecipient`, `test_InvalidTerms_RescueRecipientZeroOrFactoryStillReverts`
- **Ensures:**
  - `C5.E1`: 100% of wrong ERC-20/BEP-20 or accidental native ETH/BNB is flushed directly to `terms.recipient` → `test_WrongTokenAndNativeRescueOnlyToMerchant_PinnedBlocked`
  - `C5.E2`: `pinnedToken` balance at the forwarder remains untouched → `test_WrongTokenAndNativeRescueOnlyToMerchant_PinnedBlocked`
  - `C5.E3`: Deposit addresses funded under terms invalid for sweeping (decimals mismatch, fee bps over cap, flat fee over cap, zero fee terms, operator collector invalid/equals factory, operator fee without collector, collector without operator fee, or `minGrossAmount == 0`) still allow `rescueWrongToken` and `rescueNative` to return the exact balance strictly to the full-salt-committed `terms.recipient`, with valid-terms rescue unchanged (issue #11) → `test_InvalidTerms_RescueWrongToken_SucceedsToFixedRecipient`, `test_InvalidTerms_RescueNative_SucceedsToFixedRecipient`, `test_ValidTerms_RescueUnchanged`
- **Forbidden Outcomes:**
  - Rescuing `pinnedToken` to bypass fee splits is forbidden (`CannotRescuePinnedToken`) → `test_WrongTokenAndNativeRescueOnlyToMerchant_PinnedBlocked`
  - An attacker calling `rescueWrongToken` or `rescueNative` under invalid terms can never redirect rescued funds away from the full-salt-committed `terms.recipient` (issue #11) → `test_InvalidTerms_RescueAttackerCannotRedirectRecipient`
- **Failure / Rollback:** Reverts `CannotRescuePinnedToken` or `EmptyBalance` with zero state mutation. → `test_C5_RescueFailuresRevertWithoutMutation`
- **Failure / Rollback:** `C5.F2`: Under invalid terms, `terms.recipient == address(0)` reverts `ZeroAddress`, `terms.recipient == address(this)` reverts `InvalidPayee`, and any tampered `terms.recipient` derives a distinct empty CREATE2 address and reverts `EmptyBalance` with original balances untouched (issue #11) → `test_InvalidTerms_RescueRecipientZeroOrFactoryStillReverts`, `test_InvalidTerms_RescueAttackerCannotRedirectRecipient`

---

## C6. Reproducible Fresh-Clone Build & Evidence
- **Ensures:**
  - `C6.E1`: Fresh clone runs `forge build && forge test -vv` with zero manual dependency installation (vendored `lib/`) → `ci_fresh_clone_forge_test`
  - `C6.E2`: Every clause in `CONTRACTS.md` maps to a real existing test/CI probe → `ci_verify_contract_clauses`

---

## External / Out-of-Scope Pre-Production Gates (Not Claimed Done)
- Live Base Sepolia / BSC Testnet deployment & on-chain E2E balance verification.
- Independent third-party smart contract security audit before mainnet TVL.


---

## Owner Amendment 2026-12-25 (Sohail, via Muse re-audit) — binding

This amendment is owner-approved contract text. It supersedes any earlier clause or
"External Gate" that conflicts with it. Rules:

1. **No weakening by omission.** A known blocker without a clause is a contract
   defect. Every blocker below is now a clause. Moving a clause to External
   Gates, deleting it, or rewording it to match current defective behaviour
   requires explicit owner approval in the commit message.
2. **OPEN clauses block Done.** Each clause below is marked `[OPEN]` until its
   named test/probe exists, asserts the clause (not merely exists by name),
   and passes in CI at the exact commit. Issue #1 cannot close while any
   `[OPEN]` clause remains in this file.
3. **Verifier honesty.** `scripts/verify_contracts.py` must count only real
   tests (`#[test]` in Rust, `function test` in Solidity, named CI steps that
   execute a probe), must fail on an `[OPEN]` clause whose test is missing,
   and must number/map Failure/Rollback lines like every other clause.
   Name-existence alone is not proof.
4. **Contract before code.** For each clause: write/keep the clause first,
   then the failing test, then the fix. Do not edit the clause to fit the fix.

### C7. Fee floor — platform and operator cannot be zeroed by terms
- **Requires:** `C7.R1`: terms with `flatFeeUsdMicros = 0 AND platformFeeBps = 0`
  are rejected on-chain, OR owner records explicit integrator-only enforcement
  here with the integrator check named → `test_ZeroFeeTermsRejected`
- **Ensures:** `C7.E1`: every successful sweep pays platform > 0 and, when
  `operatorCollector != address(0)`, operator > 0 → `test_SweepAlwaysPaysPlatformAndOperator`
- **Ensures:** `C7.E2`: fee rounding never makes a charged fee zero (issue #3).
  The agreed minimum for every non-zero fee component (flat fee, platform
  bps, operator bps) is 1 smallest token unit: each such component rounds
  up to at least 1 unit, so a sweepable `quoteSplit` always has
  `platformFee >= 1` and, when `operatorCollector != address(0)`,
  `operatorFee >= 1`. A quote whose terms charge no platform fee
  (`flatFeeUsdMicros = 0 AND platformFeeBps = 0`) or name an operator
  collector with `operatorFeeBps = 0` is refused (`sweepable == false`,
  `netAmount == 0`), never returned as a successful zero-fee split
  → `test_FeeRoundingNeverZeroesPlatformOrOperator`,
  `testFuzz_QuoteSplit_FeeRoundingNeverZero`
- **Ensures:** `C7.E3`: across 6- and 18-decimal tokens, platform bps tiers
  `100..10`, and `$1.00` flat fee (`1_000_000` micros), every sweepable
  gross yields `platformFee == flatFee + ceil(gross * platformFeeBps / 10_000)`
  with `platformFee > 0`, `platformFee < gross`, and exact
  `netAmount == gross - platformFee - operatorFee`; rounding boundaries
  (`gross * bps` divisible by `10_000` vs `+1 wei`) step by at most 1
  unit and never round to zero; tiny gross where `fees >= gross` is
  unsweepable (`sweepable == false`) and reverts `InsufficientForFees` on
  `sweep` rather than executing a zero-fee sweep
  → `test_FeeRoundingNeverZero_Decimals6And18_TiersAndFlat`,
  `test_FeeRoundingNeverZero_BoundaryAndTinyGross`,
  `testFuzz_FeeRoundingNeverZero_Decimals6And18`
- **Invariants:** `C7.I1`: for all amounts and fee inputs within caps, a
  sweepable quote satisfies `platformFee + operatorFee + netAmount == gross`
  exactly with `netAmount > 0`; a non-sweepable quote has `netAmount == 0`
  → `testFuzz_QuoteSplit_FeeRoundingNeverZero`
- **Forbidden:** a zero-fee invoice on the official factory → `test_ZeroFeeTermsRejected`
- **Failure/Rollback:** `C7.F1`: invalid terms revert before any funds move
  → `test_ZeroFeeTermsRejected`
- **Failure/Rollback:** `C7.F2`: a dust deposit whose rounded-up fees would
  leave `netAmount == 0` is refused (`sweep` reverts `InsufficientForFees`,
  `sweepMany` skips it) with the deposit balance untouched, and sweeps
  normally paying platform and operator > 0 once topped up
  → `test_FeeRoundingNeverZeroesPlatformOrOperator`

### C8. Blacklist / paused-token escape
- **Ensures:** `C8.E1`: if platform collector, operator collector, or merchant
  recipient transfer is blocked by the token issuer (Sohail-approved Option A:
  skip-with-escrow), the sweep succeeds, unblocked payees are paid immediately,
  the blocked payee's exact **arrived** delta moves to `pendingEscrow[beneficiary]`
  (with deferral event) for ALL escrow payees so contract solvency holds even on
  fee-on-transfer tokens, and only the beneficiary can claim it to an alternate
  address (`!= address(0)` and `!= address(this)`) via `claimEscrow(to)`. Payee
  `== address(this)` is forbidden everywhere (`InvalidPayee`).
  → `test_BlacklistedCollectorDoesNotTrapMerchant`, `test_BlacklistedRecipientEscrowsAndSucceeds`, `test_BlacklistedAllThreePayeesEscrowed`, `test_BlacklistedRecipientSweepManyIsolation`, `test_FeeOnTransferBlacklistedAllPayeesEscrowCreditsArrivedDelta`, `test_PayeeCannotEqualFactory`
- **Ensures:** `C8.E2`: a receive-only collector contract (a contract with no
  `claimEscrow`-initiating logic that cannot call `claimEscrow` itself, even if
  its `receive`/`fallback` reverts on native calls) still receives its exact
  `platformFee` / `operatorFee` automatically via direct push transfer during
  `sweep()` / `sweepMany()`; if a fee receiver transfer fails/reverts or is
  blacklisted, the exact fee moves to `pendingEscrow[collector]` (with
  `FeeTransferDeferred`), `claimEscrow` remains restricted to the beneficiary
  (`msg.sender`), and the merchant still receives 100% of `netAmount`
  immediately (issue #13)
  → `test_ReceiveOnlyCollectorReceivesExactFeesWithoutClaimLogic`, `test_RevertingOrBlacklistedFeeReceiverDoesNotBlockMerchantNet`
- **Forbidden:** whole sweep bricked forever by one blacklisted payee
  (platform, operator, or merchant recipient), or factory-blacklisted blocking
  a sweep with clean payees, or phantom escrow credits exceeding actual token
  balance → `test_BlacklistedCollectorDoesNotTrapMerchant`, `test_BlacklistedRecipientEscrowsAndSucceeds`, `test_BlacklistedFactoryCleanMerchantSucceeds`, `test_FeeOnTransferBlacklistedAllPayeesEscrowCreditsArrivedDelta`
- **Failure/Rollback:** `C8.F1`: paused token leaves funds untouched in forwarder
  and recoverable; if the factory itself (`address(this)`) is blacklisted AND a
  payee is also blacklisted, escrow pull reverts `EscrowPullFailed` and funds
  remain recoverable in the forwarder until unblacklisted (never seized).
  → `test_PausedTokenSweepLeavesFundsRecoverable`, `test_BlacklistedFactoryRevertsEscrowPullAndLeavesFundsInForwarder`, `test_BlacklistedFactoryCleanMerchantSucceeds`

### C9. Deploy ceremony for immutable collector
- **Requires:** `C9.R1`: deploy script runs mandatory pre-broadcast checks against
  an allowlist (file or env), requires `FEE_COLLECTOR == CONFIRM_FEE_COLLECTOR`,
  **requires** non-zero `EXPECTED_FACTORY_ADDRESS` and `EXPECTED_INIT_CODE_HASH`
  (cannot be omitted/zero), enforces contract/multisig collector bytecode
  unconditionally on mainnet (disabling `REQUIRE_COLLECTOR_CODE` on chain 8453/56
  reverts), confirms any testnet `PINNED_TOKEN` override, and asserts
  post-deploy collector, token and decimals on-chain; CI executes the full
  `forge script` ceremony (including pre-broadcast failures and happy path)
  against Anvil with subprocess timeouts and no bare `assert`
  → `ci_deploy_ceremony_probe`
- **Forbidden:** typo'd immutable collector, EOA on mainnet, omitted predicted
  address/hash, wrong chain, or mismatched `INIT_CODE_HASH` deployed silently
  → `ci_deploy_ceremony_probe`
- **Failure/Rollback:** `C9.F1`: any failed pre-broadcast assertion aborts
  before broadcast (nothing is deployed); a failed post-deploy assertion
  cannot undo the broadcast, so that factory must not be announced or used
  and the deploy must be redone correctly → `ci_deploy_ceremony_probe`
- Stale `OWNER` / `FEE_POLICY_SIGNER` entries must be removed from `.env.example`.

### C10. Partial payments and repeat payments
- **Ensures:** `C10.E1`: `minGrossAmount = 0` cannot cause repeated flat fees
  on instalments (enforced minimum or expected-amount commitment)
  → `test_PartialPaymentsPayFlatFeeOnce`
- **Ensures:** `C10.E2`: a second payment to a swept address has documented,
  tested fee behaviour → `test_SecondPaymentFeeBehaviour`.
  Documented behaviour: reusing the same terms after a sweep is a new sweep,
  not a free top-up — it waits below `minGrossAmount`, and once topped up to
  at least `minGrossAmount` it pays the full committed flat + bps platform
  fee and operator fee again. Integrators must use a fresh `orderId` (hence
  a fresh deposit address) for a new order and must not reuse terms expecting
  the flat fee to be waived.
- **Ensures:** `C10.E4`: repeat payments to the same deposit address use
  explicit committed terms (issue #6): (a) a second payment to the same
  deposit address after the first sweep, with the same terms, sweeps with
  the full committed flat + bps platform and operator fees again (documented
  behaviour, not a free top-up), waits/reverts below `minGrossAmount`, and
  sweeps once after top-up to at least `minGrossAmount`; (b) different terms
  (`recipient`, `operatorCollector`, `platformFeeBps`/`operatorFeeBps`, or
  `orderId`) derive a distinct CREATE2 address and cannot sweep the first
  deposit (`EmptyBalance` / `STATUS_EMPTY`); (c) an attacker replaying old
  `sweep` or `sweepMany` calldata after the first sweep gets `EmptyBalance` /
  `STATUS_EMPTY` (or `STATUS_FAILED` on invalid terms) with no double-pay
  → `test_RepeatPayment_SameTermsFullFeesAndMinGrossTopUp`,
  `test_RepeatPayment_DifferentTermsDeriveDistinctAddressAndCannotSweep`,
  `test_RepeatPayment_AttackerReplayOldCalldataGetsEmptyNoDoublePay`
- **Failure/Rollback:** `C10.F2`: repeat-payment calls with below-`minGrossAmount`
  balance, mismatched terms, or replayed post-sweep calldata leave forwarder,
  recipient, and collector balances unchanged (`BelowMinGross` / `EmptyBalance`
  in `sweep()`, `STATUS_BELOW_MIN_GROSS` / `STATUS_EMPTY` in `sweepMany()`)
  → `test_RepeatPayment_SameTermsFullFeesAndMinGrossTopUp`,
  `test_RepeatPayment_DifferentTermsDeriveDistinctAddressAndCannotSweep`,
  `test_RepeatPayment_AttackerReplayOldCalldataGetsEmptyNoDoublePay`
- **Ensures:** `C10.E3`: multiple partial deposits to the same deposit address
  before a sweep accumulate until `grossAmount >= minGrossAmount`, and
  sweeping once charges the flat fee exactly once plus bps fees on the total
  accumulated gross, paying exact platform, operator, and merchant amounts;
  after a sweep completes, a new partial deposit cycle to the same address is
  a new sweep that waits below `minGrossAmount` (`minGrossAmount - 1`
  reverts `BelowMinGross`) and charges the flat fee again once
  `minGrossAmount` is reached
  → `test_PartialDepositsMultiInstallmentChargesFlatOnceAndExactSplits`,
  `test_PartialCycleBoundaryAfterSweepChargesFlatAgain`
- **Forbidden:** flat fee charged twice for one order
  → `test_PartialPaymentsPayFlatFeeOnce`
- **Failure/Rollback:** `C10.F1`: any `sweep()` or `sweepMany()` attempt
  between partial deposits while `grossAmount < minGrossAmount` fails
  (`BelowMinGross` / `STATUS_BELOW_MIN_GROSS`), transfers zero tokens, leaves
  the forwarder balance intact, and does not consume or charge the flat fee
  → `test_SweepAttemptBetweenPartialsDoesNotConsumeFlatFee`

### C11. Real adversarial and parity evidence
- **Invariants:** `C11.I1`: non-reentrancy is proven by an actual reentrancy
  attack test (replaces the current C4.I1 mapping, which has no attack)
  → `test_ReentrancyAttackFails`
- **Invariants:** `C11.I2`: every externally callable, state-changing
  `SweepFactory` entry point (`sweep`, `sweepMany`, `claimEscrow`,
  `rescueWrongToken`, `rescueNative`, `deployForwarder`) is attacked
  reentrantly from malicious token, recipient, and collector contracts
  during transfer and native `receive()` hooks; `ReentrancyGuard` blocks
  reentry into all five guarded paths (`sweep`, `sweepMany`, `claimEscrow`,
  `rescueWrongToken`, `rescueNative`), `deployForwarder` is idempotent and
  harmless, balances are exact to the unit for merchant, platform, and
  operator with no double sweep/claim/rescue (issue #8)
  → `test_Reentrancy_SweepAllPathsBlockedAndExactBalances`,
  `test_Reentrancy_SweepManyAllPathsBlockedAndExactBalances`,
  `test_Reentrancy_ClaimEscrowAllPathsBlockedAndExactBalances`,
  `test_Reentrancy_RescueWrongTokenAllPathsBlockedAndExactBalances`,
  `test_Reentrancy_RescueNativeAllPathsBlockedAndExactBalances`,
  `test_Reentrancy_DeployForwarderSameAndFreshTermsHarmless`,
  `test_Reentrancy_BubbledRevertInTryFlushFallsBackToEscrowSafely`
- **Ensures:** `C11.E1`: golden vector asserts hardcoded expected deposit
  address and `sweepMany` calldata bytes derived from the Rust implementation,
  re-derived in CI → `test_GoldenVector_HardcodedRustParity`
- **Ensures:** `C11.E2`: golden vector parity hardening verifies exact
  byte-for-byte 388-byte `sweepMany` calldata, hardcoded salt,
  `INIT_CODE_HASH == 0x546f5b5cfb1555857b797e65f501e94e08a7437872a57de88f7156b3673493f2`,
  and deposit address, and proves every `DepositTerms` field mutation
  (`recipient`, `operatorCollector`, `orderId`, `token`, `expectedDecimals`,
  `flatFeeUsdMicros`, `platformFeeBps`, `operatorFeeBps`, `minGrossAmount`)
  changes salt/address/calldata while `SweepItem.minNetAmount` mutation
  changes calldata → `test_GoldenVector_ExactByteParityAndFieldSensitivity`
- **Ensures:** `C11.E3`: wrong `chainId`, wrong `factory` address, wrong
  `token`, or stale `INIT_CODE_HASH` cannot produce the golden deposit
  address → `test_GoldenVector_WrongDomainCannotProduceGoldenAddress`
- **Ensures:** `C11.E4`: `check_golden_vectors.py --self-test` proves the
  golden-vector checker fails closed on tampered `golden-vectors.json`
  fixtures (mutated `init_code_hash`, `salt`, `deposit_address`,
  `sweep_many_calldata`, stale hash, constants, or status codes)
  → `ci_golden_vector_cross_check`
- **Forbidden:** parity claimed from recomputing the same formula in Solidity
  → `test_GoldenVector_HardcodedRustParity`
- **Closed on merged Rust evidence (re-audited 2026-12-26):** the exact
  blocker recorded here is now satisfied on consumer `main` branches, not
  by rewording. sweeproute-core pins
  `INIT_CODE_HASH 0x546f5b5c…493f2` once
  (`crates/sweeproute-core/src/constants.rs`, golden tests
  `core7_deposit_address_under_final_contracts_hash_pin` and
  `core2_salt_and_calldata_agree_node_cloud_contracts`); sweeproute-cloud
  `main` `8db8311` asserts the same salt, deposit address
  `0xd236E1DC…909E` and exact `sweepMany` calldata in
  `golden_vector_matches_solidity_byte_for_byte` with CI green, and
  sweeproute-node `main` asserts the same pin, salt and deposit address in
  `alloy_create2_golden_vector_identical` /
  `golden_vector_matches_solidity_byte_for_byte` (CI green at `375a201`,
  the last completed main run at re-audit). Reentrancy `C11.I1`/`C11.I2`
  (PR #38) and golden hardening `C11.E2`–`C11.E4` (PR #44) are merged.
  Any future hash move reopens this clause until both Rust consumers
  re-pin and pass again.

### C12. Quality gate & Solidity/Rust ratchet (honest scope, supersedes PR #21 draft)
- **Ensures:** `C12.E1`: CI executes `quality_gate.py --self-test`, the gate's contract unit tests, and `quality_gate.py --base-ref origin/main` on every PR; the Python gate is the sole enforcement and it enforces the frozen Solidity file-line caps, the production `unsafe`/`unwrap`/`expect`/`panic`/`todo` counts and the duplicate 10-line window count against `quality-baseline.json`, and the presence of the root config files; when any `Cargo.toml` exists anywhere in the repo (recursive search), the same Python gate fails closed unless that crate ships a `Cargo.lock`, declares an MSRV `rust-version`, and sets the `unsafe_code = "forbid"` lint; no cargo toolchain runs in CI — `rustfmt`, `clippy`, `cargo-deny`, `cargo-audit` and `cargo test` are not executed by any step, and the root `rustfmt.toml`/`clippy.toml`/`deny.toml`/`rust-toolchain.toml` stay in place (the gate fails if any is deleted) so they govern any future Rust crate, but CI does not apply their contents today → `ci_rust_quality_gate`
- **Forbidden:** `C12.E2`: growing Solidity monoliths beyond frozen line caps, or adding production Rust `unsafe`/`unwrap`/`expect`/`panic!`/`todo!`, oversized modules, or duplicate 10-line windows beyond baseline (verified by self-test, including production code after `#[cfg(test)]`) → `ci_rust_quality_gate`
- **Invariants:** `C12.I1`: quality baseline counts and file-line caps are diffed against `origin/main` in CI and may only ratchet down; raising or removing any cap/count fails CI with no marker or commit-message exception in the gate code — an owner-approved rebaseline must change this clause and the gate in the same reviewed PR, never silently raise `quality-baseline.json`. Root `rustfmt.toml`/`clippy.toml`/`deny.toml`/`rust-toolchain.toml` must exist (the gate fails if any is deleted) and are kept so they govern any nested crate the moment Rust tooling runs against it (rustfmt parent search, `CLIPPY_CONF_DIR`, `cargo deny --config`), but no CI step executes that tooling today, so their contents are not CI-enforced. Rebaseline record (owner-approved, clause and gate changed together in one reviewed PR, as this clause requires): on 2027-01-02 owner Sohail chose option (b) in the Finance chat (2027-01-02 16:10 Asia/Dubai) — "Add the clause fix to PR 56 before it merges." — and PR #56, which removed the dead Rust deny/audit loop that iterated over zero `Cargo.toml` files, carries the matching C12.E1 rewrite; issue #57 closes with that PR → `ci_rust_quality_gate`
- **Failure/Rollback:** `C12.F1`: a quality-gate failure blocks merge; fix code or split modules, never weaken the gate to fit the change → `ci_rust_quality_gate`

### C13. Secrets standard: vault only, scan gate (STD secrets, core CORE-11)
- **Path:** `docs/SECRETS.md` (verbatim in all four repos), `.gitleaks.toml`, `.github/workflows/ci.yml`
- **Ensures:** `C13.E1`: every secret value lives only in a platform vault (GitHub Actions secrets / GitHub Environments for deploy, Cloudflare secrets for the Worker, operator secret manager for a self-hosted node); no secret value appears in code, config, docs, tests, prompts, or logs, `.env.example`/`wrangler.toml` carry placeholders only, missing secrets fail closed, and errors/logs name the reference only, never the value (full text `docs/SECRETS.md`) → `ci_secret_scan_gitleaks`
- **Ensures:** `C13.E2`: CI step `ci_secret_scan_gitleaks` runs pinned, checksum-verified gitleaks v8.30.1 over full history and the working tree with `--redact=100` and fails on any finding; the identical `.gitleaks.toml` allowlist holds only the documented false positives in `docs/SECRETS.md`, matched by narrow line shape, never a whole path → `ci_secret_scan_gitleaks`
- **Forbidden:** `C13.E3`: disabling GitHub secret scanning or push protection, weakening the scan gate, or adding an undocumented allowlist entry; a secret that ever touches the repo or a log is rotated/revoked first and only then removed, reported redacted by location and type only → `ci_secret_scan_gitleaks`
- **Failure/Rollback:** `C13.F1`: a scan finding blocks merge; rotate the exposed value, remove it, and never weaken the gate or allowlist to make the finding pass → `ci_secret_scan_gitleaks`

## Factory Amendment 2026-12-25 (Sohail) — binding on Muse and Antigravity

- This file and every user story in this repository are contractually
  binding on both builders, Muse and Antigravity. Neither may weaken a
  clause, a checker, or a gate to make work pass, including by omission.
- Factory lanes: synchronous line (`lane:sync`) carries ready work in merge
  order; asynchronous line (`lane:async`) carries blockers and never stops
  the synchronous line; a synchronous blocker that cannot be fixed moves to
  dead letter (`lane:dead-letter`); a remediation agent
  (`lane:remediation`, including Antigravity via
  `antigravity-remediation`) repairs it; if remediation cannot fix it, the
  code is discarded, feedback is recorded on the issue, and the user story
  is rebuilt fresh.
- Every story: contract clause first, failing production-path test second,
  fix third, one pull request per issue, independent re-audit before merge,
  testnet only, no open-marker removal without proof at the exact head.
- Gates are machine-enforced in CI (formatting, Clippy, cargo deny/audit,
  quality ratchet, contract checker). A red gate blocks Done; claimed fixed
  is not fixed.

## Cross-Repo Standard STD-1..STD-10 (Sohail, 2026-12-26) — binding

Full text: `docs/STANDARD.md`, adopted verbatim in contracts, core,
node, and cloud. This repo is the source of truth for constants and
golden values (STD-2); core mirrors them once; node/cloud consume the
same pinned core revision and never re-declare them. Non-adoption by
another repo is stated as non-conforming, never claimed as parity.

- `STD-1` same pinned core revision in node and cloud, adapters hold no
  money/security rules → `ci_golden_vector_cross_check`
- `STD-2` single constants/golden source contracts to core to consumers,
  stale hash pin forbidden → `ci_golden_vector_cross_check`, `test_GoldenVector_CrossRepoParity`
- `STD-3` golden salt, deposit, and 388-byte calldata exact and
  machine-checked → `ci_golden_vector_cross_check`, `test_GoldenVector_HardcodedRustParity`
- `STD-4` ceiling fee rounding, never-seize, one state vocabulary,
  Solidity wins → `testFuzz_QuoteSplit_InvariantAndNeverSeizes`, `test_SmallPaymentsNeverSeized`
- `STD-5` native-library parity matrix, WASM checks in core/cloud,
  node container waiver stated → `ci_rust_quality_gate`
- `STD-6` one vocabulary merchant/invoice/operator, legacy words mapped,
  stored wire strings unchanged → `ci_verify_contract_clauses`
- `STD-7` duplication gate ratchets to zero, baselines never raised
  silently → `ci_rust_quality_gate`
- `STD-8` STD text byte-identical in all four repos, clause IDs cited
  with their repo, verifier parses STD clauses → `ci_verify_contract_clauses`
- `STD-9` aligned quality gates, pinned toolchains, red gate blocks
  merge, conditional approval only on green exact head → `ci_fresh_clone_forge_test`, `ci_rust_quality_gate`
- `STD-10` rev-bump procedure contracts to core to node/cloud, one PR
  per side, same rev, independent review before merge → `ci_verify_contract_clauses`

### C14. Verifier gate split: PR gate green-able, Done gate red while OPEN (Sohail, 2026-12-26)
- **Ensures:** `C14.E1`: the required PR check runs the verifier in PR-gate mode, which reports OPEN clauses without failing on them, so a pull request can go green while clauses remain open; clause weakening (deletion or rename, dropped proof refs, normative text shrink), orphan clauses (unmapped or missing/trivial proof) and regressions (a closed clause or section reopening) still fail the PR gate against the PR base; same-size semantic rewording is not machine-proven and remains independent-review territory, never claimed as verifier proof
  → `ci_verify_contract_clauses`
- **Ensures:** `C14.E2`: a separate Done-gate workflow runs the verifier in done-gate mode on pushes to main, on a daily schedule and on manual dispatch, never on pull requests and never as a required merge check; it is red while any OPEN clause remains and green only when no OPEN clause remains, so Done and issue closure stay blocked without blocking merges
  → `ci_verify_contract_clauses`
- **Ensures:** `C14.E3`: the verifier self-test fixtures prove the split at the exact head: PR gate passes with an OPEN clause present, Done gate fails with an OPEN clause present, and weakening, regression and orphan fixtures fail; the verifier also fails if the PR workflow stops running PR-gate mode or the Done-gate workflow is deleted, weakened or given a pull-request trigger
  → `ci_verify_contract_clauses`
- **Failure/Rollback:** `C14.F1`: weakening either gate, deleting the Done-gate workflow, or removing an OPEN marker without proof at the exact head to make a check pass is a contract failure; restore the gate and the marker, and only an explicit owner-approved removal or weakening marker naming the clause exempts it
  → `ci_verify_contract_clauses`

### C15. Underpaid & dust deposit recovery (issue #5)
- **Path:** `recoverUnderpaid` (`src/SweepFactory.sol`)
- **Requires:**
  - `C15.R1`: Only the salt-committed `terms.recipient` may call `recoverUnderpaid(terms)` (unauthorized caller reverts `OnlyRecipient`), and `terms` must satisfy `validateTerms` → `test_UnderpaidRecoveryOnlyRecipientAndNoRedirect`
  - `C15.R2`: Recovery is permitted only when the forwarder holds a non-zero `pinnedToken` balance that cannot be swept normally (`balance < terms.minGrossAmount` or `!quoteSplit(...).sweepable`); zero balance reverts `EmptyBalance`, and a sweepable deposit (`balance >= terms.minGrossAmount && q.sweepable`) reverts `DepositSweepable` → `test_UnderpaidRecoveryZeroBalanceReverts`, `test_UnderpaidRecoveryBlockedWhenSweepable`
- **Ensures:**
  - `C15.E1`: A deposit below `minGrossAmount` (underpaid) cannot be swept normally (`BelowMinGross`), and recipient-only `recoverUnderpaid(terms)` settles it with `minGrossAmount` waived but the exact committed platform/operator split charged (fee evasion by underpaying is forbidden), net to `terms.recipient`, leaving zero balance in the forwarder → `test_UnderpaidBelowMinGrossRecoveredWithFees`
  - `C15.E2`: A dust deposit whose total fees meet or exceed the balance (`!q.sweepable`) cannot be swept normally (`InsufficientForFees`), and `recoverUnderpaid(terms)` recovers every smallest unit (100%, fees waived only because fees would seize the whole balance; waiver is bounded below the total fee) straight to `terms.recipient` → `test_DustDepositRecoveredInFull`
  - `C15.E3`: If an underpaid deposit is topped up to at least `minGrossAmount` (and sweepable) before recovery, normal `sweep()` succeeds and charges the flat fee once → `test_UnderpaidTopUpThenNormalSweepPaysFlatFeeOnce`
  - `C15.E4`: Repeated `recoverUnderpaid(terms)` after a full recovery cannot double-pay and reverts cleanly with `EmptyBalance` → `test_RepeatedUnderpaidRecoveryRevertsEmpty`
- **Invariants:**
  - `C15.I1`: Recovery always routes to the salt-committed `terms.recipient` via `_settleShare` (falling back to `pendingEscrow[terms.recipient]` if issuer-blacklisted); hijacked terms derive a different empty forwarder and cannot redirect funds → `test_UnderpaidRecoveryOnlyRecipientAndNoRedirect`
- **Forbidden Outcomes:**
  - No underpaid or dust `pinnedToken` deposit is locked forever in a `DepositForwarder`, and no attacker can redirect recovered funds or trigger fee-free recovery on a normally sweepable deposit → `test_UnderpaidBelowMinGrossRecoveredWithFees`, `test_DustDepositRecoveredInFull`, `test_UnderpaidRecoveryBlockedWhenSweepable`, `test_UnderpaidRecoveryOnlyRecipientAndNoRedirect`
- **Failure / Rollback:** `C15.F1`: Calling `recoverUnderpaid` with wrong caller, zero balance, sweepable balance, or tampered terms reverts with zero state mutation and leaves forwarder funds intact → `test_UnderpaidRecoveryOnlyRecipientAndNoRedirect`, `test_UnderpaidRecoveryZeroBalanceReverts`, `test_UnderpaidRecoveryBlockedWhenSweepable`
### C16. Vendored dependency pinning & licence inventory (Issue #17)
- **Ensures:** `C16.E1`: all Solidity dependencies in `lib/`, `remappings.txt`, and `foundry.toml` (including `solc_version` and any `[dependencies]`) are pinned (vendored in git or exact commit/version, never floating `*`, `^`, `~`, `latest`, `main`, or `master`)
  → `ci_dependency_pin_and_licence_audit`
- **Ensures:** `C16.E2`: `docs/LICENCES.md` inventories every dependency in `lib/` and `remappings.txt` with its exact version/rev, licence, and source
  → `ci_dependency_pin_and_licence_audit`
- **Failure/Rollback:** `C16.F1`: an unpinned or floating dependency, an unmapped `lib/` directory, a missing `LICENSE*` file, or a missing `docs/LICENCES.md` entry fails the CI probe and self-test fixtures
  → `ci_dependency_pin_and_licence_audit`

### C17. Modular registry and golden-vector completeness (Sohail, 2026-12-27)
- **Path:** `golden-vectors.json`, `scripts/check_golden_vectors.py`, `docs/MODULES.md`
- **Ensures:** `C17.E1`: the golden-vector checker validates every section of `golden-vectors.json`, including the chain and token registry and the fee vectors, so a stale or null token pin and a drifted fee result fail the build instead of passing unchecked → `ci_golden_vector_cross_check`
- **Ensures:** `C17.E2`: the chain registry lists exactly Base 8453, Base Sepolia 84532, BNB Smart Chain 56 and BNB Smart Chain Testnet 97, each with a non-null token address and its pinned decimals, and the chain 97 token pin matches the sweeproute-core CORE-7 registry while the chain 97 factory stays unset until deployment is proven, so pinning the token enables no invoice by itself → `ci_golden_vector_cross_check`
- **Ensures:** `C17.E3`: `docs/MODULES.md` inventories every production module in this repository with its clause, its dependencies and its defect traceability, and states plainly that deployed contracts are immutable and therefore have no runtime feature flag, because modularity on chain means separate contracts and a new deployment, never a switch that enables absent code → `ci_golden_vector_cross_check`
- **Failure/Rollback:** `C17.F1`: a golden-vector section that the checker does not validate, a null or malformed token pin, or a fee vector that disagrees with the ceiling fee mathematics is a contract failure; restore the checker coverage and the pinned value, and never weaken this clause to make a stale value pass → `ci_golden_vector_cross_check`

### C18. Gas budget, fuzz floor, and Done-claim honesty (Sohail, 2026-12-27)
- **Ensures:** `C18.E1`: a committed `.gas-snapshot` records the exact gas of the deterministic sweep and batch-sweep tests under the pinned Foundry and solc versions, and continuous integration regenerates that snapshot and fails on any difference, so a gas regression cannot pass silently under the loose per-item ceiling in `C4.I2` and the relayer has a committed batch budget to plan against
  → `ci_gas_snapshot_budget`, `test_SweepMany_GasMeasuredAndCapped`
- **Ensures:** `C18.E2`: the fuzz run count in `foundry.toml` is at least 2048 runs for every fuzz test, and continuous integration fails if that floor is lowered, so fee-rounding and never-seize proof strength cannot quietly shrink back to 256 runs
  → `ci_fuzz_runs_floor`, `testFuzz_QuoteSplit_InvariantAndNeverSeizes`
- **Ensures:** `C18.E3`: the Done gate prints the open issue count and the open P0 issue count and fails while any P0 issue remains open, so a green Done claim can never again sit beside an open P0 or audit gate and mainnet stays blocked until those issues close with proof
  → `ci_verify_contract_clauses`
- **Failure/Rollback:** `C18.F1`: deleting the gas snapshot, lowering the fuzz floor, or removing the open-P0 Done check to make a gate pass is a contract failure; restore the snapshot, the floor, and the check, and update the snapshot only in a reviewed pull request that states the measured gas change and its cause
  → `ci_gas_snapshot_budget`, `ci_fuzz_runs_floor`

### C19. Contract wallet: one wallet per party, bound by the same published rules (Sohail, 2026-12-29)
- **Path:** `WalletFactory` (`src/WalletFactory.sol`), `PartyWallet` (`src/PartyWallet.sol`)
- **Requires:**
  - `C19.R1`: `createWallet` refuses a zero owner key, recovery key, fee poster, or fee factory, refuses `hardCap == 0` or `sweepCap > hardCap`, and refuses a second wallet for a `partyId` that already has one → `test_FactoryRefusesSecondWalletForParty`, `test_FactoryRejectsZeroKeysAndBadCaps`
  - `C19.R2`: A fee claim may be posted only by the wallet's immutable `feePoster`, and each `claimId` may be posted exactly once → `test_FeeClaimReplayAndPosterGuards`
- **Ensures:**
  - `C19.E1`: The wallet address for a party commits only `partyId` and the owner key in its CREATE2 salt and carries no chain-specific constructor value, so the identical deployment on the Base shape (chain id 8453) and the BSC shape (chain id 56) issues the identical wallet address → `test_WalletAddressOnBaseShape`, `test_WalletAddressOnBscShape`
  - `C19.E2`: The wallet is the party's single settlement destination: it receives token settlements and native coin, holds the stablecoin fee balance and the native gas float in the same wallet, and the owner key can pay vendors and move native coin from it → `test_WalletReceivesSettlementAndPaysVendor`
  - `C19.E3`: Every fee claim, whether it settles a crypto payment or a confirmed fiat payment, is priced by the existing `SweepFactory.quoteSplit` of the chain's deposit factory (USD 1.00 flat plus 1.00% platform fee and the operator tier, caps enforced there), and `PartyWallet` contains no second fee implementation; the quoted platform and operator amounts are exactly what accrues → `test_FeeClaimMatchesSweepFactoryQuote`
  - `C19.E4`: Accrued fees are a first charge on the fee-token balance: the transferable balance is the held balance minus total accrued fees, and accrued amounts are recorded per claim id at posting time → `test_FeeClaimMatchesSweepFactoryQuote`, `test_PlatformSweepAtCapAndOperatorCollect`
  - `C19.E5`: Once the accrued platform share reaches the wallet's immutable `sweepCap`, anyone may sweep it to the immutable platform collector; below the cap only the owner key or the fee poster may settle early, and the accrued operator share is collectable only to the immutable operator payee → `test_PlatformSweepAtCapAndOperatorCollect`, `test_BelowCapSweepNeedsOwnerOrPoster`
  - `C19.E6`: The owner key can rotate control to a fresh address at any time (key export), and the recovery key named at creation can rotate a lost owner key; no other caller can rotate → `test_OwnerRotationAndRecovery`
- **Invariants:**
  - `C19.I1`: While total accrued fees exceed the wallet's immutable `hardCap`, every outgoing token or native transfer reverts, and fee settlement (platform sweep and operator collection) is never blocked by the pause, so settling always clears it → `test_HardCapPausesOutgoingUntilSettled`
  - `C19.I2`: No key other than the wallet's own owner key can transfer funds out, and the factory holds no funds and cannot move wallet funds or change an issued wallet's rules after creation → `test_StrangerCannotTransfer`, `ci_static_no_admin_or_oracle`
- **Forbidden Outcomes:**
  - A fee claim can never be charged twice for the same invoice, raised above the deposit factory's caps, redirected to a different collector or payee, or used to block settlement while blocking nothing else → `test_FeeClaimReplayAndPosterGuards`, `test_PlatformSweepAtCapAndOperatorCollect`, `test_HardCapPausesOutgoingUntilSettled`
- **Failure / Rollback:** `C19.F1`: A claim from a stranger, a replayed claim id, a below-cap sweep by a stranger, an over-cap transfer during the pause, or a rotation by a stranger reverts with zero state mutation → `test_FeeClaimReplayAndPosterGuards`, `test_BelowCapSweepNeedsOwnerOrPoster`, `test_HardCapPausesOutgoingUntilSettled`, `test_OwnerRotationAndRecovery`

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Create2} from "@openzeppelin/contracts/utils/Create2.sol";
import {DepositForwarder} from "./DepositForwarder.sol";

/// @title SweepFactory
/// @notice Fully immutable, zero-admin, non-custodial CREATE2 factory for v1 stablecoins
///         (Base USDC 6-dec and BSC Binance-Peg USDT 18-dec).
/// @dev Security invariants (addressing Issue #1 audit findings):
///      1. Zero admin / zero signer / zero oracle: `platformFeeCollector`, `pinnedToken`, and
///         `pinnedDecimals` are immutable constructor values. No post-deploy owner can confiscate
///         funds, register arbitrary tokens, or swap price feeds.
///      2. Committed salt terms: `salt` binds `chainId`, `factory`, `recipient`, `operatorCollector`,
///         `orderId`, `token`, `expectedDecimals`, `flatFeeUsdMicros`, `platformFeeBps`,
///         `operatorFeeBps`, and `minGrossAmount`. Neither a sweeper, backend, nor relayer can
///         redirect funds or zero out the operator's fee.
///      3. Never seizes small payments: sweeping strictly requires `grossAmount >= minGrossAmount`
///         AND `netAmount > 0` after all fees. Partial or dust payments stay untouched for top-up.
///      4. Fault-isolated `sweepMany()` capped at `MAX_BATCH_SIZE = 50`.
///      5. Wrong-token & accidental native coin rescue sends 100% straight to `terms.recipient`;
///         rescuing `pinnedToken` is forbidden so splits cannot be bypassed.
///      6. Mutable `decimals()` check + recipient balance-delta accounting prevents overstated
///         `Swept.netAmount` on fee-on-transfer tokens.
contract SweepFactory is ReentrancyGuard {
    using SafeERC20 for IERC20;

    // -------------------------------------------------------------------------
    // Constants & Immutables
    // -------------------------------------------------------------------------

    uint256 public constant BPS_DENOMINATOR = 10_000;
    uint256 public constant USD_MICROS_SCALE = 1_000_000; // $1.00 = 1_000_000

    uint32 public constant MAX_PLATFORM_FLAT_USD_MICROS = 1_000_000; // $1.00 cap
    uint16 public constant MAX_PLATFORM_FEE_BPS = 100;               // 1.00% cap
    uint16 public constant MAX_OPERATOR_FEE_BPS = 1_500;             // 15.00% cap
    uint8 public constant MAX_TOKEN_DECIMALS = 36;
    uint256 public constant MAX_BATCH_SIZE = 50;

    bytes32 public constant INIT_CODE_HASH = keccak256(type(DepositForwarder).creationCode);

    uint8 public constant STATUS_SWEPT = 0;
    uint8 public constant STATUS_EMPTY = 1;
    uint8 public constant STATUS_BELOW_MIN_GROSS = 2;
    uint8 public constant STATUS_INSUFFICIENT_FOR_FEES = 3;
    uint8 public constant STATUS_BELOW_MIN_NET = 4;
    uint8 public constant STATUS_FAILED = 5;

    /// @notice Immutable protocol fee recipient.
    address public immutable platformFeeCollector;

    /// @notice Immutable pinned v1 stablecoin (Base USDC or BSC Binance-Peg USDT).
    address public immutable pinnedToken;

    /// @notice Immutable expected decimals for `pinnedToken` (6 on Base, 18 on BSC).
    uint8 public immutable pinnedDecimals;

    /// @notice Immutable unit scaling factor `10 ** pinnedDecimals`.
    uint256 public immutable tokenScale;

    /// @notice Pull-escrow balances for fee collectors whose direct transfer was blocked (e.g. issuer blacklist).
    ///         Only the beneficiary address itself can claim these funds to an alternate address.
    mapping(address => uint256) public pendingEscrow;

    // -------------------------------------------------------------------------
    // Types
    // -------------------------------------------------------------------------

    /// @notice Complete immutable routing and fee commitment hashed into CREATE2 salt.
    struct DepositTerms {
        address recipient;         // Merchant cold wallet (non-zero)
        address operatorCollector; // Operator wallet (or address(0) for direct Merchant mode)
        bytes32 orderId;           // Unique order/invoice identifier
        address token;             // Must match immutable `pinnedToken`
        uint8 expectedDecimals;    // Must match immutable `pinnedDecimals`
        uint32 flatFeeUsdMicros;   // [0, 1_000_000] ($0.00 - $1.00)
        uint16 platformFeeBps;     // [0, 100] (0.00% - 1.00%)
        uint16 operatorFeeBps;     // [0, 1_500] (0.00% - 15.00%; 0 if operatorCollector == 0)
        uint256 minGrossAmount;    // Minimum deposit required before sweeping (prevents double flat fee)
    }

    struct SweepItem {
        DepositTerms terms;
        uint256 minNetAmount;      // Optional extra caller floor on top of `netAmount > 0`
    }

    struct SweepResult {
        address forwarder;
        uint256 grossAmount;
        uint256 platformFee;
        uint256 operatorFee;
        uint256 netAmount;
        uint8 status;
    }

    struct Quote {
        uint256 grossAmount;
        uint256 platformFlatFee;
        uint256 platformBpsFee;
        uint256 platformFee;
        uint256 operatorFee;
        uint256 netAmount;
        bool sweepable;
    }

    // -------------------------------------------------------------------------
    // Events
    // -------------------------------------------------------------------------

    event ForwarderDeployed(
        address indexed forwarder,
        address indexed recipient,
        address indexed operatorCollector,
        bytes32 orderId,
        bytes32 salt
    );

    event Swept(
        address indexed forwarder,
        address indexed recipient,
        address indexed operatorCollector,
        bytes32 orderId,
        address token,
        uint256 grossAmount,
        uint256 platformFee,
        uint256 operatorFee,
        uint256 netAmount
    );

    event SweepSkipped(
        address indexed forwarder,
        address indexed recipient,
        bytes32 indexed orderId,
        uint256 grossAmount,
        uint8 status
    );

    event SweepFailed(
        address indexed forwarder,
        address indexed recipient,
        bytes32 indexed orderId,
        bytes reason
    );

    event BatchSweepCompleted(
        uint256 totalItems,
        uint256 sweptCount,
        uint256 emptyCount,
        uint256 skippedCount,
        uint256 failedCount
    );

    event WrongTokenRescued(
        address indexed forwarder,
        address indexed recipient,
        address indexed wrongToken,
        uint256 amount
    );

    event NativeRescued(
        address indexed forwarder,
        address indexed recipient,
        uint256 amount
    );

    event UnderpaidRecovered(
        address indexed forwarder,
        address indexed recipient,
        uint256 amount
    );

    event FeeTransferDeferred(
        address indexed forwarder,
        address indexed beneficiary,
        uint256 amount
    );

    event RecipientTransferDeferred(
        address indexed forwarder,
        address indexed recipient,
        uint256 amount
    );

    event EscrowClaimed(
        address indexed beneficiary,
        address indexed to,
        uint256 amount
    );

    // -------------------------------------------------------------------------
    // Errors
    // -------------------------------------------------------------------------

    error ZeroAddress();
    error OnlySelf();
    error EmptyBatch();
    error BatchTooLarge(uint256 size, uint256 maxSize);
    error InvalidToken(address provided, address expected);
    error InvalidDecimals(uint8 provided, uint8 expected);
    error FlatFeeExceedsCap(uint32 provided, uint32 maxCap);
    error PlatformBpsExceedsCap(uint16 provided, uint16 maxCap);
    error OperatorBpsExceedsCap(uint16 provided, uint16 maxCap);
    error OperatorFeeWithoutCollector();
    error ZeroFeeTerms();
    error ZeroOperatorFee();
    error MinGrossRequired();
    error EmptyBalance(address forwarder);
    error BelowMinGross(uint256 grossAmount, uint256 minGrossAmount);
    error InsufficientForFees(uint256 grossAmount, uint256 totalFees);
    error BelowMinNet(uint256 netAmount, uint256 minNetAmount);
    error InsufficientNetArrival(uint256 arrivedNet);
    error CannotRescuePinnedToken();
    error TokenDecimalsChanged(uint8 current, uint8 expected);
    error NoPendingEscrow();
    error EscrowPullFailed();
    error InvalidPayee();
    error OnlyRecipient();
    error DepositSweepable();

    // -------------------------------------------------------------------------
    // Constructor (Zero Admin Keys)
    // -------------------------------------------------------------------------

    constructor(
        address platformFeeCollector_,
        address pinnedToken_,
        uint8 pinnedDecimals_
    ) {
        if (platformFeeCollector_ == address(0) || pinnedToken_ == address(0)) revert ZeroAddress();
        if (platformFeeCollector_ == address(this)) revert InvalidPayee();
        if (pinnedDecimals_ > MAX_TOKEN_DECIMALS) revert InvalidDecimals(pinnedDecimals_, MAX_TOKEN_DECIMALS);
        uint8 actualDecimals = IERC20Metadata(pinnedToken_).decimals();
        if (actualDecimals != pinnedDecimals_) revert InvalidDecimals(actualDecimals, pinnedDecimals_);

        platformFeeCollector = platformFeeCollector_;
        pinnedToken = pinnedToken_;
        pinnedDecimals = pinnedDecimals_;
        tokenScale = 10 ** uint256(pinnedDecimals_);
    }

    // -------------------------------------------------------------------------
    // Validation & CREATE2 Address Derivation
    // -------------------------------------------------------------------------

    function validateTerms(DepositTerms calldata terms) public view {
        _requireValidRecipient(terms.recipient);
        if (terms.operatorCollector == address(this)) revert InvalidPayee();
        if (terms.token != pinnedToken) revert InvalidToken(terms.token, pinnedToken);
        if (terms.expectedDecimals != pinnedDecimals) revert InvalidDecimals(terms.expectedDecimals, pinnedDecimals);
        if (terms.flatFeeUsdMicros > MAX_PLATFORM_FLAT_USD_MICROS) {
            revert FlatFeeExceedsCap(terms.flatFeeUsdMicros, MAX_PLATFORM_FLAT_USD_MICROS);
        }
        if (terms.platformFeeBps > MAX_PLATFORM_FEE_BPS) {
            revert PlatformBpsExceedsCap(terms.platformFeeBps, MAX_PLATFORM_FEE_BPS);
        }
        if (terms.operatorFeeBps > MAX_OPERATOR_FEE_BPS) {
            revert OperatorBpsExceedsCap(terms.operatorFeeBps, MAX_OPERATOR_FEE_BPS);
        }
        if (terms.operatorCollector == address(0) && terms.operatorFeeBps != 0) {
            revert OperatorFeeWithoutCollector();
        }
        if (terms.operatorCollector != address(0) && terms.operatorFeeBps == 0) revert ZeroOperatorFee();
        if (terms.flatFeeUsdMicros == 0 && terms.platformFeeBps == 0) revert ZeroFeeTerms();
        if (terms.minGrossAmount == 0) revert MinGrossRequired();
    }

    /// @notice Computes the domain-separated CREATE2 salt committing every routing & fee term.
    function deriveSalt(DepositTerms calldata terms) public view returns (bytes32) {
        return keccak256(
            abi.encode(
                block.chainid,
                address(this),
                terms.recipient,
                terms.operatorCollector,
                terms.orderId,
                terms.token,
                terms.expectedDecimals,
                terms.flatFeeUsdMicros,
                terms.platformFeeBps,
                terms.operatorFeeBps,
                terms.minGrossAmount
            )
        );
    }

    function computeAddress(DepositTerms calldata terms) public view returns (address) {
        validateTerms(terms);
        return Create2.computeAddress(deriveSalt(terms), INIT_CODE_HASH, address(this));
    }

    function getDepositInfo(
        DepositTerms calldata terms
    ) external view returns (address predicted, bool deployed) {
        predicted = computeAddress(terms);
        deployed = predicted.code.length > 0;
    }

    // -------------------------------------------------------------------------
    // Dynamic-Decimal Two-Tier Fee Math (Never Seizes Merchant Funds)
    // -------------------------------------------------------------------------

    function computeFlatFee(uint32 flatFeeUsdMicros) public view returns (uint256) {
        if (flatFeeUsdMicros > MAX_PLATFORM_FLAT_USD_MICROS) {
            revert FlatFeeExceedsCap(flatFeeUsdMicros, MAX_PLATFORM_FLAT_USD_MICROS);
        }
        if (flatFeeUsdMicros == 0) return 0;
        // C7.E2 (issue #3): round up so a non-zero flat fee is never zeroed
        // by token decimals below the USD-micros scale; the agreed minimum
        // is 1 smallest token unit. Exact whenever the division is exact
        // (always for 6- and 18-decimal v1 tokens).
        uint256 scaled = uint256(flatFeeUsdMicros) * tokenScale;
        return scaled / USD_MICROS_SCALE + (scaled % USD_MICROS_SCALE == 0 ? 0 : 1);
    }

    /// @notice Basis-point fee rounded up to the 1-unit minimum (C7.E2):
    ///         a non-zero bps charge on a non-zero amount never rounds to 0.
    function _ceilBpsFee(uint256 amount, uint16 feeBps) private pure returns (uint256) {
        if (amount == 0 || feeBps == 0) return 0;
        uint256 product = amount * feeBps;
        return product / BPS_DENOMINATOR + (product % BPS_DENOMINATOR == 0 ? 0 : 1);
    }

    function quoteSplit(
        uint256 amount,
        uint32 flatFeeUsdMicros,
        uint16 platformFeeBps,
        address operatorCollector,
        uint16 operatorFeeBps
    ) public view returns (Quote memory q) {
        if (flatFeeUsdMicros > MAX_PLATFORM_FLAT_USD_MICROS) {
            revert FlatFeeExceedsCap(flatFeeUsdMicros, MAX_PLATFORM_FLAT_USD_MICROS);
        }
        if (platformFeeBps > MAX_PLATFORM_FEE_BPS) {
            revert PlatformBpsExceedsCap(platformFeeBps, MAX_PLATFORM_FEE_BPS);
        }
        if (operatorFeeBps > MAX_OPERATOR_FEE_BPS) {
            revert OperatorBpsExceedsCap(operatorFeeBps, MAX_OPERATOR_FEE_BPS);
        }
        if (operatorCollector == address(0) && operatorFeeBps != 0) {
            revert OperatorFeeWithoutCollector();
        }

        q.grossAmount = amount;
        q.platformFlatFee = computeFlatFee(flatFeeUsdMicros);
        q.platformBpsFee = _ceilBpsFee(amount, platformFeeBps);
        q.platformFee = q.platformFlatFee + q.platformBpsFee;
        q.operatorFee = _ceilBpsFee(amount, operatorFeeBps);

        uint256 totalFees = q.platformFee + q.operatorFee;
        // C7.E2 (issue #3): zero-fee terms are refused, never quoted as a
        // successful zero-fee split (validateTerms also reverts on sweep).
        bool zeroFeeTerms = (flatFeeUsdMicros == 0 && platformFeeBps == 0)
            || (operatorCollector != address(0) && operatorFeeBps == 0);
        // Strict safety rule: NEVER seize 100% of a deposit. Merchant must receive > 0.
        if (amount == 0 || zeroFeeTerms || totalFees >= amount) {
            q.netAmount = 0;
            q.sweepable = false;
        } else {
            q.netAmount = amount - totalFees;
            q.sweepable = true;
        }
    }

    // -------------------------------------------------------------------------
    // Permissionless Sweeping (Single & Batch `sweepMany`)
    // -------------------------------------------------------------------------

    function sweep(SweepItem calldata item) external nonReentrant returns (SweepResult memory res) {
        res = _sweepInternal(item, false);
        if (res.status == STATUS_EMPTY) revert EmptyBalance(res.forwarder);
        if (res.status == STATUS_BELOW_MIN_GROSS) revert BelowMinGross(res.grossAmount, item.terms.minGrossAmount);
        if (res.status == STATUS_INSUFFICIENT_FOR_FEES) {
            revert InsufficientForFees(res.grossAmount, res.platformFee + res.operatorFee);
        }
        if (res.status == STATUS_BELOW_MIN_NET) revert BelowMinNet(res.netAmount, item.minNetAmount);
    }

    function sweepMany(
        SweepItem[] calldata items
    ) external nonReentrant returns (SweepResult[] memory results) {
        uint256 len = items.length;
        if (len == 0) revert EmptyBatch();
        if (len > MAX_BATCH_SIZE) revert BatchTooLarge(len, MAX_BATCH_SIZE);

        results = new SweepResult[](len);
        uint256 sweptCount;
        uint256 emptyCount;
        uint256 skippedCount;
        uint256 failedCount;

        for (uint256 i = 0; i < len; ) {
            SweepItem calldata item = items[i];
            try this._executeSweepIsolated(item) returns (SweepResult memory res) {
                results[i] = res;
                if (res.status == STATUS_SWEPT) {
                    unchecked { ++sweptCount; }
                } else if (res.status == STATUS_EMPTY) {
                    unchecked { ++emptyCount; }
                } else {
                    unchecked { ++skippedCount; }
                }
            } catch (bytes memory reason) {
                address predicted = Create2.computeAddress(
                    deriveSalt(item.terms),
                    INIT_CODE_HASH,
                    address(this)
                );
                results[i] = SweepResult({
                    forwarder: predicted,
                    grossAmount: 0,
                    platformFee: 0,
                    operatorFee: 0,
                    netAmount: 0,
                    status: STATUS_FAILED
                });
                unchecked { ++failedCount; }
                emit SweepFailed(predicted, item.terms.recipient, item.terms.orderId, reason);
            }
            unchecked { ++i; }
        }

        emit BatchSweepCompleted(len, sweptCount, emptyCount, skippedCount, failedCount);
    }

    function _executeSweepIsolated(SweepItem calldata item) external returns (SweepResult memory) {
        if (msg.sender != address(this)) revert OnlySelf();
        return _sweepInternal(item, true);
    }

    function deployForwarder(DepositTerms calldata terms) external returns (address forwarder) {
        validateTerms(terms);
        bytes32 salt = deriveSalt(terms);
        forwarder = _ensureDeployed(salt, terms);
    }

    // -------------------------------------------------------------------------
    // Wrong-Token & Accidental Native Rescue (100% to Merchant Recipient Only)
    // -------------------------------------------------------------------------
    function _requireValidRecipient(address recipient) private view {
        if (recipient == address(0)) revert ZeroAddress();
        if (recipient == address(this)) revert InvalidPayee();
    }

    /// @notice Rescues any ERC-20/BEP-20 OTHER than `pinnedToken` straight to `terms.recipient`.
    function rescueWrongToken(
        DepositTerms calldata terms,
        address wrongToken
    ) external nonReentrant returns (uint256 amount) {
        _requireValidRecipient(terms.recipient);
        if (wrongToken == address(0) || wrongToken == pinnedToken) revert CannotRescuePinnedToken();
        bytes32 salt = deriveSalt(terms);
        address forwarderAddr = Create2.computeAddress(salt, INIT_CODE_HASH, address(this));
        amount = IERC20(wrongToken).balanceOf(forwarderAddr);
        if (amount == 0) revert EmptyBalance(forwarderAddr);

        _ensureDeployed(salt, terms);
        uint256 arrived = DepositForwarder(payable(forwarderAddr)).flushTokenBalance(
            wrongToken,
            terms.recipient
        );
        emit WrongTokenRescued(forwarderAddr, terms.recipient, wrongToken, arrived);
        return arrived;
    }

    /// @notice Rescues accidentally sent native ETH (Base) / BNB (BSC) straight to `terms.recipient`.
    function rescueNative(DepositTerms calldata terms) external nonReentrant returns (uint256 amount) {
        _requireValidRecipient(terms.recipient);
        bytes32 salt = deriveSalt(terms);
        address forwarderAddr = Create2.computeAddress(salt, INIT_CODE_HASH, address(this));
        amount = forwarderAddr.balance;
        if (amount == 0) revert EmptyBalance(forwarderAddr);

        _ensureDeployed(salt, terms);
        DepositForwarder(payable(forwarderAddr)).flushNative(terms.recipient, amount);
        emit NativeRescued(forwarderAddr, terms.recipient, amount);
    }

    function recoverUnderpaid(DepositTerms calldata terms) external nonReentrant returns (uint256 amount) {
        validateTerms(terms);
        bytes32 salt = deriveSalt(terms);
        address forwarderAddr = Create2.computeAddress(salt, INIT_CODE_HASH, address(this));
        amount = IERC20(pinnedToken).balanceOf(forwarderAddr);
        if (amount == 0) revert EmptyBalance(forwarderAddr);
        if (msg.sender != terms.recipient) revert OnlyRecipient();
        Quote memory q = quoteSplit(
            amount, terms.flatFeeUsdMicros, terms.platformFeeBps, terms.operatorCollector, terms.operatorFeeBps
        );
        if (amount >= terms.minGrossAmount && q.sweepable) revert DepositSweepable();
        _ensureDeployed(salt, terms);
        DepositForwarder forwarder = DepositForwarder(payable(forwarderAddr));
        if (q.sweepable) {
            // Below minGross but fees fit: charge the exact committed split
            // (minGross waived) so recovery can never evade platform/operator
            // fees by underpaying. Only true dust (fees >= balance) below
            // takes the fee-free path, bounding any waiver under the fee.
            if (q.platformFee > 0) {
                _settleShare(forwarder, forwarderAddr, platformFeeCollector, q.platformFee, false);
            }
            if (q.operatorFee > 0) {
                _settleShare(forwarder, forwarderAddr, terms.operatorCollector, q.operatorFee, false);
            }
        }
        uint256 remaining = IERC20(pinnedToken).balanceOf(forwarderAddr);
        amount = _settleShare(forwarder, forwarderAddr, terms.recipient, remaining, true);
        emit UnderpaidRecovered(forwarderAddr, terms.recipient, amount);
    }

    // -------------------------------------------------------------------------
    // Internal Sweep Engine
    // -------------------------------------------------------------------------

    function _sweepInternal(
        SweepItem calldata item,
        bool emitSkipped
    ) internal returns (SweepResult memory res) {
        DepositTerms calldata terms = item.terms;
        validateTerms(terms);

        // Guard against mutable/upgradable ERC-20 proxies changing decimals().
        uint8 currentDecimals = IERC20Metadata(pinnedToken).decimals();
        if (currentDecimals != pinnedDecimals) {
            revert TokenDecimalsChanged(currentDecimals, pinnedDecimals);
        }

        bytes32 salt = deriveSalt(terms);
        res.forwarder = Create2.computeAddress(salt, INIT_CODE_HASH, address(this));
        res.grossAmount = IERC20(pinnedToken).balanceOf(res.forwarder);

        if (res.grossAmount == 0) {
            res.status = STATUS_EMPTY;
            if (emitSkipped) {
                emit SweepSkipped(res.forwarder, terms.recipient, terms.orderId, 0, STATUS_EMPTY);
            }
            return res;
        }

        if (terms.minGrossAmount > 0 && res.grossAmount < terms.minGrossAmount) {
            res.status = STATUS_BELOW_MIN_GROSS;
            if (emitSkipped) {
                emit SweepSkipped(
                    res.forwarder,
                    terms.recipient,
                    terms.orderId,
                    res.grossAmount,
                    STATUS_BELOW_MIN_GROSS
                );
            }
            return res;
        }

        Quote memory q = quoteSplit(
            res.grossAmount,
            terms.flatFeeUsdMicros,
            terms.platformFeeBps,
            terms.operatorCollector,
            terms.operatorFeeBps
        );
        res.platformFee = q.platformFee;
        res.operatorFee = q.operatorFee;
        res.netAmount = q.netAmount;

        if (!q.sweepable) {
            res.status = STATUS_INSUFFICIENT_FOR_FEES;
            if (emitSkipped) {
                emit SweepSkipped(
                    res.forwarder,
                    terms.recipient,
                    terms.orderId,
                    res.grossAmount,
                    STATUS_INSUFFICIENT_FOR_FEES
                );
            }
            return res;
        }

        if (item.minNetAmount > 0 && q.netAmount < item.minNetAmount) {
            res.status = STATUS_BELOW_MIN_NET;
            if (emitSkipped) {
                emit SweepSkipped(
                    res.forwarder,
                    terms.recipient,
                    terms.orderId,
                    res.grossAmount,
                    STATUS_BELOW_MIN_NET
                );
            }
            return res;
        }

        _ensureDeployed(salt, terms);

        DepositForwarder forwarder = DepositForwarder(payable(res.forwarder));
        if (res.platformFee > 0) {
            res.platformFee = _settleShare(
                forwarder, res.forwarder, platformFeeCollector, res.platformFee, false
            );
        }
        if (res.operatorFee > 0) {
            res.operatorFee = _settleShare(
                forwarder, res.forwarder, terms.operatorCollector, res.operatorFee, false
            );
        }

        uint256 remainingNet = IERC20(pinnedToken).balanceOf(res.forwarder);
        uint256 arrivedNet = _settleShare(
            forwarder, res.forwarder, terms.recipient, remainingNet, true
        );
        if (item.minNetAmount > 0 && arrivedNet < item.minNetAmount) {
            revert BelowMinNet(arrivedNet, item.minNetAmount);
        }
        res.netAmount = arrivedNet;

        res.status = STATUS_SWEPT;
        emit Swept(
            res.forwarder,
            terms.recipient,
            terms.operatorCollector,
            terms.orderId,
            pinnedToken,
            res.grossAmount,
            res.platformFee,
            res.operatorFee,
            arrivedNet
        );
    }

    /// @notice Transfers `amount` to `payee`, returning exact arrived delta (or escrowing if blocked).
    function _settleShare(
        DepositForwarder forwarder,
        address forwarderAddr,
        address payee,
        uint256 amount,
        bool isRecipient
    ) private returns (uint256 arrived) {
        uint256 beforeBal = IERC20(pinnedToken).balanceOf(payee);
        if (forwarder.tryFlushToken(pinnedToken, payee, amount)) {
            arrived = IERC20(pinnedToken).balanceOf(payee) - beforeBal;
            if (arrived == 0) revert InsufficientNetArrival(0);
            return arrived;
        }
        uint256 beforeEscrow = IERC20(pinnedToken).balanceOf(address(this));
        if (!forwarder.tryFlushToken(pinnedToken, address(this), amount)) {
            revert EscrowPullFailed();
        }
        arrived = IERC20(pinnedToken).balanceOf(address(this)) - beforeEscrow;
        if (arrived == 0) revert InsufficientNetArrival(0);
        pendingEscrow[payee] += arrived;
        if (isRecipient) {
            emit RecipientTransferDeferred(forwarderAddr, payee, arrived);
        } else {
            emit FeeTransferDeferred(forwarderAddr, payee, arrived);
        }
    }

    /// @notice Allows a previously blocked payee to pull their deferred escrow to any alternate address.
    function claimEscrow(address to) external nonReentrant returns (uint256 amount) {
        if (to == address(0)) revert ZeroAddress();
        if (to == address(this)) revert InvalidPayee();
        amount = pendingEscrow[msg.sender];
        if (amount == 0) revert NoPendingEscrow();
        pendingEscrow[msg.sender] = 0;
        IERC20(pinnedToken).safeTransfer(to, amount);
        emit EscrowClaimed(msg.sender, to, amount);
    }

    function _ensureDeployed(
        bytes32 salt,
        DepositTerms calldata terms
    ) private returns (address forwarder) {
        forwarder = Create2.computeAddress(salt, INIT_CODE_HASH, address(this));
        if (forwarder.code.length == 0) {
            address deployed = Create2.deploy(0, salt, type(DepositForwarder).creationCode);
            assert(deployed == forwarder);
            emit ForwarderDeployed(
                deployed,
                terms.recipient,
                terms.operatorCollector,
                terms.orderId,
                salt
            );
        }
    }
}

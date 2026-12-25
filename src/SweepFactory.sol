// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Create2} from "@openzeppelin/contracts/utils/Create2.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";

/// @notice Minimal Chainlink AggregatorV3 USD price feed interface.
interface IAggregatorV3 {
    function decimals() external view returns (uint8);
    function latestRoundData()
        external
        view
        returns (
            uint80 roundId,
            int256 answer,
            uint256 startedAt,
            uint256 updatedAt,
            uint80 answeredInRound
        );
}

/// @notice Immutable, zero-storage deposit forwarder deployed counterfactually via CREATE2.
/// @dev Takes NO constructor arguments so `INIT_CODE_HASH` is identical across Base, BSC, and testnets.
///      Only the immutable `factory` that deployed this forwarder can flush funds.
contract DepositForwarder {
    using SafeERC20 for IERC20;

    address public immutable factory;

    error OnlyFactory();
    error NativeTransferFailed();

    constructor() {
        factory = msg.sender;
    }

    receive() external payable {}

    /// @notice Transfers `amount` of ERC-20 / BEP-20 `token` to `to` using SafeERC20.
    function flushToken(address token, address to, uint256 amount) external {
        if (msg.sender != factory) revert OnlyFactory();
        if (amount == 0) return;
        IERC20(token).safeTransfer(to, amount);
    }

    /// @notice Transfers the entire remaining ERC-20 / BEP-20 balance to `to` (zero dust).
    function flushTokenBalance(address token, address to) external returns (uint256 amount) {
        if (msg.sender != factory) revert OnlyFactory();
        amount = IERC20(token).balanceOf(address(this));
        if (amount == 0) return 0;
        IERC20(token).safeTransfer(to, amount);
    }

    /// @notice Transfers `amount` of native ETH (Base) / BNB (BSC) to `to`.
    function flushNative(address to, uint256 amount) external {
        if (msg.sender != factory) revert OnlyFactory();
        if (amount == 0) return;
        (bool ok, ) = to.call{value: amount}("");
        if (!ok) revert NativeTransferFailed();
    }
}

/// @title SweepFactory
/// @notice Pure non-custodial CREATE2 factory for Base (ERC-20 / ETH) and BNB Smart Chain (BEP-20 / BNB).
/// @dev Security invariants:
///      1. Zero custody keys: deposits land at counterfactual CREATE2 `DepositForwarder` addresses.
///      2. Committed routing: `salt = keccak256(abi.encode(recipient, operatorCollector, orderId))`,
///         so neither the cloud control plane, relayer, nor owner can redirect funds.
///      3. Immutable caps & collector:
///         - `platformFeeCollector` is immutable.
///         - `MAX_PLATFORM_FLAT_USD_MICROS = 1_000_000` ($1.00 USDT/USDC).
///         - `MAX_PLATFORM_FEE_BPS = 100` (1.00%).
///         - `MAX_OPERATOR_FEE_BPS = 1_500` (15.00%).
///      4. Dynamic-decimal flat fee:
///         - Registered USD stablecoin: `(flatFeeUsdMicros * 10**tokenDecimals) / 1e6`
///           (e.g., $1.00 = `1_000_000` on Base 6-dec USDC, `1e18` on BSC 18-dec BEP-20 USDT).
///         - Chainlink USD feed (native ETH/BNB or volatile tokens):
///           `(flatFeeUsdMicros * 10**tokenDecimals * 10**feedDecimals) / (price * 1e6)`.
///         - Unregistered token: `flatFee = 0` (BPS only — never seizes 1.0 full unit of WBTC/WETH).
///      5. Zero-gas cloud overrides via EIP-712 `FeePolicy`, with permissionless fallback to
///         anchored on-chain defaults if no signature is supplied (e.g., all clouds offline).
///      6. Fault-isolated `sweepMany()`: a single empty, below-min, or reverted token never blocks the batch.
contract SweepFactory is ReentrancyGuard, Ownable2Step, EIP712 {
    using ECDSA for bytes32;

    // -------------------------------------------------------------------------
    // Constants & Immutables
    // -------------------------------------------------------------------------

    uint256 public constant BPS_DENOMINATOR = 10_000;
    uint256 public constant USD_MICROS_SCALE = 1_000_000; // $1.00 = 1_000_000

    uint32 public constant MAX_PLATFORM_FLAT_USD_MICROS = 1_000_000; // $1.00 cap
    uint16 public constant MAX_PLATFORM_FEE_BPS = 100;               // 1.00% cap
    uint16 public constant MAX_OPERATOR_FEE_BPS = 1_500;             // 15.00% cap

    uint8 public constant MAX_TOKEN_DECIMALS = 36;
    uint8 public constant MAX_FEED_DECIMALS = 18;
    uint32 public constant MIN_STALENESS = 60;
    uint32 public constant MAX_STALENESS = 86_400;

    bytes32 public constant INIT_CODE_HASH = keccak256(type(DepositForwarder).creationCode);

    bytes32 public constant FEE_POLICY_TYPEHASH = keccak256(
        "FeePolicy(uint256 chainId,address operatorCollector,address recipient,uint32 flatFeeUsdMicros,uint16 platformFeeBps,uint16 operatorFeeBps,uint64 epoch,uint256 validUntil)"
    );

    uint8 public constant STATUS_SWEPT = 0;
    uint8 public constant STATUS_EMPTY = 1;
    uint8 public constant STATUS_BELOW_MIN_NET = 2;
    uint8 public constant STATUS_FAILED = 3;

    /// @notice Immutable protocol fee recipient (cannot be changed after deploy).
    address public immutable platformFeeCollector;

    // -------------------------------------------------------------------------
    // Types
    // -------------------------------------------------------------------------

    struct PriceFeedConfig {
        address feed;
        uint32 maxStaleness;
    }

    /// @notice Optional cloud-signed discount / operator-markup policy.
    /// @dev Leave `signature` empty to fall back permissionlessly to on-chain defaults.
    struct FeePolicy {
        address recipient;         // Exact recipient OR address(0) wildcard for an operator fleet
        uint32 flatFeeUsdMicros;   // [0, 1_000_000] ($0.00 - $1.00)
        uint16 platformFeeBps;     // [0, 100] (0.00% - 1.00%)
        uint16 operatorFeeBps;     // [0, 1_500] (0.00% - 15.00%)
        uint64 epoch;              // Must match policyEpoch[operatorCollector]
        uint256 validUntil;        // Unix timestamp expiration
        bytes signature;           // EIP-712 signature by feePolicySigner (empty = fallback to default)
    }

    struct SweepItem {
        address recipient;         // Committed merchant recipient in CREATE2 salt
        address operatorCollector; // Committed operator collector in CREATE2 salt (or address(0))
        bytes32 orderId;           // Unique order ID in CREATE2 salt
        address token;             // ERC-20 / BEP-20 or address(0) for native ETH/BNB
        uint256 minNetAmount;      // 0 = allow dust sweep, >0 = skip/revert if net < minNetAmount
        FeePolicy policy;          // Optional EIP-712 override (pass empty signature for default)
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
        uint8 tokenDecimals;
        bool dustCapped;
    }

    // -------------------------------------------------------------------------
    // Storage
    // -------------------------------------------------------------------------

    uint32 public defaultPlatformFlatUsdMicros;
    uint16 public defaultPlatformFeeBps;
    address public feePolicySigner;

    mapping(address => bool) public isUsdStablecoin;
    mapping(address => PriceFeedConfig) public priceFeeds;
    mapping(address => uint64) public policyEpoch;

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
        uint256 netAmount,
        uint8 tokenDecimals,
        bool usedSignedPolicy
    );

    event SweepSkipped(
        address indexed forwarder,
        address indexed recipient,
        bytes32 indexed orderId,
        address token,
        uint256 grossAmount,
        uint8 status
    );

    event SweepFailed(
        address indexed forwarder,
        address indexed recipient,
        bytes32 indexed orderId,
        address token,
        bytes reason
    );

    event BatchSweepCompleted(
        uint256 totalItems,
        uint256 sweptCount,
        uint256 emptyCount,
        uint256 skippedCount,
        uint256 failedCount
    );

    event DefaultFeeUpdated(uint32 flatFeeUsdMicros, uint16 platformFeeBps);
    event FeePolicySignerUpdated(address indexed oldSigner, address indexed newSigner);
    event PolicyEpochBumped(address indexed operatorCollector, uint64 newEpoch);
    event UsdStablecoinUpdated(address indexed token, bool enabled);
    event PriceFeedUpdated(address indexed token, address indexed feed, uint32 maxStaleness);

    // -------------------------------------------------------------------------
    // Errors
    // -------------------------------------------------------------------------

    error ZeroAddress();
    error OnlySelf();
    error EmptyBatch();
    error FlatFeeExceedsCap(uint32 provided, uint32 maxCap);
    error PlatformBpsExceedsCap(uint16 provided, uint16 maxCap);
    error OperatorBpsExceedsCap(uint16 provided, uint16 maxCap);
    error DecimalsQueryFailed(address token);
    error InvalidDecimals(address token, uint256 decimals);
    error InvalidStaleness(uint32 staleness);
    error InvalidOraclePrice(address feed, int256 price);
    error StaleOraclePrice(address feed, uint256 updatedAt, uint32 maxStaleness);
    error CannotBeStablecoinNative();
    error PolicySignerNotConfigured();
    error PolicyExpired(uint256 validUntil, uint256 currentTime);
    error PolicyRecipientMismatch(address expected, address got);
    error PolicyEpochMismatch(uint64 expected, uint64 got);
    error InvalidPolicySignature();
    error EmptyBalance(address forwarder, address token);
    error BelowMinNet(uint256 netAmount, uint256 minNetAmount);

    // -------------------------------------------------------------------------
    // Constructor
    // -------------------------------------------------------------------------

    constructor(
        address platformFeeCollector_,
        address initialOwner_,
        address feePolicySigner_,
        address[] memory initialStablecoins_
    ) Ownable(initialOwner_) EIP712("SweepRouteSweepFactory", "1") {
        if (platformFeeCollector_ == address(0)) revert ZeroAddress();
        platformFeeCollector = platformFeeCollector_;
        feePolicySigner = feePolicySigner_;

        // Launch defaults: $1.00 USDT/USDC + 1.00%
        defaultPlatformFlatUsdMicros = MAX_PLATFORM_FLAT_USD_MICROS;
        defaultPlatformFeeBps = MAX_PLATFORM_FEE_BPS;
        emit DefaultFeeUpdated(defaultPlatformFlatUsdMicros, defaultPlatformFeeBps);
        emit FeePolicySignerUpdated(address(0), feePolicySigner_);

        uint256 len = initialStablecoins_.length;
        for (uint256 i = 0; i < len; ) {
            address token = initialStablecoins_[i];
            if (token == address(0)) revert CannotBeStablecoinNative();
            _safeDecimals(token);
            isUsdStablecoin[token] = true;
            emit UsdStablecoinUpdated(token, true);
            unchecked { ++i; }
        }
    }

    // -------------------------------------------------------------------------
    // CREATE2 Address Derivation
    // -------------------------------------------------------------------------

    function deriveSalt(
        address recipient,
        address operatorCollector,
        bytes32 orderId
    ) public pure returns (bytes32) {
        return keccak256(abi.encode(recipient, operatorCollector, orderId));
    }

    function computeAddress(
        address recipient,
        address operatorCollector,
        bytes32 orderId
    ) public view returns (address) {
        return Create2.computeAddress(
            deriveSalt(recipient, operatorCollector, orderId),
            INIT_CODE_HASH,
            address(this)
        );
    }

    function getDepositInfo(
        address recipient,
        address operatorCollector,
        bytes32 orderId
    ) external view returns (address predicted, bool deployed) {
        predicted = computeAddress(recipient, operatorCollector, orderId);
        deployed = predicted.code.length > 0;
    }

    // -------------------------------------------------------------------------
    // Dynamic-Decimal Two-Tier Fee Math
    // -------------------------------------------------------------------------

    function computeFlatFee(
        address token,
        uint32 flatFeeUsdMicros
    ) public view returns (uint256 flatFee, uint8 tokenDecimals) {
        tokenDecimals = token == address(0) ? 18 : _safeDecimals(token);
        if (flatFeeUsdMicros == 0) return (0, tokenDecimals);

        PriceFeedConfig memory cfg = priceFeeds[token];
        if (cfg.feed != address(0)) {
            IAggregatorV3 feed = IAggregatorV3(cfg.feed);
            uint8 feedDecimals = feed.decimals();
            if (feedDecimals > MAX_FEED_DECIMALS) {
                revert InvalidDecimals(cfg.feed, feedDecimals);
            }

            (
                uint80 roundId,
                int256 answer,
                ,
                uint256 updatedAt,
                uint80 answeredInRound
            ) = feed.latestRoundData();

            if (answer <= 0) revert InvalidOraclePrice(cfg.feed, answer);
            if (
                updatedAt == 0 ||
                answeredInRound < roundId ||
                block.timestamp - updatedAt > cfg.maxStaleness
            ) {
                revert StaleOraclePrice(cfg.feed, updatedAt, cfg.maxStaleness);
            }

            uint256 numerator = uint256(flatFeeUsdMicros)
                * (10 ** uint256(tokenDecimals))
                * (10 ** uint256(feedDecimals));
            flatFee = numerator / (uint256(answer) * USD_MICROS_SCALE);
            return (flatFee, tokenDecimals);
        }

        if (token != address(0) && isUsdStablecoin[token]) {
            flatFee = (uint256(flatFeeUsdMicros) * (10 ** uint256(tokenDecimals))) / USD_MICROS_SCALE;
            return (flatFee, tokenDecimals);
        }

        // Unregistered non-oracle tokens charge BPS only to avoid seizing full volatile units.
        return (0, tokenDecimals);
    }

    function quoteSplit(
        address token,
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

        q.grossAmount = amount;
        if (amount == 0) {
            q.tokenDecimals = token == address(0) ? 18 : _safeDecimals(token);
            return q;
        }

        (q.platformFlatFee, q.tokenDecimals) = computeFlatFee(token, flatFeeUsdMicros);
        q.platformBpsFee = (amount * platformFeeBps) / BPS_DENOMINATOR;

        uint256 rawPlatformFee = q.platformFlatFee + q.platformBpsFee;
        uint256 rawOperatorFee = operatorCollector == address(0)
            ? 0
            : (amount * operatorFeeBps) / BPS_DENOMINATOR;

        if (rawPlatformFee >= amount) {
            q.platformFee = amount;
            q.operatorFee = 0;
            q.netAmount = 0;
            q.dustCapped = true;
        } else if (rawPlatformFee + rawOperatorFee >= amount) {
            q.platformFee = rawPlatformFee;
            q.operatorFee = amount - rawPlatformFee;
            q.netAmount = 0;
            q.dustCapped = true;
        } else {
            q.platformFee = rawPlatformFee;
            q.operatorFee = rawOperatorFee;
            q.netAmount = amount - rawPlatformFee - rawOperatorFee;
            q.dustCapped = false;
        }
    }

    function hashFeePolicy(
        address operatorCollector,
        FeePolicy calldata policy
    ) public view returns (bytes32) {
        bytes32 structHash = keccak256(
            abi.encode(
                FEE_POLICY_TYPEHASH,
                block.chainid,
                operatorCollector,
                policy.recipient,
                policy.flatFeeUsdMicros,
                policy.platformFeeBps,
                policy.operatorFeeBps,
                policy.epoch,
                policy.validUntil
            )
        );
        return _hashTypedDataV4(structHash);
    }

    // -------------------------------------------------------------------------
    // Permissionless Single & Batch Sweeping
    // -------------------------------------------------------------------------

    function sweep(SweepItem calldata item) external nonReentrant returns (SweepResult memory res) {
        res = _sweepInternal(item, false);
        if (res.status == STATUS_EMPTY) {
            revert EmptyBalance(res.forwarder, item.token);
        }
        if (res.status == STATUS_BELOW_MIN_NET) {
            revert BelowMinNet(res.netAmount, item.minNetAmount);
        }
    }

    function sweepMany(
        SweepItem[] calldata items
    ) external nonReentrant returns (SweepResult[] memory results) {
        uint256 len = items.length;
        if (len == 0) revert EmptyBatch();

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
                address predicted = computeAddress(item.recipient, item.operatorCollector, item.orderId);
                results[i] = SweepResult({
                    forwarder: predicted,
                    grossAmount: 0,
                    platformFee: 0,
                    operatorFee: 0,
                    netAmount: 0,
                    status: STATUS_FAILED
                });
                unchecked { ++failedCount; }
                emit SweepFailed(predicted, item.recipient, item.orderId, item.token, reason);
            }
            unchecked { ++i; }
        }

        emit BatchSweepCompleted(len, sweptCount, emptyCount, skippedCount, failedCount);
    }

    function _executeSweepIsolated(SweepItem calldata item) external returns (SweepResult memory) {
        if (msg.sender != address(this)) revert OnlySelf();
        return _sweepInternal(item, true);
    }

    function deployForwarder(
        address recipient,
        address operatorCollector,
        bytes32 orderId
    ) external returns (address forwarder) {
        if (recipient == address(0)) revert ZeroAddress();
        bytes32 salt = deriveSalt(recipient, operatorCollector, orderId);
        forwarder = Create2.computeAddress(salt, INIT_CODE_HASH, address(this));
        if (forwarder.code.length == 0) {
            forwarder = Create2.deploy(0, salt, type(DepositForwarder).creationCode);
            emit ForwarderDeployed(forwarder, recipient, operatorCollector, orderId, salt);
        }
    }

    // -------------------------------------------------------------------------
    // Internal Sweep Engine
    // -------------------------------------------------------------------------

    function _resolvePolicy(
        SweepItem calldata item
    )
        private
        view
        returns (
            uint32 flatFeeUsdMicros,
            uint16 platformFeeBps,
            uint16 operatorFeeBps,
            bool usedSignedPolicy
        )
    {
        if (item.policy.signature.length == 0) {
            return (defaultPlatformFlatUsdMicros, defaultPlatformFeeBps, 0, false);
        }

        address signer = feePolicySigner;
        if (signer == address(0)) revert PolicySignerNotConfigured();
        if (item.policy.validUntil < block.timestamp) {
            revert PolicyExpired(item.policy.validUntil, block.timestamp);
        }
        if (item.policy.recipient != address(0) && item.policy.recipient != item.recipient) {
            revert PolicyRecipientMismatch(item.recipient, item.policy.recipient);
        }
        uint64 expectedEpoch = policyEpoch[item.operatorCollector];
        if (item.policy.epoch != expectedEpoch) {
            revert PolicyEpochMismatch(expectedEpoch, item.policy.epoch);
        }
        if (item.policy.flatFeeUsdMicros > MAX_PLATFORM_FLAT_USD_MICROS) {
            revert FlatFeeExceedsCap(item.policy.flatFeeUsdMicros, MAX_PLATFORM_FLAT_USD_MICROS);
        }
        if (item.policy.platformFeeBps > MAX_PLATFORM_FEE_BPS) {
            revert PlatformBpsExceedsCap(item.policy.platformFeeBps, MAX_PLATFORM_FEE_BPS);
        }
        if (item.policy.operatorFeeBps > MAX_OPERATOR_FEE_BPS) {
            revert OperatorBpsExceedsCap(item.policy.operatorFeeBps, MAX_OPERATOR_FEE_BPS);
        }

        bytes32 digest = hashFeePolicy(item.operatorCollector, item.policy);
        if (digest.recover(item.policy.signature) != signer) {
            revert InvalidPolicySignature();
        }

        return (
            item.policy.flatFeeUsdMicros,
            item.policy.platformFeeBps,
            item.operatorCollector == address(0) ? 0 : item.policy.operatorFeeBps,
            true
        );
    }

    function _sweepInternal(
        SweepItem calldata item,
        bool emitSkipped
    ) internal returns (SweepResult memory res) {
        if (item.recipient == address(0)) revert ZeroAddress();

        bytes32 salt = deriveSalt(item.recipient, item.operatorCollector, item.orderId);
        res.forwarder = Create2.computeAddress(salt, INIT_CODE_HASH, address(this));

        res.grossAmount = item.token == address(0)
            ? res.forwarder.balance
            : IERC20(item.token).balanceOf(res.forwarder);

        if (res.grossAmount == 0) {
            res.status = STATUS_EMPTY;
            if (emitSkipped) {
                emit SweepSkipped(res.forwarder, item.recipient, item.orderId, item.token, 0, STATUS_EMPTY);
            }
            return res;
        }

        bool usedSignedPolicy;
        uint8 tokenDecimals;
        {
            (
                uint32 flatFeeUsdMicros,
                uint16 platformFeeBps,
                uint16 operatorFeeBps,
                bool signedUsed
            ) = _resolvePolicy(item);
            usedSignedPolicy = signedUsed;

            Quote memory q = quoteSplit(
                item.token,
                res.grossAmount,
                flatFeeUsdMicros,
                platformFeeBps,
                item.operatorCollector,
                operatorFeeBps
            );
            res.platformFee = q.platformFee;
            res.operatorFee = q.operatorFee;
            res.netAmount = q.netAmount;
            tokenDecimals = q.tokenDecimals;
        }

        if (item.minNetAmount > 0 && res.netAmount < item.minNetAmount) {
            res.status = STATUS_BELOW_MIN_NET;
            if (emitSkipped) {
                emit SweepSkipped(
                    res.forwarder,
                    item.recipient,
                    item.orderId,
                    item.token,
                    res.grossAmount,
                    STATUS_BELOW_MIN_NET
                );
            }
            return res;
        }

        if (res.forwarder.code.length == 0) {
            address deployed = Create2.deploy(0, salt, type(DepositForwarder).creationCode);
            assert(deployed == res.forwarder);
            emit ForwarderDeployed(deployed, item.recipient, item.operatorCollector, item.orderId, salt);
        }

        _dispatchFunds(res.forwarder, item, res);

        res.status = STATUS_SWEPT;
        emit Swept(
            res.forwarder,
            item.recipient,
            item.operatorCollector,
            item.orderId,
            item.token,
            res.grossAmount,
            res.platformFee,
            res.operatorFee,
            res.netAmount,
            tokenDecimals,
            usedSignedPolicy
        );
    }

    function _dispatchFunds(
        address forwarderAddr,
        SweepItem calldata item,
        SweepResult memory res
    ) private {
        DepositForwarder forwarder = DepositForwarder(payable(forwarderAddr));
        if (item.token == address(0)) {
            if (res.platformFee > 0) forwarder.flushNative(platformFeeCollector, res.platformFee);
            if (res.operatorFee > 0) forwarder.flushNative(item.operatorCollector, res.operatorFee);
            if (res.netAmount > 0) forwarder.flushNative(item.recipient, res.netAmount);
        } else {
            // Transfer fees first, then flush remaining balance so zero dust stays in forwarder.
            if (res.platformFee > 0) forwarder.flushToken(item.token, platformFeeCollector, res.platformFee);
            if (res.operatorFee > 0) forwarder.flushToken(item.token, item.operatorCollector, res.operatorFee);
            if (res.netAmount > 0) forwarder.flushTokenBalance(item.token, item.recipient);
        }
    }

    function _safeDecimals(address token) private view returns (uint8) {
        uint8 dec = IERC20Metadata(token).decimals();
        if (dec > MAX_TOKEN_DECIMALS) revert InvalidDecimals(token, dec);
        return dec;
    }

    // -------------------------------------------------------------------------
    // Bounded Owner Config (Renounceable for Full Immutability)
    // -------------------------------------------------------------------------

    function setDefaultFee(uint32 flatFeeUsdMicros, uint16 platformFeeBps) external onlyOwner {
        if (flatFeeUsdMicros > MAX_PLATFORM_FLAT_USD_MICROS) {
            revert FlatFeeExceedsCap(flatFeeUsdMicros, MAX_PLATFORM_FLAT_USD_MICROS);
        }
        if (platformFeeBps > MAX_PLATFORM_FEE_BPS) {
            revert PlatformBpsExceedsCap(platformFeeBps, MAX_PLATFORM_FEE_BPS);
        }
        defaultPlatformFlatUsdMicros = flatFeeUsdMicros;
        defaultPlatformFeeBps = platformFeeBps;
        emit DefaultFeeUpdated(flatFeeUsdMicros, platformFeeBps);
    }

    function setFeePolicySigner(address newSigner) external onlyOwner {
        address old = feePolicySigner;
        feePolicySigner = newSigner;
        emit FeePolicySignerUpdated(old, newSigner);
    }

    function bumpPolicyEpoch(address operatorCollector) external onlyOwner {
        uint64 next = ++policyEpoch[operatorCollector];
        emit PolicyEpochBumped(operatorCollector, next);
    }

    function setUsdStablecoin(address token, bool enabled) external onlyOwner {
        if (token == address(0)) revert CannotBeStablecoinNative();
        if (enabled) _safeDecimals(token);
        isUsdStablecoin[token] = enabled;
        emit UsdStablecoinUpdated(token, enabled);
    }

    function batchSetUsdStablecoins(address[] calldata tokens, bool enabled) external onlyOwner {
        uint256 len = tokens.length;
        for (uint256 i = 0; i < len; ) {
            address token = tokens[i];
            if (token == address(0)) revert CannotBeStablecoinNative();
            if (enabled) _safeDecimals(token);
            isUsdStablecoin[token] = enabled;
            emit UsdStablecoinUpdated(token, enabled);
            unchecked { ++i; }
        }
    }

    function setPriceFeed(address token, address feed, uint32 maxStaleness) external onlyOwner {
        if (feed == address(0)) {
            delete priceFeeds[token];
            emit PriceFeedUpdated(token, address(0), 0);
            return;
        }
        if (maxStaleness < MIN_STALENESS || maxStaleness > MAX_STALENESS) {
            revert InvalidStaleness(maxStaleness);
        }
        uint8 feedDecimals = IAggregatorV3(feed).decimals();
        if (feedDecimals > MAX_FEED_DECIMALS) revert InvalidDecimals(feed, feedDecimals);
        priceFeeds[token] = PriceFeedConfig({feed: feed, maxStaleness: maxStaleness});
        emit PriceFeedUpdated(token, feed, maxStaleness);
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {SweepFactory} from "./SweepFactory.sol";

/// @title PartyWallet
/// @notice One contract wallet per SweepRoute party (platform, operator, or
///         merchant), issued by `WalletFactory` via CREATE2. It is the single
///         settlement destination for that party: merchant net settlements land
///         here, the stablecoin fee balance and the native gas float are held
///         here, and vendor payments and exchange withdrawals leave from here.
/// @dev Published rules bind every party identically:
///      1. No third party can move funds. Only the wallet's own `owner` key can
///         transfer out, and only the immutable `feePoster` can post fee claims.
///      2. Fee amounts are never computed here. Every claim is priced by the
///         existing `SweepFactory.quoteSplit` of the chain's deposit factory,
///         so the USD 1.00 flat + 1.00% platform fee (and the operator tier)
///         exists exactly once on chain, with its caps enforced there.
///      3. `sweepCap` and `hardCap` are immutable at creation, taken from the
///         published fee terms the party accepted. The platform cannot raise
///         them afterwards, and the party cannot lower them either.
///      4. Accrued fees are a first charge on the fee-token balance: outgoing
///         transfers are limited to the unencumbered balance, and while total
///         accrued fees exceed `hardCap` every outgoing transfer pauses until
///         the fees settle. Settlement itself is never paused and pays only
///         the immutable destinations, so anyone may trigger it.
///      5. Control is recoverable by the party alone: the owner key can rotate
///         to a fresh address (key export / replacement), and the immutable-at-
///         creation recovery key can rotate a lost owner key. No platform key
///         can rotate, freeze, or seize this wallet.
contract PartyWallet is ReentrancyGuard {
    using SafeERC20 for IERC20;

    enum Role {
        Platform,
        Operator,
        Merchant
    }

    // -------------------------------------------------------------------------
    // Immutables (identical values on Base and BSC yield the same address)
    // -------------------------------------------------------------------------

    address public immutable factory;
    bytes32 public immutable partyId;
    Role public immutable role;
    address public immutable platformCollector;
    address public immutable feePoster;
    address public immutable operatorPayee;
    address public immutable feeFactory;
    uint256 public immutable sweepCap;
    uint256 public immutable hardCap;

    // -------------------------------------------------------------------------
    // Party-controlled state
    // -------------------------------------------------------------------------

    address public owner;
    address public recoveryAddress;

    mapping(bytes32 => bool) public claimPosted;
    uint256 public accruedPlatform;
    uint256 public accruedOperator;

    // -------------------------------------------------------------------------
    // Events
    // -------------------------------------------------------------------------

    event ClaimPosted(
        bytes32 indexed claimId,
        uint256 grossAmount,
        uint256 platformFee,
        uint256 operatorFee
    );
    event PlatformFeesSwept(address indexed to, uint256 amount);
    event OperatorFeesCollected(address indexed to, uint256 amount);
    event TokenTransferred(address indexed token, address indexed to, uint256 amount);
    event NativeTransferred(address indexed to, uint256 amount);
    event OwnerRotated(address indexed previousOwner, address indexed newOwner);
    event RecoveryAddressChanged(address indexed previousRecovery, address indexed newRecovery);

    // -------------------------------------------------------------------------
    // Errors
    // -------------------------------------------------------------------------

    error ZeroAddress();
    error NotWalletOwner();
    error NotFeePoster();
    error NotRecoveryKey();
    error ClaimAlreadyPosted(bytes32 claimId);
    error ClaimExceedsGross(uint256 totalFee, uint256 grossAmount);
    error NoAccruedFees();
    error BelowSweepCap(uint256 accrued, uint256 cap);
    error FeesPauseActive(uint256 accrued, uint256 hardCap);
    error InsufficientAvailable(uint256 available, uint256 requested);
    error NativeTransferFailed();

    constructor(
        bytes32 partyId_,
        Role role_,
        address owner_,
        address recoveryAddress_,
        address platformCollector_,
        address feePoster_,
        address operatorPayee_,
        address feeFactory_,
        uint256 sweepCap_,
        uint256 hardCap_
    ) {
        if (
            owner_ == address(0) || recoveryAddress_ == address(0) || platformCollector_ == address(0)
                || feePoster_ == address(0) || feeFactory_ == address(0)
        ) {
            revert ZeroAddress();
        }
        factory = msg.sender;
        partyId = partyId_;
        role = role_;
        owner = owner_;
        recoveryAddress = recoveryAddress_;
        platformCollector = platformCollector_;
        feePoster = feePoster_;
        operatorPayee = operatorPayee_;
        feeFactory = feeFactory_;
        sweepCap = sweepCap_;
        hardCap = hardCap_;
    }

    /// @notice Native gas float (ETH on Base, BNB on BSC) is held directly.
    receive() external payable {}

    // -------------------------------------------------------------------------
    // Views
    // -------------------------------------------------------------------------

    function feeToken() public view returns (address) {
        return SweepFactory(feeFactory).pinnedToken();
    }

    function accruedTotal() public view returns (uint256) {
        return accruedPlatform + accruedOperator;
    }

    /// @notice Balance that may leave the wallet: the raw balance minus the
    ///         accrued fee charge, for the fee token; the raw balance for any
    ///         other token.
    function availableBalance(address token) public view returns (uint256) {
        uint256 bal = IERC20(token).balanceOf(address(this));
        if (token != feeToken()) return bal;
        uint256 accrued = accruedTotal();
        return bal > accrued ? bal - accrued : 0;
    }

    function transfersPaused() public view returns (bool) {
        return accruedTotal() > hardCap;
    }

    // -------------------------------------------------------------------------
    // Fee claims (fiat and crypto claims follow this exact same path)
    // -------------------------------------------------------------------------

    /// @notice Posts a fee claim for one confirmed payment, identified by
    ///         `claimId` (the invoice identifier). The fee is priced by the
    ///         deposit factory's own `quoteSplit`, so a fiat payment confirmed
    ///         off chain and a crypto payment swept on chain are charged the
    ///         identical USD 1.00 flat + 1.00% platform fee and operator tier.
    /// @dev Only the immutable `feePoster` (the party one level up: the
    ///      operator's node for a merchant wallet, the platform for an
    ///      operator wallet) may post. A claim id can be posted once, ever.
    function postClaim(
        bytes32 claimId,
        uint256 grossAmount,
        uint32 flatFeeUsdMicros,
        uint16 platformFeeBps,
        uint16 operatorFeeBps
    ) external {
        if (msg.sender != feePoster) revert NotFeePoster();
        if (claimPosted[claimId]) revert ClaimAlreadyPosted(claimId);

        SweepFactory.Quote memory q = SweepFactory(feeFactory).quoteSplit(
            grossAmount, flatFeeUsdMicros, platformFeeBps, operatorPayee, operatorFeeBps
        );
        uint256 totalFee = q.platformFee + q.operatorFee;
        if (!q.sweepable || totalFee == 0) revert ClaimExceedsGross(totalFee, grossAmount);

        claimPosted[claimId] = true;
        accruedPlatform += q.platformFee;
        accruedOperator += q.operatorFee;
        emit ClaimPosted(claimId, grossAmount, q.platformFee, q.operatorFee);
    }

    // -------------------------------------------------------------------------
    // Fee settlement (never paused; destinations are immutable)
    // -------------------------------------------------------------------------

    /// @notice Sweeps the accrued platform share to the immutable platform
    ///         collector. Permissionless once the accrued share reaches the
    ///         immutable `sweepCap`; the owner or the fee poster may settle
    ///         early below the cap. Pays at most the held fee-token balance,
    ///         leaving any shortfall accrued as a visible debt.
    function sweepPlatformFees() external nonReentrant returns (uint256 amount) {
        if (accruedPlatform == 0) revert NoAccruedFees();
        if (accruedPlatform < sweepCap && msg.sender != owner && msg.sender != feePoster) {
            revert BelowSweepCap(accruedPlatform, sweepCap);
        }
        address token = feeToken();
        uint256 bal = IERC20(token).balanceOf(address(this));
        amount = accruedPlatform < bal ? accruedPlatform : bal;
        if (amount == 0) revert NoAccruedFees();
        accruedPlatform -= amount;
        IERC20(token).safeTransfer(platformCollector, amount);
        emit PlatformFeesSwept(platformCollector, amount);
    }

    /// @notice Collects the accrued operator share to the immutable operator
    ///         payee. Permissionless: the destination cannot be redirected.
    function collectOperatorFees() external nonReentrant returns (uint256 amount) {
        if (accruedOperator == 0 || operatorPayee == address(0)) revert NoAccruedFees();
        address token = feeToken();
        uint256 bal = IERC20(token).balanceOf(address(this));
        amount = accruedOperator < bal ? accruedOperator : bal;
        if (amount == 0) revert NoAccruedFees();
        accruedOperator -= amount;
        IERC20(token).safeTransfer(operatorPayee, amount);
        emit OperatorFeesCollected(operatorPayee, amount);
    }

    // -------------------------------------------------------------------------
    // Outgoing payments (owner key only; fee charge is senior)
    // -------------------------------------------------------------------------

    function transferToken(address token, address to, uint256 amount) external nonReentrant {
        if (msg.sender != owner) revert NotWalletOwner();
        if (to == address(0) || token == address(0)) revert ZeroAddress();
        _requireUnpaused();
        uint256 available = availableBalance(token);
        if (amount > available) revert InsufficientAvailable(available, amount);
        IERC20(token).safeTransfer(to, amount);
        emit TokenTransferred(token, to, amount);
    }

    function transferNative(address to, uint256 amount) external nonReentrant {
        if (msg.sender != owner) revert NotWalletOwner();
        if (to == address(0)) revert ZeroAddress();
        _requireUnpaused();
        if (amount > address(this).balance) {
            revert InsufficientAvailable(address(this).balance, amount);
        }
        (bool ok, ) = to.call{value: amount}("");
        if (!ok) revert NativeTransferFailed();
        emit NativeTransferred(to, amount);
    }

    // -------------------------------------------------------------------------
    // Key export / rotation / recovery (party keys only)
    // -------------------------------------------------------------------------

    /// @notice Rotates control to a fresh owner address. This is the export
    ///         path: the party moves its wallet to a key it generated outside
    ///         the system at any time. Callable by the current owner key or by
    ///         the recovery key (lost-owner recovery).
    function rotateOwner(address newOwner) external {
        if (msg.sender != owner && msg.sender != recoveryAddress) revert NotRecoveryKey();
        if (newOwner == address(0)) revert ZeroAddress();
        address previous = owner;
        owner = newOwner;
        emit OwnerRotated(previous, newOwner);
    }

    function setRecoveryAddress(address newRecovery) external {
        if (msg.sender != owner) revert NotWalletOwner();
        if (newRecovery == address(0)) revert ZeroAddress();
        address previous = recoveryAddress;
        recoveryAddress = newRecovery;
        emit RecoveryAddressChanged(previous, newRecovery);
    }

    function _requireUnpaused() internal view {
        uint256 accrued = accruedTotal();
        if (accrued > hardCap) revert FeesPauseActive(accrued, hardCap);
    }
}

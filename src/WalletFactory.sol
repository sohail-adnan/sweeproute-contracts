// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Create2} from "@openzeppelin/contracts/utils/Create2.sol";
import {PartyWallet} from "./PartyWallet.sol";

/// @title WalletFactory
/// @notice Issues exactly one `PartyWallet` per party via CREATE2 and keeps
///         the public registry of issued wallets.
/// @dev The salt commits only `partyId` and the owner key — never the chain
///      id — and the wallet constructor arguments carry no chain-specific
///      value, so a factory deployed at the same address on Base and on BSC
///      issues the identical wallet address on both chains for the same
///      party. The factory holds no funds, cannot move wallet funds, cannot
///      change any issued wallet's rules, and cannot issue a second wallet
///      for a party id that already has one. Turning the capability off
///      means not deploying this factory; issued wallets are unaffected.
contract WalletFactory {
    /// @notice Immutable protocol fee recipient, copied into every wallet.
    address public immutable platformCollector;

    mapping(bytes32 => address) public walletOf;
    mapping(address => bool) public isPartyWallet;

    event WalletCreated(
        bytes32 indexed partyId,
        address indexed wallet,
        address indexed ownerKey,
        PartyWallet.Role role
    );

    error ZeroAddress();
    error InvalidCaps(uint256 sweepCap, uint256 hardCap);
    error WalletAlreadyExists(bytes32 partyId, address wallet);

    constructor(address platformCollector_) {
        if (platformCollector_ == address(0)) revert ZeroAddress();
        platformCollector = platformCollector_;
    }

    function deriveWalletSalt(bytes32 partyId, address ownerKey) public pure returns (bytes32) {
        return keccak256(abi.encode(partyId, ownerKey));
    }

    function computeWalletAddress(
        bytes32 partyId,
        PartyWallet.Role role,
        address ownerKey,
        address recoveryAddress,
        address feePoster,
        address operatorPayee,
        address feeFactory,
        uint256 sweepCap,
        uint256 hardCap
    ) public view returns (address) {
        bytes memory initCode = _walletInitCode(
            partyId, role, ownerKey, recoveryAddress, feePoster, operatorPayee, feeFactory, sweepCap, hardCap
        );
        return Create2.computeAddress(deriveWalletSalt(partyId, ownerKey), keccak256(initCode), address(this));
    }

    function createWallet(
        bytes32 partyId,
        PartyWallet.Role role,
        address ownerKey,
        address recoveryAddress,
        address feePoster,
        address operatorPayee,
        address feeFactory,
        uint256 sweepCap,
        uint256 hardCap
    ) external returns (address wallet) {
        if (
            ownerKey == address(0) || recoveryAddress == address(0) || feePoster == address(0)
                || feeFactory == address(0)
        ) {
            revert ZeroAddress();
        }
        if (hardCap == 0 || sweepCap > hardCap) revert InvalidCaps(sweepCap, hardCap);
        address existing = walletOf[partyId];
        if (existing != address(0)) revert WalletAlreadyExists(partyId, existing);

        bytes memory initCode = _walletInitCode(
            partyId, role, ownerKey, recoveryAddress, feePoster, operatorPayee, feeFactory, sweepCap, hardCap
        );
        wallet = Create2.deploy(0, deriveWalletSalt(partyId, ownerKey), initCode);
        walletOf[partyId] = wallet;
        isPartyWallet[wallet] = true;
        emit WalletCreated(partyId, wallet, ownerKey, role);
    }

    function _walletInitCode(
        bytes32 partyId,
        PartyWallet.Role role,
        address ownerKey,
        address recoveryAddress,
        address feePoster,
        address operatorPayee,
        address feeFactory,
        uint256 sweepCap,
        uint256 hardCap
    ) internal view returns (bytes memory) {
        return abi.encodePacked(
            type(PartyWallet).creationCode,
            abi.encode(
                partyId,
                role,
                ownerKey,
                recoveryAddress,
                platformCollector,
                feePoster,
                operatorPayee,
                feeFactory,
                sweepCap,
                hardCap
            )
        );
    }
}

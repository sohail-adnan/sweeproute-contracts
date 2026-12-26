// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Create2} from "@openzeppelin/contracts/utils/Create2.sol";
import {DepositForwarder} from "../src/DepositForwarder.sol";
import {SweepFactory} from "../src/SweepFactory.sol";

/// @title DeploySweepFactory
/// @notice Deterministic CREATE2 deployment for immutable v1 SweepFactory (Base USDC 6-dec, BSC USDT 18-dec).
/// @dev Pre-broadcast ceremony enforces:
///      1. Non-zero FEE_COLLECTOR == CONFIRM_FEE_COLLECTOR.
///      2. FEE_COLLECTOR present in independent allowlist (ALLOWLIST_PATH file under ./deploy, per foundry.toml fs_permissions, or ALLOWED_FEE_COLLECTORS env).
///      3. Collector has contract bytecode (multisig) when REQUIRE_COLLECTOR_CODE=true (default true on mainnet).
///      4. EXPECTED_INIT_CODE_HASH is mandatory and non-zero, and matches DepositForwarder creationCode hash.
///      5. EXPECTED_FACTORY_ADDRESS is mandatory and non-zero, and matches the CREATE2 address precomputed with the fixed Foundry CREATE2 deployer proxy (no deployer override) before broadcasting.
///      6. On-chain token decimals() matches pinnedDecimals; testnet PINNED_TOKEN override requires CONFIRM_PINNED_TOKEN.
contract DeploySweepFactory is Script {
    // Base Mainnet (8453) — Circle native USDC (6 decimals)
    address internal constant BASE_USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    // Base Sepolia (84532) — Circle testnet USDC (6 decimals)
    address internal constant BASE_SEPOLIA_USDC = 0x036CbD53842c5426634e7929541eC2318f3dCF7e;
    // BNB Smart Chain Mainnet (56) — Binance-Peg USDT (18 decimals)
    address internal constant BSC_USDT = 0x55d398326f99059fF775485246999027B3197955;

    // Foundry deterministic CREATE2 deployer proxy
    address internal constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;

    error UnsupportedChainId(uint256 chainId);
    error MissingTestnetTokenConfig(uint256 chainId);
    error TestnetTokenOverrideUnconfirmed(address provided, address confirmed);
    error ZeroFeeCollector();
    error FeeCollectorMismatch(address provided, address confirmed);
    error FeeCollectorNotAllowlisted(address collector);
    error CollectorNotContract(address collector);
    error CollectorCodeCheckMandatoryOnMainnet(uint256 chainId);
    error MissingRequiredCeremonyParam(string name);
    error InitCodeHashMismatch(bytes32 expected, bytes32 actual);
    error PredictedFactoryMismatch(address expected, address actual);
    error TokenDecimalsMismatch(uint8 expected, uint8 actual);
    error PostDeployAssertionFailed(string field);

    function run() external returns (SweepFactory factory) {
        address feeCollector = vm.envAddress("FEE_COLLECTOR");
        address confirmCollector = vm.envAddress("CONFIRM_FEE_COLLECTOR");
        address[] memory allowlist = _loadAllowlist();
        bytes32 salt = vm.envOr("DEPLOY_SALT", bytes32(uint256(1)));
        bool isMainnet = (block.chainid == 8453 || block.chainid == 56);
        bool requireCollectorCode = vm.envOr("REQUIRE_COLLECTOR_CODE", isMainnet);
        if (isMainnet && !requireCollectorCode) {
            revert CollectorCodeCheckMandatoryOnMainnet(block.chainid);
        }
        bytes32 expectedInitHash = vm.envBytes32("EXPECTED_INIT_CODE_HASH");
        address expectedFactory = vm.envAddress("EXPECTED_FACTORY_ADDRESS");

        verifyPreDeploy(feeCollector, confirmCollector, allowlist);
        (address pinnedToken, uint8 pinnedDecimals) = _resolvePinnedToken(block.chainid);

        verifyPreDeployCeremony(
            feeCollector,
            pinnedToken,
            pinnedDecimals,
            salt,
            requireCollectorCode,
            expectedInitHash,
            expectedFactory
        );

        vm.startBroadcast();
        factory = new SweepFactory{salt: salt}(feeCollector, pinnedToken, pinnedDecimals);
        vm.stopBroadcast();

        verifyPostDeploy(factory, feeCollector, pinnedToken, pinnedDecimals);

        console2.log("Chain ID:        ", block.chainid);
        console2.log("SweepFactory:    ", address(factory));
        console2.log("Fee Collector:   ", feeCollector);
        console2.log("Pinned Token:    ", pinnedToken);
        console2.log("Pinned Decimals: ", pinnedDecimals);
        console2.logBytes32(factory.INIT_CODE_HASH());
    }

    function predictFactoryAddress(
        address deployer,
        bytes32 salt,
        address feeCollector,
        address pinnedToken,
        uint8 pinnedDecimals
    ) public pure returns (address) {
        bytes memory initCode = abi.encodePacked(
            type(SweepFactory).creationCode,
            abi.encode(feeCollector, pinnedToken, pinnedDecimals)
        );
        return Create2.computeAddress(salt, keccak256(initCode), deployer);
    }

    function verifyPreDeploy(
        address feeCollector,
        address confirmCollector,
        address[] memory allowlist
    ) public pure {
        if (feeCollector == address(0)) revert ZeroFeeCollector();
        if (feeCollector != confirmCollector) revert FeeCollectorMismatch(feeCollector, confirmCollector);
        bool allowed;
        for (uint256 i = 0; i < allowlist.length; ++i) {
            if (allowlist[i] == feeCollector) {
                allowed = true;
                break;
            }
        }
        if (!allowed) revert FeeCollectorNotAllowlisted(feeCollector);
    }

    function verifyPreDeployCeremony(
        address feeCollector,
        address pinnedToken,
        uint8 pinnedDecimals,
        bytes32 salt,
        bool requireCollectorCode,
        bytes32 expectedInitHash,
        address expectedFactory
    ) public view {
        if (expectedInitHash == bytes32(0)) {
            revert MissingRequiredCeremonyParam("EXPECTED_INIT_CODE_HASH");
        }
        if (expectedFactory == address(0)) {
            revert MissingRequiredCeremonyParam("EXPECTED_FACTORY_ADDRESS");
        }
        if (requireCollectorCode && feeCollector.code.length == 0) {
            revert CollectorNotContract(feeCollector);
        }
        bytes32 actualInitHash = keccak256(type(DepositForwarder).creationCode);
        if (expectedInitHash != actualInitHash) {
            revert InitCodeHashMismatch(expectedInitHash, actualInitHash);
        }
        uint8 actualDecimals = IERC20Metadata(pinnedToken).decimals();
        if (actualDecimals != pinnedDecimals) {
            revert TokenDecimalsMismatch(pinnedDecimals, actualDecimals);
        }
        address predicted = predictFactoryAddress(CREATE2_DEPLOYER, salt, feeCollector, pinnedToken, pinnedDecimals);
        if (predicted != expectedFactory) {
            revert PredictedFactoryMismatch(expectedFactory, predicted);
        }
    }

    function verifyPostDeploy(
        SweepFactory factory,
        address expectedCollector,
        address expectedToken,
        uint8 expectedDecimals
    ) public view {
        if (factory.platformFeeCollector() != expectedCollector) {
            revert PostDeployAssertionFailed("platformFeeCollector");
        }
        if (factory.pinnedToken() != expectedToken) {
            revert PostDeployAssertionFailed("pinnedToken");
        }
        if (factory.pinnedDecimals() != expectedDecimals) {
            revert PostDeployAssertionFailed("pinnedDecimals");
        }
    }

    function _loadAllowlist() internal view returns (address[] memory) {
        string memory path = vm.envOr("ALLOWLIST_PATH", string(""));
        if (bytes(path).length > 0) {
            string memory raw = vm.readFile(path);
            address[] memory fromFile = vm.parseJsonAddressArray(raw, ".allowedFeeCollectors");
            return fromFile;
        }
        return vm.envAddress("ALLOWED_FEE_COLLECTORS", ",");
    }

    function _resolvePinnedToken(uint256 chainId) internal view returns (address token, uint8 decimals) {
        if (chainId == 8453) {
            return (BASE_USDC, 6);
        }
        if (chainId == 84532) {
            token = vm.envOr("PINNED_TOKEN", BASE_SEPOLIA_USDC);
            decimals = uint8(vm.envOr("PINNED_DECIMALS", uint256(6)));
            if (token != BASE_SEPOLIA_USDC) {
                address confirmTok = vm.envOr("CONFIRM_PINNED_TOKEN", address(0));
                if (confirmTok != token) {
                    revert TestnetTokenOverrideUnconfirmed(token, confirmTok);
                }
            }
            return (token, decimals);
        }
        if (chainId == 56) {
            return (BSC_USDT, 18);
        }
        if (chainId == 97) {
            token = vm.envOr("PINNED_TOKEN", address(0));
            if (token == address(0)) revert MissingTestnetTokenConfig(chainId);
            address confirmTok = vm.envOr("CONFIRM_PINNED_TOKEN", address(0));
            if (confirmTok != token) {
                revert TestnetTokenOverrideUnconfirmed(token, confirmTok);
            }
            return (token, uint8(vm.envOr("PINNED_DECIMALS", uint256(18))));
        }
        revert UnsupportedChainId(chainId);
    }
}

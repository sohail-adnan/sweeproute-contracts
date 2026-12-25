// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {SweepFactory} from "../src/SweepFactory.sol";

/// @title DeploySweepFactory
/// @notice Deterministic CREATE2 deployment for immutable v1 SweepFactory (Base USDC 6-dec, BSC USDT 18-dec).
/// @dev Usage:
///      export FEE_COLLECTOR=0xYourPlatformMultisig
///      export DEPLOY_SALT=0x0000000000000000000000000000000000000000000000000000000000000001
///      # Optional on testnets (required on BSC Testnet 97):
///      # export PINNED_TOKEN=0x...
///      # export PINNED_DECIMALS=18
///      forge script script/Deploy.s.sol:DeploySweepFactory --rpc-url base --broadcast --verify
contract DeploySweepFactory is Script {
    // Base Mainnet (8453) — Circle native USDC (6 decimals)
    address internal constant BASE_USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    // Base Sepolia (84532) — Circle testnet USDC (6 decimals)
    address internal constant BASE_SEPOLIA_USDC = 0x036CbD53842c5426634e7929541eC2318f3dCF7e;
    // BNB Smart Chain Mainnet (56) — Binance-Peg USDT (18 decimals)
    address internal constant BSC_USDT = 0x55d398326f99059fF775485246999027B3197955;

    error UnsupportedChainId(uint256 chainId);
    error MissingTestnetTokenConfig(uint256 chainId);
    error ZeroFeeCollector();
    error FeeCollectorMismatch(address provided, address confirmed);
    error FeeCollectorNotAllowlisted(address collector);
    error PostDeployAssertionFailed(string field);

    function run() external returns (SweepFactory factory) {
        address feeCollector = vm.envAddress("FEE_COLLECTOR");
        address confirmCollector = vm.envAddress("CONFIRM_FEE_COLLECTOR");
        address[] memory allowlist = vm.envAddress("ALLOWED_FEE_COLLECTORS", ",");
        bytes32 salt = vm.envOr("DEPLOY_SALT", bytes32(uint256(1)));

        verifyPreDeploy(feeCollector, confirmCollector, allowlist);
        (address pinnedToken, uint8 pinnedDecimals) = _resolvePinnedToken(block.chainid);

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

    function _resolvePinnedToken(uint256 chainId) internal view returns (address token, uint8 decimals) {
        if (chainId == 8453) {
            return (BASE_USDC, 6);
        }
        if (chainId == 84532) {
            return (vm.envOr("PINNED_TOKEN", BASE_SEPOLIA_USDC), uint8(vm.envOr("PINNED_DECIMALS", uint256(6))));
        }
        if (chainId == 56) {
            return (BSC_USDT, 18);
        }
        if (chainId == 97) {
            token = vm.envOr("PINNED_TOKEN", address(0));
            if (token == address(0)) revert MissingTestnetTokenConfig(chainId);
            return (token, uint8(vm.envOr("PINNED_DECIMALS", uint256(18))));
        }
        revert UnsupportedChainId(chainId);
    }
}

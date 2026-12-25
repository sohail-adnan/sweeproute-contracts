// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {SweepFactory} from "../src/SweepFactory.sol";

/// @title DeploySweepFactory
/// @notice Deterministic CREATE2 deployment script for Base (8453/84532) and BSC (56/97).
/// @dev Usage:
///      export FEE_COLLECTOR=0xYourPlatformMultisig
///      export OWNER=0xYourAdminMultisigOrZero
///      export FEE_POLICY_SIGNER=0xYourCloudKmsSignerAddress
///      export DEPLOY_SALT=0x0000000000000000000000000000000000000000000000000000000000000001
///      forge script script/Deploy.s.sol:DeploySweepFactory --rpc-url base_sepolia --broadcast
contract DeploySweepFactory is Script {
    // Base Mainnet (8453) canonical stablecoins (6 decimals)
    address internal constant BASE_USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address internal constant BASE_USDBC = 0xd9aAEc86B65D86f6A7B5B1b0c42FFA531710b6CA;
    address internal constant BASE_USDT = 0xfde4C96c8593536E31F229EA8f37b2ADa2699bb2;
    address internal constant BASE_ETH_USD_FEED = 0x71041dddad3595F9CEd3DcCFBe3D1F4b0a16Bb70;

    // BNB Smart Chain Mainnet (56) canonical BEP-20 stablecoins (18 decimals)
    address internal constant BSC_USDT = 0x55d398326f99059fF775485246999027B3197955;
    address internal constant BSC_USDC = 0x8AC76a51cc950d9822D68b83fE1Ad97B32Cd580d;
    address internal constant BSC_FDUSD = 0xc5f0f7b66764F6ec8C8Dff7BA683102295E16409;
    address internal constant BSC_BNB_USD_FEED = 0x0567F2323251f0Aab15c8dFb1967E4e8A7D42aeE;

    function run() external returns (SweepFactory factory) {
        address feeCollector = vm.envAddress("FEE_COLLECTOR");
        address owner = vm.envOr("OWNER", address(0));
        address policySigner = vm.envOr("FEE_POLICY_SIGNER", address(0));
        bytes32 salt = vm.envOr("DEPLOY_SALT", bytes32(uint256(1)));

        address[] memory stablecoins = _defaultStablecoins(block.chainid);

        vm.startBroadcast();
        factory = new SweepFactory{salt: salt}(feeCollector, owner, policySigner, stablecoins);

        if (owner != address(0) && msg.sender == owner) {
            if (block.chainid == 8453) {
                factory.setPriceFeed(address(0), BASE_ETH_USD_FEED, 3600);
            } else if (block.chainid == 56) {
                factory.setPriceFeed(address(0), BSC_BNB_USD_FEED, 3600);
            }
        }
        vm.stopBroadcast();

        console2.log("Chain ID:      ", block.chainid);
        console2.log("SweepFactory:  ", address(factory));
        console2.logBytes32(factory.INIT_CODE_HASH());
    }

    function _defaultStablecoins(uint256 chainId) internal pure returns (address[] memory list) {
        if (chainId == 8453) {
            list = new address[](3);
            list[0] = BASE_USDC;
            list[1] = BASE_USDBC;
            list[2] = BASE_USDT;
        } else if (chainId == 56) {
            list = new address[](3);
            list[0] = BSC_USDT;
            list[1] = BSC_USDC;
            list[2] = BSC_FDUSD;
        } else {
            list = new address[](0);
        }
    }
}

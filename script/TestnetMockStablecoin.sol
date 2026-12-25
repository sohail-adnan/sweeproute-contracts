// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @title TestnetMockStablecoin
/// @notice TESTNET-ONLY mock stablecoin for the one-command E2E proof
///         (`scripts/testnet-e2e.sh`). It is NOT Circle USDC and NOT
///         Binance-Peg USDT, holds no value, and must never be pinned by a
///         mainnet SweepFactory. It exists so the E2E needs only native
///         testnet gas from a faucet, not a second stablecoin faucet.
/// @dev Minting is restricted to the deployer so a stray deployment cannot
///      be inflated by third parties during the proof run.
contract TestnetMockStablecoin is ERC20 {
    address public immutable minter;
    uint8 private immutable _decimals;

    error OnlyMinter();
    error UnsupportedTestnetChain(uint256 chainId);

    constructor(uint8 decimals_) ERC20("SweepRoute Test USD", "tUSD") {
        // Hard stop: Base Sepolia (84532), BSC Testnet (97), or local Anvil
        // (31337, for the offline proof of the script itself) only.
        if (block.chainid != 84532 && block.chainid != 97 && block.chainid != 31337) {
            revert UnsupportedTestnetChain(block.chainid);
        }
        minter = msg.sender;
        _decimals = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return _decimals;
    }

    function mint(address to, uint256 amount) external {
        if (msg.sender != minter) revert OnlyMinter();
        _mint(to, amount);
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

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

    /// @notice Transfers `amount` of ERC-20 / BEP-20 `token` to `to`, returning false instead of reverting on issuer blacklist.
    function tryFlushToken(address token, address to, uint256 amount) external returns (bool) {
        if (msg.sender != factory) revert OnlyFactory();
        if (amount == 0) return true;
        (bool ok, bytes memory ret) = token.call(abi.encodeCall(IERC20.transfer, (to, amount)));
        return ok && (ret.length == 0 || abi.decode(ret, (bool)));
    }

    /// @notice Transfers `amount` of native ETH (Base) / BNB (BSC) to `to`.
    function flushNative(address to, uint256 amount) external {
        if (msg.sender != factory) revert OnlyFactory();
        if (amount == 0) return;
        (bool ok, ) = to.call{value: amount}("");
        if (!ok) revert NativeTransferFailed();
    }
}

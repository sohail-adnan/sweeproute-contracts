// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {SweepFactory} from "../src/SweepFactory.sol";
import {SweepFactoryTestBase} from "./SweepFactoryBase.t.sol";

/// @notice Minimal receive-only collector contract with NO claim-initiating logic.
///         Rejects native ETH/BNB and arbitrary calls; can only hold ERC-20 balances.
contract ReceiveOnlyCollector {
    receive() external payable {
        revert("NO_NATIVE");
    }

    fallback() external payable {
        revert("NO_FALLBACK");
    }
}

interface ITokenReceiverHook {
    function onTokenTransfer(address from, uint256 amount) external;
}

/// @notice Fee receiver contract that reverts on token transfer hooks.
contract RevertingFeeReceiver is ITokenReceiverHook {
    bool public shouldRevert = true;

    function setShouldRevert(bool v) external {
        shouldRevert = v;
    }

    function onTokenTransfer(address, uint256) external view {
        if (shouldRevert) revert("RECEIVER_HOOK_REVERT");
    }
}

/// @notice ERC-20 mock that invokes `onTokenTransfer` on registered receiver contracts.
contract HookedMockToken {
    string public name = "HookedUSD";
    uint8 public decimals = 6;
    mapping(address => uint256) public balanceOf;
    mapping(address => bool) public hasHook;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function setHasHook(address to, bool v) external {
        hasHook[to] = v;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        require(balanceOf[msg.sender] >= amount, "INSUFFICIENT_BALANCE");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        if (hasHook[to]) {
            ITokenReceiverHook(to).onTokenTransfer(msg.sender, amount);
        }
        return true;
    }
}

contract SweepFactoryReceiveOnlyCollectorTest is SweepFactoryTestBase {
    function test_ReceiveOnlyCollectorReceivesExactFeesWithoutClaimLogic() public {
        ReceiveOnlyCollector platCollector = new ReceiveOnlyCollector();
        ReceiveOnlyCollector opCollector = new ReceiveOnlyCollector();
        SweepFactory f = new SweepFactory(address(platCollector), address(baseUsdc), 6);

        SweepFactory.DepositTerms memory terms1 = _baseTerms(
            MERCHANT_A, address(opCollector), keccak256("ro-1"), 1_000_000, 100, 200, 100_000_000
        );
        address dep1 = f.computeAddress(terms1);
        baseUsdc.mint(dep1, 100_000_000);

        SweepFactory.SweepResult memory r1 = f.sweep(SweepFactory.SweepItem(terms1, 0));
        assertEq(r1.status, f.STATUS_SWEPT());
        assertEq(r1.grossAmount, 100_000_000);
        assertEq(r1.platformFee, 2_000_000); // $1.00 flat + 1.00% of $100
        assertEq(r1.operatorFee, 2_000_000); // 2.00% of $100
        assertEq(r1.netAmount, 96_000_000);
        assertEq(baseUsdc.balanceOf(address(platCollector)), 2_000_000);
        assertEq(baseUsdc.balanceOf(address(opCollector)), 2_000_000);
        assertEq(baseUsdc.balanceOf(MERCHANT_A), 96_000_000);
        assertEq(f.pendingEscrow(address(platCollector)), 0);
        assertEq(f.pendingEscrow(address(opCollector)), 0);
        assertEq(baseUsdc.balanceOf(dep1), 0);

        // Second sweep via sweepMany also pushes exact fees directly to receive-only collectors
        SweepFactory.DepositTerms memory terms2 = _baseTerms(
            MERCHANT_A, address(opCollector), keccak256("ro-2"), 1_000_000, 100, 200, 200_000_000
        );
        address dep2 = f.computeAddress(terms2);
        baseUsdc.mint(dep2, 200_000_000);

        SweepFactory.SweepItem[] memory batch = new SweepFactory.SweepItem[](1);
        batch[0] = SweepFactory.SweepItem(terms2, 0);
        SweepFactory.SweepResult[] memory batchRes = f.sweepMany(batch);
        assertEq(batchRes[0].status, f.STATUS_SWEPT());
        assertEq(batchRes[0].platformFee, 3_000_000); // $1.00 flat + 1.00% of $200
        assertEq(batchRes[0].operatorFee, 4_000_000); // 2.00% of $200
        assertEq(batchRes[0].netAmount, 193_000_000);
        assertEq(baseUsdc.balanceOf(address(platCollector)), 5_000_000);
        assertEq(baseUsdc.balanceOf(address(opCollector)), 6_000_000);
        assertEq(baseUsdc.balanceOf(MERCHANT_A), 289_000_000);
        assertEq(baseUsdc.balanceOf(dep2), 0);
    }

    function test_RevertingOrBlacklistedFeeReceiverDoesNotBlockMerchantNet() public {
        // 1. Blacklisted receive-only collectors defer to pendingEscrow without blocking merchant net
        ReceiveOnlyCollector platCollector = new ReceiveOnlyCollector();
        ReceiveOnlyCollector opCollector = new ReceiveOnlyCollector();
        SweepFactory f = new SweepFactory(address(platCollector), address(baseUsdc), 6);

        SweepFactory.DepositTerms memory terms1 = _baseTerms(
            MERCHANT_A, address(opCollector), keccak256("ro-bl-1"), 1_000_000, 100, 200, 100_000_000
        );
        address dep1 = f.computeAddress(terms1);
        baseUsdc.mint(dep1, 100_000_000);
        baseUsdc.setBlacklisted(address(platCollector), true);
        baseUsdc.setBlacklisted(address(opCollector), true);

        vm.expectEmit(true, true, false, true, address(f));
        emit SweepFactory.FeeTransferDeferred(dep1, address(platCollector), 2_000_000);
        vm.expectEmit(true, true, false, true, address(f));
        emit SweepFactory.FeeTransferDeferred(dep1, address(opCollector), 2_000_000);

        SweepFactory.SweepResult memory r1 = f.sweep(SweepFactory.SweepItem(terms1, 0));
        assertEq(r1.status, f.STATUS_SWEPT());
        assertEq(r1.netAmount, 96_000_000);
        assertEq(baseUsdc.balanceOf(MERCHANT_A), 96_000_000);
        assertEq(f.pendingEscrow(address(platCollector)), 2_000_000);
        assertEq(f.pendingEscrow(address(opCollector)), 2_000_000);
        assertEq(baseUsdc.balanceOf(address(f)), 4_000_000);

        // Unauthorized caller cannot claim another collector's escrow
        vm.prank(MERCHANT_B);
        vm.expectRevert(SweepFactory.NoPendingEscrow.selector);
        f.claimEscrow(MERCHANT_B);

        // Only the beneficiary itself can claim its deferred escrow to an alternate clean address
        vm.prank(address(platCollector));
        uint256 claimed = f.claimEscrow(ALT_COLLECTOR);
        assertEq(claimed, 2_000_000);
        assertEq(baseUsdc.balanceOf(ALT_COLLECTOR), 2_000_000);
        assertEq(f.pendingEscrow(address(platCollector)), 0);

        // 2. Reverting fee receiver hook also defers to pendingEscrow and pays merchant & clean operator in full
        HookedMockToken hooked = new HookedMockToken();
        RevertingFeeReceiver revertingPlat = new RevertingFeeReceiver();
        hooked.setHasHook(address(revertingPlat), true);
        SweepFactory hf = new SweepFactory(address(revertingPlat), address(hooked), 6);

        SweepFactory.DepositTerms memory terms2 = SweepFactory.DepositTerms({
            recipient: MERCHANT_B,
            operatorCollector: OPERATOR_COLLECTOR,
            orderId: keccak256("ro-rev-1"),
            token: address(hooked),
            expectedDecimals: 6,
            flatFeeUsdMicros: 1_000_000,
            platformFeeBps: 100,
            operatorFeeBps: 200,
            minGrossAmount: 50_000_000
        });
        address dep2 = hf.computeAddress(terms2);
        hooked.mint(dep2, 50_000_000);

        SweepFactory.SweepResult memory r2 = hf.sweep(SweepFactory.SweepItem(terms2, 0));
        assertEq(r2.status, hf.STATUS_SWEPT());
        assertEq(r2.platformFee, 1_500_000);
        assertEq(r2.operatorFee, 1_000_000);
        assertEq(r2.netAmount, 47_500_000);
        assertEq(hooked.balanceOf(MERCHANT_B), 47_500_000);
        assertEq(hooked.balanceOf(OPERATOR_COLLECTOR), 1_000_000);
        assertEq(hf.pendingEscrow(address(revertingPlat)), 1_500_000);
        assertEq(hooked.balanceOf(address(hf)), 1_500_000);
        assertEq(hooked.balanceOf(dep2), 0);
    }
}

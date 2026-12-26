// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {SweepFactory} from "../src/SweepFactory.sol";
import {SweepFactoryTestBase} from "./SweepFactoryBase.t.sol";

contract SweepFactoryUnderpaidTest is SweepFactoryTestBase {
    function test_UnderpaidBelowMinGrossRecoveredWithFees() public {
        SweepFactory.DepositTerms memory terms = _baseTerms(
            MERCHANT_A, OPERATOR_COLLECTOR, keccak256("underpaid-base"), 1_000_000, 100, 200, 50_000_000
        );
        address dep = baseFactory.computeAddress(terms);
        baseUsdc.mint(dep, 20_000_000);

        vm.expectRevert(abi.encodeWithSelector(SweepFactory.BelowMinGross.selector, 20_000_000, 50_000_000));
        baseFactory.sweep(SweepFactory.SweepItem(terms, 0));

        vm.prank(MERCHANT_A);
        uint256 recovered = baseFactory.recoverUnderpaid(terms);
        // Exact committed split charged: platform $1 flat + 1% = $1.20,
        // operator 2% = $0.40, merchant net $18.40 (no fee evasion).
        assertEq(recovered, 18_400_000);
        assertEq(baseUsdc.balanceOf(dep), 0);
        assertEq(baseUsdc.balanceOf(MERCHANT_A), 18_400_000);
        assertEq(baseUsdc.balanceOf(PLATFORM_COLLECTOR), 1_200_000);
        assertEq(baseUsdc.balanceOf(OPERATOR_COLLECTOR), 400_000);

        // Also verify 18-decimal BSC USDT underpaid recovery.
        SweepFactory.DepositTerms memory bscT = _bscTerms(
            MERCHANT_A, address(0), keccak256("underpaid-bsc"), 1_000_000, 100, 0, 50 * 1e18
        );
        address bscDep = bscFactory.computeAddress(bscT);
        bscUsdt.mint(bscDep, 12 * 1e18);

        vm.expectRevert(abi.encodeWithSelector(SweepFactory.BelowMinGross.selector, 12 * 1e18, 50 * 1e18));
        bscFactory.sweep(SweepFactory.SweepItem(bscT, 0));

        vm.prank(MERCHANT_A);
        uint256 bscRecovered = bscFactory.recoverUnderpaid(bscT);
        assertEq(bscRecovered, 10_880_000_000_000_000_000);
        assertEq(bscUsdt.balanceOf(bscDep), 0);
        assertEq(bscUsdt.balanceOf(MERCHANT_A), 10_880_000_000_000_000_000);
        assertEq(bscUsdt.balanceOf(PLATFORM_COLLECTOR), 1_120_000_000_000_000_000);
    }

    function test_DustDepositRecoveredInFull() public {
        SweepFactory.DepositTerms memory terms = _baseTerms(
            MERCHANT_A, OPERATOR_COLLECTOR, keccak256("dust-50c"), 1_000_000, 100, 200, 500_000
        );
        address dep = baseFactory.computeAddress(terms);
        baseUsdc.mint(dep, 500_000);

        // Total fees = 1_000_000 flat + 5_000 plat bps + 10_000 op bps = 1_015_000 > 500_000
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.InsufficientForFees.selector, 500_000, 1_015_000));
        baseFactory.sweep(SweepFactory.SweepItem(terms, 0));

        vm.prank(MERCHANT_A);
        uint256 recovered = baseFactory.recoverUnderpaid(terms);
        assertEq(recovered, 500_000);
        assertEq(baseUsdc.balanceOf(dep), 0);
        assertEq(baseUsdc.balanceOf(MERCHANT_A), 500_000);
        assertEq(baseUsdc.balanceOf(PLATFORM_COLLECTOR), 0);
        assertEq(baseUsdc.balanceOf(OPERATOR_COLLECTOR), 0);

        // Single smallest unit (1 micro-USDC) is also recoverable.
        SweepFactory.DepositTerms memory oneUnit = _baseTerms(
            MERCHANT_B, address(0), keccak256("dust-1unit"), 1_000_000, 100, 0, 1
        );
        address oneDep = baseFactory.computeAddress(oneUnit);
        baseUsdc.mint(oneDep, 1);

        vm.prank(MERCHANT_B);
        assertEq(baseFactory.recoverUnderpaid(oneUnit), 1);
        assertEq(baseUsdc.balanceOf(oneDep), 0);
        assertEq(baseUsdc.balanceOf(MERCHANT_B), 1);
    }

    function test_UnderpaidRecoveryOnlyRecipientAndNoRedirect() public {
        SweepFactory.DepositTerms memory committed = _baseTerms(
            MERCHANT_A, OPERATOR_COLLECTOR, keccak256("underpaid-auth"), 1_000_000, 100, 200, 50_000_000
        );
        address dep = baseFactory.computeAddress(committed);
        baseUsdc.mint(dep, 15_000_000);

        // Attacker calling with committed terms is rejected.
        vm.prank(MERCHANT_B);
        vm.expectRevert(SweepFactory.OnlyRecipient.selector);
        baseFactory.recoverUnderpaid(committed);
        assertEq(baseUsdc.balanceOf(dep), 15_000_000);
        assertEq(baseUsdc.balanceOf(MERCHANT_B), 0);

        // Attacker calling with hijacked recipient derives a different empty forwarder.
        SweepFactory.DepositTerms memory hijacked = _baseTerms(
            MERCHANT_B, OPERATOR_COLLECTOR, keccak256("underpaid-auth"), 1_000_000, 100, 200, 50_000_000
        );
        address hijackedDep = baseFactory.computeAddress(hijacked);
        assertTrue(hijackedDep != dep);
        vm.prank(MERCHANT_B);
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.EmptyBalance.selector, hijackedDep));
        baseFactory.recoverUnderpaid(hijacked);
        assertEq(baseUsdc.balanceOf(dep), 15_000_000);

        // Blacklisted recipient still recovers via pull-escrow (never locked).
        baseUsdc.setBlacklisted(MERCHANT_A, true);
        vm.prank(MERCHANT_A);
        uint256 escrowed = baseFactory.recoverUnderpaid(committed);
        // Net after $1.15 platform + $0.30 operator fees is escrowed.
        assertEq(escrowed, 13_550_000);
        assertEq(baseUsdc.balanceOf(dep), 0);
        assertEq(baseFactory.pendingEscrow(MERCHANT_A), 13_550_000);
        vm.prank(MERCHANT_A);
        baseFactory.claimEscrow(ALT_COLLECTOR);
        assertEq(baseUsdc.balanceOf(ALT_COLLECTOR), 13_550_000);
    }

    function test_UnderpaidTopUpThenNormalSweepPaysFlatFeeOnce() public {
        SweepFactory.DepositTerms memory terms = _baseTerms(
            MERCHANT_A, address(0), keccak256("underpaid-topup"), 1_000_000, 100, 0, 50_000_000
        );
        address dep = baseFactory.computeAddress(terms);

        baseUsdc.mint(dep, 20_000_000);
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.BelowMinGross.selector, 20_000_000, 50_000_000));
        baseFactory.sweep(SweepFactory.SweepItem(terms, 0));

        // Top up to exact minGrossAmount threshold.
        baseUsdc.mint(dep, 30_000_000);

        // Now sweepable: fee-free recovery must be refused.
        vm.prank(MERCHANT_A);
        vm.expectRevert(SweepFactory.DepositSweepable.selector);
        baseFactory.recoverUnderpaid(terms);

        // Normal sweep pays $1 flat + $0.50 (1%) = $1.50 once.
        SweepFactory.SweepResult memory res = baseFactory.sweep(SweepFactory.SweepItem(terms, 0));
        assertEq(res.status, baseFactory.STATUS_SWEPT());
        assertEq(res.platformFee, 1_500_000);
        assertEq(res.netAmount, 48_500_000);
        assertEq(baseUsdc.balanceOf(MERCHANT_A), 48_500_000);
        assertEq(baseUsdc.balanceOf(PLATFORM_COLLECTOR), 1_500_000);
        assertEq(baseUsdc.balanceOf(dep), 0);
    }

    function test_RepeatedUnderpaidRecoveryRevertsEmpty() public {
        SweepFactory.DepositTerms memory terms = _baseTerms(
            MERCHANT_A, address(0), keccak256("underpaid-repeat"), 1_000_000, 100, 0, 50_000_000
        );
        address dep = baseFactory.computeAddress(terms);
        baseUsdc.mint(dep, 10_000_000);

        vm.prank(MERCHANT_A);
        assertEq(baseFactory.recoverUnderpaid(terms), 8_900_000);
        assertEq(baseUsdc.balanceOf(MERCHANT_A), 8_900_000);

        vm.prank(MERCHANT_A);
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.EmptyBalance.selector, dep));
        baseFactory.recoverUnderpaid(terms);
        assertEq(baseUsdc.balanceOf(MERCHANT_A), 8_900_000);
    }

    function test_UnderpaidRecoveryZeroBalanceReverts() public {
        SweepFactory.DepositTerms memory terms = _baseTerms(
            MERCHANT_A, address(0), keccak256("underpaid-zero"), 1_000_000, 100, 0, 50_000_000
        );
        address dep = baseFactory.computeAddress(terms);

        vm.prank(MERCHANT_A);
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.EmptyBalance.selector, dep));
        baseFactory.recoverUnderpaid(terms);
    }

    function test_UnderpaidRecoveryBlockedWhenSweepable() public {
        SweepFactory.DepositTerms memory terms = _baseTerms(
            MERCHANT_A, OPERATOR_COLLECTOR, keccak256("underpaid-full"), 1_000_000, 100, 200, 50_000_000
        );
        address dep = baseFactory.computeAddress(terms);
        baseUsdc.mint(dep, 50_000_000);

        vm.prank(MERCHANT_A);
        vm.expectRevert(SweepFactory.DepositSweepable.selector);
        baseFactory.recoverUnderpaid(terms);
        assertEq(baseUsdc.balanceOf(dep), 50_000_000);
        assertEq(baseUsdc.balanceOf(MERCHANT_A), 0);
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {SweepFactory} from "../src/SweepFactory.sol";
import {SweepFactoryTestBase} from "./SweepFactoryBase.t.sol";

/// @notice Issue #6 / C10.E3 + C10.F1: repeat payments to the same deposit address use explicit terms.
contract SweepFactoryRepeatPaymentTest is SweepFactoryTestBase {
    function _assertDifferentTermsCannotSweep(
        SweepFactory.DepositTerms memory altTerms,
        address originalDep,
        uint256 expectedOriginalBal
    ) internal {
        address altDep = baseFactory.computeAddress(altTerms);
        assertTrue(altDep != originalDep);

        SweepFactory.SweepItem memory altItem = SweepFactory.SweepItem(altTerms, 0);
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.EmptyBalance.selector, altDep));
        baseFactory.sweep(altItem);

        SweepFactory.SweepItem[] memory batch = new SweepFactory.SweepItem[](1);
        batch[0] = altItem;
        SweepFactory.SweepResult[] memory res = baseFactory.sweepMany(batch);
        assertEq(res.length, 1);
        assertEq(res[0].forwarder, altDep);
        assertEq(res[0].status, baseFactory.STATUS_EMPTY());
        assertEq(baseUsdc.balanceOf(originalDep), expectedOriginalBal);
    }

    function test_RepeatPayment_SameTermsFullFeesAndMinGrossTopUp() public {
        SweepFactory.DepositTerms memory terms = _baseTerms(
            MERCHANT_A, OPERATOR_COLLECTOR, keccak256("repeat-6-same"), 1_000_000, 100, 200, 50_000_000
        );
        address dep = baseFactory.computeAddress(terms);

        // First payment: $100.00 -> $2.00 platform ($1 flat + $1 1%), $2.00 operator (2%), $96.00 net.
        baseUsdc.mint(dep, 100_000_000);
        SweepFactory.SweepResult memory r1 = baseFactory.sweep(SweepFactory.SweepItem(terms, 0));
        assertEq(r1.status, baseFactory.STATUS_SWEPT());
        assertEq(r1.grossAmount, 100_000_000);
        assertEq(r1.platformFee, 2_000_000);
        assertEq(r1.operatorFee, 2_000_000);
        assertEq(r1.netAmount, 96_000_000);
        assertEq(baseUsdc.balanceOf(dep), 0);

        // Second payment below minGross ($20.00 < $50.00) waits/reverts without moving funds.
        baseUsdc.mint(dep, 20_000_000);
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.BelowMinGross.selector, 20_000_000, 50_000_000));
        baseFactory.sweep(SweepFactory.SweepItem(terms, 0));

        SweepFactory.SweepItem[] memory batch = new SweepFactory.SweepItem[](1);
        batch[0] = SweepFactory.SweepItem(terms, 0);
        SweepFactory.SweepResult[] memory skipped = baseFactory.sweepMany(batch);
        assertEq(skipped[0].status, baseFactory.STATUS_BELOW_MIN_GROSS());
        assertEq(baseUsdc.balanceOf(dep), 20_000_000);

        // Top-up by $30.00 to $50.00 minGross, then sweeps once with full committed flat+bps fees again.
        baseUsdc.mint(dep, 30_000_000);
        SweepFactory.SweepResult memory r2 = baseFactory.sweep(SweepFactory.SweepItem(terms, 0));
        assertEq(r2.status, baseFactory.STATUS_SWEPT());
        assertEq(r2.grossAmount, 50_000_000);
        assertEq(r2.platformFee, 1_500_000); // $1.00 flat + $0.50 (1%)
        assertEq(r2.operatorFee, 1_000_000); // $1.00 (2%)
        assertEq(r2.netAmount, 47_500_000);

        assertEq(baseUsdc.balanceOf(dep), 0);
        assertEq(baseUsdc.balanceOf(PLATFORM_COLLECTOR), 3_500_000);
        assertEq(baseUsdc.balanceOf(OPERATOR_COLLECTOR), 3_000_000);
        assertEq(baseUsdc.balanceOf(MERCHANT_A), 143_500_000);

        // Cannot sweep twice after top-up.
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.EmptyBalance.selector, dep));
        baseFactory.sweep(SweepFactory.SweepItem(terms, 0));
    }

    function test_RepeatPayment_DifferentTermsDeriveDistinctAddressAndCannotSweep() public {
        SweepFactory.DepositTerms memory committed = _baseTerms(
            MERCHANT_A, OPERATOR_COLLECTOR, keccak256("repeat-6-diff"), 1_000_000, 100, 200, 50_000_000
        );
        address dep = baseFactory.computeAddress(committed);
        baseUsdc.mint(dep, 100_000_000);

        // Different recipient
        _assertDifferentTermsCannotSweep(
            _baseTerms(MERCHANT_B, OPERATOR_COLLECTOR, keccak256("repeat-6-diff"), 1_000_000, 100, 200, 50_000_000),
            dep,
            100_000_000
        );
        // Different operator collector
        _assertDifferentTermsCannotSweep(
            _baseTerms(MERCHANT_A, ALT_COLLECTOR, keccak256("repeat-6-diff"), 1_000_000, 100, 200, 50_000_000),
            dep,
            100_000_000
        );
        // Different bps (platform or operator)
        _assertDifferentTermsCannotSweep(
            _baseTerms(MERCHANT_A, OPERATOR_COLLECTOR, keccak256("repeat-6-diff"), 1_000_000, 50, 200, 50_000_000),
            dep,
            100_000_000
        );
        _assertDifferentTermsCannotSweep(
            _baseTerms(MERCHANT_A, OPERATOR_COLLECTOR, keccak256("repeat-6-diff"), 1_000_000, 100, 100, 50_000_000),
            dep,
            100_000_000
        );
        // Different orderId
        _assertDifferentTermsCannotSweep(
            _baseTerms(MERCHANT_A, OPERATOR_COLLECTOR, keccak256("repeat-6-other"), 1_000_000, 100, 200, 50_000_000),
            dep,
            100_000_000
        );

        // Committed terms still sweep the untouched first deposit.
        SweepFactory.SweepResult memory res = baseFactory.sweep(SweepFactory.SweepItem(committed, 0));
        assertEq(res.status, baseFactory.STATUS_SWEPT());
        assertEq(res.netAmount, 96_000_000);
        assertEq(baseUsdc.balanceOf(dep), 0);
    }

    function _assertReplayBalancesUnchanged(address dep) internal view {
        assertEq(baseUsdc.balanceOf(dep), 0);
        assertEq(baseUsdc.balanceOf(MERCHANT_A), 96_000_000);
        assertEq(baseUsdc.balanceOf(PLATFORM_COLLECTOR), 2_000_000);
        assertEq(baseUsdc.balanceOf(OPERATOR_COLLECTOR), 2_000_000);
    }

    function test_RepeatPayment_AttackerReplayOldCalldataGetsEmptyNoDoublePay() public {
        SweepFactory.DepositTerms memory terms = _baseTerms(
            MERCHANT_A, OPERATOR_COLLECTOR, keccak256("repeat-6-replay"), 1_000_000, 100, 200, 50_000_000
        );
        address dep = baseFactory.computeAddress(terms);
        baseUsdc.mint(dep, 100_000_000);

        SweepFactory.SweepItem memory item = SweepFactory.SweepItem(terms, 0);
        bytes memory oldSweepCalldata = abi.encodeCall(SweepFactory.sweep, (item));
        SweepFactory.SweepItem[] memory batch = new SweepFactory.SweepItem[](1);
        batch[0] = item;
        bytes memory oldBatchCalldata = abi.encodeCall(SweepFactory.sweepMany, (batch));

        // Legitimate first sweep succeeds.
        (bool okFirst,) = address(baseFactory).call(oldSweepCalldata);
        assertTrue(okFirst);
        _assertReplayBalancesUnchanged(dep);

        // Attacker replays exact old sweep() calldata -> reverts EmptyBalance, no double-pay.
        address attacker = address(0xBAD1);
        {
            vm.prank(attacker);
            (bool okReplay, bytes memory retReplay) = address(baseFactory).call(oldSweepCalldata);
            assertFalse(okReplay);
            assertEq(retReplay, abi.encodeWithSelector(SweepFactory.EmptyBalance.selector, dep));
        }

        // Attacker replays exact old sweepMany() calldata -> STATUS_EMPTY, zero amounts, no double-pay.
        {
            vm.prank(attacker);
            (bool okBatchReplay, bytes memory retBatch) = address(baseFactory).call(oldBatchCalldata);
            assertTrue(okBatchReplay);
            SweepFactory.SweepResult[] memory results = abi.decode(retBatch, (SweepFactory.SweepResult[]));
            assertEq(results.length, 1);
            assertEq(results[0].forwarder, dep);
            assertEq(results[0].status, baseFactory.STATUS_EMPTY());
            assertEq(results[0].grossAmount, 0);
            assertEq(results[0].platformFee, 0);
            assertEq(results[0].operatorFee, 0);
            assertEq(results[0].netAmount, 0);
        }

        // Attacker submitting invalid terms in sweepMany() gets STATUS_FAILED.
        {
            SweepFactory.SweepItem[] memory badBatch = new SweepFactory.SweepItem[](1);
            badBatch[0] = SweepFactory.SweepItem(
                _baseTerms(MERCHANT_A, address(0), keccak256("repeat-6-replay"), 0, 0, 0, 50_000_000), 0
            );
            vm.prank(attacker);
            SweepFactory.SweepResult[] memory badRes = baseFactory.sweepMany(badBatch);
            assertEq(badRes[0].status, baseFactory.STATUS_FAILED());
        }

        // Balances remain untouched after all attacker replays.
        _assertReplayBalancesUnchanged(dep);
    }
}

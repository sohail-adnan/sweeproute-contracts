// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {SweepFactory} from "../src/SweepFactory.sol";
import {SweepFactoryTestBase} from "./SweepFactoryBase.t.sol";

contract SweepFactoryPartialPaymentsTest is SweepFactoryTestBase {
    /// @notice C10.E3: multiple partial deposits to the same address before sweep
    ///         accumulate and pay the flat fee exactly once + bps on total gross.
    function test_PartialDepositsMultiInstallmentChargesFlatOnceAndExactSplits() public {
        SweepFactory.DepositTerms memory terms = _baseTerms(
            MERCHANT_A, OPERATOR_COLLECTOR, keccak256("c10-e3-multi"), 1_000_000, 100, 250, 100_000_000
        );
        address dep = baseFactory.computeAddress(terms);

        baseUsdc.mint(dep, 25_000_000);
        baseUsdc.mint(dep, 35_000_000);
        baseUsdc.mint(dep, 60_000_000);

        SweepFactory.SweepResult memory res = baseFactory.sweep(SweepFactory.SweepItem(terms, 0));
        assertEq(res.status, baseFactory.STATUS_SWEPT());
        assertEq(res.grossAmount, 120_000_000);
        assertEq(res.platformFee, 2_200_000); // $1.00 flat once + 1.00% of $120 ($1.20)
        assertEq(res.operatorFee, 3_000_000); // 2.50% of $120 ($3.00)
        assertEq(res.netAmount, 114_800_000);
        assertEq(res.platformFee + res.operatorFee + res.netAmount, res.grossAmount);
        assertEq(baseUsdc.balanceOf(PLATFORM_COLLECTOR), 2_200_000);
        assertEq(baseUsdc.balanceOf(OPERATOR_COLLECTOR), 3_000_000);
        assertEq(baseUsdc.balanceOf(MERCHANT_A), 114_800_000);
        assertEq(baseUsdc.balanceOf(dep), 0);

        // 18-decimal token: 3 partials, ceiling bps on total gross + single $1 flat fee.
        SweepFactory.DepositTerms memory bscTerms = _bscTerms(
            MERCHANT_B, OPERATOR_COLLECTOR, keccak256("c10-e3-bsc"), 1_000_000, 100, 200, 100 * 1e18
        );
        address bscDep = bscFactory.computeAddress(bscTerms);
        bscUsdt.mint(bscDep, 30 * 1e18);
        bscUsdt.mint(bscDep, 30 * 1e18);
        bscUsdt.mint(bscDep, 40 * 1e18 + 1);

        SweepFactory.SweepResult memory bscRes = bscFactory.sweep(SweepFactory.SweepItem(bscTerms, 0));
        assertEq(bscRes.grossAmount, 100 * 1e18 + 1);
        // ceil((100e18 + 1) * 100 / 10000) = 1e18 + 1; + 1e18 flat = 2e18 + 1
        assertEq(bscRes.platformFee, 2 * 1e18 + 1);
        // ceil((100e18 + 1) * 200 / 10000) = 2e18 + 1
        assertEq(bscRes.operatorFee, 2 * 1e18 + 1);
        assertEq(bscRes.netAmount, 96 * 1e18 - 1);
        assertEq(bscUsdt.balanceOf(MERCHANT_B), 96 * 1e18 - 1);
    }

    /// @notice C10.F1: sweep attempts between partials below minGross fail and
    ///         do not consume or charge the flat fee.
    function test_SweepAttemptBetweenPartialsDoesNotConsumeFlatFee() public {
        SweepFactory.DepositTerms memory terms = _baseTerms(
            MERCHANT_A, OPERATOR_COLLECTOR, keccak256("c10-f1-between"), 1_000_000, 100, 200, 100_000_000
        );
        address dep = baseFactory.computeAddress(terms);
        SweepFactory.SweepItem[] memory batch = new SweepFactory.SweepItem[](1);
        batch[0] = SweepFactory.SweepItem(terms, 0);

        // Partial 1: $30 < $100 minGross
        baseUsdc.mint(dep, 30_000_000);
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.BelowMinGross.selector, 30_000_000, 100_000_000));
        baseFactory.sweep(batch[0]);
        SweepFactory.SweepResult[] memory r1 = baseFactory.sweepMany(batch);
        assertEq(r1[0].status, baseFactory.STATUS_BELOW_MIN_GROSS());
        assertEq(r1[0].platformFee, 0);
        assertEq(baseUsdc.balanceOf(dep), 30_000_000);
        assertEq(baseUsdc.balanceOf(PLATFORM_COLLECTOR), 0);

        // Partial 2: +$40 -> $70 < $100 minGross
        baseUsdc.mint(dep, 40_000_000);
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.BelowMinGross.selector, 70_000_000, 100_000_000));
        baseFactory.sweep(batch[0]);
        SweepFactory.SweepResult[] memory r2 = baseFactory.sweepMany(batch);
        assertEq(r2[0].status, baseFactory.STATUS_BELOW_MIN_GROSS());
        assertEq(baseUsdc.balanceOf(dep), 70_000_000);
        assertEq(baseUsdc.balanceOf(PLATFORM_COLLECTOR), 0);
        assertEq(baseUsdc.balanceOf(OPERATOR_COLLECTOR), 0);
        assertEq(baseUsdc.balanceOf(MERCHANT_A), 0);

        // Partial 3: +$30 -> $100 == minGross -> sweeps once with single flat fee
        baseUsdc.mint(dep, 30_000_000);
        SweepFactory.SweepResult memory r3 = baseFactory.sweep(batch[0]);
        assertEq(r3.status, baseFactory.STATUS_SWEPT());
        assertEq(r3.platformFee, 2_000_000);
        assertEq(r3.operatorFee, 2_000_000);
        assertEq(r3.netAmount, 96_000_000);
        assertEq(baseUsdc.balanceOf(PLATFORM_COLLECTOR), 2_000_000);
        assertEq(baseUsdc.balanceOf(OPERATOR_COLLECTOR), 2_000_000);
        assertEq(baseUsdc.balanceOf(MERCHANT_A), 96_000_000);
        assertEq(baseUsdc.balanceOf(dep), 0);
    }

    /// @notice C10.E3: after a sweep completes, a new partial cycle to the same
    ///         address waits below minGross (boundary minGross - 1) and charges flat again.
    function test_PartialCycleBoundaryAfterSweepChargesFlatAgain() public {
        SweepFactory.DepositTerms memory terms = _baseTerms(
            MERCHANT_A, OPERATOR_COLLECTOR, keccak256("c10-e3-cycle"), 1_000_000, 100, 200, 50_000_000
        );
        address dep = baseFactory.computeAddress(terms);

        // Cycle 1: two partials reaching exact minGross ($50)
        baseUsdc.mint(dep, 20_000_000);
        baseUsdc.mint(dep, 30_000_000);
        SweepFactory.SweepResult memory c1 = baseFactory.sweep(SweepFactory.SweepItem(terms, 0));
        assertEq(c1.platformFee, 1_500_000);
        assertEq(c1.operatorFee, 1_000_000);
        assertEq(c1.netAmount, 47_500_000);
        assertEq(baseUsdc.balanceOf(dep), 0);

        // Cycle 2: partials up to minGross - 1 must revert BelowMinGross
        baseUsdc.mint(dep, 25_000_000);
        baseUsdc.mint(dep, 24_999_999);
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.BelowMinGross.selector, 49_999_999, 50_000_000));
        baseFactory.sweep(SweepFactory.SweepItem(terms, 0));
        assertEq(baseUsdc.balanceOf(PLATFORM_COLLECTOR), 1_500_000);
        assertEq(baseUsdc.balanceOf(OPERATOR_COLLECTOR), 1_000_000);
        assertEq(baseUsdc.balanceOf(MERCHANT_A), 47_500_000);

        // Top up by 1 unit to exact minGross boundary -> new sweep charges flat again
        baseUsdc.mint(dep, 1);
        SweepFactory.SweepResult memory c2 = baseFactory.sweep(SweepFactory.SweepItem(terms, 0));
        assertEq(c2.status, baseFactory.STATUS_SWEPT());
        assertEq(c2.grossAmount, 50_000_000);
        assertEq(c2.platformFee, 1_500_000);
        assertEq(c2.operatorFee, 1_000_000);
        assertEq(c2.netAmount, 47_500_000);
        assertEq(baseUsdc.balanceOf(PLATFORM_COLLECTOR), 3_000_000);
        assertEq(baseUsdc.balanceOf(OPERATOR_COLLECTOR), 2_000_000);
        assertEq(baseUsdc.balanceOf(MERCHANT_A), 95_000_000);
        assertEq(baseUsdc.balanceOf(dep), 0);
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {console2} from "forge-std/Test.sol";
import {SweepFactory, DepositForwarder} from "../src/SweepFactory.sol";
import {DeploySweepFactory} from "../script/Deploy.s.sol";
import {MockToken, ReentrantMockToken, SweepFactoryTestBase} from "./SweepFactoryBase.t.sol";

contract SweepFactoryFeesTest is SweepFactoryTestBase {
    function test_SmallPaymentsNeverSeized() public {
        SweepFactory.DepositTerms memory t1 = _baseTerms(MERCHANT_A, address(0), keccak256("s1"), 1_000_000, 100, 0, 500_000);
        address d1 = baseFactory.computeAddress(t1);
        baseUsdc.mint(d1, 500_000);

        vm.expectRevert(abi.encodeWithSelector(SweepFactory.InsufficientForFees.selector, 500_000, 1_005_000));
        baseFactory.sweep(SweepFactory.SweepItem(t1, 0));
        assertEq(baseUsdc.balanceOf(d1), 500_000);
        assertEq(baseUsdc.balanceOf(PLATFORM_COLLECTOR), 0);

        SweepFactory.DepositTerms memory t2 = _baseTerms(MERCHANT_A, address(0), keccak256("s2"), 1_000_000, 100, 0, 1_010_000);
        address d2 = baseFactory.computeAddress(t2);
        baseUsdc.mint(d2, 1_010_000);

        vm.expectRevert(abi.encodeWithSelector(SweepFactory.InsufficientForFees.selector, 1_010_000, 1_010_100));
        baseFactory.sweep(SweepFactory.SweepItem(t2, 0));
        assertEq(baseUsdc.balanceOf(d2), 1_010_000);
    }

    function test_PartialPaymentsBlockedUntilMinGrossReached() public {
        SweepFactory.DepositTerms memory terms = _baseTerms(
            MERCHANT_A, address(0), keccak256("partial-100"), 1_000_000, 100, 0, 100_000_000
        );
        address dep = baseFactory.computeAddress(terms);
        baseUsdc.mint(dep, 40_000_000);

        vm.expectRevert(abi.encodeWithSelector(SweepFactory.BelowMinGross.selector, 40_000_000, 100_000_000));
        baseFactory.sweep(SweepFactory.SweepItem(terms, 0));

        baseUsdc.mint(dep, 60_000_000);
        SweepFactory.SweepResult memory res = baseFactory.sweep(SweepFactory.SweepItem(terms, 0));
        assertEq(res.status, baseFactory.STATUS_SWEPT());
        assertEq(res.platformFee, 2_000_000);
        assertEq(res.netAmount, 98_000_000);
        assertEq(baseUsdc.balanceOf(MERCHANT_A), 98_000_000);
    }

    function test_PartialPaymentsPayFlatFeeOnce() public {
        // minGrossAmount = 0 MUST be rejected (prevents repeated flat fee on instalments)
        SweepFactory.DepositTerms memory noMin = _baseTerms(
            MERCHANT_A, address(0), keccak256("no-min"), 1_000_000, 100, 0, 0
        );
        vm.expectRevert(SweepFactory.MinGrossRequired.selector);
        baseFactory.validateTerms(noMin);

        // Two $50 instalments on a $100 order pay the $1.00 flat fee ONCE total.
        SweepFactory.DepositTerms memory terms = _baseTerms(
            MERCHANT_A, address(0), keccak256("inst-100"), 1_000_000, 100, 0, 100_000_000
        );
        address dep = baseFactory.computeAddress(terms);
        baseUsdc.mint(dep, 50_000_000);
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.BelowMinGross.selector, 50_000_000, 100_000_000));
        baseFactory.sweep(SweepFactory.SweepItem(terms, 0));
        baseUsdc.mint(dep, 50_000_000);
        SweepFactory.SweepResult memory res = baseFactory.sweep(SweepFactory.SweepItem(terms, 0));
        assertEq(res.platformFee, 2_000_000); // $1 flat + $1 (1%), NOT $2 flat
        assertEq(res.netAmount, 98_000_000);
    }

    function test_SecondPaymentFeeBehaviour() public {
        SweepFactory.DepositTerms memory terms = _baseTerms(
            MERCHANT_A, OPERATOR_COLLECTOR, keccak256("repeat-pay"), 1_000_000, 100, 200, 50_000_000
        );
        address dep = baseFactory.computeAddress(terms);

        baseUsdc.mint(dep, 50_000_000);
        SweepFactory.SweepResult memory r1 = baseFactory.sweep(SweepFactory.SweepItem(terms, 0));
        assertEq(r1.platformFee, 1_500_000);
        assertEq(r1.operatorFee, 1_000_000);
        assertEq(r1.netAmount, 47_500_000);

        // Second payment below minGross waits safely until topped up.
        baseUsdc.mint(dep, 20_000_000);
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.BelowMinGross.selector, 20_000_000, 50_000_000));
        baseFactory.sweep(SweepFactory.SweepItem(terms, 0));

        baseUsdc.mint(dep, 30_000_000);
        SweepFactory.SweepResult memory r2 = baseFactory.sweep(SweepFactory.SweepItem(terms, 0));
        assertEq(r2.platformFee, 1_500_000);
        assertEq(r2.operatorFee, 1_000_000);
        assertEq(r2.netAmount, 47_500_000);
        assertEq(baseUsdc.balanceOf(MERCHANT_A), 95_000_000);
    }

    function test_OperatorFeeCannotBeBypassedBySweeper() public {
        SweepFactory.DepositTerms memory committed = _bscTerms(
            MERCHANT_A, OPERATOR_COLLECTOR, keccak256("op-locked"), 1_000_000, 100, 250, 100 * 1e18
        );
        address dep = bscFactory.computeAddress(committed);
        bscUsdt.mint(dep, 100 * 1e18);

        // Sweeper tries passing address(0) operator + 0 bps -> derives DIFFERENT (empty) address!
        SweepFactory.DepositTerms memory tampered = _bscTerms(
            MERCHANT_A, address(0), keccak256("op-locked"), 1_000_000, 100, 0, 100 * 1e18
        );
        address tamperedDep = bscFactory.computeAddress(tampered);
        assertTrue(tamperedDep != dep);
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.EmptyBalance.selector, tamperedDep));
        bscFactory.sweep(SweepFactory.SweepItem(tampered, 0));

        SweepFactory.SweepResult memory res = bscFactory.sweep(SweepFactory.SweepItem(committed, 0));
        assertEq(res.platformFee, 2 * 1e18);
        assertEq(res.operatorFee, 25 * 1e17);
        assertEq(res.netAmount, 955 * 1e17);
        assertEq(bscUsdt.balanceOf(OPERATOR_COLLECTOR), 25 * 1e17);
    }

    function test_ZeroFeeTermsRejected() public {
        SweepFactory.DepositTerms memory zeroPlat = _baseTerms(
            MERCHANT_A, address(0), keccak256("zf-1"), 0, 0, 0, 50_000_000
        );
        vm.expectRevert(SweepFactory.ZeroFeeTerms.selector);
        baseFactory.validateTerms(zeroPlat);
        vm.expectRevert(SweepFactory.ZeroFeeTerms.selector);
        baseFactory.sweep(SweepFactory.SweepItem(zeroPlat, 0));

        SweepFactory.DepositTerms memory zeroOp = _baseTerms(
            MERCHANT_A, OPERATOR_COLLECTOR, keccak256("zf-2"), 1_000_000, 100, 0, 50_000_000
        );
        vm.expectRevert(SweepFactory.ZeroOperatorFee.selector);
        baseFactory.validateTerms(zeroOp);
    }

    function test_SweepAlwaysPaysPlatformAndOperator() public {
        SweepFactory.DepositTerms memory terms = _baseTerms(
            MERCHANT_A, OPERATOR_COLLECTOR, keccak256("always-pay"), 1_000_000, 100, 200, 50_000_000
        );
        address dep = baseFactory.computeAddress(terms);
        baseUsdc.mint(dep, 50_000_000);

        SweepFactory.SweepResult memory res = baseFactory.sweep(SweepFactory.SweepItem(terms, 0));
        assertGt(res.platformFee, 0);
        assertGt(res.operatorFee, 0);
        assertGt(res.netAmount, 0);
        assertEq(baseUsdc.balanceOf(PLATFORM_COLLECTOR), res.platformFee);
        assertEq(baseUsdc.balanceOf(OPERATOR_COLLECTOR), res.operatorFee);
        assertEq(baseUsdc.balanceOf(MERCHANT_A), res.netAmount);
    }

    /// @notice C7.E2 / C7.F2 (issue #3): tiny bps/flat fees round up to the
    ///         1-unit minimum instead of zero; dust that cannot pay the
    ///         minimum and still leave net > 0 is refused untouched.
    function test_FeeRoundingNeverZeroesPlatformOrOperator() public {
        // Quote path: 1 bp of 5_000 units is exactly 0.5 units for both
        // platform and operator; floor rounding would zero both fees.
        SweepFactory.Quote memory q = baseFactory.quoteSplit(5_000, 0, 1, OPERATOR_COLLECTOR, 1);
        assertTrue(q.sweepable);
        assertEq(q.platformBpsFee, 1);
        assertEq(q.platformFee, 1);
        assertEq(q.operatorFee, 1);
        assertEq(q.netAmount, 4_998);
        assertEq(q.platformFee + q.operatorFee + q.netAmount, 5_000);

        // Zero-fee terms are refused by the quote, never a zero-fee split.
        SweepFactory.Quote memory zeroPlat = baseFactory.quoteSplit(100_000, 0, 0, address(0), 0);
        assertFalse(zeroPlat.sweepable);
        assertEq(zeroPlat.netAmount, 0);
        SweepFactory.Quote memory zeroOp = baseFactory.quoteSplit(100_000, 0, 100, OPERATOR_COLLECTOR, 0);
        assertFalse(zeroOp.sweepable);
        assertEq(zeroOp.netAmount, 0);

        // Flat fee on a low-decimals token: $0.000001 on a 2-dec token is
        // 0.0001 units; it must round up to the 1-unit minimum, not zero.
        MockToken twoDec = new MockToken("TwoDec", 2, false);
        SweepFactory twoDecFactory = new SweepFactory(PLATFORM_COLLECTOR, address(twoDec), 2);
        assertEq(twoDecFactory.computeFlatFee(1), 1);
        SweepFactory.Quote memory flatQ = twoDecFactory.quoteSplit(100, 1, 0, address(0), 0);
        assertTrue(flatQ.sweepable);
        assertEq(flatQ.platformFlatFee, 1);
        assertEq(flatQ.platformFee, 1);
        assertEq(flatQ.netAmount, 99);

        // Production sweep path: the same dust amounts actually pay out.
        SweepFactory.DepositTerms memory dust = _baseTerms(
            MERCHANT_A, OPERATOR_COLLECTOR, keccak256("dust-fee"), 0, 1, 1, 5_000
        );
        address dustDep = baseFactory.computeAddress(dust);
        baseUsdc.mint(dustDep, 5_000);
        SweepFactory.SweepResult memory dustRes = baseFactory.sweep(SweepFactory.SweepItem(dust, 0));
        assertEq(dustRes.status, baseFactory.STATUS_SWEPT());
        assertEq(dustRes.platformFee, 1);
        assertEq(dustRes.operatorFee, 1);
        assertEq(dustRes.netAmount, 4_998);
        assertEq(baseUsdc.balanceOf(PLATFORM_COLLECTOR), 1);
        assertEq(baseUsdc.balanceOf(OPERATOR_COLLECTOR), 1);
        assertEq(baseUsdc.balanceOf(MERCHANT_A), 4_998);

        // Dust too small to pay both minimums and leave net > 0 is refused
        // with the balance untouched, then sweeps after a top-up.
        SweepFactory.DepositTerms memory tiny = _baseTerms(
            MERCHANT_B, OPERATOR_COLLECTOR, keccak256("tiny-fee"), 0, 100, 1_500, 1
        );
        address tinyDep = baseFactory.computeAddress(tiny);
        baseUsdc.mint(tinyDep, 2);
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.InsufficientForFees.selector, 2, 2));
        baseFactory.sweep(SweepFactory.SweepItem(tiny, 0));
        assertEq(baseUsdc.balanceOf(tinyDep), 2);

        SweepFactory.SweepItem[] memory batch = new SweepFactory.SweepItem[](1);
        batch[0] = SweepFactory.SweepItem(tiny, 0);
        SweepFactory.SweepResult[] memory batchRes = baseFactory.sweepMany(batch);
        assertEq(batchRes[0].status, baseFactory.STATUS_INSUFFICIENT_FOR_FEES());
        assertEq(baseUsdc.balanceOf(tinyDep), 2);

        baseUsdc.mint(tinyDep, 98);
        SweepFactory.SweepResult memory tinyRes = baseFactory.sweep(SweepFactory.SweepItem(tiny, 0));
        assertEq(tinyRes.status, baseFactory.STATUS_SWEPT());
        assertEq(tinyRes.platformFee, 1);
        assertEq(tinyRes.operatorFee, 15);
        assertEq(tinyRes.netAmount, 84);
        assertEq(tinyRes.platformFee + tinyRes.operatorFee + tinyRes.netAmount, 100);
    }

    /// @notice C7.E2 / C7.I1 (issue #3): across all amounts/bps within caps,
    ///         a sweepable quote never has a zero charged fee and always
    ///         splits the gross exactly.
    function testFuzz_QuoteSplit_FeeRoundingNeverZero(
        uint96 amount,
        uint32 flatMicros,
        uint16 platformBps,
        uint16 operatorBps,
        bool hasOperator
    ) public view {
        flatMicros = uint32(bound(flatMicros, 0, baseFactory.MAX_PLATFORM_FLAT_USD_MICROS()));
        platformBps = uint16(bound(platformBps, 0, baseFactory.MAX_PLATFORM_FEE_BPS()));
        operatorBps = uint16(bound(operatorBps, 0, baseFactory.MAX_OPERATOR_FEE_BPS()));
        address operatorCollector = hasOperator ? OPERATOR_COLLECTOR : address(0);
        if (!hasOperator) operatorBps = 0;

        SweepFactory.Quote memory q = baseFactory.quoteSplit(
            amount, flatMicros, platformBps, operatorCollector, operatorBps
        );

        bool zeroFeeTerms = (flatMicros == 0 && platformBps == 0)
            || (hasOperator && operatorBps == 0);
        if (q.sweepable) {
            assertFalse(zeroFeeTerms);
            assertGt(q.platformFee, 0);
            assertGt(q.netAmount, 0);
            assertEq(q.platformFee + q.operatorFee + q.netAmount, amount);
            if (flatMicros > 0) assertGt(q.platformFlatFee, 0);
            if (platformBps > 0) assertGt(q.platformBpsFee, 0);
            if (hasOperator) assertGt(q.operatorFee, 0);
            // Rounding is up by less than one unit, never down to zero and
            // never more than the exact fee plus the 1-unit minimum.
            assertLe(q.platformBpsFee, (uint256(amount) * platformBps) / 10_000 + 1);
            assertLe(q.operatorFee, (uint256(amount) * operatorBps) / 10_000 + 1);
        } else {
            assertEq(q.netAmount, 0);
            // Refusal only for a stated reason: empty, zero-fee terms, or
            // fees would leave no positive merchant net.
            assertTrue(
                amount == 0 || zeroFeeTerms || q.platformFee + q.operatorFee >= amount
            );
        }
    }

}

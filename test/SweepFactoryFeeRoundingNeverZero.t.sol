// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {SweepFactory} from "../src/SweepFactory.sol";
import {SweepFactoryTestBase} from "./SweepFactoryBase.t.sol";

/// @notice C7.E3 (issue #3): fee rounding never makes platform fee zero across
///         6- and 18-decimal tokens, bps tiers 100..10, and $1.00 flat fee.
contract SweepFactoryFeeRoundingNeverZeroTest is SweepFactoryTestBase {
    function _expectedCeilBps(uint256 gross, uint16 bps) internal pure returns (uint256) {
        if (gross == 0 || bps == 0) return 0;
        return (gross * bps + 9_999) / 10_000;
    }

    function _bpsTier(uint8 idx) internal pure returns (uint16) {
        if (idx == 0) return 100;
        if (idx == 1) return 75;
        if (idx == 2) return 50;
        if (idx == 3) return 25;
        return 10;
    }

    /// @notice C7.E3: sweepable gross across 6/18 decimals, bps tiers 100..10,
    ///         and $1.00 flat fee always yields platformFee = flat + ceil(bps),
    ///         platformFee > 0, platformFee < gross, and exact merchant net.
    function test_FeeRoundingNeverZero_Decimals6And18_TiersAndFlat() public {
        uint16[5] memory tiers = [uint16(100), 75, 50, 25, 10];
        uint256[2] memory grosses6 = [uint256(10_000_000), uint256(1_500_003)];
        uint256[2] memory grosses18 = [uint256(10 * 1e18), uint256(15 * 1e17 + 3)];

        for (uint256 i = 0; i < tiers.length; i++) {
            uint16 bps = tiers[i];
            for (uint256 g = 0; g < 2; g++) {
                // 6-decimal USDC with $1 flat and bps-only
                _assertQuoteExact(baseFactory, grosses6[g], 1_000_000, bps, 1_000_000);
                _assertQuoteExact(baseFactory, grosses6[g], 0, bps, 0);

                // 18-decimal USDT with $1 flat and bps-only
                _assertQuoteExact(bscFactory, grosses18[g], 1_000_000, bps, 1e18);
                _assertQuoteExact(bscFactory, grosses18[g], 0, bps, 0);
            }
        }

        // End-to-end sweep check on 6-dec and 18-dec with $1 flat + 10 bps
        SweepFactory.DepositTerms memory t6 = _baseTerms(
            MERCHANT_A, address(0), keccak256("c7e3-sweep-6"), 1_000_000, 10, 0, 10_000_000
        );
        address dep6 = baseFactory.computeAddress(t6);
        baseUsdc.mint(dep6, 10_000_001);
        SweepFactory.SweepResult memory r6 = baseFactory.sweep(SweepFactory.SweepItem(t6, 0));
        assertEq(r6.status, baseFactory.STATUS_SWEPT());
        assertEq(r6.platformFee, 1_000_000 + 10_001); // $1 + ceil(10_000_001 * 10 / 10_000)
        assertEq(r6.netAmount, 10_000_001 - r6.platformFee);
        assertEq(baseUsdc.balanceOf(PLATFORM_COLLECTOR), r6.platformFee);
        assertEq(baseUsdc.balanceOf(MERCHANT_A), r6.netAmount);

        SweepFactory.DepositTerms memory t18 = _bscTerms(
            MERCHANT_B, address(0), keccak256("c7e3-sweep-18"), 1_000_000, 10, 0, 10 * 1e18
        );
        address dep18 = bscFactory.computeAddress(t18);
        uint256 gross18 = 10 * 1e18 + 1;
        bscUsdt.mint(dep18, gross18);
        SweepFactory.SweepResult memory r18 = bscFactory.sweep(SweepFactory.SweepItem(t18, 0));
        assertEq(r18.status, bscFactory.STATUS_SWEPT());
        assertEq(r18.platformFee, 1e18 + 1e16 + 1); // $1 + ceil((10e18 + 1) * 10 / 10_000)
        assertEq(r18.netAmount, gross18 - r18.platformFee);
        assertEq(bscUsdt.balanceOf(PLATFORM_COLLECTOR), r18.platformFee);
        assertEq(bscUsdt.balanceOf(MERCHANT_B), r18.netAmount);
    }

    function _assertQuoteExact(
        SweepFactory factory,
        uint256 gross,
        uint32 flatMicros,
        uint16 bps,
        uint256 expectedFlat
    ) internal view {
        SweepFactory.Quote memory q = factory.quoteSplit(gross, flatMicros, bps, address(0), 0);
        uint256 expectedBps = _expectedCeilBps(gross, bps);
        assertTrue(q.sweepable);
        assertEq(q.platformFlatFee, expectedFlat);
        assertEq(q.platformBpsFee, expectedBps);
        assertEq(q.platformFee, expectedFlat + expectedBps);
        assertGt(q.platformFee, 0);
        assertLt(q.platformFee, gross);
        assertEq(q.netAmount, gross - q.platformFee);
    }

    /// @notice C7.E3: rounding boundary (gross*bps divisible vs +1 wei) and
    ///         tiny gross where fees >= gross is unsweepable / reverts.
    function test_FeeRoundingNeverZero_BoundaryAndTinyGross() public {
        // Boundary: gross * bps divisible by 10_000 vs +1 wei (6-dec and 18-dec)
        // 1_000 * 10 = 10_000 -> ceil = 1; 1_001 * 10 = 10_010 -> ceil = 2
        SweepFactory.Quote memory q6Exact = baseFactory.quoteSplit(1_000, 0, 10, address(0), 0);
        SweepFactory.Quote memory q6Plus1 = baseFactory.quoteSplit(1_001, 0, 10, address(0), 0);
        assertEq(q6Exact.platformFee, 1);
        assertEq(q6Exact.netAmount, 999);
        assertEq(q6Plus1.platformFee, 2);
        assertEq(q6Plus1.netAmount, 999);

        // With $1 flat fee on 18-dec: 1e18 * 10 = 10e18 (divisible), +1 wei steps by 1
        SweepFactory.Quote memory q18Exact = bscFactory.quoteSplit(2 * 1e18, 1_000_000, 10, address(0), 0);
        SweepFactory.Quote memory q18Plus1 = bscFactory.quoteSplit(2 * 1e18 + 1, 1_000_000, 10, address(0), 0);
        assertEq(q18Exact.platformBpsFee, 2 * 1e15);
        assertEq(q18Exact.platformFee, 1e18 + 2 * 1e15);
        assertEq(q18Plus1.platformBpsFee, 2 * 1e15 + 1);
        assertEq(q18Plus1.platformFee, 1e18 + 2 * 1e15 + 1);

        // 1 wei gross with bps=10 rounds up to 1 wei fee (>= gross), so unsweepable
        SweepFactory.Quote memory q1Wei6 = baseFactory.quoteSplit(1, 0, 10, address(0), 0);
        assertFalse(q1Wei6.sweepable);
        assertEq(q1Wei6.platformFee, 1);
        assertEq(q1Wei6.netAmount, 0);

        SweepFactory.Quote memory q1Wei18 = bscFactory.quoteSplit(1, 0, 10, address(0), 0);
        assertFalse(q1Wei18.sweepable);
        assertEq(q1Wei18.platformFee, 1);
        assertEq(q1Wei18.netAmount, 0);

        // Tiny gross with $1 flat + 100 bps where fees >= gross reverts InsufficientForFees
        SweepFactory.DepositTerms memory tiny6 = _baseTerms(
            MERCHANT_A, address(0), keccak256("c7e3-tiny-6"), 1_000_000, 100, 0, 1
        );
        address dep6 = baseFactory.computeAddress(tiny6);
        baseUsdc.mint(dep6, 1_010_000);
        SweepFactory.Quote memory tinyQ6 = baseFactory.quoteSplit(1_010_000, 1_000_000, 100, address(0), 0);
        assertFalse(tinyQ6.sweepable);
        assertEq(tinyQ6.netAmount, 0);
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.InsufficientForFees.selector, 1_010_000, 1_010_100));
        baseFactory.sweep(SweepFactory.SweepItem(tiny6, 0));
        assertEq(baseUsdc.balanceOf(dep6), 1_010_000);
        assertEq(baseUsdc.balanceOf(PLATFORM_COLLECTOR), 0);

        SweepFactory.DepositTerms memory tiny18 = _bscTerms(
            MERCHANT_B, address(0), keccak256("c7e3-tiny-18"), 1_000_000, 100, 0, 1
        );
        address dep18 = bscFactory.computeAddress(tiny18);
        uint256 gross18 = 1e18;
        bscUsdt.mint(dep18, gross18);
        SweepFactory.Quote memory tinyQ18 = bscFactory.quoteSplit(gross18, 1_000_000, 100, address(0), 0);
        assertFalse(tinyQ18.sweepable);
        assertEq(tinyQ18.netAmount, 0);
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.InsufficientForFees.selector, gross18, 1e18 + 1e16));
        bscFactory.sweep(SweepFactory.SweepItem(tiny18, 0));
        assertEq(bscUsdt.balanceOf(dep18), gross18);
        assertEq(bscUsdt.balanceOf(PLATFORM_COLLECTOR), 0);
    }

    /// @notice C7.E3: bounded fuzz across 6/18 decimals, bps tiers 100..10,
    ///         $1 flat fee, and optional operator fee.
    function testFuzz_FeeRoundingNeverZero_Decimals6And18(
        uint96 gross,
        uint8 tierIdx,
        bool use18Dec,
        bool withFlat,
        uint16 opBps
    ) public view {
        uint16 platBps = _bpsTier(uint8(bound(tierIdx, 0, 4)));
        opBps = uint16(bound(opBps, 0, 1_500));

        SweepFactory.Quote memory q = (use18Dec ? bscFactory : baseFactory).quoteSplit(
            gross,
            withFlat ? 1_000_000 : 0,
            platBps,
            opBps > 0 ? OPERATOR_COLLECTOR : address(0),
            opBps
        );

        uint256 expectedFlat = withFlat ? (use18Dec ? 1e18 : 1_000_000) : 0;
        assertEq(q.platformFlatFee, expectedFlat);
        assertEq(q.platformBpsFee, _expectedCeilBps(gross, platBps));
        assertEq(q.platformFee, expectedFlat + q.platformBpsFee);
        assertEq(q.operatorFee, _expectedCeilBps(gross, opBps));

        if (q.sweepable) {
            assertGt(q.platformFee, 0);
            assertLt(q.platformFee, q.grossAmount);
            assertGt(q.netAmount, 0);
            assertEq(q.netAmount, q.grossAmount - q.platformFee - q.operatorFee);
        } else {
            assertEq(q.netAmount, 0);
            assertTrue(q.grossAmount == 0 || q.platformFee + q.operatorFee >= q.grossAmount);
        }
    }
}

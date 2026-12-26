// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {SweepFactory} from "../src/SweepFactory.sol";
import {SweepFactoryTestBase} from "./SweepFactoryBase.t.sol";

/// @notice Issue #12 (C2.E3): recipient == factory and recipient == address(0) refused at all entry points.
contract SweepFactoryRecipientTest is SweepFactoryTestBase {
    function test_RecipientCannotEqualFactoryOrZero() public {
        SweepFactory.DepositTerms memory factoryRec = _baseTerms(
            address(baseFactory), address(0), keccak256("issue-12-fac"), 1_000_000, 100, 0, 50_000_000
        );
        _assertTermsRevertedAtAllEntryPoints(factoryRec, SweepFactory.InvalidPayee.selector);

        SweepFactory.DepositTerms memory zeroRec = _baseTerms(
            address(0), address(0), keccak256("issue-12-zero"), 1_000_000, 100, 0, 50_000_000
        );
        _assertTermsRevertedAtAllEntryPoints(zeroRec, SweepFactory.ZeroAddress.selector);

        // Normal non-zero, non-factory recipient succeeds end-to-end and batch-isolates factory recipient
        SweepFactory.DepositTerms memory okTerms = _baseTerms(
            MERCHANT_A, address(0), keccak256("issue-12-ok"), 1_000_000, 100, 0, 50_000_000
        );
        baseFactory.validateTerms(okTerms);
        address pred = baseFactory.computeAddress(okTerms);
        assertTrue(pred != address(0) && pred != address(baseFactory));

        (address infoPred, bool deployedBefore) = baseFactory.getDepositInfo(okTerms);
        assertEq(infoPred, pred);
        assertFalse(deployedBefore);

        baseUsdc.mint(pred, 50_000_000);
        SweepFactory.SweepItem[] memory items = new SweepFactory.SweepItem[](2);
        items[0] = SweepFactory.SweepItem(factoryRec, 0);
        items[1] = SweepFactory.SweepItem(okTerms, 0);

        SweepFactory.SweepResult[] memory results = baseFactory.sweepMany(items);
        assertEq(results[0].status, baseFactory.STATUS_FAILED());
        assertEq(results[0].netAmount, 0);
        assertEq(results[1].status, baseFactory.STATUS_SWEPT());
        assertEq(results[1].forwarder, pred);
        assertGt(results[1].netAmount, 0);
        assertEq(baseUsdc.balanceOf(MERCHANT_A), results[1].netAmount);

        (, bool deployedAfter) = baseFactory.getDepositInfo(okTerms);
        assertTrue(deployedAfter);
    }

    function _assertTermsRevertedAtAllEntryPoints(
        SweepFactory.DepositTerms memory terms,
        bytes4 expectedSelector
    ) private {
        vm.expectRevert(expectedSelector);
        baseFactory.validateTerms(terms);

        vm.expectRevert(expectedSelector);
        baseFactory.computeAddress(terms);

        vm.expectRevert(expectedSelector);
        baseFactory.getDepositInfo(terms);

        vm.expectRevert(expectedSelector);
        baseFactory.deployForwarder(terms);

        vm.expectRevert(expectedSelector);
        baseFactory.sweep(SweepFactory.SweepItem(terms, 0));

        vm.expectRevert(expectedSelector);
        baseFactory.rescueWrongToken(terms, address(wrongToken));

        vm.expectRevert(expectedSelector);
        baseFactory.rescueNative(terms);
    }
}

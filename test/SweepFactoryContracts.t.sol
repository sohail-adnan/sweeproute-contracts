// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {console2} from "forge-std/Test.sol";
import {SweepFactory, DepositForwarder} from "../src/SweepFactory.sol";
import {DeploySweepFactory} from "../script/Deploy.s.sol";
import {MockToken, ReentrantMockToken, SweepFactoryTestBase} from "./SweepFactoryBase.t.sol";

contract SweepFactoryContractsTest is SweepFactoryTestBase {
    function test_C1_ConstructorAndForwarderFailureReverts() public {
        // Invalid constructor args revert atomically.
        vm.expectRevert(SweepFactory.ZeroAddress.selector);
        new SweepFactory(address(0), address(baseUsdc), 6);

        vm.expectRevert(SweepFactory.ZeroAddress.selector);
        new SweepFactory(PLATFORM_COLLECTOR, address(0), 6);

        vm.expectRevert(abi.encodeWithSelector(SweepFactory.InvalidDecimals.selector, 37, 36));
        new SweepFactory(PLATFORM_COLLECTOR, address(baseUsdc), 37);

        vm.expectRevert(abi.encodeWithSelector(SweepFactory.InvalidDecimals.selector, 6, 18));
        new SweepFactory(PLATFORM_COLLECTOR, address(baseUsdc), 18);

        // Unauthorized DepositForwarder calls revert OnlyFactory and leave balance untouched.
        SweepFactory.DepositTerms memory t = _baseTerms(
            MERCHANT_A, OPERATOR_COLLECTOR, keccak256("c1-fr1"), 1_000_000, 100, 200, 50_000_000
        );
        address fwdAddr = baseFactory.deployForwarder(t);
        baseUsdc.mint(fwdAddr, 50_000_000);
        DepositForwarder fwd = DepositForwarder(payable(fwdAddr));

        vm.prank(MERCHANT_B);
        vm.expectRevert(DepositForwarder.OnlyFactory.selector);
        fwd.flushToken(address(baseUsdc), MERCHANT_B, 50_000_000);

        vm.prank(MERCHANT_B);
        vm.expectRevert(DepositForwarder.OnlyFactory.selector);
        fwd.flushTokenBalance(address(baseUsdc), MERCHANT_B);

        vm.prank(MERCHANT_B);
        vm.expectRevert(DepositForwarder.OnlyFactory.selector);
        fwd.tryFlushToken(address(baseUsdc), MERCHANT_B, 50_000_000);

        vm.prank(MERCHANT_B);
        vm.expectRevert(DepositForwarder.OnlyFactory.selector);
        fwd.flushNative(MERCHANT_B, 0);

        assertEq(baseUsdc.balanceOf(fwdAddr), 50_000_000, "forwarder balance must be untouched");
        assertEq(baseUsdc.balanceOf(MERCHANT_B), 0, "unauthorized caller must receive nothing");
    }

    function test_C2_TamperedTermsRevertEmptyAndLeaveDepositUntouched() public {
        SweepFactory.DepositTerms memory committed = _baseTerms(
            MERCHANT_A, OPERATOR_COLLECTOR, keccak256("c2-fr1"), 1_000_000, 100, 200, 50_000_000
        );
        address origDeposit = baseFactory.computeAddress(committed);
        baseUsdc.mint(origDeposit, 50_000_000);

        // Tamper recipient
        SweepFactory.DepositTerms memory tamperRecip = committed;
        tamperRecip.recipient = MERCHANT_B;
        address badAddr1 = baseFactory.computeAddress(tamperRecip);
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.EmptyBalance.selector, badAddr1));
        baseFactory.sweep(SweepFactory.SweepItem(tamperRecip, 0));

        // Tamper operator fee
        SweepFactory.DepositTerms memory tamperOp = committed;
        tamperOp.operatorFeeBps = 500;
        address badAddr2 = baseFactory.computeAddress(tamperOp);
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.EmptyBalance.selector, badAddr2));
        baseFactory.sweep(SweepFactory.SweepItem(tamperOp, 0));

        // Tamper minGrossAmount
        SweepFactory.DepositTerms memory tamperMin = committed;
        tamperMin.minGrossAmount = 10_000_000;
        address badAddr3 = baseFactory.computeAddress(tamperMin);
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.EmptyBalance.selector, badAddr3));
        baseFactory.sweep(SweepFactory.SweepItem(tamperMin, 0));

        assertEq(baseUsdc.balanceOf(origDeposit), 50_000_000, "original deposit must stay untouched");
        assertEq(baseUsdc.balanceOf(MERCHANT_B), 0, "tampered recipient must receive nothing");
        assertEq(baseUsdc.balanceOf(PLATFORM_COLLECTOR), 0, "no fees may move on revert");
    }

    function test_C3_FailureRevertsAndSweepManySkipped() public {
        // 1. InsufficientForFees ($0.50 gross cannot cover $1.00 flat + 1%)
        SweepFactory.DepositTerms memory tDust = _baseTerms(
            MERCHANT_A, address(0), keccak256("c3-fr1-dust"), 1_000_000, 100, 0, 100_000
        );
        address fwdDust = baseFactory.computeAddress(tDust);
        baseUsdc.mint(fwdDust, 500_000);
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.InsufficientForFees.selector, 500_000, 1_005_000));
        baseFactory.sweep(SweepFactory.SweepItem(tDust, 0));
        assertEq(baseUsdc.balanceOf(fwdDust), 500_000);

        // sweepMany emits SweepSkipped and leaves deposit untouched
        SweepFactory.SweepItem[] memory skipItems = new SweepFactory.SweepItem[](1);
        skipItems[0] = SweepFactory.SweepItem(tDust, 0);
        vm.expectEmit(true, true, true, true, address(baseFactory));
        emit SweepFactory.SweepSkipped(
            fwdDust, MERCHANT_A, tDust.orderId, 500_000, baseFactory.STATUS_INSUFFICIENT_FOR_FEES()
        );
        SweepFactory.SweepResult[] memory skipRes = baseFactory.sweepMany(skipItems);
        assertEq(skipRes[0].status, baseFactory.STATUS_INSUFFICIENT_FOR_FEES());
        assertEq(baseUsdc.balanceOf(fwdDust), 500_000);

        // 2. BelowMinGross
        SweepFactory.DepositTerms memory tPartial = _baseTerms(
            MERCHANT_A, address(0), keccak256("c3-fr1-partial"), 1_000_000, 100, 0, 50_000_000
        );
        address fwdPartial = baseFactory.computeAddress(tPartial);
        baseUsdc.mint(fwdPartial, 20_000_000);
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.BelowMinGross.selector, 20_000_000, 50_000_000));
        baseFactory.sweep(SweepFactory.SweepItem(tPartial, 0));
        assertEq(baseUsdc.balanceOf(fwdPartial), 20_000_000);

        // 3. BelowMinNet
        SweepFactory.DepositTerms memory tNet = _baseTerms(
            MERCHANT_A, address(0), keccak256("c3-fr1-net"), 1_000_000, 100, 0, 50_000_000
        );
        address fwdNet = baseFactory.computeAddress(tNet);
        baseUsdc.mint(fwdNet, 50_000_000);
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.BelowMinNet.selector, 48_500_000, 49_000_000));
        baseFactory.sweep(SweepFactory.SweepItem(tNet, 49_000_000));
        assertEq(baseUsdc.balanceOf(fwdNet), 50_000_000);

        // 4. TokenDecimalsChanged
        baseUsdc.setDecimals(8);
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.TokenDecimalsChanged.selector, 8, 6));
        baseFactory.sweep(SweepFactory.SweepItem(tNet, 0));
        baseUsdc.setDecimals(6);
        assertEq(baseUsdc.balanceOf(fwdNet), 50_000_000);
        assertEq(baseUsdc.balanceOf(MERCHANT_A), 0);
    }

    function test_C4_BatchBoundsAndItemRollbackIsolation() public {
        // Empty batch reverts atomically.
        SweepFactory.SweepItem[] memory empty = new SweepFactory.SweepItem[](0);
        vm.expectRevert(SweepFactory.EmptyBatch.selector);
        baseFactory.sweepMany(empty);

        // Oversized batch (51 > MAX_BATCH_SIZE=50) reverts atomically without touching deposits.
        SweepFactory.SweepItem[] memory tooBig = new SweepFactory.SweepItem[](51);
        SweepFactory.DepositTerms memory tFunded = _baseTerms(
            MERCHANT_A, OPERATOR_COLLECTOR, keccak256("c4-fr1-good"), 1_000_000, 100, 200, 50_000_000
        );
        address fwdFunded = baseFactory.computeAddress(tFunded);
        baseUsdc.mint(fwdFunded, 50_000_000);
        for (uint256 i = 0; i < 51; i++) {
            tooBig[i] = SweepFactory.SweepItem(tFunded, 0);
        }
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.BatchTooLarge.selector, 51, 50));
        baseFactory.sweepMany(tooBig);
        assertEq(baseUsdc.balanceOf(fwdFunded), 50_000_000, "oversized batch must leave funds untouched");

        // Mixed batch: invalid item rolls back isolated (STATUS_FAILED), valid sibling succeeds.
        SweepFactory.DepositTerms memory tBad = _baseTerms(
            MERCHANT_B, OPERATOR_COLLECTOR, keccak256("c4-fr1-bad"), 1_000_000, 100, 200, 50_000_000
        );
        tBad.token = address(wrongToken);
        SweepFactory.SweepItem[] memory mixed = new SweepFactory.SweepItem[](2);
        mixed[0] = SweepFactory.SweepItem(tBad, 0);
        mixed[1] = SweepFactory.SweepItem(tFunded, 47_500_000);

        SweepFactory.SweepResult[] memory res = baseFactory.sweepMany(mixed);
        assertEq(res[0].status, baseFactory.STATUS_FAILED(), "bad item must fail isolated");
        assertEq(res[1].status, baseFactory.STATUS_SWEPT(), "valid sibling must still sweep");
        assertEq(baseUsdc.balanceOf(fwdFunded), 0);
        assertEq(baseUsdc.balanceOf(MERCHANT_A), 47_500_000);
        assertEq(baseUsdc.balanceOf(MERCHANT_B), 0);
    }

    function test_C5_RescueFailuresRevertWithoutMutation() public {
        SweepFactory.DepositTerms memory t = _baseTerms(
            MERCHANT_A, OPERATOR_COLLECTOR, keccak256("c5-fr1"), 1_000_000, 100, 200, 50_000_000
        );
        address fwd = baseFactory.computeAddress(t);
        baseUsdc.mint(fwd, 50_000_000);

        // Rescuing pinned token reverts CannotRescuePinnedToken.
        vm.expectRevert(SweepFactory.CannotRescuePinnedToken.selector);
        baseFactory.rescueWrongToken(t, address(baseUsdc));

        // Rescuing zero token address reverts CannotRescuePinnedToken.
        vm.expectRevert(SweepFactory.CannotRescuePinnedToken.selector);
        baseFactory.rescueWrongToken(t, address(0));

        // Rescuing empty wrong token reverts EmptyBalance.
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.EmptyBalance.selector, fwd));
        baseFactory.rescueWrongToken(t, address(wrongToken));

        // Rescuing empty native balance reverts EmptyBalance.
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.EmptyBalance.selector, fwd));
        baseFactory.rescueNative(t);

        assertEq(baseUsdc.balanceOf(fwd), 50_000_000, "pinned token balance must be untouched");
        assertEq(baseUsdc.balanceOf(MERCHANT_A), 0, "no funds may move on failed rescue");
        assertEq(wrongToken.balanceOf(MERCHANT_A), 0);
    }

    function test_PayeeCannotEqualFactory() public {
        SweepFactory.DepositTerms memory badRec = _baseTerms(
            address(baseFactory), address(0), keccak256("payee-fac-1"), 1_000_000, 100, 0, 50_000_000
        );
        vm.expectRevert(SweepFactory.InvalidPayee.selector);
        baseFactory.validateTerms(badRec);

        SweepFactory.DepositTerms memory badOp = _baseTerms(
            MERCHANT_A, address(baseFactory), keccak256("payee-fac-2"), 1_000_000, 100, 200, 50_000_000
        );
        vm.expectRevert(SweepFactory.InvalidPayee.selector);
        baseFactory.validateTerms(badOp);

        // claimEscrow(address(factory)) also blocked
        SweepFactory.DepositTerms memory okTerms = _baseTerms(
            MERCHANT_A, address(0), keccak256("payee-fac-3"), 1_000_000, 100, 0, 50_000_000
        );
        baseUsdc.mint(baseFactory.computeAddress(okTerms), 50_000_000);
        baseUsdc.setBlacklisted(MERCHANT_A, true);
        baseFactory.sweep(SweepFactory.SweepItem(okTerms, 0));
        vm.prank(MERCHANT_A);
        vm.expectRevert(SweepFactory.InvalidPayee.selector);
        baseFactory.claimEscrow(address(baseFactory));
    }
}

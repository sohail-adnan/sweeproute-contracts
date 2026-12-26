// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {console2} from "forge-std/Test.sol";
import {SweepFactory, DepositForwarder} from "../src/SweepFactory.sol";
import {DeploySweepFactory} from "../script/Deploy.s.sol";
import {MockToken, ReentrantMockToken, SweepFactoryTestBase} from "./SweepFactoryBase.t.sol";

contract SweepFactorySweepTest is SweepFactoryTestBase {
    function test_BlacklistedCollectorDoesNotTrapMerchant() public {
        SweepFactory.DepositTerms memory terms = _baseTerms(
            MERCHANT_A, OPERATOR_COLLECTOR, keccak256("bl-1"), 1_000_000, 100, 200, 50_000_000
        );
        address dep = baseFactory.computeAddress(terms);
        baseUsdc.mint(dep, 50_000_000);

        // Both platform and operator collectors are blacklisted by token issuer!
        baseUsdc.setBlacklisted(PLATFORM_COLLECTOR, true);
        baseUsdc.setBlacklisted(OPERATOR_COLLECTOR, true);

        SweepFactory.SweepResult memory res = baseFactory.sweep(SweepFactory.SweepItem(terms, 0));
        assertEq(res.status, baseFactory.STATUS_SWEPT());
        assertEq(baseUsdc.balanceOf(MERCHANT_A), 47_500_000); // Merchant STILL paid immediately!
        assertEq(baseFactory.pendingEscrow(PLATFORM_COLLECTOR), 1_500_000);
        assertEq(baseFactory.pendingEscrow(OPERATOR_COLLECTOR), 1_000_000);

        // Non-beneficiary cannot claim another collector's escrow
        vm.prank(MERCHANT_B);
        vm.expectRevert(SweepFactory.NoPendingEscrow.selector);
        baseFactory.claimEscrow(MERCHANT_B);

        // Blacklisted platform collector claims escrow to clean ALT_COLLECTOR
        vm.prank(PLATFORM_COLLECTOR);
        baseFactory.claimEscrow(ALT_COLLECTOR);
        assertEq(baseUsdc.balanceOf(ALT_COLLECTOR), 1_500_000);
        assertEq(baseFactory.pendingEscrow(PLATFORM_COLLECTOR), 0);

        vm.prank(OPERATOR_COLLECTOR);
        baseFactory.claimEscrow(ALT_COLLECTOR);
        assertEq(baseUsdc.balanceOf(ALT_COLLECTOR), 2_500_000);
    }

    function test_PausedTokenSweepLeavesFundsRecoverable() public {
        SweepFactory.DepositTerms memory terms = _baseTerms(
            MERCHANT_A, address(0), keccak256("paused-1"), 1_000_000, 100, 0, 50_000_000
        );
        address dep = baseFactory.computeAddress(terms);
        baseUsdc.mint(dep, 50_000_000);
        baseUsdc.setPaused(true);

        SweepFactory.SweepItem[] memory batch = new SweepFactory.SweepItem[](1);
        batch[0] = SweepFactory.SweepItem(terms, 0);
        SweepFactory.SweepResult[] memory results = baseFactory.sweepMany(batch);
        assertEq(results[0].status, baseFactory.STATUS_FAILED());
        assertEq(baseUsdc.balanceOf(dep), 50_000_000); // untouched & recoverable!

        baseUsdc.setPaused(false);
        SweepFactory.SweepResult memory r2 = baseFactory.sweep(SweepFactory.SweepItem(terms, 0));
        assertEq(r2.status, baseFactory.STATUS_SWEPT());
        assertEq(baseUsdc.balanceOf(MERCHANT_A), 48_500_000);
    }

    function test_WrongTokenAndNativeRescueOnlyToMerchant_PinnedBlocked() public {
        SweepFactory.DepositTerms memory terms = _baseTerms(MERCHANT_A, OPERATOR_COLLECTOR, keccak256("rescue-1"), 1_000_000, 100, 200, 50_000_000);
        address dep = baseFactory.computeAddress(terms);

        baseUsdc.mint(dep, 50_000_000);
        wrongToken.mint(dep, 7 * 1e18);
        vm.deal(dep, 0.25 ether);

        vm.expectRevert(SweepFactory.CannotRescuePinnedToken.selector);
        baseFactory.rescueWrongToken(terms, address(baseUsdc));

        baseFactory.rescueWrongToken(terms, address(wrongToken));
        assertEq(wrongToken.balanceOf(MERCHANT_A), 7 * 1e18);

        baseFactory.rescueNative(terms);
        assertEq(MERCHANT_A.balance, 0.25 ether);
        assertEq(baseUsdc.balanceOf(dep), 50_000_000);
    }

    function test_FeeOnTransferAndMutableDecimalsSafety() public {
        MockToken fotToken = new MockToken("TaxToken", 6, false);
        SweepFactory fotFactory = new SweepFactory(PLATFORM_COLLECTOR, address(fotToken), 6);

        SweepFactory.DepositTerms memory terms = SweepFactory.DepositTerms({
            recipient: MERCHANT_B,
            operatorCollector: address(0),
            orderId: keccak256("fot-1"),
            token: address(fotToken),
            expectedDecimals: 6,
            flatFeeUsdMicros: 1_000_000,
            platformFeeBps: 100,
            operatorFeeBps: 0,
            minGrossAmount: 50_000_000
        });
        address dep = fotFactory.computeAddress(terms);
        fotToken.mint(dep, 50_000_000);
        fotToken.setTaxBps(200);

        SweepFactory.SweepResult memory res = fotFactory.sweep(SweepFactory.SweepItem(terms, 0));
        assertEq(res.netAmount, fotToken.balanceOf(MERCHANT_B));
        assertLt(res.netAmount, 48_500_000);

        fotToken.mint(dep, 50_000_000);
        fotToken.setDecimals(18);
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.TokenDecimalsChanged.selector, 18, 6));
        fotFactory.sweep(SweepFactory.SweepItem(terms, 0));
    }

    function test_SweepMany_BatchCapAndFaultIsolationAndDuplicates() public {
        SweepFactory.SweepItem[] memory tooMany = new SweepFactory.SweepItem[](51);
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.BatchTooLarge.selector, 51, 50));
        baseFactory.sweepMany(tooMany);

        SweepFactory.DepositTerms memory okT = _baseTerms(MERCHANT_A, address(0), keccak256("b-ok"), 1_000_000, 100, 0, 20_000_000);
        SweepFactory.DepositTerms memory dustT = _baseTerms(MERCHANT_A, address(0), keccak256("b-dust"), 1_000_000, 100, 0, 500_000);
        SweepFactory.DepositTerms memory partT = _baseTerms(MERCHANT_A, address(0), keccak256("b-part"), 1_000_000, 100, 0, 50_000_000);

        baseUsdc.mint(baseFactory.computeAddress(okT), 20_000_000);
        baseUsdc.mint(baseFactory.computeAddress(dustT), 500_000);
        baseUsdc.mint(baseFactory.computeAddress(partT), 10_000_000);

        SweepFactory.SweepItem[] memory batch = new SweepFactory.SweepItem[](4);
        batch[0] = SweepFactory.SweepItem(okT, 0);
        batch[1] = SweepFactory.SweepItem(dustT, 0);
        batch[2] = SweepFactory.SweepItem(partT, 0);
        batch[3] = SweepFactory.SweepItem(okT, 0);

        SweepFactory.SweepResult[] memory results = baseFactory.sweepMany(batch);
        assertEq(results[0].status, baseFactory.STATUS_SWEPT());
        assertEq(results[1].status, baseFactory.STATUS_INSUFFICIENT_FOR_FEES());
        assertEq(results[2].status, baseFactory.STATUS_BELOW_MIN_GROSS());
        assertEq(results[3].status, baseFactory.STATUS_EMPTY());
        assertEq(baseUsdc.balanceOf(baseFactory.computeAddress(dustT)), 500_000);
    }

    function test_ReentrancyAttackFails() public {
        ReentrantMockToken evil = new ReentrantMockToken();
        SweepFactory evilFactory = new SweepFactory(PLATFORM_COLLECTOR, address(evil), 6);
        SweepFactory.DepositTerms memory terms = SweepFactory.DepositTerms({
            recipient: MERCHANT_A,
            operatorCollector: address(0),
            orderId: keccak256("reent-1"),
            token: address(evil),
            expectedDecimals: 6,
            flatFeeUsdMicros: 1_000_000,
            platformFeeBps: 100,
            operatorFeeBps: 0,
            minGrossAmount: 50_000_000
        });
        address dep = evilFactory.computeAddress(terms);
        evil.mint(dep, 50_000_000);
        evil.arm(evilFactory, SweepFactory.SweepItem(terms, 0));

        SweepFactory.SweepResult memory res = evilFactory.sweep(SweepFactory.SweepItem(terms, 0));
        assertEq(res.status, evilFactory.STATUS_SWEPT());
        assertTrue(evil.reentrancyBlocked(), "ReentrancyGuard MUST block reentrant sweep()");
    }

    function test_CannotRedirectFundsFromSaltCommittedRecipient() public {
        SweepFactory.DepositTerms memory committed = _baseTerms(
            MERCHANT_A, OPERATOR_COLLECTOR, keccak256("redirect-test"), 1_000_000, 100, 200, 50_000_000
        );
        address dep = baseFactory.computeAddress(committed);
        baseUsdc.mint(dep, 50_000_000);

        SweepFactory.DepositTerms memory hijacked = _baseTerms(
            MERCHANT_B, OPERATOR_COLLECTOR, keccak256("redirect-test"), 1_000_000, 100, 200, 50_000_000
        );
        address hijackedDep = baseFactory.computeAddress(hijacked);
        assertTrue(hijackedDep != dep);
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.EmptyBalance.selector, hijackedDep));
        baseFactory.sweep(SweepFactory.SweepItem(hijacked, 0));

        assertEq(baseUsdc.balanceOf(dep), 50_000_000);
        assertEq(baseUsdc.balanceOf(MERCHANT_B), 0);

        baseFactory.sweep(SweepFactory.SweepItem(committed, 0));
        assertEq(baseUsdc.balanceOf(MERCHANT_A), 47_500_000);
        assertEq(baseUsdc.balanceOf(MERCHANT_B), 0);
    }

    function test_FeeCapsAndValidationGuards() public {
        SweepFactory.DepositTerms memory badRec = _baseTerms(address(0), address(0), keccak256("g1"), 1_000_000, 100, 0, 50_000_000);
        vm.expectRevert(SweepFactory.ZeroAddress.selector);
        baseFactory.validateTerms(badRec);

        SweepFactory.DepositTerms memory badTok = _baseTerms(MERCHANT_A, address(0), keccak256("g2"), 1_000_000, 100, 0, 50_000_000);
        badTok.token = address(wrongToken);
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.InvalidToken.selector, address(wrongToken), address(baseUsdc)));
        baseFactory.validateTerms(badTok);

        SweepFactory.DepositTerms memory badDec = _baseTerms(MERCHANT_A, address(0), keccak256("g3"), 1_000_000, 100, 0, 50_000_000);
        badDec.expectedDecimals = 18;
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.InvalidDecimals.selector, 18, 6));
        baseFactory.validateTerms(badDec);

        SweepFactory.DepositTerms memory badFlat = _baseTerms(MERCHANT_A, address(0), keccak256("g4"), 1_000_001, 0, 0, 50_000_000);
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.FlatFeeExceedsCap.selector, 1_000_001, 1_000_000));
        baseFactory.validateTerms(badFlat);

        SweepFactory.DepositTerms memory badPlat = _baseTerms(MERCHANT_A, address(0), keccak256("g5"), 0, 101, 0, 50_000_000);
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.PlatformBpsExceedsCap.selector, 101, 100));
        baseFactory.validateTerms(badPlat);

        SweepFactory.DepositTerms memory badOp = _baseTerms(MERCHANT_A, OPERATOR_COLLECTOR, keccak256("g6"), 1_000_000, 100, 1_501, 50_000_000);
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.OperatorBpsExceedsCap.selector, 1_501, 1_500));
        baseFactory.validateTerms(badOp);

        SweepFactory.DepositTerms memory noOpCol = _baseTerms(MERCHANT_A, address(0), keccak256("g7"), 1_000_000, 100, 100, 50_000_000);
        vm.expectRevert(SweepFactory.OperatorFeeWithoutCollector.selector);
        baseFactory.validateTerms(noOpCol);

        SweepFactory.SweepItem[] memory empty = new SweepFactory.SweepItem[](0);
        vm.expectRevert(SweepFactory.EmptyBatch.selector);
        baseFactory.sweepMany(empty);

        SweepFactory.DepositTerms memory ok = _baseTerms(MERCHANT_A, address(0), keccak256("g8"), 1_000_000, 100, 0, 50_000_000);
        vm.expectRevert(SweepFactory.OnlySelf.selector);
        baseFactory._executeSweepIsolated(SweepFactory.SweepItem(ok, 0));
    }

    function test_DirectForwarderAccessBlocked() public {
        SweepFactory.DepositTerms memory terms = _baseTerms(MERCHANT_A, address(0), keccak256("fwd-only"), 1_000_000, 100, 0, 50_000_000);
        address fwdAddr = baseFactory.deployForwarder(terms);
        DepositForwarder fwd = DepositForwarder(payable(fwdAddr));
        baseUsdc.mint(fwdAddr, 10_000_000);
        vm.deal(fwdAddr, 1 ether);

        vm.prank(MERCHANT_B);
        vm.expectRevert(DepositForwarder.OnlyFactory.selector);
        fwd.flushToken(address(baseUsdc), MERCHANT_B, 10_000_000);

        vm.prank(MERCHANT_B);
        vm.expectRevert(DepositForwarder.OnlyFactory.selector);
        fwd.flushTokenBalance(address(baseUsdc), MERCHANT_B);

        vm.prank(MERCHANT_B);
        vm.expectRevert(DepositForwarder.OnlyFactory.selector);
        fwd.tryFlushToken(address(baseUsdc), MERCHANT_B, 10_000_000);

        vm.prank(MERCHANT_B);
        vm.expectRevert(DepositForwarder.OnlyFactory.selector);
        fwd.flushNative(MERCHANT_B, 1 ether);
    }

    function test_ExactOnceSweep_SecondSweepRevertsEmpty() public {
        SweepFactory.DepositTerms memory terms = _baseTerms(MERCHANT_A, OPERATOR_COLLECTOR, keccak256("once-1"), 1_000_000, 100, 100, 50_000_000);
        address dep = baseFactory.computeAddress(terms);
        baseUsdc.mint(dep, 50_000_000);

        SweepFactory.SweepResult memory r1 = baseFactory.sweep(SweepFactory.SweepItem(terms, 0));
        assertEq(r1.status, baseFactory.STATUS_SWEPT());
        assertEq(baseUsdc.balanceOf(dep), 0);

        vm.expectRevert(abi.encodeWithSelector(SweepFactory.EmptyBalance.selector, dep));
        baseFactory.sweep(SweepFactory.SweepItem(terms, 0));
    }

    function test_SweepMany_FaultIsolationOnInvalidItem() public {
        SweepFactory.DepositTerms memory bad = _baseTerms(MERCHANT_A, address(0), keccak256("iso-bad"), 1_000_000, 100, 0, 50_000_000);
        bad.token = address(wrongToken);
        SweepFactory.DepositTerms memory good = _baseTerms(MERCHANT_A, address(0), keccak256("iso-good"), 1_000_000, 100, 0, 20_000_000);
        baseUsdc.mint(baseFactory.computeAddress(good), 20_000_000);

        SweepFactory.SweepItem[] memory batch = new SweepFactory.SweepItem[](2);
        batch[0] = SweepFactory.SweepItem(bad, 0);
        batch[1] = SweepFactory.SweepItem(good, 0);

        SweepFactory.SweepResult[] memory results = baseFactory.sweepMany(batch);
        assertEq(results[0].status, baseFactory.STATUS_FAILED());
        assertEq(results[1].status, baseFactory.STATUS_SWEPT());
        assertEq(baseUsdc.balanceOf(MERCHANT_A), 18_800_000);
    }

    function test_MinNetAmountFloorRevertsBelowMinNet() public {
        SweepFactory.DepositTerms memory terms = _baseTerms(MERCHANT_A, address(0), keccak256("minnet-1"), 1_000_000, 100, 0, 10_000_000);
        address dep = baseFactory.computeAddress(terms);
        baseUsdc.mint(dep, 10_000_000);

        vm.expectRevert(abi.encodeWithSelector(SweepFactory.BelowMinNet.selector, 8_900_000, 9_000_000));
        baseFactory.sweep(SweepFactory.SweepItem(terms, 9_000_000));
        assertEq(baseUsdc.balanceOf(dep), 10_000_000);
    }

    function test_ImmutableConstructorValuesCannotChange() public view {
        assertEq(baseFactory.platformFeeCollector(), PLATFORM_COLLECTOR);
        assertEq(baseFactory.pinnedToken(), address(baseUsdc));
        assertEq(baseFactory.pinnedDecimals(), 6);
        assertEq(baseFactory.tokenScale(), 1_000_000);

        assertEq(bscFactory.platformFeeCollector(), PLATFORM_COLLECTOR);
        assertEq(bscFactory.pinnedToken(), address(bscUsdt));
        assertEq(bscFactory.pinnedDecimals(), 18);
        assertEq(bscFactory.tokenScale(), 1e18);
    }

    function test_ChainIdChangesDerivedSalt() public {
        SweepFactory.DepositTerms memory t = _baseTerms(MERCHANT_A, OPERATOR_COLLECTOR, keccak256("chain-salt"), 1_000_000, 100, 200, 50_000_000);
        vm.chainId(8453);
        bytes32 sBase = baseFactory.deriveSalt(t);
        vm.chainId(84532);
        bytes32 sSepolia = baseFactory.deriveSalt(t);
        assertTrue(sBase != sSepolia);
    }

    function testFuzz_QuoteSplit_InvariantAndNeverSeizes(
        uint96 amount,
        uint32 flatMicros,
        uint16 platformBps,
        uint16 operatorBps
    ) public view {
        flatMicros = uint32(bound(flatMicros, 0, baseFactory.MAX_PLATFORM_FLAT_USD_MICROS()));
        platformBps = uint16(bound(platformBps, 0, baseFactory.MAX_PLATFORM_FEE_BPS()));
        operatorBps = uint16(bound(operatorBps, 0, baseFactory.MAX_OPERATOR_FEE_BPS()));

        SweepFactory.Quote memory q = bscFactory.quoteSplit(
            amount, flatMicros, platformBps, OPERATOR_COLLECTOR, operatorBps
        );

        if (q.sweepable) {
            assertGt(q.netAmount, 0);
            assertEq(q.platformFee + q.operatorFee + q.netAmount, amount);
        } else {
            assertEq(q.netAmount, 0);
        }
    }

}

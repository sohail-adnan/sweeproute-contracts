// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {SweepFactory} from "../src/SweepFactory.sol";
import {MockToken, SweepFactoryTestBase} from "./SweepFactoryBase.t.sol";

contract SweepFactoryFeeOnTransferTest is SweepFactoryTestBase {
    function _newFotSetup(
        bytes32 orderId,
        uint256 taxBps
    )
        internal
        returns (
            MockToken fot,
            SweepFactory factory,
            SweepFactory.DepositTerms memory terms,
            address dep
        )
    {
        fot = new MockToken("FoTUSD", 6, false);
        fot.setTaxBps(taxBps);
        factory = new SweepFactory(PLATFORM_COLLECTOR, address(fot), 6);
        terms = SweepFactory.DepositTerms({
            recipient: MERCHANT_A,
            operatorCollector: OPERATOR_COLLECTOR,
            orderId: orderId,
            token: address(fot),
            expectedDecimals: 6,
            flatFeeUsdMicros: 1_000_000,
            platformFeeBps: 100,
            operatorFeeBps: 200,
            minGrossAmount: 50_000_000
        });
        dep = factory.computeAddress(terms);
        fot.mint(dep, 50_000_000);
    }

    /// @notice C3.E4: Direct fee-on-transfer sweep reports exact received deltas
    ///         for platform, operator, and merchant, summing exactly to total received.
    function test_FeeOnTransfer_DirectSplitMatchesReceivedDeltas() public {
        (MockToken fot, SweepFactory factory, SweepFactory.DepositTerms memory terms, address dep) =
            _newFotSetup(keccak256("fot-direct-exact"), 200);

        uint256 platBefore = fot.balanceOf(PLATFORM_COLLECTOR);
        uint256 opBefore = fot.balanceOf(OPERATOR_COLLECTOR);
        uint256 mercBefore = fot.balanceOf(MERCHANT_A);

        vm.expectEmit(true, true, true, true, address(factory));
        emit SweepFactory.Swept(
            dep,
            MERCHANT_A,
            OPERATOR_COLLECTOR,
            terms.orderId,
            address(fot),
            50_000_000,
            1_470_000,
            980_000,
            46_550_000
        );
        SweepFactory.SweepResult memory res = factory.sweep(SweepFactory.SweepItem(terms, 0));

        uint256 platDelta = fot.balanceOf(PLATFORM_COLLECTOR) - platBefore;
        uint256 opDelta = fot.balanceOf(OPERATOR_COLLECTOR) - opBefore;
        uint256 mercDelta = fot.balanceOf(MERCHANT_A) - mercBefore;

        assertEq(res.status, factory.STATUS_SWEPT());
        assertEq(platDelta, 1_470_000, "platform received delta");
        assertEq(opDelta, 980_000, "operator received delta");
        assertEq(mercDelta, 46_550_000, "merchant received delta");
        assertEq(res.platformFee, platDelta, "SweepResult.platformFee must match arrived delta");
        assertEq(res.operatorFee, opDelta, "SweepResult.operatorFee must match arrived delta");
        assertEq(res.netAmount, mercDelta, "SweepResult.netAmount must match arrived delta");
        assertEq(
            res.platformFee + res.operatorFee + res.netAmount,
            platDelta + opDelta + mercDelta,
            "split must sum exactly to actually-received balance delta"
        );
        assertEq(res.platformFee + res.operatorFee + res.netAmount, 49_000_000);
        assertEq(fot.balanceOf(dep), 0);
    }

    /// @notice C3.E4: Escrow-deferred fee-on-transfer sweep reports exact arrived deltas
    ///         in SweepResult, Swept event, and pendingEscrow with exact solvency.
    function test_FeeOnTransfer_EscrowSplitMatchesReceivedDeltas() public {
        (MockToken fot, SweepFactory factory, SweepFactory.DepositTerms memory terms, address dep) =
            _newFotSetup(keccak256("fot-escrow-exact"), 200);

        fot.setBlacklisted(PLATFORM_COLLECTOR, true);
        fot.setBlacklisted(OPERATOR_COLLECTOR, true);
        fot.setBlacklisted(MERCHANT_A, true);

        vm.expectEmit(true, true, true, true, address(factory));
        emit SweepFactory.Swept(
            dep,
            MERCHANT_A,
            OPERATOR_COLLECTOR,
            terms.orderId,
            address(fot),
            50_000_000,
            1_470_000,
            980_000,
            46_550_000
        );
        SweepFactory.SweepResult memory res = factory.sweep(SweepFactory.SweepItem(terms, 0));

        uint256 escPlat = factory.pendingEscrow(PLATFORM_COLLECTOR);
        uint256 escOp = factory.pendingEscrow(OPERATOR_COLLECTOR);
        uint256 escMerc = factory.pendingEscrow(MERCHANT_A);

        assertEq(res.status, factory.STATUS_SWEPT());
        assertEq(res.platformFee, escPlat, "SweepResult.platformFee must match escrowed delta");
        assertEq(res.operatorFee, escOp, "SweepResult.operatorFee must match escrowed delta");
        assertEq(res.netAmount, escMerc, "SweepResult.netAmount must match escrowed delta");
        assertEq(escPlat, 1_470_000);
        assertEq(escOp, 980_000);
        assertEq(escMerc, 46_550_000);
        assertEq(escPlat + escOp + escMerc, fot.balanceOf(address(factory)));
        assertEq(fot.balanceOf(dep), 0);
    }

    /// @notice C3.E4: Zero-arrival fee-on-transfer reverts cleanly and never seizes funds.
    function test_FeeOnTransfer_ZeroArrivalRevertsAndLeavesFundsInForwarder() public {
        (MockToken fot, SweepFactory factory, SweepFactory.DepositTerms memory terms, address dep) =
            _newFotSetup(keccak256("fot-zero-arrival"), 10_000);

        vm.expectRevert(abi.encodeWithSelector(SweepFactory.InsufficientNetArrival.selector, 0));
        factory.sweep(SweepFactory.SweepItem(terms, 0));

        assertEq(fot.balanceOf(dep), 50_000_000, "deposit must remain untouched");
        assertEq(fot.balanceOf(PLATFORM_COLLECTOR), 0);
        assertEq(fot.balanceOf(OPERATOR_COLLECTOR), 0);
        assertEq(fot.balanceOf(MERCHANT_A), 0);
    }

    /// @notice C3.E4: Caller minNetAmount floor is enforced against arrived net delta,
    ///         not only the pre-tax nominal quote.
    function test_FeeOnTransfer_ArrivedNetBelowMinNetReverts() public {
        (MockToken fot, SweepFactory factory, SweepFactory.DepositTerms memory terms, address dep) =
            _newFotSetup(keccak256("fot-minnet-delta"), 200);

        // Nominal net is 47_500_000 (>= 47_000_000), but arrived net after 2% tax is 46_550_000.
        vm.expectRevert(
            abi.encodeWithSelector(SweepFactory.BelowMinNet.selector, 46_550_000, 47_000_000)
        );
        factory.sweep(SweepFactory.SweepItem(terms, 47_000_000));

        assertEq(fot.balanceOf(dep), 50_000_000, "deposit must remain untouched");
        assertEq(fot.balanceOf(PLATFORM_COLLECTOR), 0);
        assertEq(fot.balanceOf(OPERATOR_COLLECTOR), 0);
        assertEq(fot.balanceOf(MERCHANT_A), 0);
    }
}

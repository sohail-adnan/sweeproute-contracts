// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Create2} from "@openzeppelin/contracts/utils/Create2.sol";
import {SweepFactory} from "../src/SweepFactory.sol";
import {SweepFactoryTestBase} from "./SweepFactoryBase.t.sol";

/// @notice Issue #11 (CONTRACTS.md C5.R2, C5.E3, C5.F2):
///         Deposits funded under terms invalid for sweeping must still be rescuable
///         solely to the full-salt-committed `terms.recipient` without opening redirect.
contract SweepFactoryRescueInvalidTermsTest is SweepFactoryTestBase {
    function _predictRaw(SweepFactory.DepositTerms memory terms) internal view returns (address) {
        return Create2.computeAddress(
            baseFactory.deriveSalt(terms),
            baseFactory.INIT_CODE_HASH(),
            address(baseFactory)
        );
    }

    function _invalidCases(bytes32 tag) internal view returns (SweepFactory.DepositTerms[] memory cases) {
        cases = new SweepFactory.DepositTerms[](9);

        // 0: decimals mismatch (18 != 6)
        cases[0] = _baseTerms(MERCHANT_A, OPERATOR_COLLECTOR, keccak256(abi.encode(tag, 0)), 1_000_000, 100, 200, 50_000_000);
        cases[0].expectedDecimals = 18;

        // 1: platform fee bps over cap (101 > 100)
        cases[1] = _baseTerms(MERCHANT_A, OPERATOR_COLLECTOR, keccak256(abi.encode(tag, 1)), 1_000_000, 101, 200, 50_000_000);

        // 2: operator fee bps over cap (1501 > 1500)
        cases[2] = _baseTerms(MERCHANT_A, OPERATOR_COLLECTOR, keccak256(abi.encode(tag, 2)), 1_000_000, 100, 1_501, 50_000_000);

        // 3: flat fee over cap ($2.00 > $1.00)
        cases[3] = _baseTerms(MERCHANT_A, OPERATOR_COLLECTOR, keccak256(abi.encode(tag, 3)), 2_000_000, 100, 200, 50_000_000);

        // 4: minGrossAmount == 0 (impossible sweep term)
        cases[4] = _baseTerms(MERCHANT_A, OPERATOR_COLLECTOR, keccak256(abi.encode(tag, 4)), 1_000_000, 100, 200, 0);

        // 5: operatorCollector invalid (equals factory)
        cases[5] = _baseTerms(MERCHANT_A, address(baseFactory), keccak256(abi.encode(tag, 5)), 1_000_000, 100, 200, 50_000_000);

        // 6: operator fee without collector
        cases[6] = _baseTerms(MERCHANT_A, address(0), keccak256(abi.encode(tag, 6)), 1_000_000, 100, 200, 50_000_000);

        // 7: operator collector with zero operator fee
        cases[7] = _baseTerms(MERCHANT_A, OPERATOR_COLLECTOR, keccak256(abi.encode(tag, 7)), 1_000_000, 100, 0, 50_000_000);

        // 8: zero platform fee terms
        cases[8] = _baseTerms(MERCHANT_A, address(0), keccak256(abi.encode(tag, 8)), 0, 0, 0, 50_000_000);
    }

    function test_InvalidTerms_RescueWrongToken_SucceedsToFixedRecipient() public {
        SweepFactory.DepositTerms[] memory cases = _invalidCases(keccak256("rescue-wt"));
        uint256 rescueAmt = 3 * 1e18;
        uint256 expectedMerchantTotal;

        for (uint256 i = 0; i < cases.length; i++) {
            SweepFactory.DepositTerms memory terms = cases[i];
            address dep = _predictRaw(terms);
            wrongToken.mint(dep, rescueAmt);
            baseUsdc.mint(dep, 10_000_000);

            // Confirm terms really are invalid for sweep.
            vm.expectRevert();
            baseFactory.validateTerms(terms);

            uint256 arrived = baseFactory.rescueWrongToken(terms, address(wrongToken));
            assertEq(arrived, rescueAmt, "exact wrong token amount must be rescued");
            assertEq(wrongToken.balanceOf(dep), 0, "forwarder wrong token balance must be drained");
            assertEq(baseUsdc.balanceOf(dep), 10_000_000, "pinned token balance must stay untouched");

            expectedMerchantTotal += rescueAmt;
            assertEq(wrongToken.balanceOf(MERCHANT_A), expectedMerchantTotal, "funds must go to fixed recipient");
        }

        assertEq(wrongToken.balanceOf(MERCHANT_B), 0);
        assertEq(wrongToken.balanceOf(address(baseFactory)), 0);
    }

    function test_InvalidTerms_RescueNative_SucceedsToFixedRecipient() public {
        SweepFactory.DepositTerms[] memory cases = _invalidCases(keccak256("rescue-nat"));
        uint256 rescueAmt = 0.1 ether;
        uint256 expectedMerchantTotal;

        for (uint256 i = 0; i < cases.length; i++) {
            SweepFactory.DepositTerms memory terms = cases[i];
            address dep = _predictRaw(terms);
            vm.deal(dep, rescueAmt);

            // Confirm terms really are invalid for sweep.
            vm.expectRevert();
            baseFactory.validateTerms(terms);

            uint256 arrived = baseFactory.rescueNative(terms);
            assertEq(arrived, rescueAmt, "exact native amount must be rescued");
            assertEq(dep.balance, 0, "forwarder native balance must be drained");

            expectedMerchantTotal += rescueAmt;
            assertEq(MERCHANT_A.balance, expectedMerchantTotal, "native must go to fixed recipient");
        }

        assertEq(MERCHANT_B.balance, 0);
        assertEq(address(baseFactory).balance, 0);
    }

    function test_InvalidTerms_RescueAttackerCannotRedirectRecipient() public {
        SweepFactory.DepositTerms memory terms = _baseTerms(
            MERCHANT_A, OPERATOR_COLLECTOR, keccak256("rescue-attacker"), 2_000_000, 150, 1_600, 0
        );
        terms.expectedDecimals = 18;
        address origDep = _predictRaw(terms);
        wrongToken.mint(origDep, 5 * 1e18);
        vm.deal(origDep, 0.2 ether);

        // Attacker tampers recipient to self (MERCHANT_B): derives a distinct empty address.
        SweepFactory.DepositTerms memory tampered = _baseTerms(
            MERCHANT_B, OPERATOR_COLLECTOR, keccak256("rescue-attacker"), 2_000_000, 150, 1_600, 0
        );
        tampered.expectedDecimals = 18;
        address tamperedDep = _predictRaw(tampered);
        assertTrue(tamperedDep != origDep, "tampered recipient must derive a distinct address");

        vm.prank(MERCHANT_B);
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.EmptyBalance.selector, tamperedDep));
        baseFactory.rescueWrongToken(tampered, address(wrongToken));

        vm.prank(MERCHANT_B);
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.EmptyBalance.selector, tamperedDep));
        baseFactory.rescueNative(tampered);

        assertEq(wrongToken.balanceOf(origDep), 5 * 1e18);
        assertEq(origDep.balance, 0.2 ether);

        // Attacker calling rescue with the exact committed invalid terms still pays ONLY MERCHANT_A.
        vm.prank(MERCHANT_B);
        baseFactory.rescueWrongToken(terms, address(wrongToken));
        vm.prank(MERCHANT_B);
        baseFactory.rescueNative(terms);

        assertEq(wrongToken.balanceOf(MERCHANT_A), 5 * 1e18);
        assertEq(MERCHANT_A.balance, 0.2 ether);
        assertEq(wrongToken.balanceOf(MERCHANT_B), 0);
        assertEq(MERCHANT_B.balance, 0);
    }

    function test_InvalidTerms_RescueRecipientZeroOrFactoryStillReverts() public {
        SweepFactory.DepositTerms memory zeroRecip = _baseTerms(
            address(0), OPERATOR_COLLECTOR, keccak256("rescue-zero-recip"), 2_000_000, 100, 200, 0
        );
        zeroRecip.expectedDecimals = 18;
        vm.expectRevert(SweepFactory.ZeroAddress.selector);
        baseFactory.rescueWrongToken(zeroRecip, address(wrongToken));
        vm.expectRevert(SweepFactory.ZeroAddress.selector);
        baseFactory.rescueNative(zeroRecip);

        SweepFactory.DepositTerms memory factoryRecip = _baseTerms(
            address(baseFactory), OPERATOR_COLLECTOR, keccak256("rescue-factory-recip"), 2_000_000, 100, 200, 0
        );
        factoryRecip.expectedDecimals = 18;
        vm.expectRevert(SweepFactory.InvalidPayee.selector);
        baseFactory.rescueWrongToken(factoryRecip, address(wrongToken));
        vm.expectRevert(SweepFactory.InvalidPayee.selector);
        baseFactory.rescueNative(factoryRecip);
    }

    function test_ValidTerms_RescueUnchanged() public {
        SweepFactory.DepositTerms memory terms = _baseTerms(
            MERCHANT_A, OPERATOR_COLLECTOR, keccak256("rescue-valid"), 1_000_000, 100, 200, 50_000_000
        );
        address dep = baseFactory.computeAddress(terms);
        baseUsdc.mint(dep, 50_000_000);
        wrongToken.mint(dep, 2 * 1e18);
        vm.deal(dep, 0.05 ether);

        vm.expectRevert(SweepFactory.CannotRescuePinnedToken.selector);
        baseFactory.rescueWrongToken(terms, address(baseUsdc));

        assertEq(baseFactory.rescueWrongToken(terms, address(wrongToken)), 2 * 1e18);
        assertEq(baseFactory.rescueNative(terms), 0.05 ether);
        assertEq(wrongToken.balanceOf(MERCHANT_A), 2 * 1e18);
        assertEq(MERCHANT_A.balance, 0.05 ether);
        assertEq(baseUsdc.balanceOf(dep), 50_000_000);
    }
}

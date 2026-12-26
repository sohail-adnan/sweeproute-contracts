// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {console2} from "forge-std/Test.sol";
import {SweepFactory} from "../src/SweepFactory.sol";
import {SweepFactoryTestBase} from "./SweepFactoryBase.t.sol";

/// @notice Measures `sweepMany` gas across batch sizes 1, 10, 25, 50 and verifies `MAX_BATCH_SIZE = 50` cap (C4.I2).
contract SweepFactoryBatchGasTest is SweepFactoryTestBase {
    uint256 internal constant MAX_PER_ITEM_GAS = 600_000;

    function _measureBatch(uint256 count, uint256 saltOffset) internal returns (uint256 gasUsed, uint256 succeeded) {
        SweepFactory.SweepItem[] memory batch = new SweepFactory.SweepItem[](count);
        for (uint256 i = 0; i < count; i++) {
            SweepFactory.DepositTerms memory terms = _baseTerms(
                MERCHANT_A,
                OPERATOR_COLLECTOR,
                keccak256(abi.encodePacked("batch-gas", saltOffset, i)),
                1_000_000,
                100,
                200,
                50_000_000
            );
            address dep = baseFactory.computeAddress(terms);
            baseUsdc.mint(dep, 50_000_000);
            batch[i] = SweepFactory.SweepItem(terms, 0);
        }

        uint256 gasBefore = gasleft();
        SweepFactory.SweepResult[] memory results = baseFactory.sweepMany(batch);
        gasUsed = gasBefore - gasleft();

        assertEq(results.length, count, "result length mismatch");
        uint8 sweptStatus = baseFactory.STATUS_SWEPT();
        for (uint256 i = 0; i < count; i++) {
            if (results[i].status == sweptStatus) {
                succeeded++;
            }
        }
        assertEq(succeeded, count, "all items must succeed");
    }

    function test_SweepMany_GasMeasuredAndCapped() public {
        uint256[4] memory sizes = [uint256(1), uint256(10), uint256(25), uint256(50)];
        for (uint256 s = 0; s < sizes.length; s++) {
            uint256 n = sizes[s];
            (uint256 gasUsed, uint256 succeeded) = _measureBatch(n, (s + 1) * 1000);
            uint256 perItemGas = gasUsed / n;
            console2.log("batch_size:", n);
            console2.log("succeeded:", succeeded);
            console2.log("total_gas:", gasUsed);
            console2.log("per_item_gas:", perItemGas);
            assertLe(perItemGas, MAX_PER_ITEM_GAS, "per-item gas exceeds bound");
        }

        // Enforced maximum batch size: 50
        uint256 maxBatch = baseFactory.MAX_BATCH_SIZE();
        assertEq(maxBatch, 50, "MAX_BATCH_SIZE must be 50");

        SweepFactory.SweepItem[] memory overCap = new SweepFactory.SweepItem[](maxBatch + 1);
        for (uint256 i = 0; i < overCap.length; i++) {
            SweepFactory.DepositTerms memory terms = _baseTerms(
                MERCHANT_A,
                OPERATOR_COLLECTOR,
                keccak256(abi.encodePacked("over-cap", i)),
                1_000_000,
                100,
                200,
                50_000_000
            );
            overCap[i] = SweepFactory.SweepItem(terms, 0);
        }
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.BatchTooLarge.selector, maxBatch + 1, maxBatch));
        baseFactory.sweepMany(overCap);
    }
}

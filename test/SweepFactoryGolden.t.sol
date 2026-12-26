// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {console2} from "forge-std/Test.sol";
import {SweepFactory, DepositForwarder} from "../src/SweepFactory.sol";
import {DeploySweepFactory} from "../script/Deploy.s.sol";
import {MockToken, ReentrantMockToken, SweepFactoryTestBase} from "./SweepFactoryBase.t.sol";

contract SweepFactoryGoldenTest is SweepFactoryTestBase {
    function test_GoldenVector_HardcodedRustParity() public {
        // Hardcoded contracts-repo golden vector. Rust re-derivation is
        // UNPROVEN for the current INIT_CODE_HASH until sweeproute-cloud and
        // sweeproute-node re-pin it (CONTRACTS.md C2.I1/C11); do not read
        // this test as cross-repo parity proof.
        vm.chainId(8453);
        MockToken tok = new MockToken("USDC", 6, false);
        SweepFactory f = new SweepFactory(PLATFORM_COLLECTOR, address(tok), 6);
        SweepFactory.DepositTerms memory t = SweepFactory.DepositTerms({
            recipient: MERCHANT_A,
            operatorCollector: OPERATOR_COLLECTOR,
            orderId: keccak256("golden-order-1"),
            token: address(tok),
            expectedDecimals: 6,
            flatFeeUsdMicros: 1_000_000,
            platformFeeBps: 100,
            operatorFeeBps: 200,
            minGrossAmount: 50_000_000
        });
        bytes32 salt = f.deriveSalt(t);
        address pred = f.computeAddress(t);
        SweepFactory.SweepItem[] memory items = new SweepFactory.SweepItem[](1);
        items[0] = SweepFactory.SweepItem(t, 0);
        bytes memory calldataBytes = abi.encodeWithSelector(SweepFactory.sweepMany.selector, items);
        console2.log("NEW_FACTORY:", address(f));
        console2.log("NEW_TOKEN:", address(tok));
        console2.log("NEW_INIT_CODE_HASH:");
        console2.logBytes32(f.INIT_CODE_HASH());
        console2.log("NEW_SALT:");
        console2.logBytes32(salt);
        console2.log("NEW_DEPOSIT:", pred);
        console2.log("NEW_CALLDATA:");
        console2.logBytes(calldataBytes);
        assertEq(f.INIT_CODE_HASH(), bytes32(0x546f5b5cfb1555857b797e65f501e94e08a7437872a57de88f7156b3673493f2));
        assertEq(salt, bytes32(0x545cb0d85983f3ccbbac5736bf40fd8b61c46400a8399acedcb56044105cdfa5));
        assertEq(pred, 0xd236E1DC5e7Af453357ba92711b7f58C319b909E);
        assertEq(
            calldataBytes,
            hex"de7b466200000000000000000000000000000000000000000000000000000000000000200000000000000000000000000000000000000000000000000000000000000001000000000000000000000000000000000000000000000000000000000000a00100000000000000000000000000000000000000000000000000000000000009e2f6abcee61f40318133e4923c1b9779e013fcc05f3b827ed187b2989b744ec146000000000000000000000000a0cb889707d426a7a386870a03bc70d1b0697598000000000000000000000000000000000000000000000000000000000000000600000000000000000000000000000000000000000000000000000000000f4240000000000000000000000000000000000000000000000000000000000000006400000000000000000000000000000000000000000000000000000000000000c80000000000000000000000000000000000000000000000000000000002faf0800000000000000000000000000000000000000000000000000000000000000000"
        );
    }
    function test_GoldenVector_CrossRepoParity() public {
        // Standalone contracts-repo golden-vector check (no delegation to
        // another test). Cross-repo parity with sweeproute-cloud/node is
        // UNPROVEN until they re-pin the current INIT_CODE_HASH (C2.I1/C11).
        vm.chainId(8453);
        MockToken tok = new MockToken("USDC", 6, false);
        SweepFactory f = new SweepFactory(PLATFORM_COLLECTOR, address(tok), 6);
        SweepFactory.DepositTerms memory t = SweepFactory.DepositTerms({
            recipient: MERCHANT_A,
            operatorCollector: OPERATOR_COLLECTOR,
            orderId: keccak256("golden-order-1"),
            token: address(tok),
            expectedDecimals: 6,
            flatFeeUsdMicros: 1_000_000,
            platformFeeBps: 100,
            operatorFeeBps: 200,
            minGrossAmount: 50_000_000
        });
        bytes32 salt = f.deriveSalt(t);
        address pred = f.computeAddress(t);
        SweepFactory.SweepItem[] memory items = new SweepFactory.SweepItem[](1);
        items[0] = SweepFactory.SweepItem(t, 0);
        bytes memory calldataBytes = abi.encodeWithSelector(SweepFactory.sweepMany.selector, items);

        assertEq(
            f.INIT_CODE_HASH(),
            bytes32(0x546f5b5cfb1555857b797e65f501e94e08a7437872a57de88f7156b3673493f2),
            "INIT_CODE_HASH must match contracts-repo pinned value (Rust re-pin pending)"
        );
        assertEq(
            salt,
            bytes32(0x545cb0d85983f3ccbbac5736bf40fd8b61c46400a8399acedcb56044105cdfa5),
            "derived salt must match contracts-repo golden vector"
        );
        assertEq(
            pred,
            0xd236E1DC5e7Af453357ba92711b7f58C319b909E,
            "CREATE2 deposit address must match contracts-repo golden vector (Rust re-pin pending)"
        );
        assertEq(
            calldataBytes,
            hex"de7b466200000000000000000000000000000000000000000000000000000000000000200000000000000000000000000000000000000000000000000000000000000001000000000000000000000000000000000000000000000000000000000000a00100000000000000000000000000000000000000000000000000000000000009e2f6abcee61f40318133e4923c1b9779e013fcc05f3b827ed187b2989b744ec146000000000000000000000000a0cb889707d426a7a386870a03bc70d1b0697598000000000000000000000000000000000000000000000000000000000000000600000000000000000000000000000000000000000000000000000000000f4240000000000000000000000000000000000000000000000000000000000000006400000000000000000000000000000000000000000000000000000000000000c80000000000000000000000000000000000000000000000000000000002faf0800000000000000000000000000000000000000000000000000000000000000000",
            "sweepMany calldata must match contracts-repo golden vector"
        );
    }
    function test_DeployCeremonyRejectsMisconfigAndVerifiesPostDeploy() public {
        DeploySweepFactory script = new DeploySweepFactory();
        address[] memory allow = new address[](1);
        allow[0] = PLATFORM_COLLECTOR;

        vm.expectRevert(DeploySweepFactory.ZeroFeeCollector.selector);
        script.verifyPreDeploy(address(0), address(0), allow);

        vm.expectRevert(abi.encodeWithSelector(DeploySweepFactory.FeeCollectorMismatch.selector, PLATFORM_COLLECTOR, MERCHANT_B));
        script.verifyPreDeploy(PLATFORM_COLLECTOR, MERCHANT_B, allow);

        vm.expectRevert(abi.encodeWithSelector(DeploySweepFactory.FeeCollectorNotAllowlisted.selector, MERCHANT_B));
        script.verifyPreDeploy(MERCHANT_B, MERCHANT_B, allow);

        script.verifyPreDeploy(PLATFORM_COLLECTOR, PLATFORM_COLLECTOR, allow);
        script.verifyPostDeploy(baseFactory, PLATFORM_COLLECTOR, address(baseUsdc), 6);

        vm.expectRevert(abi.encodeWithSelector(DeploySweepFactory.PostDeployAssertionFailed.selector, "platformFeeCollector"));
        script.verifyPostDeploy(baseFactory, MERCHANT_B, address(baseUsdc), 6);
        vm.expectRevert(abi.encodeWithSelector(DeploySweepFactory.PostDeployAssertionFailed.selector, "pinnedToken"));
        script.verifyPostDeploy(baseFactory, PLATFORM_COLLECTOR, address(wrongToken), 6);
        vm.expectRevert(abi.encodeWithSelector(DeploySweepFactory.PostDeployAssertionFailed.selector, "pinnedDecimals"));
        script.verifyPostDeploy(baseFactory, PLATFORM_COLLECTOR, address(baseUsdc), 18);
    }

}

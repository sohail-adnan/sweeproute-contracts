// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Create2} from "@openzeppelin/contracts/utils/Create2.sol";
import {SweepFactory} from "../src/SweepFactory.sol";
import {MockToken, SweepFactoryTestBase} from "./SweepFactoryBase.t.sol";

contract SweepFactoryGoldenParityTest is SweepFactoryTestBase {
    bytes32 internal constant GOLDEN_INIT_CODE_HASH =
        0x546f5b5cfb1555857b797e65f501e94e08a7437872a57de88f7156b3673493f2;
    bytes32 internal constant STALE_INIT_CODE_HASH =
        0x676b5e0c561dedc9e794f256bead8c50e099a00ec6b19424a6e0d69baf7db072;
    bytes32 internal constant GOLDEN_SALT =
        0x545cb0d85983f3ccbbac5736bf40fd8b61c46400a8399acedcb56044105cdfa5;
    address internal constant GOLDEN_DEPOSIT = 0xd236E1DC5e7Af453357ba92711b7f58C319b909E;
    bytes internal constant GOLDEN_CALLDATA =
        hex"de7b466200000000000000000000000000000000000000000000000000000000000000200000000000000000000000000000000000000000000000000000000000000001000000000000000000000000000000000000000000000000000000000000a00100000000000000000000000000000000000000000000000000000000000009e2f6abcee61f40318133e4923c1b9779e013fcc05f3b827ed187b2989b744ec146000000000000000000000000a0cb889707d426a7a386870a03bc70d1b0697598000000000000000000000000000000000000000000000000000000000000000600000000000000000000000000000000000000000000000000000000000f4240000000000000000000000000000000000000000000000000000000000000006400000000000000000000000000000000000000000000000000000000000000c80000000000000000000000000000000000000000000000000000000002faf0800000000000000000000000000000000000000000000000000000000000000000";

    function _goldenTerms(address tokAddr) internal pure returns (SweepFactory.DepositTerms memory) {
        return SweepFactory.DepositTerms({
            recipient: MERCHANT_A,
            operatorCollector: OPERATOR_COLLECTOR,
            orderId: keccak256("golden-order-1"),
            token: tokAddr,
            expectedDecimals: 6,
            flatFeeUsdMicros: 1_000_000,
            platformFeeBps: 100,
            operatorFeeBps: 200,
            minGrossAmount: 50_000_000
        });
    }

    function _deployGoldenFixture() internal returns (MockToken tok, SweepFactory f, SweepFactory.DepositTerms memory t) {
        vm.chainId(8453);
        tok = new MockToken("USDC", 6, false);
        f = new SweepFactory(PLATFORM_COLLECTOR, address(tok), 6);
        t = _goldenTerms(address(tok));
    }

    function _encodeSweepMany(SweepFactory.DepositTerms memory t, uint256 minNet) internal pure returns (bytes memory) {
        SweepFactory.SweepItem[] memory items = new SweepFactory.SweepItem[](1);
        items[0] = SweepFactory.SweepItem(t, minNet);
        return abi.encodeWithSelector(SweepFactory.sweepMany.selector, items);
    }

    function _assertMutatedValidTerms(SweepFactory f, SweepFactory.DepositTerms memory mutated) internal view {
        assertNotEq(f.deriveSalt(mutated), GOLDEN_SALT, "mutated term must change salt");
        assertNotEq(f.computeAddress(mutated), GOLDEN_DEPOSIT, "mutated term must change deposit address");
        bytes memory cd = _encodeSweepMany(mutated, 0);
        assertEq(cd.length, 388, "mutated sweepMany calldata must stay 388 bytes");
        assertNotEq(keccak256(cd), keccak256(GOLDEN_CALLDATA), "mutated term must change calldata");
    }

    function test_GoldenVector_ExactByteParityAndFieldSensitivity() public {
        (MockToken tok, SweepFactory f, SweepFactory.DepositTerms memory base) = _deployGoldenFixture();

        assertEq(f.INIT_CODE_HASH(), GOLDEN_INIT_CODE_HASH, "INIT_CODE_HASH mismatch");
        assertEq(f.deriveSalt(base), GOLDEN_SALT, "salt mismatch");
        assertEq(f.computeAddress(base), GOLDEN_DEPOSIT, "deposit address mismatch");

        bytes memory calldataBytes = _encodeSweepMany(base, 0);
        assertEq(calldataBytes.length, 388, "expected 388-byte sweepMany calldata");
        for (uint256 i = 0; i < 388; ++i) {
            assertEq(calldataBytes[i], GOLDEN_CALLDATA[i], "calldata byte mismatch");
        }

        // Mutate each of the 9 DepositTerms fields -> salt, address, and calldata must change.
        SweepFactory.DepositTerms memory m = _goldenTerms(address(tok));
        m.recipient = MERCHANT_B;
        _assertMutatedValidTerms(f, m);

        m = _goldenTerms(address(tok));
        m.operatorCollector = ALT_COLLECTOR;
        _assertMutatedValidTerms(f, m);

        m = _goldenTerms(address(tok));
        m.orderId = keccak256("golden-order-2");
        _assertMutatedValidTerms(f, m);

        m = _goldenTerms(address(tok));
        m.token = address(wrongToken);
        assertNotEq(f.deriveSalt(m), GOLDEN_SALT, "mutated token must change salt");
        assertNotEq(keccak256(_encodeSweepMany(m, 0)), keccak256(GOLDEN_CALLDATA), "mutated token must change calldata");
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.InvalidToken.selector, address(wrongToken), f.pinnedToken()));
        f.computeAddress(m);

        m = _goldenTerms(address(tok));
        m.expectedDecimals = 18;
        assertNotEq(f.deriveSalt(m), GOLDEN_SALT, "mutated expectedDecimals must change salt");
        assertNotEq(
            keccak256(_encodeSweepMany(m, 0)),
            keccak256(GOLDEN_CALLDATA),
            "mutated expectedDecimals must change calldata"
        );
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.InvalidDecimals.selector, uint8(18), uint8(6)));
        f.computeAddress(m);

        m = _goldenTerms(address(tok));
        m.flatFeeUsdMicros = 999_999;
        _assertMutatedValidTerms(f, m);

        m = _goldenTerms(address(tok));
        m.platformFeeBps = 99;
        _assertMutatedValidTerms(f, m);

        m = _goldenTerms(address(tok));
        m.operatorFeeBps = 201;
        _assertMutatedValidTerms(f, m);

        m = _goldenTerms(address(tok));
        m.minGrossAmount = 50_000_001;
        _assertMutatedValidTerms(f, m);

        // Mutating SweepItem.minNetAmount preserves salt/address but changes 388-byte calldata.
        assertEq(f.deriveSalt(base), GOLDEN_SALT);
        assertEq(f.computeAddress(base), GOLDEN_DEPOSIT);
        bytes memory mutatedNetCalldata = _encodeSweepMany(base, 1);
        assertEq(mutatedNetCalldata.length, 388);
        assertNotEq(keccak256(mutatedNetCalldata), keccak256(GOLDEN_CALLDATA), "minNetAmount must change calldata");
    }

    function test_GoldenVector_WrongDomainCannotProduceGoldenAddress() public {
        (MockToken tok, SweepFactory f, SweepFactory.DepositTerms memory base) = _deployGoldenFixture();

        // Wrong chainId cannot produce golden salt or deposit address.
        uint256[3] memory wrongChains = [uint256(84532), uint256(56), uint256(1)];
        for (uint256 i = 0; i < wrongChains.length; ++i) {
            vm.chainId(wrongChains[i]);
            assertNotEq(f.deriveSalt(base), GOLDEN_SALT, "wrong chainId must not produce golden salt");
            assertNotEq(f.computeAddress(base), GOLDEN_DEPOSIT, "wrong chainId must not produce golden address");
        }

        // Wrong factory on golden chainId (8453) with same token cannot produce golden salt or deposit address.
        vm.chainId(8453);
        SweepFactory wrongFactory = new SweepFactory(PLATFORM_COLLECTOR, address(tok), 6);
        assertNotEq(address(wrongFactory), address(f));
        assertNotEq(wrongFactory.deriveSalt(base), GOLDEN_SALT, "wrong factory must not produce golden salt");
        assertNotEq(wrongFactory.computeAddress(base), GOLDEN_DEPOSIT, "wrong factory must not produce golden address");
        assertNotEq(
            Create2.computeAddress(GOLDEN_SALT, GOLDEN_INIT_CODE_HASH, address(wrongFactory)),
            GOLDEN_DEPOSIT,
            "CREATE2 with wrong factory must not produce golden address"
        );

        // Wrong token (both on golden factory and on a factory pinned to the wrong token) cannot produce golden address.
        MockToken altTok = new MockToken("USDC-Alt", 6, false);
        SweepFactory altTokFactory = new SweepFactory(PLATFORM_COLLECTOR, address(altTok), 6);
        SweepFactory.DepositTerms memory altTerms = base;
        altTerms.token = address(altTok);
        assertNotEq(altTokFactory.deriveSalt(altTerms), GOLDEN_SALT, "wrong token must not produce golden salt");
        assertNotEq(
            altTokFactory.computeAddress(altTerms),
            GOLDEN_DEPOSIT,
            "wrong token must not produce golden address"
        );
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.InvalidToken.selector, address(altTok), address(tok)));
        f.computeAddress(altTerms);

        // Stale INIT_CODE_HASH cannot produce golden address.
        assertNotEq(
            Create2.computeAddress(GOLDEN_SALT, STALE_INIT_CODE_HASH, address(f)),
            GOLDEN_DEPOSIT,
            "stale INIT_CODE_HASH must not produce golden address"
        );
    }
}

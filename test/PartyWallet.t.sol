// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {SweepFactory} from "../src/SweepFactory.sol";
import {WalletFactory} from "../src/WalletFactory.sol";
import {PartyWallet} from "../src/PartyWallet.sol";
import {MockToken} from "./SweepFactoryBase.t.sol";

/// @notice Clause C19 proof: one contract wallet per party, fee claims priced
///         by the existing SweepFactory fee math, cap sweep, hard-cap pause,
///         key export and recovery, and the same wallet address on the Base
///         (8453) and BSC (56) shapes.
contract PartyWalletTest is Test {
    uint256 internal constant GROSS = 100_000000; // 100.00 of a 6-dec token
    uint256 internal constant SWEEP_CAP = 5_000000; // 5.00
    uint256 internal constant HARD_CAP = 20_000000; // 20.00
    uint32 internal constant FLAT_USD_MICROS = 1_000_000; // $1.00
    uint16 internal constant PLATFORM_BPS = 100; // 1.00%
    uint16 internal constant OPERATOR_BPS = 200; // 2.00%

    address internal constant EXPECTED_WALLET = address(0x13E6F71700e1Ac0339FFE58038920F34526C3726);

    address internal platformCollector = address(0xC011EC7);
    address internal operatorKey = address(0x09E8A7);
    address internal merchantKey = address(0x3E8C4A17);
    address internal merchantRecovery = address(0x8EC09E87);
    address internal vendor = address(0x9E9D08);
    address internal stranger = address(0x57A96E8);

    MockToken internal token;
    SweepFactory internal sweepFactory;
    WalletFactory internal walletFactory;
    PartyWallet internal merchantWallet;
    bytes32 internal merchantParty = bytes32("merchant-1");

    function _deployAll() internal {
        token = new MockToken("Mock USD", 6, false);
        sweepFactory = new SweepFactory(platformCollector, address(token), 6);
        walletFactory = new WalletFactory(platformCollector);
    }

    function _createMerchantWallet() internal returns (PartyWallet w) {
        address predicted = walletFactory.computeWalletAddress(
            merchantParty,
            PartyWallet.Role.Merchant,
            merchantKey,
            merchantRecovery,
            operatorKey,
            operatorKey,
            address(sweepFactory),
            SWEEP_CAP,
            HARD_CAP
        );
        address created = walletFactory.createWallet(
            merchantParty,
            PartyWallet.Role.Merchant,
            merchantKey,
            merchantRecovery,
            operatorKey,
            operatorKey,
            address(sweepFactory),
            SWEEP_CAP,
            HARD_CAP
        );
        assertEq(created, predicted, "CREATE2 prediction mismatch");
        w = PartyWallet(payable(created));
    }

    function setUp() public {
        _deployAll();
        merchantWallet = _createMerchantWallet();
        token.mint(address(merchantWallet), 50_000000);
    }

    function _postClaim(bytes32 claimId, uint256 gross) internal {
        vm.prank(operatorKey);
        merchantWallet.postClaim(claimId, gross, FLAT_USD_MICROS, PLATFORM_BPS, OPERATOR_BPS);
    }

    // ------------------------------------------------------------------
    // Address identity across chain shapes
    // ------------------------------------------------------------------

    function test_WalletAddressOnBaseShape() public {
        vm.chainId(8453);
        _deployAll();
        PartyWallet w = _createMerchantWallet();
        assertEq(address(w), EXPECTED_WALLET, "Base-shape wallet address drifted");
    }

    function test_WalletAddressOnBscShape() public {
        vm.chainId(56);
        _deployAll();
        PartyWallet w = _createMerchantWallet();
        assertEq(address(w), EXPECTED_WALLET, "BSC-shape wallet address drifted");
    }

    // ------------------------------------------------------------------
    // Settlement destination + vendor payments + gas float
    // ------------------------------------------------------------------

    function test_WalletReceivesSettlementAndPaysVendor() public {
        // Merchant net settlement lands in the wallet (token already minted
        // in setUp); the owner pays a vendor and moves native gas float.
        vm.deal(address(merchantWallet), 1 ether);
        vm.startPrank(merchantKey);
        merchantWallet.transferToken(address(token), vendor, 7_000000);
        merchantWallet.transferNative(vendor, 0.25 ether);
        vm.stopPrank();
        assertEq(token.balanceOf(vendor), 7_000000);
        assertEq(vendor.balance, 0.25 ether);
        assertEq(address(merchantWallet).balance, 0.75 ether);
    }

    function test_StrangerCannotTransfer() public {
        vm.prank(stranger);
        vm.expectRevert(PartyWallet.NotWalletOwner.selector);
        merchantWallet.transferToken(address(token), vendor, 1_000000);
    }

    // ------------------------------------------------------------------
    // Fee claims: identical math for a fiat-style claim, priced once
    // ------------------------------------------------------------------

    function test_FeeClaimMatchesSweepFactoryQuote() public {
        SweepFactory.Quote memory q =
            sweepFactory.quoteSplit(GROSS, FLAT_USD_MICROS, PLATFORM_BPS, operatorKey, OPERATOR_BPS);
        assertEq(q.platformFee, 2_000000, "quote: $1 flat + 1% of 100");
        assertEq(q.operatorFee, 2_000000, "quote: 2% of 100");

        _postClaim(bytes32("inv-fiat-1"), GROSS);
        assertEq(merchantWallet.accruedPlatform(), q.platformFee);
        assertEq(merchantWallet.accruedOperator(), q.operatorFee);
        // The accrued charge encumbers the balance immediately.
        assertEq(merchantWallet.availableBalance(address(token)), 50_000000 - 4_000000);
    }

    function test_FeeClaimReplayAndPosterGuards() public {
        _postClaim(bytes32("inv-fiat-1"), GROSS);
        vm.prank(operatorKey);
        vm.expectRevert(abi.encodeWithSelector(PartyWallet.ClaimAlreadyPosted.selector, bytes32("inv-fiat-1")));
        merchantWallet.postClaim(bytes32("inv-fiat-1"), GROSS, FLAT_USD_MICROS, PLATFORM_BPS, OPERATOR_BPS);

        vm.prank(stranger);
        vm.expectRevert(PartyWallet.NotFeePoster.selector);
        merchantWallet.postClaim(bytes32("inv-fiat-2"), GROSS, FLAT_USD_MICROS, PLATFORM_BPS, OPERATOR_BPS);
    }

    // ------------------------------------------------------------------
    // Cap sweep + operator collection (end-to-end deduction path)
    // ------------------------------------------------------------------

    function test_PlatformSweepAtCapAndOperatorCollect() public {
        // Three fiat-style claims of 100.00 each: platform accrues 6.00,
        // above the 5.00 sweep cap; operator accrues 6.00.
        _postClaim(bytes32("inv-1"), GROSS);
        _postClaim(bytes32("inv-2"), GROSS);
        _postClaim(bytes32("inv-3"), GROSS);
        assertEq(merchantWallet.accruedPlatform(), 6_000000);

        // Anyone may trigger the sweep at the cap; funds go only to the
        // immutable platform collector.
        vm.prank(stranger);
        uint256 swept = merchantWallet.sweepPlatformFees();
        assertEq(swept, 6_000000);
        assertEq(token.balanceOf(platformCollector), 6_000000);
        assertEq(merchantWallet.accruedPlatform(), 0);

        uint256 collected = merchantWallet.collectOperatorFees();
        assertEq(collected, 6_000000);
        assertEq(token.balanceOf(operatorKey), 6_000000);
        assertEq(merchantWallet.accruedTotal(), 0);
        assertEq(token.balanceOf(address(merchantWallet)), 50_000000 - 12_000000);
    }

    function test_BelowCapSweepNeedsOwnerOrPoster() public {
        _postClaim(bytes32("inv-1"), GROSS); // platform accrues 2.00 < 5.00 cap
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(PartyWallet.BelowSweepCap.selector, 2_000000, SWEEP_CAP));
        merchantWallet.sweepPlatformFees();

        vm.prank(merchantKey);
        uint256 swept = merchantWallet.sweepPlatformFees();
        assertEq(swept, 2_000000);
        assertEq(token.balanceOf(platformCollector), 2_000000);
    }

    // ------------------------------------------------------------------
    // Hard-cap pause
    // ------------------------------------------------------------------

    function test_HardCapPausesOutgoingUntilSettled() public {
        // Six claims accrue 24.00 total, above the 20.00 hard cap.
        for (uint256 i = 0; i < 6; i++) {
            _postClaim(bytes32(uint256(1000 + i)), GROSS);
        }
        assertEq(merchantWallet.accruedTotal(), 24_000000);
        assertTrue(merchantWallet.transfersPaused());

        vm.prank(merchantKey);
        vm.expectRevert(
            abi.encodeWithSelector(PartyWallet.FeesPauseActive.selector, 24_000000, HARD_CAP)
        );
        merchantWallet.transferToken(address(token), vendor, 1_000000);

        // Settlement is never paused: sweep + collect clear the pause.
        merchantWallet.sweepPlatformFees();
        merchantWallet.collectOperatorFees();
        assertEq(merchantWallet.accruedTotal(), 0);
        assertFalse(merchantWallet.transfersPaused());

        vm.prank(merchantKey);
        merchantWallet.transferToken(address(token), vendor, 1_000000);
        assertEq(token.balanceOf(vendor), 1_000000);
    }

    // ------------------------------------------------------------------
    // Key export / rotation / recovery
    // ------------------------------------------------------------------

    function test_OwnerRotationAndRecovery() public {
        address freshKey = address(0xF8E54);
        vm.prank(merchantKey);
        merchantWallet.rotateOwner(freshKey);
        assertEq(merchantWallet.owner(), freshKey);

        // The recovery key can rescue a lost owner key.
        address rescuedKey = address(0x8E5C0ED1);
        vm.prank(merchantRecovery);
        merchantWallet.rotateOwner(rescuedKey);
        assertEq(merchantWallet.owner(), rescuedKey);

        vm.prank(stranger);
        vm.expectRevert(PartyWallet.NotRecoveryKey.selector);
        merchantWallet.rotateOwner(stranger);
    }

    function test_FactoryRejectsZeroKeysAndBadCaps() public {
        bytes32 party2 = bytes32("merchant-2");
        vm.expectRevert(WalletFactory.ZeroAddress.selector);
        walletFactory.createWallet(
            party2, PartyWallet.Role.Merchant, address(0), merchantRecovery, operatorKey, operatorKey,
            address(sweepFactory), SWEEP_CAP, HARD_CAP
        );
        vm.expectRevert(abi.encodeWithSelector(WalletFactory.InvalidCaps.selector, SWEEP_CAP, 0));
        walletFactory.createWallet(
            party2, PartyWallet.Role.Merchant, merchantKey, merchantRecovery, operatorKey, operatorKey,
            address(sweepFactory), SWEEP_CAP, 0
        );
        vm.expectRevert(abi.encodeWithSelector(WalletFactory.InvalidCaps.selector, HARD_CAP + 1, HARD_CAP));
        walletFactory.createWallet(
            party2, PartyWallet.Role.Merchant, merchantKey, merchantRecovery, operatorKey, operatorKey,
            address(sweepFactory), HARD_CAP + 1, HARD_CAP
        );
        assertEq(walletFactory.walletOf(party2), address(0), "no wallet may be recorded after refusals");
    }

    function test_FactoryRefusesSecondWalletForParty() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                WalletFactory.WalletAlreadyExists.selector, merchantParty, address(merchantWallet)
            )
        );
        walletFactory.createWallet(
            merchantParty,
            PartyWallet.Role.Merchant,
            merchantKey,
            merchantRecovery,
            operatorKey,
            operatorKey,
            address(sweepFactory),
            SWEEP_CAP,
            HARD_CAP
        );
    }
}

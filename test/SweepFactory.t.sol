// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console2} from "forge-std/Test.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {SweepFactory, DepositForwarder} from "../src/SweepFactory.sol";
import {DeploySweepFactory} from "../script/Deploy.s.sol";

/// @notice Mock ERC-20 / BEP-20 supporting custom decimals, missing bool return (USDT),
///         mutable decimals simulation, fee-on-transfer tax, blacklist, and pause toggle.
contract MockToken {
    string public name;
    uint8 public decimals;
    bool public omitReturnBool;
    bool public paused;
    uint256 public taxBps;

    mapping(address => uint256) public balanceOf;
    mapping(address => bool) public blacklisted;

    constructor(string memory name_, uint8 decimals_, bool omitReturnBool_) {
        name = name_;
        decimals = decimals_;
        omitReturnBool = omitReturnBool_;
    }

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function setPaused(bool p) external {
        paused = p;
    }

    function setDecimals(uint8 d) external {
        decimals = d;
    }

    function setTaxBps(uint256 bps) external {
        taxBps = bps;
    }

    function setBlacklisted(address who, bool b) external {
        blacklisted[who] = b;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        require(!paused, "TOKEN_PAUSED");
        require(!blacklisted[to], "RECIPIENT_BLACKLISTED");
        require(!blacklisted[msg.sender], "SENDER_BLACKLISTED");
        require(balanceOf[msg.sender] >= amount, "INSUFFICIENT_BALANCE");
        balanceOf[msg.sender] -= amount;
        uint256 tax = (amount * taxBps) / 10_000;
        balanceOf[to] += amount - tax;
        if (omitReturnBool) {
            assembly {
                return(0, 0)
            }
        }
        return true;
    }
}

/// @notice Malicious token that attempts to reenter SweepFactory.sweep() during transfer().
contract ReentrantMockToken {
    string public name = "ReentrantToken";
    uint8 public decimals = 6;
    mapping(address => uint256) public balanceOf;

    SweepFactory public target;
    SweepFactory.SweepItem public attackItem;
    bool public armed;
    bool public reentrancyBlocked;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function arm(SweepFactory target_, SweepFactory.SweepItem memory item_) external {
        target = target_;
        attackItem = item_;
        armed = true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        if (armed) {
            armed = false;
            try target.sweep(attackItem) {
                reentrancyBlocked = false;
            } catch (bytes memory reason) {
                if (bytes4(reason) == ReentrancyGuard.ReentrancyGuardReentrantCall.selector) {
                    reentrancyBlocked = true;
                }
            }
        }
        return true;
    }
}

contract SweepFactoryTest is Test {
    SweepFactory internal baseFactory; // Base USDC (6 dec)
    SweepFactory internal bscFactory;  // BSC Binance-Peg USDT (18 dec)

    MockToken internal baseUsdc;
    MockToken internal bscUsdt;
    MockToken internal wrongToken;

    address internal constant PLATFORM_COLLECTOR = address(0xFEE1);
    address internal constant OPERATOR_COLLECTOR = address(0x09E2);
    address internal constant MERCHANT_A = address(0xA001);
    address internal constant MERCHANT_B = address(0xB002);
    address internal constant ALT_COLLECTOR = address(0xC003);

    function setUp() public {
        baseUsdc = new MockToken("USD Coin (Base)", 6, false);
        bscUsdt = new MockToken("Binance-Peg USDT", 18, true);
        wrongToken = new MockToken("Wrong Token", 18, false);

        baseFactory = new SweepFactory(PLATFORM_COLLECTOR, address(baseUsdc), 6);
        bscFactory = new SweepFactory(PLATFORM_COLLECTOR, address(bscUsdt), 18);
    }

    function _baseTerms(
        address recipient,
        address op,
        bytes32 orderId,
        uint32 flatMicros,
        uint16 platBps,
        uint16 opBps,
        uint256 minGross
    ) internal view returns (SweepFactory.DepositTerms memory) {
        return SweepFactory.DepositTerms({
            recipient: recipient,
            operatorCollector: op,
            orderId: orderId,
            token: address(baseUsdc),
            expectedDecimals: 6,
            flatFeeUsdMicros: flatMicros,
            platformFeeBps: platBps,
            operatorFeeBps: opBps,
            minGrossAmount: minGross
        });
    }

    function _bscTerms(
        address recipient,
        address op,
        bytes32 orderId,
        uint32 flatMicros,
        uint16 platBps,
        uint16 opBps,
        uint256 minGross
    ) internal view returns (SweepFactory.DepositTerms memory) {
        return SweepFactory.DepositTerms({
            recipient: recipient,
            operatorCollector: op,
            orderId: orderId,
            token: address(bscUsdt),
            expectedDecimals: 18,
            flatFeeUsdMicros: flatMicros,
            platformFeeBps: platBps,
            operatorFeeBps: opBps,
            minGrossAmount: minGross
        });
    }

    function test_SmallPaymentsNeverSeized() public {
        SweepFactory.DepositTerms memory t1 = _baseTerms(MERCHANT_A, address(0), keccak256("s1"), 1_000_000, 100, 0, 500_000);
        address d1 = baseFactory.computeAddress(t1);
        baseUsdc.mint(d1, 500_000);

        vm.expectRevert(abi.encodeWithSelector(SweepFactory.InsufficientForFees.selector, 500_000, 1_005_000));
        baseFactory.sweep(SweepFactory.SweepItem(t1, 0));
        assertEq(baseUsdc.balanceOf(d1), 500_000);
        assertEq(baseUsdc.balanceOf(PLATFORM_COLLECTOR), 0);

        SweepFactory.DepositTerms memory t2 = _baseTerms(MERCHANT_A, address(0), keccak256("s2"), 1_000_000, 100, 0, 1_010_000);
        address d2 = baseFactory.computeAddress(t2);
        baseUsdc.mint(d2, 1_010_000);

        vm.expectRevert(abi.encodeWithSelector(SweepFactory.InsufficientForFees.selector, 1_010_000, 1_010_100));
        baseFactory.sweep(SweepFactory.SweepItem(t2, 0));
        assertEq(baseUsdc.balanceOf(d2), 1_010_000);
    }

    function test_PartialPaymentsBlockedUntilMinGrossReached() public {
        SweepFactory.DepositTerms memory terms = _baseTerms(
            MERCHANT_A, address(0), keccak256("partial-100"), 1_000_000, 100, 0, 100_000_000
        );
        address dep = baseFactory.computeAddress(terms);
        baseUsdc.mint(dep, 40_000_000);

        vm.expectRevert(abi.encodeWithSelector(SweepFactory.BelowMinGross.selector, 40_000_000, 100_000_000));
        baseFactory.sweep(SweepFactory.SweepItem(terms, 0));

        baseUsdc.mint(dep, 60_000_000);
        SweepFactory.SweepResult memory res = baseFactory.sweep(SweepFactory.SweepItem(terms, 0));
        assertEq(res.status, baseFactory.STATUS_SWEPT());
        assertEq(res.platformFee, 2_000_000);
        assertEq(res.netAmount, 98_000_000);
        assertEq(baseUsdc.balanceOf(MERCHANT_A), 98_000_000);
    }

    function test_PartialPaymentsPayFlatFeeOnce() public {
        // minGrossAmount = 0 MUST be rejected (prevents repeated flat fee on instalments)
        SweepFactory.DepositTerms memory noMin = _baseTerms(
            MERCHANT_A, address(0), keccak256("no-min"), 1_000_000, 100, 0, 0
        );
        vm.expectRevert(SweepFactory.MinGrossRequired.selector);
        baseFactory.validateTerms(noMin);

        // Two $50 instalments on a $100 order pay the $1.00 flat fee ONCE total.
        SweepFactory.DepositTerms memory terms = _baseTerms(
            MERCHANT_A, address(0), keccak256("inst-100"), 1_000_000, 100, 0, 100_000_000
        );
        address dep = baseFactory.computeAddress(terms);
        baseUsdc.mint(dep, 50_000_000);
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.BelowMinGross.selector, 50_000_000, 100_000_000));
        baseFactory.sweep(SweepFactory.SweepItem(terms, 0));
        baseUsdc.mint(dep, 50_000_000);
        SweepFactory.SweepResult memory res = baseFactory.sweep(SweepFactory.SweepItem(terms, 0));
        assertEq(res.platformFee, 2_000_000); // $1 flat + $1 (1%), NOT $2 flat
        assertEq(res.netAmount, 98_000_000);
    }

    function test_SecondPaymentFeeBehaviour() public {
        SweepFactory.DepositTerms memory terms = _baseTerms(
            MERCHANT_A, OPERATOR_COLLECTOR, keccak256("repeat-pay"), 1_000_000, 100, 200, 50_000_000
        );
        address dep = baseFactory.computeAddress(terms);

        baseUsdc.mint(dep, 50_000_000);
        SweepFactory.SweepResult memory r1 = baseFactory.sweep(SweepFactory.SweepItem(terms, 0));
        assertEq(r1.platformFee, 1_500_000);
        assertEq(r1.operatorFee, 1_000_000);
        assertEq(r1.netAmount, 47_500_000);

        // Second payment below minGross waits safely until topped up.
        baseUsdc.mint(dep, 20_000_000);
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.BelowMinGross.selector, 20_000_000, 50_000_000));
        baseFactory.sweep(SweepFactory.SweepItem(terms, 0));

        baseUsdc.mint(dep, 30_000_000);
        SweepFactory.SweepResult memory r2 = baseFactory.sweep(SweepFactory.SweepItem(terms, 0));
        assertEq(r2.platformFee, 1_500_000);
        assertEq(r2.operatorFee, 1_000_000);
        assertEq(r2.netAmount, 47_500_000);
        assertEq(baseUsdc.balanceOf(MERCHANT_A), 95_000_000);
    }

    function test_OperatorFeeCannotBeBypassedBySweeper() public {
        SweepFactory.DepositTerms memory committed = _bscTerms(
            MERCHANT_A, OPERATOR_COLLECTOR, keccak256("op-locked"), 1_000_000, 100, 250, 100 * 1e18
        );
        address dep = bscFactory.computeAddress(committed);
        bscUsdt.mint(dep, 100 * 1e18);

        // Sweeper tries passing address(0) operator + 0 bps -> derives DIFFERENT (empty) address!
        SweepFactory.DepositTerms memory tampered = _bscTerms(
            MERCHANT_A, address(0), keccak256("op-locked"), 1_000_000, 100, 0, 100 * 1e18
        );
        address tamperedDep = bscFactory.computeAddress(tampered);
        assertTrue(tamperedDep != dep);
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.EmptyBalance.selector, tamperedDep));
        bscFactory.sweep(SweepFactory.SweepItem(tampered, 0));

        SweepFactory.SweepResult memory res = bscFactory.sweep(SweepFactory.SweepItem(committed, 0));
        assertEq(res.platformFee, 2 * 1e18);
        assertEq(res.operatorFee, 25 * 1e17);
        assertEq(res.netAmount, 955 * 1e17);
        assertEq(bscUsdt.balanceOf(OPERATOR_COLLECTOR), 25 * 1e17);
    }

    function test_ZeroFeeTermsRejected() public {
        SweepFactory.DepositTerms memory zeroPlat = _baseTerms(
            MERCHANT_A, address(0), keccak256("zf-1"), 0, 0, 0, 50_000_000
        );
        vm.expectRevert(SweepFactory.ZeroFeeTerms.selector);
        baseFactory.validateTerms(zeroPlat);
        vm.expectRevert(SweepFactory.ZeroFeeTerms.selector);
        baseFactory.sweep(SweepFactory.SweepItem(zeroPlat, 0));

        SweepFactory.DepositTerms memory zeroOp = _baseTerms(
            MERCHANT_A, OPERATOR_COLLECTOR, keccak256("zf-2"), 1_000_000, 100, 0, 50_000_000
        );
        vm.expectRevert(SweepFactory.ZeroOperatorFee.selector);
        baseFactory.validateTerms(zeroOp);
    }

    function test_SweepAlwaysPaysPlatformAndOperator() public {
        SweepFactory.DepositTerms memory terms = _baseTerms(
            MERCHANT_A, OPERATOR_COLLECTOR, keccak256("always-pay"), 1_000_000, 100, 200, 50_000_000
        );
        address dep = baseFactory.computeAddress(terms);
        baseUsdc.mint(dep, 50_000_000);

        SweepFactory.SweepResult memory res = baseFactory.sweep(SweepFactory.SweepItem(terms, 0));
        assertGt(res.platformFee, 0);
        assertGt(res.operatorFee, 0);
        assertGt(res.netAmount, 0);
        assertEq(baseUsdc.balanceOf(PLATFORM_COLLECTOR), res.platformFee);
        assertEq(baseUsdc.balanceOf(OPERATOR_COLLECTOR), res.operatorFee);
        assertEq(baseUsdc.balanceOf(MERCHANT_A), res.netAmount);
    }

    /// @notice C7.E2 / C7.F2 (issue #3): tiny bps/flat fees round up to the
    ///         1-unit minimum instead of zero; dust that cannot pay the
    ///         minimum and still leave net > 0 is refused untouched.
    function test_FeeRoundingNeverZeroesPlatformOrOperator() public {
        // Quote path: 1 bp of 5_000 units is exactly 0.5 units for both
        // platform and operator; floor rounding would zero both fees.
        SweepFactory.Quote memory q = baseFactory.quoteSplit(5_000, 0, 1, OPERATOR_COLLECTOR, 1);
        assertTrue(q.sweepable);
        assertEq(q.platformBpsFee, 1);
        assertEq(q.platformFee, 1);
        assertEq(q.operatorFee, 1);
        assertEq(q.netAmount, 4_998);
        assertEq(q.platformFee + q.operatorFee + q.netAmount, 5_000);

        // Zero-fee terms are refused by the quote, never a zero-fee split.
        SweepFactory.Quote memory zeroPlat = baseFactory.quoteSplit(100_000, 0, 0, address(0), 0);
        assertFalse(zeroPlat.sweepable);
        assertEq(zeroPlat.netAmount, 0);
        SweepFactory.Quote memory zeroOp = baseFactory.quoteSplit(100_000, 0, 100, OPERATOR_COLLECTOR, 0);
        assertFalse(zeroOp.sweepable);
        assertEq(zeroOp.netAmount, 0);

        // Flat fee on a low-decimals token: $0.000001 on a 2-dec token is
        // 0.0001 units; it must round up to the 1-unit minimum, not zero.
        MockToken twoDec = new MockToken("TwoDec", 2, false);
        SweepFactory twoDecFactory = new SweepFactory(PLATFORM_COLLECTOR, address(twoDec), 2);
        assertEq(twoDecFactory.computeFlatFee(1), 1);
        SweepFactory.Quote memory flatQ = twoDecFactory.quoteSplit(100, 1, 0, address(0), 0);
        assertTrue(flatQ.sweepable);
        assertEq(flatQ.platformFlatFee, 1);
        assertEq(flatQ.platformFee, 1);
        assertEq(flatQ.netAmount, 99);

        // Production sweep path: the same dust amounts actually pay out.
        SweepFactory.DepositTerms memory dust = _baseTerms(
            MERCHANT_A, OPERATOR_COLLECTOR, keccak256("dust-fee"), 0, 1, 1, 5_000
        );
        address dustDep = baseFactory.computeAddress(dust);
        baseUsdc.mint(dustDep, 5_000);
        SweepFactory.SweepResult memory dustRes = baseFactory.sweep(SweepFactory.SweepItem(dust, 0));
        assertEq(dustRes.status, baseFactory.STATUS_SWEPT());
        assertEq(dustRes.platformFee, 1);
        assertEq(dustRes.operatorFee, 1);
        assertEq(dustRes.netAmount, 4_998);
        assertEq(baseUsdc.balanceOf(PLATFORM_COLLECTOR), 1);
        assertEq(baseUsdc.balanceOf(OPERATOR_COLLECTOR), 1);
        assertEq(baseUsdc.balanceOf(MERCHANT_A), 4_998);

        // Dust too small to pay both minimums and leave net > 0 is refused
        // with the balance untouched, then sweeps after a top-up.
        SweepFactory.DepositTerms memory tiny = _baseTerms(
            MERCHANT_B, OPERATOR_COLLECTOR, keccak256("tiny-fee"), 0, 100, 1_500, 1
        );
        address tinyDep = baseFactory.computeAddress(tiny);
        baseUsdc.mint(tinyDep, 2);
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.InsufficientForFees.selector, 2, 2));
        baseFactory.sweep(SweepFactory.SweepItem(tiny, 0));
        assertEq(baseUsdc.balanceOf(tinyDep), 2);

        SweepFactory.SweepItem[] memory batch = new SweepFactory.SweepItem[](1);
        batch[0] = SweepFactory.SweepItem(tiny, 0);
        SweepFactory.SweepResult[] memory batchRes = baseFactory.sweepMany(batch);
        assertEq(batchRes[0].status, baseFactory.STATUS_INSUFFICIENT_FOR_FEES());
        assertEq(baseUsdc.balanceOf(tinyDep), 2);

        baseUsdc.mint(tinyDep, 98);
        SweepFactory.SweepResult memory tinyRes = baseFactory.sweep(SweepFactory.SweepItem(tiny, 0));
        assertEq(tinyRes.status, baseFactory.STATUS_SWEPT());
        assertEq(tinyRes.platformFee, 1);
        assertEq(tinyRes.operatorFee, 15);
        assertEq(tinyRes.netAmount, 84);
        assertEq(tinyRes.platformFee + tinyRes.operatorFee + tinyRes.netAmount, 100);
    }

    /// @notice C7.E2 / C7.I1 (issue #3): across all amounts/bps within caps,
    ///         a sweepable quote never has a zero charged fee and always
    ///         splits the gross exactly.
    function testFuzz_QuoteSplit_FeeRoundingNeverZero(
        uint96 amount,
        uint32 flatMicros,
        uint16 platformBps,
        uint16 operatorBps,
        bool hasOperator
    ) public view {
        flatMicros = uint32(bound(flatMicros, 0, baseFactory.MAX_PLATFORM_FLAT_USD_MICROS()));
        platformBps = uint16(bound(platformBps, 0, baseFactory.MAX_PLATFORM_FEE_BPS()));
        operatorBps = uint16(bound(operatorBps, 0, baseFactory.MAX_OPERATOR_FEE_BPS()));
        address operatorCollector = hasOperator ? OPERATOR_COLLECTOR : address(0);
        if (!hasOperator) operatorBps = 0;

        SweepFactory.Quote memory q = baseFactory.quoteSplit(
            amount, flatMicros, platformBps, operatorCollector, operatorBps
        );

        bool zeroFeeTerms = (flatMicros == 0 && platformBps == 0)
            || (hasOperator && operatorBps == 0);
        if (q.sweepable) {
            assertFalse(zeroFeeTerms);
            assertGt(q.platformFee, 0);
            assertGt(q.netAmount, 0);
            assertEq(q.platformFee + q.operatorFee + q.netAmount, amount);
            if (flatMicros > 0) assertGt(q.platformFlatFee, 0);
            if (platformBps > 0) assertGt(q.platformBpsFee, 0);
            if (hasOperator) assertGt(q.operatorFee, 0);
            // Rounding is up by less than one unit, never down to zero and
            // never more than the exact fee plus the 1-unit minimum.
            assertLe(q.platformBpsFee, (uint256(amount) * platformBps) / 10_000 + 1);
            assertLe(q.operatorFee, (uint256(amount) * operatorBps) / 10_000 + 1);
        } else {
            assertEq(q.netAmount, 0);
            // Refusal only for a stated reason: empty, zero-fee terms, or
            // fees would leave no positive merchant net.
            assertTrue(
                amount == 0 || zeroFeeTerms || q.platformFee + q.operatorFee >= amount
            );
        }
    }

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

        assertEq(f.INIT_CODE_HASH(), bytes32(0x81eab3d4a2ea1996eb21a07ec2db2f1771fd9819abbb88cc568e9cd35657e7dd));
        assertEq(salt, bytes32(0x545cb0d85983f3ccbbac5736bf40fd8b61c46400a8399acedcb56044105cdfa5));
        assertEq(pred, 0x20f73453ED4eF3a117c5f5d7dD2C4B95ad598487);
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
            bytes32(0x81eab3d4a2ea1996eb21a07ec2db2f1771fd9819abbb88cc568e9cd35657e7dd),
            "INIT_CODE_HASH must match contracts-repo pinned value (Rust re-pin pending)"
        );
        assertEq(
            salt,
            bytes32(0x545cb0d85983f3ccbbac5736bf40fd8b61c46400a8399acedcb56044105cdfa5),
            "derived salt must match contracts-repo golden vector"
        );
        assertEq(
            pred,
            0x20f73453ED4eF3a117c5f5d7dD2C4B95ad598487,
            "CREATE2 deposit address must match contracts-repo golden vector (Rust re-pin pending)"
        );
        assertEq(
            calldataBytes,
            hex"de7b466200000000000000000000000000000000000000000000000000000000000000200000000000000000000000000000000000000000000000000000000000000001000000000000000000000000000000000000000000000000000000000000a00100000000000000000000000000000000000000000000000000000000000009e2f6abcee61f40318133e4923c1b9779e013fcc05f3b827ed187b2989b744ec146000000000000000000000000a0cb889707d426a7a386870a03bc70d1b0697598000000000000000000000000000000000000000000000000000000000000000600000000000000000000000000000000000000000000000000000000000f4240000000000000000000000000000000000000000000000000000000000000006400000000000000000000000000000000000000000000000000000000000000c80000000000000000000000000000000000000000000000000000000002faf0800000000000000000000000000000000000000000000000000000000000000000",
            "sweepMany calldata must match contracts-repo golden vector"
        );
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
}

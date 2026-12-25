// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console2} from "forge-std/Test.sol";
import {SweepFactory, DepositForwarder} from "../src/SweepFactory.sol";

/// @notice Mock ERC-20 / BEP-20 supporting custom decimals, missing bool return (USDT),
///         mutable decimals simulation, fee-on-transfer tax, and pause toggle.
contract MockToken {
    string public name;
    uint8 public decimals;
    bool public omitReturnBool;
    bool public paused;
    uint256 public taxBps;

    mapping(address => uint256) public balanceOf;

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

    function transfer(address to, uint256 amount) external returns (bool) {
        require(!paused, "TOKEN_PAUSED");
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
        // $0.50 and $1.01 deposits at $1.00 + 1.0% fee MUST NOT sweep (net == 0).
        SweepFactory.DepositTerms memory t1 = _baseTerms(MERCHANT_A, address(0), keccak256("s1"), 1_000_000, 100, 0, 0);
        address d1 = baseFactory.computeAddress(t1);
        baseUsdc.mint(d1, 500_000); // $0.50

        vm.expectRevert(abi.encodeWithSelector(SweepFactory.InsufficientForFees.selector, 500_000, 1_005_000));
        baseFactory.sweep(SweepFactory.SweepItem(t1, 0));
        assertEq(baseUsdc.balanceOf(d1), 500_000); // untouched!
        assertEq(baseUsdc.balanceOf(PLATFORM_COLLECTOR), 0);

        SweepFactory.DepositTerms memory t2 = _baseTerms(MERCHANT_A, address(0), keccak256("s2"), 1_000_000, 100, 0, 0);
        address d2 = baseFactory.computeAddress(t2);
        baseUsdc.mint(d2, 1_010_000); // $1.01 -> flat $1.00 + 1% $0.0101 = $1.0101 > $1.01

        vm.expectRevert(abi.encodeWithSelector(SweepFactory.InsufficientForFees.selector, 1_010_000, 1_010_100));
        baseFactory.sweep(SweepFactory.SweepItem(t2, 0));
        assertEq(baseUsdc.balanceOf(d2), 1_010_000);
    }

    function test_PartialPaymentsBlockedUntilMinGrossReached() public {
        // $100 invoice — first $40 instalment CANNOT be swept (no double $1 flat fee!).
        SweepFactory.DepositTerms memory terms = _baseTerms(
            MERCHANT_A,
            address(0),
            keccak256("partial-100"),
            1_000_000,
            100,
            0,
            100_000_000
        );
        address dep = baseFactory.computeAddress(terms);
        baseUsdc.mint(dep, 40_000_000);

        vm.expectRevert(abi.encodeWithSelector(SweepFactory.BelowMinGross.selector, 40_000_000, 100_000_000));
        baseFactory.sweep(SweepFactory.SweepItem(terms, 0));

        // Top up remaining $60 -> now sweeps ONCE with single $1 + $1 = $2 fee.
        baseUsdc.mint(dep, 60_000_000);
        SweepFactory.SweepResult memory res = baseFactory.sweep(SweepFactory.SweepItem(terms, 0));
        assertEq(res.status, baseFactory.STATUS_SWEPT());
        assertEq(res.platformFee, 2_000_000);
        assertEq(res.netAmount, 98_000_000);
        assertEq(baseUsdc.balanceOf(MERCHANT_A), 98_000_000);
    }

    function test_OperatorFeeCannotBeBypassedBySweeper() public {
        SweepFactory.DepositTerms memory committed = _bscTerms(
            MERCHANT_A,
            OPERATOR_COLLECTOR,
            keccak256("op-locked"),
            1_000_000,
            100,
            250, // 2.50% operator fee committed in salt
            0
        );
        address dep = bscFactory.computeAddress(committed);
        bscUsdt.mint(dep, 100 * 1e18);

        // Sweeper tries passing operatorFeeBps = 0 -> derives DIFFERENT (empty) address!
        SweepFactory.DepositTerms memory tampered = _bscTerms(
            MERCHANT_A,
            OPERATOR_COLLECTOR,
            keccak256("op-locked"),
            1_000_000,
            100,
            0, // tampered!
            0
        );
        address tamperedDep = bscFactory.computeAddress(tampered);
        assertTrue(tamperedDep != dep);
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.EmptyBalance.selector, tamperedDep));
        bscFactory.sweep(SweepFactory.SweepItem(tampered, 0));

        // Honest permissionless sweep always pays the committed 2.50% operator fee.
        SweepFactory.SweepResult memory res = bscFactory.sweep(SweepFactory.SweepItem(committed, 0));
        assertEq(res.platformFee, 2 * 1e18);
        assertEq(res.operatorFee, 25 * 1e17); // $2.50
        assertEq(res.netAmount, 955 * 1e17);   // $95.50
        assertEq(bscUsdt.balanceOf(OPERATOR_COLLECTOR), 25 * 1e17);
    }

    function test_WrongTokenAndNativeRescueOnlyToMerchant_PinnedBlocked() public {
        SweepFactory.DepositTerms memory terms = _baseTerms(MERCHANT_A, OPERATOR_COLLECTOR, keccak256("rescue-1"), 1_000_000, 100, 200, 0);
        address dep = baseFactory.computeAddress(terms);

        baseUsdc.mint(dep, 50_000_000);
        wrongToken.mint(dep, 7 * 1e18);
        vm.deal(dep, 0.25 ether);

        // Cannot bypass fee split by rescuing pinned token!
        vm.expectRevert(SweepFactory.CannotRescuePinnedToken.selector);
        baseFactory.rescueWrongToken(terms, address(baseUsdc));

        // Wrong token & accidental native ETH go 100% to merchant.
        baseFactory.rescueWrongToken(terms, address(wrongToken));
        assertEq(wrongToken.balanceOf(MERCHANT_A), 7 * 1e18);

        baseFactory.rescueNative(terms);
        assertEq(MERCHANT_A.balance, 0.25 ether);
        assertEq(baseUsdc.balanceOf(dep), 50_000_000); // main payment untouched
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
            minGrossAmount: 0
        });
        address dep = fotFactory.computeAddress(terms);
        fotToken.mint(dep, 50_000_000);
        fotToken.setTaxBps(200); // 2% transfer tax

        SweepFactory.SweepResult memory res = fotFactory.sweep(SweepFactory.SweepItem(terms, 0));
        // Swept.netAmount matches ACTUAL recipient balance delta, never overstated!
        assertEq(res.netAmount, fotToken.balanceOf(MERCHANT_B));
        assertLt(res.netAmount, 48_500_000);

        // Mutating decimals() reverts sweep instead of seizing wrong flat fee!
        fotToken.mint(dep, 50_000_000);
        fotToken.setDecimals(18);
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.TokenDecimalsChanged.selector, 18, 6));
        fotFactory.sweep(SweepFactory.SweepItem(terms, 0));
    }

    function test_SweepMany_BatchCapAndFaultIsolationAndDuplicates() public {
        // Oversized batch (> 50) reverts
        SweepFactory.SweepItem[] memory tooMany = new SweepFactory.SweepItem[](51);
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.BatchTooLarge.selector, 51, 50));
        baseFactory.sweepMany(tooMany);

        // Mix of valid, dust (never seized!), partial, duplicate, empty
        SweepFactory.DepositTerms memory okT = _baseTerms(MERCHANT_A, address(0), keccak256("b-ok"), 1_000_000, 100, 0, 0);
        SweepFactory.DepositTerms memory dustT = _baseTerms(MERCHANT_A, address(0), keccak256("b-dust"), 1_000_000, 100, 0, 0);
        SweepFactory.DepositTerms memory partT = _baseTerms(MERCHANT_A, address(0), keccak256("b-part"), 1_000_000, 100, 0, 50_000_000);

        baseUsdc.mint(baseFactory.computeAddress(okT), 20_000_000);
        baseUsdc.mint(baseFactory.computeAddress(dustT), 500_000);
        baseUsdc.mint(baseFactory.computeAddress(partT), 10_000_000);

        SweepFactory.SweepItem[] memory batch = new SweepFactory.SweepItem[](4);
        batch[0] = SweepFactory.SweepItem(okT, 0);
        batch[1] = SweepFactory.SweepItem(dustT, 0);
        batch[2] = SweepFactory.SweepItem(partT, 0);
        batch[3] = SweepFactory.SweepItem(okT, 0); // duplicate in same batch

        SweepFactory.SweepResult[] memory results = baseFactory.sweepMany(batch);
        assertEq(results[0].status, baseFactory.STATUS_SWEPT());
        assertEq(results[1].status, baseFactory.STATUS_INSUFFICIENT_FOR_FEES());
        assertEq(results[2].status, baseFactory.STATUS_BELOW_MIN_GROSS());
        assertEq(results[3].status, baseFactory.STATUS_EMPTY());
        assertEq(baseUsdc.balanceOf(baseFactory.computeAddress(dustT)), 500_000); // untouched
    }

    function test_GoldenVector_CrossRepoParity() public {
        // Deterministic golden vector verified against sweeproute-cloud and sweeproute-node
        vm.chainId(8453);
        MockToken tok = new MockToken("USDC", 6, false);
        SweepFactory f = new SweepFactory(
            PLATFORM_COLLECTOR,
            address(tok),
            6
        );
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

        console2.log("GOLDEN_CHAIN_ID:", block.chainid);
        console2.log("GOLDEN_FACTORY:", address(f));
        console2.log("GOLDEN_TOKEN:", address(tok));
        console2.log("GOLDEN_INIT_CODE_HASH:");
        console2.logBytes32(f.INIT_CODE_HASH());
        console2.log("GOLDEN_SALT:");
        console2.logBytes32(salt);
        console2.log("GOLDEN_DEPOSIT:", pred);
        console2.log("GOLDEN_CALLDATA:");
        console2.logBytes(calldataBytes);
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
            amount,
            flatMicros,
            platformBps,
            OPERATOR_COLLECTOR,
            operatorBps
        );

        if (q.sweepable) {
            assertGt(q.netAmount, 0);
            assertEq(q.platformFee + q.operatorFee + q.netAmount, amount);
        } else {
            assertEq(q.netAmount, 0);
        }
    }
}

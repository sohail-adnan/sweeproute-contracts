// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {SweepFactory, DepositForwarder, IAggregatorV3} from "../src/SweepFactory.sol";

/// @notice Mock ERC-20 / BEP-20 supporting custom decimals, missing bool return (USDT), and pause toggle.
contract MockToken {
    string public name;
    uint8 public decimals;
    bool public omitReturnBool;
    bool public paused;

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

    function transfer(address to, uint256 amount) external returns (bool) {
        require(!paused, "TOKEN_PAUSED");
        require(balanceOf[msg.sender] >= amount, "INSUFFICIENT_BALANCE");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        if (omitReturnBool) {
            assembly {
                return(0, 0)
            }
        }
        return true;
    }
}

/// @notice Mock Chainlink AggregatorV3 USD feed.
contract MockFeed is IAggregatorV3 {
    uint8 public immutable override decimals;
    int256 public answer;
    uint256 public updatedAt;

    constructor(uint8 decimals_, int256 answer_) {
        decimals = decimals_;
        answer = answer_;
        updatedAt = block.timestamp;
    }

    function setAnswer(int256 answer_, uint256 updatedAt_) external {
        answer = answer_;
        updatedAt = updatedAt_;
    }

    function latestRoundData()
        external
        view
        override
        returns (uint80, int256, uint256, uint256, uint80)
    {
        return (1, answer, updatedAt, updatedAt, 1);
    }
}

contract SweepFactoryTest is Test {
    SweepFactory internal factory;
    MockToken internal baseUsdc;  // 6 decimals
    MockToken internal bscUsdt;   // 18 decimals, omits bool return
    MockToken internal wbtcUnreg; // 8 decimals, unregistered
    MockFeed internal ethUsdFeed; // 8 decimals ($2,500)

    uint256 internal signerKey = 0xA11CE;
    address internal signerAddr;

    address internal constant PLATFORM_COLLECTOR = address(0xFEE1);
    address internal constant OPERATOR_COLLECTOR = address(0x09E2);
    address internal constant MERCHANT_A = address(0xA001);
    address internal constant MERCHANT_B = address(0xB002);

    function setUp() public {
        vm.warp(1_700_000_000);
        signerAddr = vm.addr(signerKey);

        baseUsdc = new MockToken("USD Coin (Base)", 6, false);
        bscUsdt = new MockToken("Tether USD (BSC BEP-20)", 18, true);
        wbtcUnreg = new MockToken("WBTC", 8, false);
        ethUsdFeed = new MockFeed(8, 2_500 * 1e8);

        address[] memory stables = new address[](2);
        stables[0] = address(baseUsdc);
        stables[1] = address(bscUsdt);

        factory = new SweepFactory(PLATFORM_COLLECTOR, address(this), signerAddr, stables);
        factory.setPriceFeed(address(0), address(ethUsdFeed), 3600);
    }

    function _emptyPolicy() internal pure returns (SweepFactory.FeePolicy memory) {
        return SweepFactory.FeePolicy({
            recipient: address(0),
            flatFeeUsdMicros: 0,
            platformFeeBps: 0,
            operatorFeeBps: 0,
            epoch: 0,
            validUntil: 0,
            signature: ""
        });
    }

    function _signPolicy(
        address operatorCollector,
        address recipient,
        uint32 flatFeeUsdMicros,
        uint16 platformFeeBps,
        uint16 operatorFeeBps,
        uint64 epoch,
        uint256 validUntil
    ) internal view returns (SweepFactory.FeePolicy memory policy) {
        policy = SweepFactory.FeePolicy({
            recipient: recipient,
            flatFeeUsdMicros: flatFeeUsdMicros,
            platformFeeBps: platformFeeBps,
            operatorFeeBps: operatorFeeBps,
            epoch: epoch,
            validUntil: validUntil,
            signature: ""
        });
        bytes32 digest = factory.hashFeePolicy(operatorCollector, policy);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerKey, digest);
        policy.signature = abi.encodePacked(r, s, v);
    }

    function test_DefaultFee_BaseUsdc6_DollarPlusOnePercent() public {
        bytes32 orderId = keccak256("base-1");
        address deposit = factory.computeAddress(MERCHANT_A, address(0), orderId);
        assertEq(deposit.code.length, 0);

        baseUsdc.mint(deposit, 50_000_000); // $50.00 -> $1.00 + $0.50 = $1.50 fee, $48.50 net

        SweepFactory.SweepResult memory res = factory.sweep(
            SweepFactory.SweepItem({
                recipient: MERCHANT_A,
                operatorCollector: address(0),
                orderId: orderId,
                token: address(baseUsdc),
                minNetAmount: 48_500_000,
                policy: _emptyPolicy()
            })
        );

        assertEq(res.status, factory.STATUS_SWEPT());
        assertEq(res.platformFee, 1_500_000);
        assertEq(res.operatorFee, 0);
        assertEq(res.netAmount, 48_500_000);
        assertEq(baseUsdc.balanceOf(PLATFORM_COLLECTOR), 1_500_000);
        assertEq(baseUsdc.balanceOf(MERCHANT_A), 48_500_000);
        assertGt(deposit.code.length, 0);
    }

    function test_DefaultFee_BscUsdt18_NoBoolReturn() public {
        bytes32 orderId = keccak256("bsc-1");
        address deposit = factory.computeAddress(MERCHANT_B, address(0), orderId);
        bscUsdt.mint(deposit, 100 * 1e18); // $100 -> $1.00 + $1.00 = $2.00 fee, $98.00 net

        SweepFactory.SweepResult memory res = factory.sweep(
            SweepFactory.SweepItem({
                recipient: MERCHANT_B,
                operatorCollector: address(0),
                orderId: orderId,
                token: address(bscUsdt),
                minNetAmount: 0,
                policy: _emptyPolicy()
            })
        );

        assertEq(res.platformFee, 2 * 1e18);
        assertEq(res.netAmount, 98 * 1e18);
        assertEq(bscUsdt.balanceOf(PLATFORM_COLLECTOR), 2 * 1e18);
        assertEq(bscUsdt.balanceOf(MERCHANT_B), 98 * 1e18);
    }

    function test_SignedPolicy_TwoTierDiscountAndOperatorMarkup() public {
        // Cloud grants VIP discount ($0.50 flat + 0.50%) AND Operator takes 2.00% markup
        SweepFactory.FeePolicy memory policy = _signPolicy(
            OPERATOR_COLLECTOR,
            address(0), // wildcard for operator fleet
            500_000,    // $0.50
            50,         // 0.50%
            200,        // 2.00%
            0,
            block.timestamp + 3600
        );

        bytes32 orderId = keccak256("op-order-1");
        address deposit = factory.computeAddress(MERCHANT_A, OPERATOR_COLLECTOR, orderId);
        bscUsdt.mint(deposit, 100 * 1e18); // $100

        SweepFactory.SweepResult memory res = factory.sweep(
            SweepFactory.SweepItem({
                recipient: MERCHANT_A,
                operatorCollector: OPERATOR_COLLECTOR,
                orderId: orderId,
                token: address(bscUsdt),
                minNetAmount: 0,
                policy: policy
            })
        );

        // Platform: $0.50 + $0.50 = $1.00 | Operator: $2.00 | Merchant: $97.00
        assertEq(res.platformFee, 1 * 1e18);
        assertEq(res.operatorFee, 2 * 1e18);
        assertEq(res.netAmount, 97 * 1e18);
        assertEq(bscUsdt.balanceOf(PLATFORM_COLLECTOR), 1 * 1e18);
        assertEq(bscUsdt.balanceOf(OPERATOR_COLLECTOR), 2 * 1e18);
        assertEq(bscUsdt.balanceOf(MERCHANT_A), 97 * 1e18);
    }

    function test_SignedPolicy_EpochRevocationAndExpiry() public {
        SweepFactory.FeePolicy memory policy = _signPolicy(
            OPERATOR_COLLECTOR,
            MERCHANT_A,
            0,
            10,
            100,
            0,
            block.timestamp + 600
        );

        bytes32 orderId = keccak256("revoked-order");
        address deposit = factory.computeAddress(MERCHANT_A, OPERATOR_COLLECTOR, orderId);
        baseUsdc.mint(deposit, 50_000_000);

        factory.bumpPolicyEpoch(OPERATOR_COLLECTOR);

        vm.expectRevert(abi.encodeWithSelector(SweepFactory.PolicyEpochMismatch.selector, 1, 0));
        factory.sweep(
            SweepFactory.SweepItem({
                recipient: MERCHANT_A,
                operatorCollector: OPERATOR_COLLECTOR,
                orderId: orderId,
                token: address(baseUsdc),
                minNetAmount: 0,
                policy: policy
            })
        );

        // Permissionless fallback without signature still succeeds!
        SweepFactory.SweepResult memory res = factory.sweep(
            SweepFactory.SweepItem({
                recipient: MERCHANT_A,
                operatorCollector: OPERATOR_COLLECTOR,
                orderId: orderId,
                token: address(baseUsdc),
                minNetAmount: 0,
                policy: _emptyPolicy()
            })
        );
        assertEq(res.status, factory.STATUS_SWEPT());
        assertEq(res.operatorFee, 0);
        assertEq(res.platformFee, 1_500_000);
    }

    function test_CapsEnforcedOnAdminAndPolicy() public {
        vm.expectRevert(abi.encodeWithSelector(SweepFactory.FlatFeeExceedsCap.selector, 1_000_001, 1_000_000));
        factory.setDefaultFee(1_000_001, 100);

        vm.expectRevert(abi.encodeWithSelector(SweepFactory.PlatformBpsExceedsCap.selector, 101, 100));
        factory.setDefaultFee(1_000_000, 101);
    }

    function test_UnregisteredToken_BpsOnly() public view {
        SweepFactory.Quote memory q = factory.quoteSplit(address(wbtcUnreg), 1e8, 1_000_000, 100, address(0), 0);
        assertEq(q.platformFlatFee, 0);
        assertEq(q.platformFee, 1_000_000);
        assertEq(q.netAmount, 99_000_000);
    }

    function test_NativeEthOracleFee() public {
        bytes32 orderId = keccak256("native-1");
        address deposit = factory.computeAddress(MERCHANT_A, address(0), orderId);
        vm.deal(deposit, 1 ether);

        uint256 prevPlat = PLATFORM_COLLECTOR.balance;
        uint256 prevMerch = MERCHANT_A.balance;

        SweepFactory.SweepResult memory res = factory.sweep(
            SweepFactory.SweepItem({
                recipient: MERCHANT_A,
                operatorCollector: address(0),
                orderId: orderId,
                token: address(0),
                minNetAmount: 0,
                policy: _emptyPolicy()
            })
        );

        // ETH = $2,500 -> $1.00 = 4e14 wei; 1% = 1e16 wei
        assertEq(res.platformFee, 1e16 + 4e14);
        assertEq(PLATFORM_COLLECTOR.balance - prevPlat, 1e16 + 4e14);
        assertEq(MERCHANT_A.balance - prevMerch, 1 ether - (1e16 + 4e14));
        assertEq(deposit.balance, 0);
    }

    function test_SweepMany_FaultIsolation() public {
        MockToken pausedToken = new MockToken("Paused USD", 6, false);
        factory.setUsdStablecoin(address(pausedToken), true);
        pausedToken.setPaused(true);

        bytes32 idOk1 = keccak256("m-1");
        bytes32 idEmpty = keccak256("m-2");
        bytes32 idBelowMin = keccak256("m-3");
        bytes32 idPaused = keccak256("m-4");
        bytes32 idOk2 = keccak256("m-5");

        baseUsdc.mint(factory.computeAddress(MERCHANT_A, address(0), idOk1), 20_000_000);
        baseUsdc.mint(factory.computeAddress(MERCHANT_A, address(0), idBelowMin), 5_000_000);
        pausedToken.mint(factory.computeAddress(MERCHANT_A, address(0), idPaused), 10_000_000);
        bscUsdt.mint(factory.computeAddress(MERCHANT_B, address(0), idOk2), 100 * 1e18);

        SweepFactory.SweepItem[] memory items = new SweepFactory.SweepItem[](5);
        items[0] = SweepFactory.SweepItem(MERCHANT_A, address(0), idOk1, address(baseUsdc), 0, _emptyPolicy());
        items[1] = SweepFactory.SweepItem(MERCHANT_A, address(0), idEmpty, address(baseUsdc), 0, _emptyPolicy());
        items[2] = SweepFactory.SweepItem(MERCHANT_A, address(0), idBelowMin, address(baseUsdc), 10_000_000, _emptyPolicy());
        items[3] = SweepFactory.SweepItem(MERCHANT_A, address(0), idPaused, address(pausedToken), 0, _emptyPolicy());
        items[4] = SweepFactory.SweepItem(MERCHANT_B, address(0), idOk2, address(bscUsdt), 0, _emptyPolicy());

        SweepFactory.SweepResult[] memory results = factory.sweepMany(items);
        assertEq(results[0].status, factory.STATUS_SWEPT());
        assertEq(results[1].status, factory.STATUS_EMPTY());
        assertEq(results[2].status, factory.STATUS_BELOW_MIN_NET());
        assertEq(results[3].status, factory.STATUS_FAILED());
        assertEq(results[4].status, factory.STATUS_SWEPT());
    }

    function test_OnlyFactoryCanFlushForwarder() public {
        address forwarder = factory.deployForwarder(MERCHANT_A, address(0), keccak256("auth-1"));
        baseUsdc.mint(forwarder, 10_000_000);
        vm.prank(address(0xBAD));
        vm.expectRevert(DepositForwarder.OnlyFactory.selector);
        DepositForwarder(payable(forwarder)).flushToken(address(baseUsdc), address(0xBAD), 10_000_000);
    }

    function testFuzz_QuoteSplit_ConservesTotalValue(
        uint96 amount,
        uint32 flatMicros,
        uint16 platformBps,
        uint16 operatorBps
    ) public view {
        flatMicros = uint32(bound(flatMicros, 0, factory.MAX_PLATFORM_FLAT_USD_MICROS()));
        platformBps = uint16(bound(platformBps, 0, factory.MAX_PLATFORM_FEE_BPS()));
        operatorBps = uint16(bound(operatorBps, 0, factory.MAX_OPERATOR_FEE_BPS()));

        SweepFactory.Quote memory q = factory.quoteSplit(
            address(bscUsdt),
            amount,
            flatMicros,
            platformBps,
            OPERATOR_COLLECTOR,
            operatorBps
        );

        assertEq(q.platformFee + q.operatorFee + q.netAmount, amount);
    }
}

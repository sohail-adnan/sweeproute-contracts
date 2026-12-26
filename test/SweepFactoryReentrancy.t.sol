// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {SweepFactory} from "../src/SweepFactory.sol";

interface ITransferHookReceiver {
    function onTokenTransfer(address from, address to, uint256 amount) external;
}

/// @notice Shared attacker probe that attempts a single configured call on `SweepFactory`.
contract ReentryProbe {
    SweepFactory public target;
    bytes public attackCalldata;
    bool public armed;
    uint256 public attemptCount;
    bool public lastCallSucceeded;
    bytes4 public lastRevertSelector;
    address public lastReturnedAddress;
    bool public bubbleRevert;

    function armAttack(
        SweepFactory target_,
        bytes memory attackCalldata_,
        bool bubbleRevert_
    ) external {
        target = target_;
        attackCalldata = attackCalldata_;
        armed = true;
        attemptCount = 0;
        lastCallSucceeded = false;
        lastRevertSelector = bytes4(0);
        lastReturnedAddress = address(0);
        bubbleRevert = bubbleRevert_;
    }

    function _fireReentry() internal {
        if (!armed) return;
        armed = false;
        attemptCount += 1;
        (bool ok, bytes memory ret) = address(target).call(attackCalldata);
        lastCallSucceeded = ok;
        if (ok) {
            if (ret.length == 32) {
                lastReturnedAddress = abi.decode(ret, (address));
            }
            return;
        }
        if (ret.length >= 4) {
            lastRevertSelector = bytes4(ret);
        }
        if (bubbleRevert) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }
    }
}

/// @notice ERC-20 mock with transfer hook (attacker token) and optional callback into receiver.
contract HookableAttackToken is ReentryProbe {
    string public name = "HookableAttackToken";
    uint8 public decimals = 6;
    mapping(address => uint256) public balanceOf;
    mapping(address => bool) public blacklisted;
    mapping(address => bool) public callbackEnabled;

    address public triggerRecipient;
    bool public triggerOnAny;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function setBlacklisted(address who, bool b) external {
        blacklisted[who] = b;
    }

    function setCallbackEnabled(address who, bool enabled) external {
        callbackEnabled[who] = enabled;
    }

    function setTrigger(address recipient_, bool onAny_) external {
        triggerRecipient = recipient_;
        triggerOnAny = onAny_;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        require(!blacklisted[to], "RECIPIENT_BLACKLISTED");
        require(!blacklisted[msg.sender], "SENDER_BLACKLISTED");
        require(balanceOf[msg.sender] >= amount, "INSUFFICIENT_BALANCE");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;

        if (triggerOnAny || to == triggerRecipient) {
            _fireReentry();
        }
        if (callbackEnabled[to] && to.code.length > 0) {
            ITransferHookReceiver(to).onTokenTransfer(msg.sender, to, amount);
        }
        return true;
    }
}

/// @notice Malicious recipient / collector contract attacking during ERC-20 callback and native receive().
contract ReentrantPayee is ReentryProbe, ITransferHookReceiver {
    function onTokenTransfer(address, address, uint256) external override {
        _fireReentry();
    }

    receive() external payable {
        _fireReentry();
    }
}

/// @notice Full-matrix reentrancy tests covering every externally callable state-changing
///         function on SweepFactory (CONTRACTS.md C11.I2, issue #8).
contract SweepFactoryReentrancyTest is Test {
    uint256 internal constant GROSS = 50_000_000;
    uint32 internal constant FLAT_MICROS = 1_000_000; // $1.00 = 1_000_000
    uint16 internal constant PLAT_BPS = 100;           // 1.00% =   500_000
    uint16 internal constant OP_BPS = 200;             // 2.00% = 1_000_000
    uint256 internal constant EXP_PLAT_FEE = 1_500_000;
    uint256 internal constant EXP_OP_FEE = 1_000_000;
    uint256 internal constant EXP_NET = 47_500_000;

    HookableAttackToken internal token;
    HookableAttackToken internal wrongTok;
    ReentrantPayee internal platformAttacker;
    ReentrantPayee internal operatorAttacker;
    ReentrantPayee internal merchantAttacker;
    SweepFactory internal factory;

    address internal constant ALT_OUT = address(0xD00D);

    function setUp() public {
        token = new HookableAttackToken();
        wrongTok = new HookableAttackToken();
        platformAttacker = new ReentrantPayee();
        operatorAttacker = new ReentrantPayee();
        merchantAttacker = new ReentrantPayee();

        factory = new SweepFactory(address(platformAttacker), address(token), 6);
    }

    function _terms(bytes32 orderId) internal view returns (SweepFactory.DepositTerms memory) {
        return SweepFactory.DepositTerms({
            recipient: address(merchantAttacker),
            operatorCollector: address(operatorAttacker),
            orderId: orderId,
            token: address(token),
            expectedDecimals: 6,
            flatFeeUsdMicros: FLAT_MICROS,
            platformFeeBps: PLAT_BPS,
            operatorFeeBps: OP_BPS,
            minGrossAmount: GROSS
        });
    }

    function _allAttackPayloads(
        SweepFactory.DepositTerms memory terms,
        SweepFactory.DepositTerms memory freshTerms
    ) internal view returns (bytes[7] memory calls) {
        SweepFactory.SweepItem memory item = SweepFactory.SweepItem(terms, 0);
        SweepFactory.SweepItem[] memory batch = new SweepFactory.SweepItem[](1);
        batch[0] = item;

        calls[0] = abi.encodeCall(SweepFactory.sweep, (item));
        calls[1] = abi.encodeCall(SweepFactory.sweepMany, (batch));
        calls[2] = abi.encodeCall(SweepFactory.claimEscrow, (ALT_OUT));
        calls[3] = abi.encodeCall(SweepFactory.rescueWrongToken, (terms, address(wrongTok)));
        calls[4] = abi.encodeCall(SweepFactory.rescueNative, (terms));
        calls[5] = abi.encodeCall(SweepFactory.deployForwarder, (terms));
        calls[6] = abi.encodeCall(SweepFactory.deployForwarder, (freshTerms));
    }

    function _assertReentryOutcome(
        ReentryProbe probe,
        uint256 idx,
        address expectedSameFwd,
        address expectedFreshFwd,
        string memory label
    ) internal view {
        assertEq(probe.attemptCount(), 1, string.concat(label, ": probe must fire once"));
        if (idx < 5) {
            assertFalse(probe.lastCallSucceeded(), string.concat(label, ": guarded reentry must fail"));
            assertEq(
                probe.lastRevertSelector(),
                ReentrancyGuard.ReentrancyGuardReentrantCall.selector,
                string.concat(label, ": must revert ReentrancyGuardReentrantCall")
            );
        } else if (idx == 5) {
            assertTrue(probe.lastCallSucceeded(), string.concat(label, ": same deployForwarder succeeds"));
            assertEq(probe.lastReturnedAddress(), expectedSameFwd, "same forwarder address");
        } else {
            assertTrue(probe.lastCallSucceeded(), string.concat(label, ": fresh deployForwarder succeeds"));
            assertEq(probe.lastReturnedAddress(), expectedFreshFwd, "fresh forwarder address");
            assertGt(expectedFreshFwd.code.length, 0, "fresh forwarder deployed");
        }
    }

    function _assertExactDistribution(
        address fwd,
        uint256 mult,
        address platTarget,
        address opTarget,
        address merchTarget
    ) internal view {
        assertEq(token.balanceOf(fwd), 0, "forwarder pinnedToken drained");
        assertEq(token.balanceOf(platTarget), EXP_PLAT_FEE * mult, "platform fee exact");
        assertEq(token.balanceOf(opTarget), EXP_OP_FEE * mult, "operator fee exact");
        assertEq(token.balanceOf(merchTarget), EXP_NET * mult, "merchant net exact");
    }

    function test_Reentrancy_SweepAllPathsBlockedAndExactBalances() public {
        // Test attacker token hook (firing on merchant leg) + attacker collector/recipient callbacks.
        for (uint256 i = 0; i < 7; i++) {
            bytes32 oid = keccak256(abi.encode("sw-tok", i));
            bytes32 foid = keccak256(abi.encode("sw-tok-fresh", i));
            SweepFactory.DepositTerms memory t = _terms(oid);
            SweepFactory.DepositTerms memory ft = _terms(foid);
            address dep = factory.computeAddress(t);
            address fdep = factory.computeAddress(ft);
            uint256 k = i + 1;

            token.mint(dep, GROSS);
            token.setTrigger(address(merchantAttacker), false);
            token.armAttack(factory, _allAttackPayloads(t, ft)[i], false);

            SweepFactory.SweepResult memory res = factory.sweep(SweepFactory.SweepItem(t, 0));
            assertEq(res.status, factory.STATUS_SWEPT());
            _assertReentryOutcome(token, i, dep, fdep, "sweep-token-hook");
            _assertExactDistribution(dep, k, address(platformAttacker), address(operatorAttacker), address(merchantAttacker));

            vm.expectRevert(abi.encodeWithSelector(SweepFactory.EmptyBalance.selector, dep));
            factory.sweep(SweepFactory.SweepItem(t, 0));
        }

        // Also attack from platform collector, operator collector, and merchant recipient callbacks.
        token.setTrigger(address(0), false);
        uint256 base = 7;
        address[3] memory actors = [
            address(platformAttacker),
            address(operatorAttacker),
            address(merchantAttacker)
        ];
        for (uint256 a = 0; a < 3; a++) {
            token.setCallbackEnabled(actors[a], true);
            for (uint256 i = 0; i < 7; i++) {
                bytes32 oid = keccak256(abi.encode("sw-cb", a, i));
                bytes32 foid = keccak256(abi.encode("sw-cb-fresh", a, i));
                SweepFactory.DepositTerms memory t = _terms(oid);
                SweepFactory.DepositTerms memory ft = _terms(foid);
                address dep = factory.computeAddress(t);
                address fdep = factory.computeAddress(ft);
                base += 1;

                token.mint(dep, GROSS);
                ReentryProbe(actors[a]).armAttack(factory, _allAttackPayloads(t, ft)[i], false);

                SweepFactory.SweepResult memory res = factory.sweep(SweepFactory.SweepItem(t, 0));
                assertEq(res.status, factory.STATUS_SWEPT());
                _assertReentryOutcome(ReentryProbe(actors[a]), i, dep, fdep, "sweep-payee-callback");
                _assertExactDistribution(dep, base, address(platformAttacker), address(operatorAttacker), address(merchantAttacker));
            }
            token.setCallbackEnabled(actors[a], false);
        }
    }

    function test_Reentrancy_SweepManyAllPathsBlockedAndExactBalances() public {
        for (uint256 i = 0; i < 7; i++) {
            bytes32 oid1 = keccak256(abi.encode("sm-1", i));
            bytes32 oid2 = keccak256(abi.encode("sm-2", i));
            bytes32 foid = keccak256(abi.encode("sm-fresh", i));
            SweepFactory.DepositTerms memory t1 = _terms(oid1);
            SweepFactory.DepositTerms memory t2 = _terms(oid2);
            SweepFactory.DepositTerms memory ft = _terms(foid);
            address d1 = factory.computeAddress(t1);
            address d2 = factory.computeAddress(t2);
            address fd = factory.computeAddress(ft);

            token.mint(d1, GROSS);
            token.mint(d2, GROSS);
            token.setCallbackEnabled(address(operatorAttacker), true);
            operatorAttacker.armAttack(factory, _allAttackPayloads(t1, ft)[i], false);

            SweepFactory.SweepItem[] memory batch = new SweepFactory.SweepItem[](3);
            batch[0] = SweepFactory.SweepItem(t1, 0);
            batch[1] = SweepFactory.SweepItem(t2, 0);
            batch[2] = SweepFactory.SweepItem(t1, 0); // duplicate must yield STATUS_EMPTY

            SweepFactory.SweepResult[] memory results = factory.sweepMany(batch);
            assertEq(results[0].status, factory.STATUS_SWEPT());
            assertEq(results[1].status, factory.STATUS_SWEPT());
            assertEq(results[2].status, factory.STATUS_EMPTY());
            _assertReentryOutcome(operatorAttacker, i, d1, fd, "sweepMany-operator-callback");
            _assertExactDistribution(d1, (i + 1) * 2, address(platformAttacker), address(operatorAttacker), address(merchantAttacker));
            assertEq(token.balanceOf(d2), 0);
        }
    }

    function test_Reentrancy_ClaimEscrowAllPathsBlockedAndExactBalances() public {
        // Blacklist all three payees so all three shares enter pendingEscrow.
        token.setBlacklisted(address(platformAttacker), true);
        token.setBlacklisted(address(operatorAttacker), true);
        token.setBlacklisted(address(merchantAttacker), true);

        address claimTarget = address(new ReentrantPayee());
        token.setCallbackEnabled(claimTarget, true);

        for (uint256 i = 0; i < 7; i++) {
            bytes32 oid = keccak256(abi.encode("ce", i));
            bytes32 foid = keccak256(abi.encode("ce-fresh", i));
            SweepFactory.DepositTerms memory t = _terms(oid);
            SweepFactory.DepositTerms memory ft = _terms(foid);
            address dep = factory.computeAddress(t);
            address fdep = factory.computeAddress(ft);

            token.mint(dep, GROSS);
            SweepFactory.SweepResult memory res = factory.sweep(SweepFactory.SweepItem(t, 0));
            assertEq(res.status, factory.STATUS_SWEPT());
            assertEq(factory.pendingEscrow(address(platformAttacker)), EXP_PLAT_FEE);
            assertEq(factory.pendingEscrow(address(operatorAttacker)), EXP_OP_FEE);
            assertEq(factory.pendingEscrow(address(merchantAttacker)), EXP_NET);

            // Platform claims with attacker token hook firing.
            token.setTrigger(claimTarget, false);
            token.armAttack(factory, _allAttackPayloads(t, ft)[i], false);
            vm.prank(address(platformAttacker));
            uint256 platClaimed = factory.claimEscrow(claimTarget);
            assertEq(platClaimed, EXP_PLAT_FEE);
            assertEq(factory.pendingEscrow(address(platformAttacker)), 0);
            _assertReentryOutcome(token, i, dep, fdep, "claimEscrow-token-hook");

            // Double claim reverts NoPendingEscrow.
            vm.prank(address(platformAttacker));
            vm.expectRevert(SweepFactory.NoPendingEscrow.selector);
            factory.claimEscrow(claimTarget);

            // Operator claims with receiver callback hook firing.
            ReentrantPayee(payable(claimTarget)).armAttack(factory, _allAttackPayloads(t, ft)[i], false);
            vm.prank(address(operatorAttacker));
            uint256 opClaimed = factory.claimEscrow(claimTarget);
            assertEq(opClaimed, EXP_OP_FEE);
            assertEq(factory.pendingEscrow(address(operatorAttacker)), 0);
            _assertReentryOutcome(ReentryProbe(claimTarget), i, dep, fdep, "claimEscrow-receiver-hook");

            // Merchant claims cleanly to distinct address.
            address merchAlt = address(uint160(0x7000 + i));
            vm.prank(address(merchantAttacker));
            uint256 merchClaimed = factory.claimEscrow(merchAlt);
            assertEq(merchClaimed, EXP_NET);
            assertEq(factory.pendingEscrow(address(merchantAttacker)), 0);
            assertEq(token.balanceOf(merchAlt), EXP_NET);
            assertEq(token.balanceOf(address(factory)), 0);
        }

        assertEq(token.balanceOf(claimTarget), (EXP_PLAT_FEE + EXP_OP_FEE) * 7);
    }

    function test_Reentrancy_RescueWrongTokenAllPathsBlockedAndExactBalances() public {
        uint256 wrongAmt = 123_456_789;
        wrongTok.setCallbackEnabled(address(merchantAttacker), true);

        for (uint256 i = 0; i < 7; i++) {
            bytes32 oid = keccak256(abi.encode("rwt", i));
            bytes32 foid = keccak256(abi.encode("rwt-fresh", i));
            SweepFactory.DepositTerms memory t = _terms(oid);
            SweepFactory.DepositTerms memory ft = _terms(foid);
            address dep = factory.computeAddress(t);
            address fdep = factory.computeAddress(ft);

            // Seed pinnedToken (must stay untouched!) and wrongTok.
            token.mint(dep, GROSS);
            wrongTok.mint(dep, wrongAmt);

            // Attack from wrongTok transfer hook.
            wrongTok.setTrigger(address(merchantAttacker), false);
            wrongTok.armAttack(factory, _allAttackPayloads(t, ft)[i], false);

            uint256 rescued = factory.rescueWrongToken(t, address(wrongTok));
            assertEq(rescued, wrongAmt);
            _assertReentryOutcome(wrongTok, i, dep, fdep, "rescueWrongToken-token-hook");
            assertEq(wrongTok.balanceOf(dep), 0);
            assertEq(token.balanceOf(dep), GROSS, "pinnedToken untouched by rescueWrongToken");

            vm.expectRevert(abi.encodeWithSelector(SweepFactory.EmptyBalance.selector, dep));
            factory.rescueWrongToken(t, address(wrongTok));

            // Attack from merchant recipient callback on a second rescue.
            wrongTok.mint(dep, wrongAmt);
            merchantAttacker.armAttack(factory, _allAttackPayloads(t, ft)[i], false);
            uint256 rescued2 = factory.rescueWrongToken(t, address(wrongTok));
            assertEq(rescued2, wrongAmt);
            _assertReentryOutcome(merchantAttacker, i, dep, fdep, "rescueWrongToken-recipient-hook");
            assertEq(token.balanceOf(dep), GROSS, "pinnedToken still untouched");
        }

        assertEq(wrongTok.balanceOf(address(merchantAttacker)), wrongAmt * 14);
    }

    function test_Reentrancy_RescueNativeAllPathsBlockedAndExactBalances() public {
        uint256 ethAmt = 0.5 ether;

        for (uint256 i = 0; i < 7; i++) {
            bytes32 oid = keccak256(abi.encode("rn", i));
            bytes32 foid = keccak256(abi.encode("rn-fresh", i));
            SweepFactory.DepositTerms memory t = _terms(oid);
            SweepFactory.DepositTerms memory ft = _terms(foid);
            address dep = factory.computeAddress(t);
            address fdep = factory.computeAddress(ft);

            token.mint(dep, GROSS);
            vm.deal(dep, ethAmt);
            merchantAttacker.armAttack(factory, _allAttackPayloads(t, ft)[i], false);

            uint256 rescued = factory.rescueNative(t);
            assertEq(rescued, ethAmt);
            _assertReentryOutcome(merchantAttacker, i, dep, fdep, "rescueNative-receive-hook");
            assertEq(dep.balance, 0);
            assertEq(token.balanceOf(dep), GROSS, "pinnedToken untouched by rescueNative");

            vm.expectRevert(abi.encodeWithSelector(SweepFactory.EmptyBalance.selector, dep));
            factory.rescueNative(t);
        }

        assertEq(address(merchantAttacker).balance, ethAmt * 7);
    }

    function test_Reentrancy_DeployForwarderSameAndFreshTermsHarmless() public {
        SweepFactory.DepositTerms memory t = _terms(keccak256("df-main"));
        SweepFactory.DepositTerms memory fresh = _terms(keccak256("df-fresh"));
        address dep = factory.computeAddress(t);
        address freshDep = factory.computeAddress(fresh);

        token.mint(dep, GROSS);
        token.setTrigger(address(platformAttacker), false);
        token.armAttack(factory, abi.encodeCall(SweepFactory.deployForwarder, (t)), false);

        factory.sweep(SweepFactory.SweepItem(t, 0));
        _assertReentryOutcome(token, 5, dep, freshDep, "df-same");
        _assertExactDistribution(dep, 1, address(platformAttacker), address(operatorAttacker), address(merchantAttacker));

        // Fresh forwarder deployed reentrantly during second sweep is empty and harmless.
        SweepFactory.DepositTerms memory t2 = _terms(keccak256("df-main-2"));
        address dep2 = factory.computeAddress(t2);
        token.mint(dep2, GROSS);
        token.armAttack(factory, abi.encodeCall(SweepFactory.deployForwarder, (fresh)), false);

        factory.sweep(SweepFactory.SweepItem(t2, 0));
        _assertReentryOutcome(token, 6, dep2, freshDep, "df-fresh");
        assertEq(token.balanceOf(freshDep), 0, "fresh forwarder has zero balance");
        _assertExactDistribution(dep2, 2, address(platformAttacker), address(operatorAttacker), address(merchantAttacker));
    }

    function test_Reentrancy_BubbledRevertInTryFlushFallsBackToEscrowSafely() public {
        SweepFactory.DepositTerms memory t = _terms(keccak256("bubble-1"));
        address dep = factory.computeAddress(t);
        token.mint(dep, GROSS);

        // When token DOES bubble up ReentrancyGuardReentrantCall during platform transfer,
        // tryFlushToken catches the revert (returns false) and falls back to pull-escrow.
        token.setTrigger(address(platformAttacker), false);
        token.armAttack(
            factory,
            abi.encodeCall(SweepFactory.sweep, (SweepFactory.SweepItem(t, 0))),
            true
        );

        // Emit confirms _settleFee took the escrow fallback after the bubbled reentry revert.
        vm.expectEmit(true, true, false, true, address(factory));
        emit SweepFactory.FeeTransferDeferred(dep, address(platformAttacker), EXP_PLAT_FEE);

        SweepFactory.SweepResult memory res = factory.sweep(SweepFactory.SweepItem(t, 0));
        assertEq(res.status, factory.STATUS_SWEPT());
        // State writes inside the reverting transfer (armed = false, attemptCount += 1) rolled back.
        assertTrue(token.armed(), "transfer reverted and rolled back armed flag");
        assertEq(token.attemptCount(), 0, "attemptCount rolled back with inner transfer revert");

        // Platform fee is safely escrowed in factory; operator & merchant paid exact to the unit.
        assertEq(token.balanceOf(dep), 0);
        assertEq(token.balanceOf(address(platformAttacker)), 0);
        assertEq(factory.pendingEscrow(address(platformAttacker)), EXP_PLAT_FEE);
        assertEq(token.balanceOf(address(factory)), EXP_PLAT_FEE);
        assertEq(token.balanceOf(address(operatorAttacker)), EXP_OP_FEE);
        assertEq(token.balanceOf(address(merchantAttacker)), EXP_NET);
    }
}

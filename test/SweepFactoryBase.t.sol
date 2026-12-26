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

abstract contract SweepFactoryTestBase is Test {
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
}

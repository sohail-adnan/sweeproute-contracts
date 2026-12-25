# sweeproute-contracts (MIT)

Public, verifiable, non-custodial smart contracts for **Base (ERC-20 / ETH)** and **BNB Smart Chain (BEP-20 / BNB)**.

- `src/SweepFactory.sol` — Counterfactual CREATE2 `DepositForwarder` + `SweepFactory` built on **OpenZeppelin v5.3.0** (`SafeERC20`, `ReentrancyGuard`, `Ownable2Step`, `Create2`, `EIP712`, `ECDSA`).
- Default fee: **`$1.00 USDT/USDC + 1.0%`** (dynamic decimals: `1e6` on Base 6-dec, `1e18` on BSC 18-dec).
- Immutable caps: `MAX_PLATFORM_FLAT_USD_MICROS = 1_000_000` (`$1.00`), `MAX_PLATFORM_FEE_BPS = 100` (`1.00%`), `MAX_OPERATOR_FEE_BPS = 1_500` (`15.00%`).
- Zero-gas cloud overrides via EIP-712 `FeePolicy`, with permissionless fallback to on-chain defaults if all clouds are unreachable.
- Verified `INIT_CODE_HASH`: `0xe36f04ca5250ef9eccb0265ec3cc53c7d73fa215fb5f42790704b23cce5067de` (`solc 0.8.24`, `paris`, optimizer `200`).

## Run Tests & Deploy
```bash
forge test -vv
forge script script/Deploy.s.sol:DeploySweepFactory --rpc-url base_sepolia --broadcast
```

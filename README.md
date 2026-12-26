# sweeproute-contracts (MIT)

Immutable, zero-admin, zero-oracle, non-custodial CREATE2 sweep contracts for v1 stablecoins:
- **Base Mainnet (8453):** Circle USDC (`0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913`, 6 decimals)
- **BNB Smart Chain (56):** Binance-Peg USDT (`0x55d398326f99059fF775485246999027B3197955`, 18 decimals)

## Security Guarantees (Issue #1 Audit Fixes)
- **No small-payment seizure:** sweeps strictly require `grossAmount >= minGrossAmount` and `netAmount > 0`.
- **No operator-fee bypass:** `chainId`, `factory`, `recipient`, `operatorCollector`, `orderId`, `token`, `expectedDecimals`, `flatFeeUsdMicros`, `platformFeeBps`, `operatorFeeBps`, and `minGrossAmount` are ALL committed in the `CREATE2` salt.
- **No owner confiscation / no raw cloud signer key:** `platformFeeCollector`, `pinnedToken`, and `pinnedDecimals` are `immutable`; zero post-deploy registry, oracle, or signer powers.
- **Wrong-token / accidental native rescue:** `rescueWrongToken()` and `rescueNative()` send 100% straight to `terms.recipient`; rescuing `pinnedToken` reverts.
- **Batch cap & fault isolation:** `sweepMany()` capped at `MAX_BATCH_SIZE = 50`.
- **Fee-on-transfer & mutable decimals guard:** checks `decimals() == pinnedDecimals` at sweep time and reports actual arrived recipient balance delta.
- **Vendored reproducible build:** OpenZeppelin `v5.3.0` and `forge-std` vendored under `lib/` — fresh clones run `forge test` with zero extra steps.

## Verified `INIT_CODE_HASH`
`0x546f5b5cfb1555857b797e65f501e94e08a7437872a57de88f7156b3673493f2` (`solc 0.8.24`, `evm_version = "paris"`, optimizer `200` runs).

## Test & Deploy
```bash
forge test -vv
FEE_COLLECTOR=0xYourMultisig forge script script/Deploy.s.sol:DeploySweepFactory --rpc-url base --broadcast --verify
```

## Testnet E2E Proof (one command)
Needs only native testnet gas in an ephemeral testnet wallet (Base Sepolia
ETH or BSC Testnet tBNB from a faucet). The script deploys a testnet-only
mock stablecoin (`tUSD`, not Circle USDC / Binance-Peg USDT) plus a
`SweepFactory` pinned to it, pays 50 tUSD to the CREATE2 deposit address,
waits for real block confirmations, sweeps, and verifies the exact
merchant/operator/platform balance split on-chain. Mainnet chain IDs are a
hard stop; an unfunded wallet stops before sending and prints the exact
address to fund.
```bash
PRIVATE_KEY=0x<ephemeral-testnet-key> ./scripts/testnet-e2e.sh
CHAIN=bsc-testnet PRIVATE_KEY=0x<ephemeral-testnet-key> ./scripts/testnet-e2e.sh
```
Evidence (addresses, tx hashes, balances before/after) is written to
`e2e-evidence.json`. `CHAIN=anvil` runs the identical flow locally.

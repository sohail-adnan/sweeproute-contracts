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
`0x546f5b5cfb1555857b797e65f501e94e08a7437872a57de88f7156b3673493f2` (`solc 0.8.24`, `evm_version = "paris"`, optimizer `200` runs; golden deposit address `0xd236E1DC5e7Af453357ba92711b7f58C319b909E`). This is the single final hash after the DepositForwarder extraction (#27) and the blacklisted-payee escrow integration (#25): escrow changes live in `src/SweepFactory.sol` and do not change `DepositForwarder` creation code, so the hash did not move again. Rust repos (`sweeproute-cloud`, `sweeproute-node`) consume this exact pin from `sweeproute-core` and assert the same salt/deposit/calldata golden vector on `main` (CONTRACTS.md C11); any hash move needs paired consumer re-pins before parity is claimed again.

## Test & Deploy (Pre-Broadcast Ceremony)
```bash
forge test -vv
python3 scripts/test_deploy_ceremony_anvil.py

# Allowlist file must live under ./deploy (foundry.toml fs_permissions read scope):
#   ./deploy/allowlist.json  ->  {"allowedFeeCollectors": ["0xYourMultisig"]}
FEE_COLLECTOR=0xYourMultisig \
CONFIRM_FEE_COLLECTOR=0xYourMultisig \
ALLOWLIST_PATH=./deploy/allowlist.json \
REQUIRE_COLLECTOR_CODE=true \
EXPECTED_INIT_CODE_HASH=0x546f5b5cfb1555857b797e65f501e94e08a7437872a57de88f7156b3673493f2 \
EXPECTED_FACTORY_ADDRESS=0xPrecomputedFactoryAddress \
DEPLOY_SALT=0x0000000000000000000000000000000000000000000000000000000000000001 \
forge script script/Deploy.s.sol:DeploySweepFactory --rpc-url base --broadcast --verify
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

## Vendored libraries and root Rust configuration (decision, 2026-12-27)

The vendored `lib/` tree is kept whole on purpose, and pruning the files that no import reaches today was rejected for this release. The checkout has 384 files and the vendored tree has 335 of them, while the production contracts are only two files, so the size cost is real and is stated plainly here. The reason to keep the whole tree is reproducibility: clause `C16` mandates a vendored fresh-clone build with a pinned licence inventory in `docs/LICENCES.md`, a pruned tree turns the next OpenZeppelin or forge-std upgrade into a manual file-by-file diff instead of a clean vendor refresh, and an independent contract audit must be able to rebuild the exact audited tree from a fresh clone with zero extra steps. The prune may be revisited only in a clause-first pull request that keeps the reachable files plus both licence files, names the pruned set and the exact upstream revisions in the licence inventory, and proves the fresh-clone build and test on the exact head.

The root `rust-toolchain.toml`, `rustfmt.toml`, `clippy.toml`, and `deny.toml` files are also kept on purpose even though this repository has zero Rust code today. Clause `C12.I1` mandates those root files so that they govern any nested Rust crate the moment Rust code lands, and the quality gate fails if any of them is deleted. Removing them would weaken a binding clause for a four-file saving, so the removal was rejected with that evidence.

# SweepRoute Contracts — module inventory

This file is the module registry for this repository, clause C17. It
lists every production module, the clause that governs it, what it
depends on, and the numbered defects that trace to it. The matching
registry for the Rust side is `src/registry.rs` in sweeproute-core,
clause CORE-13, where each optional module has a Cargo feature with
the same name as the module and an off module is not compiled.

Deployed contracts are immutable, so this repository has no runtime
feature flag and must never grow one. A switch that enables code after
deployment would break clause C1, which forbids any owner, admin,
upgrade proxy or policy signer. Modularity on chain means separate
contracts with separate deployments. Turning a capability off means
not deploying it, and turning a new capability on means deploying a
new contract and re-pinning every golden value that moves, in the
order contracts first, then core, then node and cloud together.

## Production modules

| Module | Lines | Runtime size | Clause | Depends on | Role |
| --- | ---: | ---: | --- | --- | --- |
| `src/SweepFactory.sol` | 677 | 13,910 bytes | C1 to C5, C7, C8, C10, C15 | OpenZeppelin `ReentrancyGuard`, `SafeERC20`, `Create2`, `DepositForwarder` | Immutable factory. It validates terms, derives the CREATE2 salt and deposit address, quotes the fee split, sweeps, rescues wrong tokens and native coin, and holds blacklist escrow. |
| `src/DepositForwarder.sol` | 54 | 1,704 bytes | C1, C2 | OpenZeppelin `SafeERC20` | Immutable zero-storage forwarder deployed counterfactually by CREATE2. Only its deploying factory can flush funds, and its creation code hash is the single pinned `INIT_CODE_HASH`. |
| `src/WalletFactory.sol` | 119 | 8,094 bytes | C19 | OpenZeppelin `Create2`, `PartyWallet` | Immutable issuer and registry for party contract wallets. It deploys one wallet per party id via CREATE2 with a chain-free salt, holds no funds, and cannot change an issued wallet. |
| `src/PartyWallet.sol` | 285 | 5,428 bytes | C19 | OpenZeppelin `SafeERC20`, `ReentrancyGuard`, `SweepFactory` (fee quotes only) | One contract wallet per party (platform, operator, merchant). It receives settlements, holds the stablecoin fee balance and the native gas float, accrues fee claims priced by `SweepFactory.quoteSplit`, sweeps the platform share at its immutable cap, pauses outgoing transfers above its immutable hard cap, and supports owner-key rotation and recovery-key rescue. |
| `script/Deploy.s.sol` | 203 | not deployed | C9, C16 | Foundry script cheatcodes, `SweepFactory` | Deploy ceremony. It refuses misconfiguration and verifies the deployed factory against the pinned hash and address. |
| `script/TestnetMockStablecoin.sol` | 39 | testnet only | C6 | OpenZeppelin `ERC20` | Testnet mock token. It is never a production dependency and must never be pinned as a production token. |
| `relayer/gas_only_relayer.py` | 168 | not deployed | C18 | stdlib only | Gas-only relayer. It validates the chain, allowlisted factory, zero value, `sweepMany` selector and batch `minNetAmount`, then signs only `sweepMany` transactions with `cast`; it holds no node keys and is never a contract. |
| `golden-vectors.json` | 111 | not deployed | C11, C17, STD-2, STD-3 | checked by `scripts/check_golden_vectors.py` | The single golden file for constants, the chain and token registry, the salt, deposit address and calldata vector, the fee vectors and the sweep status codes. Core mirrors these values once and node and cloud consume core. |

Sizes are from `forge build --sizes` with solc 0.8.24, the Paris EVM
version and 200 optimizer runs, as pinned in `foundry.toml`.

## Money rules exist once per side, proven equal

The fee mathematics exists once on chain in `SweepFactory.quoteSplit`
and once off chain in sweeproute-core `fees`, clause CORE-1. That is
not duplication to delete, because the chain must enforce the split
without trusting any server, and the server must quote the same split
before a deposit address is shown. The two copies are proven equal by
the golden fee vectors in `golden-vectors.json`, by the core golden
tests, and by the contracts golden tests. The checker in
`scripts/check_golden_vectors.py` recomputes the fee vectors as a
test oracle for the golden file only, and it is never production
code. Any fee change lands in the contracts clause first, then in
core, then in both consumers at the same core revision.

## Numbered defects and traceability

| Defect | Finding | Clause | State |
| --- | --- | --- | --- |
| D1 | The golden checker ignored the chain registry and the fee vectors, so the stale null token pin for chain 97 passed while core CORE-7 had already pinned the token. | C17 | Fixed in the same change that added this file. The checker now validates both sections and its self-test rejects a null pin, a malformed pin, a missing chain and a drifted fee vector. |
| D2 | `SweepFactory.sol` is a 677-line god module that holds term validation, salt derivation, fee quoting, sweeping, rescue and escrow in one contract. | C1 to C5 | Open and deliberately not split in this change. Splitting it into libraries changes the factory bytecode and needs its own clause, its own golden re-pin and a full re-audit, so it stays a separate story and is never bundled with a registry change. |
| D3 | The chain 97 factory is not deployed or proven, so the token pin alone must enable nothing. | C17, CORE-7 | Open by design. The factory stays environment-pinned and unset until a testnet deployment is proven, and no invoice can be created on chain 97 from the token pin alone. |
| D4 | There is no runtime switch to disable a deployed capability. | C1 | Closed as not a defect. Immutability is the security property, and the off switch for a bad deployment is a new deployment plus consumer re-pins, recorded here so nobody adds an admin flag later. |

## Rollback

Reverting the change that added this file restores the previous
golden file and checker. That rollback also restores defect D1, so a
rollback must be followed by a new fix for C17 before the next
release, and the stale chain 97 pin must never be treated as correct
again.

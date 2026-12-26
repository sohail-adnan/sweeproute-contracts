# Dependency & Licence Inventory

All Solidity dependencies are vendored directly in `lib/` (no floating git submodules or package-manager ranges) and mapped in `remappings.txt`. The compiler version is pinned in `foundry.toml`.

| Dependency | Remapping / Config | Exact Version / Rev | Licence | Source |
| --- | --- | --- | --- | --- |
| `openzeppelin-contracts` | `@openzeppelin/contracts/=lib/openzeppelin-contracts/contracts/` | `5.3.0` (vendored at repo commit `229d74ea2fb6bca8ffbfaf00dc78379934593ea9`) | `MIT` (`lib/openzeppelin-contracts/LICENSE`) | `https://github.com/OpenZeppelin/openzeppelin-contracts` |
| `forge-std` | `forge-std/=lib/forge-std/src/` | vendored at repo commit `229d74ea2fb6bca8ffbfaf00dc78379934593ea9` | `MIT OR Apache-2.0` (`lib/forge-std/LICENSE-MIT`, `lib/forge-std/LICENSE-APACHE`) | `https://github.com/foundry-rs/forge-std` |
| `solc` | `foundry.toml` `solc_version` | `0.8.24` | `GPL-3.0-or-later` | `https://github.com/ethereum/solidity` |

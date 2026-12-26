#!/usr/bin/env python3
"""Anvil E2E test for DeploySweepFactory pre-broadcast ceremony and post-deploy assertions (C9.R1 / C9.F1).

Runs the actual `forge script script/Deploy.s.sol:DeploySweepFactory` against local Anvil instances:
- Wrong chainId (31337) fails pre-broadcast with UnsupportedChainId.
- Mismatched CONFIRM_FEE_COLLECTOR fails pre-broadcast with FeeCollectorMismatch.
- Collector absent from ALLOWLIST_PATH JSON file fails pre-broadcast with FeeCollectorNotAllowlisted.
- EOA collector with REQUIRE_COLLECTOR_CODE=true fails pre-broadcast with CollectorNotContract.
- Wrong EXPECTED_INIT_CODE_HASH fails pre-broadcast with InitCodeHashMismatch.
- Unconfirmed testnet PINNED_TOKEN override fails pre-broadcast with TestnetTokenOverrideUnconfirmed.
- Wrong EXPECTED_FACTORY_ADDRESS fails pre-broadcast with PredictedFactoryMismatch.
- Omitted EXPECTED_INIT_CODE_HASH / EXPECTED_FACTORY_ADDRESS fail pre-broadcast.
- Mainnet 8453 and 56 refuse REQUIRE_COLLECTOR_CODE=false.
- Happy-path broadcast succeeds and on-chain immutables match predicted address/collector/token/decimals/hash.
"""
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import urllib.request

EXPECTED_INIT_HASH = "0x546f5b5cfb1555857b797e65f501e94e08a7437872a57de88f7156b3673493f2"
# Default Anvil account #0 (public test key ONLY — zero real funds, never mainnet).
TEST_PK = "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80"
EOA_ADDR = "0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266"
ALT_ADDR = "0x70997970C51812dc3A010C7d01b50e0d17dc79C8"
CREATE2_DEPLOYER = "0x4e59b44847b379578588920cA78FbF26c0B4956C"
DEPLOY_SALT = "0x0000000000000000000000000000000000000000000000000000000000000007"


def find_bin(name: str) -> str:
    found = shutil.which(name)
    if found:
        return found
    candidate = os.path.expanduser(f"~/.foundry/bin/{name}")
    if os.path.isfile(candidate):
        return candidate
    raise RuntimeError(f"missing required binary: {name}")


FORGE = find_bin("forge")
CAST = find_bin("cast")
ANVIL = find_bin("anvil")


def free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def wait_rpc(url: str) -> None:
    payload = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "eth_chainId", "params": []}).encode()
    for _ in range(50):
        try:
            req = urllib.request.Request(url, data=payload, headers={"Content-Type": "application/json"})
            with urllib.request.urlopen(req, timeout=2) as resp:
                if resp.status == 200:
                    return
        except Exception:
            time.sleep(0.1)
    raise RuntimeError(f"anvil RPC did not come up at {url}")


def start_anvil(chain_id: int):
    port = free_port()
    url = f"http://127.0.0.1:{port}"
    proc = subprocess.Popen(
        [ANVIL, "--port", str(port), "--chain-id", str(chain_id), "--silent"],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    wait_rpc(url)
    return proc, url


def require(cond: bool, msg: str) -> None:
    if not cond:
        raise RuntimeError(msg)


def run_cmd(cmd, env=None, timeout: int = 120):
    merged = os.environ.copy()
    if env:
        for k, v in env.items():
            if v is None:  # explicit omission probe (C9.R1: cannot be omitted)
                merged.pop(k, None)
            else:
                merged[k] = v
    return subprocess.run(cmd, env=merged, text=True, capture_output=True, timeout=timeout)


def deploy_contract(rpc_url: str, target: str, ctor_args=None) -> str:
    cmd = [FORGE, "create", target, "--rpc-url", rpc_url, "--private-key", TEST_PK, "--broadcast"]
    if ctor_args:
        cmd += ["--constructor-args", *ctor_args]
    res = run_cmd(cmd, timeout=120)
    if res.returncode != 0:
        raise RuntimeError(f"forge create {target} failed:\n{res.stdout}\n{res.stderr}")
    m = re.search(r"Deployed to:\s*(0x[0-9a-fA-F]{40})", res.stdout + res.stderr)
    if not m:
        raise RuntimeError(f"could not parse deployed address:\n{res.stdout}\n{res.stderr}")
    return m.group(1)


def run_deploy_script(rpc_url: str, env: dict, broadcast: bool = False):
    cmd = [
        FORGE, "script", "script/Deploy.s.sol:DeploySweepFactory",
        "--rpc-url", rpc_url,
        "--private-key", TEST_PK,
    ]
    if broadcast:
        cmd.append("--broadcast")
    return run_cmd(cmd, env=env, timeout=120)


def assert_script_fails(label: str, rpc_url: str, env: dict, expected_substr: str):
    res = run_deploy_script(rpc_url, env, broadcast=False)
    combined = res.stdout + res.stderr
    require(res.returncode != 0, f"{label}: expected failure, got success:\n{combined[-800:]}")
    require(expected_substr in combined, f"{label}: missing '{expected_substr}' in:\n{combined[-1200:]}")
    print(f"[PASS] {label}")


def main():
    anvil_bad = anvil_ok = None
    deploy_dir = os.path.join(os.getcwd(), "deploy")
    os.makedirs(deploy_dir, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=deploy_dir) as td:
        allow_path = os.path.join(td, "allowlist.json")
        try:
            # 1. Wrong chainId (31337) must fail pre-broadcast.
            anvil_bad, bad_url = start_anvil(31337)
            with open(allow_path, "w") as f:
                json.dump({"allowedFeeCollectors": [EOA_ADDR]}, f)
            assert_script_fails(
                "wrong_chain_31337",
                bad_url,
                {
                    "FEE_COLLECTOR": EOA_ADDR,
                    "CONFIRM_FEE_COLLECTOR": EOA_ADDR,
                    "ALLOWLIST_PATH": allow_path,
                    "REQUIRE_COLLECTOR_CODE": "false",
                    "EXPECTED_INIT_CODE_HASH": EXPECTED_INIT_HASH,
                    "EXPECTED_FACTORY_ADDRESS": ALT_ADDR,
                    "DEPLOY_SALT": DEPLOY_SALT,
                },
                "UnsupportedChainId",
            )
            anvil_bad.terminate()
            anvil_bad.wait(timeout=5)
            anvil_bad = None

            # 2. Valid testnet chainId (84532): deploy mock token (6 dec) + contract collector stub.
            anvil_ok, ok_url = start_anvil(84532)
            token_addr = deploy_contract(ok_url, "test/SweepFactoryBase.t.sol:MockToken", ["USDC", "6", "false"])
            # Deploy a minimal contract collector (DepositForwarder has zero ctor args & real bytecode).
            collector_addr = deploy_contract(ok_url, "src/DepositForwarder.sol:DepositForwarder")

            with open(allow_path, "w") as f:
                json.dump({"allowedFeeCollectors": [collector_addr, EOA_ADDR]}, f)

            # Compute exact expected CREATE2 factory address independently with cast.
            factory_bytecode = run_cmd([FORGE, "inspect", "src/SweepFactory.sol:SweepFactory", "bytecode"]).stdout.strip()
            ctor_encoded = run_cmd([
                CAST, "abi-encode", "constructor(address,address,uint8)",
                collector_addr, token_addr, "6",
            ]).stdout.strip().removeprefix("0x")
            init_code = factory_bytecode + ctor_encoded
            init_hash = run_cmd([CAST, "keccak", init_code]).stdout.strip()
            predicted = run_cmd([
                CAST, "create2",
                "--deployer", CREATE2_DEPLOYER,
                "--salt", DEPLOY_SALT,
                "--init-code-hash", init_hash,
            ]).stdout.strip().split()[0]

            base_env = {
                "FEE_COLLECTOR": collector_addr,
                "CONFIRM_FEE_COLLECTOR": collector_addr,
                "ALLOWLIST_PATH": allow_path,
                "REQUIRE_COLLECTOR_CODE": "true",
                "EXPECTED_INIT_CODE_HASH": EXPECTED_INIT_HASH,
                "EXPECTED_FACTORY_ADDRESS": predicted,
                "PINNED_TOKEN": token_addr,
                "CONFIRM_PINNED_TOKEN": token_addr,
                "PINNED_DECIMALS": "6",
                "DEPLOY_SALT": DEPLOY_SALT,
            }

            assert_script_fails(
                "collector_confirm_mismatch",
                ok_url,
                {**base_env, "CONFIRM_FEE_COLLECTOR": ALT_ADDR},
                "FeeCollectorMismatch",
            )
            assert_script_fails(
                "collector_not_in_allowlist_file",
                ok_url,
                {**base_env, "FEE_COLLECTOR": ALT_ADDR, "CONFIRM_FEE_COLLECTOR": ALT_ADDR},
                "FeeCollectorNotAllowlisted",
            )
            assert_script_fails(
                "eoa_rejected_when_require_collector_code_true",
                ok_url,
                {**base_env, "FEE_COLLECTOR": EOA_ADDR, "CONFIRM_FEE_COLLECTOR": EOA_ADDR},
                "CollectorNotContract",
            )
            assert_script_fails(
                "wrong_expected_init_code_hash",
                ok_url,
                {**base_env, "EXPECTED_INIT_CODE_HASH": "0x" + "11" * 32},
                "InitCodeHashMismatch",
            )
            assert_script_fails(
                "unconfirmed_testnet_token_override",
                ok_url,
                {**base_env, "CONFIRM_PINNED_TOKEN": ALT_ADDR},
                "TestnetTokenOverrideUnconfirmed",
            )
            assert_script_fails(
                "wrong_expected_factory_address",
                ok_url,
                {**base_env, "EXPECTED_FACTORY_ADDRESS": ALT_ADDR},
                "PredictedFactoryMismatch",
            )
            assert_script_fails(
                "zero_expected_init_code_hash_rejected",
                ok_url,
                {**base_env, "EXPECTED_INIT_CODE_HASH": "0x" + "00" * 32},
                "MissingRequiredCeremonyParam",
            )
            assert_script_fails(
                "zero_expected_factory_address_rejected",
                ok_url,
                {**base_env, "EXPECTED_FACTORY_ADDRESS": "0x" + "00" * 20},
                "MissingRequiredCeremonyParam",
            )

            assert_script_fails(
                "omitted_expected_init_code_hash_rejected",
                ok_url,
                {**base_env, "EXPECTED_INIT_CODE_HASH": None},
                "EXPECTED_INIT_CODE_HASH",
            )
            assert_script_fails(
                "omitted_expected_factory_address_rejected",
                ok_url,
                {**base_env, "EXPECTED_FACTORY_ADDRESS": None},
                "EXPECTED_FACTORY_ADDRESS",
            )

            # 3. Happy-path full broadcast on Anvil!
            ok_res = run_deploy_script(ok_url, base_env, broadcast=True)
            combined = ok_res.stdout + ok_res.stderr
            require(ok_res.returncode == 0, f"happy-path deploy failed:\n{combined[-1500:]}")

            got_collector = run_cmd([CAST, "call", predicted, "platformFeeCollector()(address)", "--rpc-url", ok_url], timeout=15).stdout.strip()
            got_token = run_cmd([CAST, "call", predicted, "pinnedToken()(address)", "--rpc-url", ok_url], timeout=15).stdout.strip()
            got_dec = run_cmd([CAST, "call", predicted, "pinnedDecimals()(uint8)", "--rpc-url", ok_url], timeout=15).stdout.strip()
            got_hash = run_cmd([CAST, "call", predicted, "INIT_CODE_HASH()(bytes32)", "--rpc-url", ok_url], timeout=15).stdout.strip()

            require(got_collector.lower() == collector_addr.lower(), f"collector mismatch: {got_collector} != {collector_addr}")
            require(got_token.lower() == token_addr.lower(), f"token mismatch: {got_token} != {token_addr}")
            require(got_dec == "6", f"decimals mismatch: {got_dec}")
            require(got_hash.lower() == EXPECTED_INIT_HASH.lower(), f"hash mismatch: {got_hash} != {EXPECTED_INIT_HASH}")
            print(f"[PASS] happy_path_broadcast factory={predicted} collector={got_collector} hash={got_hash}")

            # 4. Mainnet (8453) MUST refuse REQUIRE_COLLECTOR_CODE=false pre-broadcast.
            anvil_bad, main_url = start_anvil(8453)
            assert_script_fails(
                "mainnet_refuses_disable_collector_code",
                main_url,
                {
                    "FEE_COLLECTOR": EOA_ADDR,
                    "CONFIRM_FEE_COLLECTOR": EOA_ADDR,
                    "ALLOWLIST_PATH": allow_path,
                    "REQUIRE_COLLECTOR_CODE": "false",
                    "EXPECTED_INIT_CODE_HASH": EXPECTED_INIT_HASH,
                    "EXPECTED_FACTORY_ADDRESS": predicted,
                    "DEPLOY_SALT": DEPLOY_SALT,
                },
                "CollectorCodeCheckMandatoryOnMainnet",
            )
            anvil_bad.terminate(); anvil_bad.wait(timeout=5); anvil_bad = None
            # BSC mainnet (56) MUST also refuse REQUIRE_COLLECTOR_CODE=false.
            anvil_bad, bsc_url = start_anvil(56)
            assert_script_fails(
                "bsc_mainnet_refuses_disable_collector_code",
                bsc_url,
                {
                    "FEE_COLLECTOR": EOA_ADDR,
                    "CONFIRM_FEE_COLLECTOR": EOA_ADDR,
                    "ALLOWLIST_PATH": allow_path,
                    "REQUIRE_COLLECTOR_CODE": "false",
                    "EXPECTED_INIT_CODE_HASH": EXPECTED_INIT_HASH,
                    "EXPECTED_FACTORY_ADDRESS": predicted,
                    "DEPLOY_SALT": DEPLOY_SALT,
                },
                "CollectorCodeCheckMandatoryOnMainnet",
            )
            print("ALL DEPLOY CEREMONY ANVIL PROBES PASSED")
        finally:
            for p in (anvil_bad, anvil_ok):
                if p is not None and p.poll() is None:
                    p.terminate()
                    p.wait(timeout=5)
    try:
        os.rmdir(deploy_dir)
    except OSError:
        pass


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
"""End-to-end Anvil proof for SweepRoute's standalone external gas-only relayer.

Proves:
1. Relayer refuses disallowed factory (403), non-zero value (400), wrong selector (400),
   and `minNetAmount == 0` (400) before touching the chain.
2. Customer transfers $50 mock USDC (6 dec) to predicted CREATE2 deposit address.
3. Calling POST /submit with exact sweeproute-node payload broadcasts sweepMany() via
   the gas-only relayer, verifies receipt status 0x1, and yields exact on-chain balances:
   deposit=0, merchant=47500000, operator=1000000, platform=1500000.
"""
import http.server
import json
import os
import pathlib
import shutil
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import gas_only_relayer  # noqa: E402

# Public Anvil default dev account #0/#1/#2/#3 (never real funds or secrets).
ANVIL_KEY_0 = "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80"
PLATFORM = "0x70997970C51812dc3A010C7d01b50e0d17dc79C8"
OPERATOR = "0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC"
MERCHANT = "0x90F79bf6EB2c4f870365E785982E1f101E93b906"
CHAIN_ID = 31337
ANVIL_PORT = 18545
RPC_URL = f"http://127.0.0.1:{ANVIL_PORT}"


def find_bin(name: str) -> str:
    found = shutil.which(name)
    if found:
        return found
    candidate = pathlib.Path.home() / ".foundry" / "bin" / name
    if candidate.exists():
        return str(candidate)
    raise FileNotFoundError(f"missing {name}")


def run(cmd: list[str], cwd: pathlib.Path | None = None) -> str:
    proc = subprocess.run(cmd, cwd=cwd, text=True, capture_output=True, check=False)
    if proc.returncode != 0:
        raise RuntimeError(f"command failed: {' '.join(cmd)}\n{proc.stderr}\n{proc.stdout}")
    return proc.stdout.strip()


def post_json(url: str, body: dict) -> tuple[int, dict]:
    req = urllib.request.Request(
        url,
        data=json.dumps(body).encode("utf-8"),
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=20) as resp:
            return resp.status, json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as exc:
        return exc.code, json.loads(exc.read().decode("utf-8"))


def main() -> int:
    root = pathlib.Path(__file__).resolve().parent.parent
    forge = find_bin("forge")
    cast = find_bin("cast")
    anvil = find_bin("anvil")

    anvil_proc = subprocess.Popen(
        [anvil, "--host", "127.0.0.1", "--port", str(ANVIL_PORT), "--chain-id", str(CHAIN_ID), "--silent"],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    server = None
    try:
        # Wait for Anvil RPC
        for _ in range(30):
            try:
                run([cast, "block-number", "--rpc-url", RPC_URL])
                break
            except Exception:
                time.sleep(0.2)

        # Deploy MockToken (6 dec) and immutable SweepFactory
        run([forge, "build"], cwd=root)
        tok_out = json.loads(
            run(
                [
                    forge,
                    "create",
                    "test/SweepFactoryBase.t.sol:MockToken",
                    "--rpc-url",
                    RPC_URL,
                    "--private-key",
                    ANVIL_KEY_0,
                    "--broadcast",
                    "--json",
                    "--constructor-args",
                    "MockUSDC",
                    "6",
                    "false",
                ],
                cwd=root,
            )
        )
        token = tok_out["deployedTo"]

        fac_out = json.loads(
            run(
                [
                    forge,
                    "create",
                    "src/SweepFactory.sol:SweepFactory",
                    "--rpc-url",
                    RPC_URL,
                    "--private-key",
                    ANVIL_KEY_0,
                    "--broadcast",
                    "--json",
                    "--constructor-args",
                    PLATFORM,
                    token,
                    "6",
                ],
                cwd=root,
            )
        )
        factory = fac_out["deployedTo"]

        order_id = run([cast, "keccak", "relayer-e2e-order-1"])
        terms_tuple = f"({MERCHANT},{OPERATOR},{order_id},{token},6,1000000,100,200,50000000)"
        deposit = run(
            [
                cast,
                "call",
                factory,
                "computeAddress((address,address,bytes32,address,uint8,uint32,uint16,uint16,uint256))(address)",
                terms_tuple,
                "--rpc-url",
                RPC_URL,
            ]
        )

        # Fund deposit with $50.000000 mock USDC
        run(
            [
                cast,
                "send",
                token,
                "mint(address,uint256)",
                deposit,
                "50000000",
                "--rpc-url",
                RPC_URL,
                "--private-key",
                ANVIL_KEY_0,
            ]
        )

        sig = "sweepMany(((address,address,bytes32,address,uint8,uint32,uint16,uint16,uint256),uint256)[])"
        good_data = run([cast, "calldata", sig, f"[({terms_tuple},47500000)]"])
        zero_min_data = run([cast, "calldata", sig, f"[({terms_tuple},0)]"])

        handler = gas_only_relayer.make_handler(
            allowed_chains={CHAIN_ID},
            allowed_factories={factory.lower()},
            rpc_url=RPC_URL,
            private_key=ANVIL_KEY_0,
            cast_bin=cast,
        )
        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
        port = server.server_address[1]
        threading.Thread(target=server.serve_forever, daemon=True).start()
        submit_url = f"http://127.0.0.1:{port}/submit"

        # Negative guards: bad factory, non-zero value, wrong selector, minNetAmount == 0
        st, _ = post_json(submit_url, {"chainId": CHAIN_ID, "to": "0x0000000000000000000000000000000000000001", "value": "0", "data": good_data})
        assert st == 403, f"expected 403 for bad factory, got {st}"
        st, _ = post_json(submit_url, {"chainId": CHAIN_ID, "to": factory, "value": "1", "data": good_data})
        assert st == 400, f"expected 400 for non-zero value, got {st}"
        st, _ = post_json(submit_url, {"chainId": CHAIN_ID, "to": factory, "value": "0", "data": "0xdeadbeef"})
        assert st == 400, f"expected 400 for bad selector, got {st}"
        st, _ = post_json(submit_url, {"chainId": CHAIN_ID, "to": factory, "value": "0", "data": zero_min_data})
        assert st == 400, f"expected 400 for minNetAmount==0, got {st}"

        # Positive E2E sweep through relayer
        st, body = post_json(submit_url, {"chainId": CHAIN_ID, "to": factory, "value": "0", "data": good_data})
        assert st == 200 and body.get("txHash", "").startswith("0x"), (st, body)
        tx_hash = body["txHash"]

        receipt = json.loads(run([cast, "receipt", tx_hash, "--rpc-url", RPC_URL, "--json"]))
        assert str(receipt.get("status")) in ("0x1", "1"), receipt

        def bal(addr: str) -> int:
            raw = run([cast, "call", token, "balanceOf(address)(uint256)", addr, "--rpc-url", RPC_URL])
            return int(raw.split()[0])

        assert bal(deposit) == 0, bal(deposit)
        assert bal(MERCHANT) == 47_500_000, bal(MERCHANT)
        assert bal(OPERATOR) == 1_000_000, bal(OPERATOR)
        assert bal(PLATFORM) == 1_500_000, bal(PLATFORM)

        print(f"OK: gas-only relayer Anvil E2E passed (tx={tx_hash}, merchant=47500000, operator=1000000, platform=1500000)")
        return 0
    finally:
        if server is not None:
            server.shutdown()
        anvil_proc.terminate()
        try:
            anvil_proc.wait(timeout=5)
        except Exception:
            anvil_proc.kill()


if __name__ == "__main__":
    raise SystemExit(main())

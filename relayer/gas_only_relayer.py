#!/usr/bin/env python3
"""Minimal external gas-only relayer service for SweepRoute (`RELAYER_URL` target).

Kept strictly outside `sweeproute-node` so the node container holds ZERO private keys.
Safety invariants enforced before signing/broadcasting:
  - `chainId` must be in `ALLOWED_CHAIN_IDS`
  - `to` must be in `ALLOWED_FACTORIES` (allowlisted immutable `SweepFactory`)
  - `value` must be `"0"` (relayer pays gas only, never transfers ETH/BNB)
  - `data` selector must be `0xde7b4662` (`sweepMany((DepositTerms,uint256)[])`)
  - Every batch item must carry `minNetAmount > 0` (1..=50 items)
  - Optional bearer token via `RELAYER_AUTH_TOKEN`
"""
import hmac
import http.server
import json
import os
import subprocess
import sys

SWEEP_MANY_SELECTOR = "0xde7b4662"
WORDS_PER_ITEM = 10  # 9 DepositTerms words + 1 minNetAmount word


def validate_relayer_request(payload: dict, allowed_chains: set[int], allowed_factories: set[str]) -> tuple[int, str, str]:
    chain_id = int(payload.get("chainId", -1))
    if chain_id not in allowed_chains:
        raise ValueError(f"disallowed chainId: {chain_id}")

    to = str(payload.get("to", "")).strip().lower()
    if to not in allowed_factories:
        raise PermissionError(f"factory not allowlisted: {to}")

    value = str(payload.get("value", "0")).strip()
    if value not in ("0", "0x0", ""):
        raise ValueError("relayer refuses non-zero value")

    data = str(payload.get("data", "")).strip().lower()
    if not data.startswith(SWEEP_MANY_SELECTOR):
        raise ValueError("only sweepMany selector 0xde7b4662 is permitted")

    body_hex = data[10:]
    if len(body_hex) < 128 or len(body_hex) % 64 != 0:
        raise ValueError("malformed sweepMany ABI payload")

    offset = int(body_hex[0:64], 16)
    if offset != 32:
        raise ValueError(f"unexpected ABI array offset: {offset}")
    count = int(body_hex[64:128], 16)
    if count == 0 or count > 50:
        raise ValueError(f"invalid batch count: {count}")

    expected_words = 2 + count * WORDS_PER_ITEM
    if len(body_hex) != expected_words * 64:
        raise ValueError("ABI length does not match item count")

    for i in range(count):
        base = 2 + i * WORDS_PER_ITEM
        min_net_word = body_hex[(base + 9) * 64 : (base + 10) * 64]
        min_net = int(min_net_word, 16)
        if min_net == 0:
            raise ValueError(f"item {i} has minNetAmount == 0 (refused)")

    return chain_id, to, data


def broadcast_sweep_many(rpc_url: str, private_key: str, factory: str, calldata: str, cast_bin: str = "cast") -> str:
    proc = subprocess.run(
        [
            cast_bin,
            "send",
            factory,
            calldata,
            "--rpc-url",
            rpc_url,
            "--private-key",
            private_key,
            "--json",
        ],
        text=True,
        capture_output=True,
        check=False,
    )
    if proc.returncode != 0:
        raise RuntimeError(f"cast send failed: {(proc.stderr or proc.stdout).strip()}")
    parsed = json.loads(proc.stdout)
    tx_hash = str(parsed.get("transactionHash", "")).lower()
    if not tx_hash.startswith("0x") or len(tx_hash) != 66:
        raise RuntimeError(f"missing transactionHash in cast output: {proc.stdout}")
    if str(parsed.get("status", "0x1")) not in ("0x1", "1"):
        raise RuntimeError(f"on-chain sweep reverted: {parsed}")
    return tx_hash


def make_handler(
    allowed_chains: set[int],
    allowed_factories: set[str],
    rpc_url: str,
    private_key: str,
    auth_token: str = "",
    cast_bin: str = "cast",
):
    class RelayerHandler(http.server.BaseHTTPRequestHandler):
        def _send_json(self, code: int, obj: dict):
            raw = json.dumps(obj).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def log_message(self, format, *args):  # noqa: A002
            return

        def do_GET(self):
            if self.path == "/health":
                return self._send_json(200, {"status": "ok", "service": "sweeproute-gas-relayer"})
            return self._send_json(404, {"error": "not found"})

        def do_POST(self):
            if self.path != "/submit":
                return self._send_json(404, {"error": "not found"})
            if auth_token:
                hdr = self.headers.get("Authorization", "")
                expected = f"Bearer {auth_token}"
                if not hmac.compare_digest(hdr, expected):
                    return self._send_json(401, {"error": "unauthorized"})
            length = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(length)
            try:
                payload = json.loads(raw.decode("utf-8"))
                _, factory, calldata = validate_relayer_request(payload, allowed_chains, allowed_factories)
                tx_hash = broadcast_sweep_many(rpc_url, private_key, factory, calldata, cast_bin=cast_bin)
                return self._send_json(200, {"txHash": tx_hash})
            except PermissionError as exc:
                return self._send_json(403, {"error": str(exc)})
            except ValueError as exc:
                return self._send_json(400, {"error": str(exc)})
            except Exception as exc:
                return self._send_json(502, {"error": str(exc)})

    return RelayerHandler


def main() -> int:
    rpc_url = os.environ.get("RELAYER_RPC_URL", "").strip()
    private_key = os.environ.get("RELAYER_PRIVATE_KEY", "").strip()
    factories_raw = os.environ.get("ALLOWED_FACTORIES", "").strip()
    chains_raw = os.environ.get("ALLOWED_CHAIN_IDS", "84532,97").strip()
    auth_token = os.environ.get("RELAYER_AUTH_TOKEN", "").strip()
    port = int(os.environ.get("PORT", "8090"))
    host = os.environ.get("HOST", "127.0.0.1")
    cast_bin = os.environ.get("CAST_BIN", "cast")

    if not rpc_url or not private_key or not factories_raw:
        print("FATAL: RELAYER_RPC_URL, RELAYER_PRIVATE_KEY, and ALLOWED_FACTORIES are required", file=sys.stderr)
        return 1

    allowed_factories = {a.strip().lower() for a in factories_raw.split(",") if a.strip()}
    allowed_chains = {int(c.strip()) for c in chains_raw.split(",") if c.strip()}
    handler = make_handler(allowed_chains, allowed_factories, rpc_url, private_key, auth_token, cast_bin)
    server = http.server.ThreadingHTTPServer((host, port), handler)
    print(f"sweeproute-gas-relayer listening on http://{host}:{port}", flush=True)
    server.serve_forever()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

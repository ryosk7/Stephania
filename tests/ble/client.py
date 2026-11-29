"""Independent BLE client for Stephania provisioning protocol v3.

Runs over a real BlueZ stack (in CI: two btvirt virtual LE controllers)
against stephania-ble + stephania-provision. Written from contracts/ble-protocol.md
only, so it is a third implementation next to Rust and TypeScript.

Phases:
  claim   bad key refused, challenges never replayed, first claim wins
          (X25519) with its LED blink code, lost-response replay,
          scan, join fail/ok, unauthenticated rejection (fresh device)
  resume  after bluetoothd restart: the device is found again and still owned

Usage: client.py <phase> [--adapter hci1] [--min-mtu]
"""
import argparse
import asyncio
import hashlib
import hmac
import json
import struct
import sys

from bleak import BleakClient, BleakScanner
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305
from cryptography.hazmat.primitives.serialization import Encoding, PublicFormat

SERVICE = "7c3b0200-5d1e-4a6f-9b0e-3a1f2c4d5e60"
INFO = "7c3b0201-5d1e-4a6f-9b0e-3a1f2c4d5e60"
RPC = "7c3b0202-5d1e-4a6f-9b0e-3a1f2c4d5e60"


def mac(key, *parts):
    data = b"".join(struct.pack(">I", len(p)) + p for p in parts)
    return hmac.new(key, data, hashlib.sha256).digest()


def seal(owner_key, op_nonce, operation, plaintext):
    key = mac(owner_key, b"stephania-seal-v1")
    return ChaCha20Poly1305(key).encrypt(op_nonce[:12], plaintext, operation.encode())


def check(cond, message):
    print(("PASS " if cond else "FAIL ") + message, flush=True)
    if not cond:
        raise SystemExit(1)


class Rpc:
    def __init__(self, client, att):
        self.client = client
        self.att = att
        self.next_id = 0
        self.pending = {}

    async def start(self):
        def on_indication(_c, data: bytearray):
            mid, index, count = data[0], data[1], data[2]
            entry = self.pending.get(mid)
            if entry is None:
                return  # stale or another request's response: ignore
            entry.setdefault("count", count)
            if entry["count"] != count:
                entry["future"].set_exception(RuntimeError("inconsistent fragment count"))
                return
            # Identical duplicate fragments are tolerated (idempotent).
            entry["parts"][index] = bytes(data[3:])
            if len(entry["parts"]) == count and not entry["future"].done():
                entry["future"].set_result(b"".join(entry["parts"][i] for i in range(count)))
        await self.client.start_notify(RPC, on_indication)

    async def send(self, body, mid=None, timeout=60):
        if mid is None:
            self.next_id = (self.next_id + 1) & 0xFF
            mid = self.next_id
        data = json.dumps(body, separators=(",", ":")).encode()
        chunk = self.att - 3
        frags = [data[i:i + chunk] for i in range(0, len(data), chunk)]
        assert len(frags) <= 255
        future = asyncio.get_running_loop().create_future()
        self.pending[mid] = {"parts": {}, "future": future}
        try:
            for i, f in enumerate(frags):
                await self.client.write_gatt_char(RPC, bytes([mid, i, len(frags)]) + f, response=True)
            return json.loads(await asyncio.wait_for(future, timeout))
        finally:
            self.pending.pop(mid, None)

    async def nonce(self, op):
        return bytes.fromhex((await self.send({"op": op}))["nonce"])


def is_stephania(d, adv):
    # Service UUID from the advertisement, or the advertised name (the UUID
    # list can be missing from BlueZ's merged device properties right after a
    # daemon restart).
    return SERVICE in [u.lower() for u in adv.service_uuids] or (adv.local_name or d.name or "").startswith("Stephania-")


async def connect(adapter, min_mtu):
    device = None
    for attempt in range(3):
        device = await BleakScanner.find_device_by_filter(is_stephania, timeout=30, adapter=adapter, service_uuids=None)
        if device is not None:
            break
        print(f"scan attempt {attempt + 1}: not found, retrying", flush=True)
    if device is None:
        raise SystemExit("Stephania not found over BLE")
    print(f"found {device.name} {device.address}", flush=True)
    client = BleakClient(device, adapter=adapter, timeout=30)
    await client.connect()
    # bleak derives this from BlueZ's live per-characteristic "MTU" property
    # (BlueZ >= 5.62, else 23): it is the ATT payload, MTU - 3.
    char = client.services.get_characteristic(RPC)
    payload = char.max_write_without_response_size if char is not None else 20
    mtu = payload + 3
    att = 20 if min_mtu else max(20, min(payload, 509))
    print(f"mtu {mtu} att {att}", flush=True)
    info = json.loads(bytes(await client.read_gatt_char(INFO)))
    check(info == {"v": 3, "p": "steph"}, f"static info read {info}")
    rpc = Rpc(client, att)
    await rpc.start()
    return client, rpc


async def phase_claim(rpc):
    info = await rpc.send({"op": "device.info"})
    check(info["ownership"] == "UNCLAIMED" and info["protocol"] == 3, f"device info {info}")

    # A low-order (all-zero) public key is refused.
    await rpc.send({"op": "pairing.challenge"})
    bad = await rpc.send({"op": "pairing.claim", "owner_id": "ble-ci", "phone_key": "00" * 32})
    check(bad == {"error": "bad_key"}, f"degenerate key rejected {bad}")

    # A retried challenge (same id and bytes) is fresh, never replayed.
    lost = await rpc.send({"op": "pairing.challenge"}, mid=150)
    c = await rpc.send({"op": "pairing.challenge"}, mid=150)
    check(c["nonce"] != lost["nonce"], "retried challenge is fresh")
    nonce, device_key = bytes.fromhex(c["nonce"]), bytes.fromhex(c["device_key"])
    private = X25519PrivateKey.generate()
    phone_key = private.public_key().public_bytes(Encoding.Raw, PublicFormat.Raw)
    key = mac(private.exchange(X25519PublicKey.from_public_bytes(device_key)), b"stephania-owner-key-v2", nonce, b"ble-ci", device_key, phone_key)
    claim = {"op": "pairing.claim", "owner_id": "ble-ci", "phone_key": phone_key.hex()}
    r = await rpc.send(claim, mid=200)
    salt = bytes.fromhex(r.get("led_salt", ""))
    claimed = {"state": "CLAIMED", "confirm": mac(key, b"stephania-claim-confirm-v1", nonce).hex(), "led_salt": salt.hex()}
    check(r == claimed, f"claimed; same owner key on both sides {r}")
    check(mac(salt, b"stephania-led-commit-v1").hex() == c["led_commit"], "LED salt matches the challenge's commitment")
    blinks = 2 + int.from_bytes(mac(key, b"stephania-led-confirm-v1", nonce, salt)[:4], "big") % 5
    print(f"device blinks its LED {blinks} times", flush=True)
    # Simulated lost indication: resend the identical request with the same id.
    r = await rpc.send(claim, mid=200)
    check(r == claimed, f"identical retry replayed, not rejected {r}")
    r = await rpc.send(claim)
    check(r == {"error": "not_claimable"}, f"new claim refused {r}")

    n = await rpc.nonce("operation.challenge")
    r = await rpc.send({"op": "device.identify", "proof": mac(key, b"stephania-operation-v1", n, b"device.identify", b"").hex()})
    check(r == {"led": True, "led_salt": salt.hex()}, f"owner has the blink code shown again {r}")

    n = await rpc.nonce("operation.challenge")
    r = await rpc.send({"op": "wifi.scan", "proof": mac(key, b"stephania-operation-v1", n, b"wifi.scan", b"").hex()})
    check(len(r.get("networks", [])) >= 1, f"scan {r}")
    ssid = r["networks"][0]["ssid"]

    async def configure(cfg):
        n = await rpc.nonce("operation.challenge")
        sealed = seal(key, n, "wifi.configure", json.dumps(cfg).encode())
        proof = mac(key, b"stephania-operation-v1", n, b"wifi.configure", sealed)
        return await rpc.send({"op": "wifi.configure", "sealed": sealed.hex(), "proof": proof.hex()})

    r = await configure({"ssid": "no-such-network", "security": "wpa-psk", "psk": "password1"})
    check(r == {"state": "FAILED"}, f"join failure reported {r}")
    r = await configure({"ssid": ssid, "security": "wpa-psk", "psk": "stephania-ci-pass"})
    check(r == {"state": "CONNECTED"}, f"joined {ssid} {r}")
    check(await rpc.send({"op": "network.status"}) == {"state": "CONNECTED", "wired": False}, "network status")
    bogus = await rpc.send({"op": "wifi.configure", "sealed": "00" * 20, "proof": "00" * 32})
    check("error" in bogus, f"unauthenticated operation rejected {bogus}")


async def phase_resume(rpc):
    info = await rpc.send({"op": "device.info"})
    check(info["ownership"] == "CLAIMED" and info["network"] == "CONNECTED",
          f"after bluetoothd restart: same device state {info}")
    check(await rpc.send({"op": "pairing.challenge"}) == {"state": "CLAIMED"}, "still not re-claimable")


async def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("phase", choices=["claim", "resume"])
    ap.add_argument("--adapter", default="hci1")
    ap.add_argument("--min-mtu", action="store_true")
    args = ap.parse_args()
    client, rpc = await connect(args.adapter, args.min_mtu)
    try:
        if args.phase == "claim":
            await phase_claim(rpc)
        else:
            await phase_resume(rpc)
    finally:
        await client.disconnect()
    print(f"BLE {args.phase}: all checks passed", flush=True)


asyncio.run(main())

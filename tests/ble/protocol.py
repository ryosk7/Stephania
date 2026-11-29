"""Protocol v3 claim transcript for the Python test clients
(tests/ble/client.py, tests/wifi/socket_client.py, ci/lan_enroll.py),
written from contracts/ble-protocol.md only.

    python3 tests/ble/protocol.py   checks it against
                                    contracts/fixtures/ble/claim-vectors.json
"""
import hashlib
import hmac
import json
import struct
from pathlib import Path

from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.serialization import Encoding, PublicFormat


def mac(key, *parts):
    return hmac.new(key, b"".join(struct.pack(">I", len(p)) + p for p in parts), hashlib.sha256).digest()


def led_blinks(owner_key, nonce, salt):
    """Times the device's LED blinks after the claim (2-6)."""
    return 2 + int.from_bytes(mac(owner_key, b"stephania-led-confirm-v1", nonce, salt)[:4], "big") % 5


class Claim:
    """Phone side of one claim: built from a `pairing.challenge` response."""

    def __init__(self, challenge, owner_id, private=None):
        self.nonce = bytes.fromhex(challenge["nonce"])
        self.device_key = bytes.fromhex(challenge["device_key"])
        self.led_commit = bytes.fromhex(challenge["led_commit"])
        private = private or X25519PrivateKey.generate()
        self.phone_key = private.public_key().public_bytes(Encoding.Raw, PublicFormat.Raw)
        shared = private.exchange(X25519PublicKey.from_public_bytes(self.device_key))
        self.owner_id = owner_id.encode() if isinstance(owner_id, str) else owner_id
        self.key = mac(shared, b"stephania-owner-key-v2", self.nonce, self.owner_id, self.device_key, self.phone_key)

    def request(self):
        return {"op": "pairing.claim", "owner_id": self.owner_id.decode(), "phone_key": self.phone_key.hex()}

    def check(self, response):
        """Problems with a `pairing.claim` response ([] when valid); sets `blinks`."""
        problems = []
        if response.get("state") != "CLAIMED" or set(response) != {"state", "confirm", "led_salt"}:
            return [f"unexpected response {response}"]
        if response["confirm"] != mac(self.key, b"stephania-claim-confirm-v1", self.nonce).hex():
            problems.append("confirm does not match: the owner keys differ")
        salt = bytes.fromhex(response["led_salt"])
        if mac(salt, b"stephania-led-commit-v1") != self.led_commit:
            problems.append("led_salt does not match the challenge's led_commit")
        self.salt = salt
        self.blinks = led_blinks(self.key, self.nonce, salt)
        return problems


def _self_test():
    path = Path(__file__).resolve().parents[2] / "contracts/fixtures/ble/claim-vectors.json"
    for v in json.loads(path.read_text())["vectors"]:
        c = Claim({"nonce": v["nonce"], "device_key": v["device_key"], "led_commit": v["led_commit"]}, v["owner_id"],
                  X25519PrivateKey.from_private_bytes(bytes.fromhex(v["phone_private"])))
        assert c.key.hex() == v["owner_key"], v["owner_id"]
        assert c.check({"state": "CLAIMED", "confirm": v["confirm"], "led_salt": v["led_salt"]}) == [], v["owner_id"]
        assert c.blinks == v["led_blinks"], v["owner_id"]
        assert c.check({"state": "CLAIMED", "confirm": v["confirm"], "led_salt": "00" * 32}), "a foreign salt is refused"
    print("protocol.py: claim vectors ok")


if __name__ == "__main__":
    _self_test()

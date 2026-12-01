"""Print stephania-provision's network.status (unauthenticated) as JSON.

Usage: status_client.py <socket>. Exits 1 when the service does not answer.
Used by tests/wifi/run-nm-e2e.sh to read what a phone would see.
"""
import json
import socket
import struct
import sys


def call(path, body):
    s = socket.socket(socket.AF_UNIX)
    s.settimeout(10)
    s.connect(path)
    data = json.dumps(body).encode()
    frags = [data[i:i + 17] for i in range(0, len(data), 17)]
    last = None
    for i, f in enumerate(frags):
        req = json.dumps({"version": 1, "request_id": f"s{i}", "method": "gatt.request",
                          "params": {"peer": "nm-e2e-status", "fragment_hex": (bytes([1, i, len(frags)]) + f).hex()}}).encode()
        s.sendall(struct.pack(">I", len(req)) + req)
        hdr = b""
        while len(hdr) < 4:
            hdr += s.recv(4 - len(hdr))
        n = struct.unpack(">I", hdr)[0]
        raw = b""
        while len(raw) < n:
            raw += s.recv(n - len(raw))
        last = json.loads(raw)
        assert last["ok"], last
    return json.loads(bytes.fromhex(last["result"]["response_hex"]))


try:
    print(json.dumps(call(sys.argv[1], {"op": "network.status"})))
except (OSError, AssertionError, ValueError):
    sys.exit(1)

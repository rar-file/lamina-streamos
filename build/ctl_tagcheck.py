#!/usr/bin/env python3
"""ctl_tagcheck.py PCAP SUNSHINE_LOG: which control-stream packets fail Sunshine's tag check, and why
(CI only; runs on the runner, prints numbers only, never a key).

PCAP: tcpdump of udp port 47999 on lo (lamina-hostlink -> Sunshine: one local port per Lamina
connection). SUNSHINE_LOG: Sunshine's debug log, which has each /launch and /resume's session key
(rikey) with its time, and each "Failed to verify tag" / "Lamina: dropped a control packet".

Every client -> PC control message is decrypted (AES-GCM, IV = its sequence number + 'CC') with the
key of the session that was current at that time; one that fails is tried with every other key.
Verdicts: "old key" (a packet of an earlier connection, attributed to the new one), "no key"
(damaged or foreign), "newer key"."""
import bisect, datetime, re, struct, sys
from collections import defaultdict

from cryptography.hazmat.primitives.ciphers.aead import AESGCM

CTL_PORT = 47999
CMD = {1: "ack", 2: "connect", 3: "verify_connect", 4: "disconnect", 5: "ping", 6: "reliable",
       7: "unreliable", 8: "fragment", 9: "unsequenced", 10: "bandwidth", 11: "throttle", 12: "unrel_fragment"}
SIZE = {1: 8, 2: 48, 3: 44, 4: 8, 5: 4, 6: 6, 7: 8, 8: 24, 9: 8, 10: 12, 11: 16, 12: 24}


def log_time(s):
    return datetime.datetime.strptime(s, "%Y-%m-%d %H:%M:%S.%f").replace(tzinfo=datetime.timezone.utc).timestamp()


def read_log(path):
    keys, events = [], []
    for line in open(path, errors="replace"):
        m = re.match(r"\[(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d+)\]: (\w+): (.*)", line)
        if not m:
            continue
        t, msg = log_time(m.group(1)), m.group(3)
        k = re.match(r"rikey -- ([0-9a-fA-F]{32})\s*$", msg)
        if k:
            keys.append((t, bytes.fromhex(k.group(1))))
        elif "Failed to verify tag" in msg or "Lamina: dropped a control packet" in msg or "CLIENT CONNECTED" in msg \
                or "CLIENT DISCONNECTED" in msg or "New streaming session" in msg:
            events.append((t, msg.strip()[:140]))
    return keys, events


def packets(path):
    data = open(path, "rb").read()
    magic = struct.unpack("<I", data[:4])[0]
    if magic in (0xa1b2c3d4, 0xa1b23c4d):
        e = "<"
    else:
        e, magic = ">", struct.unpack(">I", data[:4])[0]
    nano = magic == 0xa1b23c4d
    link = struct.unpack(e + "I", data[20:24])[0]
    off = 24
    while off + 16 <= len(data):
        sec, frac, incl, _ = struct.unpack(e + "IIII", data[off:off + 16])
        pkt = data[off + 16:off + 16 + incl]
        off += 16 + incl
        t = sec + frac / (1e9 if nano else 1e6)
        l2 = {1: 14, 0: 4, 113: 16, 276: 20}.get(link)
        if l2 is None or len(pkt) < l2 + 28:
            continue
        ip = pkt[l2:]
        if ip[0] >> 4 != 4 or ip[9] != 17:
            continue
        ihl = (ip[0] & 15) * 4
        sport, dport, ulen = struct.unpack(">HHH", ip[ihl:ihl + 6])
        yield t, sport, dport, ip[ihl + 8:ihl + ulen]


def enet_messages(payload):
    """(peer id, session id, command name, message bytes) for each data command in one datagram."""
    if len(payload) < 2:
        return
    h = struct.unpack(">H", payload[:2])[0]
    session, peer = (h >> 12) & 3, h & 0x0FFF
    pos = 4 if h & 0x8000 else 2
    if h & 0x4000:
        yield peer, session, "compressed", b""
        return
    while pos + 4 <= len(payload):
        cmd = payload[pos] & 0x0F
        size = SIZE.get(cmd)
        if not size:
            return
        if cmd in (6, 7, 9):
            dlen = struct.unpack(">H", payload[pos + size - 2:pos + size])[0]
            yield peer, session, CMD[cmd], payload[pos + size:pos + size + dlen]
            pos += size + dlen
        elif cmd in (8, 12):
            dlen = struct.unpack(">H", payload[pos + 6:pos + 8])[0]
            yield peer, session, CMD[cmd], b""   # fragments: control messages are small, counted only
            pos += size + dlen
        else:
            yield peer, session, CMD[cmd], None
            pos += size


def try_keys(msg, keys, cur):
    """index of the key that decrypts the message (the current one first), or None"""
    if len(msg) < 8 + 16 or struct.unpack("<H", msg[:2])[0] != 1:
        return "plain"
    length, seq = struct.unpack("<HI", msg[2:8])
    tag, ct = msg[8:24], msg[24:4 + length]
    iv = struct.pack("<I", seq) + b"\0" * 6 + b"CC"
    order = ([cur] if cur is not None else []) + [i for i in range(len(keys)) if i != cur]
    for i in order:
        try:
            AESGCM(keys[i][1]).decrypt(iv, ct + tag, None)
            return i
        except Exception:  # noqa: BLE001
            continue
    return None


def main():
    keys, events = read_log(sys.argv[2])
    ktimes = [k[0] for k in keys]
    print(f"session keys in the log: {len(keys)}; events: {len(events)}")
    flows = defaultdict(lambda: {"n": 0, "first": None, "last": None, "keys": defaultdict(int), "bad": 0, "peers": set()})
    bad = []
    n = 0
    for t, sport, dport, payload in packets(sys.argv[1]):
        if dport != CTL_PORT:
            continue
        for peer, session, kind, msg in enet_messages(payload):
            f = flows[sport]
            f["peers"].add((peer, session))
            f["first"] = f["first"] or t
            f["last"] = t
            if not msg:
                continue
            n += 1
            f["n"] += 1
            cur = bisect.bisect_right(ktimes, t) - 1
            cur = cur if cur >= 0 else None
            k = try_keys(msg, keys, cur)
            if k == "plain":
                f["keys"]["plain"] += 1
                continue
            f["keys"][k] += 1
            if k != cur:
                f["bad"] += 1
                seq = struct.unpack("<I", msg[4:8])[0] if len(msg) >= 8 else -1
                verdict = "no key" if k is None else ("old key" if cur is not None and k < cur else "newer key")
                bad.append((t, sport, peer, session, kind, seq, len(msg), verdict, k, cur))
    print(f"client -> PC control messages: {n}")
    for sport, f in sorted(flows.items(), key=lambda kv: kv[1]["first"]):
        ks = ", ".join(f"key#{k}: {v}" for k, v in sorted(f["keys"].items(), key=lambda kv: str(kv[0])))
        print(f"  flow from :{sport}  {datetime.datetime.fromtimestamp(f['first'], datetime.timezone.utc):%H:%M:%S.%f}"[:-3]
              + f" .. {datetime.datetime.fromtimestamp(f['last'], datetime.timezone.utc):%H:%M:%S.%f}"[:-3]
              + f"  {f['n']} msgs, enet (peer,session) {sorted(f['peers'])}, {ks}; not the session's key: {f['bad']}")
    print(f"messages that did not decrypt with the session's key: {len(bad)}")
    for t, sport, peer, session, kind, seq, ln, verdict, k, cur in bad[:40]:
        print(f"  {datetime.datetime.fromtimestamp(t, datetime.timezone.utc):%H:%M:%S.%f}"[:-3]
              + f" from :{sport} enet peer {peer} session {session} {kind} seq {seq} {ln} B: {verdict}"
              + (f" (key#{k}, session key#{cur})" if k is not None else f" (session key#{cur})"))
    print("Sunshine's own events:")
    for t, msg in events:
        print(f"  {datetime.datetime.fromtimestamp(t, datetime.timezone.utc):%H:%M:%S.%f}"[:-3] + f" {msg}")


if __name__ == "__main__":
    main()

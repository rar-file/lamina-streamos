#!/usr/bin/env python3
"""no_secrets.py PATH...: the tripwire before anything is uploaded (this repo is public).

Scans every file under the given paths (raw disk images too, in chunks) for:
  - any Lamina Link (Headscale) pre-auth key at all ("hskey-auth-..."): no image, layer, log or
    package may carry one; keys are added to images on the delivery PC, never in CI;
  - the exact values of the secrets named in NO_SECRETS_VARS (comma-separated environment
    variable names), and for every *_SIGNING_KEY also its decoded PEM lines.
Prints only file names and which kind of secret matched, never a value. Exit 1 if anything is
found, so the upload step never runs.
"""
import base64, os, sys

pats = [(b"hskey-auth-", "a Lamina Link pre-auth key")]
for name in filter(None, os.environ.get("NO_SECRETS_VARS", "").split(",")):
    v = os.environ.get(name, "").strip()
    if len(v) < 6:
        continue
    pats.append((v.encode(), name))
    if name.endswith("_SIGNING_KEY"):        # LAMINA_UPDATE_SIGNING_KEY, LAMINA_HOST_SIGNING_KEY
        try:
            pem = base64.b64decode(v).decode()
            for line in pem.splitlines():
                if line and not line.startswith("-----") and len(line) >= 16:
                    pats.append((line.encode(), name + " (decoded)"))
        except Exception:
            pass
longest = max(len(p) for p, _ in pats)
CH = 16 << 20
found = []


def scan(path):
    tail = b""
    try:
        with open(path, "rb") as f:
            while True:
                b = f.read(CH)
                if not b:
                    return
                buf = tail + b
                for p, what in pats:
                    if p in buf:
                        found.append((path, what))
                        return
                tail = buf[-longest:]
    except OSError as e:
        print(f"no_secrets: cannot read {path}: {e}", flush=True)


n = 0
for root in sys.argv[1:]:
    if os.path.isfile(root):
        scan(root); n += 1
        continue
    for d, _, files in os.walk(root):
        for fn in files:
            p = os.path.join(d, fn)
            if os.path.isfile(p) and not os.path.islink(p):
                scan(p); n += 1
for path, what in found:
    print(f"no_secrets: {path} contains {what}", flush=True)
print(f"no_secrets: {n} files checked, {len(found)} with a secret", flush=True)
sys.exit(1 if found else 0)

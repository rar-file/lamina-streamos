#!/usr/bin/env python3
"""robot_pair.py new DIR | pair DIR HOST PIN: the robot Lamina's identity (CI only).

  new DIR              make a Moonlight-style client identity in DIR: client.pem (self-signed,
                       CN "NVIDIA GameStream Client", RSA 2048, SHA-256, 20 years), key.pem
  pair DIR HOST PIN    pair that identity with the Sunshine at HOST (ports 47989/47984) using PIN,
                       exactly as libgamestream's gs_pair() does (Gen 7: SHA-256, AES-128-ECB).
                       The PIN must be accepted on the PC meanwhile (lamina-cloudpc-docker pin).

The robot Lamina (robot.yml) then carries this identity, so it never needs a PIN. Prints no key."""
import datetime, hashlib, os, ssl, sys, uuid, urllib.request, xml.etree.ElementTree as ET

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding, rsa
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
from cryptography.x509.oid import NameOID

UNIQUE = "0123456789ABCDEF"


def new(d):
    os.makedirs(d, exist_ok=True)
    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "NVIDIA GameStream Client")])
    now = datetime.datetime.now(datetime.timezone.utc)
    cert = (x509.CertificateBuilder().subject_name(name).issuer_name(name).public_key(key.public_key())
            .serial_number(1).not_valid_before(now - datetime.timedelta(days=1))
            .not_valid_after(now + datetime.timedelta(days=365 * 20)).sign(key, hashes.SHA256()))
    old = os.umask(0o077)
    open(os.path.join(d, "key.pem"), "wb").write(key.private_bytes(
        serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption()))
    os.umask(old)
    open(os.path.join(d, "client.pem"), "wb").write(cert.public_bytes(serialization.Encoding.PEM))
    print("identity:", hashlib.sha256(cert.public_bytes(serialization.Encoding.DER)).hexdigest()[:12])


def ecb(key, data, enc):
    c = Cipher(algorithms.AES(key[:16]), modes.ECB())
    o = c.encryptor() if enc else c.decryptor()
    return o.update(data) + o.finalize()


def pair(d, host, pin):
    cert_pem = open(os.path.join(d, "client.pem"), "rb").read()
    cert = x509.load_pem_x509_certificate(cert_pem)
    key = serialization.load_pem_private_key(open(os.path.join(d, "key.pem"), "rb").read(), None)

    def get(path, https=False, timeout=90):
        url = f"{'https' if https else 'http'}://{host}:{47984 if https else 47989}/pair?uniqueid={UNIQUE}&uuid={uuid.uuid4()}&devicename=roth&updateState=1&{path}"
        ctx = None
        if https:
            ctx = ssl.create_default_context(); ctx.check_hostname = False; ctx.verify_mode = ssl.CERT_NONE
            ctx.load_cert_chain(os.path.join(d, "client.pem"), os.path.join(d, "key.pem"))
        with urllib.request.urlopen(url, context=ctx, timeout=timeout) as r:
            root = ET.fromstring(r.read())
        if root.findtext("paired") != "1":
            sys.exit(f"pairing failed at {path.split('=')[0]}")
        return root

    salt = os.urandom(16)
    r = get(f"phrase=getservercert&salt={salt.hex()}&clientcert={cert_pem.hex()}", timeout=300)
    server_cert = x509.load_pem_x509_certificate(bytes.fromhex(r.findtext("plaincert")))
    aes = hashlib.sha256(salt + pin.encode()).digest()
    challenge = os.urandom(16)
    r = get(f"clientchallenge={ecb(aes, challenge, True).hex()}")
    resp = ecb(aes, bytes.fromhex(r.findtext("challengeresponse")), False)
    server_challenge = resp[32:48]
    client_secret = os.urandom(16)
    h = hashlib.sha256(server_challenge + cert.signature + client_secret).digest()
    r = get(f"serverchallengeresp={ecb(aes, h, True).hex()}")
    ps = bytes.fromhex(r.findtext("pairingsecret"))
    server_cert.public_key().verify(ps[16:], ps[:16], padding.PKCS1v15(), hashes.SHA256())   # not a MITM
    sig = key.sign(client_secret, padding.PKCS1v15(), hashes.SHA256())
    get(f"clientpairingsecret={(client_secret + sig).hex()}")
    get("phrase=pairchallenge", https=True)
    print("paired")


if __name__ == "__main__":
    if sys.argv[1] == "new":
        new(sys.argv[2])
    elif sys.argv[1] == "pair":
        pair(sys.argv[2], sys.argv[3], sys.argv[4])
    else:
        sys.exit(__doc__)

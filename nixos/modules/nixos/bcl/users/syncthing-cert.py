# Derives a deterministic syncthing identity (cert.pem, key.pem) from the ssh
# host key, so the device ID is stable without storing the cert in secrets.
# usage: syncthing-cert <ssh host key> <derivation context> <output dir>
import base64
import datetime
import hashlib
import sys

from cryptography import x509
from cryptography.hazmat.primitives.asymmetric.ed25519 import (
    Ed25519PrivateKey,
)
from cryptography.hazmat.primitives.serialization import (
    Encoding,
    NoEncryption,
    PrivateFormat,
    load_ssh_private_key,
)
from cryptography.x509.oid import NameOID

ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"


def luhn32(s):
    factor, total = 1, 0
    for c in s:
        addend = factor * ALPHABET.index(c)
        factor = 2 if factor == 1 else 1
        total += addend // 32 + addend % 32
    return ALPHABET[(32 - total % 32) % 32]


def device_id(der):
    s = base64.b32encode(hashlib.sha256(der).digest()).decode().rstrip("=")
    s = "".join(s[i:i + 13] + luhn32(s[i:i + 13]) for i in range(0, 52, 13))
    return "-".join(s[i:i + 7] for i in range(0, 56, 7))


host_key_path, context, out = sys.argv[1:4]
with open(host_key_path, "rb") as f:
    host_key = load_ssh_private_key(f.read(), None)
seed = host_key.private_bytes(
    Encoding.Raw, PrivateFormat.Raw, NoEncryption()
)
key = Ed25519PrivateKey.from_private_bytes(
    hashlib.sha256(seed + b"syncthing:" + context.encode()).digest()
)

# fixed serial and validity: ed25519 signatures are deterministic, so is
# the cert and the device ID (sha256 of the cert)
name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "syncthing")])
cert = (
    x509.CertificateBuilder()
    .subject_name(name)
    .issuer_name(name)
    .public_key(key.public_key())
    .serial_number(1)
    .not_valid_before(datetime.datetime(2000, 1, 1))
    .not_valid_after(datetime.datetime(9999, 12, 31))
    .add_extension(
        x509.BasicConstraints(ca=False, path_length=None), critical=True
    )
    .sign(key, None)
)

with open(out + "/key.pem", "wb") as f:
    f.write(
        key.private_bytes(Encoding.PEM, PrivateFormat.PKCS8, NoEncryption())
    )
with open(out + "/cert.pem", "wb") as f:
    f.write(cert.public_bytes(Encoding.PEM))
print("syncthing device ID: " + device_id(cert.public_bytes(Encoding.DER)))

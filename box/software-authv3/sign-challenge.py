#!/usr/bin/env python3
"""Copy an AuthV3 bench certificate or sign a SHA-256 digest."""
import argparse
import re
from pathlib import Path
import subprocess
import sys

def openssl(*args, data):
    return subprocess.run(
        ["openssl", *args], input=data, capture_output=True, check=True
    ).stdout


def raw_ecdsa(signature):
    if len(signature) < 2 or signature[0] != 0x30 or signature[1] != len(signature) - 2:
        raise ValueError("invalid DER signature sequence")
    offset = 2
    components = []
    for _ in range(2):
        if offset + 2 > len(signature) or signature[offset] != 2:
            raise ValueError("invalid DER signature integer")
        length = signature[offset + 1]
        offset += 2
        if not 1 <= length <= 33 or offset + length > len(signature):
            raise ValueError("invalid DER signature integer length")
        value = int.from_bytes(signature[offset:offset + length], "big", signed=True)
        if not 0 < value < 2**256:
            raise ValueError("signature integer outside the 256-bit range")
        components.append(value.to_bytes(32, "big"))
        offset += length
    if offset != len(signature):
        raise ValueError("unexpected trailing signature data")
    return b"".join(components)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    fixture = Path(__file__).resolve().parent
    parser.add_argument("action_or_digest", metavar="cert|sign|DIGEST")
    parser.add_argument("challenge_sha256", nargs="?", metavar="DIGEST",
                        help="SHA-256 digest as exactly 64 hex characters")
    parser.add_argument("--certificate", type=Path, default=fixture / "certificate.p7b")
    parser.add_argument("--key", type=Path, default=fixture / "identity.pk8")
    parser.add_argument("--hex", action="store_true", help="print hex instead of raw bytes")
    args = parser.parse_args()
    action = args.action_or_digest
    digest_hex = args.challenge_sha256
    if action == "sign" and digest_hex is None:
        parser.error("sign requires a digest")
    if action != "sign" and digest_hex is not None:
        parser.error("only sign takes a second positional argument")
    try:
        certificate = args.certificate.read_bytes()
        pem = openssl("pkcs7", "-inform", "DER", "-print_certs", data=certificate)
        certificates = re.findall(
            rb"-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----",
            pem,
            re.DOTALL,
        )
        if not certificates:
            raise ValueError("PKCS#7 bundle does not contain a certificate")
        if action == "cert":
            write_output(certificate, args.hex)
            return
        if action != "sign":
            digest_hex = action
        if not re.fullmatch(r"[0-9a-fA-F]{64}", digest_hex):
            raise ValueError("expected exactly 64 hex characters for the SHA-256 digest")
        digest = bytes.fromhex(digest_hex)
        key = args.key.read_bytes()
        key_public = openssl("pkey", "-inform", "DER", "-pubout", data=key)
        params = openssl("ec", "-pubin", "-param_out", "-outform", "DER", data=key_public)
        if params != bytes.fromhex("06082a8648ce3d030107"):
            raise ValueError("expected a P-256 private key")
        if not any(
            openssl("x509", "-pubkey", "-noout", data=cert) == key_public
            for cert in certificates
        ):
            raise ValueError("private key does not match a certificate in the PKCS#7 bundle")
        signature = openssl(
            "pkeyutl", "-sign", "-keyform", "DER", "-inkey", str(args.key),
            data=digest,
        )
        response = raw_ecdsa(signature)
    except subprocess.CalledProcessError as error:
        parser.exit(1, error.stderr.decode(errors="replace"))
    except (OSError, ValueError) as error:
        parser.exit(1, f"{error}\n")
    write_output(response, args.hex)


def write_output(response, print_hex):
    if print_hex:
        print(response.hex())
    else:
        sys.stdout.buffer.write(response)


if __name__ == "__main__":
    main()

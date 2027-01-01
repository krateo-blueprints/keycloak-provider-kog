#!/usr/bin/env python3
"""Make the two texts a KeycloakUser password credential needs when the password is given as a ready-made hash.

    python3 hack/make-password-hash.py pbkdf2-sha512 secret-data.json credential-data.json   # the standard library is enough
    python3 hack/make-password-hash.py argon2        secret-data.json credential-data.json   # needs argon2-cffi

The password is asked for, or read from standard input when that is not a terminal (one line), and is not written anywhere. The first
file is the value of the Secret key that secretDataSecretRef names (mode 0600: keep it private); the second is spec.credentials[].credentialData.
The parameters are Keycloak 26.8's own defaults, so Keycloak does not make the hash again at the first sign-in (argon2, the default of a realm without a password policy for the hash).
"""
import base64
import getpass
import hashlib
import json
import os
import secrets
import sys


def b64(b):
    return base64.b64encode(b).decode()


def main():
    if len(sys.argv) != 4 or sys.argv[1] not in ("pbkdf2-sha512", "argon2"):
        sys.exit(__doc__)
    algorithm, secret_file, credential_file = sys.argv[1:]
    password = getpass.getpass("Password: ") if sys.stdin.isatty() else sys.stdin.readline().rstrip("\n")
    if not password:
        sys.exit("no password given")
    salt = secrets.token_bytes(16)
    if algorithm == "argon2":
        from argon2.low_level import Type, hash_secret_raw

        iterations = 5
        raw = hash_secret_raw(password.encode(), salt, time_cost=iterations, memory_cost=7168, parallelism=1, hash_len=32, type=Type.ID, version=19)
        # version 19 is Argon2 1.3; Keycloak wants every parameter as a list with one text
        data = {"type": ["id"], "version": ["1.3"], "hashLength": ["32"], "memory": ["7168"], "parallelism": ["1"]}
    else:
        iterations = 210000
        raw = hashlib.pbkdf2_hmac("sha512", password.encode(), salt, iterations, 64)
        data = {}
    with open(os.open(secret_file, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
        json.dump({"value": b64(raw), "salt": b64(salt)}, f)
    with open(credential_file, "w") as f:
        json.dump({"hashIterations": iterations, "algorithm": algorithm, "algorithmData": data}, f)


if __name__ == "__main__":
    main()

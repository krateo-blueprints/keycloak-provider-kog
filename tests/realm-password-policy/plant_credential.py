#!/usr/bin/env python3
"""Print, as JSON, a partialImport body that gives USERNAME a password credential with a chosen creation date.

  PASSWORD=... plant_credential.py USERNAME CREATED_DATE_MS

TEST FIXTURE: there is no admin API that sets a credential's creation date on an existing user, but a realm import carries it, so the
fixture imports the user with a pre-hashed credential (Keycloak 26's default hash, pbkdf2-sha512 with 210000 iterations) whose
createdDate is in the past. The password comes from the environment and is never printed; only the salted hash is emitted."""
import base64, hashlib, json, os, sys

user, created = sys.argv[1], int(sys.argv[2])
salt = os.urandom(16)
h = hashlib.pbkdf2_hmac("sha512", os.environ["PASSWORD"].encode(), salt, 210000, 64)
b64 = lambda b: base64.b64encode(b).decode()
print(json.dumps({
    "ifResourceExists": "OVERWRITE",
    "users": [{
        "username": user, "enabled": True, "firstName": "Test", "lastName": "User", "email": user + "@example.invalid",
        "credentials": [{
            "type": "password", "createdDate": created,
            "secretData": json.dumps({"value": b64(h), "salt": b64(salt), "additionalParameters": {}}),
            "credentialData": json.dumps({"hashIterations": 210000, "algorithm": "pbkdf2-sha512", "additionalParameters": {}}),
        }],
    }],
}))

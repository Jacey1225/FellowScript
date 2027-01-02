"""Apple App Store JWS verification: the certificate chain and bundle id rules on
POST /subscriptions/apple/sync and /apple/notifications (task
20270102-apple-jws-chain).

The forged-receipt case: ``decode_jws`` used to accept ANY chain ending at Apple
Root CA - G3, so whoever held the private key of any Apple-issued certificate
could sign a transaction and get a paid plan. Apple's chain is now required to be
exactly leaf, intermediate, root, with the App Store marker extensions and a CA
intermediate, and the payload must be for this app.

A throwaway root CA replaces the pinned Apple root in this process only.

Run:  cd api && ../.venv/bin/python tests/test_apple_jws_verification.py
"""
import _pathfix  # noqa: F401

import base64
import json
import os
import uuid
from datetime import datetime, timedelta, timezone

os.environ.setdefault("AWS_EC2_METADATA_DISABLED", "true")
os.environ.setdefault("AWS_ACCESS_KEY_ID", "dummy")
os.environ.setdefault("AWS_SECRET_ACCESS_KEY", "dummy")
os.environ.setdefault("AWS_DEFAULT_REGION", "us-east-1")
os.environ.setdefault("APPLE_ALLOW_SANDBOX", "true")
os.environ["APPLE_BUNDLE_ID"] = "com.fellowscript.app"

from cryptography import x509  # noqa: E402
from cryptography.hazmat.primitives import hashes  # noqa: E402
from cryptography.hazmat.primitives.asymmetric import ec  # noqa: E402
from cryptography.hazmat.primitives.asymmetric.utils import decode_dss_signature  # noqa: E402
from cryptography.hazmat.primitives.serialization import Encoding  # noqa: E402
from cryptography.x509.oid import NameOID  # noqa: E402
from fastapi.testclient import TestClient  # noqa: E402

import main as main_module  # noqa: E402
from backend.subscription import apple_service  # noqa: E402
from db import DBManager  # noqa: E402

BUNDLE = "com.fellowscript.app"
# Written out, not imported, so this file also runs against the unfixed code.
LEAF_OID = x509.ObjectIdentifier("1.2.840.113635.100.6.11.1")
INTERMEDIATE_OID = x509.ObjectIdentifier("1.2.840.113635.100.6.2.1")

PASSED, FAILED = [], []


def check(label: str, cond: bool, detail: str = ""):
    if cond:
        PASSED.append(label)
        print(f"  OK   {label}")
    else:
        FAILED.append((label, detail))
        print(f"  FAIL {label}  -- {detail}")


# -- a fake Apple chain ------------------------------------------------------

def _b64url(raw: bytes) -> str:
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode()


def _key():
    return ec.generate_private_key(ec.SECP256R1())


def _cert(name, key, issuer_name, issuer_key, *, ca, oid=None, expired=False):
    now = datetime.now(timezone.utc)
    builder = (x509.CertificateBuilder()
               .subject_name(x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, name)]))
               .issuer_name(x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, issuer_name)]))
               .public_key(key.public_key()).serial_number(x509.random_serial_number())
               .not_valid_before(now - timedelta(days=30))
               .not_valid_after(now + timedelta(days=-1 if expired else 30))
               .add_extension(x509.BasicConstraints(ca=ca, path_length=None), critical=True))
    if oid:
        builder = builder.add_extension(x509.UnrecognizedExtension(oid, b"\x05\x00"), critical=False)
    return builder.sign(issuer_key, hashes.SHA256())


def _sign(key, certs, payload, alg="ES256") -> str:
    x5c = [base64.b64encode(c.public_bytes(Encoding.DER)).decode() for c in certs]
    signing = f"{_b64url(json.dumps({'alg': alg, 'x5c': x5c}).encode())}.{_b64url(json.dumps(payload).encode())}"
    r, s = decode_dss_signature(key.sign(signing.encode("ascii"), ec.ECDSA(hashes.SHA256())))
    return f"{signing}.{_b64url(r.to_bytes(32, 'big') + s.to_bytes(32, 'big'))}"


class Chain:
    def __init__(self, *, leaf_oid=True, intermediate_oid=True, intermediate_ca=True,
                 expired=None, root=None):
        if root:
            self.root_key, self.root = root
        else:
            self.root_key = _key()
            self.root = _cert("root", self.root_key, "root", self.root_key, ca=True,
                              expired=expired == "root")
        self.mid_key, self.key = _key(), _key()
        self.mid = _cert("mid", self.mid_key, "root", self.root_key, ca=intermediate_ca,
                         oid=INTERMEDIATE_OID if intermediate_oid else None, expired=expired == "mid")
        self.leaf = _cert("leaf", self.key, "mid", self.mid_key, ca=False,
                          oid=LEAF_OID if leaf_oid else None, expired=expired == "leaf")
        self.certs = [self.leaf, self.mid, self.root]

    def jws(self, payload, certs=None, key=None, alg="ES256"):
        return _sign(key or self.key, self.certs if certs is None else certs, payload, alg)

    def forgeries(self):
        """What the holder of an ordinary certificate under the Apple root can
        build: name -> (signing key, x5c)."""
        dev_key, own_key = _key(), _key()
        # A developer-style end-entity certificate, with no marker extensions.
        dev = _cert("developer", dev_key, "mid", self.mid_key, ca=False)
        dev_root = _cert("developer2", dev_key, "root", self.root_key, ca=False)
        own = _cert("own", own_key, "developer", dev_key, ca=False)
        own_marked = _cert("own", own_key, "developer", dev_key, ca=False, oid=LEAF_OID)
        own_root = _cert("own", own_key, "developer2", dev_key, ca=False, oid=LEAF_OID)
        return {
            "end-entity cert as leaf": (dev_key, [dev, self.mid, self.root]),
            "end-entity cert as leaf, root omitted": (dev_key, [dev, self.mid]),
            "leaf issued by a non-CA cert": (own_key, [own, dev, self.mid, self.root]),
            "marked leaf issued by a non-CA cert": (own_key, [own_marked, dev, self.mid, self.root]),
            "marked leaf under a non-CA cert, three certs": (own_key, [own_root, dev_root, self.root]),
        }


def txn(otxn, **over):
    payload = {
        "bundleId": BUNDLE,
        "productId": "com.fellowscript.access.two",
        "originalTransactionId": otxn,
        "transactionId": otxn,
        "expiresDate": int((datetime.now(timezone.utc) + timedelta(days=30)).timestamp() * 1000),
        "environment": "Production",
    }
    payload.update(over)
    return {k: v for k, v in payload.items() if v is not None}


def new_txn_id() -> str:
    return str(uuid.uuid4().int % 10**15)


def rows(otxn):
    db = DBManager()
    try:
        db.cur.execute("SELECT status, current_period_end FROM subscriptions "
                       "WHERE apple_original_transaction_id = %s", (otxn,))
        found = db.cur.fetchall()
        db.conn.commit()
        return found
    finally:
        db.close()


def refused(jws) -> tuple[bool, str]:
    try:
        apple_service.decode_jws(jws)
    except ValueError as e:
        return True, str(e)
    except Exception as e:  # noqa: BLE001 - a non-ValueError is itself a defect
        return False, f"raised {type(e).__name__}, not ValueError"
    return False, "decode_jws accepted it"


# -- unit ---------------------------------------------------------------------

def test_decode(good):
    print("\n=== decode_jws: accepted shape ===")
    for env in ("Production", "Sandbox"):
        p = txn("1", environment=env)
        try:
            check(f"well-formed {env} chain accepted", apple_service.decode_jws(good.jws(p)) == p)
        except ValueError as e:
            check(f"well-formed {env} chain accepted", False, str(e))

    print("\n=== decode_jws: forged receipts (the reported flaw) ===")
    for name, (key, certs) in good.forgeries().items():
        ok, why = refused(good.jws(txn("1"), certs=certs, key=key))
        check(f"forged, {name}: refused", ok, why)

    print("\n=== decode_jws: rejection matrix ===")
    head, _, sig = good.jws(txn("1")).split(".")
    tampered = f"{head}.{_b64url(json.dumps(txn('1', productId='com.fellowscript.access.eight')).encode())}.{sig}"
    cases = {
        "tampered payload": tampered,
        "two certificates": good.jws(txn("1"), certs=good.certs[:2]),
        "one certificate": good.jws(txn("1"), certs=good.certs[:1]),
        "four certificates": good.jws(txn("1"), certs=good.certs + [good.root]),
        "no certificates": good.jws(txn("1"), certs=[]),
        "chain from another root": Chain().jws(txn("1")),
        "signed by a key other than the leaf": good.jws(txn("1"), key=_key()),
        "algorithm not ES256": good.jws(txn("1"), alg="RS256"),
        "payload not an object": good.jws(["x"]),
        "garbage": "a.b.c",
        "header is not an object": f"{_b64url(b'[1]')}.{_b64url(b'{}')}.{_b64url(b'x' * 64)}",
        "x5c not a list": f"{_b64url(json.dumps({'alg': 'ES256', 'x5c': 'abc'}).encode())}.e30.{_b64url(b'x' * 64)}",
        "x5c not certificates": f"{_b64url(json.dumps({'alg': 'ES256', 'x5c': [1, 2, 3]}).encode())}.e30.{_b64url(b'x' * 64)}",
        "empty string": "",
        "two segments": "a.b",
        "four segments": "a.b.c.d",
    }
    for label, jws in cases.items():
        ok, why = refused(jws)
        check(f"{label}: refused with ValueError", ok, why)

    for label, kwargs in {
        "leaf without marker": {"leaf_oid": False},
        "intermediate without marker": {"intermediate_oid": False},
        "intermediate not a CA": {"intermediate_ca": False},
        "expired leaf": {"expired": "leaf"},
        "expired intermediate": {"expired": "mid"},
        "expired root": {"expired": "root"},
    }.items():
        chain = Chain(**kwargs)
        apple_service._APPLE_ROOT_CA_G3 = chain.root
        ok, why = refused(chain.jws(txn("1")))
        check(f"{label}: refused with ValueError", ok, why)
    apple_service._APPLE_ROOT_CA_G3 = good.root


# -- routes -------------------------------------------------------------------

def signup(client):
    name = f"applejws_{uuid.uuid4().hex[:8]}"
    r = client.post("/signup", json={"username": name, "email": f"{name}@example.com",
                                     "plain_pass": "TestPass123!", "terms_accepted": True},
                    headers={"cf-connecting-ip": f"198.51.100.{uuid.uuid4().int % 250 + 1}"})
    assert r.status_code == 201, r.text
    return r.json()["user_id"], {"session": r.cookies.get("session")}


def sync(client, uid, cookies, jws):
    return client.post("/subscriptions/apple/sync", json={"user_id": uid, "jws": jws}, cookies=cookies)


def notify(client, good, ntype, payload=None, *, data="default", inner=None, certs=None, key=None):
    if data == "default":
        data = {"bundleId": BUNDLE}
        if payload is not None or inner is not None:
            data["signedTransactionInfo"] = inner or good.jws(payload, certs=certs, key=key)
    body = {"notificationType": ntype}
    if data is not None:
        body["data"] = data
    return client.post("/subscriptions/apple/notifications",
                       json={"signedPayload": good.jws(body, certs=certs, key=key)})


def test_routes_forged(client, good):
    print("\n=== routes: forged receipts grant nothing and change nothing ===")
    uid, cookies = signup(client)
    for name, (key, certs) in good.forgeries().items():
        otxn = new_txn_id()
        r = sync(client, uid, cookies, good.jws(txn(otxn), certs=certs, key=key))
        check(f"sync, {name}: 400 and no row", r.status_code == 400 and not rows(otxn),
              f"{r.status_code} {r.text} {rows(otxn)}")

    otxn = new_txn_id()
    r = sync(client, uid, cookies, good.jws(txn(otxn)))
    assert r.status_code == 200 and rows(otxn), r.text
    before = rows(otxn)
    for name, (key, certs) in good.forgeries().items():
        for ntype in ("REFUND", "DID_RENEW"):
            r = notify(client, good, ntype,
                       txn(otxn, expiresDate=int((datetime.now(timezone.utc) + timedelta(days=3000)).timestamp() * 1000)),
                       certs=certs, key=key)
            check(f"notification {ntype}, {name}: 400 and unchanged",
                  r.status_code == 400 and rows(otxn) == before, f"{r.status_code} {r.text} {rows(otxn)}")
        inner = good.jws(txn(otxn), certs=certs, key=key)
        r = notify(client, good, "REFUND", inner=inner)
        check(f"genuine envelope, forged transaction, {name}: 400 and unchanged",
              r.status_code == 400 and rows(otxn) == before, f"{r.status_code} {r.text} {rows(otxn)}")
    client.delete(f"/user/{uid}", cookies=cookies)


def test_routes_legitimate(client, good, env):
    print(f"\n=== routes: legitimate {env} purchase, renewal, expiry, refund, revoke ===")
    uid, cookies = signup(client)
    later = int((datetime.now(timezone.utc) + timedelta(days=60)).timestamp() * 1000)
    for ending in ("EXPIRED", "REFUND", "REVOKE", "GRACE_PERIOD_EXPIRED"):
        otxn = new_txn_id()
        r = sync(client, uid, cookies, good.jws(txn(otxn, environment=env)))
        check(f"{env} purchase syncs and creates the plan",
              r.status_code == 200 and [x[0] for x in rows(otxn)] == ["active"], f"{r.status_code} {r.text}")
        old_end = rows(otxn)[0][1] if rows(otxn) else None
        r = notify(client, good, "DID_RENEW", txn(otxn, environment=env, expiresDate=later))
        check(f"{env} renewal notification extends the plan",
              r.status_code == 200 and rows(otxn) and rows(otxn)[0][1] > old_end, f"{r.status_code} {r.text} {rows(otxn)}")
        r = notify(client, good, ending, txn(otxn, environment=env))
        check(f"{env} {ending} notification removes the plan",
              r.status_code == 200 and not rows(otxn), f"{r.status_code} {r.text} {rows(otxn)}")

    otxn = new_txn_id()
    assert sync(client, uid, cookies, good.jws(txn(otxn, environment=env))).status_code == 200
    past = int((datetime.now(timezone.utc) - timedelta(days=1)).timestamp() * 1000)
    r = sync(client, uid, cookies, good.jws(txn(otxn, environment=env, expiresDate=past)))
    check(f"{env} expired transaction on sync removes the plan",
          r.status_code == 200 and r.json() == {"status": "expired"} and not rows(otxn), f"{r.status_code} {r.text}")
    client.delete(f"/user/{uid}", cookies=cookies)


def test_routes_bundle(client, good):
    print("\n=== routes: bundle id, data-less and failed-inner notifications ===")
    uid, cookies = signup(client)
    for label, bundle in (("wrong bundle", "com.other.app"), ("missing bundle", None)):
        otxn = new_txn_id()
        r = sync(client, uid, cookies, good.jws(txn(otxn, bundleId=bundle)))
        check(f"sync, {label}: 400 and no row", r.status_code == 400 and not rows(otxn), f"{r.status_code} {r.text}")

    otxn = new_txn_id()
    assert sync(client, uid, cookies, good.jws(txn(otxn))).status_code == 200
    before = rows(otxn)

    def unchanged(label, r, status):
        check(f"{label}: {status}, unchanged", r.status_code == status and rows(otxn) == before,
              f"{r.status_code} {r.text} {rows(otxn)}")

    for label, bundle in (("wrong", "com.other.app"), ("missing", None)):
        data = {"signedTransactionInfo": good.jws(txn(otxn))}
        if bundle:
            data["bundleId"] = bundle
        unchanged(f"notification data bundle {label}", notify(client, good, "REFUND", data=data), 400)
        unchanged(f"notification transaction bundle {label}",
                  notify(client, good, "REFUND", txn(otxn, bundleId=bundle)), 400)
    unchanged("notification data not an object", notify(client, good, "REFUND", data="nonsense"), 400)
    unchanged("unreadable inner transaction", notify(client, good, "REFUND", inner="a.b.c"), 400)
    unchanged("inner transaction from another root",
              notify(client, good, "REFUND", inner=Chain().jws(txn(otxn))), 400)
    unchanged("summary notification without data", notify(client, good, "RENEWAL_EXTENSION", data=None), 200)
    unchanged("TEST notification without a transaction", notify(client, good, "TEST"), 200)
    r = client.post("/subscriptions/apple/notifications", json={})
    unchanged("empty notification body", r, 400)

    del os.environ["APPLE_BUNDLE_ID"]
    try:
        check("is_own_bundle refuses everything while APPLE_BUNDLE_ID is unset",
              not apple_service.is_own_bundle(BUNDLE) and not apple_service.is_own_bundle("")
              and not apple_service.is_own_bundle(None))
        other = new_txn_id()
        r = sync(client, uid, cookies, good.jws(txn(other)))
        check("sync with APPLE_BUNDLE_ID unset: 400 and no row", r.status_code == 400 and not rows(other),
              f"{r.status_code} {r.text}")
        unchanged("notification with APPLE_BUNDLE_ID unset", notify(client, good, "REFUND", txn(otxn)), 400)
    finally:
        os.environ["APPLE_BUNDLE_ID"] = BUNDLE
    client.delete(f"/user/{uid}", cookies=cookies)


def main():
    good = Chain()

    print("=== the real pinned Apple root refuses a self-made chain ===")
    ok, why = refused(good.jws(txn("1")))
    check("chain from an unpinned root: refused", ok, why)

    real_root = apple_service._APPLE_ROOT_CA_G3
    apple_service._APPLE_ROOT_CA_G3 = good.root
    try:
        test_decode(good)
        with TestClient(main_module.app) as client:
            test_routes_forged(client, good)
            for env in ("Production", "Sandbox"):
                test_routes_legitimate(client, good, env)
            test_routes_bundle(client, good)
    finally:
        apple_service._APPLE_ROOT_CA_G3 = real_root

    print(f"\n{'='*60}")
    if FAILED:
        print(f"RESULT: {len(PASSED)} passed, {len(FAILED)} FAILED")
        for label, detail in FAILED:
            print(f"  X {label} -- {detail}")
        print("STATUS: FAIL")
        raise SystemExit(1)
    print(f"RESULT: {len(PASSED)} passed, 0 failed")
    print("STATUS: ALL PASS")


if __name__ == "__main__":
    main()

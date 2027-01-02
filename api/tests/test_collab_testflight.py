"""TestFlight gate for live notes and autosave, and what clients without it see
(task 20270102-collab-testflight-gate).

A throwaway root CA replaces the pinned Apple root in this process only.

Run:  cd api && ../.venv/bin/python tests/test_collab_testflight.py
"""
import _pathfix  # noqa: F401,E402

import base64
import datetime as dt
import hashlib
import json
import os
import time

import test_collab_notes as T  # shared helpers; sets env and short timings
from test_collab_notes import Client, check, http, kind, make_group, make_note, query, set_flag, signup, stored

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.asymmetric.utils import decode_dss_signature
from cryptography.x509.oid import NameOID

from backend.interactions import collab_doc as cdoc
from backend.interactions import testflight, testflight_proof
from backend.subscription import apple_service
from backend.subscription.limits import LimitsManager
from _plan_common import grant_paid

os.environ["APPLE_BUNDLE_ID"] = "com.fellowscript.app"


# -- a fake Apple chain --------------------------------------------------------

def _cert(name, key, issuer_name, issuer_key, *, ca, oid=None):
    now = dt.datetime.now(dt.timezone.utc)
    builder = (x509.CertificateBuilder()
               .subject_name(x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, name)]))
               .issuer_name(x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, issuer_name)]))
               .public_key(key.public_key()).serial_number(x509.random_serial_number())
               .not_valid_before(now - dt.timedelta(days=1)).not_valid_after(now + dt.timedelta(days=30))
               .add_extension(x509.BasicConstraints(ca=ca, path_length=None), critical=True))
    if oid:
        builder = builder.add_extension(x509.UnrecognizedExtension(oid, b"\x05\x00"), critical=False)
    return builder.sign(issuer_key, hashes.SHA256())


class Chain:
    def __init__(self, *, leaf_oid=True, intermediate_oid=True, intermediate_ca=True):
        root_key, mid_key, self.key = (ec.generate_private_key(ec.SECP256R1()) for _ in range(3))
        self.root = _cert("root", root_key, "root", root_key, ca=True)
        mid = _cert("mid", mid_key, "root", root_key, ca=intermediate_ca,
                    oid=testflight_proof.INTERMEDIATE_MARKER_OID if intermediate_oid else None)
        leaf = _cert("leaf", self.key, "mid", mid_key, ca=False,
                     oid=testflight_proof.LEAF_MARKER_OID if leaf_oid else None)
        self.x5c = [base64.b64encode(c.public_bytes(serialization.Encoding.DER)).decode()
                    for c in (leaf, mid, self.root)]

    def jws(self, x5c=None, **over):
        claims = {"receiptType": "Sandbox", "bundleId": "com.fellowscript.app", "applicationVersion": "170",
                  "receiptCreationDate": int(time.time() * 1000) - 1000, **over}
        part = lambda d: base64.urlsafe_b64encode(json.dumps(d).encode()).rstrip(b"=").decode()
        signing = f"{part({'alg': 'ES256', 'x5c': x5c or self.x5c})}.{part(claims)}"
        r, s = decode_dss_signature(self.key.sign(signing.encode(), ec.ECDSA(hashes.SHA256())))
        sig = base64.urlsafe_b64encode(r.to_bytes(32, "big") + s.to_bytes(32, "big")).rstrip(b"=").decode()
        return f"{signing}.{sig}"


def attest(user, jws):
    return http("POST", "/app/testflight", user, json={"jws": jws},
                headers={"cf-connecting-ip": f"198.51.100.{int(time.time() * 1000) % 250 + 1}"})


def features(user):
    f = http("GET", "/app/capabilities", user).json()["features"]
    return f["live_notes"], f["note_autosave"]


def second_session(user):
    r = http("POST", "/login", json={"username": user["name"], "plain_pass": "TestPass123!"},
             headers={"cf-connecting-ip": f"198.51.100.{int(time.time() * 997) % 250 + 1}"})
    assert r.status_code == 200, r.text
    return {**user, "token": r.cookies.get("session")}


def put(user, note, gid, text, **over):
    body = {"title": "Study", "text": text, "public": True, "group_id": gid, "verses": [["John", "3", "16"]],
            **over}
    return http("PUT", f"/notes/{user['id']}?note_id={note}", user, json=body)


def copies(owner):
    ids = [r[0] for r in query(
        "SELECT _id::text FROM notes WHERE user_id = %s AND conflict_copy ORDER BY created_at", (owner["id"],))]
    return [stored(owner, i) for i in ids]


def eventually(predicate, timeout=5.0):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if predicate():
            return True
        time.sleep(0.1)
    return predicate()


def test_proof():
    print("\n=== proof validation and session binding ===")
    good = Chain()
    apple_service._APPLE_ROOT_CA_G3 = good.root
    user = signup(testflight_session=False)
    check("unverified session: both features off", features(user) == (False, False))
    r = attest(user, good.jws())
    check("valid proof accepted", r.status_code == 200 and r.json()["testflight"] is True, r.text)
    check("verified session: both features on", features(user) == (True, True))
    other = second_session(user)
    check("another session of the same user stays off", features(other) == (False, False))

    def bad_signature():
        head, claims, _ = good.jws().split(".")
        return f"{head}.{claims}.{'A' * 86}"

    def variant(**kw):
        chain = Chain(**kw)
        apple_service._APPLE_ROOT_CA_G3 = chain.root
        return chain.jws()

    cases = {
        "production receipt": lambda: good.jws(receiptType="Production"),
        "xcode receipt": lambda: good.jws(receiptType="Xcode"),
        "wrong bundle": lambda: good.jws(bundleId="com.other.app"),
        "build not allowed": lambda: good.jws(applicationVersion="169"),
        "no build": lambda: good.jws(applicationVersion=None),
        "future date": lambda: good.jws(receiptCreationDate=int(time.time() * 1000) + 86_400_000),
        "bad signature": bad_signature,
        "two certificates": lambda: good.jws(x5c=good.x5c[:2]),
        "another root": lambda: Chain().jws(),
        "garbage": lambda: "a.b.c",
        "leaf without marker": lambda: variant(leaf_oid=False),
        "intermediate without marker": lambda: variant(intermediate_oid=False),
        "intermediate not a CA": lambda: variant(intermediate_ca=False),
    }
    for label, make in cases.items():
        apple_service._APPLE_ROOT_CA_G3 = good.root
        attest(user, good.jws())
        r = attest(user, make())
        check(f"{label}: refused and earlier verification removed",
              r.status_code == 200 and r.json() == {"testflight": False} and features(user) == (False, False), r.text)
    apple_service._APPLE_ROOT_CA_G3 = good.root
    check("no session -> 401", attest(None, good.jws()).status_code == 401)
    check("oversized proof -> 422", attest(user, "a" * 20000).status_code == 422)

    attest(user, good.jws())
    os.environ["TESTFLIGHT_BUILDS"] = ""
    check("empty allowlist: off", features(user) == (False, False))
    check("empty allowlist: proof refused", attest(other, good.jws()).json() == {"testflight": False})
    os.environ["TESTFLIGHT_BUILDS"] = "170"
    attest(user, good.jws())
    query("UPDATE session_testflight SET expires_at = NOW() - INTERVAL '1 second' "
          "WHERE token_hash = %s", (hashlib.sha256(user["token"].encode()).hexdigest(),))
    check("expired verification: off", features(user) == (False, False))
    attest(user, good.jws())
    http("POST", "/logout", user)
    check("verification goes with the session", not query(
        "SELECT 1 FROM session_testflight WHERE token_hash = %s",
        (hashlib.sha256(user["token"].encode()).hexdigest(),)))


def test_gate(owner, member, gid):
    print("\n=== gate on the socket and PUT ===")
    note = make_note(owner, gid, "start", public=True)
    plain = signup(testflight_session=False)
    query("UPDATE groups SET users = array_append(users, %s) WHERE _id = %s", (plain["id"], gid))
    check("unverified member refused by the socket", T.code_of(plain, note) == 4404)

    a, b = Client(owner, note), Client(member, note)
    b.type(len(b.text()), " acknowledged")
    query("UPDATE session_testflight SET expires_at = NOW() WHERE token_hash = %s",
          (hashlib.sha256(member["token"].encode()).hexdigest(),))
    check("expiry closes the open socket", b.closed_with(3) == 4404, b.close_code)
    check("acknowledged edit kept", eventually(lambda: "acknowledged" in stored(owner, note)["text"]))
    T.make_testflight(member)
    os.environ["TESTFLIGHT_BUILDS"] = "999"
    check("dropping the build closes sockets", a.closed_with(3) == 4404, a.close_code)
    os.environ["TESTFLIGHT_BUILDS"] = "170"

    r = put(member, note, gid, "verified PUT")
    check("verified session still gets 422 on a shared live note", r.status_code == 422, r.text)


def test_old_saves(owner, member, gid):
    print("\n=== saves from clients without live editing ===")
    old_owner, old_member = second_session(owner), second_session(member)
    note = make_note(owner, gid, "<b>Keep</b> this line", public=True)
    live = Client(member, note)
    epoch = live.welcome["epoch"]
    live.type(len(live.text()), " and mine")

    before = len(copies(owner))
    r = put(old_member, note, gid, "member rewrite")
    live.pump(0.6)
    made = copies(owner)[before:]
    check("old-app member save accepted", r.status_code == 200 and r.json() is None, r.text)
    check("open room receives it", live.text() == "member rewrite", live.text())
    check("live version kept as a copy", len(made) == 1 and made[0]["text"] == "<b>Keep</b> this line and mine"
          and made[0]["title"] == "Study (saved live version)" and made[0]["group_id"] == gid
          and made[0]["public"] is False and made[0]["user"] == owner["id"]
          and made[0]["verses"] == [["John", "3", "16"]], made)
    put(old_owner, note, gid, "owner rewrite")
    check("one copy per burst", len(copies(owner)) == before + 1)

    live.pump(0.4)
    live.type(0, "x ")
    live.pump(1.2)
    current = stored(owner, note)
    r = put(old_owner, note, gid, current["text"], title=current["title"])
    check("identical save makes no copy", r.status_code == 200 and len(copies(owner)) == before + 1, r.text)

    live.type(0, "y ")
    r = put(old_owner, note, gid, "stale base", base_revision=0)
    check("stale base_revision -> 409, nothing written", r.status_code == 409
          and "stale base" not in stored(owner, note)["text"], r.text)
    rev = r.json()["detail"]["revision"]
    r = put(old_owner, note, gid, "seen it", base_revision=rev)
    check("current base_revision writes without a copy",
          r.status_code == 200 and r.json()["revision"] > rev and len(copies(owner)) == before + 1, r.text)

    r = put(old_member, note, gid, "toggle", public=False)
    check("toggle behaves as before for an old client", r.status_code == 200
          and stored(owner, note)["public"] is False, r.text)
    check("view-only then refuses the member", put(old_member, note, gid, "no").status_code == 403)
    live.pump(0.5)
    check("same epoch throughout", Client(owner, note).welcome["epoch"] == epoch)

    print("\n=== a TestFlight edit made offline, sent after an old save ===")
    note = make_note(owner, gid, "base line", public=True)
    offline = Client(member, note)
    doc, client_id = offline.doc, offline.client_id
    offline.close()
    acked = doc.get_state()
    cdoc.insert(cdoc.body_of(doc), len("base line"), " offline words", {})
    put(old_owner, note, gid, "old base line")
    back = Client(member, note, doc=doc, client_id=client_id, hello=False)
    epoch_now = query("SELECT epoch FROM note_crdt WHERE _id = %s", (note,))[0][0]
    back.send({"t": "hello", "v": 1, "client_id": client_id, "epoch": epoch_now,
               "sv": base64.b64encode(acked).decode()})
    welcome = back.wait("welcome")
    back.doc.apply_update(base64.b64decode(welcome["u"]))
    back.seq = 1
    back.send({"t": "update", "seq": 1, "u": base64.b64encode(
        back.doc.get_update(base64.b64decode(welcome["sv"]))).decode(),
        "clock": cdoc.state_vector(back.doc)[client_id]})
    back.wait("ack")
    check("both sides survive", eventually(lambda: stored(owner, note)["text"] == "old base line offline words"),
          stored(owner, note)["text"])
    before = len(copies(owner))
    put(old_owner, note, gid, "overwritten again")
    check("the synced edit is protected from the next old save", len(copies(owner)) == before + 1
          and copies(owner)[-1]["text"] == "old base line offline words")
    back.close()

    print("\n=== an upper-case note id reaches the same live room ===")
    note = make_note(owner, gid, "room text", public=True)
    live = Client(member, note)
    live.type(0, "typed ")
    r = put(old_owner, note.upper(), gid, "upper-case save")
    live.pump(0.6)
    check("open room receives it", r.status_code == 200 and live.text() == "upper-case save",
          (r.status_code, live.text()))
    live.type(len(live.text()), " then more")
    check("later live edits do not undo it",
          eventually(lambda: stored(owner, note)["text"] == "upper-case save then more"), stored(owner, note)["text"])
    live.close()

    print("\n=== a failed copy changes nothing ===")
    note = make_note(owner, gid, "safe", public=True)
    live = Client(member, note)
    live.type(0, "very ")
    from backend.interactions import collab_store
    original = collab_store.insert_conflict_copy

    def broken(*args):
        raise RuntimeError("no space")

    collab_store.insert_conflict_copy = broken
    r = put(old_owner, note, gid, "clobber")
    collab_store.insert_conflict_copy = original
    live.pump(0.5)
    check("save fails, live text intact", r.status_code >= 500 and live.text() == "very safe"
          and eventually(lambda: stored(owner, note)["text"] == "very safe"), (r.status_code, live.text()))
    before = len(copies(owner))
    r = put(old_owner, note, gid, "clobber")
    check("retry keeps the copy", r.status_code == 200 and len(copies(owner)) == before + 1)

    print("\n=== moving a live note out of its group ===")
    note = make_note(owner, gid, "shared", public=True)
    live = Client(member, note)
    live.type(0, "not ")
    before = len(copies(owner))
    r = put(old_owner, note, "", "now personal")
    made = copies(owner)[before:]
    check("move saved, copy stays in the old group", r.status_code == 200
          and stored(owner, note)["text"] == "now personal" and len(made) == 1
          and made[0]["group_id"] == gid and made[0]["text"] == "not shared", (r.text, made))
    check("the group never receives the personal text", live.closed_with(3) == 4404
          and "now personal" not in live.text(), live.text())


def test_limit():
    print("\n=== copies are not counted against the weekly limit ===")
    free = signup()
    manager = LimitsManager()
    try:
        used = manager.check(free["id"], "notes")["used"]
        query("INSERT INTO notes (_id, user_id, conflict_copy) VALUES (gen_random_uuid(), %s, TRUE)", (free["id"],))
        after = manager.check(free["id"], "notes")["used"]
    finally:
        manager.close()
    check("weekly count unchanged", used == after, (used, after))


def main():
    T.SERVER = T.Server()
    real_root = apple_service._APPLE_ROOT_CA_G3
    try:
        set_flag("live_notes", "on")
        set_flag("note_autosave", "on")
        test_proof()
        owner, member = signup(), signup()
        grant_paid(owner["id"])
        gid = make_group(owner, [member])
        test_gate(owner, member, gid)
        test_old_saves(owner, member, gid)
        test_limit()
    finally:
        apple_service._APPLE_ROOT_CA_G3 = real_root
        set_flag("live_notes", "off")
        set_flag("note_autosave", "off")
        T.SERVER.stop()
    print(f"\n{len(T.PASSED)} passed, {len(T.FAILED)} failed")
    raise SystemExit(1 if T.FAILED else 0)


if __name__ == "__main__":
    main()

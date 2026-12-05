"""Tests for the optional ``attachment_meta.waveform`` of a voice send
(task 20261204-voice-design-f). No database needed: ``prepare_send`` is pure
once the flag lookup is stubbed.

Proves:
  * a valid waveform (48 ints, 0..255) is kept verbatim, as a copy
  * wrong length, out-of-range, bool, float, string, non-list, nested and None
    waveforms are dropped and the send is NOT rejected (duration still kept)
  * an absent waveform stays absent (meta is exactly {duration_ms})
  * extra client meta keys never leak through
  * the existing refusals still fire with a waveform present
  * both send paths (thread_send, websockets) rebuild meta from prepare_send
    (source-level wiring check; the DB-backed end-to-end lives in
    test_voice_messages.py and needs the scratch database)
Run with: cd api && ../.venv/bin/python tests/test_voice_waveform.py
"""
import _pathfix  # noqa: F401

import inspect
import os
import re
import sys

os.environ.setdefault("AWS_EC2_METADATA_DISABLED", "true")
os.environ.setdefault("AWS_ACCESS_KEY_ID", "dummy")
os.environ.setdefault("AWS_SECRET_ACCESS_KEY", "dummy")
os.environ.setdefault("AWS_DEFAULT_REGION", "us-east-1")

from backend.interactions import flags, thread_send, websockets as ws_module, voice_messages as vm

PASSED, FAILED = [], []


def check(label, cond, detail=""):
    (PASSED if cond else FAILED).append(label if cond else (label, detail))
    print(f"  {'OK  ' if cond else 'FAIL'} {label}" + ("" if cond else f"  -- {detail}"))


_flag = {"on": True}
flags.is_enabled = lambda name, user_id=None, *a, **k: _flag["on"]

DUR = 5000
GOOD = [i * 5 % 256 for i in range(48)]


def send(meta, **extra):
    return vm.prepare_send("u1", {"attachment_meta": meta, **extra})


def main():
    print("valid waveform")
    out = send({"duration_ms": DUR, "waveform": GOOD})
    check("valid 48 ints kept verbatim", out == {"duration_ms": DUR, "waveform": GOOD}, out)
    src = list(GOOD)
    out = send({"duration_ms": DUR, "waveform": src})
    check("kept waveform is a copy, not the client list", out["waveform"] is not src)
    edge = [0] * 24 + [255] * 24
    check("0 and 255 boundaries accepted", send({"duration_ms": DUR, "waveform": edge})["waveform"] == edge)

    print("absent waveform")
    check("absent stays absent", send({"duration_ms": DUR}) == {"duration_ms": DUR})
    check("explicit None dropped", send({"duration_ms": DUR, "waveform": None}) == {"duration_ms": DUR})

    print("invalid waveform dropped, send not rejected")
    bad = {
        "too short (47)": GOOD[:47],
        "too long (49)": GOOD + [1],
        "empty list": [],
        "value 256": GOOD[:47] + [256],
        "value -1": GOOD[:47] + [-1],
        "bool element": GOOD[:47] + [True],
        "all bools": [False] * 48,
        "float element": GOOD[:47] + [1.0],
        "string element": GOOD[:47] + ["7"],
        "None element": GOOD[:47] + [None],
        "nested list element": GOOD[:47] + [[1]],
        "string value": "x" * 48,
        "bytes value": bytes(48),
        "tuple (not a list)": tuple(GOOD),
        "dict value": {str(i): i for i in range(48)},
        "int value": 7,
        "bool value": True,
    }
    for label, w in bad.items():
        try:
            out = send({"duration_ms": DUR, "waveform": w})
        except vm.VoiceRejected as e:
            check(f"{label}: dropped, not rejected", False, f"rejected: {e}")
            continue
        check(f"{label}: dropped, duration kept", out == {"duration_ms": DUR}, out)

    print("meta rebuilt, other contracts intact")
    out = send({"duration_ms": DUR, "waveform": GOOD, "url": "http://x", "filename": "a", "evil": 1})
    check("unknown client meta keys never leak", set(out) == {"duration_ms", "waveform"}, out)
    cfg = vm.get_voice_messages_config()
    out = send({"duration_ms": cfg.max_duration_ms + 1, "waveform": GOOD})
    check("late stop still clamped with waveform", out["duration_ms"] == cfg.max_duration_ms and out["waveform"] == GOOD, out)
    for label, meta, extra, cause in [
        ("duration too short with waveform", {"duration_ms": cfg.min_duration_ms - 1, "waveform": GOOD}, {}, "duration_out_of_range"),
        ("duration over tolerance with waveform", {"duration_ms": cfg.max_duration_ms + cfg.duration_tolerance_ms + 1, "waveform": GOOD}, {}, "duration_out_of_range"),
        ("bool duration with waveform", {"duration_ms": True, "waveform": GOOD}, {}, "bad_duration"),
        ("mentions with waveform", {"duration_ms": DUR, "waveform": GOOD}, {"mentions": ["x"]}, "mentions"),
    ]:
        try:
            send(meta, **extra)
            check(f"{label} refused", False, "not refused")
        except vm.VoiceRejected as e:
            check(f"{label} refused", str(e) == cause, str(e))
    try:
        vm.prepare_send("u1", {"attachment_meta": "nope"})
        check("non-dict meta refused", False)
    except vm.VoiceRejected as e:
        check("non-dict meta refused", str(e) == "bad_meta", str(e))
    _flag["on"] = False
    try:
        send({"duration_ms": DUR, "waveform": GOOD})
        check("flag off refused with waveform", False)
    except vm.VoiceRejected as e:
        check("flag off refused with waveform", str(e) == "flag_off", str(e))
    _flag["on"] = True
    check("WAVEFORM_BARS is 48", vm.WAVEFORM_BARS == 48)

    print("both send paths rebuild meta from prepare_send")
    t_src = inspect.getsource(thread_send)
    check("thread_send assigns meta = prepare_send(...)", re.search(r"\bmeta\s*=\s*voice_messages\.prepare_send\(", t_src) is not None)
    w_src = inspect.getsource(ws_module)
    check("websockets assigns attachment_meta = prepare_send(...)",
          re.search(r"\battachment_meta\s*=\s*voice_messages\.prepare_send\(", w_src) is not None)
    check("websockets writes sanitized meta back into the payload",
          'payload["attachment_meta"] = attachment_meta' in w_src)
    # The stored row and the frame use the rebuilt local meta, never a re-read of the payload.
    after = t_src[t_src.index("voice_messages.prepare_send("):]
    check("thread_send stores json.dumps(meta) after prepare_send", "json.dumps(meta)" in after)
    check("thread_send never re-reads payload attachment_meta after prepare_send",
          'payload.get("attachment_meta")' not in after and 'payload["attachment_meta"]' not in after)

    print(f"\n{'=' * 60}")
    if FAILED:
        print(f"RESULT: {len(PASSED)} passed, {len(FAILED)} FAILED")
        for label, detail in FAILED:
            print(f"  X {label} -- {detail}")
        print("STATUS: FAIL")
        sys.exit(1)
    print(f"RESULT: {len(PASSED)} passed, 0 failed")
    print("STATUS: PASS")


if __name__ == "__main__":
    main()

"""Structural check of a client's Yjs v1 update BEFORE pycrdt parses it.

pycrdt/yrs parses nested values recursively: a few dozen KB of deeply nested
data overflows the native stack and kills the whole process (a segfault, which
no ``except`` can catch). Only the shapes the document model (protocol section
2) can produce are let through, and none of them nest.
"""
from __future__ import annotations

import json

from backend.interactions.collab_doc import InvalidDoc, ROOTS
from backend.interactions.collab_html import ATTR_KEYS, COLOR_RE

_MAX_INT = 2 ** 53
_GC, _DELETED, _STRING, _EMBED, _FORMAT, _ANY, _SKIP = 0, 1, 4, 5, 6, 8, 10
_NUMBER_BYTES = {124: 4, 123: 8, 122: 8}  # float32, float64, bigint
_VAR_INT = 125


class _Reader:
    def __init__(self, data: bytes):
        self.data = data
        self.pos = 0

    def take(self, count: int) -> bytes:
        if count > len(self.data) - self.pos:
            raise InvalidDoc("truncated update")
        out = self.data[self.pos:self.pos + count]
        self.pos += count
        return out

    def byte(self) -> int:
        return self.take(1)[0]

    def uint(self) -> int:
        value = shift = 0
        while True:
            byte = self.byte()
            value |= (byte & 0x7F) << shift
            shift += 7
            if value >= _MAX_INT or shift > 63:
                raise InvalidDoc("number too large")
            if byte < 0x80:
                return value

    def string(self) -> str:
        try:
            return self.take(self.uint()).decode("utf-8")
        except UnicodeDecodeError:
            raise InvalidDoc("bad string") from None


def _format_value(text: str) -> None:
    if len(text) > 16:
        raise InvalidDoc("bad attribute value")
    try:
        value = json.loads(text)
    except (ValueError, RecursionError):
        raise InvalidDoc("bad attribute value") from None
    if value is None or value is True or (isinstance(value, str) and COLOR_RE.fullmatch(value)):
        return
    raise InvalidDoc("bad attribute value")


def check_update(raw: bytes) -> list[tuple[int, int]]:
    """Raise InvalidDoc unless ``raw`` is a flat update of the document model.
    Returns the delete set as ``(client, end clock)`` pairs."""
    r = _Reader(raw)
    for _ in range(r.uint()):
        structs, client, clock = r.uint(), r.uint(), r.uint()
        for _ in range(structs):
            info = r.byte()
            ref = info & 0x1F
            if info in (_GC, _SKIP):
                length = r.uint()
            else:
                origins = 0
                for bit in (0x80, 0x40):  # left and right origin
                    if info & bit:
                        origins += 1
                        origin_client, origin_clock = r.uint(), r.uint()
                        if origin_client == client and origin_clock >= clock:
                            raise InvalidDoc("origin is not in the past")
                if not origins:
                    # A root by name. A parent by id would be a nested type.
                    if r.uint() != 1 or r.string() not in ROOTS:
                        raise InvalidDoc("unknown root")
                    if info & 0x20:
                        r.string()  # map key
                if ref == _DELETED:
                    length = r.uint()
                elif ref == _STRING:
                    length = len(r.string().encode("utf-16-le")) // 2
                elif ref == _FORMAT:
                    if r.string() not in ATTR_KEYS:
                        raise InvalidDoc("unknown attribute")
                    _format_value(r.string())
                    length = 1
                elif ref == _ANY:
                    length = r.uint()
                    for _ in range(length):
                        tag = r.byte()
                        if tag == _VAR_INT:
                            byte = r.byte()
                            for _ in range(9):
                                if byte < 0x80:
                                    break
                                byte = r.byte()
                            else:
                                raise InvalidDoc("number too large")
                        elif tag in _NUMBER_BYTES:
                            r.take(_NUMBER_BYTES[tag])
                        else:
                            raise InvalidDoc("only numbers allowed")
                else:  # embeds, binary, nested types, subdocuments
                    raise InvalidDoc("unsupported content")
            clock += length
            if not length or clock >= _MAX_INT:
                raise InvalidDoc("bad struct length")
    deletes = []
    for _ in range(r.uint()):
        client = r.uint()
        for _ in range(r.uint()):
            start, length = r.uint(), r.uint()
            deletes.append((client, start + length))
    if r.pos != len(raw):
        raise InvalidDoc("trailing bytes")
    return deletes

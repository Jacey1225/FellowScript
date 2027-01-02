"""The one HTML <-> CRDT-runs conversion for live notes (server owned).

A body is a list of ``(text, attrs)`` runs; ``attrs`` uses only the keys of
docs/architecture/collab-notes-protocol.md section 2 (``b i u s h`` True,
``c`` "#rrggbb[aa]"), and a line break is ``\\n``.

``html_to_runs`` accepts everything the editors and the AI normalizer have
stored: plain text with newlines, web ``contentEditable`` markup (div/p blocks,
``<font color>``, styled spans) and the iOS serializer's output. ``runs_to_html``
emits the iOS serializer's shape (``<b> <em> <u> <s> <mark> <span style="color">
<br>``), all text escaped, so ``html_to_runs(runs_to_html(r)) == r``.
Shared round-trip cases: api/tests/data/collab_html_fixtures.json.
"""
from __future__ import annotations

import re
from html.parser import HTMLParser

ATTR_KEYS = ("b", "i", "u", "s", "h", "c")
COLOR_RE = re.compile(r"#[0-9a-f]{6}(?:[0-9a-f]{2})?")

_TAG_ATTR = {"b": "b", "strong": "b", "i": "i", "em": "i", "u": "u", "s": "s", "strike": "s",
             "del": "s", "mark": "h"}
_BLOCK = frozenset({"div", "p", "li", "ul", "ol", "tr", "table", "blockquote", "pre", "section",
                    "article", "header", "footer", "h1", "h2", "h3", "h4", "h5", "h6"})
_SKIP = frozenset({"script", "style", "noscript", "template", "iframe", "object", "head", "title"})
_VOID = frozenset({"br", "img", "hr", "input", "meta", "link", "area", "base", "col", "embed",
                   "source", "track", "wbr", "param"})
_NAMED = {"white": "#ffffff", "black": "#000000", "red": "#ff0000", "green": "#008000",
          "blue": "#0000ff", "yellow": "#ffff00", "orange": "#ffa500", "purple": "#800080",
          "gray": "#808080", "grey": "#808080", "gold": "#ffd700", "pink": "#ffc0cb"}


def parse_color(value: str | None) -> str | None:
    """CSS color -> lowercase ``#rrggbb[aa]``, or None if unsupported/transparent."""
    if not value:
        return None
    v = value.strip().lower()
    v = _NAMED.get(v, v)
    if v.startswith("#"):
        h = v[1:]
        if len(h) in (3, 4):
            h = "".join(ch * 2 for ch in h)
        v = "#" + h
        if not COLOR_RE.fullmatch(v):
            return None
    else:
        m = re.fullmatch(r"rgba?\(\s*([\d.]+)[\s,]+([\d.]+)[\s,]+([\d.]+)(?:\s*[,/]\s*([\d.]+%?))?\s*\)", v)
        if not m:
            return None
        try:
            rgb = [min(255, max(0, round(float(x)))) for x in m.group(1, 2, 3)]
            alpha = m.group(4)
            a = 1.0 if alpha is None else (float(alpha[:-1]) / 100 if alpha.endswith("%") else float(alpha))
        except ValueError:
            return None
        v = "#%02x%02x%02x" % tuple(rgb)
        if a < 1:
            v += "%02x" % min(255, max(0, round(a * 255)))
    if len(v) == 9:
        if v.endswith("00"):
            return None
        if v.endswith("ff"):
            v = v[:7]
    return v


def _style_attrs(style: str) -> dict:
    out: dict = {}
    for decl in style.split(";"):
        name, _, value = decl.partition(":")
        name, value = name.strip().lower(), value.strip().lower()
        if name == "color":
            color = parse_color(value)
            if color:
                out["c"] = color
        elif name == "background-color":
            if parse_color(value):
                out["h"] = True
        elif name == "font-weight" and (value.startswith("bold") or value in ("600", "700", "800", "900")):
            out["b"] = True
        elif name == "font-style" and value == "italic":
            out["i"] = True
        elif name in ("text-decoration", "text-decoration-line"):
            if "underline" in value:
                out["u"] = True
            if "line-through" in value:
                out["s"] = True
    return out


def merge_runs(runs) -> list[tuple[str, dict]]:
    out: list[tuple[str, dict]] = []
    for text, attrs in runs:
        if not text:
            continue
        if out and out[-1][1] == attrs:
            out[-1] = (out[-1][0] + text, attrs)
        else:
            out.append((text, dict(attrs)))
    return out


# Only this many innermost open tags are looked at: unbounded nesting is quadratic.
_MAX_NESTING = 64


class _Parser(HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.runs: list[tuple[str, dict]] = []
        self.stack: list[tuple[str, dict]] = []
        self.skip = 0
        self.need_break = False
        self.trailing_br = False
        self.depth = 0
        self.last_char = ""

    def _attrs(self) -> dict:
        out: dict = {}
        for _, a in self.stack[-_MAX_NESTING:]:
            out.update(a)
        return out

    def _emit(self, text: str, attrs: dict) -> None:
        if self.need_break:
            self.need_break = False
            self.runs.append(("\n", {}))
            self.last_char = "\n"
        if text:
            self.runs.append((text, attrs))
            self.last_char = text[-1]
        self.trailing_br = False

    def handle_starttag(self, tag, attrs):
        if tag in _SKIP:
            self.skip += 1
            return
        if self.skip:
            return
        if tag == "br":
            self._emit("\n", self._attrs())
            self.trailing_br = True
            return
        if tag in _BLOCK:
            if self.need_break:
                self._emit("", {})
            elif self.last_char not in ("", "\n"):
                self._emit("\n", {})
            self.depth += 1
            self.trailing_br = False
        if tag in _VOID:
            return
        a = dict((k, v or "") for k, v in attrs)
        delta: dict = {}
        if tag in _TAG_ATTR:
            delta[_TAG_ATTR[tag]] = True
        if tag == "font":
            color = parse_color(a.get("color"))
            if color:
                delta["c"] = color
        delta.update(_style_attrs(a.get("style", "")))
        self.stack.append((tag, delta))

    def handle_endtag(self, tag):
        if tag in _SKIP:
            self.skip = max(0, self.skip - 1)
            return
        if self.skip or tag in _VOID:
            return
        for i in range(len(self.stack) - 1, max(-1, len(self.stack) - 1 - _MAX_NESTING), -1):
            if self.stack[i][0] == tag:
                del self.stack[i]
                break
        if tag in _BLOCK and self.depth:
            # A <br> that ends a block is the editor's placeholder, not a line.
            if self.trailing_br:
                self.runs.pop()
                self.last_char = self.runs[-1][0][-1] if self.runs else ""
                self.trailing_br = False
            self.depth -= 1
            self.need_break = True

    def handle_data(self, data):
        if self.skip:
            return
        data = data.replace("\r\n", "\n").replace("\r", "\n").replace("\x00", "")
        if data:
            self._emit(data, self._attrs())


def html_to_runs(source: str | None) -> list[tuple[str, dict]]:
    parser = _Parser()
    parser.feed(source or "")
    parser.close()
    return merge_runs(parser.runs)


def plain_text(runs) -> str:
    return "".join(t for t, _ in runs)


def _escape(text: str) -> str:
    return text.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


def _css_color(c: str) -> str:
    if len(c) == 7:
        return c
    r, g, b, a = (int(c[i:i + 2], 16) for i in (1, 3, 5, 7))
    return f"rgba({r},{g},{b},{a / 255:.3f})"


def runs_to_html(runs) -> str:
    out: list[str] = []
    for text, attrs in merge_runs(runs):
        seg = _escape(text)
        for sep in ("\r\n", "\r", "\n", "\u2028", "\u2029"):
            seg = seg.replace(sep, "<br>")
        color = attrs.get("c")
        if color:
            seg = f'<span style="color:{_css_color(color)}">{seg}</span>'
        for key, tag in (("h", "mark"), ("s", "s"), ("u", "u"), ("i", "em"), ("b", "b")):
            if attrs.get(key):
                seg = f"<{tag}>{seg}</{tag}>"
        out.append(seg)
    return "".join(out)

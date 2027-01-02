// The live-note body model on the web: a list of [text, attrs] runs, as in
// docs/architecture/collab-notes-protocol.md section 2, and the conversions
// between it, the editor DOM, stored HTML and a Yjs document. The HTML rules
// mirror api/backend/interactions/collab_html.py (shared fixtures:
// api/tests/data/collab_html_fixtures.json). All indices are UTF-16 units.
import * as Y from 'yjs';

export const ATTR_KEYS = ['b', 'i', 'u', 's', 'h', 'c'];

const TAG_ATTR = { B: 'b', STRONG: 'b', I: 'i', EM: 'i', U: 'u', S: 's', STRIKE: 's', DEL: 's', MARK: 'h' };
const BLOCK = new Set(['DIV', 'P', 'LI', 'UL', 'OL', 'TR', 'TABLE', 'BLOCKQUOTE', 'PRE', 'SECTION',
  'ARTICLE', 'HEADER', 'FOOTER', 'H1', 'H2', 'H3', 'H4', 'H5', 'H6']);
const SKIP = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT', 'TEMPLATE', 'IFRAME', 'OBJECT', 'HEAD', 'TITLE']);
const NAMED = { white: '#ffffff', black: '#000000', red: '#ff0000', green: '#008000', blue: '#0000ff',
  yellow: '#ffff00', orange: '#ffa500', purple: '#800080', gray: '#808080', grey: '#808080',
  gold: '#ffd700', pink: '#ffc0cb' };

const hex2 = (n) => Math.min(255, Math.max(0, Math.round(n))).toString(16).padStart(2, '0');

export function parseColor(value) {
  if (!value) return null;
  let v = String(value).trim().toLowerCase();
  v = NAMED[v] || v;
  if (v.startsWith('#')) {
    let h = v.slice(1);
    if (h.length === 3 || h.length === 4) h = [...h].map((c) => c + c).join('');
    v = `#${h}`;
    if (!/^#[0-9a-f]{6}([0-9a-f]{2})?$/.test(v)) return null;
  } else {
    const m = /^rgba?\(\s*([\d.]+)[\s,]+([\d.]+)[\s,]+([\d.]+)(?:\s*[,/]\s*([\d.]+%?))?\s*\)$/.exec(v);
    if (!m) return null;
    const a = m[4] === undefined ? 1 : m[4].endsWith('%') ? parseFloat(m[4]) / 100 : parseFloat(m[4]);
    v = `#${hex2(+m[1])}${hex2(+m[2])}${hex2(+m[3])}`;
    if (a < 1) v += hex2(a * 255);
  }
  if (v.length === 9) {
    if (v.endsWith('00')) return null;
    if (v.endsWith('ff')) v = v.slice(0, 7);
  }
  return v;
}

const sameAttrs = (a, b) => ATTR_KEYS.every((k) => (a[k] || null) === (b[k] || null));

export function mergeRuns(runs) {
  const out = [];
  for (const [text, attrs] of runs) {
    if (!text) continue;
    const last = out[out.length - 1];
    if (last && sameAttrs(last[1], attrs)) last[0] += text;
    else out.push([text, { ...attrs }]);
  }
  return out;
}

export const plainText = (runs) => runs.map((r) => r[0]).join('');
export const runsEqual = (a, b) => {
  const x = mergeRuns(a);
  const y = mergeRuns(b);
  return x.length === y.length && x.every((r, i) => r[0] === y[i][0] && sameAttrs(r[1], y[i][1]));
};

// Attributes an element adds to (or removes from) the ones it inherits.
function elementAttrs(el, inherited) {
  const out = { ...inherited };
  const tag = el.tagName;
  if (TAG_ATTR[tag]) out[TAG_ATTR[tag]] = true;
  if (tag === 'FONT') {
    const c = parseColor(el.getAttribute('color'));
    if (c) out.c = c;
  }
  const style = el.style;
  if (style && el.getAttribute('style')) {
    const color = parseColor(style.color);
    if (color) out.c = color;
    if (parseColor(style.backgroundColor)) out.h = true;
    const weight = style.fontWeight;
    if (weight === 'bold' || weight === 'bolder' || Number(weight) >= 600) out.b = true;
    else if (weight === 'normal' || weight === '400') delete out.b;
    if (style.fontStyle === 'italic') out.i = true;
    else if (style.fontStyle === 'normal') delete out.i;
    const deco = `${style.textDecoration || ''} ${style.textDecorationLine || ''}`;
    if (deco.includes('underline')) out.u = true;
    if (deco.includes('line-through')) out.s = true;
  }
  return out;
}

/**
 * Walk a DOM subtree into runs, with the model offset of every text node and
 * line break so a caret can be mapped both ways. `editor` is true for the live
 * editor, where a line break we rendered carries data-nl and any other <br> at
 * the very end is the browser's placeholder.
 */
export function readDom(root, { editor = false } = {}) {
  const runs = [];
  const segments = [];
  let length = 0;
  let last = '';
  let needBreak = false;
  let trailingBr = null;

  const push = (text, attrs, node) => {
    if (needBreak) {
      needBreak = false;
      runs.push(['\n', {}]);
      length += 1;
      last = '\n';
    }
    if (node) segments.push({ node, start: length, length: text.length });
    if (text) {
      runs.push([text, attrs]);
      length += text.length;
      last = text[text.length - 1];
    }
    trailingBr = null;
  };
  const popBreak = () => {
    runs.pop();
    segments.pop();
    length -= 1;
    const prev = runs[runs.length - 1];
    last = prev ? prev[0][prev[0].length - 1] : '';
    trailingBr = null;
  };

  const walk = (node, attrs, depth) => {
    for (const child of node.childNodes) {
      if (child.nodeType === 3) {
        const data = child.nodeValue.replace(/\r\n?/g, '\n').replace(/\0/g, '');
        if (data) push(data, attrs, child);
        continue;
      }
      if (child.nodeType !== 1 || SKIP.has(child.tagName)) continue;
      const tag = child.tagName;
      if (tag === 'BR') {
        if (editor && child.hasAttribute('data-ph')) continue;
        push('\n', attrs, child);
        trailingBr = child;
        continue;
      }
      const block = BLOCK.has(tag);
      if (block) {
        if (needBreak) push('', {});
        else if (last !== '' && last !== '\n') push('\n', {});
        trailingBr = null;
      }
      walk(child, elementAttrs(child, attrs), depth + (block ? 1 : 0));
      if (block) {
        if (trailingBr) popBreak();
        needBreak = true;
      }
    }
  };
  walk(root, {}, 0);
  if (editor && trailingBr && !trailingBr.hasAttribute('data-nl')) popBreak();
  return { runs: mergeRuns(runs), segments, length };
}

// DOMParser builds an inert document: nothing in the markup runs or loads.
export function htmlToRuns(html) {
  const doc = new DOMParser().parseFromString(`<body>${html || ''}</body>`, 'text/html');
  return readDom(doc.body).runs;
}

const escapeText = (t) => t.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');

function cssColor(c) {
  if (c.length === 7) return c;
  const [r, g, b, a] = [1, 3, 5, 7].map((i) => parseInt(c.slice(i, i + 2), 16));
  return `rgba(${r},${g},${b},${(a / 255).toFixed(3)})`;
}

// Same shape the server materialises, so the character counter matches it.
export function runsToHtml(runs) {
  return mergeRuns(runs).map(([text, attrs]) => {
    let seg = escapeText(text).replace(/\r\n|\r|\n|\u2028|\u2029/g, '<br>');
    if (attrs.c) seg = `<span style="color:${cssColor(attrs.c)}">${seg}</span>`;
    for (const [key, tag] of [['h', 'mark'], ['s', 's'], ['u', 'u'], ['i', 'em'], ['b', 'b']]) {
      if (attrs[key]) seg = `<${tag}>${seg}</${tag}>`;
    }
    return seg;
  }).join('');
}

// Rebuild the editor DOM from runs with createElement/textContent only.
export function renderRuns(root, runs) {
  const doc = root.ownerDocument;
  const frag = doc.createDocumentFragment();
  for (const [text, attrs] of mergeRuns(runs)) {
    let parent = frag;
    const wrap = (el) => { parent.appendChild(el); parent = el; };
    for (const [key, tag] of [['b', 'b'], ['i', 'em'], ['u', 'u'], ['s', 's'], ['h', 'mark']]) {
      if (attrs[key]) wrap(doc.createElement(tag));
    }
    if (attrs.c) {
      const span = doc.createElement('span');
      span.style.color = cssColor(attrs.c);
      wrap(span);
    }
    text.split('\n').forEach((line, i) => {
      if (i) {
        const br = doc.createElement('br');
        br.setAttribute('data-nl', '');
        parent.appendChild(br);
      }
      if (line) parent.appendChild(doc.createTextNode(line));
    });
  }
  if (plainText(runs).endsWith('\n')) {
    const br = doc.createElement('br');
    br.setAttribute('data-ph', '');
    frag.appendChild(br);
  }
  root.replaceChildren(frag);
}

// ── Caret mapping ────────────────────────────────────────────────────────────

function offsetOfPoint(root, segments, length, container, offset) {
  if (container.nodeType === 3) {
    const seg = segments.find((s) => s.node === container);
    if (seg) return seg.start + Math.min(offset, seg.length);
  }
  const range = root.ownerDocument.createRange();
  range.setStart(container, offset);
  range.collapse(true);
  for (const seg of segments) {
    // First mapped node that starts at or after the point.
    const probe = root.ownerDocument.createRange();
    probe.selectNode(seg.node);
    if (range.compareBoundaryPoints(Range.START_TO_START, probe) <= 0) return seg.start;
  }
  return length;
}

export function getSelectionOffsets(root) {
  const sel = root.ownerDocument.defaultView.getSelection();
  if (!sel || !sel.rangeCount || !sel.anchorNode || !root.contains(sel.anchorNode) || !root.contains(sel.focusNode)) return null;
  const { segments, length } = readDom(root, { editor: true });
  return {
    anchor: offsetOfPoint(root, segments, length, sel.anchorNode, sel.anchorOffset),
    focus: offsetOfPoint(root, segments, length, sel.focusNode, sel.focusOffset),
  };
}

function pointAt(root, segments, offset) {
  for (const seg of segments) {
    const end = seg.start + seg.length;
    if (seg.node.nodeType === 3 && offset >= seg.start && offset <= end) return [seg.node, offset - seg.start];
    if (seg.node.nodeType === 1 && offset <= seg.start) {
      return [seg.node.parentNode, [...seg.node.parentNode.childNodes].indexOf(seg.node)];
    }
  }
  const ph = root.querySelector('br[data-ph]');
  return ph ? [root, [...root.childNodes].indexOf(ph)] : [root, root.childNodes.length];
}

export function setSelectionOffsets(root, { anchor, focus }) {
  const sel = root.ownerDocument.defaultView.getSelection();
  if (!sel) return;
  const { segments } = readDom(root, { editor: true });
  const a = pointAt(root, segments, anchor);
  const f = pointAt(root, segments, focus);
  if (sel.setBaseAndExtent) sel.setBaseAndExtent(a[0], a[1], f[0], f[1]);
}

// ── Diffing and the Yjs document ─────────────────────────────────────────────

const isHigh = (c) => c >= 0xd800 && c <= 0xdbff;
const isLow = (c) => c >= 0xdc00 && c <= 0xdfff;

// One replaced span between two strings, never splitting a surrogate pair.
// `caret` (an offset in `next`) decides where a repeated character was typed.
export function diffText(prev, next, caret = null) {
  let suffix = 0;
  let prefix = 0;
  const maxSuffix = Math.min(prev.length, next.length, caret == null ? Infinity : next.length - caret);
  if (caret != null) {
    while (suffix < maxSuffix && prev[prev.length - 1 - suffix] === next[next.length - 1 - suffix]) suffix += 1;
  }
  const maxPrefix = Math.min(prev.length, next.length) - suffix;
  while (prefix < maxPrefix && prev[prefix] === next[prefix]) prefix += 1;
  if (caret == null) {
    while (suffix < Math.min(prev.length, next.length) - prefix
      && prev[prev.length - 1 - suffix] === next[next.length - 1 - suffix]) suffix += 1;
  }
  if (prefix > 0 && isHigh(next.charCodeAt(prefix - 1))) prefix -= 1;
  if (suffix > 0 && isLow(next.charCodeAt(next.length - suffix))) suffix -= 1;
  return { start: prefix, remove: prev.length - prefix - suffix, insert: next.slice(prefix, next.length - suffix) };
}

const fullAttrs = (attrs) => Object.fromEntries(ATTR_KEYS.map((k) => [k, attrs[k] || null]));

export function bodyRuns(doc) {
  return mergeRuns(doc.getText('body').toDelta()
    .filter((op) => typeof op.insert === 'string')
    .map((op) => [op.insert, op.attributes || {}]));
}

function attrsByUnit(runs) {
  const out = [];
  for (const [text, attrs] of runs) for (let i = 0; i < text.length; i += 1) out.push(attrs);
  return out;
}

export function writeBody(ytext, prevRuns, nextRuns, caret = null) {
  const prev = plainText(prevRuns);
  const next = plainText(nextRuns);
  const { start, remove, insert } = diffText(prev, next, caret);
  const prevAttrs = attrsByUnit(prevRuns);
  const nextAttrs = attrsByUnit(nextRuns);
  if (remove) ytext.delete(start, remove);
  let at = start;
  while (at < start + insert.length) {
    let end = at + 1;
    while (end < start + insert.length && sameAttrs(nextAttrs[end], nextAttrs[at])) end += 1;
    ytext.insert(at, next.slice(at, end), fullAttrs(nextAttrs[at]));
    at = end;
  }
  // Formatting changes on the text that stayed.
  const shift = insert.length - remove;
  const before = (i) => (i < start ? prevAttrs[i] : i >= start + insert.length ? prevAttrs[i - shift] : null);
  let i = 0;
  while (i < next.length) {
    const old = before(i);
    if (!old || sameAttrs(old, nextAttrs[i])) { i += 1; continue; }
    let end = i + 1;
    while (end < next.length && before(end) && !sameAttrs(before(end), nextAttrs[end])
      && sameAttrs(nextAttrs[end], nextAttrs[i])) end += 1;
    ytext.format(i, end - i, fullAttrs(nextAttrs[i]));
    i = end;
  }
}

export function writeTitle(ytext, title, caret = null) {
  const { start, remove, insert } = diffText(ytext.toString(), title.replace(/[\r\n]+/g, ' '), caret);
  if (remove) ytext.delete(start, remove);
  if (insert) ytext.insert(start, insert);
}

export const verseKey = ([book, chapter, verse]) => `${book}|${chapter}|${verse}`;

export function readVerses(doc) {
  return [...doc.getMap('verses').entries()]
    .sort((a, b) => (Number(a[1]) - Number(b[1])) || (a[0] < b[0] ? -1 : 1))
    .map(([key]) => {
      const [book, chapter, verse] = key.split('|');
      const num = (s) => (/^\d+$/.test(s) ? Number(s) : s);
      return [book, num(chapter), num(verse)];
    });
}

export function writeVerses(map, verses) {
  const keys = verses.map(verseKey);
  for (const key of [...map.keys()]) if (!keys.includes(key)) map.delete(key);
  let max = Math.max(0, ...[...map.values()].map(Number));
  for (const key of keys) {
    if (map.has(key)) continue;
    max += 1;
    map.set(key, max);
  }
}

export function readContent(doc) {
  return { title: doc.getText('title').toString(), runs: bodyRuns(doc), verses: readVerses(doc) };
}

export function writeContent(doc, content, origin) {
  doc.transact(() => {
    writeTitle(doc.getText('title'), content.title);
    writeBody(doc.getText('body'), bodyRuns(doc), content.runs);
    writeVerses(doc.getMap('verses'), content.verses);
  }, origin);
}

export function cloneDoc(doc) {
  const next = new Y.Doc();
  Y.applyUpdate(next, Y.encodeStateAsUpdate(doc));
  return next;
}

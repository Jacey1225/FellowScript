// The Yjs side of iOS live group notes, run in JavaScriptCore
// (docs/architecture/collab-notes-protocol.md). Rebuild with ./build.sh.
import * as Y from 'yjs'

let doc, body, title, verses, history, delta

const ABC = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'
const b64 = (a) => {
  let s = ''
  for (let i = 0; i < a.length; i += 3) {
    const n = (a[i] << 16) | ((a[i + 1] || 0) << 8) | (a[i + 2] || 0)
    s += ABC[n >> 18] + ABC[(n >> 12) & 63] +
      (i + 1 < a.length ? ABC[(n >> 6) & 63] : '=') + (i + 2 < a.length ? ABC[n & 63] : '=')
  }
  return s
}
const unb64 = (s) => {
  const t = s.replace(/=+$/, '')
  const a = new Uint8Array((t.length * 3) >> 2)
  let n = 0, bits = 0, j = 0
  for (let i = 0; i < t.length; i++) {
    n = ((n << 6) | ABC.indexOf(t[i])) & 0xffffff
    bits += 6
    if (bits >= 8) { bits -= 8; a[j++] = (n >> bits) & 255 }
  }
  return a
}

const KEYS = ['b', 'i', 'u', 's', 'h', 'c']
const allKeys = (style) => Object.fromEntries(KEYS.map((k) => [k, style && style[k] ? style[k] : null]))

// Never split a surrogate pair: move an index back to a scalar boundary.
const snap = (str, i, up) => {
  i = Math.max(0, Math.min(i, str.length))
  const c = str.charCodeAt(i)
  if (i > 0 && c >= 0xdc00 && c <= 0xdfff) return up ? i + 1 : i - 1
  return i
}
const range = (text, at, len) => {
  const s = text.toString()
  const from = snap(s, at, false)
  return [from, snap(s, at + len, true) - from]
}

globalThis.YB = {
  init(clientId) {
    doc = new Y.Doc()
    doc.clientID = clientId
    body = doc.getText('body')
    title = doc.getText('title')
    verses = doc.getMap('verses')
    history = new Y.UndoManager([body, title], { trackedOrigins: new Set(['local']) })
    body.observe((e) => { if (e.transaction.origin !== 'local') delta = e.delta })
  },
  apply(u) {
    return YB.observed(() => {
      // yjs picks a new client id when a remote update carries this one (a
      // restored document); Swift and the server know us by the id from init.
      const id = doc.clientID
      Y.applyUpdate(doc, unb64(u), 'remote')
      doc.clientID = id
    })
  },
  canUndo(redo) { return (redo ? history.redoStack : history.undoStack).length > 0 },
  undo(redo) { return YB.observed(() => (redo ? history.redo() : history.undo())) },
  observed(run) {
    delta = []
    const t = title.toString(), v = JSON.stringify(YB.verseList())
    run()
    return JSON.stringify({ delta, title: title.toString() !== t, verses: JSON.stringify(YB.verseList()) !== v })
  },
  edit(json) {
    doc.transact(() => {
      for (const op of JSON.parse(json)) {
        if (op.insert !== undefined) {
          body.insert(snap(body.toString(), op.at, false), op.insert, allKeys(op.attributes))
        } else {
          const [from, len] = range(body, op.at, op.len)
          if (!len) continue
          if (op.attributes) body.format(from, len, op.attributes)
          else body.delete(from, len)
        }
      }
    }, 'local')
  },
  setTitle(next) {
    const old = title.toString()
    if (old === next) return false
    let p = 0, s = 0
    while (p < old.length && p < next.length && old[p] === next[p]) p++
    while (s < old.length - p && s < next.length - p && old[old.length - 1 - s] === next[next.length - 1 - s]) s++
    p = snap(old, p, false)
    const end = snap(old, old.length - s, true)
    s = old.length - end
    doc.transact(() => {
      if (end > p) title.delete(p, end - p)
      const add = next.slice(p, next.length - s)
      if (add) title.insert(p, add)
    }, 'local')
    return true
  },
  addVerse(key) {
    if (verses.has(key)) return false
    const top = Math.max(0, ...Array.from(verses.values(), Number))
    doc.transact(() => verses.set(key, top + 1), 'local')
    return true
  },
  removeVerse(key) {
    if (!verses.has(key)) return false
    doc.transact(() => verses.delete(key), 'local')
    return true
  },
  verseList() {
    return Array.from(verses.entries())
      .sort((a, b) => Number(a[1]) - Number(b[1]) || (a[0] < b[0] ? -1 : 1))
      .map((e) => e[0])
  },
  verses() { return JSON.stringify(YB.verseList()) },
  body() { return JSON.stringify(body.toDelta()) },
  title() { return title.toString() },
  stateVector() { return b64(Y.encodeStateVector(doc)) },
  state() { return b64(Y.encodeStateAsUpdate(doc)) },
  clock() { return Y.getState(doc.store, doc.clientID) },
  // Everything of this client's own the server has not acknowledged, plus the delete set.
  since(acked) {
    const sv = Y.decodeStateVector(Y.encodeStateVector(doc))
    sv.set(doc.clientID, acked)
    return b64(Y.encodeStateAsUpdate(doc, Y.encodeStateVector(sv)))
  },
  // Text this user typed that was never acknowledged and is still in the note.
  unsent(acked) {
    const of = (text) => {
      let out = ''
      for (let it = text._start; it; it = it.right) {
        if (it.deleted || it.id.client !== doc.clientID || !it.content.str) continue
        const skip = Math.max(0, acked - it.id.clock)
        out += it.content.str.slice(skip)
      }
      return out
    }
    return [of(title), of(body)].filter(Boolean).join('\n')
  },
}

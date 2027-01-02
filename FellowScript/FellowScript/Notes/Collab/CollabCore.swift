// CollabCore.swift — the document side of live group notes, with no UI in it:
// the flat styled-run model of docs/architecture/collab-notes-protocol.md, the
// local-edit diff, and the yjs document running in JavaScriptCore.

import Foundation
import JavaScriptCore
import Security

/// The six body attributes of the protocol. `c` is "#rrggbb" or "#rrggbbaa".
struct NoteStyle: Equatable {
    var b = false, i = false, u = false, s = false, h = false
    var c: String? = nil

    init(b: Bool = false, i: Bool = false, u: Bool = false, s: Bool = false, h: Bool = false, c: String? = nil) {
        self.b = b; self.i = i; self.u = u; self.s = s; self.h = h; self.c = c
    }

    init(_ attributes: [String: Any]?) {
        b = attributes?["b"] as? Bool ?? false
        i = attributes?["i"] as? Bool ?? false
        u = attributes?["u"] as? Bool ?? false
        s = attributes?["s"] as? Bool ?? false
        h = attributes?["h"] as? Bool ?? false
        c = attributes?["c"] as? String
    }

    var attributes: [String: Any] {
        var out: [String: Any] = [:]
        if b { out["b"] = true }
        if i { out["i"] = true }
        if u { out["u"] = true }
        if s { out["s"] = true }
        if h { out["h"] = true }
        if let c { out["c"] = c }
        return out
    }

    /// Keys that differ from `old`; a removed one is null.
    func changes(from old: NoteStyle) -> [String: Any] {
        var out: [String: Any] = [:]
        if b != old.b { out["b"] = b ? true : NSNull() }
        if i != old.i { out["i"] = i ? true : NSNull() }
        if u != old.u { out["u"] = u ? true : NSNull() }
        if s != old.s { out["s"] = s ? true : NSNull() }
        if h != old.h { out["h"] = h ? true : NSNull() }
        if c != old.c { out["c"] = c.map { $0 as Any } ?? NSNull() }
        return out
    }
}

struct NoteTextRun: Equatable {
    var text: String
    var style = NoteStyle()
}

extension Array where Element == NoteTextRun {
    var plainText: String { map(\.text).joined() }

    /// Same tag set the server materialises; used to show a live document in the reader.
    var html: String {
        map { run in
            var out = run.text
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
                .replacingOccurrences(of: "\n", with: "<br>")
            let st = run.style
            if let c = st.c { out = "<span style=\"color:\(c)\">\(out)</span>" }
            if st.h { out = "<mark>\(out)</mark>" }
            if st.s { out = "<s>\(out)</s>" }
            if st.u { out = "<u>\(out)</u>" }
            if st.i { out = "<em>\(out)</em>" }
            if st.b { out = "<b>\(out)</b>" }
            return out
        }.joined()
    }

    /// One style per UTF-16 unit.
    var unitStyles: [NoteStyle] {
        flatMap { Array<NoteStyle>(repeating: $0.style, count: $0.text.utf16.count) }
    }
}

/// One step of a local edit, applied in order. Indices are UTF-16 code units.
enum NoteEditOp: Equatable {
    case delete(at: Int, length: Int)
    case insert(at: Int, text: String, style: NoteStyle)
    case format(at: Int, length: Int, changes: [String: String])

    var json: [String: Any] {
        switch self {
        case let .delete(at, length): return ["at": at, "len": length]
        case let .insert(at, text, style): return ["at": at, "insert": text, "attributes": style.attributes]
        case let .format(at, length, changes):
            var attributes: [String: Any] = [:]
            for (key, value) in changes {
                if value.isEmpty { attributes[key] = NSNull() }
                else if key == "c" { attributes[key] = value }
                else { attributes[key] = true }
            }
            return ["at": at, "len": length, "attributes": attributes]
        }
    }
}

enum NoteTextDiff {
    /// Length of the common head and tail of two UTF-16 buffers. `caret` (in
    /// `new`) keeps an insert of a repeated character where it was typed.
    static func bounds(old: [UInt16], new: [UInt16], caret: Int?) -> (head: Int, tail: Int) {
        let limit = min(old.count, new.count)
        let tailLimit = caret.map { max(0, min(limit, new.count - $0)) } ?? limit
        var tail = 0
        while tail < tailLimit, old[old.count - 1 - tail] == new[new.count - 1 - tail] { tail += 1 }
        var head = 0
        while head < limit - tail, old[head] == new[head] { head += 1 }
        // Never split a surrogate pair.
        if head > 0, (0xD800...0xDBFF).contains(old[head - 1]) { head -= 1 }
        if tail > 0, (0xDC00...0xDFFF).contains(old[old.count - tail]) { tail -= 1 }
        return (head, tail)
    }

    static func ops(old: [NoteTextRun], new: [NoteTextRun], caret: Int?) -> [NoteEditOp] {
        let a = Array(old.plainText.utf16), b = Array(new.plainText.utf16)
        let (head, tail) = bounds(old: a, new: b, caret: caret)
        let before = old.unitStyles, after = new.unitStyles
        var ops: [NoteEditOp] = []
        if a.count - head - tail > 0 { ops.append(.delete(at: head, length: a.count - head - tail)) }

        var start = head
        while start < b.count - tail {
            var end = start + 1
            while end < b.count - tail, after[end] == after[start] { end += 1 }
            ops.append(.insert(at: start, text: String(decoding: b[start..<end], as: UTF16.self), style: after[start]))
            start = end
        }

        // Formatting changes on the untouched head and tail.
        func change(_ index: Int) -> [String: String] {
            let previous = index < head ? before[index] : before[index - b.count + a.count]
            return after[index].changes(from: previous).mapValues { value in
                value is NSNull ? "" : (value as? String ?? "1")
            }
        }
        for segment in [0..<head, (b.count - tail)..<b.count] {
            var at = segment.lowerBound
            while at < segment.upperBound {
                let changes = change(at)
                var end = at + 1
                while end < segment.upperBound, change(end) == changes { end += 1 }
                if !changes.isEmpty { ops.append(.format(at: at, length: end - at, changes: changes)) }
                at = end
            }
        }
        return ops
    }
}

/// What a remote update did to the body, in document order (a yjs delta).
enum NoteDeltaOp {
    case retain(Int, changes: [String: Any]?)
    case insert(String, NoteStyle)
    case delete(Int)
}

struct NoteRemoteChange {
    var body: [NoteDeltaOp]
    var titleChanged: Bool
    var versesChanged: Bool
}

enum CollabError: Error { case bridge(String) }

/// A verse tag as the protocol keys it: "<book>|<chapter>|<verse>".
struct CollabVerse: Equatable, Codable {
    var book: String
    var chapter: Int
    var verse: Int

    var key: String { "\(book)|\(chapter)|\(verse)" }
    var label: String { "\(book) \(chapter):\(verse)" }

    init(book: String, chapter: Int, verse: Int) {
        self.book = book; self.chapter = chapter; self.verse = verse
    }

    init?(key: String) {
        let parts = key.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count == 3, let c = Int(parts[1]), let v = Int(parts[2]) else { return nil }
        self.init(book: String(parts[0]), chapter: c, verse: v)
    }
}

/// One yjs document in its own JSContext. Used from the main actor only.
final class CollabDocument {
    let clientID: UInt32
    private let context: JSContext
    private var api: JSValue
    private var failure: String? = nil

    static func newClientID() -> UInt32 { UInt32.random(in: 1...UInt32.max) }

    init(bundle source: String, clientID: UInt32 = CollabDocument.newClientID()) throws {
        guard let context = JSContext() else { throw CollabError.bridge("no JSContext") }
        self.context = context
        self.clientID = clientID
        api = JSValue(undefinedIn: context)
        context.exceptionHandler = { [weak self] _, exception in
            self?.failure = exception?.toString() ?? "unknown"
        }
        // JavaScriptCore has no crypto.getRandomValues; yjs will not load without it.
        let random: @convention(block) (JSValue) -> JSValue = { array in
            let count = Int(array.forProperty("length").toInt32())
            let size = Int(array.forProperty("BYTES_PER_ELEMENT").toInt32())
            var bytes = [UInt8](repeating: 0, count: max(0, count * size))
            _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            for index in 0..<count {
                var value: UInt64 = 0
                for byte in 0..<size { value |= UInt64(bytes[index * size + byte]) << (8 * byte) }
                array.setValue(Double(value), at: index)
            }
            return array
        }
        let crypto = JSValue(newObjectIn: context)!
        crypto.setObject(random, forKeyedSubscript: "getRandomValues" as NSString)
        context.setObject(crypto, forKeyedSubscript: "crypto" as NSString)
        context.evaluateScript(source)
        api = context.objectForKeyedSubscript("YB")
        try check()
        _ = try call("init", [NSNumber(value: clientID)])
    }

    private func check() throws {
        if let failure {
            self.failure = nil
            context.exception = nil
            throw CollabError.bridge(failure)
        }
    }

    @discardableResult
    private func call(_ name: String, _ arguments: [Any] = []) throws -> JSValue {
        let result = api.invokeMethod(name, withArguments: arguments)
        try check()
        guard let result else { throw CollabError.bridge(name) }
        return result
    }

    private func json(_ name: String, _ arguments: [Any] = []) -> Any? {
        guard let text = try? call(name, arguments).toString(), let data = text.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
    }

    func apply(_ update: String) throws -> NoteRemoteChange { try change("apply", [update]) }

    private func change(_ name: String, _ arguments: [Any]) throws -> NoteRemoteChange {
        guard let text = try call(name, arguments).toString(),
              let object = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
        else { throw CollabError.bridge(name) }
        let delta = (object["delta"] as? [[String: Any]] ?? []).compactMap { op -> NoteDeltaOp? in
            if let insert = op["insert"] as? String { return .insert(insert, NoteStyle(op["attributes"] as? [String: Any])) }
            if let n = op["retain"] as? Int { return .retain(n, changes: op["attributes"] as? [String: Any]) }
            if let n = op["delete"] as? Int { return .delete(n) }
            return nil
        }
        return NoteRemoteChange(body: delta, titleChanged: object["title"] as? Bool ?? false,
                                versesChanged: object["verses"] as? Bool ?? false)
    }

    func edit(_ ops: [NoteEditOp]) throws {
        guard !ops.isEmpty else { return }
        let data = try JSONSerialization.data(withJSONObject: ops.map(\.json))
        try call("edit", [String(decoding: data, as: UTF8.self)])
    }

    var body: [NoteTextRun] {
        (json("body") as? [[String: Any]] ?? []).compactMap { op in
            (op["insert"] as? String).map { NoteTextRun(text: $0, style: NoteStyle(op["attributes"] as? [String: Any])) }
        }
    }
    var title: String { (try? call("title").toString()) ?? "" }
    var verses: [CollabVerse] { (json("verses") as? [String] ?? []).compactMap { CollabVerse(key: $0) } }

    func setTitle(_ title: String) -> Bool { (try? call("setTitle", [title]).toBool()) ?? false }
    func addVerse(_ verse: CollabVerse) -> Bool { (try? call("addVerse", [verse.key]).toBool()) ?? false }
    func removeVerse(_ verse: CollabVerse) -> Bool { (try? call("removeVerse", [verse.key]).toBool()) ?? false }

    /// This user's own last step, or nil when there is none.
    func undo(redo: Bool) -> NoteRemoteChange? {
        guard (try? call("canUndo", [redo]).toBool()) == true else { return nil }
        return try? change("undo", [redo])
    }
    func canUndo(redo: Bool) -> Bool { (try? call("canUndo", [redo]).toBool()) ?? false }

    var stateVector: String { (try? call("stateVector").toString()) ?? "" }
    var state: String { (try? call("state").toString()) ?? "" }
    var clock: Int { Int((try? call("clock").toInt32()) ?? 0) }
    func update(since acked: Int) -> String { (try? call("since", [acked]).toString()) ?? "" }
    func unsentText(since acked: Int) -> String { (try? call("unsent", [acked]).toString()) ?? "" }
}

// NetworkService+VerseAsk.swift -- task 20261112-verse-ask-ai (step 5).
// One-shot per-verse question over the EXISTING Ask AI socket
// (/ask-ai/ws/{userId}); there is no second AI path. The frame is the usual
// {content} plus verse_context {reference, translation, text}. The server
// answers with ONE ephemeral frame (role assistant|error; nothing saved, no
// chat id), so this connects, sends, awaits that frame and closes.
//
// Throw-not-fabricate: every failure (offline, timeout, transport, server
// error frame, empty or unparseable reply) throws a VerseAskError. A reply is
// plain text and must be rendered as text only.

import Foundation

struct VerseAskContext: Equatable {
    let reference: String
    let translation: String
    let text: String

    var wireObject: [String: String] {
        ["reference": reference, "translation": translation, "text": text]
    }
}

enum VerseAskError: Error, Equatable {
    case offline
    case timeout
    case network
    case server(String)
    /// The free Ask AI allowance is used up (ask_ai_limit frame, task
    /// 20261209-ask-ai-free-usage-limit). Plain values so the nonisolated
    /// parser can build it; the view model turns it into a BlockedInfo.
    case askAiLimit(content: String, used: Int, limit: Int, resetsAt: String?, period: String?)
}

/// The answer plus the sources behind it (empty for older servers and for
/// ungrounded replies).
struct VerseAskReply: Equatable {
    let text: String
    var sources: [FSAgentSource] = []
}

enum VerseAskFrame {
    /// Parses the single reply frame. Throws on error frames, empty content or
    /// anything that is not a JSON object.
    nonisolated static func parse(_ text: String) throws -> String { try parseReply(text).text }

    nonisolated static func parseReply(_ text: String) throws -> VerseAskReply {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw VerseAskError.network
        }
        let content = (obj["content"] as? String) ?? ""
        if (obj["role"] as? String) == "error" {
            if (obj["code"] as? String) == "ask_ai_limit" {
                throw VerseAskError.askAiLimit(content: content, used: (obj["used"] as? Int) ?? 0,
                                               limit: (obj["limit"] as? Int) ?? 0,
                                               resetsAt: obj["resets_at"] as? String,
                                               period: obj["period"] as? String)
            }
            throw VerseAskError.server(content)
        }
        guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw VerseAskError.network
        }
        let obj2 = obj["sources"] ?? obj["citations"]
        return VerseAskReply(text: content, sources: FSAgentSource.clean(FSAgentSource.decodeList(obj2)))
    }

    /// Request frame sent on the socket.
    nonisolated static func request(question: String, context: VerseAskContext) throws -> String {
        let obj: [String: Any] = ["content": question, "verse_context": context.wireObject]
        let data = try JSONSerialization.data(withJSONObject: obj)
        guard let s = String(data: data, encoding: .utf8) else { throw VerseAskError.network }
        return s
    }
}

protocol VerseAskTransport {
    func askVerse(userId: String, question: String, context: VerseAskContext) async throws -> String
    /// Answer plus sources. Transports that only know the text get no sources.
    func askVerseReply(userId: String, question: String, context: VerseAskContext) async throws -> VerseAskReply
}

extension VerseAskTransport {
    func askVerseReply(userId: String, question: String, context: VerseAskContext) async throws -> VerseAskReply {
        VerseAskReply(text: try await askVerse(userId: userId, question: question, context: context))
    }
}

extension NetworkService: VerseAskTransport {
    static let verseAskTimeout: TimeInterval = 60

    func askVerse(userId: String, question: String, context: VerseAskContext) async throws -> String {
        try await askVerseReply(userId: userId, question: question, context: context).text
    }

    func askVerseReply(userId: String, question: String, context: VerseAskContext) async throws -> VerseAskReply {
        let frame = try VerseAskFrame.request(question: question, context: context)
        guard let url = URL(string: "\(wsBase)/ask-ai/ws/\(userId)") else { throw VerseAskError.network }
        let task = URLSession.shared.webSocketTask(with: url)
        task.resume()
        defer { task.cancel(with: .normalClosure, reason: nil) }
        do {
            return try await withThrowingTaskGroup(of: VerseAskReply.self) { group in
                group.addTask {
                    try await task.send(.string(frame))
                    switch try await task.receive() {
                    case .string(let s): return try VerseAskFrame.parseReply(s)
                    case .data(let d):
                        guard let s = String(data: d, encoding: .utf8) else { throw VerseAskError.network }
                        return try VerseAskFrame.parseReply(s)
                    @unknown default: throw VerseAskError.network
                    }
                }
                group.addTask {
                    try await Task.sleep(nanoseconds: UInt64(Self.verseAskTimeout * 1_000_000_000))
                    throw VerseAskError.timeout
                }
                defer { group.cancelAll() }
                guard let first = try await group.next() else { throw VerseAskError.network }
                return first
            }
        } catch let e as VerseAskError {
            throw e
        } catch is CancellationError {
            throw CancellationError()
        } catch let e as URLError where e.code == .notConnectedToInternet || e.code == .dataNotAllowed {
            throw VerseAskError.offline
        } catch {
            throw VerseAskError.network
        }
    }
}

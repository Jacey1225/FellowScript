// VerseAskViewModel.swift -- task 20261112-verse-ask-ai (step 5).
// State for one verse's Ask AI page in the verse action sheet. One question at a time; the
// answer is ephemeral (never saved). Errors are shown, never swallowed, and
// the typed question is kept so Try again resends it. Dismissing cancels any
// in-flight request, and a late reply is ignored.

import SwiftUI
import UIKit
import Combine

enum VerseAskCopy {
    static let generic = "Couldn't reach Ask AI just now. Try again in a moment."
    static let offline = "You're offline. Reconnect and try again."
    static let limit = "You've asked a lot today. Try again later."

    /// Warm, non-technical copy. Server text is already user-safe, except rate limiting.
    static func message(for error: Error) -> String {
        guard let e = error as? VerseAskError else { return generic }
        switch e {
        case .offline: return offline
        case .server(let m):
            if m.range(of: "too many|slow down|rate", options: [.regularExpression, .caseInsensitive]) != nil { return limit }
            return m.isEmpty ? generic : m
        case .timeout, .network: return generic
        // Free Ask AI allowance used: own copy with the local reset time, never
        // the rate-limit replacement above.
        case .askAiLimit(_, let used, let limit, let resetsAt, let period):
            return AskAiAllowance.limitMessage(
                AskAiAllowance.blockedInfo(used: used, limit: limit, resetsAt: resetsAt, period: period))
        }
    }

    /// Upgrade-prompt info when `error` is the Ask AI allowance block, else nil.
    static func allowanceBlock(for error: Error) -> BlockedInfo? {
        guard case VerseAskError.askAiLimit(_, let used, let limit, let resetsAt, let period)? = error as? VerseAskError
        else { return nil }
        return AskAiAllowance.blockedInfo(used: used, limit: limit, resetsAt: resetsAt, period: period)
    }
}

@MainActor
final class VerseAskViewModel: ObservableObject {
    static let maxQuestionChars = 500
    static let counterFrom = 450

    enum Phase: Equatable {
        case idle
        case loading(question: String)
        case answer(question: String, text: String)
        case failed(question: String, message: String)
    }

    let reference: String
    let verseNumber: Int
    let context: VerseAskContext
    @Published var draft = ""
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var copied = false
    /// Sources behind the current answer (empty when ungrounded).
    @Published private(set) var sources: [FSAgentSource] = []
    /// The last failure was the free Ask AI allowance: Try again would only
    /// fail again, so the overlay hides it (the upgrade prompt opens instead).
    @Published private(set) var blockedByAllowance = false

    private let userId: String
    private let transport: VerseAskTransport
    private let copyToPasteboard: (String) -> Void
    private let presentUpgrade: @MainActor (BlockedInfo) -> Void
    private var task: Task<Void, Never>?
    private var copiedReset: Task<Void, Never>?
    private var generation = 0

    init(userId: String, verseNumber: Int, context: VerseAskContext,
         transport: VerseAskTransport,
         copyToPasteboard: @escaping (String) -> Void = { UIPasteboard.general.string = $0 },
         presentUpgrade: @escaping @MainActor (BlockedInfo) -> Void = { UpgradePromptCenter.shared.present($0) }) {
        self.userId = userId
        self.verseNumber = verseNumber
        self.reference = context.reference
        self.context = context
        self.transport = transport
        self.copyToPasteboard = copyToPasteboard
        self.presentUpgrade = presentUpgrade
    }

    var trimmedDraft: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    var isLoading: Bool { if case .loading = phase { return true }; return false }
    var canSend: Bool { !trimmedDraft.isEmpty && trimmedDraft.count <= Self.maxQuestionChars && !isLoading }
    var showsCounter: Bool { draft.count >= Self.counterFrom }
    var atLimit: Bool { draft.count >= Self.maxQuestionChars }
    var hasPanel: Bool { phase != .idle }
    var answerText: String? { if case .answer(_, let t) = phase { return t }; return nil }

    func send() {
        guard canSend else { return }
        run(question: trimmedDraft)
    }

    func retry() {
        guard case .failed(let q, _) = phase else { return }
        run(question: q)
    }

    private func run(question: String) {
        task?.cancel()
        generation += 1
        let gen = generation
        phase = .loading(question: question)
        sources = []
        blockedByAllowance = false
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let reply = try await self.transport.askVerseReply(userId: self.userId, question: question, context: self.context)
                guard gen == self.generation, !Task.isCancelled else { return }
                self.sources = reply.sources
                self.phase = .answer(question: question, text: reply.text)
            } catch is CancellationError {
                return
            } catch {
                guard gen == self.generation, !Task.isCancelled else { return }
                self.phase = .failed(question: question, message: VerseAskCopy.message(for: error))
                // Nothing was saved and the draft is untouched; open the
                // upgrade prompt with the reset time.
                if let info = VerseAskCopy.allowanceBlock(for: error) {
                    self.blockedByAllowance = true
                    self.presentUpgrade(info)
                }
            }
        }
    }

    func copyAnswer() {
        guard let text = answerText else { return }
        copyToPasteboard(text)
        copied = true
        copiedReset?.cancel()
        copiedReset = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            guard !Task.isCancelled else { return }
            self?.copied = false
        }
    }

    /// Leaving the Ask AI page: cancels an in-flight request but keeps the typed
    /// question and any answer for when the page is opened again.
    func stopInFlight() {
        cancel()
        copied = false
        guard case .loading(let q) = phase else { return }
        if draft.isEmpty { draft = q }
        phase = .idle
    }

    /// Cancels any in-flight request; a late reply is ignored.
    func cancel() {
        generation += 1
        task?.cancel(); task = nil
        copiedReset?.cancel()
    }
}

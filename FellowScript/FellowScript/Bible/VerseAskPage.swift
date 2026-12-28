// VerseAskPage.swift -- tasks 20261112-verse-ask-ai, 20261227-verse-action-sheet.
// "Ask AI" as a sub-page of the verse action sheet: verse, question, answer and
// sources scroll, and the question field stays pinned above the keyboard.
// Back returns to the actions (an in-flight request is cancelled, the question
// and any answer are kept); closing the sheet ends the conversation.

import SwiftUI

struct VerseAskPage: View {
    @ObservedObject var vm: VerseAskViewModel
    let onBack: () -> Void
    let onClose: () -> Void

    @FocusState private var inputFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var sourcesOpen = false
    @State private var sourceHighlight: Int?

    private var fade: Animation { reduceMotion ? .linear(duration: 0.12) : .easeOut(duration: 0.18) }

    var body: some View {
        VStack(spacing: 0) {
            VerseSheetPageHeader(title: "Ask AI", subtitle: vm.reference.uppercased(),
                                 onBack: onBack, onClose: onClose)
            OnboardingInlineCoach(place: .subPage)
                .padding(.horizontal, 20).padding(.bottom, 8)
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.spacingMD) {
                    Text(verbatim: vm.context.text)
                        .font(.custom("Geist-Regular", size: 13, relativeTo: .footnote))
                        .foregroundColor(Theme.textSecondary)
                        .lineLimit(vm.hasPanel ? 2 : nil)
                    panelBody
                    if vm.answerText != nil {
                        Rectangle().fill(Theme.borderGoldFaint).frame(height: 1).accessibilityHidden(true)
                        copyButton
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.bottom, Theme.spacingMD)
            }
            .scrollDismissesKeyboard(.interactively)
            // Below the scroll area, so the answer never runs under the field.
            pill
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
        }
        .warmBloomBackground()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Ask AI about \(vm.reference)")
        .onKeyPress(.escape) { onBack(); return .handled }
        .accessibilityAction(.escape) { onBack() }
        .task {
            // One beat so the page swap and detent change have settled. Coming
            // back to an answer leaves the keyboard down.
            try? await Task.sleep(nanoseconds: 450_000_000)
            if vm.phase == .idle { inputFocused = true }
        }
        .onChange(of: vm.phase) { _, phase in announce(phase) }
    }

    // ── Pill ─────────────────────────────────────────────────────────────────
    private var pill: some View {
        HStack(spacing: Theme.spacingSM) {
            Image(systemName: "sparkles")
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(Theme.gold)
                .accessibilityHidden(true)

            TextField("", text: $vm.draft,
                      prompt: Text("Ask about this verse").foregroundColor(Theme.textSecondary),
                      axis: .vertical)
                .font(.interScaled(Theme.fontBody))
                .foregroundColor(Theme.textPrimary)
                .tint(Theme.gold)
                .lineLimit(1...3)
                .submitLabel(.send)
                .focused($inputFocused)
                .onChange(of: vm.draft) { _, new in
                    // Return sends (the pill never takes a newline).
                    if new.contains("\n") {
                        vm.draft = new.replacingOccurrences(of: "\n", with: " ")
                        vm.send()
                    } else if new.count > VerseAskViewModel.maxQuestionChars {
                        vm.draft = String(new.prefix(VerseAskViewModel.maxQuestionChars))
                    }
                }
                .onSubmit { vm.send() }
                .accessibilityLabel("Question about \(vm.reference)")

            if vm.showsCounter {
                Text("\(vm.draft.count)/\(VerseAskViewModel.maxQuestionChars)")
                    .font(.inter(Theme.fontXS))
                    .foregroundColor(vm.atLimit ? Theme.error : Theme.textSecondary)
                    .accessibilityHidden(true)
            }

            sendButton
        }
        .padding(.leading, Theme.spacingMD)
        .padding(.trailing, 4)
        .padding(.vertical, 4)
        .frame(minHeight: 44)
        .background(Capsule().fill(Color.white.opacity(0.06)))
        .overlay(Capsule().strokeBorder(Theme.borderGold, lineWidth: 1))
    }

    private var sendButton: some View {
        Button {
            vm.send()
        } label: {
            ZStack {
                Circle().fill(Theme.gold.opacity(vm.canSend || vm.isLoading ? 1 : 0.25))
                if vm.isLoading {
                    ProgressView().tint(Theme.ink).controlSize(.small)
                } else {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(Theme.ink.opacity(vm.canSend ? 1 : 0.5))
                }
            }
            .frame(width: 36, height: 36)
            .frame(width: 44, height: 44)           // 44pt hit area
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!vm.canSend)
        .padding(.vertical, -4)
        .accessibilityLabel("Send question")
        .accessibilityHint(vm.isLoading ? "Waiting for an answer" : "")
    }

    @ViewBuilder
    private var panelBody: some View {
        VStack(alignment: .leading, spacing: Theme.spacingSM) {
            switch vm.phase {
            case .idle:
                EmptyView()
            case .loading(let q):
                questionChip(q)
                HStack(spacing: Theme.spacingSM) {
                    ProgressView().tint(Theme.gold)
                    Text("Thinking")
                        .font(.interScaled(Theme.fontSM))
                        .foregroundColor(Theme.textSecondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Thinking")
            case .answer(let q, let text):
                questionChip(q)
                HStack(alignment: .top, spacing: Theme.spacingSM) {
                    Rectangle().fill(Theme.goldDim).frame(width: 2)
                        .accessibilityHidden(true)
                    if vm.sources.isEmpty {
                        // Plain text only: an ungrounded reply is never parsed as markup.
                        Text(verbatim: text)
                            .font(.interScaled(Theme.fontBody))
                            .lineSpacing(4)
                            .foregroundColor(Theme.textPrimary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        // Grounded reply: [n] marker pills and a Sources button.
                        VStack(alignment: .leading, spacing: 6) {
                            AskAiReplyBody(text: text, sources: vm.sources, isFinal: true,
                                           selected: sourceHighlight,
                                           onMarker: { n in
                                               sourceHighlight = AskAiReply.nextHighlight(current: sourceHighlight, tapped: n)
                                               if sourceHighlight != nil { sourcesOpen = true }
                                           },
                                           detectChips: false)
                            AgentSourcesDisclosure(sources: vm.sources, expanded: $sourcesOpen, highlighted: $sourceHighlight)
                                .padding(.top, 4)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .transition(.opacity)
            case .failed(let q, let message):
                questionChip(q)
                HStack(alignment: .top, spacing: Theme.spacingSM) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 14))
                        .foregroundColor(Theme.error)
                        .accessibilityHidden(true)
                    Text(message)
                        .font(.interScaled(Theme.fontSM))
                        .foregroundColor(Theme.textPrimary.opacity(0.85))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if !vm.blockedByAllowance {
                    Button("Try again") { vm.retry() }
                        .font(.inter(Theme.fontSM, weight: .semibold))
                        .foregroundColor(Theme.gold)
                        .frame(minHeight: 44, alignment: .leading)
                        .accessibilityHint("Sends your question again")
                }
            }
        }
        .animation(fade, value: vm.phase)
    }

    private func questionChip(_ q: String) -> some View {
        Text(verbatim: q)
            .font(.interScaled(Theme.fontSM))
            .foregroundColor(Theme.textPrimary.opacity(0.85))
            .lineLimit(2)
            .accessibilityLabel("You asked: \(q)")
    }

    private var copyButton: some View {
        Button { vm.copyAnswer() } label: {
            HStack(spacing: 6) {
                Image(systemName: vm.copied ? "checkmark" : "doc.on.doc")
                Text(vm.copied ? "Copied" : "Copy")
            }
            .font(.inter(Theme.fontSM, weight: .semibold))
            .foregroundColor(Theme.gold)
            .frame(minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(vm.copied ? "Answer copied" : "Copy answer")
    }

    private func announce(_ phase: VerseAskViewModel.Phase) {
        switch phase {
        case .answer: AccessibilityNotification.Announcement("Answer ready").post()
        case .failed(_, let m): AccessibilityNotification.Announcement(m).post()
        default: break
        }
    }
}

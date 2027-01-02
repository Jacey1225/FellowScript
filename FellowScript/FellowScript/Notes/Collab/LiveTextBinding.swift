// LiveTextBinding.swift — keeps the editor's two UITextViews and the live
// document identical: local diffs out, remote deltas in, caret kept.

import SwiftUI
import UIKit
import Combine

/// Moves a selection through an edit made by someone else.
enum NoteCaret {
    static func afterInsert(_ range: NSRange, at: Int, length: Int) -> NSRange {
        var start = range.location, end = range.location + range.length
        // An insert exactly at a collapsed caret goes after it.
        if at < start || (at == start && range.length > 0) { start += length }
        if at < end { end += length }
        return NSRange(location: start, length: max(0, end - start))
    }

    static func afterDelete(_ range: NSRange, at: Int, length: Int) -> NSRange {
        let moved = { (p: Int) in p - max(0, min(length, p - at)) }
        let start = moved(range.location), end = moved(range.location + range.length)
        return NSRange(location: start, length: end - start)
    }
}

final class LiveTextBinding: ObservableObject, LiveNoteEditing {
    weak var session: LiveNoteSession?
    weak var controller: RichTextEditorController?
    weak var titleView: UITextView?
    /// What the body view held at the last sync with the document.
    private var lastBody: [NoteTextRun] = []
    private weak var syncedView: UITextView?
    private weak var syncedTitle: UITextView?
    @Published var verses: [CollabVerse] = []
    @Published var title: String = ""
    @Published var bodyVersion = 0

    private var bodyView: UITextView? { controller?.textView }

    var isComposing: Bool { bodyView?.markedTextRange != nil || titleView?.markedTextRange != nil }

    /// Typed before there was a document; filled by the editor.
    var pendingSeed: () -> LiveSeed? = { nil }
    func seed() -> LiveSeed? { pendingSeed() }

    func bodyChanged() {
        guard let view = bodyView, view.markedTextRange == nil, let session, session.hasDocument else { return }
        // A re-made view has not seen the document: never diff it against it.
        guard view === syncedView else { documentReplaced(); return }
        let now = NoteTextStyling.runs(of: view.attributedText)
        let selection = view.selectedRange
        let ops = NoteTextDiff.ops(old: lastBody, new: now, caret: selection.location + selection.length)
        lastBody = now
        session.edit(ops)
        session.releaseHeld()
    }

    func titleChanged() {
        guard let view = titleView else { return }
        title = view.text
        guard view.markedTextRange == nil, let session, session.hasDocument else { return }
        guard view === syncedTitle else { showTitle(session.document.title); return }
        session.setTitle(view.text)
        session.releaseHeld()
    }

    func willApplyRemote() { bodyChanged(); titleChanged() }

    func documentReplaced() {
        guard let document = session?.document else { return }
        verses = document.verses
        showTitle(document.title)
        guard let view = bodyView else { return }
        let selection = view.selectedRange
        view.attributedText = NoteTextStyling.attributed(document.body)
        let length = view.textStorage.length
        view.selectedRange = NSRange(location: min(selection.location, length), length: 0)
        view.typingAttributes = NoteTextStyling.attributes(for: NoteStyle())
        synced(view)
    }

    func remoteChange(_ change: NoteRemoteChange) {
        guard let document = session?.document else { return }
        if change.titleChanged { showTitle(document.title) }
        if change.versesChanged { verses = document.verses }
        guard let view = bodyView, !change.body.isEmpty else { return }
        let storage = view.textStorage
        var selection = view.selectedRange
        let typing = view.typingAttributes
        var position = 0
        var consistent = true
        storage.beginEditing()
        for op in change.body {
            switch op {
            case let .retain(count, changes):
                guard position + count <= storage.length else { consistent = false; break }
                if let changes {
                    let range = NSRange(location: position, length: count)
                    var updates: [(NSRange, [NSAttributedString.Key: Any])] = []
                    storage.enumerateAttributes(in: range, options: []) { attributes, sub, _ in
                        var style = NoteTextStyling.style(of: attributes).attributes
                        for (key, value) in changes { style[key] = value is NSNull ? nil : value }
                        updates.append((sub, NoteTextStyling.attributes(for: NoteStyle(style))))
                    }
                    for (sub, attributes) in updates { storage.setAttributes(attributes, range: sub) }
                }
                position += count
            case let .insert(text, style):
                guard position <= storage.length else { consistent = false; break }
                storage.insert(NSAttributedString(string: text, attributes: NoteTextStyling.attributes(for: style)), at: position)
                let length = (text as NSString).length
                selection = NoteCaret.afterInsert(selection, at: position, length: length)
                position += length
            case let .delete(count):
                guard position + count <= storage.length else { consistent = false; break }
                storage.deleteCharacters(in: NSRange(location: position, length: count))
                selection = NoteCaret.afterDelete(selection, at: position, length: count)
            }
        }
        storage.endEditing()
        guard consistent, storage.string == document.body.plainText else { documentReplaced(); return }
        view.selectedRange = selection
        view.typingAttributes = typing
        synced(view)
    }

    private func synced(_ view: UITextView) {
        syncedView = view
        lastBody = NoteTextStyling.runs(of: view.attributedText)
        controller?.htmlOutput = lastBody.html
        view.invalidateIntrinsicContentSize()
        bodyVersion += 1
    }

    private func showTitle(_ next: String) {
        title = next
        syncedTitle = titleView
        guard let view = titleView, view.text != next else { return }
        let old = Array(view.text.utf16), new = Array(next.utf16)
        let (head, tail) = NoteTextDiff.bounds(old: old, new: new, caret: nil)
        var selection = view.selectedRange
        let removed = old.count - head - tail, added = new.count - head - tail
        view.textStorage.replaceCharacters(in: NSRange(location: head, length: removed),
                                           with: String(decoding: new[head..<(head + added)], as: UTF16.self))
        selection = NoteCaret.afterDelete(selection, at: head, length: removed)
        selection = NoteCaret.afterInsert(selection, at: head, length: added)
        view.selectedRange = selection
        view.invalidateIntrinsicContentSize()
    }
}

/// Undo and redo through yjs, so only this user's own edits are reverted.
final class LiveUndoManager: UndoManager {
    weak var session: LiveNoteSession?
    override var canUndo: Bool { session?.canUndo(redo: false) ?? false }
    override var canRedo: Bool { session?.canUndo(redo: true) ?? false }
    override func undo() { session?.undo(redo: false) }
    override func redo() { session?.undo(redo: true) }
}

/// The shared title. A UITextView so a remote change can keep the caret.
struct LiveTitleField: UIViewRepresentable {
    let binding: LiveTextBinding
    var isEditable: Bool
    var focusOnAppear: Bool
    var onChange: () -> Void
    var onReturn: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.delegate = context.coordinator
        view.backgroundColor = .clear
        view.isScrollEnabled = false
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.font = .systemFont(ofSize: Theme.fontDisplayMD, weight: .heavy)
        view.textColor = UIColor(Theme.parchment)
        view.returnKeyType = .next
        view.accessibilityLabel = "Note title"
        view.text = binding.title
        view.isEditable = isEditable
        binding.titleView = view
        if focusOnAppear { DispatchQueue.main.async { view.becomeFirstResponder() } }
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.parent = self
        binding.titleView = view
        if view.isEditable != isEditable { view.isEditable = isEditable }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        let width = proposal.width ?? 320
        return CGSize(width: width, height: uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: LiveTitleField
        init(_ parent: LiveTitleField) { self.parent = parent }
        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            if text == "\n" { parent.onReturn(); return false }
            return true
        }
        func textViewDidChange(_ textView: UITextView) {
            textView.invalidateIntrinsicContentSize()
            parent.binding.titleChanged()
            parent.onChange()
        }
    }
}

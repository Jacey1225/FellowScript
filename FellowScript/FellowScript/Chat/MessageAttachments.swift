// MessageAttachments.swift
// Task 20260904-messaging-attachments — composer attach affordance, GIF
// search sheet, staged (pre-send) attachment preview, and per-kind
// attachment rendering inside the existing message bubble. Built against
// design-notes.md (design gate §1–§9) and backend step 2's wire contract:
// see FSMessage/FSAttachmentMeta/FSUploadURLInfo/FSGifResult in Models.swift.
//
// DEPENDENCY: Theme.swift, Models.swift, MockDataService.swift (DataServiceProtocol)

import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import AVKit
import ImageIO
import Combine

// ── Local (pre-send / just-sent) preview cache ───────────────────────────────
// Keyed by FSMessage.id on ChatThreadViewModel. The sender's own optimistic
// echo (ChatThreadViewModel.sendMessage) is never re-delivered by the server
// (the existing self-echo guard in receiveLoop() drops it), and a freshly
// uploaded object's presigned GET is only ever resolved server-side — so
// without this, the sender would never see their own just-sent image/video
// render at all until the next full history reload. GIF needs no local
// preview: its provider URL (attachment_meta.url) is already a public,
// immediately-usable URL for both the optimistic echo and the real message.
struct LocalAttachmentPreview {
    var image:    UIImage? = nil
    var videoURL: URL?     = nil
    /// Task 20261128-chat-voice-messages: the sender's own recording.
    var voiceURL: URL?     = nil
}

// ── Staged (picked, not yet sent) attachment ─────────────────────────────────
enum StagedAttachmentUploadState: Equatable {
    case idle                       // GIF: nothing to upload, ready to send immediately
    case uploading
    case uploaded(objectKey: String)
    case failed
}

/// One picked-but-unsent attachment. A class (not a struct) so its
/// `uploadState` can be observed live by the staged-preview chip while the
/// upload runs, per design gate §3.
final class StagedAttachment: ObservableObject, Identifiable {
    let id = UUID().uuidString
    let kind:        FSAttachmentKind
    let contentType: String
    let fileData:    Data?
    let fileName:    String?
    let width:       Int?
    let height:      Int?
    let image:       UIImage?
    let videoURL:    URL?
    let gifResult:   FSGifResult?
    // Task 20261128-chat-voice-messages (`voice` only).
    let durationMs:  Int?
    let audioURL:    URL?
    /// 48 peaks for the radial ring; sent in meta only when valid.
    let waveform:    [Int]?
    @Published var uploadState: StagedAttachmentUploadState

    init(kind: FSAttachmentKind, contentType: String = "", fileData: Data? = nil,
         fileName: String? = nil, width: Int? = nil, height: Int? = nil,
         image: UIImage? = nil, videoURL: URL? = nil, gifResult: FSGifResult? = nil,
         durationMs: Int? = nil, audioURL: URL? = nil, waveform: [Int]? = nil) {
        self.kind = kind
        self.contentType = contentType
        self.fileData = fileData
        self.fileName = fileName
        self.width = width
        self.height = height
        self.image = image
        self.videoURL = videoURL
        self.gifResult = gifResult
        self.durationMs = durationMs
        self.audioURL = audioURL
        self.waveform = waveform
        // A GIF is stage-and-send-immediately (design gate §3) — no bytes of
        // ours to upload, so there's nothing to wait on.
        self.uploadState = (kind == .gif) ? .idle : .uploading
    }

    // task 20260905-stagedattachment-deinit-crash: this is NOT dead/defensive
    // code -- do not remove without re-reading that task's intake spec first.
    // On an iOS 18.5 simulator/device under Xcode 26.6 (deployment target
    // 18.0, below this toolchain's native SDK floor), a MainActor-isolated
    // class's *synthesized* deinit gets routed through
    // `swift_task_deinitOnExecutorMainActorBackDeploy`, a Swift-runtime
    // back-deployment compatibility shim that has a real memory-corruption
    // bug for at least some compiled class shapes (empirically reproduced
    // for this exact class, and independently for an unrelated third-party
    // class -- see that task's intake spec for the full evidence trail).
    // An explicit `nonisolated deinit` routes teardown around that shim
    // entirely, sidestepping the bug regardless of its precise trigger
    // condition. This has no behavioral effect on any OS version -- it only
    // changes which executor tears the instance down on, and this class
    // holds nothing that requires main-actor-isolated cleanup.
    nonisolated deinit {}

    /// `attachment_meta` to send alongside this attachment, matching backend
    /// step 2's wire contract exactly (`{"filename": ...}` for file,
    /// `{"url","preview_url","width","height"}` for gif; image/video carry
    /// their natural dimensions only, per design gate §4's reflow note).
    var outgoingMeta: [String: Any] {
        switch kind {
        case .file:
            return ["filename": fileName ?? "file"]
        case .gif:
            guard let gifResult else { return [:] }
            return ["url": gifResult.url, "preview_url": gifResult.preview_url,
                    "width": gifResult.width, "height": gifResult.height]
        case .image, .video:
            var meta: [String: Any] = [:]
            if let width  { meta["width"]  = width }
            if let height { meta["height"] = height }
            return meta
        case .voice:
            var meta: [String: Any] = ["duration_ms": durationMs ?? 0]
            if let bars = FSVoiceWave.valid(waveform) { meta["waveform"] = bars }
            return meta
        case .sharedVerse, .sharedNote:
            return [:]   // never staged from the composer
        }
    }
}

// ── Attach picker row (task 20260904-attach-picker-layout-polish) ────────────
// Renders inline (not as a `.sheet`) directly above the composer's text field in the
// composer's accessory slot (ComposerAccessorySlot). Task 20261024-chat-chips-bottom: the
// three options now use the group info chips' capsule look (ChipButtonStyle) instead of
// the gold PillButton, in the same horizontal ScrollView the chip row uses so the two
// line up when they swap. The iPad dark group card is gone (same chip look everywhere).
struct AttachPickerRow: View {
    /// Phone width: slightly smaller buttons, same as the chip row.
    var compact: Bool = false
    var onPickPhotoVideo: () -> Void
    var onPickFile:       () -> Void
    var onPickGif:        () -> Void
    /// DMs only: nil hides the Pinned chip (flag off, groups, thread view).
    var pinned: AttachPinnedChip? = nil
    /// Groups with chat_announcements on: opens the announcement form (nil hides it).
    var announcement: AttachAnnouncementChip? = nil

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                option(title: "Photo & Video", systemIcon: "photo.on.rectangle", action: onPickPhotoVideo)
                option(title: "File", systemIcon: "doc", action: onPickFile)
                option(title: "GIF", systemIcon: "face.smiling", action: onPickGif)
                if let pinned { AttachPinnedChipButton(chip: pinned, compact: compact) }
                if let announcement { AttachAnnouncementChipButton(chip: announcement, compact: compact) }
            }
            .padding(.horizontal, Theme.spacingMD)
        }
        .scrollClipDisabled()
    }

    private func option(title: String, systemIcon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { ChipIconLabel(title: title, systemIcon: systemIcon, compact: compact) }
            .buttonStyle(ChipButtonStyle(compact: compact, hasIcon: true))
            .accessibilityLabel(title)
    }
}

// ── Native pickers (design gate §1 — OS chrome here is expected, not a Q12 violation) ──

struct PhotoVideoPicker: UIViewControllerRepresentable {
    var onPicked: (StagedAttachment?) -> Void
    // dependency-errors #6: a picker operation that genuinely fails (copy/
    // decode error, unsupported item) previously vanished into the same
    // `onPicked(nil)` as a plain user cancellation, so the caller had no way
    // to tell "you cancelled" from "that broke" and never surfaced anything.
    // Cancellation (no item selected) still calls only `onPicked(nil)`
    // silently; a genuine failure additionally calls `onFailure`.
    var onFailure: () -> Void = {}

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration(photoLibrary: .shared())
        config.selectionLimit = 1 // single-attachment-per-message schema (design gate, wire contract)
        config.filter = .any(of: [.images, .videos])
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(onPicked: onPicked, onFailure: onFailure) }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let onPicked: (StagedAttachment?) -> Void
        let onFailure: () -> Void
        init(onPicked: @escaping (StagedAttachment?) -> Void, onFailure: @escaping () -> Void = {}) {
            self.onPicked = onPicked
            self.onFailure = onFailure
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            picker.dismiss(animated: true)
            // No item selected -- the user backed out of the picker. Not a
            // failure; stay silent, matching the existing cancel affordance.
            guard let result = results.first else { onPicked(nil); return }
            let provider = result.itemProvider

            if provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) {
                provider.loadFileRepresentation(forTypeIdentifier: UTType.movie.identifier) { url, _ in
                    guard let url else {
                        DispatchQueue.main.async { self.onPicked(nil); self.onFailure() }
                        return
                    }
                    // `url` is only valid for the duration of this callback —
                    // copy to a stable temp location before touching it later
                    // (upload body, local inline-playback preview).
                    let ext = url.pathExtension.isEmpty ? "mov" : url.pathExtension
                    let tempURL = FileManager.default.temporaryDirectory
                        .appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
                    do {
                        try? FileManager.default.removeItem(at: tempURL)
                        try FileManager.default.copyItem(at: url, to: tempURL)
                        let data = try Data(contentsOf: tempURL)
                        let contentType = Self.videoMimeType(forExtension: ext)
                        let attachment = StagedAttachment(kind: .video, contentType: contentType,
                                                           fileData: data, videoURL: tempURL)
                        DispatchQueue.main.async { self.onPicked(attachment) }
                    } catch {
                        DispatchQueue.main.async { self.onPicked(nil); self.onFailure() }
                    }
                }
            } else if provider.canLoadObject(ofClass: UIImage.self) {
                provider.loadObject(ofClass: UIImage.self) { object, _ in
                    guard let image = object as? UIImage, let data = image.jpegData(compressionQuality: 0.9) else {
                        DispatchQueue.main.async { self.onPicked(nil); self.onFailure() }
                        return
                    }
                    let attachment = StagedAttachment(kind: .image, contentType: "image/jpeg", fileData: data,
                                                       width: Int(image.size.width), height: Int(image.size.height),
                                                       image: image)
                    DispatchQueue.main.async { self.onPicked(attachment) }
                }
            } else {
                // Selected item is neither a movie nor an image we can load
                // (an unsupported item type slipped past the PHPicker
                // filter) -- a genuine failure, not a cancellation.
                onPicked(nil)
                onFailure()
            }
        }

        static func videoMimeType(forExtension ext: String) -> String {
            ext.lowercased() == "mp4" ? "video/mp4" : "video/quicktime"
        }
    }
}

struct DocumentPicker: UIViewControllerRepresentable {
    var onPicked: (StagedAttachment?) -> Void
    // dependency-errors #6: see PhotoVideoPicker's onFailure above -- same
    // cancel-vs-failure distinction, since documentPickerWasCancelled already
    // gives us an explicit cancel signal separate from didPickDocumentsAt.
    var onFailure: () -> Void = {}

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        // Filtered to the allowlisted extensions as a client-side nicety only
        // — not a security boundary (design gate §1); the server enforces
        // the real per-kind allowlist (security step 1).
        let allowedTypes: [UTType] = [
            .pdf, .plainText,
            UTType(filenameExtension: "doc")  ?? .data,
            UTType(filenameExtension: "docx") ?? .data,
            UTType(filenameExtension: "xlsx") ?? .data,
        ]
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: allowedTypes, asCopy: true)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(onPicked: onPicked, onFailure: onFailure) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPicked: (StagedAttachment?) -> Void
        let onFailure: () -> Void
        init(onPicked: @escaping (StagedAttachment?) -> Void, onFailure: @escaping () -> Void = {}) {
            self.onPicked = onPicked
            self.onFailure = onFailure
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            // This delegate method only fires with a genuine selection --
            // cancellation goes through documentPickerWasCancelled below --
            // so every early-return here is a real failure, not a cancel.
            guard let url = urls.first else { onPicked(nil); onFailure(); return }
            guard url.startAccessingSecurityScopedResource() else { onPicked(nil); onFailure(); return }
            defer { url.stopAccessingSecurityScopedResource() }
            guard let data = try? Data(contentsOf: url) else { onPicked(nil); onFailure(); return }
            let contentType = Self.mimeType(forExtension: url.pathExtension)
            let attachment = StagedAttachment(kind: .file, contentType: contentType, fileData: data,
                                               fileName: url.lastPathComponent)
            onPicked(attachment)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onPicked(nil)
        }

        static func mimeType(forExtension ext: String) -> String {
            switch ext.lowercased() {
            case "pdf":  return "application/pdf"
            case "txt":  return "text/plain"
            case "doc":  return "application/msword"
            case "docx": return "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
            case "xlsx": return "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
            default:     return "application/octet-stream"
            }
        }
    }
}

// ── GIF-search sheet (design gate §2) ────────────────────────────────────────

@MainActor
final class GifSearchViewModel: ObservableObject {
    @Published var query: String = ""
    @Published var results: [FSGifResult] = []
    @Published var isLoading = false
    @Published var errorMessage: String? = nil
    private var searchTask: Task<Void, Never>?

    // Task 20260905-gif-picker-default-browse: default/trending browse
    // state, kept fully separate from search `results` above (design gate
    // §1) — that split is what lets clearing the query revert to the browse
    // grid instantly from already-held state (§3) instead of refetching.
    @Published var browseResults: [FSGifResult] = []
    @Published var browseNextPageToken: String? = nil
    @Published var browseHasMore = false
    @Published var browseLoading = false
    @Published var browseErrored = false
    @Published var loadMoreLoading = false
    @Published var loadMoreErrored = false

    var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// The grid renders search `results` while a query is typed and the
    /// browse grid otherwise (design gate §3) — search is never paginated.
    var isSearching: Bool { !trimmedQuery.isEmpty }

    /// Debounces ~350ms before calling the search endpoint (design gate §2 —
    /// the endpoint is rate-limited server-side at 30/min, so this isn't
    /// merely a UX nicety).
    func queryChanged(_ newValue: String, service: DataServiceProtocol) {
        searchTask?.cancel()
        errorMessage = nil
        let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            results = []
            isLoading = false
            return
        }
        searchTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard let self, !Task.isCancelled else { return }
            self.isLoading = true
            do {
                let results = try await service.searchGifs(query: trimmed)
                guard !Task.isCancelled else { return }
                self.results = results
                self.isLoading = false
            } catch {
                guard !Task.isCancelled else { return }
                // Warm, non-technical copy (design gate §2/§7) — never the
                // raw HTTP status or provider error text.
                self.errorMessage = "Couldn't load GIFs right now — try again in a moment."
                self.isLoading = false
            }
        }
    }

    /// Initial default-browse fetch — called once from `GifSearchSheet`'s
    /// `.task` on appear (design gate §1), and again as the initial-load-
    /// error retry affordance (§4, "tap the message itself to retry").
    func fetchBrowse(service: DataServiceProtocol) async {
        browseLoading = true
        browseErrored = false
        do {
            let page = try await service.browseGifs(pageToken: nil)
            browseResults = page.results
            browseNextPageToken = page.nextPageToken
            browseHasMore = page.hasMore
        } catch {
            browseErrored = true
        }
        browseLoading = false
    }

    /// "Load more" tap (design gate §2) — appends to `browseResults` rather
    /// than replacing it, so the grid keeps its current scroll position; on
    /// failure, already-loaded results are left exactly as-is and a retry
    /// reuses the same stored `browseNextPageToken`.
    func loadMoreBrowse(service: DataServiceProtocol) async {
        guard !loadMoreLoading else { return }
        loadMoreLoading = true
        loadMoreErrored = false
        do {
            let page = try await service.browseGifs(pageToken: browseNextPageToken)
            browseResults.append(contentsOf: page.results)
            browseNextPageToken = page.nextPageToken
            browseHasMore = page.hasMore
        } catch {
            loadMoreErrored = true
        }
        loadMoreLoading = false
    }
}

struct GifSearchSheet: View {
    let service: DataServiceProtocol
    var onSelect: (StagedAttachment) -> Void

    @StateObject private var vm = GifSearchViewModel()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let columns = [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]

    var body: some View {
        VStack(spacing: Theme.spacingSM) {
            searchField
            content
        }
        .padding(Theme.spacingSM)
        .background(Theme.bgPage.ignoresSafeArea())
        .presentationDragIndicator(.visible)
        .task {
            // Fires the default-browse fetch as soon as the sheet appears
            // (design gate §1), before any query field interaction. The
            // @StateObject above is recreated fresh each time the sheet is
            // presented, so this needs no extra reset logic.
            await vm.fetchBrowse(service: service)
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundColor(Theme.textSecondary)
            TextField("", text: $vm.query, prompt: Text("Search GIFs").foregroundColor(Theme.textSecondary))
                .font(.inter(Theme.fontBody))
                .foregroundColor(Theme.parchment)
                .onChange(of: vm.query) { newValue in
                    vm.queryChanged(newValue, service: service)
                }
        }
        .padding(.horizontal, Theme.spacingMD)
        .padding(.vertical, 10)
        .background(Color.white.opacity(0.05))
        .overlay(Capsule().stroke(Theme.borderGoldDim, lineWidth: 1))
        .clipShape(Capsule())
        .accessibilityLabel("Search GIFs")
    }

    // Search overrides browse; clearing the query reverts to browse from
    // already-held state (design gate §3) — `vm.isSearching` picks which
    // grid renders, search is never paginated.
    @ViewBuilder
    private var content: some View {
        if vm.isSearching {
            searchContent
        } else {
            browseContent
        }
    }

    @ViewBuilder
    private var searchContent: some View {
        if vm.isLoading {
            centered { ProgressView().tint(Theme.gold) }
        } else if let error = vm.errorMessage {
            centered {
                Text(error)
                    .font(.inter(Theme.fontSM))
                    .foregroundColor(Theme.textSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, Theme.spacingLG)
            }
        } else if vm.results.isEmpty {
            centered {
                Text("No results")
                    .font(.inter(Theme.fontSM))
                    .foregroundColor(Theme.textSecondary)
            }
        } else {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 8) {
                    ForEach(vm.results) { gif in gifCell(gif) }
                }
            }
        }
    }

    // Default/trending browse (task 20260905-gif-picker-default-browse) —
    // the picker's default resting state, replacing the old "Search for a
    // GIF to send." empty-state prompt (design gate §1).
    @ViewBuilder
    private var browseContent: some View {
        if vm.browseLoading {
            centered { ProgressView().tint(Theme.gold) }
        } else if vm.browseErrored {
            // No query to edit as a retry path here (unlike a failed
            // search), so tapping the message itself re-fires the request
            // (design gate §4) — same tap-to-retry pattern already
            // established for attachment-upload failures.
            centered {
                Button {
                    Task { await vm.fetchBrowse(service: service) }
                } label: {
                    Text("Couldn't load GIFs right now — try again in a moment.")
                        .font(.inter(Theme.fontSM))
                        .foregroundColor(Theme.textSecondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, Theme.spacingLG)
                }
                .buttonStyle(.plain)
            }
        } else if vm.browseResults.isEmpty {
            centered {
                Text("No trending GIFs right now.")
                    .font(.inter(Theme.fontSM))
                    .foregroundColor(Theme.textSecondary)
            }
        } else {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 8) {
                    ForEach(vm.browseResults) { gif in gifCell(gif) }
                }
                if vm.browseHasMore {
                    loadMoreButton
                }
            }
        }
    }

    // Non-infinite-scroll pagination control (design gate §2, Q22) — a
    // single discrete button the user must tap; nothing auto-fires on
    // scroll position. Styled like RoundIconButton's fill/border/shape
    // recipe (translucent capsule, gold-dim border) rather than the bold
    // gold-gradient primary pill, since this is a repeatable secondary
    // utility action, not a primary CTA. Only rendered while `browseHasMore`
    // is true — no "you've reached the end" message once it disappears.
    private var loadMoreButton: some View {
        Button {
            Task { await vm.loadMoreBrowse(service: service) }
        } label: {
            Group {
                if vm.loadMoreLoading {
                    ProgressView().tint(Theme.gold)
                } else {
                    Text(vm.loadMoreErrored ? "Couldn't load more — tap to retry" : "Load more")
                        .font(.inter(Theme.fontSM, weight: .semibold))
                        .foregroundColor(Theme.gold)
                }
            }
            .frame(minHeight: 44)
            .frame(maxWidth: .infinity)
        }
        .background(Color.white.opacity(0.05))
        .overlay(Capsule().stroke(Theme.borderGoldDim, lineWidth: 1))
        .clipShape(Capsule())
        .disabled(vm.loadMoreLoading)
        .accessibilityLabel("Load more GIFs")
        .padding(.top, 8)
    }

    private func gifCell(_ gif: FSGifResult) -> some View {
        GifPickerCell(gif: gif, reduceMotion: reduceMotion) {
            onSelect(StagedAttachment(kind: .gif, width: gif.width, height: gif.height, gifResult: gif))
            dismiss()
        }
    }

    private func centered<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack {
            Spacer()
            content()
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }
}

// ── GIF picker grid cell (task 20260905-gif-picker-grid-polish) ─────────────
// Standardizes every browse/search grid cell to a fixed 1:1 square crop
// (design gate §1) regardless of the source GIF's native dimensions, and
// swaps in the real animated decoder so previews actually loop while
// browsing (design gate §4) rather than freezing on a single AsyncImage
// frame -- which per design gate §3 is also the most likely explanation for
// the previously-reported solid-black cell (a GIF whose first/only decoded
// frame happens to be black), so getting real animation going resolves that
// as a side effect. Kept as its own View (not a plain function returning a
// View, like the old inline `gifCell`) because each cell needs its own
// `@State` to drive an independent placeholder-to-loaded fade.
private struct GifPickerCell: View {
    let gif: FSGifResult
    let reduceMotion: Bool
    let onSelect: () -> Void

    // Fade starts from the existing translucent-gold placeholder already
    // painted underneath (Q17 -- no new loading treatment) and eases to the
    // loaded image once a frame is actually decoded (Q9 -- eased, not an
    // instant/linear cut-in). `motionAwareAnimation` collapses this to an
    // instant, non-animated flip under Reduce Motion, matching this
    // project's one shared convention for that rather than a one-off here.
    @State private var isLoaded = false

    var body: some View {
        Button(action: onSelect) {
            ZStack {
                Rectangle().fill(Theme.gold.opacity(0.10))
                imageLayer
                    .opacity(isLoaded ? 1 : 0)
                    .motionAwareAnimation(.easeOut(duration: 0.28), value: isLoaded, reduceMotion: reduceMotion)
            }
            // Forces every cell to a square from the grid's own flexible
            // column width alone (design gate §1) -- no extra layout math
            // needed on either platform's grid.
            .aspectRatio(1, contentMode: .fit)
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: Theme.radius))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("GIF result")
    }

    @ViewBuilder
    private var imageLayer: some View {
        // Reduced motion: a static single frame with no play affordance --
        // deliberately not AttachmentContentView.gifContent's tap-to-play
        // pattern, since a picker cell's entire tap target already performs
        // a real action (select this GIF), so a play badge would be a
        // second, conflicting affordance the tap doesn't perform (design
        // gate §4). AsyncImage only ever decodes one frame, which is exactly
        // the static behavior wanted here -- no separate still asset needed.
        if reduceMotion {
            AsyncImage(url: URL(string: gif.preview_url)) { phase in
                if let image = phase.image {
                    image.resizable().aspectRatio(contentMode: .fill)
                        .onAppear { isLoaded = true }
                } else {
                    Color.clear
                }
            }
        } else if let url = URL(string: gif.preview_url) {
            AnimatedGIFView(url: url, contentMode: .scaleAspectFill, onFirstFrame: { isLoaded = true })
        } else {
            Color.clear
        }
    }
}

// ── Staged (pre-send) attachment preview chip (design gate §3) ──────────────
struct StagedAttachmentChipView: View {
    @ObservedObject var attachment: StagedAttachment
    var onRemove: () -> Void
    var onRetry:  () -> Void

    var body: some View {
        HStack(spacing: Theme.spacingSM) {
            thumbnail

            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .font(.inter(Theme.fontXS))
                    .foregroundColor(Theme.textSecondary)
                    .lineLimit(1)
                if case .failed = attachment.uploadState {
                    Button(action: onRetry) {
                        Text("Couldn't send — tap to retry")
                            .font(.inter(Theme.fontXXS))
                            .foregroundColor(Theme.error)
                    }
                    .buttonStyle(.plain)
                }
            }

            Spacer(minLength: 0)

            if case .uploading = attachment.uploadState {
                ProgressView().tint(Theme.gold).scaleEffect(0.75)
            }

            // No confirmation dialog — undo-after-the-fact per this
            // project's stated interaction preference (design gate §3).
            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundColor(Theme.textSecondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove attachment")
        }
        .padding(.leading, Theme.spacingSM)
        .padding(.trailing, Theme.spacingXS)
        .padding(.vertical, 6)
        .background(Color.white.opacity(0.045))
        .overlay(Capsule().stroke(Theme.borderGoldFaint, lineWidth: 1))
        .clipShape(Capsule())
        .topEdgeHighlight(Capsule())
        .padding(.horizontal, Theme.spacingSM)
        .padding(.top, Theme.spacingXS)
    }

    private var label: String {
        switch attachment.kind {
        case .image: return "Photo"
        case .video: return "Video"
        case .file:  return attachment.fileName ?? "File"
        case .gif:   return "GIF"
        case .sharedVerse: return "Verse"
        case .sharedNote:  return "Note"
        case .voice:  return FSVoice.label
        }
    }

    @ViewBuilder
    private var thumbnail: some View {
        Group {
            if let image = attachment.image {
                Image(uiImage: image).resizable().aspectRatio(contentMode: .fill)
            } else if attachment.kind == .gif, let previewUrl = attachment.gifResult?.preview_url {
                AsyncImage(url: URL(string: previewUrl)) { phase in
                    if let img = phase.image { img.resizable().aspectRatio(contentMode: .fill) }
                    else { Rectangle().fill(Theme.gold.opacity(0.12)) }
                }
            } else {
                Image(systemName: attachment.kind == .video ? "video.fill" : "doc.fill")
                    .foregroundColor(Theme.gold)
            }
        }
        .frame(width: 36, height: 36)
        .clipShape(RoundedRectangle(cornerRadius: Theme.radiusSM))
    }
}

// ── Rejected-file / upload-failure inline copy (design gate §3/§7) ──────────
enum AttachmentErrorCopy {
    static func forRejectedContentType() -> String {
        "That file type isn't supported here."
    }

    /// Phrased from security step 1's actual concrete per-kind limits.
    static func forOversize(kind: FSAttachmentKind) -> String {
        switch kind {
        case .image: return "Photos can be up to 15MB."
        case .video: return "Videos can be up to 250MB."
        case .file:  return "Files can be up to 50MB."
        case .gif:   return "That GIF couldn't be sent."
        case .sharedVerse, .sharedNote: return "That couldn't be sent."
        case .voice: return FSVoice.Copy.errorTooLarge
        }
    }
}

// ── Minimal animated-GIF renderer ────────────────────────────────────────────
// SwiftUI's `Image`/`AsyncImage` only ever decode a GIF's first frame — no
// bundled GIF library exists in this app, and this feature is this
// codebase's first need for one, so a small CGImageSource-based decoder is
// added here rather than reaching for a new third-party dependency for one
// view.
struct AnimatedGIFView: UIViewRepresentable {
    let url: URL
    // Defaults preserve the original sent-message full-size playback
    // behavior (AttachmentContentView.gifContent) unchanged; the GIF-picker
    // grid cell (task 20260905-gif-picker-grid-polish) passes `.scaleAspectFill`
    // to crop-fill its fixed square box, plus `onFirstFrame` to drive the
    // cell's placeholder-to-loaded fade.
    var contentMode: UIView.ContentMode = .scaleAspectFit
    var onFirstFrame: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIImageView {
        let imageView = UIImageView()
        imageView.contentMode = contentMode
        imageView.clipsToBounds = true
        loadAndAnimate(into: imageView, coordinator: context.coordinator)
        return imageView
    }

    func updateUIView(_ uiView: UIImageView, context: Context) {}

    // Cancels the in-flight decode/download when a cell scrolls out of a
    // LazyVGrid and SwiftUI tears its UIViewRepresentable down (design gate
    // §4 performance note) -- keeps a fast scroll through a large browse/
    // search grid from piling up dozens of concurrent downloads rather than
    // needing a bespoke visibility-tracking system on top of what LazyVGrid
    // already does for cell lifecycle.
    static func dismantleUIView(_ uiView: UIImageView, coordinator: Coordinator) {
        coordinator.task?.cancel()
    }

    final class Coordinator {
        var task: URLSessionDataTask?
    }

    private func loadAndAnimate(into imageView: UIImageView, coordinator: Coordinator) {
        let task = URLSession.shared.dataTask(with: url) { data, _, _ in
            guard let data, let source = CGImageSourceCreateWithData(data as CFData, nil) else { return }
            let count = CGImageSourceGetCount(source)
            guard count > 0, let firstCGImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return }
            // Show (and signal) the first decoded frame immediately rather
            // than waiting on every frame in a many-frame GIF to decode
            // first -- the grid cell's fade-in should fire as soon as
            // *something* is on screen (design gate §2).
            let firstImage = UIImage(cgImage: firstCGImage)
            DispatchQueue.main.async {
                imageView.image = firstImage
                onFirstFrame?()
            }
            guard count > 1 else { return }
            var images: [UIImage] = [firstImage]
            var duration: Double = Self.frameDuration(source: source, index: 0)
            for i in 1..<count {
                guard let cgImage = CGImageSourceCreateImageAtIndex(source, i, nil) else { continue }
                images.append(UIImage(cgImage: cgImage))
                duration += Self.frameDuration(source: source, index: i)
            }
            DispatchQueue.main.async {
                imageView.animationImages = images
                imageView.animationDuration = duration > 0 ? duration : 1.0
                imageView.startAnimating()
            }
        }
        coordinator.task = task
        task.resume()
    }

    private static func frameDuration(source: CGImageSource, index: Int) -> Double {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
              let gifProperties = properties[kCGImagePropertyGIFDictionary] as? [CFString: Any] else { return 0.1 }
        let delay = gifProperties[kCGImagePropertyGIFUnclampedDelayTime] as? Double
            ?? gifProperties[kCGImagePropertyGIFDelayTime] as? Double ?? 0.1
        return max(delay, 0.02)
    }
}

// ── Per-kind attachment rendering inside the existing message bubble (design gate §4) ──
struct AttachmentContentView: View {
    let message:      FSMessage
    let localPreview: LocalAttachmentPreview?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPlayingVideo = false
    @State private var gifTapped = false
    // Task 20260905-attachment-lightbox: one flag suffices per bubble since
    // exactly one of imageContent/gifContent ever renders for a given
    // message (design gate: "one AttachmentContentView-local viewer").
    @State private var isLightboxPresented = false

    private let maxWidth:  CGFloat = 240
    private let maxHeight: CGFloat = 280

    var body: some View {
        Group {
            // compile-errors #3 (20260904-frontend-arch-sweep): switches on the
            // actual FSAttachmentKind enum (exhaustive, no default:) instead of
            // the raw wire string -- see FSMessage.attachmentKindEnum.
            if let kind = message.attachmentKindEnum {
                switch kind {
                case .image: imageContent
                case .video: videoContent
                case .gif:   gifContent
                case .file:  fileContent
                case .sharedVerse, .sharedNote: SharedObjectContentView(message: message)
                case .voice: voiceContent
                }
            } else {
                EmptyView()
            }
        }
        // Task 20260905-attachment-lightbox (design gate §5): fullScreenCover
        // is the correct primitive for a true full-screen presentation that
        // covers the tab bar and all chrome, unlike a plain .overlay/ZStack
        // which stays clipped to this view's own bounds.
        .fullScreenCover(isPresented: $isLightboxPresented) {
            AttachmentLightboxView(
                kind: lightboxKind,
                remoteImageURL: remoteURL,
                senderLabel: senderLabel,
                onDismiss: { isLightboxPresented = false }
            )
        }
    }

    private var remoteURL: URL? { message.attachmentURL.flatMap(URL.init(string:)) }

    private var voiceContent: some View {
        VoiceOrbView(item: .init(key: message.id, messageId: message.id, remoteURL: remoteURL,
                                 localURL: localPreview?.voiceURL,
                                 duration: FSVoice.seconds(fromMs: message.attachmentMeta?.durationMs)),
                     waveform: message.attachmentMeta?.waveform?.valid)
    }
    private var senderLabel: String { message.mine ? "You" : (message.sender.isEmpty ? "Them" : message.sender) }

    // Shared by gifContent (inline playback) and the lightbox trigger below,
    // so both resolve the same URL the same way.
    private var gifPlayableURL: URL? {
        (message.attachmentMeta?.url ?? message.attachmentURL).flatMap(URL.init(string:))
    }

    /// What the lightbox should render once presented -- resolved from
    /// whichever content branch is actually on screen for this message.
    private var lightboxKind: AttachmentLightboxView.Kind {
        if message.attachmentKindEnum == .gif, let url = gifPlayableURL {
            return .gif(url)
        }
        return .image(localPreview?.image)
    }

    @ViewBuilder
    private var imageContent: some View {
        Group {
            if let local = localPreview?.image {
                Image(uiImage: local).resizable().aspectRatio(contentMode: .fit)
            } else if let url = remoteURL {
                AsyncImage(url: url) { phase in
                    if let image = phase.image {
                        image.resizable().aspectRatio(contentMode: .fit)
                    } else if phase.error != nil {
                        unavailablePlaceholder(label: "Image unavailable")
                    } else {
                        loadingPlaceholder
                    }
                }
            } else {
                unavailablePlaceholder(label: "Image unavailable")
            }
        }
        .frame(maxWidth: maxWidth, maxHeight: maxHeight)
        .clipShape(RoundedRectangle(cornerRadius: Theme.radiusLG))
        .accessibilityLabel("\(senderLabel): photo attachment")
        .contentShape(Rectangle())
        .onTapGesture {
            // Only a displayable source (local preview or a remote URL,
            // even one that ends up failing) opens the lightbox -- the
            // "no source at all" unavailablePlaceholder branch has nothing
            // to expand into.
            if localPreview?.image != nil || remoteURL != nil {
                isLightboxPresented = true
            }
        }
    }

    @ViewBuilder
    private var videoContent: some View {
        ZStack {
            if isPlayingVideo, let url = localPreview?.videoURL ?? remoteURL {
                VideoPlayer(player: AVPlayer(url: url))
            } else {
                Rectangle().fill(Color.black.opacity(0.45))
                Button {
                    isPlayingVideo = true
                } label: {
                    ZStack {
                        Circle().fill(Theme.gold.opacity(0.85)).frame(width: 44, height: 44)
                        Image(systemName: "play.fill").foregroundColor(Theme.ink)
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: maxWidth, maxHeight: maxHeight)
        .clipShape(RoundedRectangle(cornerRadius: Theme.radiusLG))
        .accessibilityLabel("\(senderLabel): video attachment, tap to play")
    }

    @ViewBuilder
    private var gifContent: some View {
        Group {
            if let playableURL = gifPlayableURL {
                // The one place reduced-motion changes default behavior, not
                // just disables a decorative transition (design gate §4/§6).
                if reduceMotion && !gifTapped {
                    let previewURLString = message.attachmentMeta?.previewUrl ?? playableURL.absoluteString
                    Button { gifTapped = true } label: {
                        ZStack {
                            AsyncImage(url: URL(string: previewURLString)) { phase in
                                if let image = phase.image { image.resizable().aspectRatio(contentMode: .fit) }
                                else { loadingPlaceholder }
                            }
                            Image(systemName: "play.circle.fill")
                                .font(.system(size: 32))
                                .foregroundColor(Theme.gold.opacity(0.85))
                        }
                    }
                    .buttonStyle(.plain)
                } else {
                    // Task 20260905-attachment-lightbox (design gate §3):
                    // the lightbox trigger only fires once the GIF is
                    // already rendering here -- not on the reduced-motion
                    // tap-to-play button above, which only starts playback.
                    AnimatedGIFView(url: playableURL)
                        .contentShape(Rectangle())
                        .onTapGesture { isLightboxPresented = true }
                }
            } else {
                unavailablePlaceholder(label: "Image unavailable")
            }
        }
        .frame(maxWidth: maxWidth, maxHeight: maxHeight)
        .clipShape(RoundedRectangle(cornerRadius: Theme.radiusLG))
        .accessibilityLabel("\(senderLabel): GIF attachment")
    }

    private var fileContent: some View {
        let filename = message.attachmentMeta?.filename ?? "File"
        return Button {
            if let url = remoteURL { UIApplication.shared.open(url) }
        } label: {
            HStack(spacing: Theme.spacingSM) {
                Image(systemName: "doc.fill").foregroundColor(Theme.gold)
                Text(filename)
                    .font(.inter(Theme.fontBody))
                    .foregroundColor(Theme.parchment)
                    .lineLimit(1)
                Spacer(minLength: Theme.spacingSM)
                Image(systemName: "arrow.down.circle")
                    .foregroundColor(Theme.textSecondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(senderLabel): file attachment, \(filename), double tap to download")
    }

    private var loadingPlaceholder: some View {
        ZStack {
            Rectangle().fill(Theme.gold.opacity(0.12))
            ProgressView().tint(Theme.gold)
        }
    }

    private func unavailablePlaceholder(label: String) -> some View {
        VStack(spacing: 4) {
            Image(systemName: "photo").foregroundColor(Theme.textSecondary)
            Text(label).font(.inter(Theme.fontXXS)).foregroundColor(Theme.textSecondary)
        }
        .frame(maxWidth: .infinity, minHeight: 120)
        .background(Theme.gold.opacity(0.06))
    }
}

// ── Tap-to-expand attachment lightbox (task 20260905-attachment-lightbox) ───
// One shared viewer for both AttachmentContentView call sites (imageContent,
// gifContent), presented via .fullScreenCover -- design gate §5/§6/§7/§8.
//
// Deviation from design-notes.md §6 worth flagging explicitly: the spec asks
// for a `matchedGeometryEffect` shared between the inline bubble media and
// this view so the media visually morphs from its inline position/size into
// the full-screen frame. `matchedGeometryEffect` only resolves within a
// single view hierarchy evaluated in one geometry pass -- content presented
// via `.fullScreenCover` (or `.sheet`) is a separate hosting hierarchy, so a
// shared namespace across that boundary does not actually animate (a well
// documented SwiftUI limitation; iOS 18's new `.navigationTransition(.zoom)`
// covers the analogous NavigationStack-push case but has no counterpart for
// sheet/fullScreenCover presentation). Implementing it literally as written
// would silently no-op, not partially work. Standing in for it: a plain
// scale+fade on the media only (backdrop is a static material, not part of
// the animation), timed exactly per §6/§7 (300ms .easeOut open / 220ms
// .easeInOut close, "exit faster than enter"; skipped outright, not
// shortened, under Reduce Motion). This still satisfies Q18 ("communicates
// state -- expanding into focus / collapsing back") and is the same
// cost/benefit call the web implementation already made for its own
// shared-element tracking (frontend.json step 3: "no full FLIP/shared-element
// machinery... disproportionate lift"), just arrived at independently here
// because fullScreenCover forces the same conclusion technically rather than
// by choice. Every other decision (fullScreenCover + glassCard-style material
// backdrop, dismiss mechanism, GIF restart-from-frame-0, no caption, 44×44
// scrimmed close button) is implemented exactly as specified.
struct AttachmentLightboxView: View {
    enum Kind {
        case image(UIImage?)
        case gif(URL)
    }

    let kind:            Kind
    let remoteImageURL:  URL?
    let senderLabel:     String
    let onDismiss:       () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isExpanded = false

    private var showsExpanded: Bool { isExpanded || reduceMotion }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            backdrop

            media
                .padding(Theme.spacingLG)
                .scaleEffect(showsExpanded ? 1 : 0.85)
                .opacity(showsExpanded ? 1 : 0)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            closeButton
        }
        .ignoresSafeArea()
        .contentShape(Rectangle())
        .onTapGesture { dismiss() }
        .onAppear {
            if reduceMotion {
                isExpanded = true
            } else {
                withAnimation(.easeOut(duration: 0.3)) { isExpanded = true }
            }
        }
    }

    // Same "material + warm tint" doctrine as DashboardComponents.swift's
    // glassCard, not a new blur recipe (design gate §5).
    private var backdrop: some View {
        ZStack {
            Rectangle().fill(.ultraThinMaterial)
            Rectangle().fill(Theme.ink.opacity(0.93))
        }
        .ignoresSafeArea()
    }

    @ViewBuilder
    private var media: some View {
        switch kind {
        case .image(let localImage):
            if let localImage {
                Image(uiImage: localImage)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .accessibilityLabel("\(senderLabel): photo attachment, expanded")
            } else if let url = remoteImageURL {
                AsyncImage(url: url) { phase in
                    if let image = phase.image {
                        image.resizable().aspectRatio(contentMode: .fit)
                    } else if phase.error != nil {
                        unavailablePlaceholder
                    } else {
                        // Plain spinner placeholder for the expanded view's
                        // own load state -- no bespoke loading treatment
                        // invented for this (design gate §5, Q17).
                        ProgressView().tint(Theme.gold)
                    }
                }
                .accessibilityLabel("\(senderLabel): photo attachment, expanded")
            } else {
                unavailablePlaceholder
            }
        case .gif(let url):
            // A fresh AnimatedGIFView instance -- restarts from frame 0
            // rather than syncing to the inline renderer's phase (design
            // gate §3).
            AnimatedGIFView(url: url)
                .accessibilityLabel("\(senderLabel): GIF attachment, expanded")
        }
    }

    private var unavailablePlaceholder: some View {
        VStack(spacing: 4) {
            Image(systemName: "photo").foregroundColor(Theme.textSecondary)
            Text("Image unavailable").font(.inter(Theme.fontXXS)).foregroundColor(Theme.textSecondary)
        }
    }

    // Bright glyph over its own dark scrim so AA contrast (4.5:1) holds
    // regardless of what's behind the blur -- not Theme.textSecondary, which
    // is only tuned for contrast against this app's opaque bubble fills
    // (design gate §8, Q14). 44×44 tap target matches
    // StagedAttachmentChipView's existing close-button convention.
    private var closeButton: some View {
        Button(action: dismiss) {
            ZStack {
                Circle().fill(Color.black.opacity(0.3))
                Image(systemName: "xmark")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(Theme.parchment)
            }
            .frame(width: 44, height: 44)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .padding(.top, Theme.spacingSM)
        .padding(.trailing, Theme.spacingSM)
        .accessibilityLabel("Close")
    }

    private func dismiss() {
        guard !reduceMotion else {
            onDismiss()
            return
        }
        // Exit faster than enter (design gate §6): 220ms vs. 300ms on open.
        withAnimation(.easeInOut(duration: 0.22)) { isExpanded = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { onDismiss() }
    }
}

// TopSafeAreaClearance.swift — shared guard that keeps a screen's top row clear
// of the status bar / notch / Dynamic Island.
//
// Why this exists (task 20261206-notes-edit-button-editor-top-inset): commit
// cba7514f fixed "header under the Dynamic Island" only inside
// AnnouncementBannerCropView with inline max(reported, window) insets. The same
// class of bug (SwiftUI safe-area propagation unreliable in nested sheets)
// came back in NoteEditorView because that fix was never generalized. Any new
// screen that can be presented in a sheet should use this instead of
// re-deriving insets per call site.

import SwiftUI
import UIKit

enum TopSafeAreaClearance {
    /// Real safe-area insets of the key window (zero when unavailable, e.g. previews).
    static var windowInsets: UIEdgeInsets {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first(where: { $0.isKeyWindow })?
            .safeAreaInsets ?? .zero
    }

    /// Extra top padding needed so content at `minY` (global coordinates) that
    /// already received `reported` top inset clears the window's `windowTop`.
    /// Zero for a page-sheet card already below the status bar.
    static func deficit(windowTop: CGFloat, minY: CGFloat, reported: CGFloat) -> CGFloat {
        max(0, windowTop - minY - max(0, reported))
    }
}

private struct TopClearanceProbeKey: PreferenceKey {
    static var defaultValue: CGSize? { nil }
    static func reduce(value: inout CGSize?, nextValue: () -> CGSize?) { value = value ?? nextValue() }
}

private struct TopSafeAreaClearanceModifier: ViewModifier {
    let enabled: Bool
    @State private var extra: CGFloat = 0

    func body(content: Content) -> some View {
        if enabled {
            content
                .padding(.top, extra)
                .background(
                    GeometryReader { g in
                        // width = global minY, height = top inset this view received.
                        Color.clear.preference(
                            key: TopClearanceProbeKey.self,
                            value: CGSize(width: g.frame(in: .global).minY, height: g.safeAreaInsets.top)
                        )
                    }
                )
                .onPreferenceChange(TopClearanceProbeKey.self) { probe in
                    guard let probe else { return }
                    let needed = TopSafeAreaClearance.deficit(
                        windowTop: TopSafeAreaClearance.windowInsets.top,
                        minY: probe.width, reported: probe.height)
                    if abs(needed - extra) > 0.5 { extra = needed }
                }
        } else {
            content
        }
    }
}

extension View {
    /// Pads the top by whatever the status bar / Dynamic Island still covers.
    func topSafeAreaClearance(enabled: Bool = true) -> some View {
        modifier(TopSafeAreaClearanceModifier(enabled: enabled))
    }
}

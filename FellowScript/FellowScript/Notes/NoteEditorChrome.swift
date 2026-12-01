import SwiftUI
import UIKit

// Layout helpers for NoteEditorView's header / verse bar / format toolbar
// (task 20261201-note-ui-tap-fixes).

/// Minimum comfortable touch target (Apple HIG).
let noteEditorMinTapTarget: CGFloat = 44

extension View {
    /// Keeps the visual size of a control but gives it a >= 44pt hit area.
    func noteEditorTapTarget(width: CGFloat? = nil, height: CGFloat = noteEditorMinTapTarget) -> some View {
        frame(minWidth: width ?? noteEditorMinTapTarget, minHeight: height)
            .contentShape(Rectangle())
    }

    /// Pads the top by whatever the status bar / Dynamic Island still covers.
    /// The editor is presented as a sheet (sometimes sheet-on-sheet, sometimes
    /// full height) and the safe area SwiftUI reports inside it can be 0 while
    /// the content still starts at the very top of the screen, which put the
    /// close button over the clock. If this view's frame touches the top of
    /// the screen, add the window's top inset minus what SwiftUI already
    /// applied; otherwise add nothing (inline iPad panel, form-sheet, etc.).
    func noteEditorTopInsetShortfall(_ shortfall: Binding<CGFloat>) -> some View {
        background(
            GeometryReader { geo in
                Color.clear
                    .onAppear { shortfall.wrappedValue = Self.shortfall(geo) }
                    .onChange(of: geo.size) { _, _ in shortfall.wrappedValue = Self.shortfall(geo) }
                    .onChange(of: geo.safeAreaInsets.top) { _, _ in shortfall.wrappedValue = Self.shortfall(geo) }
            }
        )
    }

    private static func shortfall(_ geo: GeometryProxy) -> CGFloat {
        guard geo.frame(in: .global).minY < 1 else { return 0 }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow)
        let windowTop = window?.safeAreaInsets.top ?? 0
        return max(0, windowTop - geo.safeAreaInsets.top)
    }
}

// TopSafeAreaClearance.swift — the key window's real safe-area insets.
//
// History: task 20261206-notes-edit-button-editor-top-inset added a
// `.topSafeAreaClearance()` modifier here that measured a row's position via a
// preference and padded it on a second layout pass. Task
// 20261207-note-editor-header-overlap removed it: on the note editor it padded
// only the measured row while sibling rows kept their first-pass frames, which
// stacked the header under the format toolbar. The editor's real cause
// was an unused NavigationStack zeroing the top safe area; fix a missing inset
// at its source instead of re-padding after layout.
//
// `windowInsets` stays as the shared source for screens that genuinely need
// the window inset (AnnouncementBannerCropView).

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
}

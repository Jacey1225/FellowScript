# Bundled font licenses

Fonts bundled in this directory for the "Ember Glass" visual system
(task `20260827-ember-glass-chat-rewrite`), replacing the previous
`Font.playfair()`/`Font.lora()` builders that silently resolved to system
fonts (SF Pro Rounded / New York) despite their names.

## Playfair Display

- Files: `PlayfairDisplay-Regular.ttf`, `PlayfairDisplay-SemiBold.ttf`,
  `PlayfairDisplay-Bold.ttf`, `PlayfairDisplay-Italic.ttf`
- Source: Google Fonts (`google/fonts` repo, `ofl/playfairdisplay`), converted
  from the published variable font to static per-weight instances via the
  legacy Google Fonts CSS v1 API (same upstream font data, static-instance
  delivery — needed because SwiftUI's `Font.custom(name:size:)` looks up a
  font by a single PostScript name and does not resolve variable-font weight
  axes on its own).
- License: **SIL Open Font License, Version 1.1** (full text: `OFL-PlayfairDisplay.txt`
  in this directory, fetched directly from `google/fonts` and verified to be
  OFL 1.1, matching the project's expected-outcome check from the design gate).
- OFL 1.1 permits bundling/embedding in a closed-source commercial app at no
  royalty; the only obligations are (a) this license text ships alongside the
  font files (see `OFL-PlayfairDisplay.txt`) and (b) the font name is not used
  to imply endorsement of the app by the Playfair Display Project Authors.
  Both are satisfied: the license file is bundled here and the app does not
  claim any endorsement.
- PostScript names actually used by `Theme.swift`'s `Font.playfair()` /
  `Font.verseRef()` builders: `PlayfairDisplay-Regular`, `PlayfairDisplay-SemiBold`,
  `PlayfairDisplay-Bold`, `PlayfairDisplay-Italic` (verified against each file's
  `name` table — matches the filename in every case).

## Inter

- Files: `Inter-Regular.ttf`, `Inter-SemiBold.ttf`, `Inter-Bold.ttf`
- Source: Google Fonts (`google/fonts` repo, `ofl/inter`), same static-instance
  delivery method as above.
- License: **SIL Open Font License, Version 1.1** (full text: `OFL-Inter.txt` in
  this directory). Same permissions/obligations as Playfair Display above —
  bundling is permitted, license text is bundled, no endorsement is implied.
- PostScript names actually used by `Theme.swift`'s `Font.inter()` builder
  (introduced this task, replacing the retired `Font.lora()`, which rendered
  system New York despite its name): `Inter-Regular`, `Inter-SemiBold`, `Inter-Bold`.

## Schibsted Grotesk

- Files: `SchibstedGrotesk-SemiBold.ttf` (task `20261008-home-wordmark-header`)
- Source: Google Fonts (`google/fonts` repo, `ofl/schibstedgrotesk`), static
  600-weight instance delivered via the Google Fonts CSS v1 API (the repo only
  publishes a variable font; same static-instance approach as above). Used for
  the "FellowScript" wordmark (`WordmarkText`, Home header, sign-in, onboarding),
  matching the website homepage.
- License: **SIL Open Font License, Version 1.1** (full text:
  `OFL-SchibstedGrotesk.txt`, fetched from `google/fonts` `ofl/schibstedgrotesk/OFL.txt`;
  copyright "The Schibsted-Grotesk Project Authors"). Same permissions and
  obligations as above: license text ships alongside the font, no endorsement implied.
- PostScript name used by `Font.schibstedWordmark()`: `SchibstedGrotesk-SemiBold`
  (verified from the file's `name` table; OS/2 weight 600, no `fvar` table, i.e. truly static).

## Announcement title fonts (task `20261009-announcements-advanced`)

Five static instances added for the announcement title font picker. Source for
all: Google Fonts, static TTF instances delivered via the Google Fonts CSS v1
API (these families publish variable fonts in `google/fonts`; same
static-instance approach as above), retrieved 2026-10-09. Each family's
`OFL.txt` was fetched from `google/fonts` (`ofl/<family>/OFL.txt`) and checked
to be SIL Open Font License 1.1. License text ships alongside each font; no
endorsement is implied. Reserved Font Names (Lora, Dancing Script) are not
modified or reused as the name of any derived font.

| File | PostScript name (from `name` table) | License file | Copyright holder |
|---|---|---|---|
| `Lora-SemiBold.ttf` | `Lora-SemiBold` | `OFL-Lora.txt` | The Lora Project Authors |
| `Oswald-SemiBold.ttf` | `Oswald-SemiBold` | `OFL-Oswald.txt` | The Oswald Project Authors |
| `DancingScript-Bold.ttf` | `DancingScript-Bold` | `OFL-DancingScript.txt` | The Dancing Script Project Authors |
| `Nunito-ExtraBold.ttf` | `NunitoExtraLight-ExtraBold` | `OFL-Nunito.txt` | The Nunito Project Authors |
| `BebasNeue-Regular.ttf` | `BebasNeue-Regular` | `OFL-BebasNeue.txt` | Dharma Type |

All five are truly static (no `fvar` table). The Nunito PostScript name is the
odd value the upstream file really carries; `AnnouncementTitleFont` uses it
verbatim. Load-tested in the app target (`UIFont(name:)` resolves for every
face; see `AnnouncementTitleFont.allResolve`).

## Verification method

Each `.ttf` file's internal `name` table was inspected directly (via
`fonttools`) to confirm its PostScript name (table entry 6) matches what
`Theme.swift` registers in `Font.playfair()`/`Font.inter()`/`Font.verseRef()`,
and each family's `OFL.txt` was fetched from the same `google/fonts` commit
that serves the font files themselves, not assumed from general knowledge of
Google Fonts' typical licensing. This satisfies the intake spec's requirement
for "a documented license check ... recorded somewhere durable" (open question 6).

## Source Serif 4

- Files: `SourceSerif4-Regular.ttf`, `SourceSerif4-It.ttf`, `SourceSerif4-Bold.ttf`,
  `SourceSerif4-BoldIt.ttf` (static instances; Bold and BoldIt added by task
  `20261223-note-viewer-one-passage` from the same release)
- Source: Adobe Fonts, `adobe-fonts/source-serif` release 4.005R (Desktop TTF).
- License: **SIL Open Font License, Version 1.1** (full text and the Adobe
  copyright line: `OFL-SourceSerif4.txt` in this directory). Copyright
  2014 - 2023 Adobe, with Reserved Font Name "Source".
- Used for Scripture text and references inside Ask AI only (`Theme.scripture()`
  and `Theme.scriptureRef()`); `Font.verseRef()` (Playfair) is unchanged for the
  Bible tab. The font name is not used to imply endorsement.
- PostScript names used: `SourceSerif4-Regular`, `SourceSerif4-It`,
  `SourceSerif4-Bold`, `SourceSerif4-BoldIt`.

## Geist

- Files: `Geist-Regular.ttf`, `Geist-SemiBold.ttf`, `Geist-Bold.ttf`,
  `Geist-Italic.ttf`, `Geist-BoldItalic.ttf` (task `20261224-note-viewer-geist`)
- Source: `vercel/geist-font` official release v1.10.0 (font version 1.900),
  the published static TTFs, unmodified.
- License: **SIL Open Font License, Version 1.1** (full text: `OFL-Geist.txt`,
  from the same release archive). Copyright The Geist Project Authors. No
  Reserved Font Name is declared. No endorsement is implied.
- Used by the note viewer only (title, section headings, body).
- PostScript names (verified from each file's `name` table):
  `Geist-Regular`, `Geist-SemiBold`, `Geist-Bold`, `Geist-Italic`,
  `Geist-BoldItalic`.

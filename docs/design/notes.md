# Notes

The Notes panel (`NotesPanel`, docked in the Reader) has two tabs — Notes and Highlights — and a full rich-text editor for creating and editing notes.

> **`public` is an edit-permission flag, not a visibility flag (as of 2026-09, task `20260903-notes-public-repurpose`).** Visibility is `group_id`-only: an empty/null `group_id` means the note is private to its owner; a set `group_id` means it's visible to every member of that group, regardless of `public`. `public` now controls whether other members of the note's group may *edit* it (deny-by-default — `False`, the column's existing default, means owner-only edit). The note's own owner can always edit/delete it; delete stays owner-only for everyone else, even when `public` is `True`.

---

## Notes Tab

Displays all personal notes (or every group member's notes when a group is selected — display is `group_id`-only, no longer re-filtered by `public`). Notes are always sorted by **creation date, newest first**.

Each note card shows:
- **Title** — Lora serif, bold
- **Editable badge** — gold "Editable" tag, group notes only, shown when `public` is `True` (i.e. other group members may edit this note) — not a visibility indicator (web; see the iOS presentation note below for the iOS treatment, which differs)
- **Verse references** — clickable tags (`Genesis 1:1`) that navigate the reader to that verse
- **Body preview** — up to 3 lines of plain text (HTML stripped)
- **Creation date** — small, right-aligned, muted label: "Today", "Yesterday", "Jul 16", or "Jul 16, 2025" for older years

```
┌────────────────────────────────┐
│ Fan into Flame         [✏] [🗑]│
│ 2 Tim 1:6                      │
│ This is active. The gift of    │
│ God is already in you, waiting │
│ to be stirred up…              │
│                       Jul 19   │
└────────────────────────────────┘
```

### iOS presentation (`NoteRow` in `NotesListView.swift`)

The iOS notes list row (`FellowScript/FellowScript/Notes/NotesListView.swift`,
`NoteRow`) shows per-note author identity and edit-permission state
differently from the web `NoteCard` above:

- **Author chip** — for a note in a group segment whose author username was
  successfully captured, the top-right trailing slot shows a small gold
  avatar (the author's real profile photo when set, falling back to an
  initials-circle otherwise — reusing `AvatarView`, the app's existing
  avatar/chip vocabulary) + username label, sourced from `FSNote.username`/
  `FSNote.profile_photo_url` (both stamped on by `NetworkService.fetchGroupNotes`/
  `searchGroupNotes` — the backend's `fetch_notes`/`search_notes` resolve a
  fresh presigned photo URL per author the same way `friends.py` does). The
  chip never renders on Personal-segment notes (always the viewer, so it
  would be redundant), and never renders a placeholder for a group note with
  a missing/uncaptured username — it's simply omitted.
- **Editable-by-group indicator** — a small `pencil.circle.fill` SF Symbol
  sits next to the note's timestamp, shown only for a group note with
  `public == true` (mirroring the web "Editable" badge), with a combined
  VoiceOver label (e.g. "Jul 19, editable by group"). Personal notes never
  show this indicator — there's no other group member who could edit one
  regardless of the flag — and the old always-shown `globe`/`lock.fill`
  visibility cue (and the Private-Only/Public-Only `VisibilityFilter` sort
  menu that went with it) were removed entirely, since visibility no longer
  depends on `public`.
- **Edit/Delete affordances** — in a group segment, swipe-to-delete and the
  context-menu Delete action are shown only for the note's own author
  (`FSNote.username` matches the viewer) — delete stays owner-only. The
  context-menu Edit action, and `NoteDetailView`'s toolbar Edit pill, are
  shown for the author *or* for any group member when the note's `public`
  flag is `true` — mirroring the backend's `update_note` non-owner branch.
  A non-author, non-public group note is read-only to everyone but its
  author. Personal notes are unaffected, since they're always self-authored.

### Search (iOS, task `20260903-notes-keyword-search`)

A custom-styled search field (`NotesSearchField` in `NotesListView.swift`,
matching the glass/gold capsule treatment already used by `ChatRootView`'s
conversation search — not a bare system `.searchable()`) sits at the top of
the Notes tab, above the group chips. It's Notes-tab only — Highlights has no
search.

- **Backend-driven, not a client-side filter** — because notes are
  server-paginated (`NotesViewModel.notes` only holds pages already fetched),
  search calls dedicated endpoints (`GET /notes/{user_id}/search`,
  `GET /groups/{user_id}/{group_id}/notes/search`) that return every matching
  note in one bounded response, so a keyword can surface an older note the
  client hasn't paginated in yet. Matches title and/or body text; replies are
  excluded server-side, same as every other notes list.
- **Segment-scoped** — search respects whichever segment (Personal or a
  selected group) is currently active, consistent with `currentGroupId`/
  `filteredNotes` everywhere else on this screen. Switching groups mid-search
  re-queries the new segment rather than showing stale results.
- **Debounce** — ~300ms after the last keystroke (`NotesViewModel.
  scheduleSearch`) before firing a request, cancelling any still-in-flight
  search for a superseded query.
- **Loading / empty states** — a plain spinner replaces the magnifying-glass
  icon while a query is in flight; a minimal single-line "No notes found for
  ‘…’" message (no illustration) covers the no-match case, per this app's
  default empty-state treatment.
- **Clearing** — the field's fade-in `×` button (a functional state cue, not
  decorative motion) resets the query and returns to the normal unfiltered,
  paginated list with no lingering search state.

### Pull-to-Refresh Reliability (iOS, task `20260910-refresh-clobber-live-rootcause`)

Root-cause fix for a group-notes pull-to-refresh data-loss bug, confirmed via
a live device capture against production after three prior "fixed" attempts
each reproduced again in the shipped build.

- **Cache ownership** — `DiskCache` keys are single-owner: exactly one screen
  writes each key, every other consumer only reads it. The Dashboard's home
  screen previously wrote a personal-notes-only page into the same
  `notes:<uid>` key `NotesViewModel` owns (writing the full personal + every
  group merged set), clobbering every group note out of that key on each app
  launch. The Dashboard now owns its own `dashboardNotes:<uid>` key instead.
- **Cache-first is initial-load-only** — `NotesViewModel`'s "show last-known
  data instantly" disk-cache read now only applies to in-memory state on the
  screen's very first load, never on a pull-to-refresh or a `.task` re-fire.
  Re-applying a disk read over already-displayed live data on every refresh
  was what let a stale/poisoned cache instantly empty a group's notes the
  moment a refresh started, before any network request even returned.
- **A cancelled refresh round persists nothing** — if any segment of a
  refresh is cooperatively cancelled (e.g. the screen refreshing while the
  user navigates away), nothing from that round is written back to disk. A
  cancelled round proves nothing about the true current state, so it can no
  longer re-poison the cache with a stale in-flight snapshot.
- **Inline refresh notice** — if a background segment refresh fails (not
  cancelled — a genuine fetch/decode failure), a small warm, non-blocking
  banner ("Some notes couldn't be refreshed just now — showing what's
  already loaded. Pull down to try again.") appears above the list. It's a
  plain inline row, not a blocking alert, and clears automatically once a
  refresh succeeds; pull-to-refresh remains the retry action.

The same cache-ownership and cancelled-round-persists-nothing principles were
also applied to the Account screen's data refresh (see `docs/design/account.md`).

---

## Highlights Tab

Lists all verse highlights for the user (or group, if a group is selected) as clickable rows, sorted by book → chapter → verse. Clicking a row navigates the reader to that verse.

Group view shows a colored dot and the username of each member's highlight.

---

## Group Selector

A compact dropdown on the right side of the tab bar switches between **Personal** (your own notes) and any study groups you belong to. In group view, all members' notes for that group appear — display is `group_id`-only, not filtered by `public`.

---

## Filter & Sort Panel

The filter icon (top-right of the Notes header) opens a panel with:
- **Sort by date** — Newest first / Oldest first
- **Filter by** — Book, Title, Date, or User (group view only)

---

## Note Editor

Opening a note or tapping **New** replaces the sidebar with a full editor:

### Header bar
- Cancel button (left)
- "Allow group to edit" toggle (centre) — switch controlling whether other
  members of the current group may edit this note; shown only when the
  editor is open in a group context (a personal note has no other group
  member to grant edit access to). Group attachment itself is separate and
  automatic: opening the editor from a group tab always tags the note with
  that group's id, independent of this toggle.
- Save button (right)

### Verse bar
Linked verse tags with a `×` to remove; a `+` button opens `VerseSelector` to add more.

### Formatting toolbar
Bold · Italic · Underline · Highlight (`<mark>`) · Text color (six swatches)

All formatting uses `execCommand` on a `contentEditable` div. The toolbar buttons light up gold when the cursor is inside the corresponding format.

### Writing area
- Title: auto-resizing `<textarea>`, large Playfair Display
- Body: `contentEditable` div with placeholder "Start writing…"

### Save failure
If the save is rejected — most commonly a 422 from the Guideline 1.2 content filter (`backend/moderation/content_filter.py`) — the editor stays open with the title/body exactly as typed and shows the server's message (a toast on web, an alert on iOS) instead of closing. As of 2026-08, the filter only rejects genuinely explicit content (ordinary profanity is allowed), and the message names the specific flagged word/phrase in a warm, on-brand tone rather than a generic "contains language that isn't allowed" notice, so the user knows exactly what to revise. The editor only dismisses after a save actually succeeds, so a flagged note can be revised and resubmitted without retyping it.

### iOS presentation (`NoteEditorView.swift`)

The iOS editor (`FellowScript/FellowScript/Notes/NoteEditorView.swift`) uses the same
interactions as above, restyled to match the app's warm-bloom / glass-card visual
language shared with the Dashboard and Chat screens. Appearance-only — every
binding, async save flow, and the fragile `Text`/`RichTextEditorView` ZStack
pairing described above are unchanged.

- **Background** — `Theme.bgPage` plus two `RadialGradient` blooms (same values
  as `ChatRootView`), replacing the old flat `Theme.islandBg` fill.
- **Header, verse bar, format toolbar** — no longer sit on opaque strips; they
  float transparently on the bloom. The format toolbar is wrapped in a single
  `glassCard(cornerRadius: 16)` tile.
- **Writing area** — the Title + body block is wrapped in one
  `glassCard(cornerRadius: 20)` tile, matching how every other content block in
  the app (note cards, group activity, bookmarks) is glass-carded.
- **"+ Verse"** — a solid filled pill (`Theme.gold` fill/stroke) instead of the
  old dashed outline; the `VerseTag` capsule's border uses the same glass
  hairline gradient as `glassCard()` instead of a flat gold stroke.
- **Header controls** — Cancel is a 36×36pt ghost icon chip (`xmark`); the
  edit-permission control is an icon-badge pill (`pencil`/`lock` +
  "Group Can Edit"/"Owner Only") that flips state on tap, shown only for a
  note that has a group (mirrors the web toggle's same group-context gate);
  Save is relocated out of the header to a 48×48pt gradient circular FAB
  pinned bottom-right, floating above the writing card. It shows a
  `checkmark` icon, swaps to a spinner while saving, and is disabled while
  saving — identical state logic to before, just repositioned.
- **Read-only mode** — still hides the edit-permission badge, Save FAB,
  "+ Verse", and toolbar; a small top-trailing `checkmark` icon chip ("Done")
  replaces the old text button in the position where Save would otherwise
  be, and still dismisses the editor.

---

## Note Detail

Tapping a note card opens a detail view showing the full rich-text body (`NoteBody` renderer), linked verse tags, and — in group view — a reply thread with a reply input.

### iOS presentation (`NoteDetailView` in `NotesListView.swift`)

**Current layout ("One Passage", `Notes/NoteDetailView.swift`):** the note is
read in swipeable pages with a progress bar and a previous / Listen / next
bottom bar. The title, section headings and body use bundled Geist; the date
and other controls use Inter. In the iPad inline panel the header shows the
title only from page 2 on, since page 1 already carries it. The notes below
describe the earlier Direction B restyle and are kept for history.

The iOS read-only note viewer (`FellowScript/FellowScript/Notes/NotesListView.swift`,
`NoteDetailView`) ships **Direction B — "Elevated CTA, lighter chrome"** of the
restyle explored in `.claude/pipeline/20260813-note-viewer-mockups/design-notes.md`.
Appearance-only, like the `NoteEditorView` restyle above — `Close`'s `dismiss()`,
`Edit`'s nested `NoteEditorView` sheet wiring (same `onSave` closure, same
`.presentationDetents([.large])` / `.presentationCompactAdaptation(.fullScreenCover)`
pair fixing the sheet-nesting regression from `20260810-note-editor-save-cancel-overlap-v2`),
and the `note.title` / `note.formattedTimestamp` / `note.text` data flow are all
unchanged.

- **Background** — the same `Theme.bgPage` plus two `RadialGradient` blooms
  used by `ChatRootView`/`NoteEditorView`, replacing the old flat fill.
- **Body** — deliberately **not** wrapped in a `glassCard` (unlike
  `NoteEditorView`'s writing area): this is read-only content, and skipping
  the card keeps a long note's reading column full width.
- **Close** — a `ghostPill` (text-only outline capsule, secondary weight),
  nav-bar leading, replacing the old plain `Button("Close")`.
- **Edit** — a `gradientPill` (solid gold-gradient capsule CTA, primary
  weight), nav-bar trailing, replacing the old plain `Button("Edit")`. The
  asymmetric Close/Edit pill weighting mirrors `AccountView`'s CTA hierarchy
  and signals Edit as the primary action from this screen.
- **Date** — rendered through the shared `sectionLabel()` eyebrow treatment
  (tracked, uppercase, muted gold) instead of a plain caption; still hidden
  entirely when `note.formattedTimestamp` is empty.
- **Divider** — a 1pt `Theme.goldGradient` rule in place of the old plain
  `Divider()`, same position/role.

#### Dictation / Read Aloud (task `20260914-dictation-tts`)

`NoteDetailView`'s trailing toolbar carries a compact icon-only pill (a
`speaker.wave.2` glyph, `ghostPill`'s outline treatment applied to an icon
instead of a text label) placed immediately left of the `Edit` pill, reading
the full note body aloud (HTML-stripped, untruncated — unlike the list
card's `preview`) via the same on-device `SpeechController` service the
Bible Reader uses (`docs/design/bible-reader.md`). Always shown regardless
of `canEdit` — reading aloud isn't an ownership-sensitive action the way
editing is. Toggle-to-stop, same icon-fill/pulse speaking state as the
Bible Reader's button; playback stops automatically when the sheet is
dismissed, the app backgrounds, or dictation starts on the Bible screen
instead (one shared synthesizer app-wide).

#### iPad inline detail

In the iPad workspace Notes panel (regular width), tapping a note shows the
detail inline in the panel instead of a centered sheet: a header with a Back
arrow, the title and the Read-aloud / Send in chat / Edit actions, then the
same body, replies and inline reply composer. Back returns to the list with
scroll and loaded notes intact. Edit and Edit-reply swap to the inline editor
and Send in chat opens the picker directly, so no sheets stack. iPhone and
compact width (including Slide Over) keep the sheet.

#### Reply composer (`ReplyComposerSheet`)

The reply input presented from `NoteDetailView` ("Add a Reply") carries the
same rich-text formatting capability as `NoteEditorView`: a Bold / Italic /
Underline / Highlight / Text color toolbar above the writing area, reusing
`RichTextEditorController` / `RichTextEditorView` / `FormatButton` verbatim
from `Utils/RichText.swift` and `NoteEditorView.swift`. Each reply composer
session gets its own `RichTextEditorController` instance (independent of any
open `NoteEditorView`). A posted reply's `text` is HTML, produced by the same
live-content → tracked-output → plain-text fallback chain `NoteEditorView`
uses on save — stored through the existing `post_reply` endpoint with no
backend changes, since notes and replies already share one `text` column and
content-filter path. The composer omits `NoteEditorView`'s title field, verse
tagging, and edit-permission toggle — those don't apply to a reply.

#### Reply Edit (task `20260904-reply-edit-button`)

Each reply card (`NoteDetailView.replyCard`) shows a top-right `gradientPill`
"Edit", the same pill/idiom as the parent note's own toolbar Edit — gated by
a per-reply mirror of `canEdit` (the reply's own author, or any group member
when the reply's own `public`/group-edit flag allows it; hidden, not
disabled, when authorship can't be confidently resolved). Tapping it opens
the same `NoteEditorView` the parent note uses, pre-populated with that
reply's real title/text/verses.

Two plumbing fixes underpin this, both scoped narrowly rather than as a new
endpoint or editor:

- **Real reply ids** — `GroupsManager.fetch_replies` now re-attaches each
  reply's real row id (previously discarded once `lookup()`'s result was
  unwrapped into a flat list) under an `"id"` key, which flows through the
  group-replies route unchanged. `NetworkService.fetchReplies` decodes that
  id onto `FSNote.id` instead of synthesizing a throwaway UUID, so a reply's
  identity survives past the current render pass.
- **Save path keyed off the note actually being saved** — the reply Edit
  sheet calls `service.saveNote(_:editingId:userId:)` directly (the same
  `PUT /notes/{userId}?note_id=` endpoint the parent note's edit flow already
  uses) with `editingId: saved.id`, then patches the matching entry in
  `NoteDetailView`'s own `replies` array in place — no full reload, and no
  write to `NotesViewModel.notes` (which would otherwise make the reply
  wrongly appear as a top-level note in the main Notes list). A save failure
  surfaces as the same inline error `NoteEditorView` already shows for the
  parent note's edit flow.

---

## AI-Generated Note Edit Permission (Scheduled Devotions)

Scheduled devotions (internal: agent "heartbeat" events, `AgentHeartbeats`, configured via iOS's
`EventSetupSheet`) can be tied to a group, so the note the agent generates on
fire inherits that group's `group_id`. A dedicated "EDIT PERMISSION" toggle
on the event's Details screen — shown only once a group is selected, mirroring
`NoteEditorView`'s own group-gated control — sets a deny-by-default
`notes_public` field on the heartbeat (`agent_heartbeats.notes_public`,
default `False`). This is stored explicitly at configuration time rather than
inferred from the agent's per-fire response: it's threaded through to every
note that heartbeat generates, controlling whether other group members may
edit that AI-authored note (never whether it's visible — visibility is still
`group_id`-only, same as any other note).

---

## Creation Date Storage

`created_at` is set at INSERT time and never modified on edits. `timestamp` is bumped on every edit. The frontend sorts by `created_at` (falling back to `timestamp` for legacy notes) and displays `created_at` as the date label on each card.

---

## Sharing (iOS)

Notes cannot be shared. Long-pressing a highlight (Highlights tab or highlight search) or a verse in the reader shares the reference, the verse text and a link that opens the verse (`https://fellowscript.com/v/<book>/<chapter>/<verse>`).

Share links open a confirm screen in the app and never send anything on their own: `/u/<username>` asks "Send a friend request to <username>?", `/g/<public_id>` shows the published group and a "Request to join" button (the host still approves). Parsing is strict and deny-by-default; anything that is not exactly one of these shapes is ignored. Username links are guessable and not revocable (a rename invalidates them). The landing pages, AASA entries and nginx snippets for these paths are prepared in the repo and are not applied to the server until confirmed.

Group announcements share the group name, title and date plus the `/g/<public_id>` request-to-join link, only when the group has a published Explorer listing; the description, location, links and payment handles are never shared.

# Account

The Account page (`/account`) lets users manage their profile, view their subscription, and delete their account. It is available on both the web and iOS clients.

---

## Sections

### Back Navigation (web, 2026-09-06)

A visible "Back" control sits above the profile header on the web Account page, next to (not
replacing) the persistent `AppNav` Home/Read/Account menu — the app's navigation-visibility
convention favors an explicit on-page control over relying on the browser/webview's own implicit
back gesture. Clicking it returns to whatever page was visited immediately before `/account`
(`navigate(-1)`), guarded by react-router's own `window.history.state.idx`: a value greater than
zero confirms this browser tab actually has a prior in-app entry to go back to, so a bare
`navigate(-1)` never lands the user outside the app (an external referrer, a blank tab) when
`/account` was the first route loaded — a direct link, a bookmark, or a freshly opened desktop
window. In that no-prior-page case, the control falls back to `/reader`, the same page users land
on immediately after signing in. Because the Tauri desktop app loads this same live web bundle in
a `HashRouter`-based webview, this one fix covers both the web and desktop clients — there is no
separate desktop-specific navigation surface. No equivalent control exists on iOS, which already
uses native push/pop navigation.

### Profile
- Displays `username` and `email`
- Edit form for updating either field, resetting password, or setting **Timezone** — a searchable list of IANA names (e.g. `America/Los_Angeles`) on both platforms: an antd `Select` on web, a `.searchable` `List` sheet (`TimeZonePickerSheet`) on iOS, sourced from `Intl.supportedValuesOf('timeZone')` / `TimeZone.knownTimeZoneIdentifiers` respectively
- Changes go to `PUT /user/{user_id}`
- Timezone determines when the nightly data backup runs for that user — always their own local 3am, not a fixed server time (see [Data → Nightly Backup Database](../architecture/data.md))

### Subscription Card (`SubscriptionCard`)

| State | Display |
|---|---|
| Free plan | "Free Plan" header, active badge, usage limits, upgrade prompt |
| Paid (group) | Plan name, billing period, card brand + last 4, cancel option |

There is only one paid tier — **Group** (any number of members), priced by member count. There is no
separate "individual" plan; a 1-member group plan covers that case.

Upgrade prompt: "Upgrade to unlock unlimited notes, scheduled devotions, and notifications. Free includes 1 scheduled devotion; paid plans let you have as many as you like, such as one for morning and one for bedtime."

Clicking **Upgrade** on web opens a Stripe Checkout session (`POST /subscriptions/stripe/checkout`). On iOS and iPad the purchase surface depends on the App Store storefront (`WebCheckoutGate`, StoreKit `Storefront.current`, fail closed): in the **US storefront only** the card shows a seat stepper (1 to the server's `max_seats`), the server price from `GET /subscriptions/quote` and a "Subscribe on the web" button that opens `fellowscript.com` in the system browser (the same button appears in the upgrade prompt and the post-tour subscribe prompt). Every other storefront, and an unknown or slow lookup, keeps the StoreKit 2 flow (`StoreKitManager`) with no link and no website wording. A user with an active Apple plan sees "manage in Apple Settings" only; seats are never edited in-app.

**"What's included" disclosure (iOS)** — both the active-subscriber row and the pre-purchase
member-count picker include a tappable "What's included" row (`chevron.down`/`chevron.up`)
that expands in place to list the plan's benefits: unlimited notes, unlimited scheduled devotions (wire name `agent_events`),
and shared group access for up to the selected/purchased member count. (The former "unlimited
agent notifications" line was removed 2026-08-26 along with the user-authored notification
feature — see the Notifications note below.) Free-tier caps shown in each line are read live
from `AccountViewModel.usage`
(`FSUsage`, mirroring the backend's `FREE_LIMITS`/`NOTES_WINDOW_DAYS`) so they never drift out

The usage endpoint also returns `note_chars: {unlimited, limit}` — the caller's per-plan per-note character limit (`FREE_NOTE_CHAR_LIMIT` 30,000 for free, `PAID_NOTE_CHAR_LIMIT` 100,000 for paid; `unlimited` is always false). The note editor reads `limit` from here for its counter; over-limit writes get a 403 with `resource: "note_chars"`. Free users see the upgrade prompt; paid users (already on the top plan) see only the limit message, no upgrade CTA. AI-generated notes are exempt; existing over-cap notes can only shrink.
of sync with server-enforced limits; a static fallback covers the brief window before usage
loads. Collapsed by default in both states, matching the app's existing progressive-disclosure
pattern (e.g. `seatCountEditRow`).

### Danger Zone

Account deletion requires the user to type their username as confirmation, then press **Delete Account**.

- **iOS**: tapping the button with an empty confirmation field shows an alert ("Type your username to confirm you want to delete your account.") instead of proceeding — the button stays tappable when the field is empty specifically so this error can surface, but stays disabled (as before) for any non-empty, non-matching input.
- **Web**: `DELETE /user/{user_id}` is called; on success the user is signed out and redirected to `/signin`.
- **iOS**: `NetworkService.deleteUser(userId:)` is awaited first; `signOut()` is called after on `MainActor` (no race condition).

The delete endpoint manually removes owned notes, nulls message and devotion author fields, then deletes the user row. All remaining related rows (subscriptions, highlights, bookmarks, agents) cascade automatically via FK constraints.

### Scheduled devotions (internal: Events / heartbeats)

> With flag `ask_ai_default_agent` on (task 20261106-remove-agents-ask-ai) the Account page has no agents section: no create, rename, enable/disable or delete, and no agent picker when setting up a devotion. An "AI assistant" card points to Ask AI in Messages, and "New scheduled devotion" is always enabled. Devotions run against the user's single default AI and the push title is the fixed "Scheduled Devotion". See [Ask AI](ask-ai.md).

User-facing term (renamed from "Events" / "Agent events"): "scheduled devotions". Each row lists one
scheduled devotion (internal name: agent heartbeat): every day at the chosen time your AI study
partner writes a devotion and saves it as a note, even when the app is closed. Free plan includes 1 in total;
paid plans: as many as you like. Code, routes and analytics keep the internal names (see the naming table in
`docs/index.md`). Edit/Delete are reachable via a long-press context menu on both
platforms.

**Manual "execute now" trigger (iOS only, 2026-09-01; force-fire, 2026-09-01).** Each `EventRow`
also has an always-visible yellow play-button that fires that specific heartbeat immediately, via
the same `POST /agent/{user_id}/{agent_id}/{heartbeat_id}/commit_heartbeat` endpoint the
server-side scheduler uses for automatic due-heartbeat firing, but always sending `"force": true`
in the request body. A forced fire **always succeeds** (generates and saves a note) even if the
heartbeat already fired today — by schedule or an earlier manual force-fire — without disturbing
the scheduler's own once-per-day claim: the scheduler still fires each heartbeat at most once per
user-local calendar day regardless of how many forced fires also happen that day. The button
disables itself (with a spinner) while its own request is in flight, so it can't be double-tapped
into firing two overlapping requests for the same heartbeat; server-side, a narrower claim
independent of the daily one also denies a second concurrent forced fire for the same heartbeat
(e.g. two devices tapping at once), rather than letting both through. Firing still counts against
the same weekly free-tier notes cap as any other note-producing action, unlimited per day
otherwise. The button surfaces its outcomes distinctly: success (self-dismissing confirmation
banner, usage refreshed), the same-instant concurrent-forced-fire race (same banner, non-error
styling — proposed copy, see `.claude/pipeline/20260901-heartbeat-manual-force-fire/frontend.json`),
free-tier cap hit (the existing "Free Plan Limit" alert), or any other failure (the existing
"Agent Error" alert). No equivalent control exists on web yet.

**Group tagging (2026-09-02).** The event-setup details step (iOS: `EventSetupSheet`'s
`detailsScreen`; web: the event modal's details step, `evStep === 2`) has a gold pill-button
that drops down a submenu of the user's groups, plus a "No Group" option, styled with the
same filled-gold-pill visual system used elsewhere (iOS: `Theme.goldGradient` on a `Capsule`,
matching `Chat/PillButton.swift`; web: the `--gold`/`--gold-dim`/`--gold-light` gradient
already used by `.note-editor-save`). Selecting a group sets `group_id` on the heartbeat being
created/edited; it round-trips through `add_heartbeat`/`update_heartbeat`/`get_heartbeats` and
is visible again when the event is reopened for editing on either platform. The group list is
sourced from data each platform already fetches elsewhere (iOS: `NetworkService.fetchContacts`;
web: per-id `GET /groups/{user_id}/{group_id}` lookups, mirroring `useNotes.js`'s `loadGroups`)
rather than a new endpoint. Server-side, a submitted `group_id` is validated against the
authenticated user's own group membership before being persisted (mirroring `notes.py`'s
create/update IDOR guard) — a `group_id` for a group the caller doesn't belong to is rejected
with 403 rather than silently trusted. When a grouped heartbeat fires, the note it generates
inherits that `group_id` automatically (sourced from the heartbeat row itself, not from the
LLM's own response) so group members can see it via the existing group-notes read path; an
ungrouped heartbeat continues to fire and produce a personal note exactly as before.

---

## Visual Design (iOS)

The iOS Account page (`FellowScript/FellowScript/Account/AccountView.swift`) uses the same
interactions as above, restyled to match the app's warm-bloom / glass-card visual language
shared with the Dashboard, Chat, Notes, and Note Editor screens. Appearance-only — every
binding, async flow (Subscription's purchase/restore/cancel/leave/seat-edit/join-request
flows, Edit Profile save + timezone picker, Agent/Event create-toggle-delete,
Two-Factor Authentication, Danger Zone's username-match delete gate), sheet, and alert is
unchanged, aside from the new "Account Details" alert noted below.

**Overview stats reliability fix (2026-09-03).** The Overview row's Notes/Verses counts and the
Agents/Events sections could get stuck showing 0/empty for an account that actually had data.
Root cause: `AccountViewModel.load()` had no guard against overlapping calls (the initial
`.task` on mount plus a `.refreshable` pull, or a `.task` re-fire) — whichever call finished
last won, even if it was a stale/cancelled one whose fetches fell back to their `0`/`[]`
defaults, silently overwriting a faster call's correct notes-count/highlights/agents/events
data in both `@Published` state and the `DiskCache` entries those write back to (so the bad
zero then reappeared on the next cache-first read too). `load()` now resolves each call's
results into local variables and only commits them (to `@Published` state and the cache) if no
newer call has started since — a superseded call's results are discarded instead of clobbering
a fresher one's. Separately, a genuine notes/highlights/agents fetch or decode failure (as
opposed to the account genuinely having none) now surfaces a new "Account Details" alert
(`AccountViewModel.statsMsg`) instead of silently rendering identically to "zero", matching this
screen's existing Free Plan Limit / Agent Error / Friend Request Error alert convention; pull-to-
refresh (already on this screen) is the retry path. `NetworkService.fetchNotesCount`/
`fetchHighlights`/`fetchAgents` also now tag their `decode()` calls with an `endpoint:` string
like their sibling fetch functions, so a decode failure reports via
`reportDecodeFailure`/CloudWatch instead of being silent.

**Events section fetch/decode failure fix (2026-09-03).** The Overview stats reliability fix
above (`fetchNotesCount`/`fetchHighlights`/`fetchAgents`) missed one sibling call:
`NetworkService.fetchHeartbeats` still did a bare `decode(...) ?? []` with no `endpoint:` tag, so
a decode failure on the Events section's own fetch — e.g. a production DB migration that adds a
required-looking column to `agent_heartbeats` landing after the backend code that reads it, this
task's actual root cause — silently rendered as "No events yet" with zero
`reportDecodeFailure`/CloudWatch signal, exactly like the pre-fix notes/highlights/agents calls
did. `fetchHeartbeats` is now tagged the same way, and `AccountViewModel.load()`'s per-agent
heartbeats fetch (a `withTaskGroup` over each agent's own `fetchHeartbeats` call) now folds a
genuine per-agent failure into the same `statsFailed`/`statsMsg` path the notes/highlights/agents
fetches already use, rather than swallowing it via `(try? ...) ?? []`; the "Account Details" alert
copy was extended to mention events alongside notes/highlights/agents. Separately, `FSHeartbeat`'s
`Decodable` conformance is now a custom `init(from:)` using the same `decodeLenient` helper
`FSUser`/`FSAgent` already use — previously every field but `group_id` (which is `Optional` and so
already decoded leniently) was effectively required despite the struct declaring in-code defaults,
since Swift's synthesized `Decodable` conformance doesn't honor those defaults; one row missing one
column (e.g. `notes_public` again, on a future schema/deploy race of the same shape) would have
failed decoding of the *entire* `[FSHeartbeat]` array response, not just that row.

**Overview stats reliability fix, extended to all 7 concurrent fetches (2026-09-05, task
20260904-compliance-error-handling-consistency, H8).** The two fixes above only fed
`statsFailed`/`statsMsg` from 3 of `load()`'s 7 concurrent fetches (agents, notes count,
highlights) plus the per-agent events fetch — the other 4 (profile, usage, friend requests,
contacts) still degraded silently via a bare `try?`, exactly the same silent-failure pattern
those fixes addressed everywhere else in this function. All 7 now set `statsFailed` on a
genuine thrown failure; the "Account Details" alert copy was broadened accordingly ("notes,
highlights, agents, events, or profile/usage info"). `profileData`/`usage`/`groups` still keep
their last-known value on a failed fetch (unchanged), while agents/notes/highlights/friend
requests still reset to empty on failure (unchanged) — only the failure-visibility signal is
new, not each field's existing keep-vs-reset behavior.

**Attachment picker failures now surface an error (2026-09-05, dependency-errors #6).**
`PhotoVideoPicker`/`DocumentPicker` (`Chat/MessageAttachments.swift`) previously called
`onPicked(nil)` identically for a plain user cancellation and for a genuine failure (a file
copy/decode error, an unsupported picked item), so `ChatThreadView.handlePicked` could only ever
treat both as a no-op. Both pickers now also accept an `onFailure` closure, fired only on a real
failure (never on cancellation) and wired to the composer's existing `attachmentErrorMsg` inline
message.

**`NetworkService.fetchBookmarks` decode failure now tagged (2026-09-05, readability #7).**
`fetchBookmarks` was the one sibling of `fetchHighlights`/`fetchNotesCount`/`fetchAgents`/
`fetchHeartbeats` not covered by the earlier `endpoint:`-tagging passes above; it now tags its
`decode(...)` call the same way, so a bookmarks decode failure reports via
`reportDecodeFailure`/CloudWatch instead of silently reading as "no bookmarks."

**Subscription banner + refresh cache-ownership root-cause fix (2026-09-10, task
`20260910-refresh-clobber-live-rootcause`).** A live device capture against production found a
second, previously-unknown cause of the subscription-status error banner beyond routine
`.refreshable`/`.task` cancellation: `AccountView`'s `.task` and `.refreshable` each called
`loadSubscription`/`fetchUserSubscription` independently with no coordination, and a `.task`
re-fire landing near a pull produced a burst of concurrent requests that Cloudflare's edge
blocked with genuine 403s before most of them ever reached origin (confirmed live: only 1 of 8
device-observed requests for that endpoint reached the server in one capture window).
`loadSubscription` now has an in-flight de-duplication guard mirroring the Events section's
existing `fireHeartbeatNow` double-tap guard, collapsing concurrent calls into one in-flight
request. Separately, `fetchUserSubscription` previously bypassed the shared `get()` request
helper entirely and treated *any* error status (not just the documented 404 "no subscription")
as a silent no-plan result — a genuine 403/429/5xx vanished with no signal at all. It's now
routed through the same timeout + bounded-retry + status-validation path every other read uses,
with only 404 mapped to "no plan"; every other failure now actually reaches
`loadSubscription`'s error handling, which itself now distinguishes a genuine failure (sets the
banner) from cooperative cancellation (never sets it) — matching `load()`'s own existing
cancellation-vs-failure split. `fetchHeartbeats` now throws on a decode failure instead of
fabricating an empty array (closing the last instance of the anti-pattern the 2026-09-03 Events
fix above addressed elsewhere), and the per-agent preserve-on-failure fallback in `load()` no
longer contributes a fabricated empty result when there's no prior in-memory data to fall back
on. A refresh round that was cooperatively cancelled now persists nothing to the account's
`DiskCache` entries at all (previously it re-wrote the same values it read, which happened to be
harmless but wasn't guaranteed to be). The equivalent Notes-screen cache-ownership and
cancelled-round fixes are documented in `docs/design/notes.md`.

**`StoreKitManager.currentRenewal()` no longer collapses a fetch failure into "no active
renewal" (2026-09-05, compile-errors #5).** `sub.status`'s thrown failure was previously
discarded via `try?`, identical to the genuine "no active subscription" `nil` return. The thrown
case is now caught and logged (`print(...)`, matching `restore()`'s existing convention) before
still returning `nil` — this method's return type has no room for a distinct "fetch failed"
case, so the caller-visible behavior is unchanged, but a failure now leaves a diagnostic trail.

**Notifications section removed (2026-08-26).** The Account page previously had its own
"Notifications" card (create/edit/delete a recurring AI-authored reminder, `NotificationSetupSheet`,
a "View All" push to `NotificationsListView`) built on the now-removed user-authored notification
CRUD/trigger endpoints (see `docs/api/overview.md` → Notifications). That whole card, its
view-model state (`notifications`, `createNotification`/`updateNotification`/`deleteNotification`),
and the `FSNotification` model were deleted from the iOS client in the same pass; device-token
registration and push delivery are unaffected. No replacement UI exists yet for the backend's
new activity-tracked reminder system.

- **Container** — the root `List(.insetGrouped)` is replaced with a `ScrollView` +
  `VStack(spacing: 20)`, over `Theme.bgPage` plus two `RadialGradient` blooms (same values as
  `ChatRootView`). Each of the 13 sections is its own `glassCard(cornerRadius: 20)` tile instead
  of a flat `Theme.cardBg` list section; in-card `Divider().background(Theme.borderGoldFaint)`
  replaces native list row separators.
- **Section headers** — the shared `sectionLabel(_:)` component (also used by
  Dashboard/Chat/Bible Reader) replaces the page's own near-duplicate `sectionHeader(_:)` helper.
- **Profile avatar** — upgraded to the gradient-fill recipe used by `ChatRootView.ContactRow`'s
  avatar (translucent gold gradient fill, gold stroke), same size and position.
- **CTAs** — plain-text-link buttons (Subscription's Start/seat-edit Save-Cancel/Change plan
  size/Restore Purchases/manage-plan actions, Edit Profile's Save Changes, Friend Requests'
  Accept, Agents'/Events' "+ New …" rows, Danger Zone's Delete My Account) are
  restyled into a small shared family: a solid gradient CTA pill for primary actions, a ghost
  outline pill for secondary/destructive actions, matching the pill language already shipped in
  Chat's segment toggle and the Note Editor's header chips.
- **Danger Zone** — keeps its distinct red tint, now expressed as a tinted variant of the same
  glass card (`glassCard(tint: Theme.dangerBg, border: [...Theme.borderDanger])`) rather than a
  flat red fill. Sign Out stays in its own separate, neutral (non-danger-tinted) glass card.

**Submenu sheets restyled (2026-09-02).** `NewAgentSheet` and `EventSetupSheet` (all three steps —
`recurrenceScreen`, `dayPickerScreen`, `detailsScreen`) previously sat on a flat `Theme.bgPage`
fill, `detailsScreen` still using native `Form`/`Section` chrome unlike its own sibling steps.
Both now use the same warm-bloom-ground background as the rest of the app, extracted into a new
shared `Theme.warmBloomBackground()` modifier (`Theme.swift`) so the two-`RadialGradient` recipe
has one call point instead of a per-screen copy; `detailsScreen` moved off `Form`/`Section` onto
the `ScrollView` + `VStack` + `widgetCard()` shell its sibling steps already used, same section
order and headers. Appearance-only — the group-picker `Menu` added by the group-tagging feature
above, `onSave`/`onCreate`, `prefill(from:)`, and all existing accessibility labels are unchanged.

## User profiles (iOS)

A profile sheet shows a user's avatar, username, relationship chip and bio. Open it by tapping a friend's avatar in the Chat list (or swipe a friend row, or use the iPad row menu, then "Profile"), by tapping a requester's avatar under Friend Requests, or from the "View my profile" row in Account. Bios are shown to the owner and to friends only; strangers see "Bio is shared with friends." The primary action follows the relationship (Add friend, Request sent, Accept, Message); Unfriend (with a 6 second undo), Block and Report sit in the "More options" menu and reuse the existing report and block flows.

Own bio is edited inline (160 characters, plain text, no links; newlines collapse to spaces). A failed save keeps the draft and shows the reason. A profile that is unknown, blocked or suspended shows "This profile isn't available." and any cached copy is dropped; a network failure keeps the cached copy and shows "Couldn't refresh. Showing what we had." The cache is memory-only and cleared on sign-out. Code: `FellowScript/Profile/`, `NetworkService+Profile.swift`.

## Profile taps everywhere (iOS and web/desktop)

**Shared tap target.** iOS: `View.profileTap(userId:username:photoURL:expandHitArea:)` in `Profile/ProfileTapTarget.swift`. It gives a 44pt hit area, the button trait, the label "View {name}'s profile", and its own sheet that shows `ProfileView`. `ProfileLinkedAvatar` now uses it. Web and desktop: `components/profile/ProfileLink.jsx` links to `/profile/:id` (44px minimum, stops click propagation, sets an aria-label). `hooks/useProfileNav.js` gives `openProfile(id)` for code that already receives handlers. `lib/profileId.js` holds the UUID check. Desktop uses the same bundle and the existing allowed route pattern, so `desktopScope.js` did not change. Avatars and names get no visible chrome (no ring, underline or chevron).

**Deny by default.** A tap is wired only when there is a real UUID and a real name. `ProfileTapGuard` (iOS) and `ProfileLink` (web) fail closed: with no id, a non-UUID id, or a placeholder name ("Someone", "A member", "Them", "You", the short-id fallbacks), the content renders as plain, non-interactive text. `ProfileLink` also renders plain children outside a Router. Ids never appear in visible text or accessibility labels.

**Where taps are wired.**
- iOS: DM header avatar and name; received-message avatar and name in DMs, groups and reply threads; group info member chips (own chip opens own profile); pinned message author avatar; dashboard friend-activity tile and list-row avatars; group join-request avatars; mentions in message text (`fsprofile://<uuid>` links opened in a profile sheet). Contact rows, swipe and iPad menu actions, and friend-request avatars were already wired. Message senders come from the new optional `senderId` on `FSMessage`; paged history rows that carry only a name are matched to the group's resolved member list, and stay plain text if there is no match.
- Web and desktop: DM header (`ChatHeaderIdentity`), group sender names in `ChatThread` and `MessagingSidebar`, sidebar and `GroupInfoPanel` member lists, Account friend-request rows, pinned message author avatar, join requests, session call bubbles and widget avatars, mentions, and Highlights username chips. `useMessaging` sets an optional `senderId` only when `from_user` is a UUID. The compact session widget avatars are inline-sized, below 44px.

**Intentionally untappable.**
- No id available (Q6): notes list and note detail authors, shared-note senders, and announcement creator lines. The payloads carry a username only. Adding ids needs a backend change, which is out of scope.
- Friend search results (D5): the search response returns no id by design, so a stranger can't be opened from it.
- Ring member rows (Q3): selection UI, where a tap means pick, not open.
- Own message rows, system lines, announcement lines you sent, and any member whose lookup failed.

**Profile card restyle.** The profile cards now match the form cards: translucent gray (`Theme.cardGlassGray` fill, `Theme.borderGray` 1pt border, radius 20 via `fsCard`) in place of the dark brown widget card. iOS covers the identity card, skeleton, undo bar, "View my profile" row, bio editor field (`fieldFill` and `fieldBorder`, gold when focused) and the overflow menu trigger (36pt gray circle inside a 44pt frame). The gold primary action button stays uncarded. The avatar keeps its gold-dim ring, and the sheet chrome and Close capsule are unchanged. Web uses one `FORM_CARD_STYLE` card for header and bio, with the actions beneath it, and `--ff-*` tokens for text and the overflow trigger.

**Unavailable profile.** Tap sites never branch on why a profile can't be shown and never pre-fetch. The profile view alone calls `/profiles/{id}`. For an unknown, blocked or suspended user it shows the same message, "This profile isn't available.", with a Back button (any cached copy is dropped on iOS). A network failure keeps the cached copy and shows a retry state.

## Onboarding (iOS and iPad)
New installs see welcome, a four-option "what would you like help with?" survey (tick all that apply, Skip allowed), then sign-in. After sign-in a coach card and spotlight guide the user through the real screens for the picked topics (plus the verse steps, which everyone gets), in fixed order: scheduled devotion, prayer reminder, study partner question, and note/verse menu/chapter jump. A fixed add-a-friend part (Chat, Friends, gold +, send a request by username) always runs last, then a recap, then the existing notification and subscribe prompts. A step completes only when its real action succeeds; "Skip this step" is always available. Devotion and study partner steps show a "needs a subscription" card for free users. Account has "Replay onboarding", which never re-triggers the first-run prompts.

### Verse steps (iOS and iPad)
Who sees them:
- Every new user, whatever they pick on the survey, including Skip. With "I struggle with remembering what I learned" the steps are inside that part; otherwise a "Verse actions" part runs before friends. Never both (`versesForAllNewUsers = true`).
- Existing users (onboarding already finished when this build first ran): one offer on the Bible tab, "Verses have a new menu" (Show me / Not now), counted when shown (`existingUserVerseOffer = false` hides it), and Account > Replay onboarding.

The four steps (both switches are in `Onboarding/Walkthrough/VerseTour.swift`):
1. Press and hold a verse (advances when the menu opens).
2. Mark what stands out: any saved reaction or highlight.
3. Look further: open Friends' Highlights or Ask AI and go Back. Omitted when neither is available. Nothing is sent.
4. Also in this menu: Add to Note, Copy, Share (Send in Chat), "Got it".

The card is laid out inside the verse sheet, its sub-pages and the selection bar, so it covers no control; on the reader it shows only with nothing up, so dismissing a sheet leaves a visible way back. While verses are being selected, the card (other than the color step) only says to tap Cancel and hold a verse again. "Got it" closes the verse sheet and any selection so the next step or recap is visible. At accessibility text sizes the offer card is just its title and two buttons, with text capped at accessibility2; VoiceOver still reads the body. "Skip this step" moves one step (skipping the first goes to the last) and keeps the chapter steps. Copy and gold rings follow the capability flags. In iPad portrait the Notes drawer closes to uncover the verse, but never with an unsaved note.

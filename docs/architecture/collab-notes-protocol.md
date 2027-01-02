# Live group-note editing: wire protocol v1

Status: agreed at the interop spike (task `20270101-collab-note-editing`, step 2). The server
(step 3), web client (step 6) and iOS client (step 7) implement this. Change this file first if
any of them needs something different.

## 1. Libraries

| Side | Library | Tested version |
|---|---|---|
| Web | `yjs` | 13.6.33 |
| Server | `pycrdt` | 0.14.13 |
| iOS | the same `yjs`, bundled and run in system JavaScriptCore | 13.6.33 |

### Why iOS uses yjs in JavaScriptCore and not y-swift

Both converged with yjs and pycrdt on attributed text with emoji, combining marks, ZWJ
sequences, flags and other non-BMP characters (randomised concurrent inserts, deletes and
format changes, with an observer-built copy checked against the document). The choice was made
on failure behaviour and maintenance:

| | y-swift 0.2.1 | yjs in JavaScriptCore |
|---|---|---|
| Maintenance | last release April 2024, last commit July 2024, built on `yrs` 0.18 | same library as the web client |
| Client IDs of 2^32 or more (pycrdt's default) | truncated: **the same text appears twice** | handled by yjs's decoder |
| Bad index from the app | delete past the end, or from inside a surrogate pair, **panics and aborts the process** | a catchable JS exception |
| Reading formatting | no `toDelta()`; rebuilt from observer events | `toDelta()` |
| Dependency | prebuilt Rust binary from the maintainer | none beyond a checked-in JS bundle |
| Load a 100,000-character note plus 200 inserts (macOS) | about 0.8 s, 20 MB peak | about 0.9 s, 52 MB peak |

iOS apps run JavaScriptCore without a JIT; turning the JIT off on macOS did not change the
JavaScriptCore timing for this workload. y-swift's advantages are a native API and lower memory. It does build for iOS device and
simulator.

Costs of the chosen option, which step 7 must handle:

- JavaScriptCore has no `crypto.getRandomValues`. Provide it with `SecRandomCopyBytes` before
  loading the bundle. yjs will not load without it.
- The bundle (about 100 KB minified) is built from the web project's pinned `yjs` with esbuild
  (`--format=iife --platform=browser`) and checked in to the iOS target. Web and iOS must move
  `yjs` versions together.
- Set `JSContext.exceptionHandler`. A JS exception does not throw into Swift.
- Use one `JSContext` per open note, on one serial queue.
- Verified on macOS JavaScriptCore only. Nothing was run on an iOS device or simulator.

## 2. Document model

One Yjs document per group note, with exactly these root types:

| Root | Type | Content |
|---|---|---|
| `body` | `Text` | flat text with formatting attributes; a line break is `\n` |
| `title` | `Text` | plain, no attributes, no line breaks |
| `verses` | `Map` | key `"<book>\|<chapter>\|<verse>"`, value a number used for ordering (ties: by key). Remove = delete the key. Read numbers as floats on the server |

Body attributes (no others):

| Key | Value | HTML |
|---|---|---|
| `b` | `true` | `<b>` / `<strong>` |
| `i` | `true` | `<em>` / `<i>` |
| `u` | `true` | `<u>` |
| `s` | `true` | `<s>` / `<del>` (kept so existing notes convert without loss) |
| `h` | `true` | `<mark>` |
| `c` | `"#rrggbb"` or `"#rrggbbaa"`, lowercase | `<span style="color:…">`, `<font color>` |

`\n` is `<br>`. Text is literal (HTML-escaped only on materialisation). No embeds and no
non-string content. The server owns both HTML conversions.

## 3. Rules that keep the three implementations compatible

1. **Client IDs are unsigned 32-bit.** The server builds every `Doc` with
   `Doc(client_id=secrets.randbits(32))`, including conversion, seeding and legacy-PUT diffs.
   pycrdt's default is 53-bit; do not use it.
2. **Index units differ.**

   | | unit of `Text` positions and delta `retain`/`delete` |
   |---|---|
   | yjs (web, iOS), `NSRange`, JS strings | UTF-16 code units |
   | pycrdt | **UTF-8 bytes** (also `len(text)`) |
   | character cap | Unicode code points of the materialised HTML |

   Indices never travel on the wire; only Yjs updates do. On the server, convert with
   `len(s[:n].encode("utf-8"))`. pycrdt silently moves an index that falls inside a character,
   so an error there will not raise.
3. **Never split a surrogate pair.** Snap ranges outward to scalar boundaries and clamp them to
   the length before calling `insert`, `delete` or `format`.
4. **Insert with all six attribute keys**, `null` for the ones that are off. Omitting the
   argument inherits the neighbouring formatting, and libraries differ on unlisted keys.
5. **Send only the local user's edits** (tag them with a transaction origin). Never echo remote
   updates. A view-only client sends no updates at all.
6. **Decoding can fail.** Wrap every apply. On the server catch `BaseException` too, because a
   Rust panic in pycrdt is not an `Exception`.

## 4. Connection

Only a **verified TestFlight session** may connect (section 10). `live_notes` and
`note_autosave` are false for every other session.

```
wss://<host>/notes/ws/{user_id}/{note_id}
```

- Authentication: the session cookie (`authenticate_ws`), and `user_id` must equal the session
  user. Failure closes before accept (HTTP 403 on the handshake), as the chat socket does.
- `Origin`: if present it must be an allowed web origin. Native clients may send none.
- Authorisation is checked after accept, so the client receives a close code. Missing note, not
  a member, personal note, reply, feature flag off and session not verified for TestFlight all close
  with the same **4404**.
- The client sends `hello` first. The server closes with 4408 if none arrives within 10 s.

Frames are JSON text. Binary Yjs data (`u`, `sv`) is standard base64 in the v1 update encoding
(`Y.encodeStateAsUpdate`, not `V2`). Unknown message types and unknown fields are ignored.

iOS: raise `URLSessionWebSocketTask.maximumMessageSize` (default 1 MB) to 4 MB.

## 5. Messages

### Client to server

| `t` | Fields | Meaning |
|---|---|---|
| `hello` | `v`: 1, `client_id`: uint32, `epoch`: string or null, `sv`: base64 | `sv` is `Y.encodeStateVector(doc)` |
| `update` | `seq`: int, `u`: base64, `clock`: int | `clock` is the sender's own entry in its state vector **after** this update (0 if it has none) |
| `set_public` | `public`: bool | owner only: the group-editing toggle |
| `pong` | | reply to `ping` |

### Server to client

| `t` | Fields | Meaning |
|---|---|---|
| `welcome` | `v`, `epoch`, `reset`: bool, `mode`: `"edit"` or `"view"`, `owner`: bool, `public`: bool, `u`, `sv`, `limits`: `{"chars": int, "update_bytes": int}` | `u` is what the client is missing; `sv` is the server's state vector; `chars` is this user's plan cap |
| `ack` | `seq` | the update is committed to the database |
| `update` | `u` | someone else's committed change |
| `reject` | `seq`, `code`, `message` | the update was not applied. `message` is user-facing |
| `mode` | `mode`, `public` | permission changed while connected |
| `presence` | `others`: int, `people`: list | the other **users** here, as a full snapshot (below) |
| `notice` | `code`: `"content"`, `message` | the server masked a word of yours (section 8). Show the message; nothing is discarded or resent |
| `ping` | | every 25 s; the server drops a connection silent for 60 s |

Reject codes: `cap`, `content`, `view_only`, `too_large`, `rate`, `gap`, `invalid`.

### Presence

`people` is `[{"ref", "username", "photo_url", "can_edit"}]` in join order, and `others` is its
length. It is sent right after `welcome` and again whenever the recipient's list changes.

- One entry per other user: the recipient's own devices are left out, and another user's devices
  are merged. Only users who can currently view the note.
- `ref` is an opaque string, stable while the server process runs (per note). Diff snapshots by
  `ref` to find joins and leaves; do not animate the first snapshot after a (re)connect. It changes
  after a server restart.
- `photo_url` is a presigned URL or `null` (draw initials). `can_edit` is the owner, or anyone
  while group editing is on.
- A user on either side of a block is counted and sent as `username: "Someone"`,
  `photo_url: null`, `anonymous: true` (the key is absent otherwise): draw a generic person icon.
- A join is sent at once. A departure is held for 8 s, so backgrounding or a network blip plays
  neither leave nor join. Someone who loses access is removed without the hold.
- A user id or email address is never a field or username (a username that looks like an address
  is cut at the `@`). The presigned photo URL's path does contain the storage key.

### Close codes

| Code | Meaning | Client action |
|---|---|---|
| 1000 | normal, or a newer connection took this client ID | reconnect with backoff, unless the client closed it itself |
| 1012 / any network drop | restart or lost connection | reconnect with backoff (1, 2, 4 … 30 s, jittered) |
| 4404 | note not available, **also sent when access is lost while connected** | stop, keep unsent text, tell the user |
| 4401 | session ended (logout, account deletion) | stop, keep unsent text, sign-in flow |
| 4408 | timeout | reconnect |
| 4409 | resync required (client ID belongs to someone else, or unrecoverable state) | discard the doc, keep unsent text, connect fresh |
| 4413 | frame too large | do not resend; keep the text |
| 4426 | protocol version not supported | ask the user to update |
| 4429 | rate limited | reconnect after at least 30 s |

## 6. Sync

1. Client connects and sends `hello`.
2. Server answers `welcome`. If the client's `epoch` is not null and differs from the server's,
   `reset` is true, `u` is the full state, and the client must **discard its document** before
   applying it (merging two histories of the same text duplicates it). The same applies to a
   client that has no epoch but a non-empty document.
3. Client applies `u`. If it has unacknowledged local edits, it sends
   `encodeStateAsUpdate(doc, serverSv)` as one `update`.
4. From then on both sides send `update` messages.

`epoch` identifies one generation of the note's CRDT state. A new one is issued only if that
state is recreated.

Sending:

- **At most one unacknowledged `update` per connection.** Buffer further local edits and merge
  them (`Y.mergeUpdates`) into the next one. Batch for about 100 ms while typing.
- `seq` increases by one per `update` on a connection.
- "Saved" means every local edit has been acknowledged.

Server handling of `update`, in order:

1. The sender currently has edit permission, else `view_only`.
2. Size and rate limits.
3. Apply to a **candidate copy** of the document, never straight to the live one.
4. The candidate's state vector differs from the live one only in the sender's `client_id`, and
   that entry equals `clock`. A lower value means the update depends on structs the server does
   not have: reply `gap`. **pycrdt holds such updates as pending and leaves them out of
   `get_update()`, so acknowledging one would lose it.** A change to any other client's entry is
   `invalid`.
5. Validate the result: only the three roots (`doc.keys()`), only string content, only the
   attributes in section 2, then the cap and content rules.
6. Commit to the database, apply to the live document, send `ack`, broadcast `update`.

The server remembers which user each `client_id` belongs to, per note, and refuses (4409) a
`hello` that reuses another user's. A second connection with the same `client_id` closes the
older one. Restoring a persisted document keeps its `client_id`; a fresh document takes a new
random one.

### After a `reject`

A CRDT cannot take one update back, and later edits build on the rejected one. The client:

1. keeps a copy of its current title and body text, and shows it to the user as not saved;
2. discards the document and picks a new `client_id`;
3. reconnects with `epoch: null` and an empty `sv`.

`rate` is the exception: nothing is wrong with the edit, so resend the same update (same `seq`)
after 2 s. `view_only` follows the steps above and then stays in view mode.

### Offline and backgrounding

While a note is open, the client persists `{note_id, user_id, epoch, client_id,
Y.encodeStateAsUpdate(doc), unacknowledged: bool}` on the device after local edits, and deletes
it once everything is acknowledged. On restore it applies the saved state to a new `Doc`, then
syncs as above. Delete it on logout.

Two writers that share a `client_id` reuse each other's clocks and silently lose text, so a
stored ID may only be used to send what was stored under it:

- **Web** (several tabs can restore the same copy): the restored `Doc` keeps its own new
  `client_id`. Stored structs are sent unchanged on a connection whose `hello` names their
  original ID, then the client reconnects with its own ID and sends the rest. Each session stores
  its own record (`<note_id>:<client_id>`) and removes another session's record only if it is
  unchanged since it was read, after copying or delivering it. No tab lock is needed.
- **iOS** (one editor per note): the restored `Doc` keeps the saved `client_id`.

## 7. Limits (server defaults)

| Limit | Value |
|---|---|
| `update` payload, decoded | 512 KB |
| incoming frame | 1 MB |
| messages per connection | 20 per second, burst 40 |
| connections per user per note | 5 |

A 100,000-character note with formatting encodes to roughly 150 to 300 KB as a fresh document.
History adds to it, so compaction (step 3) should keep the full state well under 4 MB.

## 8. Server behaviour (step 3)

**Storage.** `note_crdt` (sealed snapshot), `note_crdt_updates` (sealed updates since it),
`note_crdt_clients`, `note_crdt_editors`; all cascade from `notes`. State is created by the server
on the first live open. Compaction: 200 updates, 1 MB, or the last socket leaving. Full state is
capped at 3 MB (`too_large`).

**Materialisation.** `notes.title/text/note_verses` are rewritten 2 s after the last change (at
most 5 s after the first), on the last disconnect, at shutdown, and at boot for anything left
dirty. An empty title is stored as "Untitled".

**Update check.** Before pycrdt parses a client update, `collab_wire.check_update` accepts only
what section 2 can produce: string, delete, format, number-valued map entries and GC/skip structs,
directly under the three roots. No embeds, binary, nested types, nested values or subdocuments
(`reject`/`invalid`); deeply nested data would overflow pycrdt's stack and kill the process. A delete
set reaching past what the server holds is `gap`. At most 8 MB is queued per socket before it is
closed with 1012.

**Access.** Checked against the database on every `update` and `set_public`, before every
delivery to the other sockets, and every 3 s for idle ones. Removal, leave, toggle off, group
move, note delete, logout, account deletion, flag off and a lapsed TestFlight verification need no
separate hook. Acknowledged edits are already committed when such a socket closes.

**Character cap.** The acting editor's plan, on the materialised HTML length; refused only when
over the limit and growing.

**Content filter.** Only words around the change are checked; words the note already had are not
re-rejected. A pasted or multi-character change that adds a flagged word gets `reject`/`content`.
A flagged word still being typed at the caret (3 characters or fewer per update) is let through;
when its author moves on, after 10 s, or when the room closes, the server replaces it with `*`
(an ordinary `update`) and sends the author `notice`.

**Activity.** `NOTE_EDITED` at most once per editor per note per 15 minutes.

**Rates.** Over 20 messages/s (burst 40): `update` gets `reject`/`rate`; 100 refused in a row
closes 4429. At most 5 sockets per user per note and 25 per user.

**Whole-note `PUT /notes/{user_id}?note_id=`.** Rules depend on the session (section 10).

| Writer | Note has no live state | Note has live state |
|---|---|---|
| Live session (verified TestFlight, flag on) | as before; only the owner changes `public` | group-editable: 422 "update the app"; otherwise applied as a CRDT diff |
| Any other session (App Store, old app, web) | exactly as before | never refused for live reasons and no owner-only toggle rule; applied as a CRDT diff, keeping a conflict copy first when needed |

Authorisation, the character cap and the content filter are the same for both. Live state is never
deleted by a save while the note stays in a group (same `epoch`, so an offline editor still merges).
A save that takes the note out of its group materialises and then drops the state. A move or toggle
in the same save is committed first, so a group the note is leaving never receives the saved text.

**Conflict copy.** Before a non-live session's save, if the document has received edits from a live
session (socket or REST) since the last such save, and differs from the incoming title, body or
verses, the server first saves the live version as a new note: same owner and group, view-only,
title ending " (saved live version)", `notes.conflict_copy = TRUE`, no activity or friend
notification, not counted against the weekly limit. One copy per burst of live edits. If the copy
cannot be saved the request fails and nothing changes. A request with a current `base_revision` has
seen the live text and makes no copy; a stale one gets 409.

## 9. Autosave and new notes (REST)

**Capability** `note_autosave` in `GET /app/capabilities` `features`, default off, true only for a
verified TestFlight session. It only tells clients to autosave; the server behaviour below does not
depend on it, and requests without the new
fields (released apps) behave and answer as before.

**Revision.** `revision` (int) is in every note read the editors open from (personal list, search,
single note, group list and search). It goes up on every write of title, text or verses, including
the live document's materialisation. `PUT /notes/{user_id}?note_id=` takes an optional
`base_revision`:

- current: the write happens and the response is `{"revision": n}` (without `base_revision`: `null`);
- stale: `409 {"detail": {"code": "revision_conflict", "message", "revision"}}`, nothing written.
  Authorisation is checked first. Then the character cap (403) and content filter (422) as before.

**Create.** `POST /notes/{user_id}` takes two optional fields:

- `client_key` (UUID, one per new note, reused on every retry): the response adds `revision: 0`; a
  retry returns `{"id", "revision", "replayed": true}` with the note's current revision, writes
  nothing and does not use the weekly limit again. The key is scoped to the user.
- `announce_later: true`: no activity or friend notification from the create, later saves or live
  edits, and the note is left out of friends' activity previews.

**Finalize.** `POST /notes/{user_id}/note/{note_id}/finalize` (owner), sent once the last save or
live update is acknowledged. `{"result": ...}`: `deleted` (unannounced and still empty on the live
document: removed, which returns the weekly slot, and anyone inside gets 4404), `announced`
(activity recorded, once), `kept` (already announced), `gone` (no such note of yours). This is the
delete-if-empty call; an explicit discard is the ordinary owner `DELETE`.

**Cleanup** (every 5 minutes, for clients that never finalize): an unannounced note with nobody
connected and no change for 15 minutes is announced if it has content; if it is empty it is removed
after 24 hours.

**Rate and cost.** Requests with `base_revision` or `client_key` are limited per user to 40 a minute
and 1,200,000 characters (title plus text) a minute: `429` with `Retry-After` and
`detail.code: "rate"`. The content scan costs about 15 ms per 1,000 characters (1.5 s at 100,000)
and runs off the event loop for these requests. Client timing: send 2 s after the last change and at
least every 15 s while typing; for a note over 30,000 characters, 5 s and 30 s. One request in flight.

## 10. TestFlight gate

**Proof.** `POST /app/testflight` with the session cookie and body `{"jws": "<AppTransaction JWS>"}`
(the `jwsRepresentation` of `AppTransaction.shared`; never call `AppTransaction.refresh`, which can
prompt for an Apple sign-in).

| Response | Meaning |
|---|---|
| 200 `{"testflight": true, "expires_at": ISO 8601}` | this session is verified |
| 200 `{"testflight": false}` | proof refused; any earlier verification of this session is removed |
| 401 / 422 / 429 / 500 | no session / missing or over 16 KB / over 30 a minute per IP / storage error |

Send it after sign-in, at launch and on each foreground, then refetch `/app/capabilities`. A
verification lasts 24 hours, belongs to the session (not the user or device), and is removed with
it. A new login starts off.

**Accepted only if all hold:** three-certificate chain to the pinned Apple Root CA - G3 with Apple's
leaf (`1.2.840.113635.100.6.11.1`) and intermediate (`1.2.840.113635.100.6.2.1`) marker extensions;
valid ES256 signature; `receiptType` = `Sandbox`; `bundleId` = `APPLE_BUNDLE_ID`;
`applicationVersion` (the build number) listed in `TESTFLIGHT_BUILDS`; `receiptCreationDate` present
and not in the future. The JWS is neither stored nor logged.

**Server settings.** `TESTFLIGHT_BUILDS="170"` (comma-separated; unset or empty means nobody; read
at each check, changing it means recreating the container). Both flags must also be on for the user.

**Limits.** The JWS proves the app and build, not the caller: one copied from a real TestFlight
install verifies a modified client's session. App Review also runs in the Sandbox environment, so
remove a build from `TESTFLIGHT_BUILDS` before submitting that binary to the App Store.

## 11. What people will notice

- Only TestFlight installs get live editing, who's-here and autosave. App Store, older app and web
  users save the way they always have.
- If someone on an older or App Store app saves a group note that TestFlight users have been editing
  live, **their save wins on that note**. The live version is kept as a separate view-only note in
  the same group, titled "... (saved live version)", owned by the note's owner.
- That extra copy can appear even when the older app had already loaded the latest text, because the
  server cannot know what it last saw.
- A TestFlight user with the note open sees the text change in front of them.
- App Store users see live edits only after reloading the note.

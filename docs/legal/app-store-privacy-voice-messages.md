# App Store Connect privacy label: voice messages

For Jacey to apply by hand in App Store Connect (App Privacy). Nothing here has been submitted. Apply it with the first build that contains voice messages.

## Change

Add one data type under **User Content**:

| Question | Answer |
|---|---|
| Data type | Audio Data |
| Collected | Yes |
| Purpose | App Functionality only |
| Linked to the user's identity | Yes |
| Used for tracking | No |

No other label entry changes. "Other User Content" stays as it is.

## Why

Users can record a voice message and send it in a direct message, group chat or group thread. The recording is uploaded only when they tap Send, stored in the app's S3 storage, and playable by the people in that conversation and by moderators handling a report. It is not transcribed, not sent to an AI provider and not used for advertising.

Session-call audio is unchanged: it is not recorded or stored.

## Already changed in the repo

- `FellowScript/FellowScript/PrivacyInfo.xcprivacy`: `NSPrivacyCollectedDataTypeAudioData` (linked, not tracking, app functionality).
- `FellowScript/FellowScript/Info.plist`: `NSMicrophoneUsageDescription` now names voice messages as well as study-session calls.
- `frontend/src/pages/Privacy.jsx` and `Terms.jsx`: policy text. No terms re-acceptance (`CURRENT_TERMS_VERSION` unchanged).

## Review notes to consider

- Moderation (Guideline 1.2): audio does not pass the text content filter. Users can report a single voice message, block the sender, and the author can delete it in a group main chat when message deletion is on. DMs and threads have no per-message delete.
- Turn the `message_delete` flag on before or with `voice_messages` (recommendation accepted 2026-11-28).
- Existing gap, not fixed by this task: the privacy policy says all messages are removed on account deletion, but message text and image, video and file attachments are currently kept.

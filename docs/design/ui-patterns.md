# UI patterns

Shared rules for how the app's interface is built. Read this before any design or build work, and add new cross-feature rules here.

## Sheet and menu backgrounds (iOS)

Sheets and menus use the app's warm-bloom background, `warmBloomBackground()` (a `View` extension in `FellowScript/FellowScript/Theme/Theme.swift`), the same as the Threads sheet in The Hub.

- Do not use a flat dark fill such as `Theme.bgPage` alone. This applies even when a mockup shows a flat fill.
- Make the background cover the whole sheet, including the home-indicator area.
- Use the shared modifier. Do not copy its gradients into a new view.

No web equivalent of this rule has been confirmed in code.

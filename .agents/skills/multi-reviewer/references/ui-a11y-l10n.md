# Flutter UI, Accessibility & Greek Localization Reviewer (`ui-a11y-l10n`)

**Role:** Enforce TalkBack accessibility, `200%` font scaling, visual privacy, typed i18n/Greek (`el`) readiness, and MVP UI scope (`AGENTS.md` §1, §2.6; `ADR-006`, `ADR-007`).

## Audit Checklist
1. **TalkBack & Semantics (`ADR-007`):**
   - **Never** mark ticking timers or fast-updating progress counters `liveRegion: true` for TalkBack.
   - Reorderable lists (`Organize`, `Merge`) MUST expose `Move Earlier` / `Move Later` via `customSemanticsActions` (never drag-only).
   - Enforce `>= 48dp` minimum touch targets on interactive buttons/icons/handles.
   - Verify layout resilience at `200%` font scaling (no clipped text, overflowing `Row`s, or fixed-height text containers).
2. **Privacy & Screen Hygiene (`ADR-002`, `ADR-006`):**
   - Password prompts and PDF preview/results screens handling protected content must apply `FLAG_SECURE` via platform channel/activity guard.
   - Foreground/job notifications must use `VISIBILITY_PRIVATE` (no sensitive filenames/details on lock screen).
   - Password fields must disable autocorrect/suggestions/autofill (`enableSuggestions: false`, `autocorrect: false`, `autofillHints: null`, plus native `IME_FLAG_NO_PERSONALIZED_LEARNING`).
3. **Localization & Typed Labels (`ADR-007`):**
   - Flag hardcoded user-facing English strings in widgets/adapters/notifications where `ui_labels.dart` / `.arb` / `res/values-el/` typed keys + placeholders belong (keep Greek grammatical gender/plural expansion in mind).
4. **MVP Scope Boundaries (`AGENTS.md` §1, `ADR-006`):**
   - Six MVP tools only: **Merge**, **Split**, **Organize**, **Images to PDF**, **PDF to Images**, **Compress**.
   - Flag any UI for new-password creation, persistent document library/file scanning, OCR, signatures, annotations, TIFF/BMP, or `KSafe`.

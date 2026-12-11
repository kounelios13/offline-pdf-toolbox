# Multi-Reviewer Guide (Offline PDF Toolbox)

This repository uses an **8-reviewer layered audit pipeline** combining deterministic static checks (**Phase 0**), cross-cutting engineering/security reviewers (**Horizontal**), and project ADR/spec gatekeepers (**Vertical**), followed by a verifying **Aggregator**.

---

## 1. Reviewer Roster

| Layer | Reviewer | Checklist | Scope & Triggers |
| :--- | :--- | :--- | :--- |
| **Horizontal** | `clean-code` | [clean-code.md](../.agents/skills/multi-reviewer/references/clean-code.md) | Modularity, DRY, resource/FD cleanup, coroutine/future cancellation, test rigor across `.dart`, `.kt`, `.rs`, `.cpp`/`.h` (skips `*.g.dart`) |
| **Horizontal** | `appsec-general` | [appsec-general.md](../.agents/skills/multi-reviewer/references/appsec-general.md) | FFI panic safety, integer overflow/OOM bombs, JNI local-ref/pointer hygiene, Android IPC/URI spoofing, data leaks (production code + `AndroidManifest.xml`) |
| **Vertical** | `contract-arch` | [contract-arch.md](../.agents/skills/multi-reviewer/references/contract-arch.md) | `v1.0.0` contracts, adapter boundary, `CompositePdfEngine` gatekeeper order, Job state machine, typed i18n envelopes (`ADR-001`, `ADR-003`, `ADR-007`) |
| **Vertical** | `pdf-security` | [pdf-security.md](../.agents/skills/multi-reviewer/references/pdf-security.md) | Fail-closed owner auth, encryption inheritance, password zeroization, `FLAG_SECURE`, non-incremental GC metadata scrub (`ADR-002`, `ADR-005`) |
| **Vertical** | `storage-saf` | [storage-saf.md](../.agents/skills/multi-reviewer/references/storage-saf.md) | SAF `content://` enforcement, two-phase `filesDir/job_staging/` writes, 24h vs session-end purge, filename/zip-slip sanitization (`ADR-004`) |
| **Vertical** | `native-play-gate` | [native-play-gate.md](../.agents/skills/multi-reviewer/references/native-play-gate.md) | `isolatedProcess="true"` PDFium, V8/XFA removal, Binder `1 MB` ceiling, cancel watchdog, Play manifest stripping, 16 KB ELF, R8, `cargo deny` (`ADR-003`, `ADR-006`) |
| **Vertical** | `ui-a11y-l10n` | [ui-a11y-l10n.md](../.agents/skills/multi-reviewer/references/ui-a11y-l10n.md) | TalkBack semantics (no `liveRegion` on timers, `Move Earlier`/`Later`), `48dp` targets, `200%` scaling, Greek (`el`) readiness, MVP scope (`ADR-006`, `ADR-007`) |
| **Vertical** | `media-qa-bench` | [media-qa-bench.md](../.agents/skills/multi-reviewer/references/media-qa-bench.md) | EXIF `1..8` normalization, 150 DPI fit (`<= 14,400 pt`), alpha-on-white, Custom DPI/Q/MP caps, SSIM/PSS/FD-drift test rigor (`ADR-005`, `ADR-007`) |

Routing rules live in [routing.json](../.agents/skills/multi-reviewer/references/routing.json).

---

## 2. How to Run

### A. Full Parallel Review (`run_workflow`)
Use Antigravity's `run_workflow` with `ScriptPath` = `.agents/skills/multi-reviewer/scripts/review_workflow.py` (or simply ask the agent to *"Run `multi-reviewer` on ..."*).

| Goal | `Args` JSON |
| :--- | :--- |
| Audit uncommitted changes (staged + unstaged + untracked) | `{"mode": "working_tree", "run_phase0": true}` |
| Audit committed branch diff vs `main` or `HEAD~1` | `{"mode": "git_diff", "base": "HEAD~1", "run_phase0": true}` |
| Audit specific files or directories | `{"paths": ["app/rust_poc/src/", "app/android/app/src/main/kotlin/com/offlinepdftoolbox/security/"], "run_phase0": true}` |
| Run only selected reviewers | `{"mode": "working_tree", "only_reviewers": ["clean-code", "appsec-general", "pdf-security"]}` |
| Lower-cost fan-out + stronger aggregator | `{"mode": "working_tree", "model": "flash", "aggregator_model": "pro"}` |

### B. Targeted Subagent Review (During Active Coding)
Ask the agent for a focused check on specific files:
- *"Run `pdf-security` and `appsec-general` on `PdfBoxProcessor.kt`."*
- *"Run `clean-code` and `ui-a11y-l10n` on `app/lib/src/ui/tools/`."*

The agent runs read-only `invoke_subagent` instances loaded with the matching `.agents/skills/multi-reviewer/references/<name>.md` checklist.

### C. Standalone Deterministic Phase 0 Checks
Run static checks locally at any time before committing or triggering LLM reviewers:

```bash
# Run all applicable static checks (Dart, Rust, Android manifest + 16 KB ELF)
bash .agents/skills/multi-reviewer/scripts/phase0_checks.sh --all

# Or target a single stack
bash .agents/skills/multi-reviewer/scripts/phase0_checks.sh --dart
bash .agents/skills/multi-reviewer/scripts/phase0_checks.sh --rust
bash .agents/skills/multi-reviewer/scripts/phase0_checks.sh --android
bash .agents/skills/multi-reviewer/scripts/phase0_checks.sh --android-gradle  # includes ./gradlew lintDebug
```

Checks included in Phase 0:
1. **Dart:** `flutter analyze --no-pub` and `dart format --output=none --set-exit-if-changed lib test`
2. **Rust:** `cargo clippy --all-targets -- -D warnings` and `cargo deny --offline check licenses`
3. **Android:** `AndroidManifest.xml` offline/`allowBackup="false"` guard and `readelf -lW` 16 KB (`0x4000` / `0x10000`) `LOAD` alignment check across `arm64-v8a` & `x86_64` `.so` libraries

---

## 3. Output & Severity Policy
Every reviewer outputs strict JSON (`PASS`, `CHANGES_REQUESTED`, or `BLOCKED`), and the **Review Aggregator** deduplicates overlaps and spot-checks `BLOCKER`/`HIGH` citations before reporting:
- **`BLOCKER`**: Violates a non-negotiable security, privacy, FFI-safety, or `AGENTS.md`/`ADR` invariant. Must be fixed before merging.
- **`HIGH`**: Likely runtime bug, resource/FD leak, concurrency race, or missing gate test.
- **`MED`**: Structural maintainability hazard, error-context loss, or partial contract drift.
- **`LOW`**: Targeted clarity/simplification improvement with clear concrete benefit.

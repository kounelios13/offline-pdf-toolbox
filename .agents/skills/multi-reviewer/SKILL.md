---
name: multi-reviewer
description: >-
  Use when asked to review code, audit uncommitted changes, run a pre-PR
  check, or evaluate Wave-1/Wave-2 changes across Offline PDF Toolbox using
  specialized horizontal (clean-code, appsec-general) and vertical
  (contract-arch, pdf-security, storage-saf, native-play-gate, ui-a11y-l10n,
  media-qa-bench) reviewers.
---

# Multi-Reviewer Orchestrator (Offline PDF Toolbox)

Run focused, read-only specialized reviewers routed to the changed files, backed by deterministic static checks so LLM reviewers focus on architecture, security, concurrency, and spec compliance.

## References & Scripts
- Routing table: [references/routing.json](references/routing.json)
- Horizontal reviewers:
  - [references/clean-code.md](references/clean-code.md)
  - [references/appsec-general.md](references/appsec-general.md)
- Vertical project-gate reviewers:
  - [references/contract-arch.md](references/contract-arch.md)
  - [references/pdf-security.md](references/pdf-security.md)
  - [references/storage-saf.md](references/storage-saf.md)
  - [references/native-play-gate.md](references/native-play-gate.md)
  - [references/ui-a11y-l10n.md](references/ui-a11y-l10n.md)
  - [references/media-qa-bench.md](references/media-qa-bench.md)
- Deterministic Phase 0 runner: [scripts/phase0_checks.sh](scripts/phase0_checks.sh)
- Parallel workflow orchestrator: [scripts/review_workflow.py](scripts/review_workflow.py)

## How to Run

### Option 1: Full Parallel Review (`run_workflow`)
Use `run_workflow` with `ScriptPath` set to `.agents/skills/multi-reviewer/scripts/review_workflow.py`:
- Review uncommitted changes (staged + unstaged + untracked):
  `Args: {"mode": "working_tree", "run_phase0": true}`
- Review branch diff against `main` (or a specific commit):
  `Args: {"mode": "git_diff", "base": "HEAD~1", "run_phase0": true}`
- Review explicit files/directories or specific reviewers only:
  `Args: {"paths": ["app/rust_poc/src/"], "only_reviewers": ["clean-code", "appsec-general", "pdf-security"]}`

### Option 2: Targeted Single/Pair Review (`define_subagent` + `invoke_subagent`)
For a fast mid-task check on 1–2 files:
1. Run `.agents/skills/multi-reviewer/scripts/phase0_checks.sh` (or the relevant stack flag: `--dart`, `--rust`, `--android`).
2. Call `define_subagent` with `EnableWriteTools: false` for the chosen reviewer(s), instructing each to read its `references/<name>.md` checklist plus the target files and return the standard JSON finding schema.
3. Call `invoke_subagent` in parallel for the selected reviewers.

## Output Schema Contract
Every reviewer MUST return valid JSON matching:
```json
{
  "reviewer": "<name>",
  "verdict": "PASS | CHANGES_REQUESTED | BLOCKED",
  "summary": "1-sentence scope summary",
  "findings": [
    {
      "severity": "BLOCKER | HIGH | MED | LOW",
      "file": "relative/path/from/repo/root",
      "line": 1,
      "rule": "ADR / AGENTS.md / AppSec / CleanCode rule",
      "issue": "Concrete failure mode or maintainability hazard",
      "fix": "Minimal actionable change",
      "confidence": "HIGH | MED"
    }
  ]
}
```

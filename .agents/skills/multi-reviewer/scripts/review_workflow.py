#!/usr/bin/env python3
"""Dynamic multi-reviewer orchestrator for Antigravity `run_workflow`.

Routes changed files to horizontal (`clean-code`, `appsec-general`) and vertical
project-gate reviewers, runs Phase 0 static checks, fans out reviews in parallel,
and aggregates verified findings.
"""

import json
import os
import re
import subprocess
from pathlib import Path

SKILL_DIR = Path(".agents/skills/multi-reviewer")
ROUTING_PATH = SKILL_DIR / "references/routing.json"
PHASE0_SCRIPT = SKILL_DIR / "scripts/phase0_checks.sh"

REVIEW_SCHEMA = {
    "type": "object",
    "required": ["reviewer", "verdict", "summary", "findings"],
    "properties": {
        "reviewer": {"type": "string"},
        "verdict": {"type": "string", "enum": ["PASS", "CHANGES_REQUESTED", "BLOCKED"]},
        "summary": {"type": "string"},
        "findings": {
            "type": "array",
            "items": {
                "type": "object",
                "required": ["severity", "file", "line", "rule", "issue", "fix", "confidence"],
                "properties": {
                    "severity": {"type": "string", "enum": ["BLOCKER", "HIGH", "MED", "LOW"]},
                    "file": {"type": "string"},
                    "line": {"type": "integer"},
                    "rule": {"type": "string"},
                    "issue": {"type": "string"},
                    "fix": {"type": "string"},
                    "confidence": {"type": "string", "enum": ["HIGH", "MED"]},
                },
            },
        },
    },
}

AGGREGATED_SCHEMA = {
    "type": "object",
    "required": ["overall_verdict", "reviewer_verdicts", "findings", "markdown_report"],
    "properties": {
        "overall_verdict": {"type": "string", "enum": ["PASS", "CHANGES_REQUESTED", "BLOCKED"]},
        "reviewer_verdicts": {
            "type": "array",
            "items": {
                "type": "object",
                "required": ["reviewer", "verdict", "finding_count"],
                "properties": {
                    "reviewer": {"type": "string"},
                    "verdict": {"type": "string"},
                    "finding_count": {"type": "integer"},
                },
            },
        },
        "findings": REVIEW_SCHEMA["properties"]["findings"],
        "markdown_report": {"type": "string"},
    },
}


def glob_to_regex(pattern: str) -> re.Pattern:
    """Convert a POSIX glob with `**` support into a compiled regex."""
    i = 0
    n = len(pattern)
    parts = ["^"]
    while i < n:
        c = pattern[i]
        if c == "*":
            if i + 1 < n and pattern[i + 1] == "*":
                if i + 2 < n and pattern[i + 2] == "/":
                    parts.append("(?:.+/)?")
                    i += 3
                else:
                    parts.append(".*")
                    i += 2
            else:
                parts.append("[^/]*")
                i += 1
        elif c == "?":
            parts.append("[^/]")
            i += 1
        else:
            parts.append(re.escape(c))
            i += 1
    parts.append("$")
    return re.compile("".join(parts))


def matches_any(path: str, patterns: list[str]) -> bool:
    return any(glob_to_regex(pat).match(path) for pat in patterns)


def run_git(cmd: list[str]) -> list[str]:
    res = subprocess.run(cmd, capture_output=True, text=True, check=False)
    if res.returncode != 0:
        return []
    return [line.strip() for line in res.stdout.splitlines() if line.strip()]


def collect_target_files(cfg: dict, ignore_globs: list[str]) -> list[str]:
    explicit_paths = cfg.get("paths")
    mode = cfg.get("mode", "paths" if explicit_paths else "working_tree")
    raw: list[str] = []

    if mode == "paths" or explicit_paths:
        for entry in explicit_paths or []:
            p = Path(entry)
            if p.is_dir():
                for child in p.rglob("*"):
                    if child.is_file():
                        raw.append(child.as_posix())
            elif p.is_file():
                raw.append(p.as_posix())
    elif mode == "git_diff":
        base = cfg.get("base", "HEAD~1")
        raw.extend(run_git(["git", "diff", "--name-only", "--diff-filter=ACMRT", f"{base}...HEAD"]))
    else:
        raw.extend(run_git(["git", "diff", "--name-only", "--diff-filter=ACMRT", "HEAD"]))
        raw.extend(run_git(["git", "ls-files", "--others", "--exclude-standard"]))

    deduped = []
    seen = set()
    for p in sorted(raw):
        norm = p.lstrip("./")
        if norm in seen or not Path(norm).is_file():
            continue
        if matches_any(norm, ignore_globs):
            continue
        seen.add(norm)
        deduped.append(norm)
    return deduped


def route_reviewers(files: list[str], routing: dict, only: list[str] | None) -> list[dict]:
    selected = []
    all_groups = [
        ("horizontal", routing.get("horizontal_reviewers", {})),
        ("vertical", routing.get("vertical_reviewers", {})),
    ]
    for layer, group in all_groups:
        for name, spec in group.items():
            if only and name not in only:
                continue
            excludes = spec.get("exclude_globs", [])
            matched = [
                f for f in files
                if matches_any(f, spec["globs"]) and not matches_any(f, excludes)
            ]
            if matched:
                exts = sorted({Path(f).suffix.lower() for f in matched if Path(f).suffix})
                selected.append({
                    "name": name,
                    "layer": layer,
                    "checklist": spec["checklist"],
                    "max_findings": spec.get("max_findings", 10),
                    "files": matched,
                    "extensions": exts,
                })
    return selected


def run_phase0(files: list[str], routing: dict, cfg: dict) -> str:
    if not cfg.get("run_phase0", True) or not PHASE0_SCRIPT.is_file():
        return "Phase 0 skipped."
    triggers = routing.get("phase0_triggers", {})
    flags = []
    if any(matches_any(f, triggers.get("dart", [])) for f in files):
        flags.append("--dart")
    if any(matches_any(f, triggers.get("rust", [])) for f in files):
        flags.append("--rust")
    if any(matches_any(f, triggers.get("android", [])) for f in files):
        flags.append("--android")
    if not flags:
        return "Phase 0: no dart/rust/android static triggers in target files."

    res = subprocess.run(
        ["bash", str(PHASE0_SCRIPT), *flags],
        capture_output=True,
        text=True,
        check=False,
    )
    combined = (res.stdout + "\n" + res.stderr).strip()
    if len(combined) > 6000:
        combined = combined[:3000] + "\n... [truncated] ...\n" + combined[-2500:]
    return f"Phase 0 flags={flags} exit={res.returncode}\n{combined}"


def build_reviewer_prompt(item: dict, phase0_summary: str, mode: str) -> str:
    file_list = "\n".join(f"- {f}" for f in item["files"][:80])
    extra_note = ""
    if len(item["files"]) > 80:
        extra_note = f"\n(Showing first 80 of {len(item['files'])} files; focus on highest-risk files.)"
    return f"""Review Offline PDF Toolbox as the `{item['name']}` ({item['layer']}) reviewer.

1. Read `AGENTS.md` (project baseline) and your checklist `{item['checklist']}` first.
2. Inspect ONLY the matched files below (plus directly imported interfaces if needed to verify a boundary). Do NOT edit any files.
   - Review mode: `{mode}`
   - Touched extensions: {item['extensions']}
   - Max findings: {item['max_findings']}
3. Enforce your boundaries strictly:
   - Never report mechanical lint/format issues already covered by Phase 0 unless a Phase 0 failure indicates a deeper bug.
   - Cite exact `file` and `line` numbers you directly read.
   - Never recommend forbidden non-goals (`KSafe`, network calls, `cacheDir` staging, new password-creation UI).
4. Finish with JSON matching the required schema (`reviewer` = "{item['name']}").

Matched files:
{file_list}{extra_note}

Phase 0 deterministic output:
```text
{phase0_summary}
```"""


async def main():
    cfg = dict(args) if "args" in globals() and args else {}
    routing = json.loads(ROUTING_PATH.read_text(encoding="utf-8"))
    ignore_globs = routing.get("ignore_globs", [])

    phase("Triage & Phase 0")
    files = collect_target_files(cfg, ignore_globs)
    if not files:
        log("No reviewable files matched.")
        print(json.dumps({"overall_verdict": "PASS", "findings": [], "note": "No files matched."}))
        return

    only = cfg.get("only_reviewers")
    selected = route_reviewers(files, routing, only)
    log(f"Target files: {len(files)}; Selected reviewers: {[r['name'] for r in selected]}")
    if not selected:
        log("No reviewers matched the target file globs.")
        print(json.dumps({"overall_verdict": "PASS", "findings": [], "note": "No reviewers matched."}))
        return

    phase0_summary = run_phase0(files, routing, cfg)
    log(phase0_summary.splitlines()[0])

    model_tier = cfg.get("model", "inherit")
    agg_tier = cfg.get("aggregator_model", model_tier)
    mode = cfg.get("mode", "paths" if cfg.get("paths") else "working_tree")

    phase("Specialized Reviews")
    results = await parallel(
        selected,
        lambda item: agent(
            prompt=build_reviewer_prompt(item, phase0_summary, mode),
            schema=REVIEW_SCHEMA,
            role=f"Review: {item['name']}",
            model=model_tier,
        ),
    )

    phase("Aggregate & Verify")
    agg_prompt = f"""You are the Review Aggregator for Offline PDF Toolbox.

Combine, deduplicate, and verify the outputs from the specialized reviewers below:
1. Deduplicate overlapping findings on the same `(file, line)` region (keep the stricter rule/ADR reference).
2. Spot-check the cited `file` and `line` for every `BLOCKER` and `HIGH` finding by reading the source snippet; drop any false positive whose cited code does not actually have the claimed bug.
3. Order findings by severity (`BLOCKER` -> `HIGH` -> `MED` -> `LOW`).
4. Set `overall_verdict` to `BLOCKED` if any `BLOCKER` remains, `CHANGES_REQUESTED` if any `HIGH`/`MED` remains, else `PASS`.
5. Produce a concise `markdown_report` summarizing Phase 0 status, per-reviewer verdicts, and actionable fixes with `file:line` references.

Phase 0 output:
```text
{phase0_summary}
```

Reviewer results JSON:
```json
{json.dumps(results, indent=2)}
```"""

    final = await agent(
        prompt=agg_prompt,
        schema=AGGREGATED_SCHEMA,
        role="Review Aggregator",
        model=agg_tier,
    )
    log(f"Overall verdict: {final['overall_verdict']} ({len(final['findings'])} findings)")
    print(final["markdown_report"])


await main()

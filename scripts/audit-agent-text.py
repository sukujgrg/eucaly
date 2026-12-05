#!/usr/bin/env python3
"""Inventory agent-facing prose and classify claims.

Classes:
  restate    duplicates a path, type, or file-ownership sentence
  enforce    imperative a linter, type, or test can decide
  judgment   a tradeoff the compiler cannot see
"""

from pathlib import Path
import json
import re
import sys


ROOT = Path(__file__).resolve().parent.parent

AGENT_PATHS = [
    "AGENTS.md",
    "SKILLS.md",
    "SEARCH.md",
    ".codex/config.toml",
]
AGENT_GLOBS = [
    ".codex/agents/*.toml",
    "docs/*.md",
]

RESTATE = re.compile(
    r"\b(eucaly/|eucalyTests/|docs/|\.swift\b|\.toml\b|owns `|See `|"
    r"Source of truth|Main Entry|Main Composition|Pane Containers)\b"
)
ENFORCE = re.compile(
    r"\b(must|never|do not|don't|required|only|cannot|can't|always|"
    r"no |not |retain|preserve|reject|forbid)\b",
    re.I,
)
JUDGMENT = re.compile(
    r"\b(prefer|when practical|consider|judgment|tradeoff|if unclear|"
    r"should|avoid layered|root cause|worth)\b",
    re.I,
)
SENTENCE = re.compile(r"(?<=[.!?])\s+(?=[A-Z`])")


def files():
    found = []
    for relative in AGENT_PATHS:
        path = ROOT / relative
        if path.is_file():
            found.append(path)
    for pattern in AGENT_GLOBS:
        found.extend(sorted(ROOT.glob(pattern)))
    unique = []
    seen = set()
    for path in found:
        if path in seen:
            continue
        seen.add(path)
        unique.append(path)
    return unique


def claims_in(text):
    chunks = []
    for raw in text.splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or line.startswith("```") or line.startswith("|"):
            continue
        if line.startswith(("- ", "* ")):
            chunks.append(line[2:].strip())
            continue
        if len(line) < 40:
            continue
        for sentence in SENTENCE.split(line):
            sentence = sentence.strip()
            if len(sentence) >= 40:
                chunks.append(sentence)
    return chunks


def classify(claim):
    # Unmarked description restates the tree. Judgment is only explicit tradeoff language.
    if ENFORCE.search(claim):
        return "enforce"
    if JUDGMENT.search(claim):
        return "judgment"
    return "restate"


def main():
    rows = []
    totals = {"restate": 0, "enforce": 0, "judgment": 0}
    for path in files():
        text = path.read_text(errors="replace")
        counted = {"restate": 0, "enforce": 0, "judgment": 0}
        samples = {key: [] for key in counted}
        for claim in claims_in(text):
            kind = classify(claim)
            counted[kind] += 1
            totals[kind] += 1
            if len(samples[kind]) < 2:
                samples[kind].append(claim[:180])
        rows.append({
            "path": path.relative_to(ROOT).as_posix(),
            "bytes": path.stat().st_size,
            "claims": sum(counted.values()),
            **counted,
            "samples": samples,
        })
    rows.sort(key=lambda row: row["bytes"], reverse=True)
    destination = ROOT / "build/agent-text-audit"
    destination.mkdir(parents=True, exist_ok=True)
    (destination / "inventory.json").write_text(json.dumps({
        "files": rows,
        "totals": totals,
        "bytes": sum(row["bytes"] for row in rows),
    }, indent=2))
    print(f"{'bytes':>8}  {'claims':>6}  {'restate':>7}  {'enforce':>7}  {'judge':>7}  path")
    for row in rows:
        print(
            f"{row['bytes']:8d}  {row['claims']:6d}  {row['restate']:7d}  "
            f"{row['enforce']:7d}  {row['judgment']:7d}  {row['path']}"
        )
    print(
        f"{sum(row['bytes'] for row in rows):8d}  {sum(row['claims'] for row in rows):6d}  "
        f"{totals['restate']:7d}  {totals['enforce']:7d}  {totals['judgment']:7d}  TOTAL"
    )


if __name__ == "__main__":
    sys.exit(main())

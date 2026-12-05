#!/usr/bin/env python3
"""Check that the pruned project guide stays short and role prose stays out.

The ablation kept this guide only because longer instruction sets did not
score higher. Role toml files are not part of that guide.
"""

from pathlib import Path
import tomllib


ROOT = Path(__file__).resolve().parent.parent
REQUIRED = (
    "Sidebar selection updates Preview only.",
    "Current changes only through an explicit load or clear.",
    "Do not silently move output onto a different monitor.",
)


def require(condition, message):
    if not condition:
        raise SystemExit(f"FAIL: {message}")


def main():
    guide = (ROOT / "AGENTS.md").read_text()
    for sentence in REQUIRED:
        require(sentence in guide, f"AGENTS.md missing: {sentence}")
    require(len(guide.encode("utf-8")) <= 1000, "AGENTS.md is past the pruned size")
    config = tomllib.loads((ROOT / ".codex/config.toml").read_text())
    require(
        config.get("project_doc_max_bytes", 32768) >= len(guide.encode("utf-8")),
        "project instruction budget would truncate AGENTS.md",
    )
    roles = sorted((ROOT / ".codex/agents").glob("*.toml"))
    require(roles == [], "project role instructions were removed")
    for name in ("SKILLS.md", "SEARCH.md"):
        require(not (ROOT / name).exists(), f"{name} was removed")
    print("PASS: pruned AGENTS.md fits and contains the two behavior sentences")
    print("PASS: no project role prose")


if __name__ == "__main__":
    main()

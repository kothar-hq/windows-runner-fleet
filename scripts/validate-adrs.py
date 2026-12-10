#!/usr/bin/env python3
"""Validate ADR structure, status, and main-branch immutability."""

from __future__ import annotations

import re
import subprocess
import sys
from pathlib import Path

CATEGORIES = {
    "operational": "OP",
    "business": "BIZ",
    "product": "PRD",
    "security": "SEC",
    "platform": "PLT",
    "data-governance": "DAT",
}
ALLOWED_MAIN = {"accepted", "superseded"}
ADR_RE = re.compile(
    r"^docs/adr/(operational|business|product|security|platform|data-governance)/"
    r"(?P<prefix>OP|BIZ|PRD|SEC|PLT|DAT)-(?P<num>\d{4})-[a-z0-9-]+\.md$"
)
STATUS_RE = re.compile(r"^\*\*Status:\*\*\s*(.+)$", re.I | re.M)
DATE_RE = re.compile(r"^\*\*Date:\*\*\s*\d{4}-\d{2}-\d{2}\s*$", re.I | re.M)
SUPER_RE = re.compile(r"^\*\*Superseded by:\*\*\s*(.+)$", re.I | re.M)


def run(*args: str) -> tuple[int, str]:
    p = subprocess.run(args, capture_output=True, text=True)
    return p.returncode, p.stdout.strip()


def git_branch() -> str:
    code, out = run("git", "rev-parse", "--abbrev-ref", "HEAD")
    return out if code == 0 else ""


def git_show(ref: str) -> str | None:
    code, out = run("git", "show", ref)
    return out if code == 0 else None


def staged_adrs() -> list[str]:
    code, out = run("git", "diff", "--cached", "--name-only", "--diff-filter=ACMR")
    if code != 0:
        return []
    return [line for line in out.splitlines() if ADR_RE.match(line)]


def normalize(text: str) -> str:
    text = STATUS_RE.sub("", text)
    text = SUPER_RE.sub("", text)
    return re.sub(r"\n{3,}", "\n\n", text).strip()


def status(text: str) -> str | None:
    m = STATUS_RE.search(text)
    return m.group(1).strip() if m else None


def validate_file(path: str, content: str, branch: str, errors: list[str]) -> None:
    m = ADR_RE.match(path)
    if not m:
        return
    category = path.split("/")[2]
    expected = CATEGORIES[category]
    if m.group("prefix") != expected:
        errors.append(f"{path}: prefix {m.group('prefix')} does not match category {category}/{expected}")
    if not DATE_RE.search(content):
        errors.append(f"{path}: missing '**Date:** YYYY-MM-DD'")
    st = status(content)
    if not st:
        errors.append(f"{path}: missing '**Status:**'")
        return
    if branch == "main" and st.lower() not in ALLOWED_MAIN:
        errors.append(f"{path}: on main status must be Accepted or Superseded (got '{st}')")

    old = git_show(f"HEAD:{path}")
    if old is None:
        return
    if normalize(old) != normalize(content):
        errors.append(f"{path}: ADR body is immutable on main/history; only Status/Superseded by may change")
    old_st = (status(old) or "").lower()
    new_st = st.lower()
    if old_st != new_st and new_st != "superseded":
        errors.append(f"{path}: existing ADR status may only change to Superseded")


def main() -> int:
    errors: list[str] = []
    branch = git_branch()
    files = staged_adrs()
    if files:
        for path in files:
            content = git_show(f":{path}")
            if content is not None:
                validate_file(path, content, branch, errors)
    else:
        for path in Path("docs/adr").rglob("*.md"):
            rel = path.as_posix()
            if not ADR_RE.match(rel):
                continue
            validate_file(rel, path.read_text(encoding="utf-8"), branch, errors)

    if errors:
        print("ADR validation failed:")
        for err in errors:
            print(f"- {err}")
        return 1
    print("ADR validation passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())

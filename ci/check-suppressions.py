#!/usr/bin/env python3
"""Refuse unreviewed check suppressions (CLAUDE.md: never make a check pass
by disabling a test, bypassing the type checker, relaxing a lint rule or
swallowing a failure).

Every marker below must be listed in ci/suppressions.allow with its count and
the reason it cannot be fixed. The count is exact in both directions: a new
marker fails, and a removed one fails until the allowlist shrinks with it, so
the list only ever describes what is really in the tree.

  ci/check-suppressions.py              check every tracked file
  ci/check-suppressions.py --self-test  test the marker patterns

Also used by .claude/hooks/suppressions.py to stop an edit that adds one.
"""
from __future__ import annotations

import re
import subprocess
import sys
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ALLOW = ROOT / "ci" / "suppressions.allow"

MARKERS: dict[str, re.Pattern[str]] = {
    "rust-allow": re.compile(r"#!?\[\s*allow\s*\("),
    "rust-ignore-test": re.compile(r"#\[\s*ignore\b"),
    "eslint-disable": re.compile(r"eslint-disable"),
    "ts-ignore": re.compile(r"@ts-(ignore|expect-error|nocheck)\b"),
    "ts-any-cast": re.compile(r"\bas\s+any\b"),
    "js-focused-or-skipped-test": re.compile(r"\b(it|test|describe)\.(only|skip)\s*\("),
    "python-noqa": re.compile(r"#\s*noqa\b"),
    "python-type-ignore": re.compile(r"#\s*type:\s*ignore\b"),
    "rubocop-disable": re.compile(r"rubocop:disable"),
    "shellcheck-disable": re.compile(r"shellcheck\s+disable="),
    "ci-continue-on-error": re.compile(r"continue-on-error:\s*true"),
}
# This checker, its hook and their allowlist name the markers on purpose.
SELF = {"ci/check-suppressions.py", "ci/suppressions.allow", ".claude/hooks/suppressions.py", "CLAUDE.md"}
SKIP = re.compile(r"(^|/)(package-lock\.json|Cargo\.lock|Gemfile\.lock|licences\.json|schema\.d\.ts)$"
                  r"|\.(png|jpe?g|der|ico|woff2?|ttf|zip|xz|gz)$")


def markers_in(text: str) -> Counter[str]:
    found: Counter[str] = Counter()
    for line in text.splitlines():
        for name, pattern in MARKERS.items():
            if pattern.search(line):
                found[name] += 1
    return found


def scan() -> Counter[tuple[str, str]]:
    files = subprocess.run(["git", "ls-files", "-z"], cwd=ROOT, check=True, capture_output=True).stdout.split(b"\0")
    found: Counter[tuple[str, str]] = Counter()
    for raw in files:
        path = raw.decode()
        if not path or path in SELF or SKIP.search(path):
            continue
        try:
            text = (ROOT / path).read_text(encoding="utf-8")
        except (UnicodeDecodeError, FileNotFoundError, IsADirectoryError):
            continue
        for name, n in markers_in(text).items():
            found[(path, name)] += n
    return found


def allowed() -> tuple[Counter[tuple[str, str]], list[str]]:
    allow: Counter[tuple[str, str]] = Counter()
    problems = []
    for i, line in enumerate(ALLOW.read_text(encoding="utf-8").splitlines(), 1):
        if not line.strip() or line.startswith("#"):
            continue
        parts = line.split("\t")
        if len(parts) != 4 or parts[1] not in MARKERS or not parts[2].isdigit() or len(parts[3].strip()) < 10:
            problems.append(f"{ALLOW.name}:{i}: want 'path<TAB>marker<TAB>count<TAB>reason' with a known marker and a real reason")
            continue
        allow[(parts[0], parts[1])] = int(parts[2])
    return allow, problems


def self_test() -> None:
    hits = {
        "#[allow(dead_code)]": "rust-allow", "#![allow(clippy::x)]": "rust-allow", "#[ignore]": "rust-ignore-test",
        "// eslint-disable-line x": "eslint-disable", "// @ts-expect-error": "ts-ignore", "x as any": "ts-any-cast",
        "it.skip('a', f)": "js-focused-or-skipped-test", "test.only(": "js-focused-or-skipped-test",
        "import x  # noqa: E402": "python-noqa", "y = 1  # type: ignore": "python-type-ignore",
        "# rubocop:disable Foo": "rubocop-disable", "# shellcheck disable=SC2086": "shellcheck-disable",
        "  continue-on-error: true": "ci-continue-on-error",
    }
    for line, name in hits.items():
        assert markers_in(line)[name] == 1, (line, name)
    for line in ["args().skip(1)", "r.skip(2)", "let allowance = 1;", "many anyhow", "ignore_errors()", "continue-on-error: false"]:
        assert not markers_in(line), line
    print("self-test passed")


def main() -> int:
    if sys.argv[1:] == ["--self-test"]:
        self_test()
        return 0
    allow, problems = allowed()
    found = scan()
    for key in sorted(set(found) | set(allow)):
        have, may = found.get(key, 0), allow.get(key, 0)
        path, name = key
        if have > may:
            problems.append(f"{path}: {have - may} new '{name}' suppression(s). Fix the cause instead; "
                            f"if it truly cannot be fixed, list it in ci/suppressions.allow with the reason.")
        elif have < may:
            problems.append(f"{path}: '{name}' allowed {may} but found {have}; lower the count in ci/suppressions.allow.")
    for p in problems:
        print(p, file=sys.stderr)
    if problems:
        return 1
    print(f"suppressions: {sum(found.values())} in the tree, all reviewed")
    return 0


if __name__ == "__main__":
    sys.exit(main())

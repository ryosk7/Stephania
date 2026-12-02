#!/usr/bin/env python3
"""Claude Code PreToolUse hook: stop an edit that adds a check suppression.

Blocks (exit 2) a Write, Edit or MultiEdit that leaves a file with more
suppression markers (#[allow], eslint-disable, @ts-ignore, it.skip, noqa,
continue-on-error, ...) than it had. The markers and the allowlist live in
ci/check-suppressions.py, which CI runs over the whole tree.
"""
import importlib.util
import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("check_suppressions", ROOT / "ci" / "check-suppressions.py")
cs = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cs)


def main() -> None:
    try:
        event = json.load(sys.stdin)
    except json.JSONDecodeError:
        return
    tool = event.get("tool_name", "")
    inp = event.get("tool_input") or {}
    if tool not in ("Write", "Edit", "MultiEdit"):
        return
    try:
        rel = str(Path(inp.get("file_path", "")).resolve().relative_to(ROOT))
    except ValueError:
        return  # outside this repository
    if rel in cs.SELF or cs.SKIP.search(rel):
        return
    if tool == "Write":
        before, after = "", inp.get("content", "")
        try:
            before = (ROOT / rel).read_text(encoding="utf-8")
        except (FileNotFoundError, UnicodeDecodeError):
            pass
    elif tool == "Edit":
        before, after = inp.get("old_string", ""), inp.get("new_string", "")
    else:
        edits = inp.get("edits", [])
        before = "\n".join(e.get("old_string", "") for e in edits)
        after = "\n".join(e.get("new_string", "") for e in edits)
    added = cs.markers_in(after) - cs.markers_in(before)
    if added:
        print(f"Suppression rule (CLAUDE.md): this edit adds {dict(added)} to {rel}.", file=sys.stderr)
        print("Fix the cause instead of silencing the check. If it truly cannot be fixed, say so to the owner;", file=sys.stderr)
        print("an approved exception goes in ci/suppressions.allow with its reason.", file=sys.stderr)
        sys.exit(2)


if __name__ == "__main__":
    main()

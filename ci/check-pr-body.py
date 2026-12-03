#!/usr/bin/env python3
"""Pull request descriptions follow the report format of CLAUDE.md (§8-§10).

Required sections (level-2 headings, in any order):
  Summary, Acceptance criteria, Architecture, Verification, Quality Gates,
  Risks, Technical Debt, Prevention, Status

Rules:
- Acceptance criteria: at least one bullet, and every bullet names how it is
  checked: "verified by: <test, command or CI job>" or, when it could not
  be checked, "unverified: <why>".
- Status: exactly one of Verified, Partially Verified, Failed.
- Status Verified: no criterion may be unverified.
- Any other status: Risks must say what is unverified (not empty, not "None").
- Every other section has content ("None" is allowed where nothing applies).

Dependabot pull requests are exempt (their description is generated).

  check-pr-body.py --text-env PR_BODY [--author-env PR_AUTHOR]
  check-pr-body.py --self-test
"""
import argparse
import os
import re
import sys

SECTIONS = ["Summary", "Acceptance criteria", "Architecture", "Verification", "Quality Gates",
            "Risks", "Technical Debt", "Prevention", "Status"]
STATUSES = {"Verified", "Partially Verified", "Failed"}
EXEMPT_AUTHORS = {"dependabot[bot]"}
CHECKED = re.compile(r"\b(verified by|unverified):\s*\S", re.IGNORECASE)
UNVERIFIED = re.compile(r"\bunverified:\s*\S", re.IGNORECASE)
NONE = re.compile(r"^\s*(none|n/a|-)\.?\s*$", re.IGNORECASE)


def sections(body: str) -> dict:
    out, current = {}, None
    for line in body.splitlines():
        m = re.match(r"^##\s+(.+?)\s*#*\s*$", line)
        if m and not line.startswith("###"):
            current = m.group(1).strip()
            out.setdefault(current, [])
        elif current is not None:
            out[current].append(line)
    return {k: "\n".join(v).strip() for k, v in out.items()}


def bullets(text: str) -> list:
    items, cur = [], None
    for line in text.splitlines():
        if re.match(r"^\s*([-*]|\d+\.)\s+", line):
            if cur is not None:
                items.append(cur)
            cur = line.strip()
        elif cur is not None and line.strip():
            cur += " " + line.strip()
    if cur is not None:
        items.append(cur)
    return items


def problems(body: str) -> list:
    s = sections(body or "")
    errs = [f"missing section '## {name}'" for name in SECTIONS if name not in s]
    for name in SECTIONS:
        if name in s and not s[name]:
            errs.append(f"section '## {name}' is empty (write None if nothing applies)")
    criteria = bullets(s.get("Acceptance criteria", ""))
    if "Acceptance criteria" in s and not criteria:
        errs.append("Acceptance criteria needs at least one bullet")
    # Inline code names the markers without using them (e.g. `unverified:`).
    criteria = [re.sub(r"`[^`]*`", "", c) for c in criteria]
    for c in criteria:
        if not CHECKED.search(c):
            errs.append(f"acceptance criterion without 'verified by:' or 'unverified:': {c[:80]}")
    status = s.get("Status", "").strip().splitlines()[0].strip().strip("*` ") if s.get("Status") else ""
    if "Status" in s and status not in STATUSES:
        errs.append(f"Status must be one of {', '.join(sorted(STATUSES))}, not '{status}'")
    unverified = [c for c in criteria if UNVERIFIED.search(c)]
    if status == "Verified" and unverified:
        errs.append("Status is Verified but some acceptance criteria are unverified")
    if status in STATUSES - {"Verified"} and NONE.match(s.get("Risks", "") or "none"):
        errs.append(f"Status is {status}: Risks must name what is unverified")
    return errs


GOOD = """## Summary
Adds X.
## Acceptance criteria
- [A1] the device answers 202 — verified by: services/control/test/x_test.rb
- [A2] runs on a Pi — unverified: no device in CI
## Architecture
None.
## Verification
Ruby tests pass.
## Quality Gates
All green.
## Risks
A2 is unverified on hardware.
## Technical Debt
None
## Prevention
New test.
## Status
Partially Verified
"""


def self_test() -> int:
    cases = [
        (GOOD, []),
        (GOOD.replace("Partially Verified", "Verified"), ["unverified"]),
        (GOOD.replace("## Prevention\nNew test.\n", ""), ["missing section '## Prevention'"]),
        (GOOD.replace("— verified by: services/control/test/x_test.rb", ""), ["without 'verified by:'"]),
        (GOOD.replace("Partially Verified", "Done"), ["Status must be one of"]),
        (GOOD.replace("A2 is unverified on hardware.", "None."), ["Risks must name"]),
        (GOOD.replace("## Architecture\nNone.\n", "## Architecture\n\n"), ["is empty"]),
        (GOOD.replace("- [A1] the device answers 202 — verified by: services/control/test/x_test.rb\n- [A2] runs on a Pi — unverified: no device in CI\n", "None\n"),
         ["at least one bullet"]),
        (GOOD.replace("- [A2] runs on a Pi — unverified: no device in CI\n", "").replace("Partially Verified", "Verified"), []),
        ("", ["missing section '## Summary'"]),
        # Markers quoted as inline code are not markers.
        (GOOD.replace("- [A2] runs on a Pi — unverified: no device in CI\n", "- [A2] names `unverified:` — verified by: t\n").replace("Partially Verified", "Verified"), []),
        (GOOD.replace("— verified by: services/control/test/x_test.rb", "`verified by: x`"), ["without 'verified by:'"]),
        # A multi-line bullet keeps its "verified by" from the next line.
        (GOOD.replace("the device answers 202 — verified by:", "the device answers 202\n  verified by:"), []),
    ]
    failed = 0
    for body, want in cases:
        got = problems(body)
        ok = (not want and not got) or (want and all(any(w in g for g in got) for w in want))
        if not ok:
            failed += 1
            print(f"FAIL: want {want}, got {got}\n{body[:200]}")
    print(f"check-pr-body self-test: {len(cases) - failed}/{len(cases)} passed")
    return 1 if failed else 0


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--text-env")
    ap.add_argument("--author-env")
    ap.add_argument("--self-test", action="store_true")
    a = ap.parse_args()
    if a.self_test:
        return self_test()
    if not a.text_env:
        ap.error("--text-env is required")
    if a.author_env and os.environ.get(a.author_env, "") in EXEMPT_AUTHORS:
        print("pull request description: generated by a bot, not checked")
        return 0
    errs = problems(os.environ.get(a.text_env, ""))
    if errs:
        print("The pull request description does not follow the report format (CLAUDE.md §8-§10,"
              " template: .github/pull_request_template.md):")
        for e in errs:
            print(f"  - {e}")
        return 1
    print("pull request description: report format complete")
    return 0


if __name__ == "__main__":
    sys.exit(main())

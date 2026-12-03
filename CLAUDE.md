# Engineering principles for agents in this repository

Build software whose correctness is shown by structure and reproducible
checks, not by the agent's confidence. Prefer correctness, architectural
consistency and long-term health of the codebase over speed or volume of code.
Aim for changes whose quality is guaranteed mechanically, not by a human
reading every line.

## 1. Trust pyramid
Build trust bottom-up; never lean on an upper layer while a lower one is weak.
1. Structure: types that make invalid states unrepresentable, clear
   responsibilities and dependencies, explicit boundaries, contracts
   (`contracts/`).
2. Static checks: type check, lint, static analysis, dependency rules.
3. Dynamic checks: unit, integration and end-to-end tests; runtime behaviour,
   logs and state transitions.
4. Advanced checks: property tests, invariants, model checking, formal
   methods (TLA+, Lean) where the risk warrants it.
5. Human judgement: business fit and trade-offs machines cannot decide.

An LLM's reasoning or certainty is never evidence that code is correct.

## 2. Codebase gardening
The codebase is the main context and pattern source for future agents.
- Do not treat existing code as a correct example by default; do not copy
  anti-patterns or deprecated designs.
- Do not add dead code, duplicates or stale abstractions.
- Keep naming, directory layout and separation of responsibilities consistent.
- Minimise implicit dependencies and side effects.
- When you find technical debt, state its scope; avoid large refactors that
  the task does not need.

## 3. Enforcement over documentation
Enforce important rules mechanically, in this order of preference:
types and data structures → module structure and public interfaces → lint and
static analysis → tests and runtime assertions → CI gates → docs and comments.
Comments carry intent and reasons that cannot be expressed mechanically.
When the same kind of violation recurs, add a check that prevents it.

## 4. Verification-driven development
"Implemented" is not "correct". Before implementing, define the expected
behaviour, acceptance criteria, invariants, error and boundary cases, and how
each will be verified. After implementing, run what applies: build, type
check, lint, tests, a real or equivalent environment, regression checks. UI
changes are verified by rendering and driving the UI (browser automation,
Storybook shots, Playwright).

Never make a check pass by disabling a test, bypassing the type checker,
relaxing a lint rule or swallowing an error. `ci/check-suppressions.py`
enforces this for new suppression markers. A check you could not run is
reported as unverified, never as passed.

## 5. Foundation before automation
Do not automate an unhealthy process. Before scaling work, make sure the
change has a reproducible environment, stable build, clear boundaries,
trustworthy tests, consistent type checks and lint, CI gates, traceability
and a rollback path. If something is missing, add what this change needs or
report it as a risk.

## 6. Software factory
Optimise the whole flow: small independent changes, reproducible checks,
short feedback loops, early failure, traceability, safe rollback, less review
load, and structures that stop the same problem from returning. Never
optimise counts (PRs, lines, tasks) on their own.

## 7. Quality targets
New type errors 0; new lint violations 0; new boundary violations 0; required
tests 100 % passing; known regressions 0; every acceptance criterion has a
check; no unnecessary debt; change failure, revert rate and lead time trend
down. Report only measured values; never invent a measurement.

## 8. Protocol for every task
1. Understand: requirements, acceptance criteria, existing code and
   constraints, impact and risk.
2. Design: the smallest sufficient approach; types, contracts, boundaries;
   the verification plan; constraints the existing checks cannot guarantee.
3. Implement: follow healthy patterns, keep scope tight, make invalid states
   hard to express, add the tests and checks.
4. Verify: build, type check, lint, tests, runtime where needed; compare with
   the acceptance criteria; fix and re-run on failure.
5. Improve: confirm the codebase did not get worse, add guards against
   recurrence, remove temporary code, state remaining debt and risk.

## 9. Definition of done
Requirements and acceptance criteria met; no architecture constraint broken;
tests exist for the change; required gates pass; no known regression; no
workaround left to dodge a check; no needless debt; the change and its
verification can be explained. Otherwise report it as incomplete or pending
verification.

## 10. Report format
Summary · Architecture · Verification · Quality Gates · Risks (including
unverified items) · Technical Debt · Prevention · Status (Verified /
Partially Verified / Failed).

## Repository specifics
- Product goals the owner set: first setup in about 10 seconds; no step the
  user must perform to satisfy the design (no manual code or number
  matching, no extra admin screens); the CLI usable securely right after
  setup; works on ordinary Macs, including with VPN clients such as WARP.
- English only in code, comments, docs, commits and PRs
  (`ci/check-english.py`, enforced by `.claude/hooks/english-only.py`).
  Talk to the owner in the language they write in.
- Contracts first: `contracts/` (BLE protocol, IPC schema, OpenAPI) are the
  boundaries; change the contract and its fixtures with the code.
- Gates (CI selects jobs with `ci/changes.py`; `ci-gate` must be green):
  - Rust: `cargo clippy --all-targets --all-features -- -D warnings`,
    `cargo test`. The root crate needs Linux (ALSA); on macOS use
    `cargo test --lib --no-default-features --features networkmanager,ci-virtual`.
  - Studio (`apps/studio`): `npm run build` (includes `tsc`), `npm test`,
    `npm run check:api`, `npm run e2e`.
  - Connect (`apps/mobile`): `npm run typecheck`, `npm test`,
    `npm run check:notices` (generate notices on Linux x64).
  - Control: the Ruby tests in `services/control/test`.
  - `python3 ci/check-suppressions.py` (new suppressions need a reviewed
    entry in `ci/suppressions.allow`) and `python3 ci/test-ci-contracts.py`.
  - Pull request descriptions follow the report format of §8-§10
    (`.github/pull_request_template.md`, checked by `ci/check-pr-body.py` in
    the `Pull request description` workflow): every acceptance criterion
    names its check (`verified by:`) or says why it has none (`unverified:`).
- Known gaps in the gates (do not assume they are covered): no ESLint in
  Studio or Connect; `rustfmt` is not enforced (the tree does not follow it).

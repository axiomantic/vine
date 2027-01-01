# Vine Two-Key Gate Specification

> **Deterministic Mechanical & Semantic Verification Gate**  
> *A normative specification eliminating the "Green Mirage" through dual-key verification, automated test runner discovery, and cryptographic gate tokens.*

---

## 1. The "Green Mirage" Problem & The Two-Key Solution

In autonomous multi-agent engineering, a branch may appear clean and mergeable according to `git merge-tree` while containing fatal semantic breakage (type errors, broken ABI contracts, test regressions). Conversely, tests might pass in isolation on an outdated base commit that cannot merge cleanly.

Vine eliminates this **Green Mirage** by enforcing the **Two-Key Gate**:

```mermaid
flowchart TD
    Worker["Worker Turn Complete"] --> Gate["vine gate"]

    subgraph Key1["Key 1: Mechanical Merge Gate"]
        MergeTree["git merge-tree --write-tree main HEAD"]
        MergeTree -->|Exit 0: Clean| Pass1["Key 1 PASSED"]
        MergeTree -->|Exit 1: Conflict| Fail1["CONFLICTED<br/>(Gate Rejected)"]
    end

    subgraph Key2["Key 2: Semantic Test Gate"]
        Runner["Discover Test Runner<br/>(nimble, cargo, npm, cmake, pytest, go)"]
        Runner --> LiveRun["Execute Live Project Test Suite"]
        LiveRun -->|Exit 0: Green| Pass2["Key 2 PASSED"]
        LiveRun -->|Exit != 0: Red| Fail2["GATE_FAILED<br/>(Gate Rejected)"]
    end

    Gate --> Key1
    Pass1 --> Key2

    Pass2 --> StampToken["Stamp Cryptographic Gate Token<br/>({gate_token, commit_sha, timestamp})"]
    StampToken --> Ready["State: READY_FOR_WEAVE"]
    Ready --> Weave["vine weave (Fast-Forward to Trunk)"]
```

---

## 2. Key 1: In-Memory Mechanical Merge Gate

Key 1 executes a non-destructive, in-memory 3-way tree merge against the target base branch (default `main` or configured parent):

```bash
git merge-tree --write-tree "$BASE_BRANCH" HEAD
```

- **Exit 0**: The branch can be mechanically merged without conflict markers. The computed merge tree OID is captured.
- **Exit 1**: Conflicts detected (either in `git merge-tree --write-tree`, unmerged index entries in `git ls-files -u`, or leftover conflict markers reported by `git diff --check`). Vine marks the strand state as `CONFLICTED` and outputs the offending file paths. The worker must resolve conflicts *inside the strand* before proceeding.

### Base Divergence Gate (`ExitGateBaseDiverged = 11`) & Merge-Default `vine sync`
- Before running Key 2 tests (`vine gate` / `vine submit`) and before checking Key 3 `audit_token` ratification (`vine weave`), Vine verifies `commits_behind == 0` against the target base branch.
- If `commits_behind > 0`, Vine fails fast with **Exit `11` (`ExitGateBaseDiverged`)** and structured JSON (`commits_behind`, `base_branch`, `remediation`), preventing wasted Key 2/Key 3 cycles or misleading audit-token mismatch errors.
- `vine sync` merges the parent branch by default (`git merge --no-edit <parent>`, or `git rebase` with `--rebase`). On conflict, it returns structured JSON with `status: "conflict"`, `conflicted_files`, and actionable next steps (`git add <files>`, `git commit --no-edit`, `vine submit`).
- Calling `sync_base` (via `vine sync` or auto-heal when a manual `git merge <base>` brings `commits_behind` to `0`) clears stale `verified_test_command`, `gate_token`, `audit_token`, `merge_tree_sha`, and `inspected_tree_sha` so a synced strand must pass a fresh full Key 2 test run and Key 3 audit, while preserving immutable `orig_base_commit` (the initial fork SHA recorded by `vine new`).

### Key 3 Merge & Shared-File Forensics (`vine audit inspect`)
- Every strand records immutable `orig_base_commit` on `vine new` (falling back to `base_commit` for older manifests).
- `vine audit inspect [--json]` and Key 3 audit Markdown reports (`audit-round-<N>.md` / `audit-latest.md`) surface:
  - `orig_base_commit`: the original fork commit SHA.
  - `upstream_commits_since_fork`: `{sha, subject}` entries from `git log <orig_base_commit>..<baseRef>`.
  - `shared_overlap_files`: sorted deduplicated files modified both upstream since fork and on the strand, unioned with declared active-sibling shared overlaps.
  - `merge_commits`: `{sha, subject, diff_cc}` entries for merge commits on the strand since `orig_base_commit`, capturing `git show --cc --format= --patch <sha>` so Key 3 auditors see exact conflict resolutions.
- Whenever any of `upstream_commits_since_fork`, `shared_overlap_files`, or `merge_commits` is non-empty, `vine audit inspect` and `audit-round-<N>.md` / `audit-latest.md` render a `## Merge & Shared-File Forensics` section.

### Key 3 Six-Pillar Audit Rubric, Severity Exit Condition & Out-of-Scope Disposition
- `vine audit inspect` (human-readable output and `--json` `audit_rubric`) emits the Six-Pillar Audit Rubric enforced at Key 3.
- Under **Pillar 4 (Aggressive Replacement Purge)**, all superseded legacy code, shims, and fallbacks must be deleted in the same strand. Key 3 `@auditor` MUST reject (`vine audit reject --defect CRIT-UNPURGED-LEGACY ...`) whenever any `DELETE`-disposition legacy path, dual-write shim, or fallback remains in the diff or untouched in base files.
- **In-Scope Severity Exit Condition**: Key 3 blocks on **0 open defects of any severity (`CRIT`, `HIGH`, `MED`, or `LOW`)** inside the strand's diff (unused imports, lock bugs, edge cases, and stale comments MUST trigger `vine audit reject` and be fixed before weave; reserve `INFO` strictly for factual observations requiring zero code change).
- **Out-of-Scope Disposition**: Every Auditor Report MUST include an **`Out-of-Scope Defects & Debt Spotted`** section (listing every real out-of-scope bug, failing test, doc drift, monolith, V1/V2 coexistence, or tech debt observed, or `None`) for the Lead Orchestrator to fix or sow via `garden plant` with appropriate `--sunlight` (`blazing` | `high` | `medium` | `low`; never sowing pure `INFO`/cosmetic churn). Auto-frame (`frame_authority = "AUTONOMOUS_DEFAULT"` in autonomous mode) and immediately auto-drain `blazing`, `high`, `medium`, and north-star-relevant follow-up seeds wave-by-wave (pausing only for genuinely irreversible/destructive changes, unclear product direction, or explicit operator check-ins); keep `sunlight = "low"` out-of-scope debt tracked as `SOWN` backlog and do NOT auto-drain it ahead of higher-priority capability or north-star goals unless it directly intersects a file or subsystem touched in an active strand, all higher-priority north-star goals and optimizations are complete, or the operator explicitly asks for a hygiene sweep.

---

## 3. Key 2: Live Compiler & Test Suite Gate

Key 2 verifies semantic correctness by running the project's actual build and test suite inside the isolated strand directory.

### Automated Test Runner Discovery Cascade
If `--test-command` is not explicitly provided, Vine inspects the strand repository root and evaluates the discovery cascade:

| Precedence | Indicator File | Inferred Test Runner Command |
| :---: | :--- | :--- |
| **1** | `vine.toml` (`[gate] test_command`) | User-configured project test command |
| **2** | `CMakePresets.json` / `CMakeLists.txt` | `ctest --preset default` or `cmake --build build -t test` |
| **3** | `*.nimble` | `nimble test` |
| **4** | `Cargo.toml` | `cargo test` |
| **5** | `pnpm-lock.yaml` | `pnpm test` |
| **6** | `yarn.lock` | `yarn test` |
| **7** | `package.json` | `npm test` |
| **8** | `pyproject.toml` / `uv.lock` | `uv run pytest` |
| **9** | `go.mod` | `go test ./...` |
| **10** | `Makefile` | `make test` |

### Custom Test Command Override
Workers can provide explicit custom commands using the `--` POSIX separator or `--test-command`:
```bash
vine gate -- nimble test --verbose
vine gate --test-command "pytest tests/integration"
```

### Epic Changelog Queue & Assembly Gate (`vine changelog`)
When parallel child strands target an `epic/*` parent branch, concurrent edits to `CHANGELOG.md` cause avoidable merge conflicts. Vine eliminates this bottleneck with an atomic Redis/Lua epic changelog queue (`<prefix>epic:<project>:<epic>:changelog`):
- **Queueing from Epic Child Strands**: Running `vine changelog "<entry>" [--section <Added|Changed|Fixed|...>]` inside a strand whose `parent_branch` starts with `epic/` (or with `--epic <epic_branch>`) atomically upserts `{task_id, section, entry, author, updated_at}` in Redis keyed by `task_id` without modifying `CHANGELOG.md` on disk (pass `--local` to force an on-disk edit). Re-running `vine changelog` in the same strand updates its entry idempotently.
- **Key 2 Enforcement**: For `epic/*` child strands, the Key 2 changelog gate passes if either `CHANGELOG.md` is updated in the strand diff or the epic's Redis queue contains an entry for the strand's `task_id` (reporting `changelog_queued: true`). Non-epic strands targeting `main` retain direct `CHANGELOG.md` diff enforcement.
- **Listing & Assembly**: `vine changelog --list [--epic <epic_branch>] [--json]` lists queued entries sorted deterministically by `task_id`. `vine changelog --assemble [--epic <epic_branch>] [--json]` groups queued entries by section under `## [Unreleased]` in `CHANGELOG.md` (creating `## [Unreleased]` if missing and skipping exact duplicates) and clears the Redis queue on successful write.
- **Epic-to-Main Weave Gate (`ExitGateEpicIntegration = 13`)**: Weaving `epic/*` into `main` fails fast with exit code `13`, `pending_changelog_entries`, and remediation guidance if un-assembled entries remain in the epic's Redis changelog queue.

---

## 4. Cryptographic Gate Token Protocol

When both Key 1 and Key 2 exit with code 0:
1. Vine generates a cryptographic `gate_token` composed of:
   - `commit_sha`: Exact git commit SHA at the moment of verification.
   - `verified_at`: ISO 8601 UTC timestamp.
   - `token`: HMAC-SHA256 digest of `{commit_sha}:{verified_at}`.
2. The token is stamped into `.vine.json`.
3. The strand status transitions to `READY_FOR_WEAVE` (or `GATE_PASSED`).

### Weaving Invariant
`vine weave` checks that:
- `.vine.json` contains a valid `gate_token`.
- Current `HEAD` in the strand matches `gate_token.commit_sha`.
- If uncommitted changes exist or commits were added after `vine gate`, `vine weave` aborts with `ERR_GATE_TOKEN_STALE`.

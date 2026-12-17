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

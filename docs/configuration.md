# Vine Configuration & Workspace Manifest Reference

Vine provides isolated copy-on-write workspaces (**Strands**), polyglot build-cache normalizers, and the Two-Key integration gate for parallel multi-agent development.

This document details all configuration options, environment variables, the `vine.toml` file schema, and the `.vine.json` runtime manifest specification.

---

## 1. Environment Variables Reference

All Vine-controlled environment variables use the canonical `VINE_` prefix.

| Variable | Fallback Alias | Type | Default | Description |
| :--- | :--- | :--- | :--- | :--- |
| `VINE_WORKSPACES_DIR` | `VINE_WORKSPACES` | Path | `~/Development/workspaces` | Base directory where Rift copy-on-write strands and git worktrees are provisioned. |
| `VINE_PROJECTS_DIR` | `VINE_DEV_DIR` | Path | `~/Development` | Base directory where canonical git repositories reside. |
| `VINE_CONFIG` | — | Path | *Auto-discovered* | Explicit path to project `vine.toml` configuration file. |
| `VINE_PRIMARY_BRANCH` | — | String | `main` | Default target branch for gate verification and fast-forward trunk merges. Overrides `vine.toml`. |
| `VINE_TEST_COMMAND` | — | String | *Auto-detected* | Semantic test/compiler command executed during Key 2 gate checks. Overrides `vine.toml` and CLI flags. |
| `VINE_EPIC_TEST_COMMAND` | — | String | *Falls back to `test_command`* | Full verification command executed during `epic/*` to primary branch weaves. Overrides `[verification] epic_test_command` in `vine.toml`. |
| `VINE_VENV_POLICY` | — | Enum | `prompt` | Policy for isolated Python virtual environments inside strands (`prompt`, `auto_yes`, `auto_no`). |
| `VINE_GATE_TIMEOUT` | `VINE_TEST_TIMEOUT` | Float (seconds) | `180` | Key 2 test timeout. `VINE_GATE_TIMEOUT` is read first, then `VINE_TEST_TIMEOUT`. Overrides `[verification] timeout`; `--timeout/-t` on `vine gate`, `vine submit`, and `vine weave` takes precedence per invocation. |
| `VINE_CACHE_ENABLED` | — | Boolean | `true` | Master switch for runtime build-cache env injection. Accepts `0`/`false`/`no` and `1`/`true`/`yes`. Overrides `[cache] enabled`. |
| `VINE_CACHE_DISABLE` | — | Boolean | unset | When `1`, `true`, or `yes`, disables the build cache. Applied after `VINE_CACHE_ENABLED`. |
| `VINE_CACHE_CCACHE` | — | Enum | `auto` | `auto` or `off`. Controls the `ccache` PATH shims. Overrides `[cache] ccache`. |
| `VINE_CACHE_PREFIX_MAP` | — | Enum | `debug` | `debug`, `file`, or `off`. Selects `-fdebug-prefix-map` or `-ffile-prefix-map` for the shims. Overrides `[cache] prefix_map`. |
| `VINE_CACHE_SCCACHE` | — | Enum | `auto` | `auto` or `off`. Controls `sccache` and the Cargo `--remap-path-prefix` remap. Overrides `[cache] sccache`. |
| `VINE_CACHE_GO_TRIMPATH` | — | Boolean | `true` | Adds `-trimpath` to `GOFLAGS` when `go.mod` or `go.work` exists. Accepts `0`/`false`/`no`/`off` and `1`/`true`/`yes`/`on`/`auto`. Overrides `[cache] go_trimpath`. |
| `VINE_CACHE_SHIM_DIR` | — | Path | `$XDG_CACHE_HOME/vine/ccache-shims` (`~/.cache/vine/ccache-shims` if unset) | Directory holding the generated `cc`, `c++`, `clang`, `clang++`, `gcc`, `g++` shims. |

---

## 2. Configuration File (`vine.toml`)

Vine discovers configuration by walking up from the current working directory to the nearest `vine.toml` or `.vine.toml` file.

### Complete Example

```toml
# vine.toml - Project Workspace & Verification Configuration

[project]
# Primary integration branch in canonical repository (e.g. main, trunk, develop)
primary_branch = "main"

[strand]
# Virtual environment copy policy: "prompt", "auto_yes", "auto_no"
venv_policy = "prompt"

# Directories containing large dependencies that should be shared or symlinked
vendor_dirs = ["deps", "vendor", "node_modules", ".zig-cache", "nimbledeps"]

[verification]
# Semantic gate command: live test runner or compiler check
# If omitted, Vine automatically detects ctest, cargo test, pytest, nimble test, or npm test.
test_command = "pytest -v tests/"
# Full test command for epic/* to primary branch weaves.
# Falls back to test_command or auto-detection when unset.
epic_test_command = "pytest -v tests/ tests_integration/"
# Test timeout in seconds (default 180)
timeout = 180

[cache]
# Master switch for runtime build-cache env injection
enabled = true
# ccache PATH shims: "auto" or "off"
ccache = "auto"
# Prefix-map flag: "debug" (-fdebug-prefix-map), "file" (-ffile-prefix-map), or "off"
prefix_map = "debug"
# sccache and Cargo path remap: "auto" or "off"
sccache = "auto"
# Add -trimpath to GOFLAGS when go.mod or go.work exists
go_trimpath = true

[ownership]
# Shared paths that multiple active strands may intentionally modify concurrently
# (sealed paths still take precedence unless --amend-contract is passed)
shared_paths = ["CHANGELOG.md", "src/registry.nim"]
# Per-task disjoint write-set globs
# task-example = ["src/example/**", "tests/test_example.nim"]
```

### Scaffolding Configuration

To generate a starter configuration file in the current directory:
```bash
vine config init
```

To display active configuration values:
```bash
vine config show
```

---

## 3. Runtime Manifest Specification (`.vine.json`)

Every strand created by `vine new <task_id>` contains a `.vine.json` metadata manifest in its root directory. This manifest tracks the strand's complete lineage, parent branch, merge base, and lifecycle verification status.

### JSON Schema

```json
{
  "$schema": "http://json-schema.org/draft-07/schema#",
  "title": "VineStrandManifest",
  "type": "object",
  "required": [
    "task_id",
    "project",
    "strand_path",
    "branch",
    "base_branch",
    "base_commit",
    "status",
    "created_at",
    "tool"
  ],
  "properties": {
    "task_id": {
      "type": "string",
      "description": "Unique task or issue identifier (e.g. task-4102)"
    },
    "project": {
      "type": "string",
      "description": "Canonical project name"
    },
    "canonical_repo": {
      "type": "string",
      "description": "Absolute filesystem path to the canonical git repository"
    },
    "strand_path": {
      "type": "string",
      "description": "Absolute filesystem path to the isolated strand workspace"
    },
    "branch": {
      "type": "string",
      "description": "Git branch name provisioned for this strand (e.g. strand/task-4102)"
    },
    "base_branch": {
      "type": "string",
      "description": "Target trunk branch for merge verification (e.g. main)"
    },
    "base_commit": {
      "type": "string",
      "description": "Initial 40-character commit SHA at strand creation time"
    },
    "intended_merge_base": {
      "type": "string",
      "description": "Computed merge-base SHA against canonical parent branch"
    },
    "status": {
      "type": "string",
      "enum": [
        "PROVISIONED",
        "IN_PROGRESS",
        "GATE_EVALUATING",
        "CONFLICTED",
        "GATE_FAILED",
        "GATE_PASSED",
        "READY_FOR_WEAVE",
        "WEAVED"
      ],
      "description": "Lifecycle and gate verification state"
    },
    "created_at": {
      "type": "integer",
      "description": "Epoch timestamp when strand was created"
    },
    "tool": {
      "type": "string",
      "enum": ["rift", "git-worktree"],
      "description": "Underlying workspace engine used"
    },
    "gate_results": {
      "type": "object",
      "properties": {
        "clean": { "type": "boolean" },
        "key1_mechanical": { "type": "string", "enum": ["PASS", "FAIL", "SKIPPED"] },
        "key2_semantic": { "type": "string", "enum": ["PASS", "FAIL", "SKIPPED"] },
        "test_command": { "type": "string" },
        "conflicts": { "type": "array", "items": { "type": "string" } },
        "compiler_output": { "type": "string" }
      }
    }
  }
}
```

### Lifecycle States

| State | Meaning |
| :--- | :--- |
| `PROVISIONED` | Workspace created, clean working tree, 0 commits ahead of trunk. |
| `IN_PROGRESS` | Active work underway (uncommitted edits or commits ahead of trunk). |
| `GATE_EVALUATING` | Two-Key Gate verification currently running. |
| `CONFLICTED` | Key 1 mechanical pre-check detected merge conflicts against trunk. |
| `GATE_FAILED` | Key 2 semantic test/compiler suite failed (non-zero exit code). |
| `GATE_PASSED` / `READY_FOR_WEAVE` | Both Key 1 and Key 2 passed 100% green. Ready for `vine weave`. |
| `WEAVED` | Changes fast-forward merged into canonical trunk; workspace pruned. |

---

## 4. The Two-Key Gate Protocol

Before any strand can be woven into canonical trunk, it must pass `vine gate`:

1. **Key 1 (Mechanical Mergeability)**:
   Executes an in-memory merge pre-check (`git merge-tree --write-tree`) against the target branch. Verifies that the branch can merge cleanly without textual conflicts.
2. **Key 2 (Semantic Compilation & Tests)**:
   Executes the configured `test_command` inside the strand directory. Textual mergeability does not imply compilation correctness; Key 2 guarantees the code compiles and tests pass.

```bash
# Run gate verification:
vine gate

# Output as structured JSON:
vine gate --json

# Allow intentional edits to files matching [contracts].sealed_paths (mutually exclusive with --skeleton):
vine gate --amend-contract
vine submit --author <agent_id> --amend-contract

# Declare shared paths permitted across concurrent sibling strands:
vine new <task_id> --own "src/feature/**" --shared "src/registry.nim"
vine gate --shared "src/registry.nim"
vine submit --author <agent_id> --shared "src/registry.nim"
```

When `--shared` or `[ownership].shared_paths` is configured, Key 2 permits modified files matching `owned_paths` or `shared_paths` (sealed-path protection still takes precedence unless `--amend-contract` is passed), allows mutually or repo-declared shared overlaps with active sibling strands while recording them in `shared_overlap_files`, and `vine collisions` separates undeclared `collisions` from declared `shared_overlaps`.

When `--amend-contract` is passed, Key 2 runs normally on a passing suite, records `contract_amended` and `amended_sealed_paths`, surfaces a `[CONTRACT AMENDMENT]` callout in `vine audit inspect` and audit reports, and refreshes `epic/*` `sealed_hashes` on `vine weave` so sibling strands detect `ExitGateStaleContract` until they run `vine sync`. Two-Point Diff remains active; pass `--allow-test-only` explicitly if the amendment only updates sealed contract tests.

Once both keys pass:
```bash
vine weave
```

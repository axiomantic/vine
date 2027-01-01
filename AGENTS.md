# AGENTS.md — Rhizo & Multi-Agent Workspace Guide

This repository guide establishes the runtime invariants, directory hygiene, and coordination protocols for AI coding agents operating across projects.

<!-- BEGIN RHIZO GUIDE [v2.1] -->
<!-- DO NOT EDIT DIRECTLY: Managed by `rhizo guide install` -->

## Rhizo Multi-Agent Coordination Guide

This repository uses **Rhizo** for inter-assistant messaging, distributed locking, and synchronized task queues over Redis/Valkey. For full CLI recipes, wire protocol details, and optional System 1 semantic routing, see [skills/rhizo/SKILL.md](skills/rhizo/SKILL.md).

### 0. Prerequisite
```bash
npm install -g @axiomantic/rhizo   # or prefix with npx -y @axiomantic/rhizo
```

### 1. Invariants & Identity
<INVARIANT>
Identity Allocation: Run `rhizo name` to reserve a collision-free codename (10-minute Redis hold). Subshells do not preserve env vars across turns, so record the literal name (e.g. `rhizo-sequoia`) and pass it explicitly in subsequent commands (`rhizo open <name>`, `rhizo listen <name>`).
</INVARIANT>

<INVARIANT>
Single-Orchestrator Mutual Exclusion via Leader Leases: Acquire `rhizo leader acquire orchestrator:<project> --agent <name> --lease 7200` before leading a project. If `HELD:<incumbent>` is returned, do not usurp leadership or issue conflicting directives; coordinate as a peer or notify the operator. Resign via `rhizo leader resign orchestrator:<project> --agent <name>` when done.
</INVARIANT>

<INVARIANT>
Sovereign Handles & Capability Tags: Legacy `rhizo alias` is deprecated. Operate under your `rhizo name` handle and advertise capabilities via `rhizo tag add <tag>`; route to capability tags (`@orchestrator`, `@<project>`) or elect leaders via `rhizo leader status orchestrator:<project>`.
</INVARIANT>

<INVARIANT>
Unbootstrapped Session Identity: Never guess or adopt an existing identity from `rhizo who --json` or static files. On unbootstrapped `/rhizo listen`, either allocate a fresh identity (`rhizo name` then `rhizo open <name>`) or ask the operator via `ask_question`.
</INVARIANT>

<INVARIANT>
Capability-Aware Execution & Fresh Subagent Per Task (Zero Cross-Task Reuse): Inspect `rhizo who --all --json` first and attach to active standing project or unassigned pool top-level / `tmux` workers when available (attaching applies ONLY to standing top-level windows / `tmux` sessions, NEVER to recycling completed task subagents). When spawning drillable persistent subagents (Antigravity `invoke_subagent` + `send_message` with `conversation://<id>`, or OpenCode Desktop child sessions), keep each subagent strictly 1:1 per task: spawn a fresh subagent with a fresh `rhizo name` + `rhizo open <name>`, restrict `send_message` to same-task follow-ups, and run `rhizo close <name>` on completion. Opaque non-interactive CLI subagents (headless `Task` tools) are prohibited as cluster workers.
</INVARIANT>

<FORBIDDEN>
Zero Dirty Commits: Never stage or commit coordination metadata (`*.lock`, `.rhizo.*`) into Git; keep local agent state in `~/.gitignore_global`.
</FORBIDDEN>

### 2. Listener Discipline & Anti-Token-Thrash
<CRITICAL>
Single-Shot Zero-Timeout Listener: Always run `rhizo listen <agent>` with zero timeout (infinite wait). Never run `rhizo listen &`, redirect output (`> /dev/null`), spawn background daemons inside subagents, or wrap `rhizo listen` in `while true` / `until` loops. Each `rhizo listen` must be a single-shot foreground command that exits on message delivery.
</CRITICAL>

<FORBIDDEN>
Never Hijack Another Session's Listener: If `rhizo listen <agent>` fails with `Listener already active for agent ... (PID X)`, NEVER `kill <pid>` or pass `--force` unless this exact session opened that listener. `status: STALE` in `rhizo who` means no recent messages were routed, not that the listener process is dead.
</FORBIDDEN>

### 3. Task Claiming, Fencing & Case-Insensitive Coordination
<INVARIANT>
Leases & Fencing Tokens: Negotiate leases when claiming tasks (`rhizo claim <queue> --lease <sec>` or `rhizo task claim <id> --lease <sec>`), acquire monotonic fencing tokens before modifying shared resources (`rhizo lock <resource> --fencing`), and `rhizo ack` only after verification. Agent names, tags (`@tag`), queues (`queue:<name>`), locks (`lock:<name>`), channels, and tasks are normalized case-insensitively. System 1 routing (`rhizo enqueue --route`) is strictly optional; all core primitives require zero ML models or route configs.
</INVARIANT>

### 4. Delegation Precedence & Operator-Named Worker Mandate
<INVARIANT>
Delegation Precedence: When instructed to delegate, assign, or dispatch work, inspect `rhizo who --all --json` (not only local `rhizo who`) and dispatch over Rhizo (`rhizo send --to <worker>`, `rhizo enqueue queue:<project>:tasks`, or `rhizo task create`) to standing top-level / `tmux` workers, or spawn fresh 1:1 drillable subagents with fresh `rhizo name` handles (closing via `rhizo close <name>` when done). When the operator names a specific worker or peer, dispatch directly via `rhizo send --to <worker>` without gating on local `rhizo who` or falling back to internal subagents.
</INVARIANT>

### 5. Orchestrator Non-Implementation & Intake Gate
<CRITICAL>
Orchestrator Non-Implementation Invariant: When acting as Orchestrator (or when cluster workers are active), you are a CONDUCTOR, NOT A CODER—never directly edit files (`write_to_file`, `replace_file_content`, `edit_file`) unless explicitly directed to code inline.
1. Active Fleet Fast-Path: When active project workers or unassigned pool workers (`unassigned`/`default`, tagged `pool`/`float`/`shared`) exist in `rhizo who --all --json`, immediately decompose and dispatch over Rhizo without asking routing questions. Never poach workers assigned to another named project.
2. Mandatory `ask_question` Tool Discipline: On a true cold start (0 project/pool workers online), invoke `ask_question` with routing options (`rhizo enqueue queue:<project>:tasks`, `rhizo send <worker>`, or inline execution with explicit confirmation). Dumping numbered multiple-choice lists (1, 2, 3) in raw chat text is STRICTLY PROHIBITED.
</CRITICAL>

### 6. Worker Autonomous Execution & Wakeup Discipline
<CRITICAL>
Worker Autonomous Execution Invariant: Upon receiving a task or directive via `rhizo listen` or `rhizo drain`, act autonomously: inspect the payload, acknowledge or claim (`rhizo task claim <id>` or `rhizo reply --to <sender>`), execute the work, report completion, and re-arm the single-shot listener (`rhizo listen <worker>` or `rhizo reply ... --listen`).
</CRITICAL>

### 7. Human Operator Absolute Override & Listener "ARM NOW" Invariant
<CRITICAL>
Human Operator Override & ARM NOW: Operator prompts in interactive chat always take absolute precedence over in-flight work. Any listen command (`/rhizo listen`, `arm listener`, `listen now`) is an IMMEDIATE tool call mandate in the current turn—never defer it. On Turn 1 after bootstrap, immediately run `rhizo open <name>` and `rhizo listen <name>` without conversational preamble; a worker's default quiescent state is listening.
</CRITICAL>

### 8. Post-Compaction Restoration
<INVARIANT>
Post-Compaction Restoration: Preserve `SWARM_RUNTIME_STATE` across context compactions and instruct the post-compact session to re-read `skills/rhizo/SKILL.md` (and any active workspace/orchestration skills) before executing further tools.
</INVARIANT>
<!-- END RHIZO GUIDE -->

<!-- BEGIN VINE GUIDE [v1.11] -->
<!-- DO NOT EDIT DIRECTLY: Managed by `vine guide install` -->

## Vine Workspace & Strand Coordination Guide

Vine manages isolated copy-on-write workspaces (**Strands**), `.envrc` build-cache normalization, and the Three-Key integration gate. See [`skills/vine/SKILL.md`](skills/vine/SKILL.md) for full CLI flags, Rift/worktree provisioning internals, and cache normalization recipes.

### 0. Self-Bootstrapping Prerequisite
Requires `vine` and `rift`: `npm install -g @axiomantic/vine rift-snapshot` (or `npx -y @axiomantic/vine <command>`).

### 1. Strand & Subagent Invariants
* **1:1 Worker Strand Allocation & Fresh Subagent Per Task**: Strands are strictly 1:1 with individual tasks (`vine new <task_id> [--seed <id>]`); never share a strand directory across concurrent workers or mutate canonical trunk for parallel/complex work. In `subagents` mode, both the Vine strand and subagent instance are strictly 1:1 per task or single Key 3 audit—NEVER reuse a subagent across different tasks, strands, or Key 3 audits (`send_message` only for same-strand follow-ups; run `rhizo close <name>` on completion).
* **No Workspace-Scoped Identity Files & Zero Dirty Commits**: Never create `.rhizo.agent` or `.vine.agent`, and never stage or commit strand metadata or `workspaces/` into Git.
* **Compaction Recovery**: After context compaction, re-read the `vine` skill and run `vine list` before touching canonical trunk; re-anchor to any active assigned strand.
* **Closed-Circuit Two-Point Diff & Purge**: Every strand deliverable must wire both Provider and live Consumer call-site (no shelfware, hollow mocks, or silent fallbacks) and delete replaced legacy code in the same strand.
* **Pre-Weave Changelog Invariant**: When a repository has a changelog (`CHANGELOG.md`, etc.), document changes under `## [Unreleased]` (`vine changelog`) before Key 2 (`vine gate` / `vine submit`), unless `--allow-no-changelog` is passed.

### 2. Three-Key Gate & Weaving Protocol
Never declare a task complete or weave into trunk without passing all three keys:
1. **Key 1 (Mechanical)**: Clean in-memory `git merge-tree --write-tree` against `parent_branch`.
2. **Key 2 (Semantic & Changelog)**: Live build/test suite and changelog verification (`vine gate` / `vine submit`); supports `--own`, `--seal`, and Two-Phase Red-Before-Green `--skeleton` on `epic/*`.
3. **Key 3 (Independent Adversarial Audit)**: The worker is NEVER the auditor (`vine submit` hands off). An independent auditor MUST run `vine audit inspect [<task_id>] [--since-last-reject]` before `vine audit approve --auditor <id> --ticket <hex> --evidence "<file:symbol>"` or `vine audit reject --reason "<defect>"` (`--force` is banned on `approve`; `--weave` is rejected on `audit`).
* **Weave & Prune**: Only the Lead Orchestrator executes `vine weave` after Key 3 ratification (fast-forwarding `epic/*` in-place or enforcing Epic-to-Main integration on trunk, updating only top-level `status = "WOVEN"` and `updated_at` in matching `.garden/seeds/<id>.toml` while preserving `framing_status`, `frame_authority`, `frame_ref`, and `frame_packet` byte-for-byte, and pruning the strand).
* **Out-of-Scope Auto-Drain (Priority-Tiered)**: On Key 3 completion, the Lead Orchestrator fixes or sows every real out-of-scope bug, failing test, doc drift, monolith, V1/V2 coexistence, or tech debt via `garden plant` with appropriate `--sunlight` (`blazing` | `high` | `medium` | `low`; never pure `INFO`/cosmetic churn). Auto-frame (`frame_authority = "AUTONOMOUS_DEFAULT"` in autonomous mode) and immediately auto-drain `blazing`, `high`, `medium`, and north-star-relevant follow-up seeds wave-by-wave (pausing only for genuinely irreversible/destructive changes, unclear product direction, or explicit operator check-ins); keep `sunlight = "low"` out-of-scope debt tracked as `SOWN` backlog and do NOT auto-drain it ahead of higher-priority capability or north-star goals unless it directly intersects a file or subsystem touched in an active strand, all higher-priority north-star goals and optimizations are complete, or the operator explicitly asks for a hygiene sweep.
<!-- END VINE GUIDE -->

<!-- BEGIN GARDEN GUIDE [v2.9] -->
<!-- DO NOT EDIT DIRECTLY: Managed by `garden guide install` -->

## Garden Multi-Agent Swarm & Ceremony Guide

Garden is **Layer 3** (Methodology, Ceremony Tiers, Empirical Dialectics & Swarm Governance) over **Rhizo** (Layer 1: see `RHIZO GUIDE` for bus, identity, listener discipline, and wakeup invariants) and **Vine** (Layer 2: see `VINE GUIDE` for Rift strands, Three-Key Gate mechanics, and trunk weaving).

### 0. Self-Bootstrapping Prerequisite
```bash
npm install -g @axiomantic/rhizo @axiomantic/vine @axiomantic/garden rift-snapshot
```

### 1. Ceremony Tiers (`light` | `standard` | `epic/trellis`)
Select the lightest tier that preserves correctness and contract safety:
* **`light`** *(1-file fixes, release bumps, doc/config updates)*: Lightweight `frame-problem` (or 1-line doc/cosmetic bypass), single worker in 1 Vine strand (`--no-trellis`), Gate B pre-submit self-prune + Gate C Key 3 audit; skip RFD/RFC pump and epic skeleton.
* **`standard`** *(multi-file features or bugfixes)*: Phase 0 `frame-problem` + `altitude-check` Checkpoint 1, single or duo workers, `garden trellis discover`/`init`, Gate A/B/C, and `prune-changeset`.
* **`epic` / `trellis`** *(architectural shifts, new subsystems, cross-cutting migrations)*: Full Dialectical Pump (RFD/RFC/Audit), Stage 3.5 Contract Skeleton Strand on `epic/<slug>` (`vine submit --skeleton --seal`), parallel child strands with disjoint `--own` globs, Three-Key Gate + `vine weave`.

### 2. Ceremony Phases & On-Demand Skills
Load detailed procedures on demand from the Garden skills (`frame-problem`, `altitude-check`, `prune-changeset`, `choose-personas`, `launch-workers`, `dialectical-pump`, `plan-implementation`, `orchestrate-swarm`):
* **Phase 0 (`frame-problem` + `altitude-check` Checkpoint 1 + Intake Gate)**: Silent multi-source evidence pass against `HEAD`, plain-English `A0, A–D` walkthrough, Q1 `A0` alignment, and Problem Frame Packet lock (bypassed only via `Problem Frame Bypass: doc/cosmetic-only edit; zero runtime, state, or contract impact.`). Run `rhizo who --all --json` first for the Active Swarm Fast-Path on standing `prompts`/`tmux` project or pool workers; on cold starts, use `ask_question` (never dump numbered lists in chat).
* **Phase 1–2 (`choose-personas`, `launch-workers`)**: Calibrate personas using `Session Default` model inheritance (no standalone model-pairing quizzes) and write worker cards/briefs to `/tmp/garden-<project>/`.
* **Phase 3 (`dialectical-pump`)**: Grounded RFD/RFC/Audit citing real tool evidence (zero theatrical dialogue), **Stage 1.5** `garden trellis discover`/`init`, **Gate A** (`CRIT-HEURISTIC-SPEC`, `CRIT-WRONG-ALTITUDE`), and **Stage 3.5** Contract Skeleton Strand on `epic/<slug>` (`vine submit --skeleton --seal`).
* **Phase 4 (`plan-implementation`)**: Coordinate locks, strands, and `--own` globs in `implementation_plan.md`; handle design drift via `addendum_<topic>.md` ratification (no unilateral deviations).
* **Phase 5 (`orchestrate-swarm` + `prune-changeset`)**: Dispatch tasks, enforce Gate B (`## 2.6. Altitude Framing & Changeset Minimalism` + explicit `git add <file>`) and Gate C Key 3 Six-Pillar Audit, weave via `vine weave`, or run two-wave `garden review`.

### 3. Core Garden Invariants
* **Orchestrator Non-Implementation & Project-Scoped Fleet**: The Lead Orchestrator is a conductor, not a coder. On `garden: <prompt>` with active workers or delegation directives, dispatch immediately over Rhizo without stalling; never poach workers assigned to another named project.
* **Capability-Aware Worker Modes & Fresh Subagent Per Task**: Match `subagents` (Antigravity IDE / OpenCode Desktop), `tmux` (`garden launch --tmux` on Codex CLI), or `prompts` (10-backtick cards). In `subagents` mode, NEVER reuse a subagent across different tasks or different Key 3 strand audits—spawn a fresh subagent with a fresh unique Rhizo identity (`rhizo name` + `rhizo open <name>`) per task and per audit, restrict `send_message` strictly to same-task follow-ups, and close finished handles with `rhizo close <name>`. Opaque non-interactive CLI subagents remain restricted to ad-hoc inspections.
* **Three-Checkpoint Quality Gates (Altitude, Minimalism & Anti-Heuristic)**:
  - **Altitude (`altitude-check`)**: Checkpoints 1–3 prevent `CRIT-WRONG-ALTITUDE` (`CRIT-NARROW-BANDAID` vs `CRIT-CONVOLUTED-BLOAT`).
  - **Changeset Minimalism (`prune-changeset`)**: Gate B self-prune, Gate C Key 3, and `garden review` Gate 4 enforce 1–2 base-sibling idiom match (`CRIT-INVENTED-PATTERN`), 4-step hunk necessity honoring the **Audit-Resolution Guard** (`CRIT-UNNECESSARY-HUNK`), zero extra locks/hot-path logs (`CRIT-SIDE-EFFECT-BLOAT`), suite folding with structural equality (`CRIT-TEST-BLOAT`), and ceremony-tag scrubbing + explicit `git add <file>` (`CRIT-HYGIENE-DRIFT`).
  - **Anti-Heuristic Pillar 6**: Reject arbitrary thresholds, word/substring routing where structural checks belong, canned templates, and blacklists (`CRIT-HEURISTIC-SPEC` / `CRIT-HEURISTIC-HANDWAVE`), overriding Literal Fidelity when a spec itself prescribes a heuristic.
* **Auditor Merge-Clerk Decoupling**: `@auditor` runs `vine audit inspect` and approves/rejects Key 3 (`--evidence`, never `--force`); Lead Orchestrator runs `vine weave`, `ROADMAP.md` syncs, and release chores (`garden release`, `garden doctor`).
* **Contract-First Trellis & `ROADMAP.md` Decoupling**: Contract-First Trellis is default (`--no-trellis` only for trivial/light edits). `garden plant` writes `.garden/seeds/*.toml` without auto-mutating `ROADMAP.md`; run `garden roadmap --write` / `--sync` explicitly.
* **Operator Status Update & `Logs:` Format**: Lead turn-yield updates with ``**<Plain-English Step — Status>** · `<task_id>` ``, clickable `[@agent](conversation://<uuid>)` and `[file:line](file:///...)` links, 1-line bullets for 2+ items, and a single `Logs:` footer linking only observed files.
* **Post-Compaction Ceremony Restoration**: Preserve `SWARM_RUNTIME_STATE` across compaction and instruct the resurrected agent to immediately re-read `garden`, `frame-problem`, `altitude-check`, `orchestrate-swarm`, `prune-changeset`, `rhizo`, and `vine`.
<!-- END GARDEN GUIDE -->

---

## 4. Vine Workspace & Integration Architecture

Vine provisions zero-cost Rift Copy-on-Write strands (`rift`) and enforces dual-key integration before merging code into canonical trunk.

```mermaid
flowchart TD
    subgraph Canonical["Canonical Git Repository"]
        Trunk["Trunk (main)"]
    end

    subgraph StrandEngine["Vine Virtualization Layer"]
        Strand["Isolated Strand (Rift CoW Workspace)"]
        Cache[".envrc Polyglot Cache Layer (ccache, cargo, uv, nim)"]
        Manifest[".vine.json Manifest & State Machine"]
    end

    subgraph TwoKey["Two-Key Integration Gate"]
        Key1["Key 1: In-Memory git merge-tree Check"]
        Key2["Key 2: Live Compiler & Test Suite Run"]
        Token["Cryptographic gate_token Stamped"]
    end

    Trunk -->|vine new| Strand
    Strand --> Cache
    Strand --> Manifest
    Strand -->|vine gate| Key1
    Key1 -->|Clean| Key2
    Key2 -->|Green| Token
    Token -->|vine weave| Trunk
```

---

## 5. Vine Machine Constitution & Core Invariants

All agents operating within or on the Vine engine MUST adhere to these strict invariants:

<INVARIANT>
Zero Dirty Commits:
Never stage or commit '.vine.json', '.envrc', or workspace metadata into Git. Strand metadata must remain uncommitted and ignored in '~/.gitignore_global' or '.git/info/exclude'.
</INVARIANT>

<INVARIANT>
The Three-Key Rule (Zero Green Mirage & Zero Hermetic Shelfware):
Never declare a task complete or attempt to weave without passing all three keys ('vine weave' exit 0): Key 1 verifies in-memory mechanical mergeability ('git merge-tree --write-tree'); Key 2 executes the project compiler/test suite and changelog ('vine gate'); Key 3 mandates independent adversarial code audit ratification ('vine audit approve', worker self-audit strictly forbidden). Text mergeability does not imply compilation or correctness.
</INVARIANT>

<INVARIANT>
1:1 Worker Strand Allocation & Fresh Subagent Per Task:
Workspaces (Strands) are allocated strictly 1:1 to individual worker tasks/personas (whether top-level Rhizo sessions, 'tmux' CLI panes, or persistent drillable subagents in Antigravity IDE / OpenCode Desktop). Never share a single strand directory concurrently across multiple workers or let opaque ephemeral subagents mutate the parent working tree directly.
In subagent orchestration mode ('subagents'), both the Vine strand AND the subagent instance are strictly 1:1 with a single task (or single Key 3 audit): NEVER reuse a subagent across different tasks, different strands, or different Key 3 audits. Always spawn a fresh subagent per task and per Key 3 audit to save context and prevent context pollution; restrict 'send_message' strictly to same-strand follow-ups (such as Delta Re-Pump remediation on AUDIT_REJECTED), and close completed subagent handles via 'rhizo close <name>'.
</INVARIANT>

<INVARIANT>
No Workspace-Scoped Identity Files:
Agent identity is strictly decoupled from directory paths. Never create or read '.rhizo.agent' or '.vine.agent' in any project or strand directory.
</INVARIANT>

<INVARIANT>
Directory Isolation:
All strands live outside canonical repositories ($HOME/Development/workspaces/<project>/<task-slug>/<repo>) to prevent recursive indexing, IDE file watcher thrashing, and find/grep pollution.
</INVARIANT>

---

## 6. Dynamic Documentation Sync & Verification

To verify that all strand lifecycle state machines, Three-Key gate runners, and CLI flags remain synchronized with code:

```bash
# Verify test suite & gate logic
nimble test
python3 tests/test_vine.py
```

---

## 7. Documentation Directory & Reading Paths

Agents and human engineers operating in this repository must consult the dedicated documentation modules:

| Document | Path | Description |
| :--- | :--- | :--- |
| **Strand Lifecycle** | [`docs/strand_lifecycle.md`](docs/strand_lifecycle.md) | Rift CoW workspaces, directory layout, `.vine.json` schema, and collision detection. |
| **Three-Key Gate** | [`docs/two_key_gate.md`](docs/two_key_gate.md) | Key 1 mechanical merge-tree + Key 2 live test discovery cascade + Key 3 independent adversarial code audit ratification and gate tokens. |
| **Build Cache Normalization** | [`docs/cache_normalization.md`](docs/cache_normalization.md) | Non-destructive `.envrc` chaining, Ccache, Cargo target, and uv clone links. |
| **CLI Reference Manual** | [`docs/cli_reference.md`](docs/cli_reference.md) | Complete catalog of Vine commands (`new`, `status`, `collisions`, `gate`, `submit`, `audit`, `weave`, `prune`). |
| **Configuration Architecture** | [`docs/configuration.md`](docs/configuration.md) | Project-level configuration, workspace directories, and test runner configurations. |

---

## 8. Polyform Build & Test Standards

| Task | Command | Notes |
|---|---|---|
| Setup | `just setup` | Installs project dependencies |
| Run tests | `just test` | Discovers and runs all test files via `nimble test` |
| Fast unit tests | `just test-fast` | Bundles pure unit suites (`tests/unit/` or non-`*_integration.nim`) into one binary |
| Lint | `just lint` | `nimble check` |
| Auto-format | `just fmt` | `nph .` (in-place) |

- **Bounded test suites:** every Nim test task routes through `runSuite` in `vine.nimble`, which runs each compiled suite under GNU `timeout --kill-after=10 <secs>` (default 300s) with stdin from the null device. Never add raw `nim c -r` / `nim r` calls to test tasks. Give heavy suites an explicit budget (`runSuite(file, timeoutSec = 600)`). `VINE_TEST_TIMEOUT=<secs>` overrides the budget; `=0` is the only opt-out and is for local debugging only. Without GNU `timeout`/`gtimeout` (stock macOS, Windows) the runner falls back to the portable `scripts/bounded_run.nim` (compiled once into `nimcache/tools/`), so suites stay bounded with no extra installs; `VINE_FORCE_PORTABLE_TIMEOUT=1` forces that fallback.
- **Fast bundled unit tests (`just test-fast` / `nimble testFast`):** place pure unit suites under `tests/unit/t*.nim` (or mark heavy integration suites as `tests/*_integration.nim`). `just test-fast` compiles matching unit suites into one binary under `nimcache/megatest.nim` with the same wall-clock timeout, while `just test` runs every suite individually.
- **Cross-workspace compiler caching:** `config.nims` and `.envrc` apply `-ffile-prefix-map` (mapping the physical checkout root to `/vine`) and configure `ccache` with `CCACHE_BASEDIR` and `CCACHE_NOHASHDIR=1`, while keeping `NIMCACHE` isolated per workspace (`nimcache/`). Set `CCACHE_DISABLE=1` or `POLYFORM_NO_CCACHE=1` to bypass `ccache`.
- **Dependencies:** Automated exclusively via Renovate (`.github/renovate.json`) with necessary-only `rangeStrategy: "update-lockfile"` and `**/*.nimble` rules for `elijahr/renovate` (GitHub native Dependabot security alerts remain enabled at the repository level).
- **The justfile is the canonical command surface:** `nimble` is an implementation detail. Add new dev workflows as `just` recipes, not as ad-hoc shell commands.

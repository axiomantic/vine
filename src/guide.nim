# /Users/eek/Development/vine/src/guide.nim
# Manages installable/uninstallable demarcated documentation blocks in AGENTS.md
# for the Vine workspace virtualization and strand weaving engine.

import std/[os, strutils]

const
  GuideVersion* = "v1.11"
  BeginMarker* = "<!-- BEGIN VINE GUIDE [" & GuideVersion & "] -->"
  EndMarker* = "<!-- END VINE GUIDE -->"
  MarkerPrefix* = "<!-- BEGIN VINE GUIDE"

const CanonicalGuideContent* = """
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
<!-- END VINE GUIDE -->"""

type GuideStatus* = enum
  gsNotFound,
  gsInstalled,
  gsMalformed,
  gsFileMissing

proc checkGuide*(targetPath: string): GuideStatus =
  if not fileExists(targetPath):
    return gsFileMissing

  let content = readFile(targetPath)
  let hasBegin = content.contains(MarkerPrefix)
  let hasEnd = content.contains(EndMarker)

  if hasBegin and hasEnd:
    return gsInstalled
  elif hasBegin xor hasEnd:
    return gsMalformed
  else:
    return gsNotFound

proc installGuide*(targetPath: string): tuple[success: bool, message: string] =
  let status = checkGuide(targetPath)

  if status == gsMalformed:
    return (false, "Error: Malformed markers detected in " & targetPath & " (one marker found without matching pair). Aborting to prevent data loss.")

  let pid = getCurrentProcessId()
  let tmpPath = targetPath & ".tmp." & $pid

  try:
    if status == gsFileMissing:
      createDir(targetPath.splitPath.head)
      let initialContent = "# AGENTS.md — Vine Workspace & Strand Guide\n\n" & CanonicalGuideContent & "\n"
      writeFile(tmpPath, initialContent)
      moveFile(tmpPath, targetPath)
      return (true, "Created " & targetPath & " and installed Vine Guide [" & GuideVersion & "].")

    let content = readFile(targetPath)

    if status == gsInstalled:
      # In-place update between markers
      let lines = content.splitLines()
      var newLines: seq[string] = @[]
      var inBlock = false
      var replaced = false

      for line in lines:
        if line.contains(MarkerPrefix):
          inBlock = true
          if not replaced:
            newLines.add(CanonicalGuideContent)
            replaced = true
          continue
        elif inBlock and line.contains(EndMarker):
          inBlock = false
          continue

        if not inBlock:
          newLines.add(line)

      writeFile(tmpPath, newLines.join("\n") & "\n")
      moveFile(tmpPath, targetPath)
      return (true, "Updated Vine Guide to [" & GuideVersion & "] in " & targetPath & ".")

    else: # gsNotFound
      var updated = content.strip(trailing = true)
      if updated.len > 0:
        updated.add("\n\n")
      updated.add(CanonicalGuideContent & "\n")

      writeFile(tmpPath, updated)
      moveFile(tmpPath, targetPath)
      return (true, "Appended Vine Guide [" & GuideVersion & "] to " & targetPath & ".")

  except Exception as e:
    if fileExists(tmpPath):
      try: removeFile(tmpPath)
      except CatchableError: discard
    return (false, "Error installing guide: " & e.msg)

proc uninstallGuide*(targetPath: string): tuple[success: bool, message: string] =
  let status = checkGuide(targetPath)

  if status == gsFileMissing:
    return (false, "Error: Target file " & targetPath & " does not exist.")

  if status == gsMalformed:
    return (false, "Error: Malformed markers detected in " & targetPath & " (one marker found without matching pair). Aborting to prevent data loss.")

  if status == gsNotFound:
    return (true, "Notice: Vine Guide not found in " & targetPath & ". Nothing to uninstall.")

  let pid = getCurrentProcessId()
  let tmpPath = targetPath & ".tmp." & $pid

  try:
    let content = readFile(targetPath)
    let lines = content.splitLines()
    var newLines: seq[string] = @[]
    var inBlock = false

    for line in lines:
      if line.contains(MarkerPrefix):
        inBlock = true
        continue
      elif inBlock and line.contains(EndMarker):
        inBlock = false
        continue

      if not inBlock:
        newLines.add(line)

    var resultText = newLines.join("\n").strip(trailing = true)
    if resultText.len > 0:
      resultText.add("\n")

    writeFile(tmpPath, resultText)
    moveFile(tmpPath, targetPath)
    return (true, "Successfully uninstalled Vine Guide from " & targetPath & ".")

  except Exception as e:
    if fileExists(tmpPath):
      try: removeFile(tmpPath)
      except CatchableError: discard
    return (false, "Error uninstalling guide: " & e.msg)

# braid/tests/test_braid_tripwire.nim
# Native Nim integration tests for Braid with Tripwire Git passthrough & timeline spying.

import tripwire
import tripwire/plugins/osproc as nfos
import std/[os, osproc, strutils, json, tables, unittest]
import strand, gate, weave, guide, config, crypto, redis_client
import ./test_helpers

var testRepoCounter = 0
let initialWorkingDir = getCurrentDir()

proc createTestGitRepo(prefix: string): string =
  try: setCurrentDir(initialWorkingDir)
  except CatchableError: discard
  inc testRepoCounter
  let repo = getTempDir() / (prefix & "_" & $getCurrentProcessId() & "_" & $testRepoCounter)
  removeDir(repo)
  createDir(repo)
  {.noRewrite.}:
    discard execCmdEx("git init -b main -q " & quoteShell(repo))
    discard execCmdEx("git -C " & quoteShell(repo) & " config user.email agent@braid.mesh")
    discard execCmdEx("git -C " & quoteShell(repo) & " config user.name \"Braid Agent\"")
    writeFile(repo / "README.md", "# Test Repo\n")
    discard execCmdEx("git -C " & quoteShell(repo) & " add README.md")
    discard execCmdEx("git -C " & quoteShell(repo) & " commit -q -m \"Initial commit\"")
  return repo

suite "Vine Native Tripwire Git Passthrough Suite":
  let origVinePrefix = getEnv("VINE_REDIS_PREFIX")
  let origRhizoPrefix = getEnv("RHIZO_REDIS_PREFIX")
  let suitePrefix = "test_vine_tw_" & $getCurrentProcessId() & ":"

  setup:
    putEnv("VINE_REDIS_PREFIX", suitePrefix)
    putEnv("RHIZO_REDIS_PREFIX", suitePrefix)

  teardown:
    try: setCurrentDir(initialWorkingDir)
    except CatchableError: discard
    if isRedisAvailable():
      let keysNode = executeRawRedis(["KEYS", suitePrefix & "*"])
      if keysNode != nil and keysNode.kind == JArray and keysNode.len > 0:
        var delArgs = @["DEL"]
        for k in keysNode:
          if k.kind == JString: delArgs.add(k.getStr())
        if delArgs.len > 1: discard executeRawRedis(delArgs)
    if origVinePrefix.len > 0: putEnv("VINE_REDIS_PREFIX", origVinePrefix) else: delEnv("VINE_REDIS_PREFIX")
    if origRhizoPrefix.len > 0: putEnv("RHIZO_REDIS_PREFIX", origRhizoPrefix) else: delEnv("RHIZO_REDIS_PREFIX")

  test "Two-Key Gate executes real git merge-tree with Tripwire spy verification":
    sandbox:
      # Allow Git commands to passthrough to real Git binary
      allow(nfos.osprocPluginInstance)

      let repo = createTestGitRepo("braid_tw_gate")
      defer:
        try: setCurrentDir(initialWorkingDir)
        except CatchableError: discard
        removeDir(repo)

      # 1. Create a strand
      let (sRes, sCode) = doStrandNew(
        taskId = "task-tw-1",
        repoDirParam = repo,
        branchParam = "strand/task-tw-1",
        forceWorktree = true
      )
      check sCode == 0
      let strandPath = sRes["strand_path"].getStr()
      defer:
        discard execCmdEx("git -C " & quoteShell(repo) & " worktree remove --force " & quoteShell(strandPath))
        discard execCmdEx("git -C " & quoteShell(repo) & " worktree prune")
        removeDir(strandPath.parentDir())

      # 2. Commit a feature file inside the strand
      writeFile(strandPath / "feature.txt", "Tripwire verified feature\n")
      discard execCmdEx("git -C " & quoteShell(strandPath) & " add feature.txt")
      discard execCmdEx("git -C " & quoteShell(strandPath) & " commit -q -m \"feat: feature 1\"")

      # 3. Run the Two-Key Gate
      let (gRes, gCode) = doBraidGate(
        branchParam = "strand/task-tw-1",
        baseRefParam = "main",
        strandDirParam = strandPath,
        allowNoTests = true
      )
      check gCode == 0
      check gRes["clean"].getBool() == true
      check gRes["key1_mechanical"].getStr() == "PASS"
      check gRes.hasKey("gate_token")

      # 4. TRIPWIRE SPY: Verify Git merge-tree was executed with exact flags
      let entries = currentVerifier().timeline.entries
      check entries.len > 0
      var foundMergeTree = false
      for e in entries:
        if e.procName == "execCmdEx" and tables.hasKey(e.args, ".fp") and e.args[".fp"].contains("merge-tree --write-tree"):
          foundMergeTree = true
      check foundMergeTree

  test "Diverged canonical trunk triggers sync and passes Two-Key gate":
    sandbox:
      allow(nfos.osprocPluginInstance)

      let repo = createTestGitRepo("braid_tw_sync")
      defer:
        try: setCurrentDir(initialWorkingDir)
        except CatchableError: discard
        removeDir(repo)

      # 1. Create a strand at C0
      let (sRes, sCode) = doStrandNew(
        taskId = "task-tw-sync",
        repoDirParam = repo,
        branchParam = "strand/task-tw-sync",
        forceWorktree = true
      )
      check sCode == 0
      let strandPath = sRes["strand_path"].getStr()
      defer:
        discard execCmdEx("git -C " & quoteShell(repo) & " worktree remove --force " & quoteShell(strandPath))
        discard execCmdEx("git -C " & quoteShell(repo) & " worktree prune")
        removeDir(strandPath.parentDir())

      # 2. Strand commits feature
      writeFile(strandPath / "feature.txt", "Parallel strand feature\n")
      discard execCmdEx("git -C " & quoteShell(strandPath) & " add feature.txt")
      discard execCmdEx("git -C " & quoteShell(strandPath) & " commit -q -m \"feat: parallel strand\"")

      # 3. Canonical trunk advances independently
      writeFile(repo / "trunk.txt", "Independent trunk update\n")
      discard execCmdEx("git -C " & quoteShell(repo) & " add trunk.txt")
      discard execCmdEx("git -C " & quoteShell(repo) & " commit -q -m \"chore: trunk update\"")

      # 4. Weave without sync fails fast
      let (wFailRes, wFailCode) = doBraidWeave(
        branchParam = "strand/task-tw-sync",
        baseRefParam = "main",
        strandDirParam = strandPath,
        allowNoTests = true,
        allowUnaudited = true
      )
      check wFailCode == ExitGateBaseDiverged
      check wFailRes["status"].getStr() == "base_diverged"
      check wFailRes["commits_behind"].getInt() == 1
      check wFailRes["base_branch"].getStr() == "main"

      # 5. Run braid sync to incorporate trunk
      let (syncRes, syncCode) = doStrandSync(
        strandDirParam = strandPath,
        baseRefParam = "main"
      )
      check syncCode == 0
      check syncRes["status"].getStr() == "synced"
      check fileExists(strandPath / "trunk.txt")

      # 6. Weave succeeds with fast-forward
      let (wRes, wCode) = doBraidWeave(
        branchParam = "strand/task-tw-sync",
        baseRefParam = "main",
        strandDirParam = strandPath,
        allowNoTests = true,
        allowUnaudited = true
      )
      check wCode == 0
      check wRes["status"].getStr() == "woven"
      check fileExists(repo / "feature.txt")
      check fileExists(repo / "trunk.txt")

  test "Key 1 Mechanical Conflict Negative Control blocks weave and identifies conflicts":
    sandbox:
      allow(nfos.osprocPluginInstance)

      let repo = createTestGitRepo("braid_tw_conflict")
      defer:
        try: setCurrentDir(initialWorkingDir)
        except CatchableError: discard
        removeDir(repo)

      # Create a file in main
      writeFile(repo / "common.txt", "Initial line 1\nInitial line 2\n")
      discard execCmdEx("git -C " & quoteShell(repo) & " add common.txt")
      discard execCmdEx("git -C " & quoteShell(repo) & " commit -q -m \"Add common.txt\"")

      # Create strand
      let (sRes, sCode) = doStrandNew(
        taskId = "task-tw-conflict",
        repoDirParam = repo,
        branchParam = "strand/task-tw-conflict",
        forceWorktree = true
      )
      check sCode == 0
      let strandPath = sRes["strand_path"].getStr()
      defer:
        discard execCmdEx("git -C " & quoteShell(repo) & " worktree remove --force " & quoteShell(strandPath))
        discard execCmdEx("git -C " & quoteShell(repo) & " worktree prune")
        removeDir(strandPath.parentDir())

      # Edit common.txt in strand
      writeFile(strandPath / "common.txt", "Strand changed line 1\nInitial line 2\n")
      discard execCmdEx("git -C " & quoteShell(strandPath) & " add common.txt")
      discard execCmdEx("git -C " & quoteShell(strandPath) & " commit -q -m \"strand: modify line 1\"")

      # Edit common.txt differently in trunk
      writeFile(repo / "common.txt", "Trunk changed line 1 differently\nInitial line 2\n")
      discard execCmdEx("git -C " & quoteShell(repo) & " add common.txt")
      discard execCmdEx("git -C " & quoteShell(repo) & " commit -q -m \"trunk: modify line 1 differently\"")

      # Run Gate: Key 1 MUST fail
      let (gRes, gCode) = doBraidGate(
        branchParam = "strand/task-tw-conflict",
        baseRefParam = "main",
        strandDirParam = strandPath
      )
      check gCode == 1
      check gRes["clean"].getBool() == false
      check gRes["key1_mechanical"].getStr() == "FAIL"
      check gRes["status"].getStr() == "conflict"
      check gRes.hasKey("conflicts")
      check gRes["conflicts"].len > 0

      # Attempting weave MUST fail fast
      let (wRes, wCode) = doBraidWeave(
        branchParam = "strand/task-tw-conflict",
        baseRefParam = "main",
        strandDirParam = strandPath
      )
      check wCode != 0
      check wRes["status"].getStr() == "weave_rejected"

      # TRIPWIRE SPY: Verify merge-tree was executed and recorded on timeline
      let entries = currentVerifier().timeline.entries
      var foundConflictMergeTree = false
      for e in entries:
        if e.procName == "execCmdEx" and tables.hasKey(e.args, ".fp") and e.args[".fp"].contains("merge-tree --write-tree"):
          foundConflictMergeTree = true
      check foundConflictMergeTree

  test "Key 2 Semantic Compiler Failure Negative Control enforces Zero Green Mirage":
    sandbox:
      allow(nfos.osprocPluginInstance)

      let repo = createTestGitRepo("braid_tw_semantic")
      defer:
        try: setCurrentDir(initialWorkingDir)
        except CatchableError: discard
        removeDir(repo)

      # Write braid.toml with a test command that is guaranteed to fail
      when defined(windows):
        writeFile(repo / "vine.toml", "[verification]\ntest_command = \"cmd /c echo Compiler Error && exit /b 42\"\n")
      else:
        writeFile(repo / "vine.toml", "[verification]\ntest_command = \"sh -c 'echo Compiler Error && exit 42'\"\n")
      discard execCmdEx("git -C " & quoteShell(repo) & " add vine.toml")
      discard execCmdEx("git -C " & quoteShell(repo) & " commit -q -m \"Add failing test config\"")

      # Create strand
      let (sRes, sCode) = doStrandNew(
        taskId = "task-tw-semantic",
        repoDirParam = repo,
        branchParam = "strand/task-tw-semantic",
        forceWorktree = true
      )
      check sCode == 0
      let strandPath = sRes["strand_path"].getStr()
      defer:
        discard execCmdEx("git -C " & quoteShell(repo) & " worktree remove --force " & quoteShell(strandPath))
        discard execCmdEx("git -C " & quoteShell(repo) & " worktree prune")
        removeDir(strandPath.parentDir())

      # Commit a change in strand with NO text conflicts
      writeFile(strandPath / "code.txt", "Syntactically clean code\n")
      discard execCmdEx("git -C " & quoteShell(strandPath) & " add code.txt")
      discard execCmdEx("git -C " & quoteShell(strandPath) & " commit -q -m \"feat: clean code\"")

      # Run Gate: Key 1 must PASS, but Key 2 must FAIL!
      let (gRes, gCode) = doBraidGate(
        branchParam = "strand/task-tw-semantic",
        baseRefParam = "main",
        strandDirParam = strandPath
      )
      check gCode == 2
      check gRes["key1_mechanical"].getStr() == "PASS"
      check gRes["key2_semantic"].getStr() == "FAIL"
      check gRes["clean"].getBool() == false
      check gRes["status"].getStr() == "semantic_failure"
      check gRes["compiler_output"].getStr().contains("Compiler Error")

      # Weave MUST reject this green mirage!
      let (wRes, wCode) = doBraidWeave(
        branchParam = "strand/task-tw-semantic",
        baseRefParam = "main",
        strandDirParam = strandPath
      )
      check wCode != 0
      check wRes["status"].getStr() == "weave_rejected"

  test "Strand Prune cleans up expired strands and prunes git worktrees":
    sandbox:
      allow(nfos.osprocPluginInstance)

      let repo = createTestGitRepo("braid_tw_prune")
      defer:
        try: setCurrentDir(initialWorkingDir)
        except CatchableError: discard
        removeDir(repo)

      # 1. Create a strand
      let (sRes, sCode) = doStrandNew(
        taskId = "task-tw-prune",
        repoDirParam = repo,
        branchParam = "strand/task-tw-prune",
        forceWorktree = true
      )
      check sCode == 0
      let strandPath = sRes["strand_path"].getStr()
      check dirExists(strandPath)

      # 2. Verify git worktree list includes strand
      let (wtBefore, _) = execCmdEx("git -C " & quoteShell(repo) & " worktree list")
      check wtBefore.replace('\\', '/').contains("task-tw-prune")

      # 3. Run prune with maxAgeHours = 0.0 and dryRun = false
      let pruneRes = doStrandPrune(repoDirParam = repo, maxAgeHours = 0.0, dryRun = false)
      check pruneRes["pruned_count"].getInt() >= 1

      # 4. Verify strand directory is removed
      check not dirExists(strandPath)

      # 5. Verify git worktree list does not contain strandPath
      let (wtAfter, _) = execCmdEx("git -C " & quoteShell(repo) & " worktree list")
      check not wtAfter.replace('\\', '/').contains("task-tw-prune")

  test "Reconciled SKILL.md matches skills/vine/SKILL.md":
    let rootSkill = readFile(getCurrentDir() / "SKILL.md").replace("\r\n", "\n")
    let pkgSkill = readFile(getCurrentDir() / "skills" / "vine" / "SKILL.md").replace("\r\n", "\n")
    check rootSkill == pkgSkill
    check rootSkill.contains("Three-Key Gate")
    check rootSkill.contains("The Worker is NOT the Auditor")


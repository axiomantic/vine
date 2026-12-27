# tests/test_changelog_gate.nim
# Comprehensive unit & integration suite for the Pre-Weave Changelog Gate and 'vine changelog' command.

import std/[os, osproc, strutils, json, unittest, times, tables, options]
import tripwire
import tripwire/plugins/osproc as nfos
import gate, config, strand, weave, redis_client, crypto, process
import ./test_helpers

suite "Vine Pre-Weave Changelog Gate & 'vine changelog' Suite":

  test "hasUnreleasedSection detection":
    check hasUnreleasedSection("## [Unreleased]\n\n### Added\n- Something") == true
    check hasUnreleasedSection("## Unreleased\n\n### Added\n- Something") == true
    check hasUnreleasedSection("## [unreleased] - yyyy-mm-dd\n\n- Fix") == true
    check hasUnreleasedSection("# Changelog\n\n## [0.2.11] - 2026-10-17\n### Added") == false
    check hasUnreleasedSection("# Readme\nNo changelog here.") == false

  test "ensureUnreleasedSection creates section before first version":
    let before = "# Changelog\n\nAll notable changes...\n\n## [0.2.11] - 2026-10-17\n### Added\n- Feature A\n"
    let after = ensureUnreleasedSection(before)
    check hasUnreleasedSection(after)
    check after.contains("## [Unreleased]\n\n### Added\n\n## [0.2.11]")
    # Idempotent:
    let afterAgain = ensureUnreleasedSection(after)
    check afterAgain == after

  test "addChangelogEntry appends entries cleanly under specified sections":
    let initial = "# Changelog\n\n## [0.1.0] - 2026-10-01\n"
    let withFeature = addChangelogEntry(initial, "Added SSE streaming", "Added")
    check withFeature.contains("## [Unreleased]")
    check withFeature.contains("### Added\n- Added SSE streaming")

    let withFix = addChangelogEntry(withFeature, "Fixed socket hang", "Fixed")
    check withFix.contains("### Fixed\n- Fixed socket hang")

    let withSecondFeature = addChangelogEntry(withFix, "Added CLI flag --json", "Added")
    check withSecondFeature.contains("- Added SSE streaming\n- Added CLI flag --json")

  test "doChangelogOperation CLI lifecycle":
    let tmpDir = getTempDir() / ("vine_cl_test_" & $getCurrentProcessId())
    removeDir(tmpDir)
    createDir(tmpDir)
    defer: removeDir(tmpDir)

    # 1. No changelog -> creates CHANGELOG.md with entry
    let (msg1, code1) = doChangelogOperation(tmpDir, entry = "Initial capability", section = "Added")
    check code1 == 0
    check fileExists(tmpDir / "CHANGELOG.md")
    let c1 = readFile(tmpDir / "CHANGELOG.md")
    check c1.contains("## [Unreleased]")
    check c1.contains("- Initial capability")

    # 2. Ensure unreleased on existing
    let (msg2, code2) = doChangelogOperation(tmpDir, ensureUnreleased = true)
    check code2 == 0
    check msg2.contains("already exists")

    # 3. Add second entry
    let (msg3, code3) = doChangelogOperation(tmpDir, entry = "Fixed edge case", section = "Fixed")
    check code3 == 0
    let c3 = readFile(tmpDir / "CHANGELOG.md")
    check c3.contains("### Fixed\n- Fixed edge case")

  test "doBraidGate Changelog Gating Invariants":
    sandbox:
      allow(nfos.osprocPluginInstance)

      let origPrefixEnv = getEnv("VINE_REDIS_PREFIX")
      let origRhizoPrefixEnv = getEnv("RHIZO_REDIS_PREFIX")
      let testPrefix = "test_vine_cl_gate_" & $getCurrentProcessId() & ":"
      putEnv("VINE_REDIS_PREFIX", testPrefix)
      putEnv("RHIZO_REDIS_PREFIX", testPrefix)
      defer:
        if isRedisAvailable():
          let keysNode = executeRawRedis(["KEYS", testPrefix & "*"])
          if keysNode != nil and keysNode.kind == JArray and keysNode.len > 0:
            var delArgs = @["DEL"]
            for k in keysNode:
              if k.kind == JString: delArgs.add(k.getStr())
            if delArgs.len > 1: discard executeRawRedis(delArgs)
        if origPrefixEnv.len > 0: putEnv("VINE_REDIS_PREFIX", origPrefixEnv) else: delEnv("VINE_REDIS_PREFIX")
        if origRhizoPrefixEnv.len > 0: putEnv("RHIZO_REDIS_PREFIX", origRhizoPrefixEnv) else: delEnv("RHIZO_REDIS_PREFIX")

      let repo = getTempDir() / ("vine_gate_cl_repo_" & $getCurrentProcessId())
      removeDir(repo)
      createDir(repo)
      defer: removeDir(repo)

      discard execCmdEx("git init -b main -q " & quoteShell(repo))
      discard execCmdEx("git -C " & quoteShell(repo) & " config user.email agent@axiomantic.dev")
      discard execCmdEx("git -C " & quoteShell(repo) & " config user.name \"Axiomantic Agent\"")
      writeFile(repo / "README.md", "# Test Repo\n")
      createDir(repo / "src")
      writeFile(repo / "src" / "main.txt", "Original\n")
      discard execCmdEx("git -C " & quoteShell(repo) & " add README.md src/main.txt")
      discard execCmdEx("git -C " & quoteShell(repo) & " commit -q -m \"Initial commit\"")

      # Scenario A: Repo has NO changelog -> Gate passes (changelog_gate: SKIPPED)
      let (sResA, sCodeA) = doStrandNew("task-cl-a", repo, "strand/task-cl-a", forceWorktree = true)
      check sCodeA == 0
      let strandA = sResA["strand_path"].getStr()
      defer:
        discard execCmdEx("git -C " & quoteShell(repo) & " worktree remove --force " & quoteShell(strandA))
        discard execCmdEx("git -C " & quoteShell(repo) & " worktree prune")
        removeDir(strandA.parentDir())

      writeFile(strandA / "src" / "main.txt", "Updated main\n")
      discard execCmdEx("git -C " & quoteShell(strandA) & " add src/main.txt")
      discard execCmdEx("git -C " & quoteShell(strandA) & " commit -q -m \"feat: update main\"")

      let (gateResA, gateCodeA) = doBraidGate(
        branchParam = "strand/task-cl-a",
        baseRefParam = "main",
        strandDirParam = strandA,
        allowNoTests = true
      )
      check gateCodeA == 0
      check gateResA{"changelog_gate"}.getStr("").startsWith("SKIPPED (no changelog")

      # Now add CHANGELOG.md to main repo
      writeFile(repo / "CHANGELOG.md", "# Changelog\n\n## [0.1.0] - 2026-10-01\n### Added\n- Init\n")
      discard execCmdEx("git -C " & quoteShell(repo) & " add CHANGELOG.md")
      discard execCmdEx("git -C " & quoteShell(repo) & " commit -q -m \"docs: add changelog\"")

      # Scenario B: Repo HAS CHANGELOG.md, but strand does NOT modify it -> Gate FAILS (code 5)
      let (sResB, sCodeB) = doStrandNew("task-cl-b", repo, "strand/task-cl-b", forceWorktree = true)
      check sCodeB == 0
      let strandB = sResB["strand_path"].getStr()
      defer:
        discard execCmdEx("git -C " & quoteShell(repo) & " worktree remove --force " & quoteShell(strandB))
        discard execCmdEx("git -C " & quoteShell(repo) & " worktree prune")
        removeDir(strandB.parentDir())

      writeFile(strandB / "src" / "main.txt", "Feature without changelog\n")
      discard execCmdEx("git -C " & quoteShell(strandB) & " add src/main.txt")
      discard execCmdEx("git -C " & quoteShell(strandB) & " commit -q -m \"feat: main without changelog\"")

      let (gateResB, gateCodeB) = doBraidGate(
        branchParam = "strand/task-cl-b",
        baseRefParam = "main",
        strandDirParam = strandB,
        allowNoTests = true
      )
      check gateCodeB == ExitGateChangelogViolation
      check gateResB{"status"}.getStr("") == "changelog_violation"
      check gateResB{"changelog_gate"}.getStr("") == "FAIL"

      # Scenario C: Strand bypasses with allowNoChangelog -> Gate passes
      let (gateResC, gateCodeC) = doBraidGate(
        branchParam = "strand/task-cl-b",
        baseRefParam = "main",
        strandDirParam = strandB,
        allowNoTests = true,
        allowNoChangelog = true
      )
      check gateCodeC == 0
      check gateResC{"changelog_gate"}.getStr("") == "SKIPPED (allow-no-changelog)"

      # Scenario D: Strand updates CHANGELOG.md under ## [Unreleased] -> Gate PASSES
      discard doChangelogOperation(strandB, entry = "Feature with changelog", section = "Added")
      discard execCmdEx("git -C " & quoteShell(strandB) & " add CHANGELOG.md")
      discard execCmdEx("git -C " & quoteShell(strandB) & " commit -q -m \"docs: update changelog\"")

      let (gateResD, gateCodeD) = doBraidGate(
        branchParam = "strand/task-cl-b",
        baseRefParam = "main",
        strandDirParam = strandB,
        allowNoTests = true
      )
      check gateCodeD == 0
      check gateResD{"changelog_gate"}.getStr("") == "PASS"

  test "Epic Changelog Redis Queue, Key 2, --list, --assemble & Epic-to-Main Weave Gate":
    sandbox:
      allow(nfos.osprocPluginInstance)

      let origCwd = getCurrentDir()
      let origWsEnv = getEnv("VINE_WORKSPACES_DIR")
      let origPrefixEnv = getEnv("VINE_REDIS_PREFIX")
      let origRhizoPrefixEnv = getEnv("RHIZO_REDIS_PREFIX")

      let tmpRoot = getTempDir() / ("vine_epic_cl_test_" & $getCurrentProcessId() & "_" & $getTime().toUnix())
      let wsDir = tmpRoot / "workspaces"
      let repo = tmpRoot / "repos" / "epic-cl-proj"
      let testPrefix = "test_vine_cl_" & $getCurrentProcessId() & ":"
      removeDir(tmpRoot)
      createDir(wsDir)
      createDir(repo)
      putEnv("VINE_WORKSPACES_DIR", wsDir)
      putEnv("VINE_REDIS_PREFIX", testPrefix)
      putEnv("RHIZO_REDIS_PREFIX", testPrefix)
      gFallbackStrands.clear()
      gFallbackEpicSeals.clear()
      gFallbackEpicChangelogs.clear()

      defer:
        setCurrentDir(origCwd)
        if isRedisAvailable():
          let keysNode = executeRawRedis(["KEYS", testPrefix & "*"])
          if keysNode != nil and keysNode.kind == JArray and keysNode.len > 0:
            var delArgs = @["DEL"]
            for k in keysNode:
              if k.kind == JString: delArgs.add(k.getStr())
            if delArgs.len > 1: discard executeRawRedis(delArgs)
        gFallbackStrands.clear()
        gFallbackEpicSeals.clear()
        gFallbackEpicChangelogs.clear()
        if origWsEnv.len > 0: putEnv("VINE_WORKSPACES_DIR", origWsEnv) else: delEnv("VINE_WORKSPACES_DIR")
        if origPrefixEnv.len > 0: putEnv("VINE_REDIS_PREFIX", origPrefixEnv) else: delEnv("VINE_REDIS_PREFIX")
        if origRhizoPrefixEnv.len > 0: putEnv("RHIZO_REDIS_PREFIX", origRhizoPrefixEnv) else: delEnv("RHIZO_REDIS_PREFIX")
        try: removeDir(tmpRoot)
        except CatchableError: discard

      discard execCmdEx("git init -b main -q " & quoteShell(repo))
      discard execCmdEx("git -C " & quoteShell(repo) & " config user.email agent@axiomantic.dev")
      discard execCmdEx("git -C " & quoteShell(repo) & " config user.name \"Axiomantic Agent\"")
      writeFile(repo / "README.md", "# Epic CL Proj\n")
      writeFile(repo / "CHANGELOG.md", "# Changelog\n\n## [0.1.0] - 2026-10-01\n\n### Added\n- Initial release\n")
      writeFile(repo / "vine.toml", "primary_branch = \"main\"\ntest_command = \"true\"\n")
      createDir(repo / "src")
      writeFile(repo / "src" / "a.txt", "a0\n")
      writeFile(repo / "src" / "b.txt", "b0\n")
      discard execCmdEx("git -C " & quoteShell(repo) & " add README.md CHANGELOG.md vine.toml src/a.txt src/b.txt")
      discard execCmdEx("git -C " & quoteShell(repo) & " commit -q -m \"init\"")

      let epicBranch = "epic/changelog-queue"
      let taskB = "task-epic-cl-b-" & $getCurrentProcessId()
      let taskA = "task-epic-cl-a-" & $getCurrentProcessId()

      # Provision child strand B on epic/changelog-queue
      let (sResB, sCodeB) = doStrandNew(taskB, repo, "strand/" & taskB, parentBranch = epicBranch, forceWorktree = true)
      check sCodeB == 0
      let strandB = sResB["strand_path"].getStr()

      writeFile(strandB / "src" / "b.txt", "b1\n")
      discard execCmdEx("git -C " & quoteShell(strandB) & " add src/b.txt")
      discard execCmdEx("git -C " & quoteShell(strandB) & " commit -q -m \"feat: update b\"")

      # 1. Negative control: epic child without CHANGELOG.md or queued entry fails Key 2 with ExitGateChangelogViolation (5)
      let (gateNeg, codeNeg) = doBraidGate(
        branchParam = "strand/" & taskB,
        baseRefParam = epicBranch,
        strandDirParam = strandB,
        allowNoTests = true
      )
      check codeNeg == ExitGateChangelogViolation
      check gateNeg{"status"}.getStr("") == "changelog_violation"
      check gateNeg{"changelog_gate"}.getStr("") == "FAIL"
      check gateNeg{"changelog_error"}.getStr("").contains("vine changelog")

      # 2. Positive control: vine changelog on epic child queues in Redis without modifying CHANGELOG.md
      let clBefore = readFile(strandB / "CHANGELOG.md")
      let q1 = runVineInProcess(["changelog", "Added feature B draft", "--dir", strandB, "--section", "Added"])
      check q1.code == 0
      let q1Json = parseJson(q1.outStr)
      check q1Json["queued"].getBool(false) == true
      check q1Json["epic_branch"].getStr() == epicBranch
      check q1Json["task_id"].getStr() == taskB.toLowerAscii
      check q1Json["section"].getStr() == "Added"
      check q1Json["entry"].getStr() == "Added feature B draft"
      check readFile(strandB / "CHANGELOG.md") == clBefore

      # Idempotent update for same task_id replaces entry without duplicating
      let q2 = runVineInProcess(["changelog", "Added feature B final", "--dir", strandB, "--section", "Fixed"])
      check q2.code == 0
      let q2Json = parseJson(q2.outStr)
      check q2Json["queued"].getBool(false) == true
      check q2Json["section"].getStr() == "Fixed"
      check q2Json["entry"].getStr() == "Added feature B final"

      # Key 2 passes with changelog_queued: true
      let (gatePos, codePos) = doBraidGate(
        branchParam = "strand/" & taskB,
        baseRefParam = epicBranch,
        strandDirParam = strandB,
        allowNoTests = true
      )
      check codePos == 0
      check gatePos{"changelog_queued"}.getBool(false) == true
      check gatePos{"changelog_gate"}.getStr("").contains("queued")

      # Weave child B into epic branch
      let (_, weaveCodeB) = doBraidWeave(
        branchParam = "strand/" & taskB,
        baseRefParam = epicBranch,
        strandDirParam = strandB,
        allowNoTests = true,
        allowUnaudited = true,
        noNotify = true
      )
      check weaveCodeB == 0

      # Provision child strand A (lexicographically earlier task_id) to verify deterministic sort and section grouping
      let (sResA, sCodeA) = doStrandNew(taskA, repo, "strand/" & taskA, parentBranch = epicBranch, forceWorktree = true)
      check sCodeA == 0
      let strandA = sResA["strand_path"].getStr()

      writeFile(strandA / "src" / "a.txt", "a1\n")
      discard execCmdEx("git -C " & quoteShell(strandA) & " add src/a.txt")
      discard execCmdEx("git -C " & quoteShell(strandA) & " commit -q -m \"feat: update a\"")

      let qA = runVineInProcess(["changelog", "Added feature A", "--dir", strandA, "--section", "Added"])
      check qA.code == 0

      # Verify --list returns both entries sorted deterministically by task_id (taskA before taskB)
      let listRes = runVineInProcess(["changelog", "--list", "--dir", repo, "--epic", epicBranch, "--json"])
      check listRes.code == 0
      let listJson = parseJson(listRes.outStr)
      check listJson["count"].getInt() == 2
      check listJson["entries"].len == 2
      check listJson["entries"][0]["task_id"].getStr() == taskA.toLowerAscii
      check listJson["entries"][1]["task_id"].getStr() == taskB.toLowerAscii

      # Weave child A into epic branch
      let (_, weaveCodeA) = doBraidWeave(
        branchParam = "strand/" & taskA,
        baseRefParam = epicBranch,
        strandDirParam = strandA,
        allowNoTests = true,
        allowUnaudited = true,
        noNotify = true
      )
      check weaveCodeA == 0

      # 3. Epic-to-main weave negative control: fails exit 13 while queued entries remain
      let (epicFailRes, epicFailCode) = doBraidWeave(
        branchParam = epicBranch,
        baseRefParam = "main",
        strandDirParam = repo,
        allowUnaudited = true,
        noNotify = true
      )
      check epicFailCode == ExitGateEpicIntegration
      check epicFailRes{"status"}.getStr("") == "epic_integration_failed"
      check epicFailRes{"pending_changelog_entries"}.len == 2
      check epicFailRes{"remediation"}.getStr("") == "Run 'vine changelog --assemble --epic " & epicBranch & "' and commit CHANGELOG.md before weaving to main."

      # 4. --assemble positive control on epic branch: writes entries under ## [Unreleased], clears queue
      discard execCmdEx("git -C " & quoteShell(repo) & " checkout -q " & quoteShell(epicBranch))
      # Pre-insert one duplicate entry check: add "Added feature A" via --local first to verify duplicate skipping
      let localRes = runVineInProcess(["changelog", "Added feature A", "--dir", repo, "--section", "Added", "--local"])
      check localRes.code == 0

      let asmRes = runVineInProcess(["changelog", "--assemble", "--dir", repo, "--epic", epicBranch, "--json"])
      check asmRes.code == 0
      let asmJson = parseJson(asmRes.outStr)
      check asmJson["assembled"].getInt() == 1
      check asmJson["skipped_duplicates"].getInt() == 1
      check asmJson["cleared"].getBool(false) == true

      let assembledCl = readFile(repo / "CHANGELOG.md")
      check assembledCl.contains("## [Unreleased]")
      check assembledCl.contains("### Added\n- Added feature A")
      check assembledCl.contains("### Fixed\n- Added feature B final")
      # Verify duplicate was NOT added twice
      check assembledCl.count("- Added feature A") == 1

      # Verify queue is now empty
      let listAfter = runVineInProcess(["changelog", "--list", "--dir", repo, "--epic", epicBranch, "--json"])
      check listAfter.code == 0
      check parseJson(listAfter.outStr)["count"].getInt() == 0

      # Commit assembled CHANGELOG.md on epic branch, switch canonical repo back to main, and weave epic -> main
      discard execCmdEx("git -C " & quoteShell(repo) & " add CHANGELOG.md")
      discard execCmdEx("git -C " & quoteShell(repo) & " commit -q -m \"docs: assemble epic changelog\"")
      discard execCmdEx("git -C " & quoteShell(repo) & " checkout -q main")

      let (epicPassRes, epicPassCode) = doBraidWeave(
        branchParam = epicBranch,
        baseRefParam = "main",
        strandDirParam = repo,
        allowUnaudited = true,
        noNotify = true
      )
      check epicPassCode == 0
      check epicPassRes{"status"}.getStr("") == "woven"

      # 5. Offline fallback parity check (changelog_add, changelog_list sorting, idempotency, changelog_clear)
      let prevRedisAvail = gRedisAvailable
      gRedisAvailable = some(false)
      defer: gRedisAvailable = prevRedisAvail
      let fbAdd1 = changelogAddRedis("fb-proj", "epic/fb", "task-z", "Fixed", "Fix Z", "agent-z")
      check fbAdd1["queued"].getBool(false) == true
      let fbAdd2 = changelogAddRedis("fb-proj", "epic/fb", "task-a", "Added", "Add A", "agent-a")
      check fbAdd2["queued"].getBool(false) == true
      let fbUpd = changelogAddRedis("fb-proj", "epic/fb", "task-z", "Changed", "Fix Z v2", "agent-z")
      check fbUpd["entry"].getStr() == "Fix Z v2"
      let fbList = changelogListRedis("fb-proj", "epic/fb")
      check fbList["count"].getInt() == 2
      check fbList["entries"][0]["task_id"].getStr() == "task-a"
      check fbList["entries"][1]["task_id"].getStr() == "task-z"
      check fbList["entries"][1]["entry"].getStr() == "Fix Z v2"
      let fbClear = changelogClearRedis("fb-proj", "epic/fb")
      check fbClear["cleared"].getInt() == 2
      check changelogListRedis("fb-proj", "epic/fb")["count"].getInt() == 0

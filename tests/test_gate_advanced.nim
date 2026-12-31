# tests/test_gate_advanced.nim
# Advanced Two-Key Gate verification suite: Green Mirage elimination,
# Two-Point Diff enforcement, Cryptographic Gate Tokens, and Forensic Timeout Rails.

import tripwire
import tripwire/plugins/osproc as nfos
import std/[os, osproc, strutils, json, tables, unittest]
import strand, gate, weave, guide, config, crypto, process, redis_client, journal, cache
import ./test_helpers

var testRepoCounter = 0
let initialWorkingDir = getCurrentDir()

proc gitRun(dir: string, args: string) =
  discard execCmdEx("git -C " & quoteShell(dir) & " " & args)

proc cleanupStrand(repo: string, strandPath: string) =
  discard execCmdEx("git -C " & quoteShell(repo) & " worktree remove --force " & quoteShell(strandPath))
  discard execCmdEx("git -C " & quoteShell(repo) & " worktree prune")
  removeDir(strandPath.parentDir())

proc createTestGitRepo(prefix: string): string =
  try: setCurrentDir(initialWorkingDir)
  except CatchableError: discard
  inc testRepoCounter
  let repo = getTempDir() / (prefix & "_" & $getCurrentProcessId() & "_" & $testRepoCounter)
  removeDir(repo)
  createDir(repo)
  discard execCmdEx("git init -b main -q " & quoteShell(repo))
  gitRun(repo, "config user.email agent@braid.mesh")
  gitRun(repo, "config user.name \"Braid Agent\"")
  writeFile(repo / "README.md", "# Test Repo\n")
  gitRun(repo, "add README.md")
  gitRun(repo, "commit -q -m \"Initial commit\"")
  return repo

suite "Vine Advanced Two-Key Gate & Timeout Rail Suite":
  let origVinePrefix = getEnv("VINE_REDIS_PREFIX")
  let origRhizoPrefix = getEnv("RHIZO_REDIS_PREFIX")
  let suitePrefix = "test_vine_gate_adv_" & $getCurrentProcessId() & ":"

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

  test "Key 2 Green Mirage Elimination: fails when no tests detected unless allowNoTests is set":
    sandbox:
      allow(nfos.osprocPluginInstance)

      let repo = createTestGitRepo("vine_tw_mirage")
      defer:
        try: setCurrentDir(initialWorkingDir)
        except CatchableError: discard
        removeDir(repo)

      let (sRes, sCode) = doStrandNew(
        taskId = "task-tw-mirage",
        repoDirParam = repo,
        branchParam = "strand/task-tw-mirage",
        forceWorktree = true
      )
      check sCode == 0
      let strandPath = sRes["strand_path"].getStr()
      defer:
        cleanupStrand(repo, strandPath)

      # Commit a change in strand
      writeFile(strandPath / "feature.txt", "Some code\n")
      gitRun(strandPath, "add feature.txt")
      gitRun(strandPath, "commit -q -m \"feat: some code\"")

      # Gate WITHOUT allowNoTests MUST fail with exit code 2 and preserve IN_PROGRESS
      let (gFailRes, gFailCode) = doBraidGate(
        branchParam = "strand/task-tw-mirage",
        baseRefParam = "main",
        strandDirParam = strandPath,
        allowNoTests = false
      )
      check gFailCode == 2
      check gFailRes["clean"].getBool() == false
      check gFailRes["status"].getStr() == "semantic_failure"
      check gFailRes["key2_semantic"].getStr().contains("FAIL")

      check not fileExists(strandPath / ".vine.json")
      let mFail = findStrandManifest(strandPath)
      check mFail != nil
      check mFail["status"].getStr() in ["IN_PROGRESS", "PROVISIONED"]
      check mFail.hasKey("last_gate_error")

      # Gate WITH allowNoTests MUST pass
      let (gPassRes, gPassCode) = doBraidGate(
        branchParam = "strand/task-tw-mirage",
        baseRefParam = "main",
        strandDirParam = strandPath,
        allowNoTests = true
      )
      check gPassCode == 0
      check gPassRes["clean"].getBool() == true
      check gPassRes.hasKey("gate_token")

      check not fileExists(strandPath / ".vine.json")
      let mPass = findStrandManifest(strandPath)
      check mPass != nil
      check mPass["status"].getStr() in ["READY_FOR_WEAVE", "GATE_PASSED"]
      check mPass["lifecycle_state"].getStr() == "GATE_PASSED"

  test "Two-Point Diff Invariant 1: rejects strands where 100% of changes are in tests/":
    sandbox:
      allow(nfos.osprocPluginInstance)

      let repo = createTestGitRepo("vine_tw_tpd_tests_only")
      defer:
        try: setCurrentDir(initialWorkingDir)
        except CatchableError: discard
        removeDir(repo)

      when defined(windows):
        writeFile(repo / "vine.toml", "[verification]\ntest_command = \"cmd /c exit /b 0\"\n")
      else:
        writeFile(repo / "vine.toml", "[verification]\ntest_command = \"sh -c 'exit 0'\"\n")
      gitRun(repo, "add vine.toml")
      gitRun(repo, "commit -q -m \"Add config\"")

      let (sRes, sCode) = doStrandNew(
        taskId = "task-tw-tpd-1",
        repoDirParam = repo,
        branchParam = "strand/task-tw-tpd-1",
        forceWorktree = true
      )
      check sCode == 0
      let strandPath = sRes["strand_path"].getStr()
      defer:
        cleanupStrand(repo, strandPath)

      # Commit changes ONLY in tests/
      createDir(strandPath / "tests")
      writeFile(strandPath / "tests" / "test_shelfware.nim", "echo \"test only\"\n")
      gitRun(strandPath, "add tests/test_shelfware.nim")
      gitRun(strandPath, "commit -q -m \"test: only tests\"")

      let (gRes, gCode) = doBraidGate(
        branchParam = "strand/task-tw-tpd-1",
        baseRefParam = "main",
        strandDirParam = strandPath
      )
      check gCode == 3
      check gRes["clean"].getBool() == false
      check gRes["status"].getStr() == "two_point_diff_failed"
      check gRes["two_point_diff"].getStr() == "FAIL"

      check not fileExists(strandPath / ".vine.json")
      let m = findStrandManifest(strandPath)
      check m != nil
      check m["status"].getStr() in ["IN_PROGRESS", "PROVISIONED"]
      check m.hasKey("last_gate_error")

  test "Two-Point Diff Invariant 2: rejects strands with new capability lacking consumer call-site":
    sandbox:
      allow(nfos.osprocPluginInstance)

      let repo = createTestGitRepo("vine_tw_tpd_no_consumer")
      defer:
        try: setCurrentDir(initialWorkingDir)
        except CatchableError: discard
        removeDir(repo)

      when defined(windows):
        writeFile(repo / "vine.toml", "[verification]\ntest_command = \"cmd /c exit /b 0\"\n")
      else:
        writeFile(repo / "vine.toml", "[verification]\ntest_command = \"sh -c 'exit 0'\"\n")
      createDir(repo / "src")
      writeFile(repo / "src" / "existing.nim", "echo \"existing app file\"\n")
      gitRun(repo, "add vine.toml src/existing.nim")
      gitRun(repo, "commit -q -m \"Initial app code\"")

      let (sRes, sCode) = doStrandNew(
        taskId = "task-tw-tpd-2",
        repoDirParam = repo,
        branchParam = "strand/task-tw-tpd-2",
        forceWorktree = true
      )
      check sCode == 0
      let strandPath = sRes["strand_path"].getStr()
      defer:
        cleanupStrand(repo, strandPath)

      # Add new capability src/unconsumed_feature.nim (without any consumer calling it)
      writeFile(strandPath / "src" / "unconsumed_feature.nim", "proc feature*() = discard\n")
      createDir(strandPath / "tests")
      writeFile(strandPath / "tests" / "test_feature.nim", "import ../src/unconsumed_feature\n")
      gitRun(strandPath, "add src/unconsumed_feature.nim tests/test_feature.nim")
      gitRun(strandPath, "commit -q -m \"feat: unconsumed shelfware\"")

      let (gRes, gCode) = doBraidGate(
        branchParam = "strand/task-tw-tpd-2",
        baseRefParam = "main",
        strandDirParam = strandPath
      )
      check gCode == 3
      check gRes["clean"].getBool() == false
      check gRes["two_point_diff"].getStr() == "FAIL"
      check gRes["two_point_diff_error"].getStr().contains("lacks a consumer call-site")

  test "Two-Point Diff & Cryptographic Gate Token: passes with consumer and stamps valid gate_token":
    sandbox:
      allow(nfos.osprocPluginInstance)

      let repo = createTestGitRepo("vine_tw_tpd_success")
      defer:
        try: setCurrentDir(initialWorkingDir)
        except CatchableError: discard
        removeDir(repo)

      when defined(windows):
        writeFile(repo / "vine.toml", "[verification]\ntest_command = \"cmd /c echo Running Tests && exit /b 0\"\n")
      else:
        writeFile(repo / "vine.toml", "[verification]\ntest_command = \"sh -c 'echo Running Tests && exit 0'\"\n")
      createDir(repo / "src")
      writeFile(repo / "src" / "main.nim", "echo \"main entrypoint\"\n")
      gitRun(repo, "add vine.toml src/main.nim")
      gitRun(repo, "commit -q -m \"Initial app code\"")

      let (sRes, sCode) = doStrandNew(
        taskId = "task-tw-tpd-3",
        repoDirParam = repo,
        branchParam = "strand/task-tw-tpd-3",
        forceWorktree = true
      )
      check sCode == 0
      let strandPath = sRes["strand_path"].getStr()
      defer:
        cleanupStrand(repo, strandPath)

      # Provider: new capability
      writeFile(strandPath / "src" / "my_provider.nim", "proc provide*(): string = \"live\"\n")
      # Consumer: updated main entrypoint calling the provider
      writeFile(strandPath / "src" / "main.nim", "import my_provider\necho provide()\n")
      # Test: test file
      createDir(strandPath / "tests")
      writeFile(strandPath / "tests" / "test_provider.nim", "import ../src/my_provider\n")
      gitRun(strandPath, "add src/my_provider.nim src/main.nim tests/test_provider.nim")
      gitRun(strandPath, "commit -q -m \"feat: provider and consumer integrated\"")

      let (gRes, gCode) = doBraidGate(
        branchParam = "strand/task-tw-tpd-3",
        baseRefParam = "main",
        strandDirParam = strandPath
      )
      check gCode == 0
      check gRes["clean"].getBool() == true
      check gRes["two_point_diff"].getStr() == "PASS"
      check gRes["key2_semantic"].getStr() == "PASS"

      # Verify cryptographic gate certificate
      check not fileExists(strandPath / ".vine.json")
      let manifest = findStrandManifest(strandPath)
      check manifest != nil
      check manifest["status"].getStr() in ["READY_FOR_WEAVE", "GATE_PASSED"]
      check manifest["lifecycle_state"].getStr() == "GATE_PASSED"
      check manifest.hasKey("merge_tree_sha")
      check manifest.hasKey("test_output_hash")
      check manifest.hasKey("gate_token")

      let expectedToken = computeGateToken(manifest["merge_tree_sha"].getStr(), manifest["test_output_hash"].getStr())
      check manifest["gate_token"].getStr() == expectedToken
      check manifest["gate_token"].getStr().len == 64

  test "Key 2 Timeout Gate: frozen test suite terminates, dumps envelope, and exits code 4 (GATE_TIMEOUT)":
    sandbox:
      allow(nfos.osprocPluginInstance)

      let repo = createTestGitRepo("vine_tw_timeout")
      defer:
        try: setCurrentDir(initialWorkingDir)
        except CatchableError: discard
        removeDir(repo)

      # Test command that hangs indefinitely (e.g. sleep 100)
      when defined(windows):
        writeFile(repo / "hang.bat", "@echo [START] Hanging test...\r\n@ping -n 100 127.0.0.1 >nul\r\n@echo [END]\r\n")
        writeFile(repo / "vine.toml", "[verification]\ntest_command = \"cmd /c hang.bat\"\n")
        gitRun(repo, "add hang.bat")
      else:
        writeFile(repo / "vine.toml", "[verification]\ntest_command = \"sh -c 'echo [START] Hanging test... && sleep 100 && echo [END]'\"\n")
      createDir(repo / "src")
      writeFile(repo / "src" / "main.nim", "echo \"main entrypoint\"\n")
      gitRun(repo, "add vine.toml src/main.nim")
      gitRun(repo, "commit -q -m \"Initial app code\"")

      let (sRes, sCode) = doStrandNew(
        taskId = "task-tw-timeout-1",
        repoDirParam = repo,
        branchParam = "strand/task-tw-timeout-1",
        forceWorktree = true
      )
      check sCode == 0
      let strandPath = sRes["strand_path"].getStr()
      defer:
        cleanupStrand(repo, strandPath)

      # Provider & Consumer
      writeFile(strandPath / "src" / "my_provider.nim", "proc provide*(): string = \"live\"\n")
      writeFile(strandPath / "src" / "main.nim", "import my_provider\necho provide()\n")
      createDir(strandPath / "tests")
      writeFile(strandPath / "tests" / "test_provider.nim", "import ../src/my_provider\n")
      gitRun(strandPath, "add src/my_provider.nim src/main.nim tests/test_provider.nim")
      gitRun(strandPath, "commit -q -m \"feat: provider and consumer integrated\"")

      # Run gate with a 0.5 second timeout threshold
      let (gRes, gCode) = doBraidGate(
        branchParam = "strand/task-tw-timeout-1",
        baseRefParam = "main",
        strandDirParam = strandPath,
        timeoutSecParam = 0.5
      )

      # 1. Exit code must be 4 (ExitGateTimeout / EXIT_GATE_TIMEOUT)
      check gCode == 4
      check gCode == ExitGateTimeout

      # 2. Gate result attributes
      check gRes["clean"].getBool() == false
      check gRes["key2_semantic"].getStr() == "TIMEOUT"
      check gRes["status"].getStr() == "gate_timeout"
      check gRes.hasKey("forensic_envelope")
      let envelope = gRes["forensic_envelope"].getStr()
      check envelope.contains("[GATE TIMEOUT] Semantic Test Suite Frozen")
      check envelope.contains("[START] Hanging test...")
      check envelope.contains("Do NOT bypass or skip tests")

      # 3. Strand manifest lifecycle state
      check not fileExists(strandPath / ".vine.json")
      let manifest = findStrandManifest(strandPath)
      check manifest != nil
      check manifest["status"].getStr() == "GATE_TIMEOUT"
      check manifest["lifecycle_state"].getStr() == "GATE_TIMEOUT"
      check manifest.hasKey("timed_out_command")
      check manifest.hasKey("timeout_elapsed_sec")

  test "parseNameStatusZ and splitZOutput handle POSIX NUL and Windows FileHandleStream.readLine outputs":
    let posixOut = "A\0tests/test_shelfware.nim\0\n"
    check splitZOutput(posixOut) == @["A", "tests/test_shelfware.nim"]
    check parseNameStatusZ(posixOut) == @[
      DiffEntry(status: 'A', path: "tests/test_shelfware.nim", oldPath: "")
    ]

    let winOut = "A\ntests/test_shelfware.nim\nR100\nsrc/old.nim\nsrc/new.nim\n"
    check splitZOutput(winOut) == @["A", "tests/test_shelfware.nim", "R100", "src/old.nim", "src/new.nim"]
    check parseNameStatusZ(winOut) == @[
      DiffEntry(status: 'A', path: "tests/test_shelfware.nim", oldPath: ""),
      DiffEntry(status: 'R', path: "src/new.nim", oldPath: "src/old.nim")
    ]

    check parseNameStatusZ("") == newSeq[DiffEntry]()
    check splitZOutput("\n\r\n") == newSeq[string]()

  test "wrapWindowsShellCommand lexes shell executables and unquoted operators cleanly":
    # Plain command returned unchanged
    check wrapWindowsShellCommand("nim check src/vine.nim") == "nim check src/vine.nim"

    # Already-prefixed Windows shell commands (whitespace-delimited executable per CreateProcessW) returned unchanged
    check wrapWindowsShellCommand("cmd /c echo ok && exit /b 0") == "cmd /c echo ok && exit /b 0"
    check wrapWindowsShellCommand("cmd.exe /d /s /c \"echo ok\"") == "cmd.exe /d /s /c \"echo ok\""
    check wrapWindowsShellCommand("\"C:\\Windows\\System32\\cmd.exe\" /c echo ok && exit /b 0") == "\"C:\\Windows\\System32\\cmd.exe\" /c echo ok && exit /b 0"
    check wrapWindowsShellCommand("C:/Windows/System32/cmd.exe /c echo ok && exit /b 0") == "C:/Windows/System32/cmd.exe /c echo ok && exit /b 0"
    check wrapWindowsShellCommand("cmd\t/c echo ok && exit /b 0") == "cmd\t/c echo ok && exit /b 0"
    check wrapWindowsShellCommand("powershell -NoProfile -Command \"Get-Date | Write-Host\"") == "powershell -NoProfile -Command \"Get-Date | Write-Host\""
    check wrapWindowsShellCommand("pwsh.exe -Command \"a && b\"") == "pwsh.exe -Command \"a && b\""

    # Compound && command from detectBuildCommand wrapped in cmd.exe /d /s /c "..."
    let buildCmd = "nim check --hints:off src/contract.nim && nim check --hints:off --path:src tests/test_contract.nim"
    check wrapWindowsShellCommand(buildCmd) == "cmd.exe /d /s /c \"" & buildCmd & "\""

    # Unquoted shell redirection, pipe, or, input, and separator operators wrapped
    check wrapWindowsShellCommand("echo hello > out.txt") == "cmd.exe /d /s /c \"echo hello > out.txt\""
    check wrapWindowsShellCommand("type input.txt | findstr foo") == "cmd.exe /d /s /c \"type input.txt | findstr foo\""
    check wrapWindowsShellCommand("nim check a.nim || exit /b 1") == "cmd.exe /d /s /c \"nim check a.nim || exit /b 1\""
    check wrapWindowsShellCommand("nim check a.nim < input.txt") == "cmd.exe /d /s /c \"nim check a.nim < input.txt\""
    check wrapWindowsShellCommand("echo first && echo second") == "cmd.exe /d /s /c \"echo first && echo second\""
    check wrapWindowsShellCommand("echo a & echo b") == "cmd.exe /d /s /c \"echo a & echo b\""

    # Slash-delimited cmd forms (invalid executable paths under CreateProcessW) MUST wrap into cmd.exe /d /s /c
    check wrapWindowsShellCommand("cmd/c echo ok && exit /b 0") == "cmd.exe /d /s /c \"cmd/c echo ok && exit /b 0\""
    check wrapWindowsShellCommand("cmd.exe/c echo ok && exit /b 0") == "cmd.exe /d /s /c \"cmd.exe/c echo ok && exit /b 0\""
    check wrapWindowsShellCommand("cmd.exe/mytool && echo ok") == "cmd.exe /d /s /c \"cmd.exe/mytool && echo ok\""
    check wrapWindowsShellCommand("cmd/mytool && echo ok") == "cmd.exe /d /s /c \"cmd/mytool && echo ok\""
    check wrapWindowsShellCommand("cmd>out.txt") == "cmd.exe /d /s /c \"cmd>out.txt\""

    # Structural negative controls: quoted literals, non-shell executables, empty/whitespace
    check wrapWindowsShellCommand("git commit -m \"fix: handle a > b && c | d\"") == "git commit -m \"fix: handle a > b && c | d\""
    check wrapWindowsShellCommand("git commit -m \"feat: handle \\\"a > b\\\"\"") == "git commit -m \"feat: handle \\\"a > b\\\"\""
    check wrapWindowsShellCommand("python3 -m compileall -q -x \"(\\.venv|deps|nimbledeps|node_modules|\\.git)\" .") ==
      "python3 -m compileall -q -x \"(\\.venv|deps|nimbledeps|node_modules|\\.git)\" ."
    check wrapWindowsShellCommand("cmdcheck src/vine.nim && echo ok") == "cmd.exe /d /s /c \"cmdcheck src/vine.nim && echo ok\""
    check wrapWindowsShellCommand("   ") == "   "
    check wrapWindowsShellCommand("") == ""

  test "detectBuildCommand Python compileall uses double quotes compatible with wrapWindowsShellCommand and execCmdExWithTimeout":
    sandbox:
      allow(nfos.osprocPluginInstance)
      let pyRepo = getTempDir() / ("vine_py_build_" & $getCurrentProcessId())
      removeDir(pyRepo)
      createDir(pyRepo / "src")
      createDir(pyRepo / ".venv")
      defer:
        try: setCurrentDir(initialWorkingDir)
        except CatchableError: discard
        removeDir(pyRepo)
      writeFile(pyRepo / "pyproject.toml", "[project]\nname = \"py-skel\"\n")
      writeFile(pyRepo / "src" / "app.py", "def ok():\n    return 1\n")
      writeFile(pyRepo / ".venv" / "broken.py", "def broken(:\n")

      let pyExe = if findExe("python3").len > 0: "python3"
                  elif findExe("python").len > 0: "python"
                  else: ""
      let builtCmd = detectBuildCommand(pyRepo)
      if pyExe.len > 0:
        let expectedCmd = pyExe & " -m compileall -q -x \"(\\.venv|deps|nimbledeps|node_modules|\\.git)\" ."
        check builtCmd == expectedCmd
        check wrapWindowsShellCommand(builtCmd) == expectedCmd
        let pyRun = execCmdExWithTimeout(builtCmd, timeoutSec = 10.0, workingDir = pyRepo)
        check pyRun.timedOut == false
        check pyRun.exitCode == 0
      else:
        check builtCmd == ""

  test "execCmdExWithTimeout executes fast compound && commands and captures full trailing output":
    sandbox:
      allow(nfos.osprocPluginInstance)
      let res = execCmdExWithTimeout("echo first&&echo second", timeoutSec = 10.0)
      check res.timedOut == false
      check res.exitCode == 0
      check res.output.replace("\r\n", "\n").strip() == "first\nsecond"

  test "sanitizeReportPathSegment escapes traversal inputs and falls back safely":
    check sanitizeReportPathSegment("../../etc", "strand") == "____etc"
    check not sanitizeReportPathSegment("../../etc", "strand").contains("..")
    check not sanitizeReportPathSegment("../../etc", "strand").contains("/")
    check not sanitizeReportPathSegment("..\\..\\etc", "strand").contains("\\")
    check sanitizeReportPathSegment("..", "strand") == "strand"
    check sanitizeReportPathSegment(".", "vine") == "vine"
    check sanitizeReportPathSegment("", "vine") == "vine"
    check sanitizeReportPathSegment("   ", "vine") == "vine"
    check sanitizeReportPathSegment("///", "vine") == "vine"
    check sanitizeReportPathSegment("vine-0.2.29_rc1", "vine") == "vine-0.2.29_rc1"

    let rDir = getVineReportDir("../proj", "..")
    let expectedBase = if dirExists("/tmp"): "/tmp" else: getTempDir()
    check rDir == expectedBase / "vine-__proj" / "strand"

  test "Gate and Key 3 Audit Markdown reports persist across submit, failure, reject, and ratify rounds":
    sandbox:
      allow(nfos.osprocPluginInstance)

      let repo = createTestGitRepo("vine_md_reports")
      defer:
        try: setCurrentDir(initialWorkingDir)
        except CatchableError: discard
        removeDir(repo)

      when defined(windows):
        writeFile(repo / "vine.toml", "[verification]\ntest_command = \"cmd /c echo GATE_TEST_MARKER_OK && exit /b 0\"\n")
      else:
        writeFile(repo / "vine.toml", "[verification]\ntest_command = \"sh -c 'echo GATE_TEST_MARKER_OK && exit 0'\"\n")
      createDir(repo / "src")
      writeFile(repo / "src" / "main.nim", "echo \"main\"\n")
      gitRun(repo, "add vine.toml src/main.nim")
      gitRun(repo, "commit -q -m \"Initial app code\"")

      let taskId = "task-md-reports-" & $getCurrentProcessId()
      let (sRes, sCode) = doStrandNew(
        taskId = taskId,
        repoDirParam = repo,
        branchParam = "strand/" & taskId,
        forceWorktree = true
      )
      check sCode == 0
      let strandPath = sRes["strand_path"].getStr()
      let projName = resolveProjectName(strandPath)
      let reportDir = getVineReportDir(projName, taskId)
      defer:
        discard pruneStrandRedis(taskId)
        cleanupStrand(repo, strandPath)
        removeDir(reportDir.parentDir())

      # Provider + Consumer + Test
      writeFile(strandPath / "src" / "reporter.nim", "proc report*(): string = \"ok\"\n")
      writeFile(strandPath / "src" / "main.nim", "import reporter\necho report()\n")
      createDir(strandPath / "tests")
      writeFile(strandPath / "tests" / "test_reporter.nim", "import ../src/reporter\n")
      gitRun(strandPath, "add src/reporter.nim src/main.nim tests/test_reporter.nim")
      gitRun(strandPath, "commit -q -m \"feat: add reporter\"")

      # 1. Failing doBraidGate writes gate-latest.md with failure status and error output
      let failCmd = when defined(windows): "cmd /c echo GATE_SEMANTIC_BOOM && exit /b 1"
                    else: "sh -c 'echo GATE_SEMANTIC_BOOM && exit 1'"
      let (failRes, failCode) = doBraidGate(
        branchParam = "strand/" & taskId,
        baseRefParam = "main",
        strandDirParam = strandPath,
        testCmdParam = failCmd,
        allowNoChangelog = true
      )
      check failCode == 2
      check failRes["status"].getStr() == "semantic_failure"
      check failRes.hasKey("gate_report_path")
      let failReportPath = failRes["gate_report_path"].getStr()
      check failReportPath == reportDir / "gate-latest.md"
      check fileExists(failReportPath)
      let failMd = readFile(failReportPath)
      check failMd.contains("# Vine Gate Report: " & taskId)
      check failMd.contains("- **Status**: semantic_failure")
      check failMd.contains("GATE_SEMANTIC_BOOM")

      # 2. Passing doStrandSubmit writes gate-latest.md and returns gate_report_path
      let (subRes1, subCode1) = doStrandSubmit(
        strandDirParam = strandPath,
        authorParam = "vine-worker-test",
        allowNoChangelog = true,
        noNotify = true
      )
      check subCode1 == 0
      check subRes1["status"].getStr() == "ready_for_audit"
      check subRes1.hasKey("gate_report_path")
      let gateReportPath = subRes1["gate_report_path"].getStr()
      check gateReportPath == reportDir / "gate-latest.md"
      check fileExists(gateReportPath)
      let passMd = readFile(gateReportPath)
      check passMd.contains("# Vine Gate Report: " & taskId)
      check passMd.contains("- **Task ID**: " & taskId)
      check passMd.contains("- **Test Command**: ")
      check not passMd.contains("- **Test Command**: (none)")
      let capIdx = passMd.find("## Captured Output")
      check capIdx >= 0
      check passMd[capIdx .. ^1].contains("GATE_TEST_MARKER_OK")
      check passMd.contains(subRes1["gate_token"].getStr())

      # Non-integer local filenames must not interfere with Redis-allocated audit rounds
      writeFile(reportDir / "audit-round-foo.md", "ignored\n")
      writeFile(reportDir / "audit-round--9.md", "ignored\n")

      # 3. Round 1 rejection writes audit-round-1.md and audit-latest.md
      let rejReason = "Missing edge-case assertion in src/reporter.nim"
      let (rejRes, rejCode) = doStrandAudit(
        action = "reject",
        strandDirParam = strandPath,
        auditorParam = "vine-auditor-test",
        reasonParam = rejReason,
        noNotify = true
      )
      check rejCode == 0
      check rejRes["status"].getStr() == "audit_rejected"
      check rejRes["audit_round"].getInt() == 1
      let round1Path = rejRes["audit_report_path"].getStr()
      let latestPath = rejRes["audit_latest_path"].getStr()
      check round1Path.endsWith("audit-round-1.md")
      check latestPath.endsWith("audit-latest.md")
      check fileExists(round1Path)
      check fileExists(latestPath)
      let round1Md = readFile(round1Path)
      check round1Md.contains("# Vine Key 3 Audit Report (Round 1): " & taskId)
      check round1Md.contains("- **Verdict**: AUDIT_REJECTED")
      check round1Md.contains(rejReason)
      check readFile(latestPath) == round1Md

      # 4. Rework, resubmit, inspect, and Round 2 ratification
      writeFile(strandPath / "src" / "reporter.nim", "proc report*(): string = \"ok-v2\"\n")
      gitRun(strandPath, "add src/reporter.nim")
      gitRun(strandPath, "commit -q -m \"fix: refine reporter\"")

      let (subRes2, subCode2) = doStrandSubmit(
        strandDirParam = strandPath,
        authorParam = "vine-worker-test",
        allowNoChangelog = true,
        noNotify = true
      )
      check subCode2 == 0

      let (_, inspCode) = doStrandAuditInspect(strandDirParam = strandPath, taskIdParam = taskId)
      check inspCode == 0

      let ratEvidence = "Verified src/reporter.nim:report and tests/test_reporter.nim against Key 3."
      let (appRes, appCode) = doStrandAudit(
        action = "approve",
        strandDirParam = strandPath,
        auditorParam = "vine-auditor-test",
        evidenceParam = ratEvidence,
        noNotify = true
      )
      check appCode == 0
      check appRes["status"].getStr() == "audit_ratified"
      check appRes["audit_round"].getInt() == 2
      let round2Path = appRes["audit_report_path"].getStr()
      check round2Path.endsWith("audit-round-2.md")
      check appRes["audit_latest_path"].getStr() == latestPath
      check fileExists(round2Path)
      let round2Md = readFile(round2Path)
      check round2Md.contains("# Vine Key 3 Audit Report (Round 2): " & taskId)
      check round2Md.contains("- **Verdict**: AUDIT_RATIFIED")
      check round2Md.contains("- **Audit Token**: " & appRes["audit_token"].getStr())
      check round2Md.contains(ratEvidence)
      check readFile(latestPath) == round2Md

      # 5. Notification payloads carry gate and audit report fields
      let subMsg = buildStrandNotificationPayload(findStrandManifest(strandPath), "STRAND_SUBMITTED", subRes2)
      check subMsg.payload["gate_report_path"].getStr() == subRes2["gate_report_path"].getStr()

      let rejMsg = buildStrandNotificationPayload(%*{"task_id": taskId, "project": projName, "gate_report_path": gateReportPath}, "AUDIT_REJECTED", rejRes)
      check rejMsg.payload["audit_report_path"].getStr() == round1Path
      check rejMsg.payload["audit_latest_path"].getStr() == latestPath
      check rejMsg.payload["audit_round"].getInt() == 1
      check rejMsg.payload["gate_report_path"].getStr() == gateReportPath

      let appMsg = buildStrandNotificationPayload(findStrandManifest(strandPath), "AUDIT_RATIFIED", appRes)
      check appMsg.payload["audit_report_path"].getStr() == round2Path
      check appMsg.payload["audit_latest_path"].getStr() == latestPath
      check appMsg.payload["audit_round"].getInt() == 2
      check appMsg.payload["gate_report_path"].getStr() == subRes2["gate_report_path"].getStr()

  test "Shared Global Journal emits lifecycle audit trail and survives non-writable GARDEN_JOURNAL_PATH":
    sandbox:
      allow(nfos.osprocPluginInstance)

      let prevJournalPath = getEnv("GARDEN_JOURNAL_PATH", "")
      let prevPrefix = getEnv("VINE_REDIS_PREFIX", "")
      let hadJournalEnv = existsEnv("GARDEN_JOURNAL_PATH")
      let hadPrefixEnv = existsEnv("VINE_REDIS_PREFIX")
      defer:
        if hadJournalEnv: putEnv("GARDEN_JOURNAL_PATH", prevJournalPath)
        else: delEnv("GARDEN_JOURNAL_PATH")
        if hadPrefixEnv: putEnv("VINE_REDIS_PREFIX", prevPrefix)
        else: delEnv("VINE_REDIS_PREFIX")

      delEnv("GARDEN_JOURNAL_PATH")
      check getJournalPath() == getHomeDir() / ".local" / "share" / "garden" / "journal.jsonl"

      let realDefaultPath = getJournalPath()
      let hadRealBefore = fileExists(realDefaultPath)
      let realSizeBefore = if hadRealBefore: getFileSize(realDefaultPath) else: 0
      appendJournalEvent(event = "inprocess_guard_probe", project = "vine", taskId = "guard")
      if hadRealBefore:
        check getFileSize(realDefaultPath) == realSizeBefore
      else:
        check not fileExists(realDefaultPath)

      let journalFile = getTempDir() / ("vine_journal_test_" & $getCurrentProcessId() & ".jsonl")
      removeFile(journalFile)
      putEnv("GARDEN_JOURNAL_PATH", journalFile)
      defer:
        removeFile(journalFile)
      check getJournalPath() == journalFile

      let testPfx = "test_journal_" & $getCurrentProcessId() & ":"
      let redisUp = isRedisAvailable()
      if redisUp:
        putEnv("VINE_REDIS_PREFIX", testPfx)
        discard executeRawRedis([
          "HSET", testPfx & "agent:vine-worker-journal",
          "harness", "antigravity",
          "agy_conversation_id", "conv-journal-e2e-1"
        ])
      defer:
        if redisUp:
          let keysRes = executeRawRedis(["KEYS", testPfx & "*"])
          if keysRes != nil and keysRes.kind == JArray:
            for k in keysRes:
              if k.kind == JString and k.getStr().len > 0:
                discard executeRawRedis(["DEL", k.getStr()])

      let repo = createTestGitRepo("vine_journal_e2e")
      defer:
        try: setCurrentDir(initialWorkingDir)
        except CatchableError: discard
        removeDir(repo)

      when defined(windows):
        writeFile(repo / "vine.toml", "[verification]\ntest_command = \"cmd /c echo JOURNAL_TEST_OK && exit /b 0\"\n")
      else:
        writeFile(repo / "vine.toml", "[verification]\ntest_command = \"sh -c 'echo JOURNAL_TEST_OK && exit 0'\"\n")
      createDir(repo / "src")
      writeFile(repo / "src" / "main.nim", "echo \"main\"\n")
      gitRun(repo, "add vine.toml src/main.nim")
      gitRun(repo, "commit -q -m \"Initial app code\"")

      let taskId = "task-journal-e2e-" & $getCurrentProcessId()
      let (sRes, sCode) = doStrandNew(
        taskId = taskId,
        repoDirParam = repo,
        branchParam = "strand/" & taskId,
        forceWorktree = true,
        workerParam = "vine-worker-journal",
        seedIdParam = "seed-journal-1"
      )
      check sCode == 0
      let strandPath = sRes["strand_path"].getStr()
      let projName = resolveProjectName(strandPath)
      let reportDir = getVineReportDir(projName, taskId)
      defer:
        discard pruneStrandRedis(taskId)
        cleanupStrand(repo, strandPath)
        removeDir(reportDir.parentDir())

      writeFile(strandPath / "src" / "jfeature.nim", "proc jfeat*(): string = \"live\"\n")
      writeFile(strandPath / "src" / "main.nim", "import jfeature\necho jfeat()\n")
      createDir(strandPath / "tests")
      writeFile(strandPath / "tests" / "test_jfeature.nim", "import ../src/jfeature\n")
      gitRun(strandPath, "add src/jfeature.nim src/main.nim tests/test_jfeature.nim")
      gitRun(strandPath, "commit -q -m \"feat: add jfeature\"")

      # 1. Failing gate -> gate_failed
      let failCmd = when defined(windows): "cmd /c echo JOURNAL_GATE_FAIL && exit /b 1"
                    else: "sh -c 'echo JOURNAL_GATE_FAIL && exit 1'"
      let (gFailRes, gFailCode) = doBraidGate(
        branchParam = "strand/" & taskId,
        baseRefParam = "main",
        strandDirParam = strandPath,
        testCmdParam = failCmd,
        allowNoChangelog = true,
        authorParam = "vine-worker-journal"
      )
      check gFailCode == 2
      check gFailRes["status"].getStr() == "semantic_failure"

      # 2. Passing submit -> strand_submitted
      let (subRes1, subCode1) = doStrandSubmit(
        strandDirParam = strandPath,
        authorParam = "vine-worker-journal",
        allowNoChangelog = true,
        noNotify = true
      )
      check subCode1 == 0

      # 3. Reject -> audit_rejected
      let rejReason = "Missing boundary check in src/jfeature.nim"
      let (rejRes, rejCode) = doStrandAudit(
        action = "reject",
        strandDirParam = strandPath,
        auditorParam = "vine-auditor-journal",
        reasonParam = rejReason,
        noNotify = true
      )
      check rejCode == 0

      # 4. Rework, resubmit -> strand_submitted, inspect, ratify -> audit_ratified
      writeFile(strandPath / "src" / "jfeature.nim", "proc jfeat*(): string = \"live-v2\"\n")
      gitRun(strandPath, "add src/jfeature.nim")
      gitRun(strandPath, "commit -q -m \"fix: refine jfeature\"")

      let (subRes2, subCode2) = doStrandSubmit(
        strandDirParam = strandPath,
        authorParam = "vine-worker-journal",
        allowNoChangelog = true,
        noNotify = true
      )
      check subCode2 == 0

      let (_, inspCode) = doStrandAuditInspect(strandDirParam = strandPath, taskIdParam = taskId)
      check inspCode == 0

      let ratEvidence = "Verified src/jfeature.nim:jfeat and tests/test_jfeature.nim against Key 3."
      let (appRes, appCode) = doStrandAudit(
        action = "approve",
        strandDirParam = strandPath,
        auditorParam = "vine-auditor-journal",
        evidenceParam = ratEvidence,
        noNotify = true
      )
      check appCode == 0

      # 5. Weave -> strand_woven
      let (wRes, wCode) = doBraidWeave(
        strandDirParam = strandPath,
        allowNoChangelog = true,
        noNotify = true
      )
      check wCode == 0
      check wRes["status"].getStr() == "woven"

      # Verify JSONL schema and lifecycle event sequence
      check fileExists(journalFile)
      let lines = readFile(journalFile).strip().splitLines()
      check lines.len == 7

      var events: seq[string] = @[]
      var entries: seq[JsonNode] = @[]
      for ln in lines:
        let node = parseJson(ln)
        check node.kind == JObject
        for reqKey in ["ts", "epoch", "event", "source", "project", "task_id", "seed_id",
                       "agent", "auditor", "harness", "conversation_id", "transcript_path",
                       "summary", "details"]:
          check node.hasKey(reqKey)
        check node["source"].getStr() == "vine"
        check node["task_id"].getStr() == taskId
        check node["seed_id"].getStr() == "seed-journal-1"
        check node["project"].getStr() == projName
        check node["ts"].getStr().endsWith("Z")
        check node["epoch"].getBiggestInt() > 0
        check node["details"].kind == JObject
        events.add(node["event"].getStr())
        entries.add(node)

      check events == @[
        "strand_created",
        "gate_failed",
        "strand_submitted",
        "audit_rejected",
        "strand_submitted",
        "audit_ratified",
        "strand_woven"
      ]

      check entries[0]["agent"].getStr() == "vine-worker-journal"
      check entries[0]["details"]["branch"].getStr() == "strand/" & taskId
      check entries[0]["details"]["parent_branch"].getStr() == "main"
      check entries[0]["details"]["tool"].getStr() == "git-worktree"
      check entries[0]["details"]["strand_path"].getStr().len > 0

      check entries[1]["agent"].getStr() == "vine-worker-journal"
      check entries[1]["details"]["gate_token"].getStr() == ""
      check entries[1]["details"]["report_path"].getStr() == gFailRes["gate_report_path"].getStr()
      check entries[1]["details"]["duration_ms"].getFloat() >= 0.0

      check entries[2]["agent"].getStr() == "vine-worker-journal"
      check entries[2]["details"]["gate_token"].getStr() == subRes1["gate_token"].getStr()
      check entries[2]["details"]["merge_tree_sha"].getStr() == subRes1["merge_tree_sha"].getStr()
      check entries[2]["details"]["report_path"].getStr() == subRes1["gate_report_path"].getStr()

      check entries[3]["agent"].getStr() == "vine-worker-journal"
      check entries[3]["auditor"].getStr() == "vine-auditor-journal"
      check entries[3]["details"]["audit_round"].getInt() == 1
      check entries[3]["details"]["reason"].getStr() == rejReason
      check entries[3]["details"]["last_rejected_commit"].getStr() == rejRes["last_rejected_commit"].getStr()
      check entries[3]["details"]["report_path"].getStr() == rejRes["audit_report_path"].getStr()

      check entries[4]["details"]["gate_token"].getStr() == subRes2["gate_token"].getStr()

      check entries[5]["agent"].getStr() == "vine-worker-journal"
      check entries[5]["auditor"].getStr() == "vine-auditor-journal"
      check entries[5]["details"]["audit_round"].getInt() == 2
      check entries[5]["details"]["evidence"].getStr() == ratEvidence
      check entries[5]["details"]["audit_token"].getStr() == appRes["audit_token"].getStr()
      check entries[5]["details"]["report_path"].getStr() == appRes["audit_report_path"].getStr()

      check entries[6]["agent"].getStr() == "vine-worker-journal"
      check entries[6]["auditor"].getStr() == "vine-auditor-journal"
      check entries[6]["details"]["branch"].getStr() == "strand/" & taskId
      check entries[6]["details"]["parent_branch"].getStr() == "main"
      check entries[6]["details"]["merge_commit"].getStr().len > 0

      if redisUp:
        check entries[0]["harness"].getStr() == "antigravity"
        check entries[0]["conversation_id"].getStr() == "conv-journal-e2e-1"
        check entries[2]["harness"].getStr() == "antigravity"
        check entries[2]["conversation_id"].getStr() == "conv-journal-e2e-1"
        let streamLen = executeRawRedis(["XLEN", testPfx & "journal"])
        check streamLen != nil
        check streamLen.kind == JInt
        check streamLen.getInt() == 7

      # Negative control: non-writable invalid GARDEN_JOURNAL_PATH never crashes gate or strand creation
      let blockerFile = getTempDir() / ("vine_journal_blocker_" & $getCurrentProcessId())
      writeFile(blockerFile, "blocker\n")
      defer:
        removeFile(blockerFile)
      putEnv("GARDEN_JOURNAL_PATH", blockerFile / "nested" / "journal.jsonl")
      let badTaskId = "task-journal-badpath-" & $getCurrentProcessId()
      let (badSRes, badSCode) = doStrandNew(
        taskId = badTaskId,
        repoDirParam = repo,
        branchParam = "strand/" & badTaskId,
        forceWorktree = true,
        workerParam = "vine-worker-journal"
      )
      check badSCode == 0
      let badStrandPath = badSRes["strand_path"].getStr()
      defer:
        discard pruneStrandRedis(badTaskId)
        cleanupStrand(repo, badStrandPath)
      let (badGRes, badGCode) = doBraidGate(
        branchParam = "strand/" & badTaskId,
        baseRefParam = "main",
        strandDirParam = badStrandPath,
        testCmdParam = failCmd,
        allowNoChangelog = true
      )
      check badGCode == 2
      check badGRes["status"].getStr() == "semantic_failure"

  test "Build cache config parsing, env precedence, and VINE_CACHE_DISABLE":
    sandbox:
      allow(nfos.osprocPluginInstance)
      let tmpDir = getTempDir() / ("vine_cache_cfg_" & $getCurrentProcessId())
      removeDir(tmpDir)
      createDir(tmpDir)
      defer: removeDir(tmpDir)

      let prevDisable = getEnv("VINE_CACHE_DISABLE", "")
      let prevEnabled = getEnv("VINE_CACHE_ENABLED", "")
      let prevCcache = getEnv("VINE_CACHE_CCACHE", "")
      let prevPrefix = getEnv("VINE_CACHE_PREFIX_MAP", "")
      let prevSccache = getEnv("VINE_CACHE_SCCACHE", "")
      let prevGoTrimpath = getEnv("VINE_CACHE_GO_TRIMPATH", "")
      defer:
        if prevDisable.len > 0: putEnv("VINE_CACHE_DISABLE", prevDisable) else: delEnv("VINE_CACHE_DISABLE")
        if prevEnabled.len > 0: putEnv("VINE_CACHE_ENABLED", prevEnabled) else: delEnv("VINE_CACHE_ENABLED")
        if prevCcache.len > 0: putEnv("VINE_CACHE_CCACHE", prevCcache) else: delEnv("VINE_CACHE_CCACHE")
        if prevPrefix.len > 0: putEnv("VINE_CACHE_PREFIX_MAP", prevPrefix) else: delEnv("VINE_CACHE_PREFIX_MAP")
        if prevSccache.len > 0: putEnv("VINE_CACHE_SCCACHE", prevSccache) else: delEnv("VINE_CACHE_SCCACHE")
        if prevGoTrimpath.len > 0: putEnv("VINE_CACHE_GO_TRIMPATH", prevGoTrimpath) else: delEnv("VINE_CACHE_GO_TRIMPATH")

      delEnv("VINE_CACHE_DISABLE")
      delEnv("VINE_CACHE_ENABLED")
      delEnv("VINE_CACHE_CCACHE")
      delEnv("VINE_CACHE_PREFIX_MAP")
      delEnv("VINE_CACHE_SCCACHE")
      delEnv("VINE_CACHE_GO_TRIMPATH")

      writeFile(tmpDir / "vine.toml", """
[cache]
enabled = true
ccache = "off"
prefix-map = "file"
sccache = "off"
""")
      let cfgDefault = loadVineConfig(startDir = tmpDir)
      check cfgDefault.cacheGoTrimpath == true

      writeFile(tmpDir / "vine.toml", """
[cache]
enabled = true
ccache = "off"
prefix-map = "file"
sccache = "off"
go-trimpath = false
""")
      let cfgToml = loadVineConfig(startDir = tmpDir)
      check cfgToml.cacheEnabled == true
      check cfgToml.cacheCcache == "off"
      check cfgToml.cachePrefixMap == "file"
      check cfgToml.cacheSccache == "off"
      check cfgToml.cacheGoTrimpath == false

      writeFile(tmpDir / "vine.toml", """
[cache]
enabled = true
ccache = "off"
prefix-map = "file"
sccache = "off"
go_trimpath = false
""")
      check loadVineConfig(startDir = tmpDir).cacheGoTrimpath == false

      putEnv("VINE_CACHE_CCACHE", "auto")
      putEnv("VINE_CACHE_PREFIX_MAP", "off")
      putEnv("VINE_CACHE_SCCACHE", "auto")
      putEnv("VINE_CACHE_GO_TRIMPATH", "true")
      putEnv("VINE_CACHE_ENABLED", "false")
      let cfgEnv = loadVineConfig(startDir = tmpDir)
      check cfgEnv.cacheEnabled == false
      check cfgEnv.cacheCcache == "auto"
      check cfgEnv.cachePrefixMap == "off"
      check cfgEnv.cacheSccache == "auto"
      check cfgEnv.cacheGoTrimpath == true
      check buildBuildCacheEnv(tmpDir, cfgEnv).len == 0

      putEnv("VINE_CACHE_ENABLED", "true")
      putEnv("VINE_CACHE_GO_TRIMPATH", "0")
      let cfgGoOff = loadVineConfig(startDir = tmpDir)
      check cfgGoOff.cacheEnabled == true
      check cfgGoOff.cacheGoTrimpath == false

      putEnv("VINE_CACHE_DISABLE", "1")
      let cfgDisable = loadVineConfig(startDir = tmpDir)
      check cfgDisable.cacheEnabled == false
      check buildBuildCacheEnv(tmpDir, cfgDisable).len == 0

  test "Build cache cross-directory ccache hit and link/version bypass":
    sandbox:
      allow(nfos.osprocPluginInstance)
      when defined(posix):
        if findExe("ccache").len > 0 and findExe("cc").len > 0:
          let baseTmp = getTempDir() / ("vine_ccache_e2e_" & $getCurrentProcessId())
          removeDir(baseTmp)
          let ccacheDir = baseTmp / "ccache_store"
          let shimDir = baseTmp / "shims"
          let dirA = baseTmp / "strand_alpha"
          let dirB = baseTmp / "strand_beta"
          createDir(ccacheDir)
          createDir(dirA)
          createDir(dirB)
          defer: removeDir(baseTmp)

          let prevCcacheDir = getEnv("CCACHE_DIR", "")
          let prevShimDir = getEnv("VINE_CACHE_SHIM_DIR", "")
          let prevDisable = getEnv("VINE_CACHE_DISABLE", "")
          let prevEnabled = getEnv("VINE_CACHE_ENABLED", "")
          let prevPrefix = getEnv("VINE_CACHE_PREFIX_MAP", "")
          defer:
            if prevCcacheDir.len > 0: putEnv("CCACHE_DIR", prevCcacheDir) else: delEnv("CCACHE_DIR")
            if prevShimDir.len > 0: putEnv("VINE_CACHE_SHIM_DIR", prevShimDir) else: delEnv("VINE_CACHE_SHIM_DIR")
            if prevDisable.len > 0: putEnv("VINE_CACHE_DISABLE", prevDisable) else: delEnv("VINE_CACHE_DISABLE")
            if prevEnabled.len > 0: putEnv("VINE_CACHE_ENABLED", prevEnabled) else: delEnv("VINE_CACHE_ENABLED")
            if prevPrefix.len > 0: putEnv("VINE_CACHE_PREFIX_MAP", prevPrefix) else: delEnv("VINE_CACHE_PREFIX_MAP")

          delEnv("VINE_CACHE_DISABLE")
          delEnv("VINE_CACHE_ENABLED")
          delEnv("VINE_CACHE_PREFIX_MAP")
          putEnv("CCACHE_DIR", ccacheDir)
          putEnv("VINE_CACHE_SHIM_DIR", shimDir)

          let srcCode = "int add_vals(int a, int b) { return a + b; }\nint main(void) { return add_vals(1, 2) - 3; }\n"
          writeFile(dirA / "unit.c", srcCode)
          writeFile(dirB / "unit.c", srcCode)

          let cfgA = loadVineConfig(startDir = dirA)
          let envA = buildBuildCacheEnv(dirA, cfgA)
          var envMapA = initTable[string, string]()
          for (k, v) in envA: envMapA[k] = v
          check envMapA["PATH"].startsWith(shimDir & $PathSep)
          check envMapA["CCACHE_BASEDIR"] == expandFilename(dirA).normalizedPath
          check envMapA["VINE_SRC_ROOT"] == dirA.normalizedPath
          check envMapA["VINE_SRC_REALROOT"] == expandFilename(dirA).normalizedPath
          check envMapA["VINE_PREFIX_MAP_FLAG"] == "-fdebug-prefix-map"
          check fileExists(shimDir / "cc")

          let (cOutA, cCodeA, _, _) = execCmdExWithTimeout("cc -g -c unit.c -o unit.o", workingDir = dirA, envOverrides = envA)
          check cCodeA == 0
          if cCodeA != 0: echo cOutA

          let cfgB = loadVineConfig(startDir = dirB)
          let envB = buildBuildCacheEnv(dirB, cfgB)
          let (cOutB, cCodeB, _, _) = execCmdExWithTimeout("cc -g -c unit.c -o unit.o", workingDir = dirB, envOverrides = envB)
          check cCodeB == 0
          if cCodeB != 0: echo cOutB

          let (sOut, sCode, _, _) = execCmdExWithTimeout("ccache --print-stats", workingDir = dirB, envOverrides = envB)
          check sCode == 0
          var cacheHits = 0
          for line in sOut.splitLines():
            let parts = line.split('\t')
            if parts.len >= 2 and parts[0] in ["direct_cache_hit", "preprocessed_cache_hit"]:
              try: cacheHits += parseInt(parts[1].strip())
              except CatchableError: discard
          check cacheHits >= 1

          # Negative control: link-only invocation with -Werror and --version bypass prefix-map flags
          let (lOut, lCode, _, _) = execCmdExWithTimeout("cc -Werror unit.o -o app_bin", workingDir = dirB, envOverrides = envB)
          check lCode == 0
          if lCode != 0: echo lOut
          let (_, vCode, _, _) = execCmdExWithTimeout("cc --version", workingDir = dirB, envOverrides = envB)
          check vCode == 0

  test "Go -trimpath GOFLAGS injection and cross-directory GOCACHE hit":
    sandbox:
      allow(nfos.osprocPluginInstance)
      let baseTmp = getTempDir() / ("vine_go_trimpath_" & $getCurrentProcessId())
      removeDir(baseTmp)
      let emptyDir = baseTmp / "empty_dir"
      let modDir = baseTmp / "mod_dir"
      let workDir = baseTmp / "work_dir"
      let goCacheDir = baseTmp / "gocache"
      let dirA = baseTmp / "strand_alpha"
      let dirB = baseTmp / "strand_beta"
      createDir(emptyDir)
      createDir(modDir)
      createDir(workDir)
      createDir(goCacheDir)
      createDir(dirA)
      createDir(dirB)
      defer: removeDir(baseTmp)

      let prevGoFlags = getEnv("GOFLAGS", "")
      let prevGoCache = getEnv("GOCACHE", "")
      let prevGoTrimpath = getEnv("VINE_CACHE_GO_TRIMPATH", "")
      let prevDisable = getEnv("VINE_CACHE_DISABLE", "")
      let prevEnabled = getEnv("VINE_CACHE_ENABLED", "")
      defer:
        if prevGoFlags.len > 0: putEnv("GOFLAGS", prevGoFlags) else: delEnv("GOFLAGS")
        if prevGoCache.len > 0: putEnv("GOCACHE", prevGoCache) else: delEnv("GOCACHE")
        if prevGoTrimpath.len > 0: putEnv("VINE_CACHE_GO_TRIMPATH", prevGoTrimpath) else: delEnv("VINE_CACHE_GO_TRIMPATH")
        if prevDisable.len > 0: putEnv("VINE_CACHE_DISABLE", prevDisable) else: delEnv("VINE_CACHE_DISABLE")
        if prevEnabled.len > 0: putEnv("VINE_CACHE_ENABLED", prevEnabled) else: delEnv("VINE_CACHE_ENABLED")

      delEnv("GOFLAGS")
      delEnv("VINE_CACHE_GO_TRIMPATH")
      delEnv("VINE_CACHE_DISABLE")
      delEnv("VINE_CACHE_ENABLED")

      proc toEnvTable(pairs: seq[(string, string)]): Table[string, string] =
        result = initTable[string, string]()
        for (k, v) in pairs:
          result[k] = v

      let cfg = loadVineConfig(startDir = emptyDir)
      check not toEnvTable(buildBuildCacheEnv(emptyDir, cfg)).hasKey("GOFLAGS")

      writeFile(modDir / "go.mod", "module example.com/vinecache\n\ngo 1.21\n")
      let modEnvDefault = toEnvTable(buildBuildCacheEnv(modDir, cfg))
      check modEnvDefault.getOrDefault("GOFLAGS", "") == "-trimpath"

      putEnv("GOFLAGS", "-mod=readonly")
      let modEnvAppend = toEnvTable(buildBuildCacheEnv(modDir, cfg))
      check modEnvAppend.getOrDefault("GOFLAGS", "") == "-mod=readonly -trimpath"

      putEnv("GOFLAGS", "-trimpath -mod=readonly")
      let modEnvExisting = toEnvTable(buildBuildCacheEnv(modDir, cfg))
      check modEnvExisting.getOrDefault("GOFLAGS", "") == "-trimpath -mod=readonly"

      putEnv("GOFLAGS", "-trimpath=false")
      let modEnvExplicitOverride = toEnvTable(buildBuildCacheEnv(modDir, cfg))
      check modEnvExplicitOverride.getOrDefault("GOFLAGS", "") == "-trimpath=false"

      delEnv("GOFLAGS")
      var cfgGoOff = cfg
      cfgGoOff.cacheGoTrimpath = false
      check not toEnvTable(buildBuildCacheEnv(modDir, cfgGoOff)).hasKey("GOFLAGS")

      var cfgCacheOff = cfg
      cfgCacheOff.cacheEnabled = false
      check not toEnvTable(buildBuildCacheEnv(modDir, cfgCacheOff)).hasKey("GOFLAGS")

      writeFile(workDir / "go.work", "go 1.21\n")
      let workEnv = toEnvTable(buildBuildCacheEnv(workDir, cfg))
      check workEnv.getOrDefault("GOFLAGS", "") == "-trimpath"

      if findExe("go").len > 0:
        putEnv("GOCACHE", goCacheDir)
        let goMod = "module example.com/vinetrimpath\n\ngo 1.21\n"
        let mainGo = "package main\nfunc main() { println(\"ok\") }\n"
        for d in [dirA, dirB]:
          writeFile(d / "go.mod", goMod)
          writeFile(d / "main.go", mainGo)

        proc hasMainCompile(output: string): bool =
          for line in output.splitLines():
            if line.contains("compile") and line.contains(" -p main "):
              return true
          return false

        let cfgA = loadVineConfig(startDir = dirA)
        let envA = buildBuildCacheEnv(dirA, cfgA)
        let (gOutA, gCodeA, _, _) = execCmdExWithTimeout("go build -x -o app .", workingDir = dirA, envOverrides = envA)
        check gCodeA == 0
        if gCodeA != 0: echo gOutA
        check hasMainCompile(gOutA)

        let cfgB = loadVineConfig(startDir = dirB)
        let envB = buildBuildCacheEnv(dirB, cfgB)
        let (gOutB, gCodeB, _, _) = execCmdExWithTimeout("go build -x -o app .", workingDir = dirB, envOverrides = envB)
        check gCodeB == 0
        if gCodeB != 0: echo gOutB
        check not hasMainCompile(gOutB)

  test "Gate and epic weave inject build cache env into test subprocesses":
    sandbox:
      allow(nfos.osprocPluginInstance)
      let repo = createTestGitRepo("vine_cache_gate_weave")
      defer:
        try: setCurrentDir(initialWorkingDir)
        except CatchableError: discard
        removeDir(repo)

      let shimDir = getTempDir() / ("vine_gate_shims_" & $getCurrentProcessId())
      removeDir(shimDir)
      defer: removeDir(shimDir)
      let prevShim = getEnv("VINE_CACHE_SHIM_DIR", "")
      let prevDisable = getEnv("VINE_CACHE_DISABLE", "")
      let prevUv = getEnv("UV_LINK_MODE", "")
      defer:
        if prevShim.len > 0: putEnv("VINE_CACHE_SHIM_DIR", prevShim) else: delEnv("VINE_CACHE_SHIM_DIR")
        if prevDisable.len > 0: putEnv("VINE_CACHE_DISABLE", prevDisable) else: delEnv("VINE_CACHE_DISABLE")
        if prevUv.len > 0: putEnv("UV_LINK_MODE", prevUv) else: delEnv("UV_LINK_MODE")
      delEnv("VINE_CACHE_DISABLE")
      delEnv("UV_LINK_MODE")
      putEnv("VINE_CACHE_SHIM_DIR", shimDir)

      let probeScript = """
import os
writeFile("cache_probe.txt",
  "CCACHE_BASEDIR=" & getEnv("CCACHE_BASEDIR") & "\n" &
  "VINE_SRC_ROOT=" & getEnv("VINE_SRC_ROOT") & "\n" &
  "VINE_PREFIX_MAP_FLAG=" & getEnv("VINE_PREFIX_MAP_FLAG") & "\n" &
  "UV_LINK_MODE=" & getEnv("UV_LINK_MODE") & "\n" &
  "PATH=" & getEnv("PATH") & "\n")
"""
      writeFile(repo / "probe.nim", probeScript)
      writeFile(repo / "vine.toml", "[verification]\ntest_command = \"nim r --hints:off probe.nim\"\n")
      gitRun(repo, "add probe.nim vine.toml")
      gitRun(repo, "commit -q -m \"Add cache probe and vine.toml\"")

      # 1. Create epic branch and child strand
      gitRun(repo, "branch epic/cache-eval main")
      let taskId = "task-cache-gate-" & $getCurrentProcessId()
      let (sRes, sCode) = doStrandNew(
        taskId = taskId,
        repoDirParam = repo,
        branchParam = "strand/" & taskId,
        parentBranch = "epic/cache-eval",
        forceWorktree = true,
        workerParam = "vine-worker-cache"
      )
      check sCode == 0
      let strandPath = sRes["strand_path"].getStr()
      defer:
        discard pruneStrandRedis(taskId)
        cleanupStrand(repo, strandPath)

      writeFile(strandPath / "feature.txt", "ok\n")
      gitRun(strandPath, "add feature.txt")
      gitRun(strandPath, "commit -q -m \"feat: touch strand\"")

      let (gRes, gCode) = doBraidGate(
        branchParam = "strand/" & taskId,
        baseRefParam = "epic/cache-eval",
        strandDirParam = strandPath,
        allowNoChangelog = true,
        authorParam = "vine-worker-cache"
      )
      check gCode == 0
      check gRes["status"].getStr() == "green"
      check fileExists(strandPath / "cache_probe.txt")
      let gateProbe = readFile(strandPath / "cache_probe.txt")
      check gateProbe.contains("UV_LINK_MODE=clone")
      when defined(posix):
        if findExe("ccache").len > 0:
          check gateProbe.contains("CCACHE_BASEDIR=" & expandFilename(strandPath).normalizedPath)
          check gateProbe.contains("VINE_SRC_ROOT=" & strandPath.normalizedPath)
          check gateProbe.contains("VINE_PREFIX_MAP_FLAG=-fdebug-prefix-map")
          check gateProbe.contains("PATH=" & shimDir)

      # 2. Verify epic -> main weave injects cache env into evalDir subprocess
      # Advance epic/cache-eval directly with a clean commit and remove strand first so no unwoven children block
      discard pruneStrandRedis(taskId)
      cleanupStrand(repo, strandPath)
      gitRun(repo, "checkout -q epic/cache-eval")
      let evalProbeScript = """
import os
writeFile(getEnv("VINE_EVAL_PROBE_OUT"),
  "CCACHE_BASEDIR=" & getEnv("CCACHE_BASEDIR") & "\n" &
  "VINE_SRC_ROOT=" & getEnv("VINE_SRC_ROOT") & "\n" &
  "VINE_PREFIX_MAP_FLAG=" & getEnv("VINE_PREFIX_MAP_FLAG") & "\n" &
  "UV_LINK_MODE=" & getEnv("UV_LINK_MODE") & "\n" &
  "PATH=" & getEnv("PATH") & "\n")
"""
      writeFile(repo / "probe.nim", evalProbeScript)
      gitRun(repo, "add probe.nim")
      gitRun(repo, "commit -q -m \"feat: write eval probe to external path\"")
      gitRun(repo, "checkout -q main")

      let evalProbeOut = getTempDir() / ("vine_eval_probe_" & $getCurrentProcessId() & ".txt")
      removeFile(evalProbeOut)
      defer: removeFile(evalProbeOut)
      let prevProbeOut = getEnv("VINE_EVAL_PROBE_OUT", "")
      putEnv("VINE_EVAL_PROBE_OUT", evalProbeOut)
      defer:
        if prevProbeOut.len > 0: putEnv("VINE_EVAL_PROBE_OUT", prevProbeOut) else: delEnv("VINE_EVAL_PROBE_OUT")

      let (wRes, wCode) = doBraidWeave(
        branchParam = "epic/cache-eval",
        baseRefParam = "main",
        strandDirParam = repo,
        allowNoChangelog = true,
        noNotify = true
      )
      check wCode == 0
      check wRes["status"].getStr() == "woven"
      check fileExists(evalProbeOut)
      let weaveProbe = readFile(evalProbeOut)
      check weaveProbe.contains("UV_LINK_MODE=clone")
      when defined(posix):
        if findExe("ccache").len > 0:
          check weaveProbe.contains("CCACHE_BASEDIR=")
          check weaveProbe.contains("vine_epic_eval_")
          check weaveProbe.contains("VINE_SRC_ROOT=")
          check weaveProbe.contains("VINE_PREFIX_MAP_FLAG=-fdebug-prefix-map")
          check weaveProbe.contains("PATH=" & shimDir)

  test "vine submit --trace-ref (file & inline JSON) and vine audit reject --defect end-to-end":
    sandbox:
      allow(nfos.osprocPluginInstance)

      let repo = createTestGitRepo("vine_trace_ref_defect")
      let projName = repo.splitPath.tail
      let taskId = "task-trace-defect-" & $getCurrentProcessId()
      let journalPath = getTempDir() / ("vine_trace_defect_journal_" & $getCurrentProcessId() & ".jsonl")
      removeFile(journalPath)
      let prevJournalEnv = getEnv("GARDEN_JOURNAL_PATH", "")
      putEnv("GARDEN_JOURNAL_PATH", journalPath)
      defer:
        if prevJournalEnv.len > 0: putEnv("GARDEN_JOURNAL_PATH", prevJournalEnv)
        else: delEnv("GARDEN_JOURNAL_PATH")
        removeFile(journalPath)
        removeDir(getVineReportDir(projName, taskId))
        removeDir(repo)

      let passCmd = when defined(windows): "cmd /c echo TRACE_TEST_OK"
                    else: "sh -c 'echo TRACE_TEST_OK'"
      writeFile(repo / "vine.toml", "[verification]\ntest_command = \"" & passCmd & "\"\n")
      gitRun(repo, "add vine.toml")
      gitRun(repo, "commit -q -m \"chore: configure test command\"")

      let (sRes, sCode) = doStrandNew(
        taskId = taskId,
        repoDirParam = repo,
        branchParam = "strand/" & taskId,
        forceWorktree = true
      )
      check sCode == 0
      let strandPath = sRes["strand_path"].getStr()
      defer:
        discard pruneStrandRedis(taskId)
        cleanupStrand(repo, strandPath)

      writeFile(strandPath / "proof_target.txt", "v1\n")
      gitRun(strandPath, "add proof_target.txt")
      gitRun(strandPath, "commit -q -m \"feat: add proof target\"")

      # 1. Negative controls: malformed inline JSON and missing file path fail cleanly
      let (badJsonRes, badJsonCode) = doStrandSubmit(
        strandDirParam = strandPath,
        authorParam = "vine-worker-trace",
        allowNoChangelog = true,
        noNotify = true,
        traceRefParam = "{not valid json"
      )
      check badJsonCode != 0
      check badJsonRes["status"].getStr() == "error"
      check badJsonRes["error"].getStr().toLowerAscii.contains("trace-ref")

      let (missingFileRes, missingFileCode) = doStrandSubmit(
        strandDirParam = strandPath,
        authorParam = "vine-worker-trace",
        allowNoChangelog = true,
        noNotify = true,
        traceRefParam = getTempDir() / "definitely_missing_trace_ref_99999.json"
      )
      check missingFileCode != 0
      check missingFileRes["status"].getStr() == "error"
      check missingFileRes["error"].getStr().toLowerAscii.contains("not found")

      # 2. Submit with JSON file path containing holes.open_count = 3 (negative control: must NOT fail gate)
      let traceFile = getTempDir() / ("vine_trace_ref_" & $getCurrentProcessId() & ".json")
      let traceObj = %*{
        "trace_url": "http://127.0.0.1:8080/session/sess-42",
        "receipts": [
          {"id": "rcpt-4", "goal": "testFast", "digest_16": "a3f90123456789ab", "targets": ["src/foo.nim"]}
        ],
        "holes": {"resolved_count": 2, "open_count": 3, "challenged_count": 1},
        "ast_footprint": {
          "symbols_touched": ["fooProc"],
          "negative_controls": [{"cmd": "nimble testFast", "exit_code": 0}]
        }
      }
      writeFile(traceFile, pretty(traceObj))
      defer: removeFile(traceFile)
      let expectedSha = sha256($traceObj)

      let (subRes1, subCode1) = doStrandSubmit(
        strandDirParam = strandPath,
        authorParam = "vine-worker-trace",
        allowNoChangelog = true,
        noNotify = true,
        traceRefParam = traceFile
      )
      check subCode1 == 0
      check subRes1["status"].getStr() == "ready_for_audit"
      check subRes1["trace_ref_sha256"].getStr() == expectedSha
      check subRes1["trace_ref"]["trace_url"].getStr() == "http://127.0.0.1:8080/session/sess-42"
      check subRes1["trace_ref"]["holes"]["open_count"].getInt() == 3

      # Verify manifest persistence
      let persisted = findStrandManifest(strandPath)
      check persisted != nil
      check persisted["trace_ref_sha256"].getStr() == expectedSha
      check persisted.hasKey("trace_ref")

      # Verify STRAND_SUBMITTED notification payload carries trace_ref and trace_ref_sha256
      let subMsg = buildStrandNotificationPayload(persisted, "STRAND_SUBMITTED", subRes1)
      check subMsg.payload["trace_ref_sha256"].getStr() == expectedSha
      check subMsg.payload["trace_ref"]["trace_url"].getStr() == "http://127.0.0.1:8080/session/sess-42"

      # Verify vine audit inspect renders Attached Execution Proof and Pillar 4 CRIT-UNPURGED-LEGACY rubric
      let (inspRes1, inspCode1) = doStrandAuditInspect(strandDirParam = strandPath, taskIdParam = taskId)
      check inspCode1 == 0
      check inspRes1["audit_rubric"].getStr() == Key3AuditRubric
      let rubricLines = inspRes1["audit_rubric"].getStr().splitLines()
      check rubricLines[3] == "4. Pillar 4 (Aggressive Replacement Purge): All superseded legacy code, shims, and fallbacks deleted in the same strand. Key 3 @auditor MUST reject (`vine audit reject --defect CRIT-UNPURGED-LEGACY ...`) whenever any DELETE-disposition legacy path, dual-write shim, or fallback remains in the diff or untouched in base files."
      check inspRes1["trace_ref_sha256"].getStr() == expectedSha
      let inspProof = inspRes1["attached_execution_proof"].getStr()
      check inspProof.contains("## Attached Execution Proof")
      check inspProof.contains(expectedSha)
      check inspProof.contains("http://127.0.0.1:8080/session/sess-42")
      check inspProof.contains("a3f90123456789ab")
      check inspProof.contains("open=3")
      check inspProof.contains("fooProc")

      # 3. Reject with repeatable --defect (including duplicate & arbitrary non-CRIT tag)
      let (rejRes1, rejCode1) = doStrandAudit(
        action = "reject",
        strandDirParam = strandPath,
        auditorParam = "vine-auditor-trace",
        reasonParam = "Open holes and narrow fix",
        noNotify = true,
        defectsParam = @["tag-a", "tag-b", "tag-a", "  custom-defect  ", ""]
      )
      check rejCode1 == 0
      check rejRes1["status"].getStr() == "audit_rejected"
      check rejRes1["defect_codes"] == %*["tag-a", "tag-b", "custom-defect"]

      # Verify audit-round-1.md and audit-latest.md contain Defect Codes and Attached Execution Proof
      let round1Path = rejRes1["audit_report_path"].getStr()
      let latestPath = rejRes1["audit_latest_path"].getStr()
      check fileExists(round1Path)
      check fileExists(latestPath)
      let round1Md = readFile(round1Path)
      check round1Md.contains("- **Defect Codes**: tag-a, tag-b, custom-defect")
      check round1Md.contains("## Attached Execution Proof")
      check round1Md.contains(expectedSha)
      check round1Md.contains("http://127.0.0.1:8080/session/sess-42")
      check round1Md.contains("a3f90123456789ab")
      check readFile(latestPath) == round1Md

      # Verify AUDIT_REJECTED notification payload carries defect_codes
      let rejMsg1 = buildStrandNotificationPayload(findStrandManifest(strandPath), "AUDIT_REJECTED", rejRes1)
      check rejMsg1.payload["defect_codes"] == %*["tag-a", "tag-b", "custom-defect"]

      # 4. Resubmit with generic inline JSON --trace-ref and reject WITHOUT --defect (negative control)
      writeFile(strandPath / "proof_target.txt", "v2\n")
      gitRun(strandPath, "add proof_target.txt")
      gitRun(strandPath, "commit -q -m \"fix: update proof target\"")

      let inlineJson = "{\"ci_run\":42,\"verified\":true}"
      let expectedInlineSha = sha256(inlineJson)
      let (subRes2, subCode2) = doStrandSubmit(
        strandDirParam = strandPath,
        authorParam = "vine-worker-trace",
        allowNoChangelog = true,
        noNotify = true,
        traceRefParam = inlineJson
      )
      check subCode2 == 0
      check subRes2["trace_ref_sha256"].getStr() == expectedInlineSha
      check subRes2["trace_ref"]["ci_run"].getInt() == 42
      # Negative control: re-submit must clear stale Round 1 defect_codes from manifest
      let postResubmitManifest = findStrandManifest(strandPath)
      check postResubmitManifest != nil
      check not postResubmitManifest.hasKey("defect_codes")

      let (rejRes2, rejCode2) = doStrandAudit(
        action = "reject",
        strandDirParam = strandPath,
        auditorParam = "vine-auditor-trace",
        reasonParam = "Generic rework without defect tags",
        noNotify = true
      )
      check rejCode2 == 0
      check not rejRes2.hasKey("defect_codes")
      let round2Md = readFile(rejRes2["audit_report_path"].getStr())
      check not round2Md.contains("- **Defect Codes**:")
      check round2Md.contains("## Attached Execution Proof")
      check round2Md.contains(expectedInlineSha)
      check round2Md.contains("\"ci_run\":42")

      let postRej2Manifest = findStrandManifest(strandPath)
      check postRej2Manifest != nil
      check not postRej2Manifest.hasKey("defect_codes")
      let rejMsg2 = buildStrandNotificationPayload(postRej2Manifest, "AUDIT_REJECTED", rejRes2)
      check not rejMsg2.payload.hasKey("defect_codes")

      # 5. Negative control: re-submit WITHOUT --trace-ref clears stale trace_ref & trace_ref_sha256
      writeFile(strandPath / "proof_target.txt", "v3\n")
      gitRun(strandPath, "add proof_target.txt")
      gitRun(strandPath, "commit -q -m \"fix: update proof target v3\"")

      let (subRes3, subCode3) = doStrandSubmit(
        strandDirParam = strandPath,
        authorParam = "vine-worker-trace",
        allowNoChangelog = true,
        noNotify = true
      )
      check subCode3 == 0
      check not subRes3.hasKey("trace_ref")
      check not subRes3.hasKey("trace_ref_sha256")
      let postSub3Manifest = findStrandManifest(strandPath)
      check postSub3Manifest != nil
      check not postSub3Manifest.hasKey("trace_ref")
      check not postSub3Manifest.hasKey("trace_ref_sha256")
      let subMsg3 = buildStrandNotificationPayload(postSub3Manifest, "STRAND_SUBMITTED", subRes3)
      check not subMsg3.payload.hasKey("trace_ref")
      check not subMsg3.payload.hasKey("trace_ref_sha256")

      let (inspRes3, inspCode3) = doStrandAuditInspect(strandDirParam = strandPath, taskIdParam = taskId)
      check inspCode3 == 0
      check not inspRes3.hasKey("trace_ref")
      check not inspRes3.hasKey("trace_ref_sha256")
      check not inspRes3.hasKey("attached_execution_proof")

      let (rejRes3, rejCode3) = doStrandAudit(
        action = "reject",
        strandDirParam = strandPath,
        auditorParam = "vine-auditor-trace",
        reasonParam = "Round 3 check without proof or defects",
        noNotify = true
      )
      check rejCode3 == 0
      let round3Md = readFile(rejRes3["audit_report_path"].getStr())
      check not round3Md.contains("## Attached Execution Proof")
      check not round3Md.contains("- **Defect Codes**:")

      # 6. Verify journal.jsonl recorded trace_ref_sha256, trace_url, and defect_codes accurately
      check fileExists(journalPath)
      var foundSubmitWithUrl = false
      var foundSubmitInline = false
      var foundRejectWithDefects = false
      var foundRejectWithoutDefects = false
      for line in readFile(journalPath).splitLines():
        if line.strip().len == 0: continue
        let ev = parseJson(line)
        let evName = ev["event"].getStr("")
        let det = ev["details"]
        if evName == "strand_submitted":
          if det.getOrDefault("trace_ref_sha256").getStr("") == expectedSha and
             det.getOrDefault("trace_url").getStr("") == "http://127.0.0.1:8080/session/sess-42":
            foundSubmitWithUrl = true
          elif det.getOrDefault("trace_ref_sha256").getStr("") == expectedInlineSha and
               not det.hasKey("trace_url"):
            foundSubmitInline = true
        elif evName == "audit_rejected":
          if det.hasKey("defect_codes") and det["defect_codes"] == %*["tag-a", "tag-b", "custom-defect"]:
            foundRejectWithDefects = true
          elif det.getOrDefault("reason").getStr("") == "Generic rework without defect tags" and
               not det.hasKey("defect_codes"):
            foundRejectWithoutDefects = true
      check foundSubmitWithUrl
      check foundSubmitInline
      check foundRejectWithDefects
      check foundRejectWithoutDefects

  test "Key 2 gate memoization by (merge_tree_sha, test_command) and --force-retest controls":
    sandbox:
      allow(nfos.osprocPluginInstance)

      let repo = createTestGitRepo("vine_tw_memoize")
      let counter1 = repo & "_counter1.log"
      let counter2 = repo & "_counter2.log"
      defer:
        try: setCurrentDir(initialWorkingDir)
        except CatchableError: discard
        removeDir(repo)
        if fileExists(counter1): removeFile(counter1)
        if fileExists(counter2): removeFile(counter2)

      let cmd1 = "sh -c " & quoteShell("echo run >> " & quoteShell(counter1))
      let cmd2 = "sh -c " & quoteShell("echo run >> " & quoteShell(counter2))

      writeFile(repo / "vine.toml", "[verification]\ntest_command = " & escapeJson(cmd1) & "\n")
      gitRun(repo, "add vine.toml")
      gitRun(repo, "commit -q -m \"Add verification config\"")

      let taskId = "task-tw-memoize-" & $getCurrentProcessId()
      let (sRes, sCode) = doStrandNew(
        taskId = taskId,
        repoDirParam = repo,
        branchParam = "strand/" & taskId,
        forceWorktree = true
      )
      check sCode == 0
      let strandPath = sRes["strand_path"].getStr()
      defer:
        cleanupStrand(repo, strandPath)
        discard pruneStrandRedis(taskId)

      writeFile(strandPath / "feature.txt", "v1\n")
      gitRun(strandPath, "add feature.txt")
      gitRun(strandPath, "commit -q -m \"feat: initial feature\"")

      proc countLines(p: string): int =
        if not fileExists(p): return 0
        for ln in readFile(p).splitLines():
          if ln.strip().len > 0: inc result

      # 1. First doBraidGate executes test command live (counter1 == 1)
      let (g1Res, g1Code) = doBraidGate(
        branchParam = "strand/" & taskId,
        baseRefParam = "main",
        strandDirParam = strandPath,
        allowNoChangelog = true
      )
      check g1Code == 0
      check g1Res["clean"].getBool() == true
      check g1Res["key2_memoized"].getBool() == false
      check countLines(counter1) == 1
      let firstToken = g1Res["gate_token"].getStr()
      check firstToken.len > 0

      let m1 = findStrandManifest(strandPath)
      check m1 != nil
      check m1.getOrDefault("verified_test_command").getStr("") == cmd1

      # 2. doStrandSubmit on unchanged tree + test command hits Key 2 memoization (counter1 stays 1)
      let (subRes, subCode) = doStrandSubmit(
        strandDirParam = strandPath,
        authorParam = "vine-worker-memo",
        allowNoChangelog = true,
        noNotify = true
      )
      check subCode == 0
      check subRes["key2_memoized"].getBool() == true
      check subRes["gate_token"].getStr() == firstToken
      check countLines(counter1) == 1

      # 3. doBraidGate with forceRetest = true bypasses cache and executes live (counter1 == 2)
      let (gForceRes, gForceCode) = doBraidGate(
        branchParam = "strand/" & taskId,
        baseRefParam = "main",
        strandDirParam = strandPath,
        allowNoChangelog = true,
        forceRetest = true
      )
      check gForceCode == 0
      check gForceRes["key2_memoized"].getBool() == false
      check countLines(counter1) == 2

      # 4. Changing testCmdParam causes a cache miss and executes cmd2 live (counter2 == 1)
      let (gCmd2Res, gCmd2Code) = doBraidGate(
        branchParam = "strand/" & taskId,
        baseRefParam = "main",
        strandDirParam = strandPath,
        testCmdParam = cmd2,
        allowNoChangelog = true
      )
      check gCmd2Code == 0
      check gCmd2Res["key2_memoized"].getBool() == false
      check countLines(counter1) == 2
      check countLines(counter2) == 1

      # 5. New commit changes merge_tree_sha and causes a cache miss (counter2 == 2)
      writeFile(strandPath / "feature.txt", "v2\n")
      gitRun(strandPath, "add feature.txt")
      gitRun(strandPath, "commit -q -m \"feat: update feature\"")

      let (gNewTreeRes, gNewTreeCode) = doBraidGate(
        branchParam = "strand/" & taskId,
        baseRefParam = "main",
        strandDirParam = strandPath,
        testCmdParam = cmd2,
        allowNoChangelog = true
      )
      check gNewTreeCode == 0
      check gNewTreeRes["key2_memoized"].getBool() == false
      check countLines(counter2) == 2

      # 6. Weave with allowUnaudited + forceRetest = true re-runs test command (counter2 == 3)
      let (wRes, wCode) = doBraidWeave(
        branchParam = "strand/" & taskId,
        baseRefParam = "main",
        strandDirParam = strandPath,
        allowNoChangelog = true,
        allowUnaudited = true,
        noNotify = true,
        testCmdParam = cmd2,
        forceRetest = true
      )
      check wCode == 0
      check wRes["status"].getStr() == "woven"
      check countLines(counter2) == 3

  test "audit report preservation, --report-file on approve/reject, and lockfile version summary on inspect":
    sandbox:
      allow(nfos.osprocPluginInstance)
      let repo = createTestGitRepo("audit_preserve_lockfile")
      createDir(repo / "src")
      writeFile(repo / "src" / "mod.nim", "proc val*(): int = 1\n")
      writeFile(repo / "package-lock.json", """{"name": "demo", "version": "1.0.0", "lockfileVersion": 3, "packages": {"": {"name": "demo", "version": "1.0.0"}}}""" & "\n")
      writeFile(repo / "old-lock.json", """{"name": "demo", "version": "0.1.0"}""" & "\n")
      writeFile(repo / "bin.lock", "abc\x00def")
      gitRun(repo, "add src/mod.nim package-lock.json old-lock.json bin.lock")
      gitRun(repo, "commit -q -m \"init lockfile and mod\"")

      let taskId = "task-preserve-lock-" & $getCurrentProcessId()
      let (newRes, newCode) = doStrandNew(taskId = taskId, repoDirParam = repo, forceWorktree = true)
      check newCode == 0
      let strandPath = newRes["strand_path"].getStr()
      let projName = resolveProjectName(strandPath, newRes)
      let reportDir = getVineReportDir(projName, taskId)
      defer:
        cleanupStrand(repo, strandPath)
        try: removeDir(reportDir) except CatchableError: discard

      writeFile(strandPath / "src" / "mod.nim", "proc val*(): int = 2\n")
      writeFile(strandPath / "package-lock.json", """{"name": "demo", "version": "1.2.3", "lockfileVersion": 3, "packages": {"": {"name": "demo", "version": "1.2.3"}}}""" & "\n")
      writeFile(strandPath / "bin.lock", "xyz\x00uvw\x00123")
      gitRun(strandPath, "mv old-lock.json renamed-lock.json")
      gitRun(strandPath, "add src/mod.nim package-lock.json bin.lock renamed-lock.json")
      gitRun(strandPath, "commit -q -m \"feat: bump lockfile, rename lock, update binary lock and mod\"")

      let (_, subCode) = doStrandSubmit(
        strandDirParam = strandPath,
        authorParam = "vine-worker-preserve",
        allowNoTests = true,
        allowNoChangelog = true,
        noNotify = true
      )
      check subCode == 0

      # 1. Inspect surfaces omitted_lockfiles with version_from/version_to, binary flag, and --no-renames paths
      let (inspRes, inspCode) = doStrandAuditInspect(strandDirParam = strandPath, taskIdParam = taskId)
      check inspCode == 0
      check inspRes.hasKey("omitted_lockfiles")
      var byPath = initTable[string, JsonNode]()
      for item in inspRes["omitted_lockfiles"]:
        byPath[item["path"].getStr()] = item
      check byPath.hasKey("package-lock.json")
      check byPath["package-lock.json"]["version_from"].getStr() == "1.0.0"
      check byPath["package-lock.json"]["version_to"].getStr() == "1.2.3"
      check byPath.hasKey("bin.lock")
      check byPath["bin.lock"]["binary"].getBool() == true
      check not byPath["bin.lock"].hasKey("additions")
      check byPath.hasKey("old-lock.json")
      check byPath.hasKey("renamed-lock.json")
      check inspRes["diff"].getStr().contains("[Omitted lockfile hunks:")
      check inspRes["diff"].getStr().contains("package-lock.json (1.0.0 -> 1.2.3")
      check inspRes["diff"].getStr().contains("bin.lock (binary)")

      # 2. Missing --report-file fails closed with exit 2 on both reject and approve
      let missingReport = reportDir / "does-not-exist.md"
      let cliMissingRej = runVineInProcess([
        "audit", "reject", taskId,
        "--dir", strandPath,
        "--auditor", "vine-auditor-preserve",
        "--report-file", missingReport,
        "--no-notify"
      ])
      check cliMissingRej.code == 2
      check cliMissingRej.errStr.contains("--report-file path not found")

      let cliMissingApp = runVineInProcess([
        "audit", "approve", taskId,
        "--dir", strandPath,
        "--auditor", "vine-auditor-preserve",
        "--evidence", "Verified src/mod.nim:val and package-lock.json bump.",
        "--report-file=" & missingReport,
        "--no-notify"
      ])
      check cliMissingApp.code == 2
      check cliMissingApp.errStr.contains("--report-file path not found")

      # 3. Pre-written audit-round-1.md is preserved on reject (locally and in Redis)
      createDir(reportDir)
      let customRejBody = "# Custom Auditor Notes Round 1\n\nFound missing check in mod.nim."
      writeFile(reportDir / "audit-round-1.md", customRejBody & "\n")
      let (_, rejCode) = doStrandAudit(
        action = "reject",
        strandDirParam = strandPath,
        auditorParam = "vine-auditor-preserve",
        reasonParam = "Missing check in mod.nim",
        noNotify = true
      )
      check rejCode == 0
      let r1Md = readFile(reportDir / "audit-round-1.md")
      check r1Md.contains("- **Verdict**: AUDIT_REJECTED")
      check r1Md.contains("## Auditor Review (Preserved)")
      check r1Md.contains(customRejBody)
      check readFile(reportDir / "audit-latest.md") == r1Md
      let r1Redis = readStrandReport(taskId, "audit-round-1.md")
      check r1Redis != nil
      check r1Redis["content"].getStr().contains(customRejBody)

      # 3. Rework, resubmit, inspect, pre-write audit-round-2.md, and approve with --report-file via CLI
      writeFile(strandPath / "src" / "mod.nim", "proc val*(): int = 3\n")
      gitRun(strandPath, "add src/mod.nim")
      gitRun(strandPath, "commit -q -m \"fix: refine mod\"")
      let (_, subCode2) = doStrandSubmit(
        strandDirParam = strandPath,
        authorParam = "vine-worker-preserve",
        allowNoTests = true,
        allowNoChangelog = true,
        noNotify = true
      )
      check subCode2 == 0
      let (_, inspCode2) = doStrandAuditInspect(strandDirParam = strandPath, taskIdParam = taskId)
      check inspCode2 == 0

      let customAppBody = "# Custom Auditor Notes Round 2\n\nAll Six Pillars verified clean."
      writeFile(reportDir / "audit-round-2.md", customAppBody & "\n")
      let reviewFile = reportDir / "detailed-review.md"
      let detailedReview = "Detailed review body verifying src/mod.nim:val returns 3."
      writeFile(reviewFile, detailedReview)

      let cliApp = runVineInProcess([
        "audit", "approve", taskId,
        "--dir", strandPath,
        "--auditor", "vine-auditor-preserve",
        "--evidence", "Verified src/mod.nim:val and package-lock.json bump.",
        "--report-file", reviewFile,
        "--no-notify",
        "--json"
      ])
      check cliApp.code == 0
      let r2Md = readFile(reportDir / "audit-round-2.md")
      check r2Md.contains("- **Verdict**: AUDIT_RATIFIED")
      check r2Md.contains("### Detailed Review")
      check r2Md.contains(detailedReview)
      check r2Md.contains("## Auditor Review (Preserved)")
      check r2Md.contains(customAppBody)
      check readFile(reportDir / "audit-latest.md") == r2Md
      let r2Redis = readStrandReport(taskId, "audit-round-2.md")
      check r2Redis != nil
      check r2Redis["content"].getStr().contains(detailedReview)
      check r2Redis["content"].getStr().contains(customAppBody)

  test "audit approve preserves both --evidence and --notes without overwriting":
    sandbox:
      allow(nfos.osprocPluginInstance)
      proc prepareStrand(label: string, relPath = "src/check.nim"): tuple[repo, strandPath, reportDir, taskId: string] =
        let repo = createTestGitRepo("audit_notes_" & label)
        let repoTarget = repo / relPath
        createDir(repoTarget.parentDir())
        writeFile(repoTarget, "proc val*(): int = 1\n")
        gitRun(repo, "add " & quoteShell(relPath))
        gitRun(repo, "commit -q -m \"init check\"")

        let taskId = "task-notes-" & label & "-" & $getCurrentProcessId()
        let (newRes, newCode) = doStrandNew(taskId = taskId, repoDirParam = repo, forceWorktree = true)
        check newCode == 0
        let strandPath = newRes["strand_path"].getStr()
        let projName = resolveProjectName(strandPath, newRes)
        let reportDir = getVineReportDir(projName, taskId)

        writeFile(strandPath / relPath, "proc val*(): int = 2\n")
        gitRun(strandPath, "add " & quoteShell(relPath))
        gitRun(strandPath, "commit -q -m \"feat: bump val\"")

        let (_, subCode) = doStrandSubmit(
          strandDirParam = strandPath,
          authorParam = "vine-worker-notes",
          allowNoTests = true,
          allowNoChangelog = true,
          noNotify = true
        )
        check subCode == 0
        let (_, inspCode) = doStrandAuditInspect(strandDirParam = strandPath, taskIdParam = taskId)
        check inspCode == 0
        return (repo, strandPath, reportDir, taskId)

      let ev = "Verified src/check.nim:val returns 2 after edit."
      let longNotes = "Verified src/check.nim:val via standalone notes."

      # (d) Negative control + (a) --evidence then --notes via CLI
      let s1 = prepareStrand("ev_first")
      defer:
        cleanupStrand(s1.repo, s1.strandPath)
        try: removeDir(s1.reportDir) except CatchableError: discard

      let negCli = runVineInProcess([
        "audit", "approve", s1.taskId,
        "--dir", s1.strandPath,
        "--auditor", "vine-auditor-notes",
        "--notes", "short",
        "--no-notify",
        "--json"
      ])
      check negCli.code == ExitGateAuditViolation
      check parseJson(negCli.outStr)["status"].getStr() == "audit_violation"

      let negCombinedCli = runVineInProcess([
        "audit", "approve", s1.taskId,
        "--dir", s1.strandPath,
        "--auditor", "vine-auditor-notes",
        "--evidence", "check.nim",
        "--notes", "lgtm",
        "--no-notify",
        "--json"
      ])
      check negCombinedCli.code == ExitGateAuditViolation
      check parseJson(negCombinedCli.outStr)["status"].getStr() == "audit_violation"

      let cliBoth = runVineInProcess([
        "audit", "approve", s1.taskId,
        "--dir", s1.strandPath,
        "--auditor", "vine-auditor-notes",
        "--evidence", ev,
        "--notes", "ok",
        "--no-notify",
        "--json"
      ])
      check cliBoth.code == 0
      let cliBothJson = parseJson(cliBoth.outStr)
      check cliBothJson["evidence"].getStr() == ev & "\nNotes: ok"
      check cliBothJson["notes"].getStr() == ev & "\nNotes: ok"
      check readFile(s1.reportDir / "audit-round-1.md").contains(ev & "\nNotes: ok")

      # (a2) Reversed order --notes=<val> before --evidence via CLI
      let s2 = prepareStrand("notes_first")
      defer:
        cleanupStrand(s2.repo, s2.strandPath)
        try: removeDir(s2.reportDir) except CatchableError: discard

      let cliRev = runVineInProcess([
        "audit", "approve", s2.taskId,
        "--dir", s2.strandPath,
        "--auditor", "vine-auditor-notes",
        "--notes=ok",
        "--evidence=" & ev,
        "--no-notify",
        "--json"
      ])
      check cliRev.code == 0
      check parseJson(cliRev.outStr)["evidence"].getStr() == ev & "\nNotes: ok"

      # (a3) doAuditApprove direct call with both evidenceParam and notesParam
      let s3 = prepareStrand("proc_both")
      defer:
        cleanupStrand(s3.repo, s3.strandPath)
        try: removeDir(s3.reportDir) except CatchableError: discard

      let (procRes, procCode) = doAuditApprove(
        strandDirParam = s3.strandPath,
        auditorParam = "vine-auditor-notes",
        evidenceParam = ev,
        notesParam = "ok",
        noNotify = true
      )
      check procCode == 0
      check procRes["evidence"].getStr() == ev & "\nNotes: ok"
      check procRes["notes"].getStr() == ev & "\nNotes: ok"

      # (b) --notes alone still works as fallback without prefix/suffix
      let s4 = prepareStrand("notes_only")
      defer:
        cleanupStrand(s4.repo, s4.strandPath)
        try: removeDir(s4.reportDir) except CatchableError: discard

      let cliNotesOnly = runVineInProcess([
        "audit", "approve", s4.taskId,
        "--dir", s4.strandPath,
        "--auditor", "vine-auditor-notes",
        "--notes", longNotes,
        "--no-notify",
        "--json"
      ])
      check cliNotesOnly.code == 0
      check parseJson(cliNotesOnly.outStr)["evidence"].getStr() == longNotes

      # (c) --evidence alone stays exact without "\nNotes: " suffix
      let s5 = prepareStrand("ev_only")
      defer:
        cleanupStrand(s5.repo, s5.strandPath)
        try: removeDir(s5.reportDir) except CatchableError: discard

      let cliEvOnly = runVineInProcess([
        "audit", "approve", s5.taskId,
        "--dir", s5.strandPath,
        "--auditor", "vine-auditor-notes",
        "--evidence", ev,
        "--no-notify",
        "--json"
      ])
      check cliEvOnly.code == 0
      check parseJson(cliEvOnly.outStr)["evidence"].getStr() == ev

      # (e) Negative control: synthetic "\nNotes: " separator must not satisfy citation for a file named "notes"
      let s6 = prepareStrand("notes_basename", relPath = "notes")
      defer:
        cleanupStrand(s6.repo, s6.strandPath)
        try: removeDir(s6.reportDir) except CatchableError: discard

      let negSepCite = runVineInProcess([
        "audit", "approve", s6.taskId,
        "--dir", s6.strandPath,
        "--auditor", "vine-auditor-notes",
        "--evidence", "Verified implementation logic.",
        "--notes", "ok",
        "--no-notify",
        "--json"
      ])
      check negSepCite.code == ExitGateAuditViolation
      check parseJson(negSepCite.outStr)["status"].getStr() == "audit_violation"
      check parseJson(negSepCite.outStr)["error"].getStr().contains("must cite at least one actual changed file")

# tests/test_gate_advanced.nim
# Advanced Two-Key Gate verification suite: Green Mirage elimination,
# Two-Point Diff enforcement, Cryptographic Gate Tokens, and Forensic Timeout Rails.

import tripwire
import tripwire/plugins/osproc as nfos
import std/[os, osproc, strutils, json, tables, unittest]
import strand, gate, weave, guide, config, crypto, process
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

  teardown:
    try: setCurrentDir(initialWorkingDir)
    except CatchableError: discard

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


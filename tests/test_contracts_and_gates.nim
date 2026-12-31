# Comprehensive tests for Vine contract skeletons, Two-Phase Red-Before-Green,
# disjoint path ownership (--own), contract sealing (--seal), epic branch lifecycle,
# in-place epic weaving, and the Epic-to-Main integration gate.

import std/[unittest, os, osproc, strutils, json, tables, times, net, nativesockets]
import tripwire
import tripwire/plugins/osproc as nfos
import config, redis_client, gate, strand, weave, crypto, transport, reports, test_helpers

var
  testTmpDir = ""
  testWorkspacesDir = ""
  testRedisPrefix = ""
  origCwd = ""
  origWsEnv = ""
  origPrefixEnv = ""
  origRhizoPrefixEnv = ""
  origTestCmdEnv = ""
  origBuildCmdEnv = ""
  origNoLogEnv = ""
  taskCounter = 0
  trackedTaskIds: seq[string] = @[]
  trackedProjects: seq[string] = @[]

proc nextId(suffix: string): string =
  inc taskCounter
  let tid = "task-cg-" & $getCurrentProcessId() & "-" & $taskCounter & "-" & suffix
  if tid notin trackedTaskIds:
    trackedTaskIds.add(tid)
  return tid

proc gitOk(repo: string, cmd: string): string =
  let (outp, code) = execCmdEx("git -C " & quoteShell(repo) & " " & cmd)
  if code != 0:
    raise newException(AssertionDefect, "git failed in " & repo & ": git " & cmd & "\n" & outp)
  return outp.strip()

proc createRepo(name: string): string =
  result = testTmpDir / "repos" / name
  if name notin trackedProjects:
    trackedProjects.add(name)
  createDir(result)
  discard gitOk(result, "init -b main")
  discard gitOk(result, "config user.email " & quoteShell("vine-test@example.com"))
  discard gitOk(result, "config user.name " & quoteShell("Vine Test"))
  writeFile(result / "README.md", "# " & name & "\n")
  writeFile(result / "CHANGELOG.md", "# Changelog\n\n## [Unreleased]\n\n")
  discard gitOk(result, "add README.md CHANGELOG.md")
  discard gitOk(result, "commit -m " & quoteShell("init"))

proc commitFile(dir, relPath, content: string, msg: string = "update") =
  let full = dir / relPath
  createDir(full.parentDir())
  writeFile(full, content)
  discard gitOk(dir, "add " & quoteShell(relPath))
  discard gitOk(dir, "commit -m " & quoteShell(msg))

proc cleanupRedisKeyPattern(pattern: string) =
  let keysNode = executeRawRedis(["KEYS", pattern])
  if keysNode != nil and keysNode.kind == JArray and keysNode.len > 0:
    var delArgs = @["DEL"]
    for k in keysNode:
      if k.kind == JString:
        delArgs.add(k.getStr())
    if delArgs.len > 1:
      discard executeRawRedis(delArgs)

proc setupSuite() =
  origCwd = getCurrentDir()
  origWsEnv = getEnv("VINE_WORKSPACES_DIR")
  origPrefixEnv = getEnv("VINE_REDIS_PREFIX")
  origRhizoPrefixEnv = getEnv("RHIZO_REDIS_PREFIX")
  origTestCmdEnv = getEnv("VINE_TEST_COMMAND")
  origBuildCmdEnv = getEnv("VINE_BUILD_COMMAND")
  origNoLogEnv = getEnv("VINE_ALLOW_NO_CHANGELOG")

  testTmpDir = getTempDir() / ("vine_cg_test_" & $getCurrentProcessId() & "_" & $getTime().toUnix())
  testWorkspacesDir = testTmpDir / "workspaces"
  testRedisPrefix = "test_vine_cg_" & $getCurrentProcessId() & ":"
  createDir(testTmpDir / "repos")
  createDir(testWorkspacesDir)

  putEnv("VINE_WORKSPACES_DIR", testWorkspacesDir)
  putEnv("VINE_REDIS_PREFIX", testRedisPrefix)
  putEnv("RHIZO_REDIS_PREFIX", testRedisPrefix)
  delEnv("VINE_TEST_COMMAND")
  delEnv("VINE_BUILD_COMMAND")
  delEnv("VINE_ALLOW_NO_CHANGELOG")

  gFallbackStrands.clear()
  gFallbackEpicSeals.clear()
  if isRedisAvailable():
    cleanupRedisKeyPattern(testRedisPrefix & "*")

proc teardownSuite() =
  setCurrentDir(origCwd)
  if isRedisAvailable():
    cleanupRedisKeyPattern(testRedisPrefix & "*")
    for tid in trackedTaskIds:
      discard pruneStrandRedis(tid)
      cleanupRedisKeyPattern("vine:strand:" & tid)
      discard executeRawRedis(["SREM", "vine:strands:active", tid])
      discard executeRawRedis(["SREM", "vine:strands:all", tid])
    for proj in trackedProjects:
      cleanupRedisKeyPattern("vine:epic:" & proj & ":*")
      cleanupRedisKeyPattern("vine:epic:" & proj.toLowerAscii & ":*")
    cleanupRedisKeyPattern("vine:epic:project:*")
    cleanupRedisKeyPattern("{test_cg_cluster*}*")
  gFallbackStrands.clear()
  gFallbackEpicSeals.clear()

  if origWsEnv.len > 0: putEnv("VINE_WORKSPACES_DIR", origWsEnv) else: delEnv("VINE_WORKSPACES_DIR")
  if origPrefixEnv.len > 0: putEnv("VINE_REDIS_PREFIX", origPrefixEnv) else: delEnv("VINE_REDIS_PREFIX")
  if origRhizoPrefixEnv.len > 0: putEnv("RHIZO_REDIS_PREFIX", origRhizoPrefixEnv) else: delEnv("RHIZO_REDIS_PREFIX")
  if origTestCmdEnv.len > 0: putEnv("VINE_TEST_COMMAND", origTestCmdEnv) else: delEnv("VINE_TEST_COMMAND")
  if origBuildCmdEnv.len > 0: putEnv("VINE_BUILD_COMMAND", origBuildCmdEnv) else: delEnv("VINE_BUILD_COMMAND")
  if origNoLogEnv.len > 0: putEnv("VINE_ALLOW_NO_CHANGELOG", origNoLogEnv) else: delEnv("VINE_ALLOW_NO_CHANGELOG")
  try: removeDir(testTmpDir)
  except CatchableError: discard

setupSuite()
suite "Vine Contracts, Ownership, Sealing & Epic Gates":
  test "TOML [contracts] & [ownership] multiline parsing, vine config show, and pattern semantics":
    sandbox:
      allow(nfos.osprocPluginInstance)
      let repo = createRepo("cfg-contracts")
      commitFile(repo, "vine.toml", """
primary_branch = "main"
test_command = "nim r --hints:off tests/test_app.nim"

[contracts]
build_command = "nim c --hints:off src/app.nim" # inline comment outside quotes
contract_primitives = [
  "UNIMPLEMENTED_CONTRACT", # default marker
  "CUSTOM_CONTRACT_STUB",
]
sealed_paths = [
  "src/contracts.nim",
  "tests/contract_*.nim",
]

[ownership]
worker-auth = [
  "src/auth/**",
  "tests/auth_*.nim",
]
worker-sse = "src/sse/*.nim, tests/sse_*.nim"
""", "add vine.toml contracts and ownership")

      let cfg = loadVineConfig(startDir = repo)
      check cfg.primaryBranch == "main"
      check cfg.testCommand == "nim r --hints:off tests/test_app.nim"
      check cfg.buildCommand == "nim c --hints:off src/app.nim"
      check cfg.contractPrimitives == @["UNIMPLEMENTED_CONTRACT", "CUSTOM_CONTRACT_STUB"]
      check cfg.effectiveContractMarkers() == @["UNIMPLEMENTED_CONTRACT", "CUSTOM_CONTRACT_STUB"]
      check cfg.sealedPaths == @["src/contracts.nim", "tests/contract_*.nim"]
      check cfg.ownership.hasKey("worker-auth")
      check cfg.ownership["worker-auth"] == @["src/auth/**", "tests/auth_*.nim"]
      check cfg.ownership["worker-sse"] == @["src/sse/*.nim", "tests/sse_*.nim"]

      setCurrentDir(repo)
      let showRes = runVineInProcess(["config", "show"])
      check showRes.code == 0
      let showJson = parseJson(showRes.outStr)
      check showJson["build_command"].getStr() == "nim c --hints:off src/app.nim"
      check showJson["contract_primitives"] == % @["UNIMPLEMENTED_CONTRACT", "CUSTOM_CONTRACT_STUB"]
      check showJson["sealed_paths"] == % @["src/contracts.nim", "tests/contract_*.nim"]
      check showJson["ownership"]["worker-auth"] == % @["src/auth/**", "tests/auth_*.nim"]
      check showJson["ownership"]["worker-sse"] == % @["src/sse/*.nim", "tests/sse_*.nim"]

      # Segment boundary, glob overlap, and patternSubset inclusion safety
      check matchPathPattern("src/sse/", "src/sse/stream.nim") == true
      check matchPathPattern("src/sse/", "src/sse_impl/stream.nim") == false
      check matchPathPattern("src/sse/*", "src/sse/nested/stream.nim") == false
      check matchPathPattern("src/sse/**", "src/sse/nested/stream.nim") == true
      check patternsOverlap("src/sse/*", "src/sse_impl/*") == false
      check patternsOverlap("src/auth/**", "src/auth/login.nim") == true
      check patternsOverlap("tests/contract_*.nim", "tests/contract_auth.nim") == true
      check patternsOverlap("tests/contract_*.nim", "tests/unit_auth.nim") == false
      check patternSubset("src/auth/login.nim", "src/auth/**") == true
      check patternSubset("src/auth/*.nim", "src/auth/*") == true
      check patternSubset("src/auth/**", "src/auth/*") == false
      check patternSubset("src/b/**", "src/a/**") == false
      check patternSubset("src/sse_impl/*", "src/sse/") == false

      # Path containment rejects traversal and external symlinks
      writeFile(repo / "src_file.nim", "let x = 1\n")
      let okLocal = validatePathContainment(repo, "src_file.nim")
      check okLocal == (ok: true, realRel: "src_file.nim", isSymlink: false, err: "")
      let badTrav = validatePathContainment(repo, "../outside.nim")
      check badTrav.ok == false
      when not defined(windows):
        let symPath = repo / "leak_link.nim"
        createSymlink("/etc/hosts", symPath)
        let badSym = validatePathContainment(repo, "leak_link.nim")
        check badSym.ok == false
        check badSym.isSymlink == true

  test "Two-Phase --skeleton rejects compile errors, vacuous green, missing marker, partial [OK], PASSED, and SKIPPED; seals valid stubs":
    sandbox:
      allow(nfos.osprocPluginInstance)
      # Direct unit checks on evaluateSkeletonTestOutput
      let rZero = evaluateSkeletonTestOutput("UNIMPLEMENTED_CONTRACT", 0)
      check rZero.ok == false
      let rNoMarker = evaluateSkeletonTestOutput("[FAILED] boom", 1)
      check rNoMarker.ok == false
      let rPartialOk = evaluateSkeletonTestOutput("[OK] helper test\n[FAILED] UNIMPLEMENTED_CONTRACT", 1)
      check rPartialOk.ok == false
      let rPassed = evaluateSkeletonTestOutput("PASSED case 1\nFAILED UNIMPLEMENTED_CONTRACT", 1)
      check rPassed.ok == false
      let rSkipped = evaluateSkeletonTestOutput("[SKIPPED] deferred case\n[FAILED] UNIMPLEMENTED_CONTRACT", 1)
      check rSkipped.ok == false
      let rTapOk = evaluateSkeletonTestOutput("ok 1 - helper passes\nnot ok 2 - UNIMPLEMENTED_CONTRACT", 1)
      check rTapOk.ok == false
      let rMultiPartial = evaluateSkeletonTestOutput("[FAILED] UNIMPLEMENTED_CONTRACT\n[FAILED] unrelated nil deref", 1)
      check rMultiPartial.ok == false
      let rCustomMarker = evaluateSkeletonTestOutput("[FAILED] CUSTOM_CONTRACT_STUB: verify", 1, @["UNIMPLEMENTED_CONTRACT", "CUSTOM_CONTRACT_STUB"])
      check rCustomMarker.ok == true
      let rMultiCovered = evaluateSkeletonTestOutput("[FAILED] UNIMPLEMENTED_CONTRACT\n[FAILED] CUSTOM_CONTRACT_STUB", 1, @["UNIMPLEMENTED_CONTRACT", "CUSTOM_CONTRACT_STUB"])
      check rMultiCovered.ok == true
      let rValid = evaluateSkeletonTestOutput("[FAILED] UNIMPLEMENTED_CONTRACT: verifyToken", 1)
      check rValid.ok == true

      # Full repo Two-Phase --skeleton tests via vine gate --skeleton
      let repo = createRepo("skel-repo")
      commitFile(repo, "vine.toml", """
primary_branch = "main"

[contracts]
contract_primitives = ["UNIMPLEMENTED_CONTRACT", "CUSTOM_CONTRACT_STUB"]
""", "configure custom contract primitives")
      commitFile(repo, "src/contract_api.nim", "proc verifyToken*(t: string): bool\n", "base placeholder")
      commitFile(repo, "src/producer_impl.nim", "proc buildImpl*(): string = \"init\"\n", "base producer placeholder")
      commitFile(repo, "tests/contract_test.nim", "discard\n", "base test placeholder")

      # Case A: Phase 1 compile error -> ExitGateRedMirage (12) even if test prints UNIMPLEMENTED_CONTRACT
      let tidCompile = nextId("compile")
      let (mCompile, cCompile) = doStrandNew(
        tidCompile, repoDirParam = repo,
        parentBranch = "epic/skel-a",
        buildCmdParam = "nim c --hints:off -p:src src/contract_api.nim"
      )
      check cCompile == 0
      let dirCompile = mCompile["strand_path"].getStr()
      commitFile(dirCompile, "src/contract_api.nim", "proc broken(: string =\n", "broken syntax")
      commitFile(dirCompile, "tests/contract_test.nim", "echo \"UNIMPLEMENTED_CONTRACT\"\nquit(1)\n", "stub test")
      commitFile(dirCompile, "CHANGELOG.md", "# Changelog\n\n## [Unreleased]\n\n- added skeleton\n", "changelog")
      let (gOutA, gCodeA) = doBraidGate(
        strandDirParam = dirCompile,
        baseRefParam = "epic/skel-a",
        isSkeleton = true,
        buildCmdParam = "nim c --hints:off -p:src src/contract_api.nim",
        testCmdParam = "nim r --hints:off tests/contract_test.nim"
      )
      check gCodeA == ExitGateRedMirage
      check gOutA["status"].getStr() == "red_mirage"
      check gOutA["skeleton_phase1"].getStr() == "FAIL"
      check gOutA["clean"].getBool() == false

      # Case B: Phase 1 compiles, real std/unittest has 1 [OK] test + 1 UNIMPLEMENTED_CONTRACT -> ExitGateRedMirage (12)
      commitFile(dirCompile, "src/contract_api.nim", """
proc ping*(): string = "pong"
proc verifyToken*(tok: string): bool =
  raise newException(ValueError, "UNIMPLEMENTED_CONTRACT: verifyToken")
""", "valid contract compiles")
      commitFile(dirCompile, "tests/contract_test.nim", """
import std/unittest
import contract_api

suite "contract":
  test "helper already green":
    check ping() == "pong"
  test "unimplemented contract":
    check verifyToken("abc") == true
""", "partial passing unittest")
      let (gOutB, gCodeB) = doBraidGate(
        strandDirParam = dirCompile,
        baseRefParam = "epic/skel-a",
        isSkeleton = true,
        buildCmdParam = "nim c --hints:off -p:src src/contract_api.nim",
        testCmdParam = "nim r --hints:off -p:src tests/contract_test.nim"
      )
      check gCodeB == ExitGateRedMirage
      check gOutB["status"].getStr() == "red_mirage"
      check gOutB["skeleton_phase2"].getStr() == "FAIL"

      # Case C: Vacuous green (exit 0 with UNIMPLEMENTED_CONTRACT echoed) -> ExitGateRedMirage (12)
      commitFile(dirCompile, "tests/contract_test.nim", """
import contract_api
echo "UNIMPLEMENTED_CONTRACT"
discard ping()
""", "vacuous green")
      let (gOutC, gCodeC) = doBraidGate(
        strandDirParam = dirCompile,
        baseRefParam = "epic/skel-a",
        isSkeleton = true,
        buildCmdParam = "nim c --hints:off -p:src src/contract_api.nim",
        testCmdParam = "nim r --hints:off -p:src tests/contract_test.nim"
      )
      check gCodeC == ExitGateRedMirage
      check gOutC["status"].getStr() == "red_mirage"
      check gOutC["skeleton_phase2"].getStr() == "FAIL"

      # Case D: Missing UNIMPLEMENTED_CONTRACT marker -> ExitGateRedMirage (12)
      commitFile(dirCompile, "tests/contract_test.nim", """
import std/unittest
import contract_api
suite "contract":
  test "wrong failure":
    raise newException(ValueError, "SOME_OTHER_ERROR")
""", "missing marker")
      let (gOutD, gCodeD) = doBraidGate(
        strandDirParam = dirCompile,
        baseRefParam = "epic/skel-a",
        isSkeleton = true,
        buildCmdParam = "nim c --hints:off -p:src src/contract_api.nim",
        testCmdParam = "nim r --hints:off -p:src tests/contract_test.nim"
      )
      check gCodeD == ExitGateRedMirage
      check gOutD["status"].getStr() == "red_mirage"
      check gOutD["skeleton_phase2"].getStr() == "FAIL"

      # Case E: Multi-case partial failure (1 UNIMPLEMENTED_CONTRACT + 1 non-contract AssertionDefect) -> ExitGateRedMirage (12)
      commitFile(dirCompile, "tests/contract_test.nim", """
import std/unittest
import contract_api
suite "contract":
  test "verifyToken red contract":
    check verifyToken("abc") == true
  test "unrelated assertion failure":
    check 1 == 2
""", "multi-case partial marker failure")
      let (gOutMulti, gCodeMulti) = doBraidGate(
        strandDirParam = dirCompile,
        baseRefParam = "epic/skel-a",
        isSkeleton = true,
        buildCmdParam = "nim c --hints:off -p:src src/contract_api.nim",
        testCmdParam = "nim r --hints:off -p:src tests/contract_test.nim"
      )
      check gCodeMulti == ExitGateRedMirage
      check gOutMulti["status"].getStr() == "red_mirage"
      check gOutMulti["skeleton_phase2"].getStr() == "FAIL"

      # Case F: Custom contract_primitive + non-matching --seal rejection + split-contract --seal preservation
      commitFile(dirCompile, "src/producer_impl.nim", "proc buildImpl*(): string =\n  raise newException(ValueError, \"CUSTOM_CONTRACT_STUB\")\n", "unsealed producer stub")
      commitFile(dirCompile, "tests/contract_test.nim", """
import std/unittest
import contract_api, producer_impl
suite "contract":
  test "verifyToken red contract":
    check verifyToken("abc") == true
  test "producer stub contract":
    check buildImpl() == "ok"
""", "red unittest covering both markers")

      # Unmatched --seal pattern fails ExitGateRedMirage (12)
      let (gOutNoMatch, gCodeNoMatch) = doBraidGate(
        strandDirParam = dirCompile,
        baseRefParam = "epic/skel-a",
        isSkeleton = true,
        sealPathsParam = @["src/nonexistent_contract/**"],
        buildCmdParam = "nim c --hints:off -p:src src/contract_api.nim",
        testCmdParam = "nim r --hints:off -p:src tests/contract_test.nim"
      )
      check gCodeNoMatch == ExitGateRedMirage
      check gOutNoMatch["status"].getStr() == "red_mirage"

      # Valid split-contract skeleton: seals ONLY explicit --seal targets, NOT unsealed src/producer_impl.nim
      let (gOutE, gCodeE) = doBraidGate(
        strandDirParam = dirCompile,
        baseRefParam = "epic/skel-a",
        isSkeleton = true,
        sealPathsParam = @["src/contract_api.nim", "tests/contract_test.nim"],
        buildCmdParam = "nim c --hints:off -p:src src/contract_api.nim",
        testCmdParam = "nim r --hints:off -p:src tests/contract_test.nim"
      )
      check gCodeE == 0
      check gOutE["status"].getStr() == "green"
      check gOutE["is_skeleton"].getBool() == true
      check gOutE["contract_primitives"] == % @["UNIMPLEMENTED_CONTRACT", "CUSTOM_CONTRACT_STUB"]

      let sealRes = getEpicSealRedis("skel-repo", "epic/skel-a")
      check sealRes.kind == JObject
      check sealRes["status"].getStr() == "OK"
      check sealRes["sealed_paths"] == % @["src/contract_api.nim", "tests/contract_test.nim"]
      check not sealRes["sealed_hashes"].hasKey("src/producer_impl.nim")
      check sealRes["sealed_hashes"]["src/contract_api.nim"].getStr() == sha256(readFile(dirCompile / "src/contract_api.nim"))
      check sealRes["sealed_hashes"]["tests/contract_test.nim"].getStr() == sha256(readFile(dirCompile / "tests/contract_test.nim"))

      # Advance epic/skel-a with skeleton commit and verify subsequent Producer child can edit unsealed src/producer_impl.nim
      discard gitOk(repo, "fetch " & quoteShell(dirCompile) & " " & quoteShell("strand/" & tidCompile & ":epic/skel-a"))
      let tidProd = nextId("prod-impl")
      let (mProd, cProd) = doStrandNew(
        tidProd, repoDirParam = repo,
        parentBranch = "epic/skel-a",
        ownPaths = @["src/producer_impl.nim"]
      )
      check cProd == 0
      let dirProd = mProd["strand_path"].getStr()
      commitFile(dirProd, "src/producer_impl.nim", "proc buildImpl*(): string = \"implemented\"\n", "implement unsealed producer")
      let (gProd, codeProd) = doBraidGate(
        strandDirParam = dirProd,
        baseRefParam = "epic/skel-a",
        allowNoChangelog = true,
        testCmdParam = "nim check --hints:off -p:src src/producer_impl.nim"
      )
      check codeProd == 0
      check gProd["status"].getStr() == "green"

      # Concurrent child mutating sealed src/contract_api.nim STILL fails with ExitGateContractTampered (8)
      let tidBadContract = nextId("bad-contract")
      let (mBadC, cBadC) = doStrandNew(
        tidBadContract, repoDirParam = repo,
        parentBranch = "epic/skel-a",
        ownPaths = @["src/contract_api.nim"]
      )
      check cBadC == 0
      let dirBadC = mBadC["strand_path"].getStr()
      commitFile(dirBadC, "src/contract_api.nim", "proc verifyToken*(t: string): bool = false\n", "tamper sealed contract")
      let (gBadC, codeBadC) = doBraidGate(
        strandDirParam = dirBadC,
        baseRefParam = "epic/skel-a",
        allowNoChangelog = true,
        testCmdParam = "nim check --hints:off -p:src src/contract_api.nim"
      )
      check codeBadC == ExitGateContractTampered
      check gBadC["status"].getStr() == "contract_tampered"

  test "--own disjointness enforcement at vine new and gate exit 9, segment boundary safety, changelog exemption, and symlink containment":
    sandbox:
      allow(nfos.osprocPluginInstance)
      let repo = createRepo("own-repo")
      commitFile(repo, "vine.toml", """
primary_branch = "main"

[ownership]
fromcfg = ["src/cfg/**", "tests/cfg_*.nim"]
""", "add ownership config")
      commitFile(repo, "src/auth/mod.nim", "proc authOk*(): bool = true\n", "auth file")
      commitFile(repo, "src/sse/mod.nim", "proc sseOk*(): bool = true\n", "sse file")
      commitFile(repo, "src/sse_impl/mod.nim", "proc sseImplOk*(): bool = true\n", "sse_impl file")
      commitFile(repo, "src/other/mod.nim", "proc otherOk*(): bool = true\n", "other file")
      commitFile(repo, "src/cfg/mod.nim", "proc cfgOk*(): bool = true\n", "cfg file")

      # 1. Sibling overlap on same parent_branch rejected at vine new
      let tidA = nextId("auth")
      let (mA, cA) = doStrandNew(tidA, repoDirParam = repo, parentBranch = "epic/own", ownPaths = @["src/auth/*"])
      check cA == 0
      let dirA = mA["strand_path"].getStr()

      let tidOverlap = nextId("auth-dup")
      let (mOverlap, cOverlap) = doStrandNew(tidOverlap, repoDirParam = repo, parentBranch = "epic/own", ownPaths = @["src/auth/login.nim"])
      check cOverlap != 0
      check mOverlap["status"].getStr() == "ownership_conflict"

      # 2. Segment boundary safety: src/sse/ vs src/sse_impl/ is disjoint and allowed on same epic
      let tidSse = nextId("sse")
      let (mSse, cSse) = doStrandNew(tidSse, repoDirParam = repo, parentBranch = "epic/own", ownPaths = @["src/sse/"])
      check cSse == 0
      let dirSse = mSse["strand_path"].getStr()

      let tidSseImpl = nextId("sse-impl")
      let (_, cSseImpl) = doStrandNew(tidSseImpl, repoDirParam = repo, parentBranch = "epic/own", ownPaths = @["src/sse_impl/"])
      check cSseImpl == 0

      # Different parent_branch with overlapping pattern IS allowed
      let tidOtherEpic = nextId("auth-other-epic")
      let (_, cOtherEpic) = doStrandNew(tidOtherEpic, repoDirParam = repo, parentBranch = "epic/separate", ownPaths = @["src/auth/*"])
      check cOtherEpic == 0

      # WOVEN sibling does NOT conflict with new strand on same parent
      discard updateGateRedis(tidOtherEpic, "GATE_PASSED", "tok", "sha", "out")
      let wOther = weaveStrandRedis(tidOtherEpic, "merge123", "orch-test", true)
      check wOther["status"].getStr() == "OK"
      check wOther["state"].getStr() == "WOVEN"
      let tidAfterWoven = nextId("auth-after-woven")
      let (_, cAfterWoven) = doStrandNew(tidAfterWoven, repoDirParam = repo, parentBranch = "epic/separate", ownPaths = @["src/auth/login.nim"])
      check cAfterWoven == 0

      # 3. Editing src/sse_impl/mod.nim from src/sse/ strand fails ExitGateOwnershipViolation (9)
      commitFile(dirSse, "src/sse_impl/mod.nim", "proc sseImplOk*(): bool = false\n", "escape into sse_impl")
      let (gOutSse, gCodeSse) = doBraidGate(
        strandDirParam = dirSse, baseRefParam = "epic/own",
        allowNoChangelog = true, testCmdParam = "nim c --hints:off src/sse_impl/mod.nim"
      )
      check gCodeSse == ExitGateOwnershipViolation
      check gOutSse["status"].getStr() == "ownership_violation"
      check gOutSse["ownership_gate"].getStr() == "FAIL"

      # 4. In-scope edit + CHANGELOG.md edit succeeds cleanly (exit 0)
      commitFile(dirA, "src/auth/mod.nim", "proc authOk*(): bool = false\n", "edit inside owned src/auth/*")
      commitFile(dirA, "CHANGELOG.md", "# Changelog\n\n## [Unreleased]\n\n- auth update\n", "changelog allowed")
      let (gOutOk, gCodeOk) = doBraidGate(
        strandDirParam = dirA, baseRefParam = "epic/own",
        testCmdParam = "nim c --hints:off src/auth/mod.nim"
      )
      check gCodeOk == 0
      check gOutOk["status"].getStr() == "green"

      # 5. git mv rename out of owned scope fails ExitGateOwnershipViolation (9)
      discard gitOk(dirA, "mv src/auth/mod.nim src/other/moved.nim")
      discard gitOk(dirA, "commit -m " & quoteShell("rename out of scope"))
      let (gOutMv, gCodeMv) = doBraidGate(
        strandDirParam = dirA, baseRefParam = "epic/own",
        allowNoChangelog = true, testCmdParam = "nim c --hints:off src/other/moved.nim"
      )
      check gCodeMv == ExitGateOwnershipViolation
      check gOutMv["status"].getStr() == "ownership_violation"
      check gOutMv["ownership_gate"].getStr() == "FAIL"
      discard gitOk(dirA, "reset --hard HEAD~1")

      # 6. Symlink inside owned dir pointing outside repo fails ExitGateOwnershipViolation (9)
      when not defined(windows):
        createSymlink("/etc/passwd", dirA / "src/auth/evil_sym")
        discard gitOk(dirA, "add src/auth/evil_sym")
        discard gitOk(dirA, "commit -m " & quoteShell("symlink escape"))
        let (gOutSym, gCodeSym) = doBraidGate(
          strandDirParam = dirA, baseRefParam = "epic/own",
          allowNoChangelog = true, testCmdParam = "nim c --hints:off src/auth/mod.nim"
        )
        check gCodeSym == ExitGateOwnershipViolation
        check gOutSym["status"].getStr() == "ownership_violation"
        check gOutSym["ownership_gate"].getStr() == "FAIL"
        discard gitOk(dirA, "reset --hard HEAD~1")

      # 7. vine.toml [ownership] table key enforcement without explicit --own
      let (_, cCfg) = doStrandNew("fromcfg", repoDirParam = repo, parentBranch = "epic/own")
      check cCfg == 0
      let dirCfg = getStrandRedis("fromcfg")["strand_path"].getStr()
      trackedTaskIds.add("fromcfg")
      commitFile(dirCfg, "src/other/mod.nim", "proc otherOk*(): bool = false\n", "violates vine.toml ownership")
      let (gOutCfg, gCodeCfg) = doBraidGate(
        strandDirParam = dirCfg, baseRefParam = "epic/own",
        allowNoChangelog = true, testCmdParam = "nim c --hints:off src/other/mod.nim"
      )
      check gCodeCfg == ExitGateOwnershipViolation
      check gOutCfg["status"].getStr() == "ownership_violation"
      check gOutCfg["ownership_gate"].getStr() == "FAIL"

      # 8. Anti-bypass: worker registered with --own "src/auth/*" CANNOT widen ownership via gate/submit ownPathsParam
      let (gBypass, codeBypass) = doBraidGate(
        strandDirParam = dirA, baseRefParam = "epic/own",
        allowNoChangelog = true,
        ownPathsParam = @["src/other/**"],
        testCmdParam = "nim check --hints:off src/auth/mod.nim"
      )
      check codeBypass == ExitGateOwnershipViolation
      check gBypass["status"].getStr() == "ownership_violation"
      check gBypass["ownership_gate"].getStr() == "FAIL"

      let (subBypass, codeSubBypass) = doStrandSubmit(
        strandDirParam = dirA,
        authorParam = "vine-siderite-test",
        allowNoChangelog = true,
        ownPathsParam = @["src/*"],
        testCmdParam = "nim check --hints:off src/auth/mod.nim"
      )
      check codeSubBypass == ExitGateOwnershipViolation
      check subBypass["status"].getStr() == "ownership_violation"
      check parseJsonStringList(getStrandRedis(tidA), "owned_paths") == @["src/auth/*"]

      # Narrowing subset ownPathsParam IS permitted while keeping pre-registered owned_paths in Redis
      let (gSub, codeSubOk) = doBraidGate(
        strandDirParam = dirA, baseRefParam = "epic/own",
        ownPathsParam = @["src/auth/mod.nim"],
        testCmdParam = "nim check --hints:off src/auth/mod.nim"
      )
      check codeSubOk == 0
      check gSub["status"].getStr() == "green"
      check gSub["owned_paths"] == % @["src/auth/*"]

      # 9. Unregistered strand passing ad-hoc --own on gate overlapping active sibling fails ExitGateOwnershipViolation (9)
      let tidUnreg = nextId("unreg")
      let (mUnreg, cUnreg) = doStrandNew(tidUnreg, repoDirParam = repo, parentBranch = "epic/own")
      check cUnreg == 0
      let dirUnreg = mUnreg["strand_path"].getStr()
      commitFile(dirUnreg, "src/auth/mod.nim", "proc authOk*(): bool = false\n", "unregistered edit overlapping tidA")
      let (gOverlapAdhoc, codeOverlapAdhoc) = doBraidGate(
        strandDirParam = dirUnreg, baseRefParam = "epic/own",
        allowNoChangelog = true,
        ownPathsParam = @["src/auth/mod.nim"],
        testCmdParam = "nim check --hints:off src/auth/mod.nim"
      )
      check codeOverlapAdhoc == ExitGateOwnershipViolation
      check gOverlapAdhoc["status"].getStr() == "ownership_violation"
      check gOverlapAdhoc["ownership_gate"].getStr() == "FAIL"

  test "--seal detects child tampering (exit 8) and parent epic amendment staleness (exit 10 -> clears after vine sync)":
    sandbox:
      allow(nfos.osprocPluginInstance)
      let repo = createRepo("seal-repo")
      commitFile(repo, "src/contract.nim", "proc hello*(): string = \"v1\"\n", "contract v1")
      commitFile(repo, "src/impl.nim", "import contract\nproc runImpl*(): string = hello()\n", "impl v1")

      # Create parent epic branch and record H1 contract seal
      discard gitOk(repo, "branch epic/seal main")
      discard gitOk(repo, "checkout epic/seal")
      let h1 = sha256(readFile(repo / "src/contract.nim"))
      discard gitOk(repo, "checkout main")
      var hashes1 = newJObject()
      hashes1["src/contract.nim"] = %h1
      let sealRes1 = sealEpicRedis("seal-repo", "epic/seal", $hashes1, $(% @["src/contract.nim"]), "seed-skel", "0", true)
      check sealRes1["status"].getStr() == "OK"
      check sealRes1["epic"].getStr() == "epic/seal"

      let tidImpl = nextId("seal-child")
      let (mImpl, cImpl) = doStrandNew(
        tidImpl, repoDirParam = repo,
        parentBranch = "epic/seal",
        ownPaths = @["src/impl.nim"],
        sealPaths = @["src/contract.nim"]
      )
      check cImpl == 0
      let dirImpl = mImpl["strand_path"].getStr()

      # Valid edit to src/impl.nim passes when sealed file matches H1
      commitFile(dirImpl, "src/impl.nim", "import contract\nproc runImpl*(): string = hello() & \"!\"\n", "impl update")
      let (gOk, codeOk) = doBraidGate(
        strandDirParam = dirImpl, baseRefParam = "epic/seal",
        allowNoChangelog = true, testCmdParam = "nim check --hints:off -p:src src/impl.nim"
      )
      check codeOk == 0
      check gOk["status"].getStr() == "green"

      # Case A: Child modifies, renames, or deletes sealed file -> ExitGateContractTampered (8)
      commitFile(dirImpl, "src/contract.nim", "proc hello*(): string = \"tampered\"\n", "tamper sealed contract")
      let (gTamper, codeTamper) = doBraidGate(
        strandDirParam = dirImpl, baseRefParam = "epic/seal",
        allowNoChangelog = true, testCmdParam = "nim check --hints:off -p:src src/impl.nim"
      )
      check codeTamper == ExitGateContractTampered
      check gTamper["status"].getStr() == "contract_tampered"
      check gTamper["contract_gate"].getStr() == "FAIL"
      discard gitOk(dirImpl, "reset --hard HEAD~1")

      # Rename sealed file
      discard gitOk(dirImpl, "mv src/contract.nim src/impl_renamed.nim")
      discard gitOk(dirImpl, "commit -m " & quoteShell("rename sealed contract"))
      let (gTamperMv, codeTamperMv) = doBraidGate(
        strandDirParam = dirImpl, baseRefParam = "epic/seal",
        allowNoChangelog = true, testCmdParam = "nim check --hints:off -p:src src/impl.nim"
      )
      check codeTamperMv == ExitGateContractTampered
      check gTamperMv["status"].getStr() == "contract_tampered"
      check gTamperMv["contract_gate"].getStr() == "FAIL"
      discard gitOk(dirImpl, "reset --hard HEAD~1")

      # Delete sealed file
      discard gitOk(dirImpl, "rm src/contract.nim")
      discard gitOk(dirImpl, "commit -m " & quoteShell("delete sealed contract"))
      let (gTamperRm, codeTamperRm) = doBraidGate(
        strandDirParam = dirImpl, baseRefParam = "epic/seal",
        allowNoChangelog = true, testCmdParam = "nim check --hints:off -p:src src/impl.nim"
      )
      check codeTamperRm == ExitGateContractTampered
      check gTamperRm["status"].getStr() == "contract_tampered"
      check gTamperRm["contract_gate"].getStr() == "FAIL"
      discard gitOk(dirImpl, "reset --hard HEAD~1")

      # Case B: Upstream epic/seal amends contract to H2 while child still has H1 -> ExitGateStaleContract (10)
      discard gitOk(repo, "checkout epic/seal")
      commitFile(repo, "src/contract.nim", "proc hello*(): string = \"v2\"\n", "amend contract v2 on epic")
      let h2 = sha256(readFile(repo / "src/contract.nim"))
      discard gitOk(repo, "checkout main")
      var hashes2 = newJObject()
      hashes2["src/contract.nim"] = %h2
      discard sealEpicRedis("seal-repo", "epic/seal", $hashes2, $(% @["src/contract.nim"]), "seed-skel-2", "1", true)

      let (gStale, codeStale) = doBraidGate(
        strandDirParam = dirImpl, baseRefParam = "epic/seal",
        allowNoChangelog = true, testCmdParam = "nim check --hints:off -p:src src/impl.nim"
      )
      check codeStale == ExitGateStaleContract
      check gStale["status"].getStr() == "stale_contract"
      check gStale["contract_gate"].getStr() == "FAIL"

      # Running vine sync merges epic/seal (with H2) and updates sync_base in Redis -> subsequent gate passes (0)
      let (syncObj, syncCode) = doStrandSync(dirImpl, baseRefParam = "epic/seal")
      check syncCode == 0
      check syncObj["status"].getStr() == "synced"
      check syncObj["base_branch"].getStr() == "epic/seal"
      let syncedManifest = getStrandRedis(tidImpl)
      check syncedManifest["intended_merge_base"].getStr() == gitOk(repo, "rev-parse epic/seal")

      let (gAfterSync, codeAfterSync) = doBraidGate(
        strandDirParam = dirImpl, baseRefParam = "epic/seal",
        allowNoChangelog = true, testCmdParam = "nim check --hints:off -p:src src/impl.nim"
      )
      check codeAfterSync == 0
      check gAfterSync["status"].getStr() == "green"

      # CRLF/LF line-ending normalization for Windows core.autocrlf worktree checkouts
      let lfContract = "proc hello*(): string = \"v1\"\n"
      let crlfContract = "proc hello*(): string = \"v1\"\r\n"
      let tamperedCrlfContract = "proc hello*(): string = \"tampered\"\r\n"
      let lfHash = sha256(lfContract)
      let crlfHash = sha256(crlfContract)
      check matchesSealedContentHash(lfContract, lfHash) == true
      check matchesSealedContentHash(crlfContract, lfHash) == true
      check matchesSealedContentHash(lfContract, crlfHash) == true
      check matchesSealedContentHash(tamperedCrlfContract, lfHash) == false
      check matchesSealedContentHash(lfContract, "") == false

      # End-to-end Check 2 verification: core.autocrlf=true writes CRLF on disk while Redis holds LF hash h2
      discard gitOk(dirImpl, "config core.autocrlf true")
      removeFile(dirImpl / "src/contract.nim")
      discard gitOk(dirImpl, "checkout -- src/contract.nim")
      let crlfDiskContent = readFile(dirImpl / "src/contract.nim")
      check crlfDiskContent == "proc hello*(): string = \"v2\"\r\n"
      check sha256(crlfDiskContent) != h2
      let (gCrlf, codeCrlf) = doBraidGate(
        strandDirParam = dirImpl, baseRefParam = "epic/seal",
        allowNoChangelog = true, testCmdParam = "nim check --hints:off -p:src src/impl.nim"
      )
      check codeCrlf == 0
      check gCrlf["status"].getStr() == "green"

  test "Epic lifecycle: auto-created epic/* parent, live audit inspect diff, in-place weave, and Epic-to-Main gate (exit 13 -> pass 0)":
    sandbox:
      allow(nfos.osprocPluginInstance)
      let repo = createRepo("epic-repo")
      commitFile(repo, "epic_repo.nimble", """
version = "0.1.0"
author = "Vine Test"
description = "Epic integration fixture"
license = "MIT"

task test, "Run full repo tests":
  exec "nim r --hints:off -p:src tests/test_app.nim"
""", "add nimble package")
      commitFile(repo, "src/core.nim", """
proc greet*(name: string): string =
  raise newException(ValueError, "UNIMPLEMENTED_CONTRACT: greet")
""", "stub core on main")
      commitFile(repo, "src/extra.nim", "proc extra*(): string = \"init\"\n", "base extra on main")
      commitFile(repo, "src/consumer.nim", "import extra\nproc runExtra*(): string = extra()\n", "consumer of extra")
      commitFile(repo, "tests/test_app.nim", """
import std/unittest
import core
suite "app":
  test "greet":
    check greet("world") == "hello world"
""", "test core")

      let mainStartSha = gitOk(repo, "rev-parse main")

      # 1. Auto-create missing epic/greet-feature from main via vine new --parent epic/greet-feature
      let tidC1 = nextId("epic-c1")
      let (mC1, codeC1) = doStrandNew(
        tidC1, repoDirParam = repo,
        parentBranch = "epic/greet-feature",
        ownPaths = @["src/core.nim", "CHANGELOG.md"]
      )
      check codeC1 == 0
      check mC1["parent_branch"].getStr() == "epic/greet-feature"
      let dirC1 = mC1["strand_path"].getStr()
      check gitOk(repo, "rev-parse --verify epic/greet-feature") == mainStartSha
      check gitOk(dirC1, "config --get vine.parentBranch") == "epic/greet-feature"

      # Second concurrent sibling strand to test Epic unwoven block
      let tidC2 = nextId("epic-c2")
      let (mC2, codeC2) = doStrandNew(
        tidC2, repoDirParam = repo,
        parentBranch = "epic/greet-feature",
        ownPaths = @["src/extra.nim"]
      )
      check codeC2 == 0
      let dirC2 = mC2["strand_path"].getStr()

      # Implement child 1 but still check audit inspect after syncing an upstream commit on epic
      commitFile(dirC1, "src/core.nim", "proc greet*(name: string): string = \"hello \" & name\n", "implement greet")
      discard gitOk(repo, "checkout epic/greet-feature")
      commitFile(repo, "src/helper.nim", "proc helper*(): int = 1\n", "epic upstream commit")
      discard gitOk(repo, "checkout main")
      let (_, c1SyncCode) = doStrandSync(dirC1, baseRefParam = "epic/greet-feature")
      check c1SyncCode == 0

      # Submit child 1 -> audit inspect must diff against live parentBranch (not include src/helper.nim) and expose owned_paths
      let (subC1, subCode1) = doStrandSubmit(
        strandDirParam = dirC1,
        authorParam = "vine-siderite-test",
        allowNoChangelog = true
      )
      check subCode1 == 0
      check subC1["status"].getStr() == "ready_for_audit"

      let (inspObj, inspCode) = doStrandAuditInspect(strandDirParam = dirC1, taskIdParam = tidC1)
      check inspCode == 0
      check inspObj["parent_branch"].getStr() == "epic/greet-feature"
      check inspObj["owned_paths"] == % @["src/core.nim", "CHANGELOG.md"]
      let inspectedDiff = inspObj["diff"].getStr()
      check inspectedDiff.contains("src/core.nim")
      check not inspectedDiff.contains("src/helper.nim")

      # Ratify child 1 as independent auditor and weave in-place into epic/greet-feature
      let (appOut1, appCode1) = doStrandAudit(
        "approve", strandDirParam = dirC1,
        auditorParam = "vine-moose-test",
        evidenceParam = "Verified src/core.nim:greet against live epic/greet-feature diff.",
        forceParam = false
      )
      check appCode1 == 0
      check appOut1["status"].getStr() == "audit_ratified"

      # Weave child 1 into epic/greet-feature in-place while canonicalRepo remains on main
      let (wOut1, wCode1) = doBraidWeave(
        tidC1, baseRefParam = "epic/greet-feature", strandDirParam = dirC1
      )
      check wCode1 == 0
      check wOut1["status"].getStr() == "woven"
      check wOut1["base_branch"].getStr() == "epic/greet-feature"
      check gitOk(repo, "rev-parse --abbrev-ref HEAD") == "main"
      check gitOk(repo, "rev-parse main") == mainStartSha
      check gitOk(repo, "rev-parse epic/greet-feature") != mainStartSha
      let epicSealAfterChild = getEpicSealRedis("epic-repo", "epic/greet-feature")
      check epicSealAfterChild["needs_full_gate"].getStr() == "1"

      # Attempt Epic -> main while child 2 (tidC2) is still unwoven -> ExitGateEpicIntegration (13)
      let (emFail1, emCode1) = doBraidWeave(
        "epic/greet-feature", baseRefParam = "main", strandDirParam = repo
      )
      check emCode1 == ExitGateEpicIntegration
      check emFail1["status"].getStr() == "epic_integration_failed"
      check emFail1["unwoven_children"].len == 1

      # Add an UNIMPLEMENTED_CONTRACT stub in child 2, sync with epic, ratify & weave child 2 into epic -> Epic -> main MUST fail (13) even with --test-command "true"
      commitFile(dirC2, "src/extra.nim", "proc extra*(): string = \"UNIMPLEMENTED_CONTRACT\"\n", "leftover stub")
      let (_, c2SyncCode) = doStrandSync(dirC2, baseRefParam = "epic/greet-feature")
      check c2SyncCode == 0
      let (_, subCode2) = doStrandSubmit(
        strandDirParam = dirC2, authorParam = "vine-siderite-test",
        allowNoChangelog = true, testCmdParam = "nim check --hints:off src/extra.nim"
      )
      check subCode2 == 0
      discard doStrandAuditInspect(strandDirParam = dirC2, taskIdParam = tidC2)
      discard doStrandAudit(
        "approve", strandDirParam = dirC2,
        auditorParam = "vine-moose-test",
        evidenceParam = "Verified src/extra.nim compiles cleanly in isolation."
      )
      let (_, wCode2) = doBraidWeave(
        tidC2, baseRefParam = "epic/greet-feature", strandDirParam = dirC2,
        testCmdParam = "nim check --hints:off src/extra.nim"
      )
      check wCode2 == 0

      let (emFailStub, emCodeStub) = doBraidWeave(
        "epic/greet-feature", baseRefParam = "main", strandDirParam = repo,
        allowNoTests = true, testCmdParam = "true"
      )
      check emCodeStub == ExitGateEpicIntegration
      check emFailStub["message"].getStr().contains("UNIMPLEMENTED_CONTRACT")
      check emFailStub["message"].getStr().contains("src/extra.nim")

      # Fix epic stub directly on epic/greet-feature, first with failing test -> exit 13 (even with --allow-no-tests / --test-command true)
      discard gitOk(repo, "checkout epic/greet-feature")
      commitFile(repo, "src/extra.nim", "proc extra*(): string = \"broken\"\n", "remove marker but wrong test behavior")
      commitFile(repo, "tests/test_app.nim", """
import std/unittest
import core, extra
suite "app":
  test "greet and extra":
    check greet("world") == "hello world"
    check extra() == "fixed"
""", "full integration assertion fails")
      discard gitOk(repo, "checkout main")

      let (emFailSuite, emCodeSuite) = doBraidWeave(
        "epic/greet-feature", baseRefParam = "main", strandDirParam = repo,
        allowNoTests = true, testCmdParam = "true"
      )
      check emCodeSuite == ExitGateEpicIntegration
      check emFailSuite["test_command"].getStr() == "nimble test"

      # Now fix full suite on epic/greet-feature -> Epic -> main succeeds (0), fast-forwards main, clears needs_full_gate, keeps repo intact!
      discard gitOk(repo, "checkout epic/greet-feature")
      commitFile(repo, "src/extra.nim", "proc extra*(): string = \"fixed\"\n", "fix full integration")
      discard gitOk(repo, "checkout main")

      let (emPass, emCodePass) = doBraidWeave(
        "epic/greet-feature", baseRefParam = "main", strandDirParam = repo
      )
      check emCodePass == 0
      check emPass["status"].getStr() == "woven"
      check emPass["base_branch"].getStr() == "main"
      check dirExists(repo)
      check gitOk(repo, "rev-parse main") == gitOk(repo, "rev-parse epic/greet-feature")
      let epicSealCleared = getEpicSealRedis("epic-repo", "epic/greet-feature")
      check epicSealCleared["needs_full_gate"].getStr() == "0"

  test "Epic-to-main static marker check skips test paths while rejecting production stubs":
    sandbox:
      allow(nfos.osprocPluginInstance)
      # Unit checks for isTestFilePath
      check isTestFilePath("tests/contract_ast_edit.nim") == true
      check isTestFilePath("pkg/tests/foo.nim") == true
      check isTestFilePath("src/__tests__/a.ts") == true
      check isTestFilePath("pkg/foo_test.go") == true
      check isTestFilePath("src/foo.spec.ts") == true
      check isTestFilePath("tests/test_bar.py") == true
      check isTestFilePath("src/eek/ast_edit.nim") == false
      check isTestFilePath("src/contest.nim") == false
      check isTestFilePath("src/latest.nim") == false
      check isTestFilePath("src/contract.nim") == false
      check isTestFilePath("scripts/strand.lua") == false

      # End-to-end epic-to-main weave with sealed contract test referencing UNIMPLEMENTED_CONTRACT
      let repo = createRepo("epic-test-marker-repo")
      commitFile(repo, "vine.toml", """
primary_branch = "main"

[verification]
test_command = "nim r --hints:off -p:src tests/contract_edit.nim"
""", "add vine.toml")
      commitFile(repo, "src/edit.nim", "proc applyEdit*(): string = \"init\"\n", "base edit")
      commitFile(repo, "src/extra.nim", "proc extraOp*(): string = \"ok\"\n", "base extra")

      discard gitOk(repo, "checkout -b epic/test-marker-guard")
      commitFile(repo, "src/edit.nim", "proc applyEdit*(): string = \"done\"\n", "implement edit")
      commitFile(repo, "tests/contract_edit.nim", """
import std/[unittest, strutils]
import edit

proc callGuarded(): string =
  try:
    result = applyEdit()
  except ValueError as e:
    if "UNIMPLEMENTED_CONTRACT" in e.msg:
      raise e
    raise e

suite "contract edit":
  test "applyEdit":
    check callGuarded() == "done"
""", "sealed contract test referencing marker")
      commitFile(repo, "src/extra.nim", "proc extraOp*(): string = \"UNIMPLEMENTED_CONTRACT\"\n", "leftover production stub")
      discard gitOk(repo, "checkout main")

      var sealedHashes = newJObject()
      sealedHashes["tests/contract_edit.nim"] = %sha256(gitOk(repo, "show epic/test-marker-guard:tests/contract_edit.nim") & "\n")
      discard sealEpicRedis("epic-test-marker-repo", "epic/test-marker-guard", $sealedHashes, $(% @["tests/contract_edit.nim"]), "skel-1", "1", true)

      # Negative control: leftover marker in production src/extra.nim fails with ExitGateEpicIntegration (13) and names src/extra.nim
      let (emProdFail, codeProdFail) = doBraidWeave(
        "epic/test-marker-guard", baseRefParam = "main", strandDirParam = repo
      )
      check codeProdFail == ExitGateEpicIntegration
      check emProdFail["status"].getStr() == "epic_integration_failed"
      check emProdFail["message"].getStr().contains("UNIMPLEMENTED_CONTRACT")
      check emProdFail["message"].getStr().contains("src/extra.nim")

      # Removing production stub while keeping UNIMPLEMENTED_CONTRACT guard in sealed tests/contract_edit.nim succeeds
      discard gitOk(repo, "checkout epic/test-marker-guard")
      commitFile(repo, "src/extra.nim", "proc extraOp*(): string = \"implemented\"\n", "remove production stub")
      discard gitOk(repo, "checkout main")

      let (emPass, codePass) = doBraidWeave(
        "epic/test-marker-guard", baseRefParam = "main", strandDirParam = repo
      )
      check codePass == 0
      check emPass["status"].getStr() == "woven"
      check gitOk(repo, "rev-parse main") == gitOk(repo, "rev-parse epic/test-marker-guard")

  test "Epic-to-trunk honors custom primary_branch = trunk, evalDir vine.toml [verification].test_command, and custom contract_primitives":
    sandbox:
      allow(nfos.osprocPluginInstance)
      let repo = testTmpDir / "repos" / "trunk-repo"
      trackedProjects.add("trunk-repo")
      createDir(repo)
      discard gitOk(repo, "init -b trunk")
      discard gitOk(repo, "config user.email " & quoteShell("vine-test@example.com"))
      discard gitOk(repo, "config user.name " & quoteShell("Vine Test"))
      writeFile(repo / "README.md", "# Trunk Repo\n")
      writeFile(repo / "CHANGELOG.md", "# Changelog\n\n## [Unreleased]\n\n")
      # Heuristic marker pyproject.toml exists, but vine.toml [verification].test_command MUST take precedence!
      writeFile(repo / "pyproject.toml", "[project]\nname = \"trunk-repo\"\n")
      writeFile(repo / "vine.toml", """
primary_branch = "trunk"
""")
      createDir(repo / "src")
      createDir(repo / "tests")
      writeFile(repo / "src" / "feature.nim", "proc featureVal*(): string = \"init\"\n")
      writeFile(repo / "tests" / "custom_suite.nim", """
import std/unittest
import feature
suite "custom":
  test "feature":
    check featureVal() == "ready"
""")
      discard gitOk(repo, "add -A")
      discard gitOk(repo, "commit -m " & quoteShell("init trunk"))

      let tidTrunk = nextId("trunk-child")
      let (mTrunk, cTrunk) = doStrandNew(
        tidTrunk, repoDirParam = repo,
        parentBranch = "epic/trunk-feature",
        ownPaths = @["src/feature.nim"]
      )
      check cTrunk == 0
      check mTrunk["parent_branch"].getStr() == "epic/trunk-feature"

      # Mark child woven so Epic-to-Trunk proceeds cleanly through evalDir config + diff/test checks
      discard updateGateRedis(tidTrunk, "GATE_PASSED", "tok", "sha", "out")
      let wTrunkChild = weaveStrandRedis(tidTrunk, "sha", "orch-test", true)
      check wTrunkChild["status"].getStr() == "OK"

      # Case 1: evalDir adds [verification].test_command & [contracts].contract_primitives on epic/trunk-feature;
      # custom marker remaining on epic/trunk-feature rejects epic -> trunk with ExitGateEpicIntegration (13)
      discard gitOk(repo, "checkout epic/trunk-feature")
      commitFile(repo, "vine.toml", """
primary_branch = "trunk"

[verification]
test_command = "nim r --hints:off -p:src tests/custom_suite.nim"

[contracts]
contract_primitives = ["UNIMPLEMENTED_CONTRACT", "CUSTOM_CONTRACT_STUB"]
""", "configure evalDir verification and contract primitives on epic")
      commitFile(repo, "src/feature.nim", "proc featureVal*(): string = \"CUSTOM_CONTRACT_STUB\"\n", "custom marker stub")
      discard gitOk(repo, "checkout trunk")
      let (emCustomStub, codeCustomStub) = doBraidWeave(
        "epic/trunk-feature", baseRefParam = "trunk", strandDirParam = repo,
        allowNoTests = true, testCmdParam = "true"
      )
      check codeCustomStub == ExitGateEpicIntegration
      check emCustomStub["contract_primitives"] == % @["UNIMPLEMENTED_CONTRACT", "CUSTOM_CONTRACT_STUB"]

      # Case 2: Removing marker while tests/custom_suite.nim still fails rejects with ExitGateEpicIntegration (13) running evalDir test_command (NOT uv run pytest)
      discard gitOk(repo, "checkout epic/trunk-feature")
      commitFile(repo, "src/feature.nim", "proc featureVal*(): string = \"not-ready\"\n", "wrong value")
      discard gitOk(repo, "checkout trunk")
      let (emFailCustomCmd, codeFailCustomCmd) = doBraidWeave(
        "epic/trunk-feature", baseRefParam = "trunk", strandDirParam = repo,
        allowNoTests = true, testCmdParam = "true"
      )
      check codeFailCustomCmd == ExitGateEpicIntegration
      check emFailCustomCmd["test_command"].getStr() == "nim r --hints:off -p:src tests/custom_suite.nim"

      # Case 3: Fixing src/feature.nim passes evalDir's custom test_command and fast-forwards trunk
      discard gitOk(repo, "checkout epic/trunk-feature")
      commitFile(repo, "src/feature.nim", "proc featureVal*(): string = \"ready\"\n", "implement ready")
      discard gitOk(repo, "checkout trunk")
      let (emPassTrunk, codePassTrunk) = doBraidWeave(
        "epic/trunk-feature", baseRefParam = "trunk", strandDirParam = repo
      )
      check codePassTrunk == 0
      check emPassTrunk["status"].getStr() == "woven"
      check emPassTrunk["base_branch"].getStr() == "trunk"
      check gitOk(repo, "rev-parse trunk") == gitOk(repo, "rev-parse epic/trunk-feature")

  test "Epic-to-trunk weave honors --timeout, VINE_TEST_TIMEOUT fallback, VINE_GATE_TIMEOUT precedence, and CLI help":
    sandbox:
      allow(nfos.osprocPluginInstance)
      let helpRes = runVineInProcess(["weave", "--help"])
      check helpRes.code == 0
      check helpRes.outStr.contains("--timeout")
      check helpRes.outStr.contains("-t")

      let repo = createRepo("epic-timeout-repo")
      writeFile(repo / "vine.toml", """
[verification]
test_command = "sleep 1"
""")
      discard gitOk(repo, "add vine.toml")
      discard gitOk(repo, "commit -m " & quoteShell("add slow test_command"))

      let tidTimeout1 = nextId("timeout-c1")
      let (_, cT1) = doStrandNew(
        tidTimeout1, repoDirParam = repo,
        parentBranch = "epic/timeout-feature",
        ownPaths = @["src/timeout_feature.nim"]
      )
      check cT1 == 0
      discard updateGateRedis(tidTimeout1, "GATE_PASSED", "tok", "sha", "out")
      let wT1 = weaveStrandRedis(tidTimeout1, "sha", "orch-test", true)
      check wT1["status"].getStr() == "OK"

      discard gitOk(repo, "checkout epic/timeout-feature")
      commitFile(repo, "src/timeout_feature.nim", "proc val*(): int = 1\n", "feature commit 1")
      discard gitOk(repo, "checkout main")

      let hadGateTimeout = existsEnv("VINE_GATE_TIMEOUT")
      let origGateTimeout = getEnv("VINE_GATE_TIMEOUT", "")
      let hadTestTimeout = existsEnv("VINE_TEST_TIMEOUT")
      let origTestTimeout = getEnv("VINE_TEST_TIMEOUT", "")
      defer:
        if hadGateTimeout: putEnv("VINE_GATE_TIMEOUT", origGateTimeout)
        else: delEnv("VINE_GATE_TIMEOUT")
        if hadTestTimeout: putEnv("VINE_TEST_TIMEOUT", origTestTimeout)
        else: delEnv("VINE_TEST_TIMEOUT")

      delEnv("VINE_GATE_TIMEOUT")
      delEnv("VINE_TEST_TIMEOUT")

      # Negative control: explicit CLI timeout 0.5s trips on 1s sleep command
      let (failCli, codeFailCli) = doBraidWeave(
        "epic/timeout-feature", baseRefParam = "main", strandDirParam = repo,
        timeoutSecParam = 0.5
      )
      check codeFailCli == ExitGateEpicIntegration
      check failCli["status"].getStr() == "epic_integration_failed"
      check failCli["timeout_sec"].getFloat() == 0.5
      check failCli["message"].getStr().contains("timeout after 0.5s")

      # Env fallback: VINE_TEST_TIMEOUT applies when VINE_GATE_TIMEOUT is unset
      putEnv("VINE_TEST_TIMEOUT", "0.3")
      let (failEnvFallback, codeEnvFallback) = doBraidWeave(
        "epic/timeout-feature", baseRefParam = "main", strandDirParam = repo
      )
      check codeEnvFallback == ExitGateEpicIntegration
      check failEnvFallback["timeout_sec"].getFloat() == 0.3

      # Env precedence: VINE_GATE_TIMEOUT overrides VINE_TEST_TIMEOUT
      putEnv("VINE_GATE_TIMEOUT", "0.4")
      let (failEnvPrec, codeEnvPrec) = doBraidWeave(
        "epic/timeout-feature", baseRefParam = "main", strandDirParam = repo
      )
      check codeEnvPrec == ExitGateEpicIntegration
      check failEnvPrec["timeout_sec"].getFloat() == 0.4

      # Positive control 1: CLI timeoutSecParam = 30.0 overrides smaller env timeouts and succeeds
      let (passCli, codePassCli) = doBraidWeave(
        "epic/timeout-feature", baseRefParam = "main", strandDirParam = repo,
        timeoutSecParam = 30.0
      )
      check codePassCli == 0
      check passCli["status"].getStr() == "woven"

      # Positive control 2: VINE_TEST_TIMEOUT = 30 allows epic integration weave to succeed
      let tidTimeout2 = nextId("timeout-c2")
      let (_, cT2) = doStrandNew(
        tidTimeout2, repoDirParam = repo,
        parentBranch = "epic/timeout-env",
        ownPaths = @["src/timeout_env.nim"]
      )
      check cT2 == 0
      discard updateGateRedis(tidTimeout2, "GATE_PASSED", "tok", "sha", "out")
      let wT2 = weaveStrandRedis(tidTimeout2, "sha", "orch-test", true)
      check wT2["status"].getStr() == "OK"

      discard gitOk(repo, "checkout epic/timeout-env")
      commitFile(repo, "src/timeout_env.nim", "proc envVal*(): int = 2\n", "feature commit 2")
      discard gitOk(repo, "checkout main")

      delEnv("VINE_GATE_TIMEOUT")
      putEnv("VINE_TEST_TIMEOUT", "30")
      let (passEnv, codePassEnv) = doBraidWeave(
        "epic/timeout-env", baseRefParam = "main", strandDirParam = repo
      )
      check codePassEnv == 0
      check passEnv["status"].getStr() == "woven"

  test "scripts/strand.lua live Redis compatibility: 6-arg submit, 9-arg create, partial-hash mirroring, and clustered {tag} safety":
    if not isRedisAvailable():
      skip()
    else:
      let compatId = nextId("lua-compat")
      let rhizoCompatPrefix = "rhizo_cg_" & $getCurrentProcessId() & ":"
      let luaArgs9 = [
        "EVAL", strandLuaScript, "0", rhizoCompatPrefix, "create",
        compatId, "lua-proj", "/tmp/compat", "strand/" & compatId, "main", "deadbeef", "worker-x", "worker-x", "orch-x"
      ]
      let cRes = executeRawRedis(luaArgs9)
      check cRes != nil
      check cRes.kind == JObject
      check cRes["status"].getStr() == "OK"
      check cRes["state"].getStr() == "PROVISIONED"

      # Check mirror into vine:strand:<id> for non-clustered prefix
      let vineMirrored = executeRawRedis(["HGET", "vine:strand:" & compatId, "state"])
      check vineMirrored != nil
      check vineMirrored.getStr() == "PROVISIONED"

      # Legacy 6-arg submit signature remains intact: (strand_id, gate_token, author, author_pubkey, merge_tree_sha, head_commit)
      let sRes = executeRawRedis([
        "EVAL", strandLuaScript, "0", rhizoCompatPrefix, "submit",
        compatId, "gate5678", "worker-x", "worker-x", "tree1234", "head5678"
      ])
      check sRes != nil
      check sRes.kind == JObject
      check sRes["status"].getStr() == "OK"
      check sRes["state"].getStr() == "SUBMITTED"
      check sRes["gate_token"].getStr() == "gate5678"
      let subM = executeRawRedis(["HGET", rhizoCompatPrefix & "strand:" & compatId, "merge_tree_sha"])
      check subM.getStr() == "tree1234"

      # Simulate Rhizo writing audit_ticket_hash before Lua runs under prefixed key
      let partialId = nextId("partial-hash")
      let customPrefix = "custom_cg_" & $getCurrentProcessId() & ":"
      discard executeRawRedis([
        "EVAL", strandLuaScript, "0", "vine:", "create",
        partialId, "lua-proj", "/tmp/p", "strand/" & partialId, "main", "deadbeef", "w1", "w1", "o1"
      ])
      discard executeRawRedis(["HSET", customPrefix & "strand:" & partialId, "audit_ticket_hash:aud1", "abcd1234abcd1234"])
      let gPartial = executeRawRedis(["EVAL", strandLuaScript, "0", customPrefix, "get", partialId])
      check gPartial != nil
      check gPartial.kind == JObject
      check gPartial["status"].getStr() == "OK"
      check gPartial["strand"]["state"].getStr() == "PROVISIONED"
      check gPartial["strand"]["audit_ticket_hash:aud1"].getStr() == "abcd1234abcd1234"

      # Clustered hash-tag prefix must NOT cross-prefix mirror (avoid CROSSSLOT in Redis Cluster)
      let clusterId = nextId("cluster-tag")
      let clusterPrefix = "{test_cg_cluster" & $getCurrentProcessId() & "}:"
      let clRes = executeRawRedis([
        "EVAL", strandLuaScript, "0", clusterPrefix, "create",
        clusterId, "lua-proj", "/tmp/cl", "strand/" & clusterId, "main", "deadbeef", "w2", "w2", "o2"
      ])
      check clRes != nil
      check clRes.kind == JObject
      check clRes["status"].getStr() == "OK"
      check clRes["state"].getStr() == "PROVISIONED"
      let shouldNotMirror = executeRawRedis(["EXISTS", "vine:strand:" & clusterId])
      check shouldNotMirror.getInt() == 0

      cleanupRedisKeyPattern(rhizoCompatPrefix & "*")
      cleanupRedisKeyPattern(customPrefix & "*")
      cleanupRedisKeyPattern(clusterPrefix & "*")

  test "scripts/strand.lua monitor pub/sub emits events:monitor JSON on create, reject, and weave":
    if not isRedisAvailable():
      skip()
    else:
      let cfg = loadRedisConfig()
      let monPrefix = "test_mon_cg_" & $getCurrentProcessId() & ":"
      let monChannel = monPrefix & "events:monitor"
      let monId = nextId("lua-mon")
      var subSock = newSocket()
      defer:
        try: subSock.close()
        except CatchableError: discard
        cleanupRedisKeyPattern(monPrefix & "*")
      subSock.connect(cfg.host, cfg.port, cfg.timeoutMs)
      if cfg.password.len > 0:
        subSock.send(formatRespCommand(["AUTH", cfg.password]))
        discard subSock.readRespResponse(cfg.timeoutMs)
      subSock.send(formatRespCommand(["SUBSCRIBE", monChannel]))
      let subAck = subSock.readRespResponse(cfg.timeoutMs)
      check subAck != nil
      check subAck.kind == JArray
      check subAck.len == 3
      check subAck[0].getStr() == "subscribe"

      proc readMonitorEvent(s: Socket, chan: string, timeoutMs: int): JsonNode =
        let msg = s.readRespResponse(timeoutMs)
        check msg != nil
        check msg.kind == JArray
        check msg.len == 3
        check msg[0].getStr() == "message"
        check msg[1].getStr() == chan
        if msg[2].kind == JString:
          return parseJson(msg[2].getStr())
        return msg[2]

      let cRes = executeRawRedis([
        "EVAL", strandLuaScript, "0", monPrefix, "create",
        monId, "mon-proj", "/tmp/mon", "strand/" & monId, "main", "deadbeef", "worker-m", "worker-m", "orch-m"
      ])
      check cRes != nil and cRes.kind == JObject
      check cRes["status"].getStr() == "OK"
      let evCreate = readMonitorEvent(subSock, monChannel, cfg.timeoutMs)
      check evCreate == %*{
        "domain": "strand",
        "action": "create",
        "id": monId,
        "project": "mon-proj",
        "state": "PROVISIONED"
      }

      let s1Res = executeRawRedis([
        "EVAL", strandLuaScript, "0", monPrefix, "submit",
        monId, "gate-m1", "worker-m", "worker-m", "tree-m1", "head-m1"
      ])
      check s1Res != nil and s1Res.kind == JObject
      check s1Res["status"].getStr() == "OK"
      let evSub1 = readMonitorEvent(subSock, monChannel, cfg.timeoutMs)
      check evSub1["action"].getStr() == "submit"

      let rejRes = executeRawRedis([
        "EVAL", strandLuaScript, "0", monPrefix, "reject",
        monId, "auditor-m", "auditor-m", "needs fix", "notes", "", "1", "deadbeef"
      ])
      check rejRes != nil and rejRes.kind == JObject
      check rejRes["status"].getStr() == "OK"
      let evReject = readMonitorEvent(subSock, monChannel, cfg.timeoutMs)
      check evReject == %*{
        "domain": "strand",
        "action": "reject",
        "id": monId,
        "project": "mon-proj",
        "state": "REJECTED"
      }

      let s2Res = executeRawRedis([
        "EVAL", strandLuaScript, "0", monPrefix, "submit",
        monId, "gate-m2", "worker-m", "worker-m", "tree-m2", "head-m2"
      ])
      check s2Res != nil and s2Res.kind == JObject
      check s2Res["status"].getStr() == "OK"
      let evSub2 = readMonitorEvent(subSock, monChannel, cfg.timeoutMs)
      check evSub2["action"].getStr() == "submit"

      let wRes = executeRawRedis([
        "EVAL", strandLuaScript, "0", monPrefix, "weave",
        monId, "merge-m1", "orch-m", "1"
      ])
      check wRes != nil and wRes.kind == JObject
      check wRes["status"].getStr() == "OK"
      let evWeave = readMonitorEvent(subSock, monChannel, cfg.timeoutMs)
      check evWeave == %*{
        "domain": "strand",
        "action": "weave",
        "id": monId,
        "project": "mon-proj",
        "state": "WOVEN"
      }

  test "Tiered [verification] epic_test_command, VINE_EPIC_TEST_COMMAND override, fallback, and epic memoization":
    sandbox:
      allow(nfos.osprocPluginInstance)
      let origEpicCmdEnv = getEnv("VINE_EPIC_TEST_COMMAND")
      defer:
        if origEpicCmdEnv.len > 0: putEnv("VINE_EPIC_TEST_COMMAND", origEpicCmdEnv)
        else: delEnv("VINE_EPIC_TEST_COMMAND")
      delEnv("VINE_EPIC_TEST_COMMAND")

      proc countLines(p: string): int =
        if not fileExists(p): return 0
        for ln in readFile(p).splitLines():
          if ln.strip().len > 0: inc result

      let repo = createRepo("tiered-epic-repo")
      let fastLog = testTmpDir / "tiered_fast.log"
      let fullLog = testTmpDir / "tiered_full.log"
      let envLog = testTmpDir / "tiered_env.log"
      let fastCmd = "sh -c " & quoteShell("echo fast >> " & quoteShell(fastLog))
      let fullCmd = "sh -c " & quoteShell("echo full >> " & quoteShell(fullLog))
      let envCmd = "sh -c " & quoteShell("echo env >> " & quoteShell(envLog))

      commitFile(repo, "src/app.txt", "base\n", "add base app file")
      commitFile(repo, "vine.toml",
        "[project]\nprimary_branch = \"main\"\n\n" &
        "[verification]\n" &
        "test_command = " & escapeJson(fastCmd) & "\n" &
        "epic_test_command = " & escapeJson(fullCmd) & "\n",
        "configure tiered verification")

      let cfg = loadVineConfig(startDir = repo)
      check cfg.testCommand == fastCmd
      check cfg.epicTestCommand == fullCmd

      setCurrentDir(repo)
      let showRes = runVineInProcess(["config", "show"])
      check showRes.code == 0
      let showJson = parseJson(showRes.outStr)
      check showJson["test_command"].getStr() == fastCmd
      check showJson["epic_test_command"].getStr() == fullCmd

      # 1. Child strand on epic/tiered-a runs fast test_command, while epic/tiered-a -> main runs epic_test_command
      let childId = nextId("tiered-child")
      let (sRes, sCode) = doStrandNew(
        taskId = childId,
        repoDirParam = repo,
        forceWorktree = true,
        parentBranch = "epic/tiered-a",
        workerParam = "worker-tiered"
      )
      check sCode == 0
      let childDir = sRes["strand_path"].getStr()
      commitFile(childDir, "src/app.txt", "hello\n", "update feature")
      commitFile(childDir, "CHANGELOG.md", "# Changelog\n\n## [Unreleased]\n- Add feature\n", "update changelog")

      let (gRes, gCode) = doBraidGate(
        branchParam = "strand/" & childId,
        baseRefParam = "epic/tiered-a",
        strandDirParam = childDir
      )
      check gCode == 0
      check countLines(fastLog) == 1
      check countLines(fullLog) == 0

      let (wChildRes, wChildCode) = doBraidWeave(
        branchParam = "strand/" & childId,
        baseRefParam = "epic/tiered-a",
        strandDirParam = childDir,
        allowUnaudited = true,
        noNotify = true
      )
      check wChildCode == 0
      check wChildRes["status"].getStr() == "woven"

      let (wEpicRes, wEpicCode) = doBraidWeave(
        branchParam = "epic/tiered-a",
        baseRefParam = "main",
        strandDirParam = repo,
        noNotify = true
      )
      check wEpicCode == 0
      check wEpicRes["status"].getStr() == "woven"
      check countLines(fastLog) == 1
      check countLines(fullLog) == 1

      # Verify epic verification metadata was persisted
      let epicSeal = getEpicSealRedis("tiered-epic-repo", "epic/tiered-a")
      check epicSeal != nil
      check epicSeal["status"].getStr() == "OK"
      check epicSeal["last_verified_test_command"].getStr() == fullCmd
      check epicSeal["last_verified_tree_sha"].getStr().len > 0

      # Re-weaving identical epic tree hits memoization (fullLog stays 1), while forceRetest re-runs (fullLog == 2)
      let (wEpicMemoRes, wEpicMemoCode) = doBraidWeave(
        branchParam = "epic/tiered-a",
        baseRefParam = "main",
        strandDirParam = repo,
        noNotify = true
      )
      check wEpicMemoCode == 0
      check wEpicMemoRes.getOrDefault("key2_memoized").getBool(false) == true
      check countLines(fullLog) == 1

      let (wEpicForceRes, wEpicForceCode) = doBraidWeave(
        branchParam = "epic/tiered-a",
        baseRefParam = "main",
        strandDirParam = repo,
        noNotify = true,
        forceRetest = true
      )
      check wEpicForceCode == 0
      check not wEpicForceRes.getOrDefault("key2_memoized").getBool(false)
      check countLines(fullLog) == 2

      # 2. VINE_EPIC_TEST_COMMAND overrides [verification].epic_test_command
      putEnv("VINE_EPIC_TEST_COMMAND", envCmd)
      let cfgEnv = loadVineConfig(startDir = repo)
      check cfgEnv.epicTestCommand == envCmd

      let childEnvId = nextId("tiered-env")
      let (sEnvRes, sEnvCode) = doStrandNew(
        taskId = childEnvId,
        repoDirParam = repo,
        forceWorktree = true,
        parentBranch = "epic/tiered-env",
        workerParam = "worker-tiered"
      )
      check sEnvCode == 0
      let childEnvDir = sEnvRes["strand_path"].getStr()
      commitFile(childEnvDir, "src/app.txt", "env\n", "update env feature")
      commitFile(childEnvDir, "CHANGELOG.md", "# Changelog\n\n## [Unreleased]\n- Add env feature\n", "update changelog")
      let (_, wChildEnvCode) = doBraidWeave(
        branchParam = "strand/" & childEnvId,
        baseRefParam = "epic/tiered-env",
        strandDirParam = childEnvDir,
        allowUnaudited = true,
        noNotify = true
      )
      check wChildEnvCode == 0

      let (wEpicEnvRes, wEpicEnvCode) = doBraidWeave(
        branchParam = "epic/tiered-env",
        baseRefParam = "main",
        strandDirParam = repo,
        noNotify = true
      )
      check wEpicEnvCode == 0
      check wEpicEnvRes["status"].getStr() == "woven"
      check countLines(envLog) == 1
      delEnv("VINE_EPIC_TEST_COMMAND")

      # 3. Fallback when epic_test_command is unset runs test_command
      let fbRepo = createRepo("tiered-fallback-repo")
      let fbLog = testTmpDir / "tiered_fallback.log"
      let fbCmd = "sh -c " & quoteShell("echo fallback >> " & quoteShell(fbLog))
      commitFile(fbRepo, "src/app.txt", "base\n", "add base app file")
      commitFile(fbRepo, "vine.toml",
        "[project]\nprimary_branch = \"main\"\n\n" &
        "[verification]\n" &
        "test_command = " & escapeJson(fbCmd) & "\n",
        "configure fallback test_command only")

      let fbChildId = nextId("tiered-fb")
      let (sFbRes, sFbCode) = doStrandNew(
        taskId = fbChildId,
        repoDirParam = fbRepo,
        forceWorktree = true,
        parentBranch = "epic/tiered-fb",
        workerParam = "worker-tiered"
      )
      check sFbCode == 0
      let fbChildDir = sFbRes["strand_path"].getStr()
      commitFile(fbChildDir, "src/app.txt", "fb\n", "update fb feature")
      commitFile(fbChildDir, "CHANGELOG.md", "# Changelog\n\n## [Unreleased]\n- Add fb feature\n", "update changelog")
      let (_, wFbChildCode) = doBraidWeave(
        branchParam = "strand/" & fbChildId,
        baseRefParam = "epic/tiered-fb",
        strandDirParam = fbChildDir,
        allowUnaudited = true,
        noNotify = true
      )
      check wFbChildCode == 0
      check countLines(fbLog) == 1

      let (wFbEpicRes, wFbEpicCode) = doBraidWeave(
        branchParam = "epic/tiered-fb",
        baseRefParam = "main",
        strandDirParam = fbRepo,
        noNotify = true
      )
      check wFbEpicCode == 0
      check wFbEpicRes["status"].getStr() == "woven"
      check countLines(fbLog) == 2

  test "--amend-contract allows intentional sealed edits, surfaces audit callout, clears on re-submit, refreshes epic sealed_hashes, and rejects --skeleton":
    sandbox:
      allow(nfos.osprocPluginInstance)
      let origJournalEnv = getEnv("GARDEN_JOURNAL_PATH")
      let testJournalPath = testTmpDir / "amend_contract_journal.jsonl"
      putEnv("GARDEN_JOURNAL_PATH", testJournalPath)
      defer:
        if origJournalEnv.len > 0: putEnv("GARDEN_JOURNAL_PATH", origJournalEnv)
        else: delEnv("GARDEN_JOURNAL_PATH")

      let repo = createRepo("amend-contract-repo")
      commitFile(repo, "vine.toml", """
primary_branch = "main"

[contracts]
sealed_paths = ["src/contract.nim", "src/contract_b.nim"]
""", "configure sealed paths")
      commitFile(repo, "src/contract.nim", "proc contractVal*(): int = 189\n", "contract a v1")
      commitFile(repo, "src/contract_b.nim", "proc contractB*(): int = 1\n", "contract b v1")
      commitFile(repo, "src/consumer.nim", "import contract, contract_b\nproc run*(): int = contractVal() + contractB()\n", "consumer")

      let tidMain = nextId("amend-main")
      let (mMain, cMain) = doStrandNew(tidMain, repoDirParam = repo, parentBranch = "main")
      check cMain == 0
      let dirMain = mMain["strand_path"].getStr()
      commitFile(dirMain, "src/contract.nim", "proc contractVal*(): int = 190\n", "update sealed contract to 190")
      commitFile(dirMain, "CHANGELOG.md", "# Changelog\n\n## [Unreleased]\n\n- Update contract constant\n", "changelog")

      # 1. Mutual exclusion: --skeleton and --amend-contract fail cleanly (direct & CLI)
      let (mutGateRes, mutGateCode) = doBraidGate(
        strandDirParam = dirMain,
        baseRefParam = "main",
        isSkeleton = true,
        amendContract = true,
        testCmdParam = "nim check --hints:off -p:src src/consumer.nim"
      )
      check mutGateCode == 2
      check mutGateRes["status"].getStr() == "error"
      check mutGateRes["error"].getStr().contains("mutually exclusive")

      let (mutSubRes, mutSubCode) = doStrandSubmit(
        strandDirParam = dirMain,
        authorParam = "vine-siderite-test",
        isSkeleton = true,
        amendContract = true,
        noNotify = true,
        testCmdParam = "nim check --hints:off -p:src src/consumer.nim"
      )
      check mutSubCode == 2
      check mutSubRes["status"].getStr() == "error"

      setCurrentDir(dirMain)
      let cliMutRes = runVineInProcess(["submit", "--author", "vine-siderite-test", "--skeleton", "--amend-contract", "--no-notify"])
      check cliMutRes.code == 2
      check cliMutRes.errStr.contains("mutually exclusive")

      # 2. Default preserved: editing sealed_paths without --amend-contract fails ExitGateContractTampered (8)
      let (gDefault, codeDefault) = doBraidGate(
        strandDirParam = dirMain,
        baseRefParam = "main",
        testCmdParam = "nim check --hints:off -p:src src/consumer.nim"
      )
      check codeDefault == ExitGateContractTampered
      check gDefault["status"].getStr() == "contract_tampered"
      check gDefault["contract_gate"].getStr() == "FAIL"

      # 3. Positive control: same edit with --amend-contract passes gate & submit, stamps metadata, callout, notification, report, and journal
      let (gAmend, codeAmend) = doBraidGate(
        strandDirParam = dirMain,
        baseRefParam = "main",
        amendContract = true,
        testCmdParam = "nim check --hints:off -p:src src/consumer.nim"
      )
      check codeAmend == 0
      check gAmend["status"].getStr() == "green"
      check gAmend["contract_amended"].getBool() == true
      check gAmend["amended_sealed_paths"] == % @["src/contract.nim"]

      let (subAmend, codeSubAmend) = doStrandSubmit(
        strandDirParam = dirMain,
        authorParam = "vine-siderite-test",
        amendContract = true,
        noNotify = true,
        testCmdParam = "nim check --hints:off -p:src src/consumer.nim"
      )
      check codeSubAmend == 0
      check subAmend["status"].getStr() == "ready_for_audit"
      check subAmend["contract_amended"].getBool() == true
      check subAmend["amended_sealed_paths"] == % @["src/contract.nim"]

      # Verify STRAND_SUBMITTED notification payload carries contract_amended + amended_sealed_paths
      let manifestAfterSub = getStrandRedis(tidMain)
      check manifestAfterSub["contract_amended"].getStr() == "true"
      check parseJsonStringList(manifestAfterSub, "amended_sealed_paths") == @["src/contract.nim"]
      let notif = buildStrandNotificationPayload(manifestAfterSub, "STRAND_SUBMITTED", subAmend)
      check notif.payload["contract_amended"].getBool() == true
      check notif.payload["amended_sealed_paths"] == % @["src/contract.nim"]

      # Verify journal.jsonl strand_submitted event carries contract_amended + amended_sealed_paths
      check fileExists(testJournalPath)
      var foundAmendedJournal = false
      for line in readFile(testJournalPath).splitLines():
        if line.strip().len == 0: continue
        let ev = parseJson(line)
        if ev.getOrDefault("event").getStr() == "strand_submitted" and ev.getOrDefault("task_id").getStr() == tidMain:
          let det = ev["details"]
          if det.getOrDefault("contract_amended").getBool(false) and det["amended_sealed_paths"] == % @["src/contract.nim"]:
            foundAmendedJournal = true
      check foundAmendedJournal == true

      # Verify vine audit inspect surfaces [CONTRACT AMENDMENT] in JSON and CLI output
      let (inspAmend, codeInspAmend) = doStrandAuditInspect(strandDirParam = dirMain, taskIdParam = tidMain)
      check codeInspAmend == 0
      check inspAmend["contract_amended"].getBool() == true
      check inspAmend["amended_sealed_paths"] == % @["src/contract.nim"]
      check inspAmend["contract_amendment_warning"].getStr().contains("[CONTRACT AMENDMENT]")
      check inspAmend["contract_amendment_warning"].getStr().contains("src/contract.nim")

      setCurrentDir(dirMain)
      let cliInspectRes = runVineInProcess(["audit", "inspect", tidMain])
      check cliInspectRes.code == 0
      check cliInspectRes.outStr.contains("[CONTRACT AMENDMENT]")
      check cliInspectRes.outStr.contains("src/contract.nim")

      # Reject round 1 and verify audit-round-1.md includes Contract Amended line
      let (rejOut, rejCode) = doStrandAudit(
        "reject",
        strandDirParam = dirMain,
        auditorParam = "vine-moose-test",
        reasonParam = "Revert sealed edit and keep contract unchanged",
        noNotify = true
      )
      check rejCode == 0
      let round1Path = rejOut["audit_report_path"].getStr()
      check fileExists(round1Path)
      check readFile(round1Path).contains("- **Contract Amended**: yes (src/contract.nim)")

      # 4. Re-submit without --amend-contract (after reverting sealed file) clears stale contract_amended metadata
      commitFile(dirMain, "src/contract.nim", "proc contractVal*(): int = 189\n", "restore sealed contract")
      commitFile(dirMain, "src/consumer.nim", "import contract, contract_b\nproc run*(): int = contractVal() + contractB() + 1\n", "non-sealed update")
      let (subClean, codeSubClean) = doStrandSubmit(
        strandDirParam = dirMain,
        authorParam = "vine-siderite-test",
        amendContract = false,
        noNotify = true,
        testCmdParam = "nim check --hints:off -p:src src/consumer.nim"
      )
      check codeSubClean == 0
      check not subClean.hasKey("contract_amended")
      check not subClean.hasKey("amended_sealed_paths")

      let manifestClean = getStrandRedis(tidMain)
      check not manifestClean.hasKey("contract_amended")
      check not manifestClean.hasKey("amended_sealed_paths")
      let notifClean = buildStrandNotificationPayload(manifestClean, "STRAND_SUBMITTED", subClean)
      check not notifClean.payload.hasKey("contract_amended")
      check not notifClean.payload.hasKey("amended_sealed_paths")
      let (inspClean, codeInspClean) = doStrandAuditInspect(strandDirParam = dirMain, taskIdParam = tidMain)
      check codeInspClean == 0
      check not inspClean.hasKey("contract_amended")
      check not inspClean.hasKey("amended_sealed_paths")

      # 5. Epic sealed_hashes refresh on weave: amending a sealed file on epic/* updates Redis so sibling hits ExitGateStaleContract (10) until vine sync
      discard gitOk(repo, "branch epic/amend-e main")
      let hA1 = sha256(readFile(repo / "src/contract.nim"))
      let hB1 = sha256(readFile(repo / "src/contract_b.nim"))
      var initHashes = newJObject()
      initHashes["src/contract.nim"] = %hA1
      initHashes["src/contract_b.nim"] = %hB1
      let initSeal = sealEpicRedis("amend-contract-repo", "epic/amend-e", $initHashes, $(% @["src/contract.nim", "src/contract_b.nim"]), "seed-skel", "0", true)
      check initSeal["status"].getStr() == "OK"

      let tidEpicAmend = nextId("epic-amend")
      let (mEA, cEA) = doStrandNew(tidEpicAmend, repoDirParam = repo, parentBranch = "epic/amend-e")
      check cEA == 0
      let dirEA = mEA["strand_path"].getStr()

      let tidEpicSib = nextId("epic-sib")
      let (mES, cES) = doStrandNew(tidEpicSib, repoDirParam = repo, parentBranch = "epic/amend-e")
      check cES == 0
      let dirES = mES["strand_path"].getStr()
      commitFile(dirES, "src/consumer.nim", "import contract, contract_b\nproc run*(): int = contractVal() + contractB() + 2\n", "sibling work")

      commitFile(dirEA, "src/contract.nim", "proc contractVal*(): int = 200\n", "amend contract on epic child")
      commitFile(dirEA, "CHANGELOG.md", "# Changelog\n\n## [Unreleased]\n\n- Amend epic contract\n", "epic changelog")

      let (subEA, codeSubEA) = doStrandSubmit(
        strandDirParam = dirEA,
        authorParam = "vine-siderite-test",
        amendContract = true,
        noNotify = true,
        testCmdParam = "nim check --hints:off -p:src src/consumer.nim"
      )
      check codeSubEA == 0
      check subEA["contract_amended"].getBool() == true

      let (_, codeInspEA) = doStrandAuditInspect(strandDirParam = dirEA, taskIdParam = tidEpicAmend)
      check codeInspEA == 0
      let (appEA, codeAppEA) = doStrandAudit(
        "approve",
        strandDirParam = dirEA,
        auditorParam = "vine-moose-test",
        evidenceParam = "Verified intentional contract amendment in src/contract.nim (189 -> 200).",
        noNotify = true
      )
      check codeAppEA == 0
      let appRoundPath = appEA["audit_report_path"].getStr()
      check fileExists(appRoundPath)
      check readFile(appRoundPath).contains("- **Contract Amended**: yes (src/contract.nim)")

      let expectedNewHash = sha256(readFile(dirEA / "src/contract.nim"))
      check expectedNewHash != hA1

      let (wEA, codeWeaveEA) = doBraidWeave(
        branchParam = "strand/" & tidEpicAmend,
        baseRefParam = "epic/amend-e",
        strandDirParam = dirEA,
        noNotify = true
      )
      check codeWeaveEA == 0
      check wEA["status"].getStr() == "woven"

      # Epic sealed_hashes in Redis must now hold expectedNewHash for src/contract.nim and hB1 for src/contract_b.nim
      let refreshedSeal = getEpicSealRedis("amend-contract-repo", "epic/amend-e")
      check refreshedSeal["status"].getStr() == "OK"
      check refreshedSeal["sealed_hashes"]["src/contract.nim"].getStr() == expectedNewHash
      check refreshedSeal["sealed_hashes"]["src/contract_b.nim"].getStr() == hB1

      # Sibling child strand detects ExitGateStaleContract (10) on untouched src/contract.nim (even if --amend-contract is passed!)
      let (gSibStale, codeSibStale) = doBraidGate(
        strandDirParam = dirES,
        baseRefParam = "epic/amend-e",
        allowNoChangelog = true,
        testCmdParam = "nim check --hints:off -p:src src/consumer.nim"
      )
      check codeSibStale == ExitGateStaleContract
      check gSibStale["status"].getStr() == "stale_contract"

      let (gSibStaleAmend, codeSibStaleAmend) = doBraidGate(
        strandDirParam = dirES,
        baseRefParam = "epic/amend-e",
        allowNoChangelog = true,
        amendContract = true,
        testCmdParam = "nim check --hints:off -p:src src/consumer.nim"
      )
      check codeSibStaleAmend == ExitGateStaleContract
      check gSibStaleAmend["status"].getStr() == "stale_contract"

      # After vine sync, sibling strand passes cleanly (exit 0)
      let (_, syncSibCode) = doStrandSync(dirES, baseRefParam = "epic/amend-e")
      check syncSibCode == 0
      let (gSibOk, codeSibOk) = doBraidGate(
        strandDirParam = dirES,
        baseRefParam = "epic/amend-e",
        allowNoChangelog = true,
        testCmdParam = "nim check --hints:off -p:src src/consumer.nim"
      )
      check codeSibOk == 0
      check gSibOk["status"].getStr() == "green"

  test "shared_paths config, --shared CLI/gate/submit, sibling overlap tiers, sealed precedence, and split vine collisions":
    sandbox:
      allow(nfos.osprocPluginInstance)
      let repo = createRepo("shared-paths-repo")
      commitFile(repo, "vine.toml", """
primary_branch = "main"

[contracts]
sealed_paths = ["src/sealed_shared.nim"]

[ownership]
shared_paths = [
  "src/registry.nim",
]
task-static = ["src/static_only.nim"]
""", "add vine.toml with shared_paths and sealed_paths")
      commitFile(repo, "src/feat_a.nim", "proc featA*(): int = 1\n", "feat_a")
      commitFile(repo, "src/feat_b.nim", "proc featB*(): int = 1\n", "feat_b")
      commitFile(repo, "src/registry.nim", "const RegVer* = 1\n", "registry")
      commitFile(repo, "src/cli_shared.nim", "const CliShared* = 1\n", "cli_shared")
      commitFile(repo, "src/undeclared.nim", "const Undeclared* = 1\n", "undeclared")
      commitFile(repo, "src/sealed_shared.nim", "const SealedVal* = 1\n", "sealed_shared")

      # 1. Config parsing & vine config show surface shared_paths without polluting ownership table
      let cfg = loadVineConfig(startDir = repo)
      check cfg.sharedPaths == @["src/registry.nim"]
      check not cfg.ownership.hasKey("shared_paths")
      check cfg.ownership["task-static"] == @["src/static_only.nim"]

      setCurrentDir(repo)
      let showRes = runVineInProcess(["config", "show"])
      check showRes.code == 0
      let showJson = parseJson(showRes.outStr)
      check showJson["shared_paths"] == % @["src/registry.nim"]
      check not showJson["ownership"].hasKey("shared_paths")

      # 2. CLI vine new with --shared persists shared_paths in new, status, and list JSON
      let tidA = nextId("sh-a")
      let newARes = runVineInProcess([
        "new", tidA, "--repo", repo, "--parent", "epic/shared-tier",
        "--own", "src/feat_a.nim,src/registry.nim",
        "--shared", "src/cli_shared.nim"
      ])
      check newARes.code == 0
      let newAJson = parseJson(newARes.outStr)
      check newAJson["shared_paths"] == % @["src/cli_shared.nim", "src/registry.nim"]
      let dirA = newAJson["strand_path"].getStr()

      let statusARes = runVineInProcess(["status", tidA, "--json"])
      check statusARes.code == 0
      let statusAJson = parseJson(statusARes.outStr)
      check statusAJson["shared_paths"] == % @["src/cli_shared.nim", "src/registry.nim"]

      let listRes = runVineInProcess(["list", "--repo", repo, "--json"])
      check listRes.code == 0
      let listJson = parseJson(listRes.outStr)
      var foundAInList = false
      for s in listJson["strands"]:
        if s.getOrDefault("task_id").getStr("") == tidA:
          foundAInList = true
          check parseJsonStringList(s, "shared_paths") == @["src/cli_shared.nim", "src/registry.nim"]
      check foundAInList == true

      # 3. Negative control on vine new: undeclared owned_paths overlap still rejected (exit 9)
      let tidBadNew = nextId("sh-bad-new")
      let badNewRes = runVineInProcess([
        "new", tidBadNew, "--repo", repo, "--parent", "epic/shared-tier",
        "--own", "src/feat_a.nim"
      ])
      check badNewRes.code == ExitGateOwnershipViolation

      # 4. Positive control on vine new: overlap on declared shared_paths (src/registry.nim) is allowed
      let tidB = nextId("sh-b")
      let newBRes = runVineInProcess([
        "new", tidB, "--repo", repo, "--parent", "epic/shared-tier",
        "--own", "src/feat_b.nim,src/registry.nim",
        "--shared", "src/cli_shared.nim"
      ])
      check newBRes.code == 0
      let dirB = parseJson(newBRes.outStr)["strand_path"].getStr()

      # Commit changes in Strand A: owned file + repo shared + mutually declared cli_shared
      commitFile(dirA, "src/feat_a.nim", "proc featA*(): int = 2\n", "update feat_a")
      commitFile(dirA, "src/registry.nim", "const RegVer* = 2\n", "update registry in A")
      commitFile(dirA, "src/cli_shared.nim", "const CliShared* = 2\n", "update cli_shared in A")

      # Commit changes in Strand B: owned file + repo shared + mutually declared cli_shared
      commitFile(dirB, "src/feat_b.nim", "proc featB*(): int = 2\n", "update feat_b")
      commitFile(dirB, "src/registry.nim", "const RegVer* = 3\n", "update registry in B")
      commitFile(dirB, "src/cli_shared.nim", "const CliShared* = 3\n", "update cli_shared in B")

      # 5. Positive control on Key 2 (gate & submit): declared shared overlaps pass and populate shared_overlap_files
      let gateBRes = runVineInProcess([
        "gate", tidB, "--dir", dirB, "--parent", "epic/shared-tier",
        "--allow-no-changelog", "--json",
        "--test-command", "nim check --hints:off src/feat_b.nim"
      ])
      check gateBRes.code == 0
      let gateBJson = parseJson(gateBRes.outStr)
      check gateBJson["status"].getStr() == "green"
      check gateBJson["ownership_gate"].getStr() == "PASS"
      check gateBJson["shared_overlap_files"] == % @["src/cli_shared.nim", "src/registry.nim"]

      let submitBRes = runVineInProcess([
        "submit", tidB, "--dir", dirB, "--parent", "epic/shared-tier",
        "--author", "vine-siderite-test", "--allow-no-changelog", "--no-notify", "--json",
        "--shared", "src/cli_shared.nim",
        "--test-command", "nim check --hints:off src/feat_b.nim"
      ])
      check submitBRes.code == 0
      let submitBJson = parseJson(submitBRes.outStr)
      check submitBJson["status"].getStr() == "ready_for_audit"
      check submitBJson["shared_overlap_files"] == % @["src/cli_shared.nim", "src/registry.nim"]

      # 6. vine collisions with ONLY declared shared overlaps: collisions=[], shared_overlaps has both, exit 0
      let colCleanRes = runVineInProcess(["collisions", "--repo", repo, "--json"])
      check colCleanRes.code == 0
      let colCleanJson = parseJson(colCleanRes.outStr)
      check colCleanJson["has_collisions"].getBool() == false
      check colCleanJson["collision_count"].getInt() == 0
      check colCleanJson["collisions"].len == 0
      check colCleanJson["has_shared_overlaps"].getBool() == true
      check colCleanJson["shared_overlap_count"].getInt() == 2
      check colCleanJson["shared_overlaps"][0]["file"].getStr() == "src/cli_shared.nim"
      check colCleanJson["shared_overlaps"][1]["file"].getStr() == "src/registry.nim"

      let colCleanHuman = runVineInProcess(["collisions", "--repo", repo])
      check colCleanHuman.code == 0
      check colCleanHuman.outStr.contains("[SHARED OVERLAP]")
      check colCleanHuman.outStr.contains("[CLEAN] No undeclared file collisions")
      check not colCleanHuman.outStr.contains("[COLLISION WARNING]")

      # 7. Negative control on Key 2 & split vine collisions: undeclared overlap fails exit 9 and appears in collisions
      commitFile(dirA, "src/undeclared.nim", "const Undeclared* = 2\n", "undeclared edit in A")
      commitFile(dirB, "src/undeclared.nim", "const Undeclared* = 3\n", "undeclared edit in B")

      # Even if Strand B unilaterally passes --shared src/undeclared.nim on gate, Strand A did not declare it -> exit 9
      let gateUnilateralRes = runVineInProcess([
        "gate", tidB, "--dir", dirB, "--parent", "epic/shared-tier",
        "--allow-no-changelog", "--json",
        "--shared", "src/undeclared.nim",
        "--test-command", "nim check --hints:off src/feat_b.nim"
      ])
      check gateUnilateralRes.code == ExitGateOwnershipViolation
      let gateUnilateralJson = parseJson(gateUnilateralRes.outStr)
      check gateUnilateralJson["status"].getStr() == "ownership_violation"
      check gateUnilateralJson["ownership_gate"].getStr() == "FAIL"

      let colMixedRes = runVineInProcess(["collisions", "--repo", repo, "--json"])
      check colMixedRes.code == 0
      let colMixedJson = parseJson(colMixedRes.outStr)
      check colMixedJson["has_collisions"].getBool() == true
      check colMixedJson["collision_count"].getInt() == 1
      check colMixedJson["collisions"][0]["file"].getStr() == "src/undeclared.nim"
      check colMixedJson["has_shared_overlaps"].getBool() == true
      check colMixedJson["shared_overlap_count"].getInt() == 2

      let colMixedHuman = runVineInProcess(["collisions", "--repo", repo])
      check colMixedHuman.code == 0
      check colMixedHuman.outStr.contains("[COLLISION WARNING]")
      check colMixedHuman.outStr.contains("src/undeclared.nim")
      check colMixedHuman.outStr.contains("[SHARED OVERLAP]")
      check colMixedHuman.outStr.contains("src/registry.nim")

      discard gitOk(dirA, "reset --hard HEAD~1")
      discard gitOk(dirB, "reset --hard HEAD~1")

      # 8. Sealed-path precedence over --shared: sealed file fails ExitGateContractTampered (8) even with --shared
      commitFile(dirA, "src/sealed_shared.nim", "const SealedVal* = 99\n", "modify sealed file")
      let gateSealedRes = runVineInProcess([
        "gate", tidA, "--dir", dirA, "--parent", "epic/shared-tier",
        "--allow-no-changelog", "--json",
        "--shared", "src/sealed_shared.nim",
        "--test-command", "nim check --hints:off src/feat_a.nim"
      ])
      check gateSealedRes.code == ExitGateContractTampered
      let gateSealedJson = parseJson(gateSealedRes.outStr)
      check gateSealedJson["status"].getStr() == "contract_tampered"
      check gateSealedJson["contract_gate"].getStr() == "FAIL"

      # With --amend-contract AND --shared, sealed file amendment is allowed through Key 2
      let gateSealedAmendRes = runVineInProcess([
        "gate", tidA, "--dir", dirA, "--parent", "epic/shared-tier",
        "--allow-no-changelog", "--amend-contract", "--json",
        "--shared", "src/sealed_shared.nim",
        "--test-command", "nim check --hints:off src/feat_a.nim"
      ])
      check gateSealedAmendRes.code == 0
      let gateSealedAmendJson = parseJson(gateSealedAmendRes.outStr)
      check gateSealedAmendJson["status"].getStr() == "green"
      check gateSealedAmendJson["contract_amended"].getBool() == true

  test "ExitGateBaseDiverged (11) before audit_token, merge-default sync UX, conflict markers, and manual-merge base_commit auto-heal":
    sandbox:
      allow(nfos.osprocPluginInstance)
      let repo = createRepo("base-diverged-repo")
      commitFile(repo, "src/app.nim", "proc appVal*(): int = 1\n", "init app")
      commitFile(repo, "src/shared.txt", "line1\nline2\n", "init shared")

      # 1. Create strand, pass gate + submit + ratify, then advance main -> ExitGateBaseDiverged (11) BEFORE audit_token check
      let tid1 = nextId("diverged-weave")
      let (m1, c1) = doStrandNew(tid1, repoDirParam = repo, forceWorktree = true)
      check c1 == 0
      let dir1 = m1["strand_path"].getStr()

      commitFile(dir1, "src/app.nim", "proc appVal*(): int = 2\n", "feat: update app")
      let (sub1, subCode1) = doStrandSubmit(
        strandDirParam = dir1,
        authorParam = "vine-worker-div1",
        allowNoChangelog = true,
        testCmdParam = "nim check --hints:off src/app.nim"
      )
      check subCode1 == 0
      check sub1["key2_memoized"].getBool() == false

      # Second gate on unchanged tree is memoized before sync
      let (gMemo, gMemoCode) = doBraidGate(
        strandDirParam = dir1, baseRefParam = "main",
        allowNoChangelog = true,
        testCmdParam = "nim check --hints:off src/app.nim"
      )
      check gMemoCode == 0
      check gMemo["key2_memoized"].getBool() == true

      # Ratify the strand with an independent auditor
      let (_, inspCode1) = doStrandAuditInspect(strandDirParam = dir1, taskIdParam = tid1)
      check inspCode1 == 0
      let (_, appCode1) = doStrandAudit(
        "approve", strandDirParam = dir1,
        auditorParam = "vine-auditor-div1",
        evidenceParam = "Verified src/app.nim:appVal before base advance.",
        forceParam = false
      )
      check appCode1 == 0

      # Advance main with a non-conflicting commit
      commitFile(repo, "src/other.nim", "proc otherVal*(): int = 42\n", "main: independent commit")

      # doStrandAuditInspect MUST fail fast with ExitGateBaseDiverged (11) (never exit 6)
      let (inspDiv, inspDivCode) = doStrandAuditInspect(strandDirParam = dir1, taskIdParam = tid1)
      check inspDivCode == ExitGateBaseDiverged
      check inspDiv["status"].getStr() == "base_diverged"
      check inspDiv["commits_behind"].getInt() == 1
      check inspDiv["base_branch"].getStr() == "main"

      # doBraidWeave MUST fail with ExitGateBaseDiverged (11) BEFORE audit_token check (not ExitGateAuditViolation = 6)
      let (wDiv, wDivCode) = doBraidWeave(tid1, baseRefParam = "main", strandDirParam = dir1)
      check wDivCode == ExitGateBaseDiverged
      check wDiv["status"].getStr() == "base_diverged"
      check wDiv["commits_behind"].getInt() == 1
      check wDiv["base_branch"].getStr() == "main"
      check wDiv["remediation"].getStr().contains("vine sync")
      check wDiv["remediation"].getStr().contains("vine submit")

      # CLI weave also exits 11 and prints [BASE DIVERGED]
      let cliWeaveDiv = runVineInProcess(["weave", tid1, "--dir", dir1, "--base", "main"])
      check cliWeaveDiv.code == ExitGateBaseDiverged
      check cliWeaveDiv.errStr.contains("[BASE DIVERGED]")
      check cliWeaveDiv.errStr.contains("vine sync")

      # doBraidGate and doStrandSubmit also fail fast with ExitGateBaseDiverged (11) before running Key 2
      let (gDiv, gDivCode) = doBraidGate(
        strandDirParam = dir1, baseRefParam = "main",
        allowNoChangelog = true,
        testCmdParam = "nim check --hints:off src/app.nim"
      )
      check gDivCode == ExitGateBaseDiverged
      check gDiv["status"].getStr() == "base_diverged"
      check gDiv["commits_behind"].getInt() == 1

      let cliGateDiv = runVineInProcess(["gate", tid1, "--dir", dir1, "--base", "main", "--allow-no-changelog", "--test-command", "nim check --hints:off src/app.nim"])
      check cliGateDiv.code == ExitGateBaseDiverged
      check cliGateDiv.errStr.contains("[BASE DIVERGED]")

      # 2. Merge-default vine sync clears stale gate/audit fields and forces full Key 2 (key2_memoized: false)
      let (syncRes, syncCode) = doStrandSync(dir1, baseRefParam = "main")
      check syncCode == 0
      check syncRes["status"].getStr() == "synced"
      check syncRes["mode"].getStr() == "merge"

      let postSyncManifest = getStrandRedis(tid1)
      check postSyncManifest.getOrDefault("verified_test_command").getStr("") == ""
      check postSyncManifest.getOrDefault("gate_token").getStr("") == ""
      check postSyncManifest.getOrDefault("audit_token").getStr("") == ""
      check postSyncManifest.getOrDefault("merge_tree_sha").getStr("") == ""
      check postSyncManifest.getOrDefault("inspected_tree_sha").getStr("") == ""

      let (gAfterSync, gAfterSyncCode) = doBraidGate(
        strandDirParam = dir1, baseRefParam = "main",
        allowNoChangelog = true,
        testCmdParam = "nim check --hints:off src/app.nim"
      )
      check gAfterSyncCode == 0
      check gAfterSync["key2_memoized"].getBool() == false

      # 3. vine sync conflict UX returns conflicted_files & actionable next steps; conflict markers rejected by gate
      let tid2 = nextId("conflict-ux")
      let (m2, c2) = doStrandNew(tid2, repoDirParam = repo, forceWorktree = true)
      check c2 == 0
      let dir2 = m2["strand_path"].getStr()

      commitFile(dir2, "src/shared.txt", "strand-line1\nline2\n", "strand edit shared")
      commitFile(repo, "src/shared.txt", "main-line1\nline2\n", "main edit shared")

      let (syncConf, syncConfCode) = doStrandSync(dir2, baseRefParam = "main")
      check syncConfCode != 0
      check syncConf["status"].getStr() == "conflict"
      check syncConf["mode"].getStr() == "merge"
      check syncConf["conflicted_files"] == % @["src/shared.txt"]
      check syncConf["remediation"].getStr().contains("git add")
      check syncConf["remediation"].getStr().contains("git commit --no-edit")
      check syncConf["remediation"].getStr().contains("vine submit")

      # Unmerged index (git ls-files -u) rejected with ExitGateConflict
      let (gUnmerged, gUnmergedCode) = doBraidGate(
        strandDirParam = dir2, baseRefParam = "main",
        allowNoChangelog = true,
        testCmdParam = "nim check --hints:off src/app.nim"
      )
      check gUnmergedCode == ExitGateConflict
      check gUnmerged["status"].getStr() == "conflict"

      # Staging and committing WITH leftover conflict markers still rejected by git diff --check
      discard gitOk(dir2, "add src/shared.txt")
      discard gitOk(dir2, "commit --no-edit")
      let (gMarkers, gMarkersCode) = doBraidGate(
        strandDirParam = dir2, baseRefParam = "main",
        allowNoChangelog = true,
        testCmdParam = "nim check --hints:off src/app.nim"
      )
      check gMarkersCode == ExitGateConflict
      check gMarkers["status"].getStr() == "conflict"
      check gMarkers["conflicted_files"] == % @["src/shared.txt"]

      # Resolving conflict markers cleanly (plus adding a test fixture with literal marker string in non-conflict position) passes gate
      commitFile(dir2, "src/shared.txt", "resolved-line1\nline2\n", "resolve conflict cleanly")
      commitFile(dir2, "tests/fixture_markers.nim", "const SampleMarker = \"<<<<<<< HEAD\" & \"=======\" & \">>>>>>> main\"\n", "add fixture with inline marker literal")
      let (gResolved, gResolvedCode) = doBraidGate(
        strandDirParam = dir2, baseRefParam = "main",
        allowNoChangelog = true,
        testCmdParam = "nim check --hints:off src/app.nim"
      )
      check gResolvedCode == 0
      check gResolved["status"].getStr() == "green"

      # 4. Auto-heal Redis base_commit after manual `git merge main` inside the strand
      let tid3 = nextId("manual-merge-heal")
      let (m3, c3) = doStrandNew(tid3, repoDirParam = repo, forceWorktree = true)
      check c3 == 0
      let dir3 = m3["strand_path"].getStr()
      let oldBaseSha = gitOk(repo, "rev-parse main")

      commitFile(dir3, "src/app.nim", "proc appVal*(): int = 7\n", "strand manual feature")
      let (gPreManual, gPreManualCode) = doBraidGate(
        strandDirParam = dir3, baseRefParam = "main",
        allowNoChangelog = true,
        testCmdParam = "nim check --hints:off src/app.nim"
      )
      check gPreManualCode == 0
      check gPreManual["key2_memoized"].getBool() == false

      # Advance main and manually run `git merge --no-edit main` inside strand (bypassing `vine sync`)
      commitFile(repo, "src/upstream_manual.nim", "proc upVal*(): int = 9\n", "main advances for manual merge")
      let newBaseSha = gitOk(repo, "rev-parse main")
      check newBaseSha != oldBaseSha
      discard gitOk(dir3, "merge --no-edit main")

      # Redis still has oldBaseSha before gate runs
      check getStrandRedis(tid3)["base_commit"].getStr() == oldBaseSha

      # Running gate auto-heals Redis base_commit/intended_merge_base and runs full Key 2 (key2_memoized: false)
      let (gHealed, gHealedCode) = doBraidGate(
        strandDirParam = dir3, baseRefParam = "main",
        allowNoChangelog = true,
        testCmdParam = "nim check --hints:off src/app.nim"
      )
      check gHealedCode == 0
      check gHealed["base_commit_healed"].getBool() == true
      check gHealed["key2_memoized"].getBool() == false
      let healedManifest = getStrandRedis(tid3)
      check healedManifest["base_commit"].getStr() == newBaseSha
      check healedManifest["intended_merge_base"].getStr() == newBaseSha

      # 5. Submitted-but-unratified strand fails fast with ExitGateBaseDiverged (11) on both inspect and approve
      let tidDivAudit = nextId("diverged-audit-approve")
      let (mDivA, cDivA) = doStrandNew(tidDivAudit, repoDirParam = repo, forceWorktree = true)
      check cDivA == 0
      let dirDivA = mDivA["strand_path"].getStr()
      commitFile(dirDivA, "src/app.nim", "proc appVal*(): int = 11\n", "feat: app for audit divergence")
      let (_, subDivACode) = doStrandSubmit(
        strandDirParam = dirDivA,
        authorParam = "vine-worker-diva",
        allowNoChangelog = true,
        testCmdParam = "nim check --hints:off src/app.nim"
      )
      check subDivACode == 0
      let (_, inspDivACode) = doStrandAuditInspect(strandDirParam = dirDivA, taskIdParam = tidDivAudit)
      check inspDivACode == 0
      commitFile(repo, "src/other_div_audit.nim", "proc otherDiv*(): int = 99\n", "main: advance before approve")
      let (inspDivA2, inspDivA2Code) = doStrandAuditInspect(strandDirParam = dirDivA, taskIdParam = tidDivAudit)
      check inspDivA2Code == ExitGateBaseDiverged
      check inspDivA2["status"].getStr() == "base_diverged"
      check inspDivA2["commits_behind"].getInt() == 1
      check inspDivA2["base_branch"].getStr() == "main"
      let (appDivA, appDivACode) = doAuditApprove(
        strandDirParam = dirDivA,
        auditorParam = "vine-auditor-diva",
        evidenceParam = "Verified src/app.nim:appVal before approve divergence.",
        forceParam = false
      )
      check appDivACode == ExitGateBaseDiverged
      check appDivA["status"].getStr() == "base_diverged"
      check appDivA["commits_behind"].getInt() == 1
      check appDivA["base_branch"].getStr() == "main"

  test "Immutable orig_base_commit and merge/shared-file forensics in vine audit inspect and audit markdown reports":
    sandbox:
      allow(nfos.osprocPluginInstance)
      let repo = createRepo("merge-forensics-repo")
      commitFile(repo, "vine.toml", """
primary_branch = "main"

[ownership]
shared_paths = ["src/registry.nim"]
""", "configure shared_paths")
      commitFile(repo, "src/app.nim", "proc appVal*(): int = 1\n", "init app")
      commitFile(repo, "src/shared.txt", "line1-base\nline2-base\n", "init shared")
      commitFile(repo, "src/registry.nim", "const RegVer* = 1\n", "init registry")

      let origMainSha = gitOk(repo, "rev-parse main")

      # 1. Negative control: fresh non-synced strand has orig_base_commit == base_commit and empty forensics
      let tidClean = nextId("forensics-clean")
      let newCleanRes = runVineInProcess(["new", tidClean, "--repo", repo, "--worktree"])
      check newCleanRes.code == 0
      let newCleanJson = parseJson(newCleanRes.outStr)
      check newCleanJson["base_commit"].getStr() == origMainSha
      check newCleanJson["orig_base_commit"].getStr() == origMainSha
      let dirClean = newCleanJson["strand_path"].getStr()

      let statusCleanRes = runVineInProcess(["status", tidClean, "--json"])
      check statusCleanRes.code == 0
      let statusCleanJson = parseJson(statusCleanRes.outStr)
      check statusCleanJson["base_commit"].getStr() == origMainSha
      check statusCleanJson["orig_base_commit"].getStr() == origMainSha

      commitFile(dirClean, "src/clean_only.nim", "proc cleanVal*(): int = 2\n", "clean strand edit")
      let (inspClean, inspCleanCode) = doStrandAuditInspect(strandDirParam = dirClean, taskIdParam = tidClean)
      check inspCleanCode == 0
      check inspClean["orig_base_commit"].getStr() == origMainSha
      check inspClean["upstream_commits_since_fork"] == newJArray()
      check inspClean["shared_overlap_files"] == newJArray()
      check inspClean["merge_commits"] == newJArray()

      let cliCleanInsp = runVineInProcess(["audit", "inspect", tidClean, "--dir", dirClean])
      check cliCleanInsp.code == 0
      check not cliCleanInsp.outStr.contains("## Merge & Shared-File Forensics")

      # Legacy manifest fallback: missing orig_base_commit falls back to base_commit
      if isRedisAvailable():
        let cfg = loadRedisConfig()
        discard executeRawRedis(["HDEL", cfg.prefix & "strand:" & tidClean.toLowerAscii, "orig_base_commit"])
        discard executeRawRedis(["HDEL", "vine:strand:" & tidClean.toLowerAscii, "orig_base_commit"])
      elif gFallbackStrands.hasKey(tidClean.toLowerAscii):
        gFallbackStrands[tidClean.toLowerAscii].delete("orig_base_commit")
      let statusFallbackRes = runVineInProcess(["status", tidClean, "--json"])
      check statusFallbackRes.code == 0
      check parseJson(statusFallbackRes.outStr)["orig_base_commit"].getStr() == origMainSha
      let (inspFallback, inspFallbackCode) = doStrandAuditInspect(strandDirParam = dirClean, taskIdParam = tidClean)
      check inspFallbackCode == 0
      check inspFallback["orig_base_commit"].getStr() == origMainSha

      # 2. Positive control: upstream edits shared file + upstream-only file while strand edits shared file + strand-only file
      let tidSync = nextId("forensics-sync")
      let (mSync, cSync) = doStrandNew(
        tidSync, repoDirParam = repo, forceWorktree = true,
        ownPaths = @["src/app.nim", "src/shared.txt", "src/registry.nim"]
      )
      check cSync == 0
      check mSync["orig_base_commit"].getStr() == origMainSha
      let dirSync = mSync["strand_path"].getStr()

      # Create an active sibling touching declared shared_paths (src/registry.nim)
      let tidSib = nextId("forensics-sib")
      let (mSib, cSib) = doStrandNew(
        tidSib, repoDirParam = repo, forceWorktree = true,
        ownPaths = @["src/registry.nim"]
      )
      check cSib == 0
      let dirSib = mSib["strand_path"].getStr()
      commitFile(dirSib, "src/registry.nim", "const RegVer* = 2\n", "sibling registry edit")

      # Strand edits strand-only file, declared shared file, and shared.txt
      commitFile(dirSync, "src/app.nim", "proc appVal*(): int = 10\n", "strand app edit")
      commitFile(dirSync, "src/registry.nim", "const RegVer* = 3\n", "strand registry edit")
      commitFile(dirSync, "src/shared.txt", "line1-strand\nline2-base\n", "strand shared edit")

      # First upstream commit touches only src/upstream_only.nim -> clean vine sync preserves orig_base_commit while advancing base_commit
      commitFile(repo, "src/upstream_only.nim", "proc upOnly*(): int = 1\n", "upstream: add upstream_only")
      let upSha1 = gitOk(repo, "rev-parse main")
      check upSha1 != origMainSha

      let (sync1, sync1Code) = doStrandSync(dirSync, baseRefParam = "main")
      check sync1Code == 0
      check sync1["base_commit"].getStr() == upSha1
      check sync1["orig_base_commit"].getStr() == origMainSha

      let manifestAfterSync1 = getStrandRedis(tidSync)
      check manifestAfterSync1["base_commit"].getStr() == upSha1
      check manifestAfterSync1["orig_base_commit"].getStr() == origMainSha

      # Second upstream commit edits src/shared.txt on the same line -> vine sync conflicts -> worker resolves and submits
      commitFile(repo, "src/shared.txt", "line1-upstream\nline2-base\n", "upstream: edit shared line1")
      let upSha2 = gitOk(repo, "rev-parse main")
      check upSha2 != upSha1

      let (sync2, sync2Code) = doStrandSync(dirSync, baseRefParam = "main")
      check sync2Code != 0
      check sync2["status"].getStr() == "conflict"

      writeFile(dirSync / "src/shared.txt", "line1-combined\nline2-base\n")
      discard gitOk(dirSync, "add src/shared.txt")
      discard gitOk(dirSync, "commit --no-edit")

      let (subRes, subCode) = doStrandSubmit(
        strandDirParam = dirSync,
        authorParam = "vine-worker-forensics",
        allowNoChangelog = true,
        noNotify = true,
        testCmdParam = "nim check --hints:off src/app.nim"
      )
      check subCode == 0
      check subRes["status"].getStr() == "ready_for_audit"

      # Auto-heal updated base_commit to upSha2 while preserving orig_base_commit == origMainSha
      let manifestAfterSub = getStrandRedis(tidSync)
      check manifestAfterSub["base_commit"].getStr() == upSha2
      check manifestAfterSub["orig_base_commit"].getStr() == origMainSha

      # Inspect via CLI --json
      let cliInspJsonRes = runVineInProcess(["audit", "inspect", tidSync, "--dir", dirSync, "--json"])
      check cliInspJsonRes.code == 0
      let inspJson = parseJson(cliInspJsonRes.outStr)
      check inspJson["orig_base_commit"].getStr() == origMainSha
      check inspJson["upstream_commits_since_fork"].len == 2
      var upSubjects: seq[string] = @[]
      for uc in inspJson["upstream_commits_since_fork"]:
        check uc["sha"].getStr().len > 0
        upSubjects.add(uc["subject"].getStr())
      check "upstream: add upstream_only" in upSubjects
      check "upstream: edit shared line1" in upSubjects

      # shared_overlap_files contains src/shared.txt (upstream+strand) and src/registry.nim (active sibling), NOT src/app.nim or src/upstream_only.nim
      check inspJson["shared_overlap_files"] == % @["src/registry.nim", "src/shared.txt"]

      # merge_commits contains conflict-resolved merge with diff --cc src/shared.txt
      check inspJson["merge_commits"].len >= 2
      var foundConflictDiffCc = false
      for mc in inspJson["merge_commits"]:
        check mc["sha"].getStr().len > 0
        let diffCc = mc["diff_cc"].getStr()
        if diffCc.contains("diff --cc src/shared.txt") and diffCc.contains("line1-combined"):
          foundConflictDiffCc = true
      check foundConflictDiffCc == true

      # Inspect via human CLI output
      let cliInspHuman = runVineInProcess(["audit", "inspect", tidSync, "--dir", dirSync])
      check cliInspHuman.code == 0
      check cliInspHuman.outStr.contains("## Merge & Shared-File Forensics")
      check cliInspHuman.outStr.contains(origMainSha)
      check cliInspHuman.outStr.contains("upstream: edit shared line1")
      check cliInspHuman.outStr.contains("src/shared.txt")
      check cliInspHuman.outStr.contains("diff --cc src/shared.txt")

      # Approve audit and verify audit-round-1.md and audit-latest.md both include the forensics section
      let (appRes, appCode) = doStrandAudit(
        "approve",
        strandDirParam = dirSync,
        auditorParam = "vine-auditor-forensics",
        evidenceParam = "Verified merge conflict resolution in src/shared.txt and src/app.nim:appVal.",
        noNotify = true
      )
      check appCode == 0
      let round1Path = appRes["audit_report_path"].getStr()
      let latestPath = appRes["audit_latest_path"].getStr()
      check fileExists(round1Path)
      check fileExists(latestPath)
      for reportPath in [round1Path, latestPath]:
        let md = readFile(reportPath)
        check md.contains("## Merge & Shared-File Forensics")
        check md.contains(origMainSha)
        check md.contains("upstream: edit shared line1")
        check md.contains("`src/shared.txt`")
        check md.contains("diff --cc src/shared.txt")
        check md.contains("line1-combined")

  test "Multi-Host Phase 1: Redis URL/TLS parsing, machine_id persistence, repo_id normalization & priority":
    sandbox:
      allow(nfos.osprocPluginInstance)
      let origVineUrl = getEnv("VINE_REDIS_URL")
      let origRhizoUrl = getEnv("RHIZO_REDIS_URL")
      let origRedisUrl = getEnv("REDIS_URL")
      let origVineMid = getEnv("VINE_MACHINE_ID")
      let origRhizoMid = getEnv("RHIZO_MACHINE_ID")
      let origRhizoHost = getEnv("RHIZO_HOSTNAME")
      let origHostname = getEnv("HOSTNAME")
      let origHome = getEnv("HOME")
      let origVineTlsCa = getEnv("VINE_REDIS_TLS_CA")
      let origRhizoTlsCa = getEnv("RHIZO_REDIS_TLS_CA")
      let origVineTlsInsecure = getEnv("VINE_REDIS_TLS_INSECURE")
      let origRhizoTlsInsecure = getEnv("RHIZO_REDIS_TLS_INSECURE")
      defer:
        if origVineUrl.len > 0: putEnv("VINE_REDIS_URL", origVineUrl) else: delEnv("VINE_REDIS_URL")
        if origRhizoUrl.len > 0: putEnv("RHIZO_REDIS_URL", origRhizoUrl) else: delEnv("RHIZO_REDIS_URL")
        if origRedisUrl.len > 0: putEnv("REDIS_URL", origRedisUrl) else: delEnv("REDIS_URL")
        if origVineMid.len > 0: putEnv("VINE_MACHINE_ID", origVineMid) else: delEnv("VINE_MACHINE_ID")
        if origRhizoMid.len > 0: putEnv("RHIZO_MACHINE_ID", origRhizoMid) else: delEnv("RHIZO_MACHINE_ID")
        if origRhizoHost.len > 0: putEnv("RHIZO_HOSTNAME", origRhizoHost) else: delEnv("RHIZO_HOSTNAME")
        if origHostname.len > 0: putEnv("HOSTNAME", origHostname) else: delEnv("HOSTNAME")
        if origHome.len > 0: putEnv("HOME", origHome) else: delEnv("HOME")
        if origVineTlsCa.len > 0: putEnv("VINE_REDIS_TLS_CA", origVineTlsCa) else: delEnv("VINE_REDIS_TLS_CA")
        if origRhizoTlsCa.len > 0: putEnv("RHIZO_REDIS_TLS_CA", origRhizoTlsCa) else: delEnv("RHIZO_REDIS_TLS_CA")
        if origVineTlsInsecure.len > 0: putEnv("VINE_REDIS_TLS_INSECURE", origVineTlsInsecure) else: delEnv("VINE_REDIS_TLS_INSECURE")
        if origRhizoTlsInsecure.len > 0: putEnv("RHIZO_REDIS_TLS_INSECURE", origRhizoTlsInsecure) else: delEnv("RHIZO_REDIS_TLS_INSECURE")

      delEnv("RHIZO_REDIS_URL")
      delEnv("REDIS_URL")

      putEnv("VINE_REDIS_URL", "rediss://alice:s3cr3t@redis.example.com:6380/2")
      let c1 = loadRedisConfig()
      check c1.tls == true
      check c1.host == "redis.example.com"
      check c1.port == Port(6380)
      check c1.username == "alice"
      check c1.password == "s3cr3t"
      check c1.db == 2

      putEnv("VINE_REDIS_URL", "valkeys://bob:pw@vk.example.com:6381/5")
      let c2 = loadRedisConfig()
      check c2.tls == true
      check c2.host == "vk.example.com"
      check c2.port == Port(6381)
      check c2.username == "bob"
      check c2.password == "pw"
      check c2.db == 5

      putEnv("VINE_REDIS_URL", "redis://:passonly@127.0.0.1:6379/0")
      let c3 = loadRedisConfig()
      check c3.tls == false
      check c3.host == "127.0.0.1"
      check c3.port == Port(6379)
      check c3.username == ""
      check c3.password == "passonly"
      check c3.db == 0

      # resolveRedisTlsOptions empty-string fallback and VINE_* precedence over RHIZO_*
      delEnv("VINE_REDIS_TLS_CA")
      delEnv("RHIZO_REDIS_TLS_CA")
      delEnv("VINE_REDIS_TLS_INSECURE")
      delEnv("RHIZO_REDIS_TLS_INSECURE")
      check resolveRedisTlsOptions() == (caFile: "", insecure: false)

      putEnv("VINE_REDIS_TLS_CA", "")
      putEnv("RHIZO_REDIS_TLS_CA", "/etc/ssl/rhizo-ca.pem")
      putEnv("VINE_REDIS_TLS_INSECURE", "")
      putEnv("RHIZO_REDIS_TLS_INSECURE", "1")
      check resolveRedisTlsOptions() == (caFile: "/etc/ssl/rhizo-ca.pem", insecure: true)

      putEnv("VINE_REDIS_TLS_CA", "/etc/ssl/vine-ca.pem")
      putEnv("VINE_REDIS_TLS_INSECURE", "0")
      check resolveRedisTlsOptions() == (caFile: "/etc/ssl/vine-ca.pem", insecure: false)

      # getMachineId persists UUID when hostname is empty / localhost (and loadOrCreatePersistedMachineId works on any host)
      let fakeHome = testTmpDir / "fake_home_mid"
      createDir(fakeHome)
      delEnv("VINE_MACHINE_ID")
      delEnv("RHIZO_MACHINE_ID")
      putEnv("RHIZO_HOSTNAME", "localhost")
      putEnv("HOSTNAME", "localhost")
      putEnv("HOME", fakeHome)
      let p1 = loadOrCreatePersistedMachineId()
      let p2 = loadOrCreatePersistedMachineId()
      check p1.len == 36
      check p1.toLowerAscii != "localhost"
      check p1 == p2
      check fileExists(fakeHome / ".config" / "vine" / "machine_id")
      check readFile(fakeHome / ".config" / "vine" / "machine_id").strip() == p1
      let realHost = getHostName().strip().toLowerAscii
      if realHost.len == 0 or realHost == "localhost":
        check getMachineId() == p1
      else:
        check getMachineId().len > 0
        check getMachineId().toLowerAscii != "localhost"

      # normalizeRepoUrl handles SCP SSH, ssh://, HTTPS, .git, default/custom ports, trailing slash
      check normalizeRepoUrl("git@github.com:Org/Repo.git") == "github.com/org/repo"
      check normalizeRepoUrl("ssh://git@github.com:22/Org/Repo.git/") == "github.com/org/repo"
      check normalizeRepoUrl("https://user:tok@github.com:443/Org/Repo.git") == "github.com/org/repo"
      check normalizeRepoUrl("https://git.corp.local:8443/Team/Svc.git/") == "git.corp.local:8443/team/svc"
      check normalizeRepoUrl("ssh://git@git.corp.local:2222/Team/Svc.git") == "git.corp.local:2222/team/svc"

      # resolveRepoId priority: vine.toml [repo] id -> origin URL -> root commit SHA
      let ridRepo = createRepo("repo-id-priority")
      commitFile(ridRepo, "a.txt", "hello\n", "root commit")
      let rootSha = gitOk(ridRepo, "rev-list --max-parents=0 HEAD").splitLines()[0].strip().toLowerAscii
      check resolveRepoId(ridRepo) == rootSha

      discard gitOk(ridRepo, "remote add origin git@github.com:Acme/Widget.git")
      check resolveRepoId(ridRepo) == "github.com/acme/widget"

      commitFile(ridRepo, "vine.toml", """
[repo]
id = "acme/widget-explicit"
""", "explicit repo id")
      check resolveRepoId(ridRepo) == "acme/widget-explicit"

      # getRedisTimeUnix returns sensible Unix epoch
      let rt = getRedisTimeUnix()
      check rt > 1_700_000_000'i64

  test "Multi-Host Phase 1: Cross-host repo_id overlap, by_path isolation, ghost-prune, prune --all-machines, remote status & fail-closed guards":
    sandbox:
      allow(nfos.osprocPluginInstance)
      let origVineMid = getEnv("VINE_MACHINE_ID")
      defer:
        putEnv("VINE_MACHINE_ID", origVineMid)

      let repo = createRepo("proj")
      commitFile(repo, "src/core.nim", "const V* = 1\n", "init core")
      let headSha = gitOk(repo, "rev-parse HEAD")
      let sharedStrandPath = "/workspace/proj/s1"
      let sharedRepoId = "github.com/org/proj"
      let hostA = "host-a-" & $getCurrentProcessId()
      let hostB = "host-b-" & $getCurrentProcessId()
      let tidB = nextId("remote-b")
      let tidA = nextId("local-a")
      let tidLegacy1 = nextId("legacy-1")
      let tidLegacy2 = nextId("legacy-2")

      # Seed Host B strand with /home/b/proj and shared repo_id
      let resB = createStrandRedis(
        strandId = tidB,
        project = "proj",
        strandPath = sharedStrandPath,
        branch = "strand/" & tidB,
        baseBranch = "main",
        baseCommit = headSha,
        author = "worker-b",
        authorPubkey = "worker-b",
        orchestrator = "orch-1",
        canonicalRepo = "/home/b/proj",
        machineId = hostB,
        ownedPaths = @["src/core.nim"],
        repoId = sharedRepoId
      )
      check resB != nil and not resB.hasKey("error")
      check resB["repo_id"].getStr() == sharedRepoId

      # Verify get/list return repo_id
      let gotB = getStrandRedis(tidB)
      check gotB["repo_id"].getStr() == sharedRepoId
      check gotB["machine_id"].getStr() == hostB

      # Verify zero bare strand_path entry in strands:by_path
      if isRedisAvailable():
        let cfg = loadRedisConfig()
        let bareVal = executeRawRedis(["HGET", cfg.prefix & "strands:by_path", sharedStrandPath])
        check bareVal == nil or bareVal.kind == JNull
        let bVal = executeRawRedis(["HGET", cfg.prefix & "strands:by_path", hostB & ":" & sharedStrandPath])
        check bVal != nil and bVal.kind == JString and bVal.getStr().toLowerAscii == tidB.toLowerAscii
      else:
        check not gFallbackByPath.hasKey(sharedStrandPath)
        check gFallbackByPath.hasKey(hostB & ":" & sharedStrandPath)

      # 1. Overlapping --own on Host A (different canonical_repo /Users/a/proj, SAME repo_id) rejected atomically
      let resAOverlap = createStrandRedis(
        strandId = tidA,
        project = "proj",
        strandPath = sharedStrandPath,
        branch = "strand/" & tidA,
        baseBranch = "main",
        baseCommit = headSha,
        author = "worker-a",
        authorPubkey = "worker-a",
        orchestrator = "orch-1",
        canonicalRepo = "/Users/a/proj",
        machineId = hostA,
        ownedPaths = @["src/core.nim"],
        repoId = sharedRepoId
      )
      check resAOverlap != nil and resAOverlap.hasKey("error")
      check resAOverlap["error"].getStr().contains("Ownership overlap")

      # 2. Legacy hash lacking repo_id falls back safely to canonical_repo
      let leg1 = createStrandRedis(
        strandId = tidLegacy1,
        project = "proj",
        strandPath = "/workspace/proj/leg1",
        branch = "strand/" & tidLegacy1,
        baseBranch = "main",
        baseCommit = headSha,
        author = "w1",
        authorPubkey = "w1",
        orchestrator = "orch-1",
        canonicalRepo = "/legacy/repo-one",
        machineId = hostA,
        ownedPaths = @["src/leg.nim"],
        repoId = ""
      )
      check leg1 != nil and not leg1.hasKey("error")
      # Different canonical_repo without repo_id -> allowed
      let leg2 = createStrandRedis(
        strandId = tidLegacy2,
        project = "proj",
        strandPath = "/workspace/proj/leg2",
        branch = "strand/" & tidLegacy2,
        baseBranch = "main",
        baseCommit = headSha,
        author = "w2",
        authorPubkey = "w2",
        orchestrator = "orch-1",
        canonicalRepo = "/legacy/repo-two",
        machineId = hostB,
        ownedPaths = @["src/leg.nim"],
        repoId = ""
      )
      check leg2 != nil and not leg2.hasKey("error")
      # Same canonical_repo without repo_id -> rejected
      let legConflict = createStrandRedis(
        strandId = nextId("legacy-conflict"),
        project = "proj",
        strandPath = "/workspace/proj/leg3",
        branch = "strand/leg3",
        baseBranch = "main",
        baseCommit = headSha,
        author = "w3",
        authorPubkey = "w3",
        orchestrator = "orch-1",
        canonicalRepo = "/legacy/repo-one",
        machineId = hostB,
        ownedPaths = @["src/leg.nim"],
        repoId = ""
      )
      check legConflict != nil and legConflict.hasKey("error")

      # 6. strands:by_path lookup/delete on Host A does NOT overwrite or delete Host B's mapping
      let resANonOverlap = createStrandRedis(
        strandId = tidA,
        project = "proj",
        strandPath = sharedStrandPath,
        branch = "strand/" & tidA,
        baseBranch = "main",
        baseCommit = headSha,
        author = "worker-a",
        authorPubkey = "worker-a",
        orchestrator = "orch-1",
        canonicalRepo = "/Users/a/proj",
        machineId = hostA,
        ownedPaths = @["src/other.nim"],
        repoId = sharedRepoId
      )
      check resANonOverlap != nil and not resANonOverlap.hasKey("error")
      check resolveStrandByPathRedis(sharedStrandPath, hostA)["id"].getStr().toLowerAscii == tidA.toLowerAscii
      check resolveStrandByPathRedis(sharedStrandPath, hostB)["id"].getStr().toLowerAscii == tidB.toLowerAscii
      discard pruneStrandRedis(tidA)
      check resolveStrandByPathRedis(sharedStrandPath, hostA) == nil
      check resolveStrandByPathRedis(sharedStrandPath, hostB)["id"].getStr().toLowerAscii == tidB.toLowerAscii

      # Switch local host to Host A for safety guard checks
      putEnv("VINE_MACHINE_ID", hostA)

      # Strict remote ownership: machine_id != getMachineId() is remote even if path exists locally
      check dirExists(repo)
      check isRemoteStrand(%*{"machine_id": hostB, "strand_path": repo}, repo) == true
      check isRemoteStrand(%*{"machine_id": hostA, "strand_path": repo}, repo) == false
      check isRemoteStrand(%*{"machine_id": "", "strand_path": repo}, repo) == false
      check isRemoteStrand(%*{"strand_path": repo}, repo) == false

      # 3. vine new on Host A with same task ID does NOT ghost-prune Host B's live strand
      let (_, ghostCode) = doStrandNew(
        taskId = tidB,
        repoDirParam = repo,
        branchParam = "strand/" & tidB & "-dup",
        forceWorktree = true
      )
      check ghostCode != 0
      let stillAlive = getStrandRedis(tidB)
      check stillAlive != nil and not stillAlive.hasKey("error")
      check stillAlive["machine_id"].getStr() == hostB

      # 5. gate / submit fail closed with remote_strand_owner; strands without remote_ref fail closed on audit/weave with remote_ref_missing
      let (gRes, gCode) = doBraidGate(branchParam = tidB, strandDirParam = tidB)
      check gCode != 0
      check gRes["status"].getStr() == "remote_strand_owner"
      check gRes["error"].getStr().contains(hostB)

      let (subRes, subCode) = doStrandSubmit(strandDirParam = tidB, authorParam = "vine-worker-a")
      check subCode != 0
      check subRes["status"].getStr() == "remote_strand_owner"
      check subRes["error"].getStr().contains(hostB)

      let (inspRes, inspCode) = doStrandAuditInspect(taskIdParam = tidB)
      check inspCode != 0
      check inspRes["status"].getStr() == "remote_ref_missing"

      let (appRes, appCode) = doStrandAudit("approve", strandDirParam = tidB, auditorParam = "vine-auditor-a", evidenceParam = "src/core.nim:V")
      check appCode != 0
      check appRes["status"].getStr() == "remote_ref_missing"

      let (rejRes, rejCode) = doStrandAudit("reject", strandDirParam = tidB, auditorParam = "vine-auditor-a", reasonParam = "defect")
      check rejCode != 0
      check rejRes["status"].getStr() == "remote_ref_missing"

      let (wRes, wCode) = doBraidWeave(branchParam = tidB, strandDirParam = tidB)
      check wCode != 0
      check wRes["status"].getStr() == "remote_ref_missing"

      # 7. vine status on Host A reports remote: true, machine_id, repo_id without running git -C on nonexistent path
      let stJsonRes = runVineInProcess(["status", tidB, "--json"])
      check stJsonRes.code == 0
      let stJson = parseJson(stJsonRes.outStr)
      check stJson["remote"].getBool() == true
      check stJson["machine_id"].getStr() == hostB
      check stJson["repo_id"].getStr() == sharedRepoId
      let stHumanRes = runVineInProcess(["status", tidB])
      check stHumanRes.code == 0
      check stHumanRes.outStr.contains(hostB)
      check stHumanRes.outStr.contains("[REMOTE]")

      # 4. vine prune --apply on Host A skips Host B's strand; --all-machines removes Redis entry only
      let prLocal = doStrandPrune(repoDirParam = repo, maxAgeHours = 0.0, dryRun = false, allMachines = false)
      var prunedIdsLocal: seq[string] = @[]
      for p in prLocal["pruned"]:
        prunedIdsLocal.add(p["task_id"].getStr().toLowerAscii)
      check tidB.toLowerAscii notin prunedIdsLocal
      let bAfterLocalPrune = getStrandRedis(tidB)
      check bAfterLocalPrune != nil and not bAfterLocalPrune.hasKey("error")

      let prAll = doStrandPrune(repoDirParam = repo, maxAgeHours = 0.0, dryRun = false, allMachines = true)
      var foundBRemoteGc = false
      for p in prAll["pruned"]:
        if p["task_id"].getStr().toLowerAscii == tidB.toLowerAscii:
          foundBRemoteGc = true
          check p["remote_gc"].getBool() == true
      check foundBRemoteGc == true
      let bAfterAllPrune = getStrandRedis(tidB)
      check bAfterAllPrune == nil or bAfterAllPrune.hasKey("error")

  test "cross-host remote ref transport, Redis reports, TTL, and negative controls":
    sandbox:
      allow(nfos.osprocPluginInstance)
      let origMachine = getEnv("VINE_MACHINE_ID")
      let origRemote = getEnv("VINE_GIT_REMOTE")
      defer:
        if origMachine.len > 0: putEnv("VINE_MACHINE_ID", origMachine) else: delEnv("VINE_MACHINE_ID")
        if origRemote.len > 0: putEnv("VINE_GIT_REMOTE", origRemote) else: delEnv("VINE_GIT_REMOTE")
        setCurrentDir(origCwd)

      # Truncation contract: preserves header and tail within maxBytes
      let headerMark = "HEADER_SENTINEL_TOP_LINE\n"
      let tailMark = "\nTAIL_SENTINEL_BOTTOM_LINE"
      let hugeBody = headerMark & repeat("X", 2000) & tailMark
      let (truncOut, wasTrunc) = truncateReportHeaderTail(hugeBody, maxBytes = 512)
      check wasTrunc == true
      check truncOut.len <= 512
      check truncOut.startsWith(headerMark)
      check truncOut.endsWith(tailMark)
      check truncOut.contains("VINE REPORT TRUNCATED")
      let (smallOut, smallTrunc) = truncateReportHeaderTail("small report", maxBytes = 512)
      check smallTrunc == false
      check smallOut == "small report"

      let hostB = "host-b-" & $getCurrentProcessId()
      let hostA = "host-a-" & $getCurrentProcessId()
      let baseDir = testTmpDir / ("xhost_" & $taskCounter & "_" & $getCurrentProcessId())
      let bareRemote = baseDir / "origin.git"
      let repoB = baseDir / "checkout_b"
      let repoA = baseDir / "checkout_a"
      createDir(baseDir)
      defer:
        setCurrentDir(origCwd)
        if dirExists(baseDir): removeDir(baseDir)

      check execCmdEx("git init --bare -b main -q " & quoteShell(bareRemote)).exitCode == 0
      createDir(repoB)
      check execCmdEx("git init -b main -q " & quoteShell(repoB)).exitCode == 0
      check execCmdEx("git -C " & quoteShell(repoB) & " config user.email b@vine.local").exitCode == 0
      check execCmdEx("git -C " & quoteShell(repoB) & " config user.name HostB").exitCode == 0
      createDir(repoB / "src")
      createDir(repoB / "tests")
      writeFile(repoB / "src" / "app.nim", "proc main*(): string = \"base\"\n")
      writeFile(repoB / "tests" / "test_app.nim", "assert true\n")
      writeFile(repoB / "vine.toml", "[repo]\nid = \"vine/xhost-test\"\n\n[verification]\ntest_command = \"true\"\n\n[remote]\nname = \"origin\"\n")
      check execCmdEx("git -C " & quoteShell(repoB) & " add .").exitCode == 0
      check execCmdEx("git -C " & quoteShell(repoB) & " commit -q -m init").exitCode == 0
      check execCmdEx("git -C " & quoteShell(repoB) & " remote add origin " & quoteShell(bareRemote)).exitCode == 0
      check execCmdEx("git -C " & quoteShell(repoB) & " push -q -u origin main").exitCode == 0

      check execCmdEx("git clone -q " & quoteShell(bareRemote) & " " & quoteShell(repoA)).exitCode == 0
      check execCmdEx("git -C " & quoteShell(repoA) & " config user.email a@vine.local").exitCode == 0
      check execCmdEx("git -C " & quoteShell(repoA) & " config user.name HostA").exitCode == 0

      # Host B creates and submits strand (pushes r1 + latest ref)
      putEnv("VINE_MACHINE_ID", hostB)
      let tid = nextId("xhost-flow")
      let (newRes, newCode) = doStrandNew(
        taskId = tid,
        repoDirParam = repoB,
        branchParam = "strand/" & tid,
        forceWorktree = true
      )
      check newCode == 0
      let strandB = newRes["strand_path"].getStr()
      defer:
        discard execCmdEx("git -C " & quoteShell(repoB) & " worktree remove --force " & quoteShell(strandB))
        discard execCmdEx("git -C " & quoteShell(repoB) & " worktree prune")
        if dirExists(strandB.parentDir()): removeDir(strandB.parentDir())

      writeFile(strandB / "src" / "app.nim", "import helper\nproc main*(): string = greet()\n")
      writeFile(strandB / "src" / "helper.nim", "proc greet*(): string = \"v1\"\n")
      check execCmdEx("git -C " & quoteShell(strandB) & " add src/app.nim src/helper.nim").exitCode == 0
      check execCmdEx("git -C " & quoteShell(strandB) & " commit -q -m v1").exitCode == 0
      let r1Sha = resolveHeadCommit(strandB)

      let (sub1, sub1Code) = doStrandSubmit(
        strandDirParam = strandB,
        authorParam = "vine-worker-b",
        allowNoChangelog = true,
        noNotify = true
      )
      check sub1Code == 0
      check sub1["head_commit"].getStr() == r1Sha
      check sub1["remote_ref"].getStr() == "refs/vine/strands/" & tid.toLowerAscii & "/latest"
      check sub1["remote_round_ref"].getStr() == "refs/vine/strands/" & tid.toLowerAscii & "/r1"
      check sub1["submit_round"].getInt() == 1
      let m1 = getStrandRedis(tid)
      check m1["head_commit"].getStr() == r1Sha
      check m1["head_commit"].getStr() != m1["merge_tree_sha"].getStr()

      # Host A: remote vine sync fails closed with remote_strand_owner
      putEnv("VINE_MACHINE_ID", hostA)
      let (syncRem, syncRemCode) = doStrandSync(strandDirParam = tid)
      check syncRemCode != 0
      check syncRem["status"].getStr() == "remote_strand_owner"

      # Host A: audit inspect fetches refs/vine/remote/<tid> and verifies merge_tree_sha
      let (insp1, insp1Code) = doStrandAuditInspect(strandDirParam = repoA, taskIdParam = tid)
      check insp1Code == 0
      check insp1["remote"].getBool() == true
      check insp1["head_commit"].getStr() == r1Sha
      check insp1["diff"].getStr().contains("proc greet*(): string = \"v1\"")

      # Host A: repo_not_found fails closed when cwd doesn't match repo_id; succeeds once cwd is repoA
      let (rejRes, rejCode) = doStrandAudit(
        action = "reject",
        strandDirParam = tid,
        auditorParam = "vine-auditor-a",
        reasonParam = "Need v2 greeting in src/helper.nim",
        noNotify = true
      )
      check rejCode != 0
      check rejRes["status"].getStr() == "repo_not_found"

      setCurrentDir(repoA)
      let (rejOk, rejOkCode) = doStrandAudit(
        action = "reject",
        strandDirParam = tid,
        auditorParam = "vine-auditor-a",
        reasonParam = "Need v2 greeting in src/helper.nim",
        noNotify = true
      )
      check rejOkCode == 0
      check rejOk["audit_round"].getInt() == 1
      check rejOk["last_rejected_ref"].getStr() == "refs/vine/strands/" & tid.toLowerAscii & "/r1"
      let mRej = getStrandRedis(tid)
      check mRej["last_rejected_commit"].getStr() == r1Sha
      check mRej["last_rejected_ref"].getStr() == "refs/vine/strands/" & tid.toLowerAscii & "/r1"

      # Host B amends (forces non-FF update!) and resubmits -> pushes r2 + lease-checked latest
      putEnv("VINE_MACHINE_ID", hostB)
      setCurrentDir(origCwd)
      writeFile(strandB / "src" / "helper.nim", "proc greet*(): string = \"v2\"\n")
      check execCmdEx("git -C " & quoteShell(strandB) & " add src/helper.nim").exitCode == 0
      check execCmdEx("git -C " & quoteShell(strandB) & " commit --amend -q -m v2").exitCode == 0
      let r2Sha = resolveHeadCommit(strandB)
      check r2Sha != r1Sha

      let (sub2, sub2Code) = doStrandSubmit(
        strandDirParam = strandB,
        authorParam = "vine-worker-b",
        allowNoChangelog = true,
        noNotify = true
      )
      check sub2Code == 0
      check sub2["head_commit"].getStr() == r2Sha
      check sub2["remote_round_ref"].getStr() == "refs/vine/strands/" & tid.toLowerAscii & "/r2"
      check sub2["submit_round"].getInt() == 2

      # Host A: negative control - mismatched head_commit fails closed with remote_ref_mismatch
      putEnv("VINE_MACHINE_ID", hostA)
      setCurrentDir(repoA)
      let badFetch = fetchStrandRef(repoA, "origin", tid, "0000000000000000000000000000000000000000", remoteRefOverride = "refs/vine/strands/" & tid.toLowerAscii & "/latest")
      check badFetch.ok == false
      check badFetch.status == "remote_ref_mismatch"

      # Host A: inspect --since-last-reject diffs r1..r2, then approve round 2
      let (insp2, insp2Code) = doStrandAuditInspect(strandDirParam = repoA, taskIdParam = tid, sinceLastReject = true)
      check insp2Code == 0
      check insp2["delta_diff"].getStr().contains("\"v2\"")
      check insp2["delta_diff"].getStr().contains("\"v1\"")

      let (appRes, appCode) = doStrandAudit(
        action = "approve",
        strandDirParam = tid,
        auditorParam = "vine-auditor-a",
        evidenceParam = "Verified src/helper.nim:greet v2 and src/app.nim:main on fetched remote ref.",
        noNotify = true
      )
      check appCode == 0
      check appRes["audit_round"].getInt() == 2

      # Verify vine report lists and reads reports from Redis
      let listOut = runVineInProcess(["report", tid, "--list", "--json"])
      check listOut.code == 0
      let listJson = parseJson(listOut.outStr)
      var repNames: seq[string] = @[]
      for n in listJson["reports"]: repNames.add(n.getStr())
      check "gate-latest.md" in repNames
      check "audit-round-1.md" in repNames
      check "audit-round-2.md" in repNames
      check "audit-latest.md" in repNames

      let readOut = runVineInProcess(["report", tid, "--name", "audit-round-1.md", "--json"])
      check readOut.code == 0
      let readJson = parseJson(readOut.outStr)
      check readJson["audit_round"].getStr() == "1"
      check readJson["content"].getStr().contains("Need v2 greeting")

      # Host A: weave --push fast-forwards local main, expires reports (30d TTL), and pushes main to bare remote
      let (wRes, wCode) = doBraidWeave(branchParam = tid, strandDirParam = tid, pushBase = true, noNotify = true)
      check wCode == 0
      check wRes["remote"].getBool() == true
      check wRes["pushed"].getBool() == true
      check resolveHeadCommit(repoA) == r2Sha
      let (bareMainOut, bareMainCode) = execCmdEx("git -C " & quoteShell(bareRemote) & " rev-parse refs/heads/main")
      check bareMainCode == 0
      check bareMainOut.strip() == r2Sha

      # Verify 30-day TTL applied to Redis report index and hash
      if isRedisAvailable():
        let pfx = loadRedisConfig().prefix
        let idxTtl = executeRawRedis(["TTL", reportIndexKey(pfx, tid)])
        let repTtl = executeRawRedis(["TTL", reportHashKey(pfx, tid, "audit-latest.md")])
        check idxTtl != nil and idxTtl.kind == JInt and idxTtl.getInt() > 0 and idxTtl.getInt() <= ReportTtlSeconds
        check repTtl != nil and repTtl.kind == JInt and repTtl.getInt() > 0 and repTtl.getInt() <= ReportTtlSeconds

      # Push failure negative control: bad remote leaves strand unsubmitted
      putEnv("VINE_MACHINE_ID", hostB)
      setCurrentDir(origCwd)
      let tidFail = nextId("xhost-push-fail")
      let (nfRes, nfCode) = doStrandNew(
        taskId = tidFail,
        repoDirParam = repoB,
        branchParam = "strand/" & tidFail,
        forceWorktree = true
      )
      check nfCode == 0
      let strandFail = nfRes["strand_path"].getStr()
      defer:
        discard execCmdEx("git -C " & quoteShell(repoB) & " worktree remove --force " & quoteShell(strandFail))
        discard execCmdEx("git -C " & quoteShell(repoB) & " worktree prune")
        if dirExists(strandFail.parentDir()): removeDir(strandFail.parentDir())
      writeFile(strandFail / "src" / "helper.nim", "proc greet*(): string = \"fail\"\n")
      writeFile(strandFail / "src" / "app.nim", "import helper\nproc main*(): string = greet() & \"!\"\n")
      check execCmdEx("git -C " & quoteShell(strandFail) & " add src/helper.nim src/app.nim").exitCode == 0
      check execCmdEx("git -C " & quoteShell(strandFail) & " commit -q -m fail").exitCode == 0
      check execCmdEx("git -C " & quoteShell(repoB) & " remote add broken /nonexistent/bare.git").exitCode == 0
      let (pfRes, pfCode) = doStrandSubmit(
        strandDirParam = strandFail,
        authorParam = "vine-worker-b",
        allowNoChangelog = true,
        noNotify = true,
        remoteParam = "broken"
      )
      check pfCode != 0
      check pfRes["status"].getStr() == "remote_push_failed"
      let mFail = getStrandRedis(tidFail)
      check mFail["state"].getStr() != "SUBMITTED"

  test "vine own updates ownership, rejects sibling overlaps, clears stale tokens; targeted vine prune removes only target":
    sandbox:
      allow(nfos.osprocPluginInstance)
      let repo = createRepo("own-and-prune-repo")
      commitFile(repo, "src/a.nim", "proc a*(): int = 1\n", "add a")
      commitFile(repo, "src/b.nim", "proc b*(): int = 2\n", "add b")
      commitFile(repo, "src/c.nim", "proc c*(): int = 3\n", "add c")

      let tidA = nextId("own-a")
      let tidB = nextId("own-b")
      let (mA, cA) = doStrandNew(tidA, repoDirParam = repo, parentBranch = "main", ownPaths = @["src/a.nim"])
      check cA == 0
      let dirA = mA["strand_path"].getStr()
      let (mB, cB) = doStrandNew(tidB, repoDirParam = repo, parentBranch = "main", ownPaths = @["src/b.nim"])
      check cB == 0
      let dirB = mB["strand_path"].getStr()

      # 1. Edit outside owned scope fails gate with ExitGateOwnershipViolation (9),
      #    then vine own --add expands owned_paths and gate passes (0).
      commitFile(dirA, "src/c.nim", "proc c*(): int = 30\n", "edit c outside own")
      let (gFail, gFailCode) = doBraidGate(
        strandDirParam = dirA, baseRefParam = "main",
        allowNoChangelog = true, testCmdParam = "nim check --hints:off src/c.nim"
      )
      check gFailCode == ExitGateOwnershipViolation
      check gFail["status"].getStr() == "ownership_violation"

      let addOut = runVineInProcess(["own", tidA, "--add", "src/c.nim", "--json"])
      check addOut.code == 0
      let addJson = parseJson(addOut.outStr)
      check addJson["status"].getStr() == "updated"
      check addJson["owned_paths"] == % @["src/a.nim", "src/c.nim"]

      let (gPass, gPassCode) = doBraidGate(
        strandDirParam = dirA, baseRefParam = "main",
        allowNoChangelog = true, testCmdParam = "nim check --hints:off src/c.nim"
      )
      check gPassCode == 0
      check gPass["status"].getStr() == "green"

      # 2. Overlapping sibling ownership via --add and --set is rejected with exit 9 and preserves original owned_paths
      let (ovAdd, ovAddCode) = doStrandOwn(tidA, addPaths = @["src/b.nim"])
      check ovAddCode == ExitGateOwnershipViolation
      check ovAdd["status"].getStr() == "ownership_conflict"
      check parseJsonStringList(getStrandRedis(tidA), "owned_paths") == @["src/a.nim", "src/c.nim"]

      let (ovSet, ovSetCode) = doStrandOwn(tidA, setPaths = @["src/b.nim"], useSet = true)
      check ovSetCode == ExitGateOwnershipViolation
      check ovSet["status"].getStr() == "ownership_conflict"
      check parseJsonStringList(getStrandRedis(tidA), "owned_paths") == @["src/a.nim", "src/c.nim"]

      # 3. --remove / --set clears stale gate_token, audit_token, inspected_tree_sha and resets state to PROVISIONED
      discard updateGateRedis(tidA, "GATE_PASSED", "tok-gate-123", "tree-abc", "out-xyz")
      discard inspectStrandRedis(tidA, "tree-abc")
      let ratified = ratifyStrandRedis(tidA, "vine-auditor-pub", "vine-auditor-z", "tok-audit-456", "ok")
      check ratified["status"].getStr() == "OK"
      check ratified["state"].getStr() == "RATIFIED"

      let (remRes, remCode) = doStrandOwn(tidA, removePaths = @["src/c.nim"])
      check remCode == 0
      check remRes["status"].getStr() == "updated"
      check remRes["owned_paths"] == % @["src/a.nim"]
      check remRes["state"].getStr() == "PROVISIONED"
      check remRes["tokens_cleared"].getBool() == true
      let mAfterRem = getStrandRedis(tidA)
      check mAfterRem["state"].getStr() == "PROVISIONED"
      check mAfterRem["status"].getStr() == "PROVISIONED"
      check mAfterRem["lifecycle_state"].getStr() == "PROVISIONED"
      check mAfterRem.getOrDefault("gate_token").getStr("") == ""
      check mAfterRem.getOrDefault("audit_token").getStr("") == ""
      check mAfterRem.getOrDefault("inspected_tree_sha").getStr("") == ""

      # --set with empty string clears owned_paths to [] and rejects combining --set with --add/--remove
      let badCombo = runVineInProcess(["own", tidA, "--set", "src/a.nim", "--add", "src/c.nim"])
      check badCombo.code == 2
      let clearRes = runVineInProcess(["own", tidA, "--set", "", "--json"])
      check clearRes.code == 0
      let clearJson = parseJson(clearRes.outStr)
      check clearJson["owned_paths"] == newJArray()
      check parseJsonStringList(getStrandRedis(tidA), "owned_paths").len == 0

      # 4. Targeted prune removes ONLY targetId (worktree + Redis) while leaving active sibling untouched
      let unknownPrune = doStrandPrune(repoDirParam = repo, dryRun = false, taskIdParam = "nonexistent-task-xyz")
      check unknownPrune["status"].getStr() == "not_found"
      check unknownPrune["pruned_count"].getInt() == 0

      let dropUnknownCli = runVineInProcess(["drop", "nonexistent-task-xyz", "--repo", repo])
      check dropUnknownCli.code == 1

      # Remote strand blocked without --all-machines
      let tidRemote = nextId("own-remote")
      let remoteRes = createStrandRedis(
        strandId = tidRemote,
        project = "own-and-prune-repo",
        strandPath = "/tmp/remote-path/" & tidRemote,
        branch = "strand/" & tidRemote,
        baseBranch = "main",
        baseCommit = gitOk(repo, "rev-parse main"),
        author = "remote-worker",
        authorPubkey = "remote-worker",
        orchestrator = "orch",
        canonicalRepo = repo,
        machineId = "other-host-999"
      )
      check remoteRes["status"].getStr() == "OK"
      let remBlocked = doStrandPrune(repoDirParam = repo, dryRun = false, allMachines = false, taskIdParam = tidRemote)
      check remBlocked["status"].getStr() == "remote_strand_blocked"
      check remBlocked["pruned_count"].getInt() == 0
      check getStrandRedis(tidRemote).hasKey("id")

      # Remote strand allowed with --all-machines (Redis-only GC)
      let remAllowed = doStrandPrune(repoDirParam = repo, dryRun = false, allMachines = true, taskIdParam = tidRemote)
      check remAllowed["pruned_count"].getInt() == 1
      check remAllowed["pruned"][0]["task_id"].getStr() == tidRemote
      check remAllowed["pruned"][0]["reason"].getStr() == "targeted"
      check remAllowed["pruned"][0]["remote_gc"].getBool() == true

      # Local targeted prune removes tidA only; tidB stays intact
      let targetPrune = doStrandPrune(repoDirParam = repo, dryRun = false, taskIdParam = tidA)
      check targetPrune["pruned_count"].getInt() == 1
      check targetPrune["pruned"][0]["task_id"].getStr() == tidA
      check targetPrune["pruned"][0]["reason"].getStr() == "targeted"
      check not dirExists(dirA)
      let aAfter = getStrandRedis(tidA)
      check aAfter == nil or aAfter.hasKey("error")
      check dirExists(dirB)
      let bAfter = getStrandRedis(tidB)
      check bAfter != nil and not bAfter.hasKey("error") and bAfter.getOrDefault("id").getStr() == tidB

      # Cleanup tidB via targeted CLI drop alias
      let dropB = runVineInProcess(["drop", tidB, "--repo", repo, "--apply"])
      check dropB.code == 0
      let dropBJson = parseJson(dropB.outStr)
      check dropBJson["pruned_count"].getInt() == 1
      check not dirExists(dirB)
teardownSuite()

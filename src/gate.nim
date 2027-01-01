# /Users/eek/Development/vine/src/gate.nim
# The Two-Key Integration Gate for Braid (Zero Green Mirage).

import std/[os, osproc, strutils, json, times, tables, sets, algorithm]
import config, strand, crypto, process, notify, redis_client, journal, cache, transport, reports
export notify, reports

const
  ExitGateSuccess* = 0
  ExitGateConflict* = 1
  ExitGateFailure* = 2
  ExitGateTwoPointViolation* = 3
  ExitGateTimeout* = 4
  ExitGateChangelogViolation* = 5
  ExitGateAuditViolation* = 6
  ExitGateDefeatDeviceViolation* = 7
  ExitGateContractTampered* = 8
  ExitGateOwnershipViolation* = 9
  ExitGateStaleContract* = 10
  ExitGateBaseDiverged* = 11
  ExitGateRedMirage* = 12
  ExitGateEpicIntegration* = 13

type BraidWeaveProc* = proc(
  branchParam: string = "",
  baseRefParam: string = "",
  strandDirParam: string = "",
  force: bool = false,
  allowNoTests: bool = false,
  allowNoChangelog: bool = false,
  allowUnaudited: bool = false,
  noNotify: bool = false,
  testCmdParam: string = "",
  timeoutSecParam: float = 0.0,
  forceRetest: bool = false,
  pushBase: bool = false,
  remoteParam: string = ""
): tuple[output: JsonNode, exitCode: int] {.nimcall.}

var gBraidWeaveProc*: BraidWeaveProc = nil

proc recordGateFailure*(strandTaskId: string, priorState: string, errMsg: string) =
  if strandTaskId.len == 0: return
  let restingState = if priorState in ["SUBMITTED", "READY_FOR_AUDIT", "RATIFIED", "AUDIT_RATIFIED", "PROVISIONED"]: priorState else: "IN_PROGRESS"
  var extraObj = newJObject()
  extraObj["last_gate_error"] = %errMsg
  extraObj["verified_test_command"] = %""
  discard updateGateRedis(strandTaskId, restingState, extraJson = $extraObj)

const ChangelogFilenames* = [
  "CHANGELOG.md", "changelog.md",
  "CHANGES.md", "changes.md",
  "HISTORY.md", "history.md",
  "NEWS.md", "news.md"
]

proc findChangelogFile*(dir: string): string =
  for fn in ChangelogFilenames:
    if fileExists(dir / fn):
      return fn
  return ""

proc hasUnreleasedSection*(content: string): bool =
  for line in content.splitLines():
    let t = line.strip()
    if t.startsWith("## "):
      var heading = t[3..^1].strip().toLowerAscii
      if heading.startsWith("[") and heading.find(']') > 0:
        heading = heading[1 ..< heading.find(']')].strip()
      if heading == "unreleased" or heading.startsWith("unreleased"):
        return true
  return false

proc ensureUnreleasedSection*(content: string): string =
  if hasUnreleasedSection(content):
    return content

  var lines = content.splitLines()
  var insertIdx = -1

  for i, line in lines:
    let t = line.strip()
    if t.startsWith("## "):
      let lower = t.toLowerAscii
      if not lower.contains("changelog") and not lower.contains("table of contents"):
        insertIdx = i
        break

  if insertIdx >= 0:
    lines = lines[0 ..< insertIdx] & @["## [Unreleased]", "", "### Added", ""] & lines[insertIdx .. ^1]
  else:
    if lines.len > 0 and lines[^1].strip().len > 0:
      lines.add("")
    lines.add("## [Unreleased]")
    lines.add("")
    lines.add("### Added")
    lines.add("")

  return lines.join("\n")

proc addChangelogEntry*(content: string, entry: string, section: string = "Added"): string =
  let ensured = ensureUnreleasedSection(content)
  var lines = ensured.splitLines()

  var unreleasedIdx = -1
  var nextReleaseIdx = lines.len

  for i, line in lines:
    let t = line.strip()
    if t.startsWith("## "):
      var heading = t[3..^1].strip().toLowerAscii
      if heading.startsWith("[") and heading.find(']') > 0:
        heading = heading[1 ..< heading.find(']')].strip()
      if heading == "unreleased" or heading.startsWith("unreleased"):
        unreleasedIdx = i
      elif unreleasedIdx >= 0:
        nextReleaseIdx = i
        break

  if unreleasedIdx < 0:
    return content & "\n\n## [Unreleased]\n\n### " & section & "\n- " & entry & "\n"

  let effSection = if section.strip().len > 0: section.strip() else: "Added"
  let targetSecHeader = "### " & effSection

  var secIdx = -1
  for i in (unreleasedIdx + 1) ..< nextReleaseIdx:
    let t = lines[i].strip()
    if t.startsWith("### "):
      let secName = t[4..^1].strip().toLowerAscii
      if secName == effSection.toLowerAscii or secName == ("[" & effSection.toLowerAscii & "]"):
        secIdx = i
        break

  let entryLine = "- " & entry.strip()

  if secIdx >= 0:
    var insertAt = secIdx + 1
    while insertAt < nextReleaseIdx:
      let t = lines[insertAt].strip()
      if t.startsWith("- ") or t.startsWith("* "):
        inc insertAt
      elif t.len == 0 and insertAt + 1 < nextReleaseIdx and (lines[insertAt + 1].strip().startsWith("- ") or lines[insertAt + 1].strip().startsWith("* ")):
        inc insertAt
      else:
        break
    lines.insert(entryLine, insertAt)
  else:
    var insertAt = unreleasedIdx + 1
    while insertAt < nextReleaseIdx and lines[insertAt].strip().len == 0:
      inc insertAt
    lines = lines[0 ..< insertAt] & @[targetSecHeader, entryLine, ""] & lines[insertAt .. ^1]

  return lines.join("\n")

proc hasUnreleasedEntry*(content: string, entry: string): bool =
  let needle = entry.strip()
  if needle.len == 0:
    return false
  let lines = content.splitLines()
  var inUnreleased = false
  for line in lines:
    let t = line.strip()
    if t.startsWith("## "):
      var heading = t[3..^1].strip().toLowerAscii
      if heading.startsWith("[") and heading.find(']') > 0:
        heading = heading[1 ..< heading.find(']')].strip()
      if heading == "unreleased" or heading.startsWith("unreleased"):
        inUnreleased = true
      elif inUnreleased:
        break
    elif inUnreleased:
      if t == "- " & needle or t == "* " & needle:
        return true
  return false

proc resolveProjectName*(strandDir: string, manifest: JsonNode = nil): string

proc doChangelogOperation*(
  dir: string = "",
  entry: string = "",
  section: string = "Added",
  ensureUnreleased: bool = false,
  checkOnly: bool = false,
  baseRefParam: string = "",
  epicParam: string = "",
  localOnly: bool = false,
  listQueued: bool = false,
  assembleQueued: bool = false,
  jsonOut: bool = false
): tuple[output: string, exitCode: int] =
  let targetDir = if dir.len > 0: dir.normalizedPath else: getCurrentDir()
  var changelogFile = findChangelogFile(targetDir)

  let isGitDir = dirExists(targetDir / ".git") or fileExists(targetDir / ".git")
  let needsEpicResolution = listQueued or assembleQueued or epicParam.len > 0 or (entry.len > 0 and (not localOnly) and isGitDir)

  var manifest: JsonNode = nil
  var projectName = ""
  var parentBranch = ""
  var curBranch = ""
  var effectiveEpic = ""
  var taskId = ""
  var author = ""

  if needsEpicResolution:
    manifest = findStrandManifest(targetDir)
    projectName = resolveProjectName(targetDir, manifest)

    if manifest != nil:
      parentBranch = manifest.getOrDefault("parent_branch").getStr(manifest.getOrDefault("base_branch").getStr(""))
    if parentBranch.len == 0 and isGitDir:
      let (pbOut, pbCode) = execCmdEx("git -C " & quoteShell(targetDir) & " config vine.parentBranch")
      if pbCode == 0:
        parentBranch = pbOut.strip()

    if isGitDir:
      let (cbOut, cbCode) = execCmdEx("git -C " & quoteShell(targetDir) & " rev-parse --abbrev-ref HEAD")
      if cbCode == 0:
        curBranch = cbOut.strip()

    effectiveEpic = if epicParam.len > 0: epicParam
                    elif parentBranch.startsWith("epic/"): parentBranch
                    elif (listQueued or assembleQueued) and curBranch.startsWith("epic/"): curBranch
                    else: ""

    if manifest != nil:
      taskId = manifest.getOrDefault("task_id").getStr(manifest.getOrDefault("id").getStr(""))
    if taskId.len == 0 and isGitDir:
      let (tidOut, tidCode) = execCmdEx("git -C " & quoteShell(targetDir) & " config vine.taskId")
      if tidCode == 0:
        taskId = tidOut.strip()
    if taskId.len == 0:
      if curBranch.len > 0 and curBranch != "HEAD":
        taskId = curBranch
      else:
        taskId = targetDir.splitPath.tail

    author = getEnv("RHIZO_AGENT_ID", "").strip()
    if author.len == 0:
      author = getEnv("RHIZO_AGENT_NAME", "").strip()
    if author.len == 0 and manifest != nil:
      author = manifest.getOrDefault("author").getStr("")
    if author.len == 0:
      author = resolveSessionAgent()

  if listQueued:
    if effectiveEpic.len == 0:
      let msg = "No epic branch detected. Pass --epic <epic_branch> or run inside an epic strand/branch."
      if jsonOut:
        return (pretty(%*{"status": "error", "error": msg}), 1)
      return (msg, 1)
    let res = changelogListRedis(projectName, effectiveEpic)
    if res == nil or res.kind != JObject or res.hasKey("error"):
      let errMsg = if res != nil and res.kind == JObject and res.hasKey("error"): res["error"].getStr() else: "Failed to query epic changelog queue."
      if jsonOut:
        return (pretty(%*{"status": "error", "error": errMsg}), 1)
      return (errMsg, 1)
    if jsonOut:
      return (pretty(res), 0)
    let entries = res.getOrDefault("entries")
    if entries == nil or entries.kind != JArray or entries.len == 0:
      return ("[CHANGELOG] No queued entries for '" & effectiveEpic & "'.", 0)
    var lines = @["[CHANGELOG] Queued entries for '" & effectiveEpic & "' (" & $entries.len & "):"]
    for item in entries:
      let sec = item.getOrDefault("section").getStr("Added")
      let ent = item.getOrDefault("entry").getStr("")
      let tid = item.getOrDefault("task_id").getStr("")
      lines.add("  - [" & sec & "] " & ent & " (task: " & tid & ")")
    return (lines.join("\n"), 0)

  if assembleQueued:
    if effectiveEpic.len == 0:
      let msg = "No epic branch detected. Pass --epic <epic_branch> or run inside an epic strand/branch."
      if jsonOut:
        return (pretty(%*{"status": "error", "error": msg}), 1)
      return (msg, 1)
    let res = changelogListRedis(projectName, effectiveEpic)
    if res == nil or res.kind != JObject or res.hasKey("error"):
      let errMsg = if res != nil and res.kind == JObject and res.hasKey("error"): res["error"].getStr() else: "Failed to query epic changelog queue."
      if jsonOut:
        return (pretty(%*{"status": "error", "error": errMsg}), 1)
      return (errMsg, 1)
    let entries = res.getOrDefault("entries")
    if entries == nil or entries.kind != JArray or entries.len == 0:
      if jsonOut:
        return (pretty(%*{
          "status": "OK",
          "epic_branch": effectiveEpic,
          "assembled": 0,
          "skipped_duplicates": 0,
          "cleared": false,
          "changelog_file": (if changelogFile.len > 0: changelogFile else: "CHANGELOG.md")
        }), 0)
      return ("[CHANGELOG] No queued entries to assemble for '" & effectiveEpic & "'.", 0)

    if changelogFile.len == 0:
      changelogFile = "CHANGELOG.md"
    let fullPath = targetDir / changelogFile
    var content = if fileExists(fullPath):
                    try: readFile(fullPath)
                    except CatchableError as e:
                      let msg = "Error reading " & fullPath & ": " & e.msg
                      if jsonOut: return (pretty(%*{"status": "error", "error": msg}), 1)
                      return (msg, 1)
                  else:
                    "# Changelog\n\nAll notable changes to this project will be documented in this file.\n\n## [Unreleased]\n\n"
    content = ensureUnreleasedSection(content)

    # Group entries by section while preserving task_id sort order within each section
    var bySection = initTable[string, seq[string]]()
    var sectionCanonical = initTable[string, string]()
    for item in entries:
      let rawSec = item.getOrDefault("section").getStr("Added").strip()
      let sec = if rawSec.len > 0: rawSec else: "Added"
      let secKey = sec.toLowerAscii
      let ent = item.getOrDefault("entry").getStr("").strip()
      if ent.len == 0: continue
      if not sectionCanonical.hasKey(secKey):
        sectionCanonical[secKey] = sec
      if not bySection.hasKey(secKey):
        bySection[secKey] = @[]
      bySection[secKey].add(ent)

    const standardSections = ["added", "changed", "deprecated", "removed", "fixed", "security"]
    var orderedSecKeys: seq[string] = @[]
    for ss in standardSections:
      if bySection.hasKey(ss):
        orderedSecKeys.add(ss)
    var extraSecKeys: seq[string] = @[]
    for sk in bySection.keys:
      if sk notin orderedSecKeys:
        extraSecKeys.add(sk)
    extraSecKeys.sort()
    for sk in extraSecKeys:
      orderedSecKeys.add(sk)

    var assembledCount = 0
    var skippedDuplicates = 0
    for sk in orderedSecKeys:
      let secLabel = sectionCanonical[sk]
      for ent in bySection[sk]:
        if hasUnreleasedEntry(content, ent):
          inc skippedDuplicates
        else:
          content = addChangelogEntry(content, ent, secLabel)
          inc assembledCount

    try:
      writeFile(fullPath, content)
    except CatchableError as e:
      let msg = "Error writing " & fullPath & ": " & e.msg
      if jsonOut: return (pretty(%*{"status": "error", "error": msg}), 1)
      return (msg, 1)

    let clearRes = changelogClearRedis(projectName, effectiveEpic)
    if clearRes == nil or clearRes.kind != JObject or clearRes.hasKey("error"):
      let errMsg = if clearRes != nil and clearRes.kind == JObject and clearRes.hasKey("error"): clearRes["error"].getStr() else: "Failed to clear epic changelog queue after assembly."
      if jsonOut: return (pretty(%*{"status": "error", "error": errMsg}), 1)
      return (errMsg, 1)

    if jsonOut:
      return (pretty(%*{
        "status": "OK",
        "epic_branch": effectiveEpic,
        "changelog_file": changelogFile,
        "assembled": assembledCount,
        "skipped_duplicates": skippedDuplicates,
        "cleared": true
      }), 0)
    return ("[CHANGELOG] Assembled " & $assembledCount & " entry(ies) from '" & effectiveEpic & "' into " & changelogFile & (if skippedDuplicates > 0: " (skipped " & $skippedDuplicates & " duplicate(s))" else: "") & " and cleared Redis queue.", 0)

  if entry.len > 0 and (not localOnly) and (epicParam.len > 0 or parentBranch.startsWith("epic/")):
    let qRes = changelogAddRedis(projectName, effectiveEpic, taskId, section, entry, author)
    if qRes == nil or qRes.kind != JObject or qRes.hasKey("error"):
      let errMsg = if qRes != nil and qRes.kind == JObject and qRes.hasKey("error"): qRes["error"].getStr() else: "Failed to queue changelog entry in Redis."
      return (pretty(%*{"status": "error", "error": errMsg}), 1)
    return (pretty(qRes), 0)

  if checkOnly:
    if changelogFile.len == 0:
      return ("No changelog file detected in project.", 0)
    let fullPath = targetDir / changelogFile
    let content = try: readFile(fullPath) except CatchableError as e: return ("Error reading " & fullPath & ": " & e.msg, 1)
    if not hasUnreleasedSection(content):
      return ("Violation: " & changelogFile & " is missing '## [Unreleased]' section.", ExitGateChangelogViolation)
    let baseRef = if baseRefParam.len > 0: baseRefParam else: "HEAD"
    let diffCmd = "git -C " & quoteShell(targetDir) & " diff --name-only " & quoteShell(baseRef)
    let (dOut, dCode) = execCmdEx(diffCmd)
    if dCode == 0:
      for line in dOut.splitLines():
        let norm = line.strip().replace('\\', '/').toLowerAscii
        if norm == changelogFile.toLowerAscii or norm.endsWith("/" & changelogFile.toLowerAscii):
          return ("Clean: " & changelogFile & " is modified in diff against " & baseRef, 0)
    return ("Violation: " & changelogFile & " is NOT modified in diff against " & baseRef, ExitGateChangelogViolation)

  if changelogFile.len == 0:
    if entry.len > 0 or ensureUnreleased:
      changelogFile = "CHANGELOG.md"
      let initialContent = "# Changelog\n\nAll notable changes to this project will be documented in this file.\n\n## [Unreleased]\n\n### " & section & "\n\n"
      writeFile(targetDir / changelogFile, initialContent)
      if entry.len > 0:
        let updated = addChangelogEntry(initialContent, entry, section)
        writeFile(targetDir / changelogFile, updated)
        return ("[CHANGELOG] Created CHANGELOG.md and added entry to '## [Unreleased]' (### " & section & ").", 0)
      else:
        return ("[CHANGELOG] Created CHANGELOG.md with '## [Unreleased]' section.", 0)
    else:
      return ("No changelog file found in repository.", 1)

  let fullPath = targetDir / changelogFile
  let content = try: readFile(fullPath) except CatchableError as e: return ("Error reading " & fullPath & ": " & e.msg, 1)

  if ensureUnreleased and entry.len == 0:
    if hasUnreleasedSection(content):
      return ("[CHANGELOG] '## [Unreleased]' section already exists in " & changelogFile, 0)
    let updated = ensureUnreleasedSection(content)
    try: writeFile(fullPath, updated)
    except CatchableError as e: return ("Error writing " & fullPath & ": " & e.msg, 1)
    return ("[CHANGELOG] Created '## [Unreleased]' section in " & changelogFile, 0)

  if entry.len > 0:
    let updated = addChangelogEntry(content, entry, section)
    try: writeFile(fullPath, updated)
    except CatchableError as e: return ("Error writing " & fullPath & ": " & e.msg, 1)
    return ("[CHANGELOG] Added entry to '## [Unreleased]' (### " & section & ") in " & changelogFile, 0)

  return ("Usage: vine changelog <entry> [--section <Added|Changed|Fixed|Removed>] [--ensure-unreleased] [--check]", 1)

proc detectTestCommand*(dir: string): string =
  if fileExists(dir / "Cargo.toml"): return "cargo test"
  if fileExists(dir / "wscript"): return "./waf build"
  if fileExists(dir / "pyproject.toml"): return "uv run pytest"
  if fileExists(dir / "package.json"):
    if fileExists(dir / "pnpm-lock.yaml"): return "pnpm test"
    return "npm test"
  for kind, p in walkDir(dir):
    if kind == pcFile and p.endsWith(".nimble"): return "nimble test"
  if fileExists(dir / "build" / "CTestTestfile.cmake") or fileExists(dir / "build" / "CMakeCache.txt"):
    return "ctest --test-dir build --output-on-failure"
  return ""

proc collectNimCheckFiles(dir: string): seq[string] =
  var allNim: seq[string] = @[]
  for kind, p in walkDir(dir):
    if kind == pcFile and p.endsWith(".nim"):
      allNim.add(relativePath(p, dir).replace('\\', '/'))
  for sub in ["src", "tests", "test", "lib", "app"]:
    let subDir = dir / sub
    if dirExists(subDir):
      for p in walkDirRec(subDir):
        let norm = relativePath(p, dir).replace('\\', '/')
        if norm.endsWith(".nim"):
          let parts = norm.split('/')
          var skip = false
          for part in parts:
            if part in ["deps", "nimbledeps", "vendor", "node_modules", ".venv", ".git"]:
              skip = true
              break
          if not skip and norm notin allNim:
            allNim.add(norm)
  if allNim.len == 0:
    return @[]

  var includedTargets: seq[string] = @[]
  for rel in allNim:
    let full = dir / rel
    try:
      for line in readFile(full).splitLines():
        let t = line.strip()
        if t.startsWith("include "):
          let rest = t[8 .. ^1].strip()
          for modPart in rest.split(','):
            var modName = modPart.strip().unquote()
            if modName.contains('#'):
              modName = modName.split('#')[0].strip()
            if modName.len > 0:
              if not modName.endsWith(".nim"): modName.add(".nim")
              let cand = normalizeRelPath((rel.parentDir() / modName))
              if cand.len > 0 and cand notin includedTargets:
                includedTargets.add(cand)
              let candRoot = normalizeRelPath(modName)
              if candRoot.len > 0 and candRoot notin includedTargets:
                includedTargets.add(candRoot)
    except CatchableError:
      discard

  for rel in allNim:
    if rel notin includedTargets:
      result.add(rel)

proc detectBuildCommand*(dir: string): string =
  if fileExists(dir / "Cargo.toml"):
    return "cargo test --no-run"
  if fileExists(dir / "go.mod"):
    return "go test -run=^$ ./..."
  if fileExists(dir / "tsconfig.json"):
    if fileExists(dir / "node_modules" / ".bin" / "tsc"):
      return "./node_modules/.bin/tsc --noEmit"
    elif findExe("tsc").len > 0:
      return "tsc --noEmit"

  if findExe("nim").len > 0:
    let nimFiles = collectNimCheckFiles(dir)
    if nimFiles.len > 0:
      var cmds: seq[string] = @[]
      let addSrcPath = dirExists(dir / "src") and not fileExists(dir / "tests" / "config.nims")
      for nf in nimFiles:
        var c = "nim check --hints:off"
        if addSrcPath and (nf.startsWith("tests/") or nf.startsWith("test/")):
          c.add(" --path:src")
        c.add(" " & quoteShell(nf))
        cmds.add(c)
      return cmds.join(" && ")

  var hasPyFiles = fileExists(dir / "pyproject.toml")
  if not hasPyFiles:
    for kind, p in walkDir(dir):
      if kind == pcFile and p.endsWith(".py"):
        hasPyFiles = true
        break
    if not hasPyFiles:
      for sub in ["src", "tests", "test", "lib", "app"]:
        if dirExists(dir / sub):
          for p in walkDirRec(dir / sub):
            if p.endsWith(".py"):
              hasPyFiles = true
              break
          if hasPyFiles: break
  if hasPyFiles:
    let pyExe = if findExe("python3").len > 0: "python3"
                elif findExe("python").len > 0: "python"
                else: ""
    if pyExe.len > 0:
      return pyExe & " -m compileall -q -x \"(\\.venv|deps|nimbledeps|node_modules|\\.git)\" ."

  return ""

proc stripAnsi*(s: string): string =
  var i = 0
  while i < s.len:
    if s[i] == '\e' and i + 1 < s.len and s[i + 1] == '[':
      i += 2
      while i < s.len and (ord(s[i]) < 0x40 or ord(s[i]) > 0x7E):
        inc i
      if i < s.len: inc i
    else:
      result.add(s[i])
      inc i

proc cleanTokenPunct(tok: string): string =
  var s = tok.strip()
  while s.len > 0 and s[0] in ['[', '(', '"', '\'']:
    s = s[1 .. ^1]
  while s.len > 0 and s[^1] in [']', ')', ',', ';', ':', '.', '"', '\'']:
    s = s[0 .. ^2]
  return s

proc evaluateSkeletonTestOutput*(
  rawOut: string,
  tCode: int,
  markers: seq[string] = @["UNIMPLEMENTED_CONTRACT"]
): tuple[ok: bool, cleanOut: string, err: string] =
  let cleanOut = stripAnsi(rawOut)
  var effMarkers: seq[string] = @[]
  for m in markers:
    let cm = m.strip()
    if cm.len > 0 and cm notin effMarkers:
      effMarkers.add(cm)
  if effMarkers.len == 0:
    effMarkers.add("UNIMPLEMENTED_CONTRACT")

  if tCode == 0:
    return (false, cleanOut, "Red Mirage Violation: --skeleton test suite exited with code 0 (vacuous green). Contract skeletons MUST fail on contract marker(s) [" & effMarkers.join(", ") & "] (exit != 0).")

  var sortedMarkers = effMarkers
  sortedMarkers.sort(proc(a, b: string): int = cmp(b.len, a.len))
  var markerHits = 0
  var scanIdx = 0
  while scanIdx < cleanOut.len:
    var matchedLen = 0
    for m in sortedMarkers:
      if scanIdx + m.len <= cleanOut.len and cleanOut[scanIdx ..< scanIdx + m.len] == m:
        matchedLen = m.len
        break
    if matchedLen > 0:
      inc markerHits
      inc scanIdx, matchedLen
    else:
      inc scanIdx

  if markerHits == 0:
    return (false, cleanOut, "Red Mirage Violation: --skeleton test suite exited non-zero (" & $tCode & "), but output is missing contract marker(s) [" & effMarkers.join(", ") & "]. Skeleton tests must explicitly surface an unimplemented contract marker.")

  var failedCaseCount = 0
  for rawLine in cleanOut.splitLines():
    let line = rawLine.strip()
    if line.len == 0: continue
    if line.startsWith("[OK]") or line.contains(" [OK] "):
      return (false, cleanOut, "Red Mirage Violation: Passing test case '[OK]' detected in --skeleton run: " & line)
    if line.startsWith("[SKIPPED]") or line.startsWith("[SKIP]") or line.contains(" [SKIPPED] ") or line.contains(" [SKIP] "):
      return (false, cleanOut, "Red Mirage Violation: Skipped test case detected in --skeleton run: " & line)
    if line.startsWith("--- PASS:") or line.startsWith("--- SKIP:"):
      return (false, cleanOut, "Red Mirage Violation: Passing/skipped Go test case detected in --skeleton run: " & line)
    if line.startsWith("test ") and (line.endsWith(" ... ok") or line.endsWith(" ... ignored")):
      return (false, cleanOut, "Red Mirage Violation: Passing/ignored Cargo test case detected in --skeleton run: " & line)
    if line.startsWith("✓ ") or line.startsWith("✔ ") or line.startsWith("PASS ") or line.startsWith("○ skipped"):
      return (false, cleanOut, "Red Mirage Violation: Passing/skipped JS test case detected in --skeleton run: " & line)
    if line == "ok" or line.startsWith("ok "):
      return (false, cleanOut, "Red Mirage Violation: Passing TAP test case detected in --skeleton run: " & line)

    let words = line.splitWhitespace()
    for idx, w in words:
      let tok = cleanTokenPunct(w)
      if tok == "PASSED" or tok == "SKIPPED":
        return (false, cleanOut, "Red Mirage Violation: Test case status '" & tok & "' detected in --skeleton run: " & line)
      if idx + 1 < words.len:
        let nextTok = cleanTokenPunct(words[idx + 1]).toLowerAscii
        if nextTok in ["passed", "skipped", "ignored"]:
          try:
            let count = parseInt(tok)
            if count > 0:
              return (false, cleanOut, "Red Mirage Violation: Non-zero " & nextTok & " test count (" & $count & ") detected in --skeleton run: " & line)
          except ValueError:
            discard

    if line.startsWith("[FAILED]") or line.contains(" [FAILED] ") or
       line.startsWith("--- FAIL:") or line.contains(" --- FAIL:") or
       line == "not ok" or line.startsWith("not ok ") or
       line.startsWith("FAIL:") or line.contains(" FAIL:"):
      inc failedCaseCount

  if failedCaseCount > 0 and markerHits < failedCaseCount:
    return (false, cleanOut, "Red Mirage Violation: " & $failedCaseCount & " failed test case(s) detected in --skeleton run, but only " & $markerHits & " contract marker hit(s) [" & effMarkers.join(", ") & "] found.")

  return (true, cleanOut, "")

proc resolveProjectName*(strandDir: string, manifest: JsonNode = nil): string =
  if manifest != nil and manifest.hasKey("project") and manifest["project"].getStr("").len > 0:
    return manifest["project"].getStr()
  if manifest != nil and manifest.hasKey("canonical_repo") and manifest["canonical_repo"].getStr("").len > 0:
    return manifest["canonical_repo"].getStr().splitPath.tail
  let (cdOut, cdCode) = execCmdEx("git -C " & quoteShell(strandDir) & " rev-parse --git-common-dir")
  if cdCode == 0 and cdOut.strip().len > 0:
    let rawCommon = cdOut.strip()
    let absCommon = if isAbsolute(rawCommon): rawCommon.normalizedPath else: (strandDir / rawCommon).normalizedPath
    if absCommon.splitPath.tail == ".git":
      let parentTail = absCommon.parentDir().splitPath.tail
      if parentTail.len > 0:
        return parentTail
  return strandDir.splitPath.tail

proc isChangelogRelPath*(normPath: string): bool =
  let low = normPath.toLowerAscii
  for cl in ChangelogFilenames:
    if low == cl.toLowerAscii:
      return true
  return false

proc isEphemeralMetadataPath*(normPath: string): bool =
  if normPath in [".envrc", ".rhizo", ".garden", ".git"]:
    return true
  if normPath.startsWith(".git/") or normPath.startsWith(".rhizo/") or normPath.startsWith(".garden/"):
    return true
  let topDir = if normPath.contains('/'): normPath.split('/')[0] else: normPath
  if topDir in ["deps", "nimbledeps", "vendor", "node_modules", ".zig-cache", ".venv"]:
    return true
  let fn = extractFilename(normPath)
  if fn == ".DS_Store" or fn.endsWith(".kicad_prl") or fn.endsWith("-bak") or
     fn.endsWith(".lck") or fn.endsWith(".lock") or fn.endsWith(".tmp") or
     fn.endsWith(".swp") or fn.endsWith("~"):
    return true
  return false

type
  DiffEntry* = object
    status*: char
    path*: string
    oldPath*: string

proc splitZOutput*(outp: string): seq[string] =
  let rawTokens = if '\0' in outp: outp.split('\0') else: outp.splitLines()
  for tok in rawTokens:
    let clean = tok.strip(chars = {'\r', '\n'})
    if clean.len > 0:
      result.add(clean)

proc parseNameStatusZ*(outp: string): seq[DiffEntry] =
  let tokens = splitZOutput(outp)
  var idx = 0
  while idx < tokens.len:
    let stTok = tokens[idx]
    inc idx
    if stTok.len == 0: continue
    let sc = stTok[0]
    if sc in ['R', 'C']:
      if idx + 1 >= tokens.len: break
      let oldP = normalizeRelPath(tokens[idx])
      let newP = normalizeRelPath(tokens[idx + 1])
      inc idx, 2
      if newP.len > 0:
        result.add(DiffEntry(status: sc, path: newP, oldPath: oldP))
    else:
      if idx >= tokens.len: break
      let p = normalizeRelPath(tokens[idx])
      inc idx
      if p.len > 0:
        result.add(DiffEntry(status: sc, path: p, oldPath: ""))

proc collectStrandChanges*(
  strandDir, diffBase, branch: string
): tuple[
  ok: bool,
  err: string,
  committedEntries: seq[DiffEntry],
  allPaths: seq[string],
  symlinkTargets: seq[tuple[linkPath, targetRel: string]]
] =
  var seenPaths: seq[string] = @[]
  proc addUniquePath(p: string) =
    if p.len > 0 and p notin seenPaths:
      seenPaths.add(p)

  let (cOut, cCode) = execCmdEx("git -C " & quoteShell(strandDir) & " diff --name-status -M -C -z " & quoteShell(diffBase) & "..." & quoteShell(branch))
  if cCode == 0 and cOut.len > 0:
    result.committedEntries = parseNameStatusZ(cOut)
    for e in result.committedEntries:
      addUniquePath(e.path)
      if e.oldPath.len > 0:
        addUniquePath(e.oldPath)

  let (wOut, wCode) = execCmdEx("git -C " & quoteShell(strandDir) & " diff --name-status -M -C -z HEAD")
  if wCode == 0 and wOut.len > 0:
    for e in parseNameStatusZ(wOut):
      addUniquePath(e.path)
      if e.oldPath.len > 0:
        addUniquePath(e.oldPath)

  let (uOut, uCode) = execCmdEx("git -C " & quoteShell(strandDir) & " ls-files --others --exclude-standard -z")
  if uCode == 0 and uOut.len > 0:
    for tok in splitZOutput(uOut):
      let np = normalizeRelPath(tok)
      if np.len > 0:
        addUniquePath(np)

  var validatedPaths: seq[string] = @[]
  for p in seenPaths:
    if isEphemeralMetadataPath(p) and not symlinkExists(strandDir / p):
      continue
    let chk = validatePathContainment(strandDir, p)
    if not chk.ok:
      result.ok = false
      result.err = chk.err
      return result
    if p notin validatedPaths: validatedPaths.add(p)
    if chk.realRel.len > 0 and chk.realRel notin validatedPaths:
      validatedPaths.add(chk.realRel)
    if chk.isSymlink:
      result.symlinkTargets.add((p, chk.realRel))

  result.ok = true
  result.allPaths = validatedPaths

const Key3AuditRubric* = """1. Pillar 1 (Closed-Circuit Two-Point Diff): Provider wired to a live production Consumer call-site.
2. Pillar 2 (Holistic Integration & Zero Silent Mock Fallbacks): Real state/error handling; zero hollow mocks/stubs; missing dependencies must halt with BLOCKER: MISSING_DEPENDENCY.
3. Pillar 3 (Literal Fidelity & Reference Parity — Subordinate to Pillar 6): Exact specification adherence, EXCEPT that Pillar 6 (Anti-Heuristic) strictly overrides Literal Fidelity if a task prompt/spec/addendum itself prescribed a heuristic hand-wave (CRIT-HEURISTIC-SPEC).
4. Pillar 4 (Aggressive Replacement Purge): All superseded legacy code, shims, and fallbacks deleted in the same strand. Key 3 @auditor MUST reject (`vine audit reject --defect CRIT-UNPURGED-LEGACY ...`) whenever any DELETE-disposition legacy path, dual-write shim, or fallback remains in the diff or untouched in base files.
5. Pillar 5 (Structural Assertion Rigor): Complete structural equality (actual == expected) and negative controls strictly for tests guarding real runtime behavior or wire/schema/security contracts; zero loose partial assertions; reject prose-policing, proof-of-edit, constant-mirroring, or mock-call echo tests as CRIT-TEST-BLOAT and never demand tests for non-behavioral edits.
6. Pillar 6 (Anti-Heuristic & Non-Arbitrary Decision Logic): Reject (CRIT-HEURISTIC-HANDWAVE / CRIT-HEURISTIC-SPEC) any diff that relies on:
   - Arbitrary "sufficiency" concepts or magic count/score/hop thresholds (count >= N, score > X, "hasSufficient...") as a proxy for structural or semantic completeness;
   - Word, substring, or prefix matching (contains, startsWith, static keyword lists) to classify intent, infer state, or decide control flow where structural AST/type/schema/state-machine/model evaluation belongs;
   - Hardcoded canned templates or domain/benchmark spoofing instead of dynamic data-driven synthesis;
   - Static word-blacklist pseudo-gates pretending to be semantic quality gates.
Severity Exit Condition: Key 3 blocks on 0 open defects of any severity (CRIT, HIGH, MED, or LOW) inside the strand's diff (unused imports, lock bugs, edge cases, and stale comments MUST trigger `vine audit reject` and be fixed before weave; reserve INFO strictly for factual observations requiring zero code change).
Out-of-Scope Disposition: Every Auditor Report MUST include an `Out-of-Scope Defects & Debt Spotted` section (listing every real out-of-scope bug, failing test, doc drift, monolith, V1/V2 coexistence, or tech debt observed, or `None`) for the Lead Orchestrator to fix or sow via `garden plant` with appropriate `--sunlight` (`blazing` | `high` | `medium` | `low`; never sowing pure `INFO`/cosmetic churn). Auto-frame (`frame_authority = "AUTONOMOUS_DEFAULT"` in autonomous mode) and immediately auto-drain `blazing`, `high`, `medium`, and north-star-relevant follow-up seeds wave-by-wave (pausing only for genuinely irreversible/destructive changes, unclear product direction, or explicit operator check-ins); keep `sunlight = "low"` out-of-scope debt tracked as `SOWN` backlog and do NOT auto-drain it ahead of higher-priority capability or north-star goals unless it directly intersects a file or subsystem touched in an active strand, all higher-priority north-star goals and optimizations are complete, or the operator explicitly asks for a hygiene sweep."""

proc matchesSealedContentHash*(content, expectedHash: string): bool =
  ## Compare sealed contract content against an expected SHA-256 hex digest,
  ## tolerating CRLF/LF differences from Git `core.autocrlf` checkouts.
  if expectedHash.len == 0:
    return false
  if sha256(content) == expectedHash:
    return true
  let normLf = content.replace("\r\n", "\n")
  if sha256(normLf) == expectedHash:
    return true
  if sha256(normLf.replace("\n", "\r\n")) == expectedHash:
    return true
  return false

proc formatGateField(node: JsonNode, key: string, defaultVal: string = "(none)"): string =
  if node == nil or not node.hasKey(key):
    return defaultVal
  let v = node[key]
  case v.kind
  of JString:
    let s = v.getStr("").strip()
    return if s.len > 0: s else: defaultVal
  of JFloat:
    return formatFloat(v.getFloat(), ffDecimal, 2)
  of JInt:
    return $v.getInt()
  of JBool:
    return $v.getBool()
  else:
    let s = $v
    return if s.len > 0: s else: defaultVal

proc resolveField(primary, fallback: JsonNode, key: string, defaultVal: string = "(none)"): string =
  let p = formatGateField(primary, key, "")
  if p.len > 0: return p
  let f = formatGateField(fallback, key, "")
  if f.len > 0: return f
  return defaultVal

proc writeGateMarkdownReportWithStatus*(
  project: string,
  taskId: string,
  gateRes: JsonNode,
  capturedOutput: string = "",
  headCommit: string = "",
  mergeTreeSha: string = "",
  localOnly: bool = true
): tuple[ok: bool, reportPath: string, err: string] =
  let effProject = if project.len > 0: project else: "vine"
  let effTaskId = if taskId.len > 0: taskId else: "strand"

  let key1Status = formatGateField(gateRes, "key1_mechanical", "")
  let effMergeTreeSha = if mergeTreeSha.len > 0: mergeTreeSha else: formatGateField(gateRes, "merge_tree_sha", "")
  let effHeadCommit = if headCommit.len > 0: headCommit else: formatGateField(gateRes, "head_commit", "")
  let key1Display = if key1Status.len > 0 and effMergeTreeSha.len > 0:
                      key1Status & " (" & effMergeTreeSha & ")"
                    elif effMergeTreeSha.len > 0:
                      effMergeTreeSha
                    elif key1Status.len > 0:
                      key1Status
                    else:
                      "(none)"

  var durationParts: seq[string] = @[]
  if gateRes != nil and gateRes.hasKey("test_duration_ms"):
    durationParts.add("test: " & formatFloat(gateRes["test_duration_ms"].getFloat(), ffDecimal, 2))
  if gateRes != nil and gateRes.hasKey("build_duration_ms"):
    durationParts.add("build: " & formatFloat(gateRes["build_duration_ms"].getFloat(), ffDecimal, 2))
  if gateRes != nil and gateRes.hasKey("mechanical_gate_ms"):
    durationParts.add("mechanical: " & formatFloat(gateRes["mechanical_gate_ms"].getFloat(), ffDecimal, 2))
  let durationDisplay = if durationParts.len > 0: durationParts.join(", ") else: "(none)"

  var outBody = ""
  if gateRes != nil:
    if gateRes.hasKey("forensic_envelope") and gateRes["forensic_envelope"].getStr("").strip().len > 0:
      outBody = gateRes["forensic_envelope"].getStr("").strip()
    elif gateRes.hasKey("compiler_output") and gateRes["compiler_output"].getStr("").strip().len > 0:
      outBody = gateRes["compiler_output"].getStr("").strip()
  if outBody.len == 0 and capturedOutput.strip().len > 0:
    outBody = capturedOutput.strip()
  if outBody.len == 0 and gateRes != nil:
    for errKey in ["ownership_error", "contract_error", "stale_contract_error",
                   "two_point_diff_error", "changelog_error", "red_mirage_error", "error"]:
      if gateRes.hasKey(errKey) and gateRes[errKey].getStr("").strip().len > 0:
        outBody = gateRes[errKey].getStr("").strip()
        break
    if outBody.len == 0 and gateRes.hasKey("conflicts") and gateRes["conflicts"].kind == JArray and gateRes["conflicts"].len > 0:
      var conflictLines: seq[string] = @[]
      for item in gateRes["conflicts"]:
        conflictLines.add(item.getStr(""))
      outBody = conflictLines.join("\n").strip()
  if outBody.len == 0:
    outBody = "(none)"

  let fence = if outBody.contains("```"): "````" else: "```"
  let content = [
    "# Vine Gate Report: " & effTaskId,
    "",
    "- **Project**: " & effProject,
    "- **Task ID**: " & effTaskId,
    "- **Strand Path**: " & formatGateField(gateRes, "strand_path"),
    "- **Branch**: " & formatGateField(gateRes, "branch"),
    "- **Base Ref**: " & formatGateField(gateRes, "base_ref"),
    "- **Status**: " & formatGateField(gateRes, "status"),
    "- **Key 1 (Merge-Tree SHA)**: " & key1Display,
    "- **Two-Point Diff**: " & formatGateField(gateRes, "two_point_diff"),
    "- **Key 2 (Semantic)**: " & formatGateField(gateRes, "key2_semantic"),
    "- **Test Command**: " & formatGateField(gateRes, "test_command"),
    "- **Duration (ms)**: " & durationDisplay,
    "- **Gate Token**: " & formatGateField(gateRes, "gate_token"),
    "",
    "## Captured Output",
    "",
    fence,
    outBody,
    fence,
    ""
  ].join("\n")

  let wRes = writeStrandReport(
    project = effProject,
    taskId = effTaskId,
    name = "gate-latest.md",
    content = content,
    headCommit = effHeadCommit,
    mergeTreeSha = effMergeTreeSha,
    auditRound = 0,
    localOnly = localOnly
  )
  return (wRes.ok, wRes.localPath, wRes.err)

proc writeGateMarkdownReport*(
  project: string,
  taskId: string,
  gateRes: JsonNode,
  capturedOutput: string = ""
): string =
  writeGateMarkdownReportWithStatus(project, taskId, gateRes, capturedOutput, localOnly = true).reportPath

proc sanitizeInlineMarkdown(s: string): string =
  result = s.replace("\r\n", " ").replace("\n", " ").replace("\r", " ").strip()

proc resolveTraceRef*(raw: string): tuple[
  ok: bool,
  node: JsonNode,
  compactJson: string,
  sha256Hex: string,
  traceUrl: string,
  err: string
] =
  let trimmed = raw.strip()
  if trimmed.len == 0:
    return (true, nil, "", "", "", "")

  var jsonText = ""
  if trimmed.startsWith("{"):
    jsonText = trimmed
  else:
    if not fileExists(trimmed):
      return (false, nil, "", "", "", "Invalid --trace-ref: file not found '" & trimmed & "' (pass an existing JSON file path or an inline JSON object starting with '{')")
    try:
      jsonText = readFile(trimmed)
    except CatchableError as e:
      return (false, nil, "", "", "", "Invalid --trace-ref: failed to read file '" & trimmed & "': " & e.msg)

  var parsed: JsonNode = nil
  try:
    parsed = parseJson(jsonText)
  except CatchableError as e:
    return (false, nil, "", "", "", "Invalid --trace-ref JSON: " & e.msg)

  let compactJson = $parsed
  let digest = sha256(compactJson)
  var traceUrl = ""
  if parsed.kind == JObject and parsed.hasKey("trace_url") and parsed["trace_url"].kind == JString:
    traceUrl = sanitizeInlineMarkdown(parsed["trace_url"].getStr(""))
  return (true, parsed, compactJson, digest, traceUrl, "")

proc normalizeDefectCodes*(raw: seq[string]): seq[string] =
  result = @[]
  for item in raw:
    let clean = item.strip()
    if clean.len > 0 and clean notin result:
      result.add(clean)

proc extractTraceRefFromNode(node: JsonNode): tuple[traceNode: JsonNode, sha256Hex: string] =
  result = (nil, "")
  if node == nil or node.kind != JObject:
    return
  if node.hasKey("trace_ref") and node["trace_ref"].kind != JNull:
    let rawNode = node["trace_ref"]
    if rawNode.kind == JString:
      let s = rawNode.getStr("").strip()
      if s.len > 0:
        try:
          result.traceNode = parseJson(s)
        except CatchableError:
          result.traceNode = %s
    else:
      result.traceNode = rawNode
  if node.hasKey("trace_ref_sha256") and node["trace_ref_sha256"].kind == JString:
    result.sha256Hex = node["trace_ref_sha256"].getStr("").strip()
  if result.sha256Hex.len == 0 and result.traceNode != nil:
    result.sha256Hex = sha256($result.traceNode)

proc formatTraceRefMarkdown*(traceNode: JsonNode, sha256Hex: string): string =
  if traceNode == nil and sha256Hex.len == 0:
    return ""
  let effSha = if sha256Hex.len > 0: sha256Hex
               elif traceNode != nil: sha256($traceNode)
               else: ""
  var lines = @[
    "## Attached Execution Proof",
    ""
  ]
  if effSha.len > 0:
    lines.add("- **SHA-256**: `" & sanitizeInlineMarkdown(effSha) & "`")

  var renderedKnown = false
  if traceNode != nil and traceNode.kind == JObject:
    if traceNode.hasKey("trace_url") and traceNode["trace_url"].kind == JString:
      let url = sanitizeInlineMarkdown(traceNode["trace_url"].getStr(""))
      if url.len > 0:
        lines.add("- **Trace URL**: " & url)
        renderedKnown = true

    if traceNode.hasKey("receipts") and traceNode["receipts"].kind == JArray:
      renderedKnown = true
      lines.add("- **Receipts**: " & $traceNode["receipts"].len)
      for item in traceNode["receipts"]:
        if item.kind == JObject:
          let rid = sanitizeInlineMarkdown(item.getOrDefault("id").getStr(""))
          let goal = sanitizeInlineMarkdown(item.getOrDefault("goal").getStr(""))
          var digest = sanitizeInlineMarkdown(item.getOrDefault("digest_16").getStr(""))
          if digest.len == 0:
            digest = sanitizeInlineMarkdown(item.getOrDefault("digest").getStr(""))
          if digest.len == 0:
            digest = sanitizeInlineMarkdown(item.getOrDefault("sha256").getStr(""))
          var parts: seq[string] = @[]
          if rid.len > 0: parts.add("`" & rid & "`")
          if goal.len > 0: parts.add("(" & goal & ")")
          if digest.len > 0: parts.add("`" & digest & "`")
          if item.hasKey("targets") and item["targets"].kind == JArray and item["targets"].len > 0:
            var targets: seq[string] = @[]
            for t in item["targets"]:
              let ts = sanitizeInlineMarkdown(if t.kind == JString: t.getStr("") else: $t)
              if ts.len > 0: targets.add(ts)
            if targets.len > 0:
              parts.add("[" & targets.join(", ") & "]")
          let summary = if parts.len > 0: parts.join(" ") else: "`" & sanitizeInlineMarkdown($item) & "`"
          lines.add("  - " & summary)
        else:
          lines.add("  - `" & sanitizeInlineMarkdown($item) & "`")

    if traceNode.hasKey("holes") and traceNode["holes"].kind == JObject:
      renderedKnown = true
      let holes = traceNode["holes"]
      var hParts: seq[string] = @[]
      if holes.hasKey("resolved_count"): hParts.add("resolved=" & $holes["resolved_count"])
      if holes.hasKey("open_count"): hParts.add("open=" & $holes["open_count"])
      if holes.hasKey("challenged_count"): hParts.add("challenged=" & $holes["challenged_count"])
      if hParts.len > 0:
        lines.add("- **Holes**: " & hParts.join(", "))
      else:
        lines.add("- **Holes**: `" & sanitizeInlineMarkdown($holes) & "`")

    if traceNode.hasKey("ast_footprint") and traceNode["ast_footprint"].kind == JObject:
      renderedKnown = true
      let fp = traceNode["ast_footprint"]
      var fpParts: seq[string] = @[]
      if fp.hasKey("symbols_touched") and fp["symbols_touched"].kind == JArray:
        var syms: seq[string] = @[]
        for s in fp["symbols_touched"]:
          let ss = sanitizeInlineMarkdown(if s.kind == JString: s.getStr("") else: $s)
          if ss.len > 0: syms.add(ss)
        fpParts.add("symbols=[" & syms.join(", ") & "]")
      if fp.hasKey("negative_controls") and fp["negative_controls"].kind == JArray:
        var ncs: seq[string] = @[]
        for nc in fp["negative_controls"]:
          if nc.kind == JObject:
            let cmd = sanitizeInlineMarkdown(nc.getOrDefault("cmd").getStr(""))
            if nc.hasKey("exit_code"):
              ncs.add(cmd & " (exit " & $nc["exit_code"] & ")")
            elif cmd.len > 0:
              ncs.add(cmd)
          else:
            ncs.add(sanitizeInlineMarkdown($nc))
        fpParts.add("negative_controls=[" & ncs.join(", ") & "]")
      if fpParts.len > 0:
        lines.add("- **AST Footprint**: " & fpParts.join("; "))
      else:
        lines.add("- **AST Footprint**: `" & sanitizeInlineMarkdown($fp) & "`")

  if traceNode != nil and not renderedKnown:
    let compact = $traceNode
    let fence = if compact.contains("```"): "````" else: "```"
    lines.add("")
    lines.add(fence & "json")
    lines.add(compact)
    lines.add(fence)

  return lines.join("\n")

proc computeMergeForensics*(
  strandDir: string,
  manifest: JsonNode,
  baseRef: string,
  projectName: string = "",
  headRef: string = "HEAD"
): JsonNode =
  let effHeadRef = if headRef.strip().len > 0: headRef.strip() else: "HEAD"
  let origBaseCommit =
    if manifest != nil and manifest.hasKey("orig_base_commit") and manifest["orig_base_commit"].getStr().len > 0:
      manifest["orig_base_commit"].getStr()
    elif manifest != nil and manifest.hasKey("base_commit") and manifest["base_commit"].getStr().len > 0:
      manifest["base_commit"].getStr()
    else:
      ""

  var upstreamCommits = newJArray()
  var mergeCommits = newJArray()
  var upstreamFiles = initHashSet[string]()
  var strandFiles = initHashSet[string]()
  var sharedOverlapSet = initHashSet[string]()

  if strandDir.len > 0 and dirExists(strandDir):
    var baseRefSha = ""
    if baseRef.len > 0:
      let (bOut, bCode) = execCmdEx("git -C " & quoteShell(strandDir) & " rev-parse --verify --quiet " & quoteShell(baseRef))
      if bCode == 0:
        baseRefSha = bOut.strip()

    var origExists = false
    if origBaseCommit.len > 0:
      let (_, oCode) = execCmdEx("git -C " & quoteShell(strandDir) & " rev-parse --verify --quiet " & quoteShell(origBaseCommit & "^{commit}"))
      origExists = (oCode == 0)

    if origExists and baseRefSha.len > 0 and origBaseCommit != baseRefSha:
      let (uLogOut, uLogCode) = execCmdEx(
        "git -C " & quoteShell(strandDir) & " log --format=%H%x09%s " & quoteShell(origBaseCommit & ".." & baseRefSha)
      )
      if uLogCode == 0:
        for line in uLogOut.splitLines():
          if line.strip().len == 0: continue
          let parts = line.split('\t', maxsplit = 1)
          let sha = parts[0].strip()
          let subj = if parts.len > 1: parts[1].strip() else: ""
          if sha.len > 0:
            upstreamCommits.add(%*{"sha": sha, "subject": subj})

      let (uFilesOut, uFilesCode) = execCmdEx(
        "git -C " & quoteShell(strandDir) & " diff --name-only " & quoteShell(origBaseCommit & ".." & baseRefSha)
      )
      if uFilesCode == 0:
        for f in uFilesOut.splitLines():
          let nf = normalizeRelPath(f)
          if nf.len > 0:
            upstreamFiles.incl(nf)

    let diffBaseRef = if baseRefSha.len > 0: baseRefSha else: baseRef
    if diffBaseRef.len > 0:
      let (sDiffOut, sDiffCode) = execCmdEx(
        "git -C " & quoteShell(strandDir) & " diff --name-only " & quoteShell(diffBaseRef & "..." & effHeadRef)
      )
      if sDiffCode == 0:
        for f in sDiffOut.splitLines():
          let nf = normalizeRelPath(f)
          if nf.len > 0:
            strandFiles.incl(nf)

    if origExists:
      let (_, ancCode) = execCmdEx(
        "git -C " & quoteShell(strandDir) & " merge-base --is-ancestor " & quoteShell(origBaseCommit) & " " & quoteShell(effHeadRef)
      )
      if ancCode == 0:
        let (fpOut, fpCode) = execCmdEx(
          "git -C " & quoteShell(strandDir) & " log --no-merges --first-parent --name-only --format= " & quoteShell(origBaseCommit & ".." & effHeadRef)
        )
        if fpCode == 0:
          for f in fpOut.splitLines():
            let nf = normalizeRelPath(f)
            if nf.len > 0:
              strandFiles.incl(nf)

        let (mListOut, mListCode) = execCmdEx(
          "git -C " & quoteShell(strandDir) & " rev-list --merges --first-parent " & quoteShell(origBaseCommit & ".." & effHeadRef)
        )
        if mListCode == 0:
          for rawSha in mListOut.splitLines():
            let mSha = rawSha.strip()
            if mSha.len == 0: continue
            let (mSubjOut, mSubjCode) = execCmdEx(
              "git -C " & quoteShell(strandDir) & " show -s --format=%s " & quoteShell(mSha)
            )
            let mSubj = if mSubjCode == 0: mSubjOut.strip() else: ""
            let (mDiffOut, mDiffCode) = execCmdEx(
              "git -C " & quoteShell(strandDir) & " show --cc --format= --patch " & quoteShell(mSha)
            )
            let mDiffCc = if mDiffCode == 0: mDiffOut.strip(leading = false, trailing = true) else: ""
            let (mFilesOut, mFilesCode) = execCmdEx(
              "git -C " & quoteShell(strandDir) & " diff-tree --cc --no-commit-id --name-only -r " & quoteShell(mSha)
            )
            if mFilesCode == 0:
              for f in mFilesOut.splitLines():
                let nf = normalizeRelPath(f)
                if nf.len > 0:
                  strandFiles.incl(nf)
            mergeCommits.add(%*{
              "sha": mSha,
              "subject": mSubj,
              "diff_cc": mDiffCc
            })

    for f in strandFiles:
      if f in upstreamFiles:
        sharedOverlapSet.incl(f)

    # Union with declared active-sibling shared overlaps on the same parent branch
    if manifest != nil and strandFiles.len > 0:
      let effProj = if projectName.len > 0: projectName else: resolveProjectName(strandDir, manifest)
      let tid = manifest.getOrDefault("id").getStr(manifest.getOrDefault("task_id").getStr(""))
      let effParent = if baseRef.len > 0: baseRef
                      else: manifest.getOrDefault("parent_branch").getStr(manifest.getOrDefault("base_branch").getStr("main"))
      let cfg = loadVineConfig(startDir = strandDir)
      let repoSharedParsed = parsePatternList(strandDir, cfg.sharedPaths)
      let repoSharedPaths = if repoSharedParsed.ok: repoSharedParsed.patterns else: cfg.sharedPaths
      let mySharedParsed = parsePatternList(strandDir, parseJsonStringList(manifest, "shared_paths") & cfg.sharedPaths)
      let effectiveSharedPaths = if mySharedParsed.ok: mySharedParsed.patterns else: repoSharedPaths
      if effectiveSharedPaths.len > 0:
        let canonicalRepoDir = manifest.getOrDefault("canonical_repo").getStr("")
        let myRepoId = if manifest.getOrDefault("repo_id").getStr("").len > 0: manifest.getOrDefault("repo_id").getStr("")
                       else: resolveRepoId(strandDir)
        let redisSibList = listStrandsRedis("", effProj)
        if redisSibList != nil and redisSibList.kind == JObject and redisSibList.hasKey("strands") and redisSibList["strands"].kind == JArray:
          for s in redisSibList["strands"]:
            let sid = s.getOrDefault("id").getStr(s.getOrDefault("task_id").getStr("")).toLowerAscii
            if sid.len == 0 or (tid.len > 0 and sid == tid.toLowerAscii): continue
            let sst = s.getOrDefault("state").getStr(s.getOrDefault("status").getStr("")).toUpperAscii
            if sst in ["WOVEN", "MERGED", "WEAVED", "CLOSED", "ABANDONED"]: continue
            let sibCanon = s.getOrDefault("canonical_repo").getStr("")
            let sibRepoId = s.getOrDefault("repo_id").getStr("")
            let sameRepo = isSameRepo(myRepoId, canonicalRepoDir, sibRepoId, sibCanon, effProj, s.getOrDefault("project").getStr(""))
            if not sameRepo: continue
            let sibParent = s.getOrDefault("parent_branch").getStr(s.getOrDefault("base_branch").getStr("main"))
            if sibParent != effParent: continue
            let sibOwned = parseJsonStringList(s, "owned_paths")
            let sibShared = parseJsonStringList(s, "shared_paths")
            let sibPath = s.getOrDefault("strand_path").getStr("")
            let sibBranch = s.getOrDefault("branch").getStr("")
            let sibDiffRef = if sibParent.len > 0: sibParent else: s.getOrDefault("base_commit").getStr("")
            let sibTouched = collectStrandTouchedFiles(sibPath, sibDiffRef, sibBranch)
            for p in strandFiles:
              if (matchesAnyPattern(sibOwned, p) or (p in sibTouched)) and
                 matchesAnyPattern(effectiveSharedPaths, p) and
                 (matchesAnyPattern(sibShared, p) or matchesAnyPattern(repoSharedPaths, p)):
                sharedOverlapSet.incl(p)

  var sharedOverlapSeq: seq[string] = @[]
  for f in sharedOverlapSet:
    sharedOverlapSeq.add(f)
  sharedOverlapSeq.sort()

  var outObj = newJObject()
  outObj["orig_base_commit"] = %origBaseCommit
  outObj["upstream_commits_since_fork"] = upstreamCommits
  outObj["shared_overlap_files"] = %sharedOverlapSeq
  outObj["merge_commits"] = mergeCommits
  return outObj

proc formatMergeForensicsMarkdown*(forensics: JsonNode): string =
  if forensics == nil or forensics.kind != JObject:
    return ""
  let upstream = forensics.getOrDefault("upstream_commits_since_fork")
  let overlaps = forensics.getOrDefault("shared_overlap_files")
  let merges = forensics.getOrDefault("merge_commits")
  let hasUpstream = upstream != nil and upstream.kind == JArray and upstream.len > 0
  let hasOverlaps = overlaps != nil and overlaps.kind == JArray and overlaps.len > 0
  let hasMerges = merges != nil and merges.kind == JArray and merges.len > 0
  if not (hasUpstream or hasOverlaps or hasMerges):
    return ""

  var lines = @["## Merge & Shared-File Forensics", ""]
  let origBase = forensics.getOrDefault("orig_base_commit").getStr("")
  if origBase.len > 0:
    lines.add("- **Original Fork Base (`orig_base_commit`)**: `" & sanitizeInlineMarkdown(origBase) & "`")

  if hasUpstream:
    lines.add("")
    lines.add("### Upstream Commits Since Fork")
    lines.add("")
    for item in upstream:
      if item.kind == JObject:
        let sha = sanitizeInlineMarkdown(item.getOrDefault("sha").getStr(""))
        let shortSha = if sha.len > 12: sha[0..<12] else: sha
        let subj = sanitizeInlineMarkdown(item.getOrDefault("subject").getStr(""))
        lines.add("- `" & shortSha & "` " & subj)
      elif item.kind == JString:
        lines.add("- " & sanitizeInlineMarkdown(item.getStr("")))

  if hasOverlaps:
    lines.add("")
    lines.add("### Shared / Overlapping Files")
    lines.add("")
    for item in overlaps:
      let p = sanitizeInlineMarkdown(item.getStr(""))
      if p.len > 0:
        lines.add("- `" & p & "`")

  if hasMerges:
    lines.add("")
    lines.add("### Merge Commit Conflict Resolutions (`git diff --cc`)")
    lines.add("")
    for item in merges:
      if item.kind != JObject: continue
      let sha = sanitizeInlineMarkdown(item.getOrDefault("sha").getStr(""))
      let shortSha = if sha.len > 12: sha[0..<12] else: sha
      let subj = sanitizeInlineMarkdown(item.getOrDefault("subject").getStr(""))
      let diffCc = item.getOrDefault("diff_cc").getStr("")
      lines.add("#### `" & shortSha & "` " & subj)
      lines.add("")
      if diffCc.strip().len > 0:
        let fence = if diffCc.contains("```"): "````" else: "```"
        lines.add(fence & "diff")
        lines.add(diffCc.strip(leading = false, trailing = true))
        lines.add(fence)
      else:
        lines.add("_(clean merge — no combined-diff conflict hunks)_")
      lines.add("")

  return lines.join("\n").strip(leading = false, trailing = true)

proc writeAuditMarkdownReport*(
  project: string,
  taskId: string,
  strandDir: string,
  auditRes: JsonNode,
  manifest: JsonNode = nil,
  headCommit: string = "",
  headRef: string = "HEAD",
  localOnly: bool = false
): tuple[roundPath, latestPath: string, roundNum: int, ok: bool, err: string] =
  let effProject = if project.len > 0: project else: "vine"
  let effTaskId = if taskId.len > 0: taskId else: strandDir.splitPath.tail

  var roundNum = 0
  if effTaskId.len > 0:
    let rResp = allocAuditRoundRedis(effTaskId)
    if rResp != nil and rResp.kind == JObject and rResp.hasKey("audit_round"):
      roundNum = rResp["audit_round"].getInt(0)
  if roundNum <= 0:
    let prevRaw = if manifest != nil: manifest.getOrDefault("audit_round") else: nil
    let prevRound = if prevRaw != nil and prevRaw.kind == JInt: prevRaw.getInt(0)
                    elif prevRaw != nil and prevRaw.kind == JString:
                      try: parseInt(prevRaw.getStr("0").strip()) except CatchableError: 0
                    else: 0
    roundNum = prevRound + 1

  let status = formatGateField(auditRes, "status", "")
  let isRatified = status == "audit_ratified"
  let verdict = if isRatified: "AUDIT_RATIFIED"
                elif status == "audit_rejected": "AUDIT_REJECTED"
                else: status.toUpperAscii

  let author = resolveField(auditRes, manifest, "author")
  let auditor = resolveField(auditRes, manifest, "auditor")
  let mergeTreeSha = resolveField(auditRes, manifest, "merge_tree_sha")
  let effMergeTreeSha = if mergeTreeSha == "(none)": "" else: mergeTreeSha
  let effHeadCommit = if headCommit.len > 0: headCommit
                      elif auditRes != nil and auditRes.hasKey("head_commit") and auditRes["head_commit"].getStr("").len > 0: auditRes["head_commit"].getStr("")
                      elif manifest != nil and manifest.hasKey("head_commit"): manifest["head_commit"].getStr("")
                      else: ""
  let gateToken = resolveField(auditRes, manifest, "gate_token")
  let auditToken = formatGateField(auditRes, "audit_token", "")

  var lines = @[
    "# Vine Key 3 Audit Report (Round " & $roundNum & "): " & effTaskId,
    "",
    "- **Project**: " & effProject,
    "- **Task ID**: " & effTaskId,
    "- **Strand Path**: " & strandDir,
    "- **Author**: " & author,
    "- **Auditor**: " & auditor,
    "- **Verdict**: " & verdict,
    "- **Merge-Tree SHA**: " & mergeTreeSha,
    "- **Gate Token**: " & gateToken
  ]
  if isRatified and auditToken.len > 0:
    lines.add("- **Audit Token**: " & auditToken)
  let contractAmended = (manifest != nil and manifest.hasKey("contract_amended") and (
    (manifest["contract_amended"].kind == JBool and manifest["contract_amended"].getBool()) or
    (manifest["contract_amended"].kind == JString and manifest["contract_amended"].getStr("").toLowerAscii == "true")
  )) or (auditRes != nil and auditRes.getOrDefault("contract_amended").getBool(false))
  if contractAmended:
    var amendedPaths = if auditRes != nil: parseJsonStringList(auditRes, "amended_sealed_paths") else: @[]
    if amendedPaths.len == 0 and manifest != nil:
      amendedPaths = parseJsonStringList(manifest, "amended_sealed_paths")
    let amendedDisplay = if amendedPaths.len > 0: amendedPaths.join(", ") else: "(none)"
    lines.add("- **Contract Amended**: yes (" & amendedDisplay & ")")
  lines.add("")
  lines.add("## Verdict Details")
  lines.add("")
  let findings = formatGateField(auditRes, "findings", "")
  if verdict == "AUDIT_REJECTED":
    let reason = resolveField(auditRes, manifest, "rejection_reason", "(none)")
    lines.add(reason)
    if auditRes != nil and auditRes.hasKey("defect_codes") and auditRes["defect_codes"].kind == JArray and auditRes["defect_codes"].len > 0:
      var tags: seq[string] = @[]
      for item in auditRes["defect_codes"]:
        let t = sanitizeInlineMarkdown(item.getStr(""))
        if t.len > 0: tags.add(t)
      if tags.len > 0:
        lines.add("")
        lines.add("- **Defect Codes**: " & tags.join(", "))
    if findings.len > 0:
      lines.add("")
      lines.add("### Findings")
      lines.add("")
      lines.add(findings)
  else:
    let evidence = formatGateField(auditRes, "evidence", "(none)")
    lines.add(evidence)
    if findings.len > 0:
      lines.add("")
      lines.add("### Detailed Review")
      lines.add("")
      lines.add(findings)

  var traceInfo = extractTraceRefFromNode(auditRes)
  if traceInfo.traceNode == nil and traceInfo.sha256Hex.len == 0:
    traceInfo = extractTraceRefFromNode(manifest)
  let proofSection = formatTraceRefMarkdown(traceInfo.traceNode, traceInfo.sha256Hex)
  if proofSection.len > 0:
    lines.add("")
    lines.add(proofSection)

  var forensicsNode: JsonNode = nil
  if auditRes != nil and auditRes.kind == JObject and
     (auditRes.hasKey("upstream_commits_since_fork") or auditRes.hasKey("merge_commits")):
    forensicsNode = auditRes
  elif strandDir.len > 0 and dirExists(strandDir):
    let forensicsBase =
      if auditRes != nil and auditRes.hasKey("base_ref") and auditRes["base_ref"].getStr().len > 0:
        auditRes["base_ref"].getStr()
      elif manifest != nil and manifest.hasKey("parent_branch") and manifest["parent_branch"].getStr().len > 0:
        manifest["parent_branch"].getStr()
      elif manifest != nil and manifest.hasKey("base_branch") and manifest["base_branch"].getStr().len > 0:
        manifest["base_branch"].getStr()
      else:
        "main"
    forensicsNode = computeMergeForensics(strandDir, manifest, forensicsBase, effProject, headRef = headRef)
  let forensicsMd = formatMergeForensicsMarkdown(forensicsNode)
  if forensicsMd.len > 0:
    lines.add("")
    lines.add(forensicsMd)
  lines.add("")

  let roundName = "audit-round-" & $roundNum & ".md"
  let existingRoundPath = getVineReportDir(effProject, effTaskId) / roundName
  if fileExists(existingRoundPath):
    let existingRaw = try: readFile(existingRoundPath) except CatchableError: ""
    let existingStripped = existingRaw.strip()
    if existingStripped.len > 0 and
       not existingStripped.startsWith("# Vine Key 3 Audit Report (Round ") and
       existingStripped != findings.strip():
      lines.add("## Auditor Review (Preserved)")
      lines.add("")
      lines.add(existingStripped)
      lines.add("")

  let content = lines.join("\n")
  let rRes = writeStrandReport(
    project = effProject,
    taskId = effTaskId,
    name = roundName,
    content = content,
    headCommit = effHeadCommit,
    mergeTreeSha = effMergeTreeSha,
    auditRound = roundNum,
    localOnly = localOnly
  )
  let lRes = writeStrandReport(
    project = effProject,
    taskId = effTaskId,
    name = "audit-latest.md",
    content = content,
    headCommit = effHeadCommit,
    mergeTreeSha = effMergeTreeSha,
    auditRound = roundNum,
    localOnly = localOnly
  )
  let ok = rRes.ok and lRes.ok
  let err = if not rRes.ok: rRes.err elif not lRes.ok: lRes.err else: ""
  return (rRes.localPath, lRes.localPath, roundNum, ok, err)

proc attachAuditReport(
  res: JsonNode,
  project, taskId, strandDir: string,
  manifest: JsonNode,
  headCommit: string = "",
  headRef: string = "HEAD",
  localOnly: bool = false
): tuple[ok: bool, err: string] =
  let report = writeAuditMarkdownReport(project, taskId, strandDir, res, manifest, headCommit = headCommit, headRef = headRef, localOnly = localOnly)
  if report.roundPath.len > 0:
    res["audit_report_path"] = %report.roundPath
    res["audit_latest_path"] = %report.latestPath
    res["audit_round"] = %report.roundNum
  return (report.ok, report.err)

proc countCommitsBehind*(strandDir, baseRef: string, branch: string = "HEAD", canonicalRepo: string = ""): int =
  if baseRef.len == 0 or baseRef == "HEAD":
    return 0
  let headRef = if branch.len > 0 and branch != "HEAD" and
                   execCmdEx("git -C " & quoteShell(strandDir) & " rev-parse --verify --quiet " & quoteShell(branch)).exitCode == 0:
                  branch
                else:
                  "HEAD"
  let (behindOut, behindCode) = execCmdEx("git -C " & quoteShell(strandDir) & " rev-list --count " & quoteShell(headRef & ".." & baseRef))
  if behindCode == 0:
    try: result = parseInt(behindOut.strip())
    except CatchableError: result = 0
  if result == 0 and canonicalRepo.len > 0 and dirExists(canonicalRepo) and
     canonicalizePath(canonicalRepo) != canonicalizePath(strandDir):
    let (canonOut, canonCode) = execCmdEx("git -C " & quoteShell(canonicalRepo) & " rev-parse --verify --quiet " & quoteShell(baseRef))
    if canonCode == 0 and canonOut.strip().len > 0:
      let canonSha = canonOut.strip()
      let (_, ancCode) = execCmdEx("git -C " & quoteShell(strandDir) & " merge-base --is-ancestor " & quoteShell(canonSha) & " " & quoteShell(headRef))
      if ancCode != 0:
        let (localOut, localCode) = execCmdEx("git -C " & quoteShell(strandDir) & " rev-parse --verify --quiet " & quoteShell(baseRef))
        if localCode == 0 and localOut.strip().len > 0:
          let (cOut, cCode) = execCmdEx("git -C " & quoteShell(canonicalRepo) & " rev-list --count " & quoteShell(localOut.strip() & ".." & canonSha))
          if cCode == 0:
            try:
              let n = parseInt(cOut.strip())
              if n > 0: return n
            except CatchableError: discard
        return 1

proc checkConflictMarkers*(strandDir, diffBase, branch: string): tuple[hasConflict: bool, files: seq[string], details: seq[string]] =
  var files: seq[string] = @[]
  var details: seq[string] = @[]

  let (unmergedOut, unmergedCode) = execCmdEx("git -C " & quoteShell(strandDir) & " ls-files -u")
  if unmergedCode == 0 and unmergedOut.strip().len > 0:
    for line in unmergedOut.splitLines():
      let trimmed = line.strip()
      if trimmed.len == 0: continue
      let tabIdx = line.find('\t')
      let path = if tabIdx >= 0 and tabIdx + 1 < line.len: line[tabIdx + 1 .. ^1].strip() else: trimmed
      if path.len > 0 and path notin files:
        files.add(path)
        details.add("Unmerged conflict entry: " & path)

  proc scanDiffCheck(cmd: string) =
    let (outp, _) = execCmdEx(cmd)
    if outp.len == 0: return
    for line in outp.splitLines():
      let trimmed = line.strip()
      let lower = trimmed.toLowerAscii
      let markerIdx = lower.find(": leftover conflict marker")
      if markerIdx >= 0:
        let prefix = trimmed[0 ..< markerIdx]
        let colonIdx = prefix.rfind(':')
        let path = if colonIdx > 0: prefix[0 ..< colonIdx].strip() else: prefix.strip()
        if path.len > 0 and path notin files:
          files.add(path)
        if trimmed notin details:
          details.add(trimmed)

  let headRef = if branch.len > 0 and branch != "HEAD" and
                   execCmdEx("git -C " & quoteShell(strandDir) & " rev-parse --verify --quiet " & quoteShell(branch)).exitCode == 0:
                  branch
                else:
                  "HEAD"
  if diffBase.len > 0 and diffBase != "HEAD":
    scanDiffCheck("git -C " & quoteShell(strandDir) & " diff --check " & quoteShell(diffBase & "..." & headRef))
  scanDiffCheck("git -C " & quoteShell(strandDir) & " diff --check")
  scanDiffCheck("git -C " & quoteShell(strandDir) & " diff --cached --check")

  return (files.len > 0 or details.len > 0, files, details)

proc doBraidGate*(
  branchParam: string = "",
  baseRefParam: string = "HEAD",
  strandDirParam: string = "",
  skipTests: bool = false,
  testCmdParam: string = "",
  allowNoTests: bool = false,
  allowTestOnly: bool = false,
  timeoutSecParam: float = 0.0,
  allowNoChangelog: bool = false,
  autoEnsureUnreleased: bool = false,
  submit: bool = false,
  authorParam: string = "",
  allowDefeatDevices: bool = false,
  isSkeleton: bool = false,
  allowRoleId: bool = false,
  ownPathsParam: seq[string] = @[],
  sealPathsParam: seq[string] = @[],
  buildCmdParam: string = "",
  traceRefParam: string = "",
  forceRetest: bool = false,
  amendContract: bool = false,
  sharedPathsParam: seq[string] = @[],
  localOnly: bool = false,
  remoteParam: string = ""
): tuple[output: JsonNode, exitCode: int] =
  if isSkeleton and amendContract:
    var errObj = newJObject()
    errObj["status"] = %"error"
    errObj["error"] = %"Error: --amend-contract and --skeleton are mutually exclusive."
    return (errObj, 2)
  let traceRef = resolveTraceRef(traceRefParam)
  if not traceRef.ok:
    var errObj = newJObject()
    errObj["status"] = %"error"
    errObj["error"] = %traceRef.err
    return (errObj, 1)
  var strandDir = if strandDirParam.len > 0: strandDirParam.normalizedPath else: getCurrentDir()
  var manifest = findStrandManifest(if strandDirParam.len > 0: strandDirParam else: branchParam)
  if manifest == nil and strandDirParam.len == 0:
    manifest = findStrandManifest(strandDir)
  if manifest != nil:
    let mPath = manifest.getOrDefault("strand_path").getStr("")
    if isRemoteStrand(manifest, mPath):
      return (remoteStrandError(manifest), 1)
    if mPath.len > 0 and dirExists(mPath):
      strandDir = mPath.normalizedPath

  if manifest == nil and strandDirParam.len == 0:
    let (bOut, bCode) = execCmdEx("git -C " & quoteShell(strandDir) & " rev-parse --abbrev-ref HEAD")
    let curBranch = if bCode == 0: bOut.strip() else: ""
    let (cfgOut, cfgCode) = execCmdEx("git -C " & quoteShell(strandDir) & " config vine.taskId")
    let vineTaskId = if cfgCode == 0: cfgOut.strip() else: ""
    if (curBranch in ["main", "master"] or curBranch.len == 0) and vineTaskId.len == 0 and (branchParam.len == 0 or branchParam in ["main", "master", "HEAD"]):
      var errObj = newJObject()
      errObj["status"] = %"error"
      errObj["error"] = %formatActiveStrandsHelp(if submit: "submit" else: "gate", strandDir)
      return (errObj, 1)

  let branch = if branchParam.len > 0 and execCmdEx("git -C " & quoteShell(strandDir) & " rev-parse --verify " & quoteShell(branchParam)).exitCode == 0:
                 branchParam
               elif manifest != nil and manifest.hasKey("branch"):
                 manifest["branch"].getStr()
               elif branchParam.len > 0:
                 branchParam
               else:
                 let (outp, code) = execCmdEx("git -C " & quoteShell(strandDir) & " rev-parse --abbrev-ref HEAD")
                 if code == 0: outp.strip() else: "HEAD"

  let baseRef = if baseRefParam.len > 0 and baseRefParam != "HEAD": baseRefParam
                elif manifest != nil and manifest.hasKey("parent_branch") and manifest["parent_branch"].getStr().len > 0: manifest["parent_branch"].getStr()
                elif manifest != nil and manifest.hasKey("base_branch") and manifest["base_branch"].getStr().len > 0: manifest["base_branch"].getStr()
                else:
                  let (pbOut, pbCode) = execCmdEx("git -C " & quoteShell(strandDir) & " config vine.parentBranch")
                  if pbCode == 0 and pbOut.strip().len > 0: pbOut.strip() else: "HEAD"

  let cfg = loadVineConfig(startDir = strandDir)
  let projectName = resolveProjectName(strandDir, manifest)
  let effectiveEpic = if baseRef.len > 0 and baseRef != "HEAD": baseRef else: cfg.primaryBranch

  var effectiveTimeout = 180.0
  var envTimeout = getEnv("VINE_GATE_TIMEOUT", "").strip()
  if envTimeout.len == 0:
    envTimeout = getEnv("VINE_TEST_TIMEOUT", "").strip()
  if envTimeout.len > 0:
    try: effectiveTimeout = parseFloat(envTimeout)
    except CatchableError: discard
  if cfg.gateTimeout > 0.0:
    effectiveTimeout = cfg.gateTimeout
  if timeoutSecParam > 0.0:
    effectiveTimeout = timeoutSecParam
  let prevStatus = if manifest != nil and manifest.hasKey("status"): manifest["status"].getStr() else: ""
  let priorState = if manifest != nil and manifest.hasKey("state"): manifest["state"].getStr()
                   elif manifest != nil and manifest.hasKey("status"): manifest["status"].getStr()
                   else: "IN_PROGRESS"

  # Track gate evaluation in Redis
  let strandTaskId = if manifest != nil and manifest.hasKey("task_id"): manifest["task_id"].getStr("")
                     elif manifest != nil and manifest.hasKey("id"): manifest["id"].getStr("")
                     else: ""
  if strandTaskId.len > 0:
    discard updateGateRedis(strandTaskId, "GATE_EVALUATING")

  var res = newJObject()
  res["branch"] = %branch
  res["base_ref"] = %baseRef
  res["strand_path"] = %strandDir

  var testOutput = ""
  var gateReportWritten = false
  var gateReportPathCached = ""
  let gateStartMs = getTime().toUnixFloat() * 1000.0
  let reportTaskId = if strandTaskId.len > 0: strandTaskId else: strandDir.splitPath.tail
  proc finishGate(outRes: JsonNode, code: int): tuple[output: JsonNode, exitCode: int] =
    let reportPath = if gateReportWritten:
                       gateReportPathCached
                     else:
                       writeGateMarkdownReport(projectName, reportTaskId, outRes, testOutput)
    if reportPath.len > 0:
      outRes["gate_report_path"] = %reportPath
    if code != 0 or submit:
      let totalDurationMs = getTime().toUnixFloat() * 1000.0 - gateStartMs
      let effAgent = if outRes.hasKey("author") and outRes["author"].getStr("").len > 0:
                       outRes["author"].getStr("")
                     else:
                       resolveStrandAuthor(authorParam, strandDir, manifest)
      let effSeedId = if manifest != nil: manifest.getOrDefault("seed_id").getStr("") else: ""
      let evName = if code == 0: "strand_submitted" else: "gate_failed"
      let evSummary = if code == 0:
                        "Submitted strand " & reportTaskId & " (Keys 1 & 2 passed)"
                      else:
                        "Gate failed for strand " & reportTaskId & " (" & outRes.getOrDefault("status").getStr("error") & ")"
      var journalDetails = %*{
        "merge_tree_sha": outRes.getOrDefault("merge_tree_sha").getStr(""),
        "test_command": outRes.getOrDefault("test_command").getStr(""),
        "duration_ms": totalDurationMs,
        "gate_token": outRes.getOrDefault("gate_token").getStr(""),
        "report_path": reportPath
      }
      if code == 0 and traceRef.sha256Hex.len > 0:
        journalDetails["trace_ref_sha256"] = %traceRef.sha256Hex
        if traceRef.traceUrl.len > 0:
          journalDetails["trace_url"] = %traceRef.traceUrl
      if code == 0 and outRes.getOrDefault("contract_amended").getBool(false):
        journalDetails["contract_amended"] = %true
        if outRes.hasKey("amended_sealed_paths"):
          journalDetails["amended_sealed_paths"] = outRes["amended_sealed_paths"]
      appendJournalEvent(
        event = evName,
        project = projectName,
        taskId = reportTaskId,
        seedId = effSeedId,
        agent = effAgent,
        summary = evSummary,
        details = journalDetails,
        metaAgents = [effAgent]
      )
    return (outRes, code)

  # --- KEY 1: In-Memory Mechanical Conflict Gate ---
  let t0 = getTime().toUnixFloat()
  let cmd = "git -C " & quoteShell(strandDir) & " merge-tree --write-tree " & quoteShell(baseRef) & " " & quoteShell(branch)
  let (mtOut, mtCode) = try:
    execCmdEx(cmd)
  except CatchableError as e:
    (e.msg, 1)
  let latencyMs = (getTime().toUnixFloat() - t0) * 1000.0
  res["mechanical_gate_ms"] = %latencyMs

  if mtCode != 0:
    res["status"] = %"conflict"
    res["clean"] = %false
    res["key1_mechanical"] = %"FAIL"
    var conflictLines = newJArray()
    for line in mtOut.splitLines():
      let t = line.strip()
      if t.len > 0: conflictLines.add(%t)
    res["conflicts"] = conflictLines

    if strandTaskId.len > 0:
      discard updateGateRedis(strandTaskId, "CONFLICTED", extraJson = "{\"verified_test_command\":\"\"}")

    return finishGate(res, 1)

  let treeSha = mtOut.strip().splitLines()[0]
  res["key1_mechanical"] = %"PASS"
  res["merge_tree_sha"] = %treeSha

  let diffBase = if baseRef.len > 0 and baseRef != "HEAD": baseRef
                 elif manifest != nil and manifest.hasKey("parent_branch") and manifest["parent_branch"].getStr().len > 0: manifest["parent_branch"].getStr()
                 elif manifest != nil and manifest.hasKey("base_branch") and manifest["base_branch"].getStr().len > 0: manifest["base_branch"].getStr()
                 elif manifest != nil and manifest.hasKey("base_commit") and manifest["base_commit"].getStr().len > 0: manifest["base_commit"].getStr()
                 else: cfg.primaryBranch

  let canonicalRepoDir = if manifest != nil and manifest.hasKey("canonical_repo") and dirExists(manifest["canonical_repo"].getStr("")):
                           manifest["canonical_repo"].getStr("")
                         else:
                           let (cdOut, cdCode) = execCmdEx("git -C " & quoteShell(strandDir) & " rev-parse --git-common-dir")
                           if cdCode == 0 and cdOut.strip().len > 0:
                             let rawC = cdOut.strip()
                             let absC = if isAbsolute(rawC): rawC.normalizedPath else: (strandDir / rawC).normalizedPath
                             if absC.splitPath.tail == ".git": absC.parentDir() else: ""
                           else: ""

  # --- UNMERGED INDEX & LEFTOVER CONFLICT-MARKER CHECK ---
  let conflictCheck = checkConflictMarkers(strandDir, diffBase, branch)
  if conflictCheck.hasConflict:
    res["status"] = %"conflict"
    res["clean"] = %false
    res["key1_mechanical"] = %"FAIL"
    res["conflicted_files"] = %conflictCheck.files
    var conflictLines = newJArray()
    for d in conflictCheck.details:
      conflictLines.add(%d)
    res["conflicts"] = conflictLines
    res["message"] = %("Unresolved merge conflict or leftover conflict markers detected in: " & conflictCheck.files.join(", "))
    if strandTaskId.len > 0:
      discard updateGateRedis(strandTaskId, "CONFLICTED", extraJson = "{\"verified_test_command\":\"\"}")
    return finishGate(res, ExitGateConflict)

  # --- LIVE DIFF COLLECTION, SYMLINK CONTAINMENT, SEALING & OWNERSHIP ENFORCEMENT ---
  let changes = collectStrandChanges(strandDir, diffBase, branch)
  if not changes.ok:
    res["status"] = %"ownership_violation"
    res["clean"] = %false
    res["ownership_gate"] = %"FAIL"
    res["ownership_error"] = %changes.err
    if strandTaskId.len > 0:
      recordGateFailure(strandTaskId, priorState, changes.err)
    return finishGate(res, ExitGateOwnershipViolation)

  # Normalize authoritative owned_paths, shared_paths, and sealed_paths
  let repoSharedParsed = parsePatternList(strandDir, cfg.sharedPaths)
  if not repoSharedParsed.ok:
    res["status"] = %"ownership_violation"
    res["clean"] = %false
    res["ownership_gate"] = %"FAIL"
    res["ownership_error"] = %("Invalid [ownership].shared_paths pattern: " & repoSharedParsed.err)
    if strandTaskId.len > 0:
      recordGateFailure(strandTaskId, priorState, res["ownership_error"].getStr())
    return finishGate(res, ExitGateOwnershipViolation)
  let repoSharedPaths = repoSharedParsed.patterns

  let manifestShared = parseJsonStringList(manifest, "shared_paths")
  let sharedParsed = parsePatternList(strandDir, sharedPathsParam & manifestShared & cfg.sharedPaths)
  if not sharedParsed.ok:
    res["status"] = %"ownership_violation"
    res["clean"] = %false
    res["ownership_gate"] = %"FAIL"
    res["ownership_error"] = %("Invalid --shared path pattern: " & sharedParsed.err)
    if strandTaskId.len > 0:
      recordGateFailure(strandTaskId, priorState, res["ownership_error"].getStr())
    return finishGate(res, ExitGateOwnershipViolation)
  let effectiveSharedPaths = sharedParsed.patterns

  let manifestOwned = parseJsonStringList(manifest, "owned_paths")
  let registeredOwned = if manifestOwned.len > 0: manifestOwned
                        elif strandTaskId.len > 0 and cfg.ownership.hasKey(strandTaskId.toLowerAscii): cfg.ownership[strandTaskId.toLowerAscii]
                        else: @[]
  var effectiveOwnedPaths: seq[string] = @[]
  if registeredOwned.len > 0:
    let regParsed = parsePatternList(strandDir, registeredOwned)
    if not regParsed.ok:
      res["status"] = %"ownership_violation"
      res["clean"] = %false
      res["ownership_gate"] = %"FAIL"
      res["ownership_error"] = %("Invalid registered ownership pattern: " & regParsed.err)
      if strandTaskId.len > 0:
        recordGateFailure(strandTaskId, priorState, res["ownership_error"].getStr())
      return finishGate(res, ExitGateOwnershipViolation)
    effectiveOwnedPaths = regParsed.patterns
    if ownPathsParam.len > 0:
      let reqParsed = parsePatternList(strandDir, ownPathsParam)
      if not reqParsed.ok:
        res["status"] = %"ownership_violation"
        res["clean"] = %false
        res["ownership_gate"] = %"FAIL"
        res["ownership_error"] = %("Invalid ownership pattern: " & reqParsed.err)
        if strandTaskId.len > 0:
          recordGateFailure(strandTaskId, priorState, res["ownership_error"].getStr())
        return finishGate(res, ExitGateOwnershipViolation)
      for reqPat in reqParsed.patterns:
        var covered = false
        for regPat in regParsed.patterns:
          if reqPat == regPat or patternSubset(reqPat, regPat):
            covered = true
            break
        if not covered:
          res["status"] = %"ownership_violation"
          res["clean"] = %false
          res["ownership_gate"] = %"FAIL"
          res["ownership_error"] = %("Ownership Bypass Violation: Requested --own pattern '" & reqPat & "' is not covered by pre-registered ownership [" & regParsed.patterns.join(", ") & "].")
          if strandTaskId.len > 0:
            recordGateFailure(strandTaskId, priorState, res["ownership_error"].getStr())
          return finishGate(res, ExitGateOwnershipViolation)
  elif ownPathsParam.len > 0:
    let reqParsed = parsePatternList(strandDir, ownPathsParam)
    if not reqParsed.ok:
      res["status"] = %"ownership_violation"
      res["clean"] = %false
      res["ownership_gate"] = %"FAIL"
      res["ownership_error"] = %("Invalid ownership pattern: " & reqParsed.err)
      if strandTaskId.len > 0:
        recordGateFailure(strandTaskId, priorState, res["ownership_error"].getStr())
      return finishGate(res, ExitGateOwnershipViolation)
    effectiveOwnedPaths = reqParsed.patterns

    let canonicalRepoDir = if manifest != nil and manifest.hasKey("canonical_repo"): manifest["canonical_repo"].getStr("")
                           else:
                             let (cdOut, cdCode) = execCmdEx("git -C " & quoteShell(strandDir) & " rev-parse --git-common-dir")
                             if cdCode == 0 and cdOut.strip().len > 0:
                               let rawC = cdOut.strip()
                               let absC = if isAbsolute(rawC): rawC.normalizedPath else: (strandDir / rawC).normalizedPath
                               if absC.splitPath.tail == ".git": absC.parentDir() else: ""
                             else: ""
    let myRepoId = if manifest != nil and manifest.getOrDefault("repo_id").getStr("").len > 0: manifest.getOrDefault("repo_id").getStr("")
                   else: resolveRepoId(strandDir)
    let redisList = listStrandsRedis("", projectName)
    if redisList != nil and redisList.kind == JObject:
      if redisList.hasKey("error"):
        res["status"] = %"ownership_violation"
        res["clean"] = %false
        res["ownership_gate"] = %"FAIL"
        res["ownership_error"] = %("Ownership Check Failed: Cannot verify sibling strands in Redis: " & redisList["error"].getStr())
        if strandTaskId.len > 0:
          recordGateFailure(strandTaskId, priorState, res["ownership_error"].getStr())
        return finishGate(res, ExitGateOwnershipViolation)
      if redisList.hasKey("strands") and redisList["strands"].kind == JArray:
        for s in redisList["strands"]:
          let sid = s.getOrDefault("id").getStr(s.getOrDefault("task_id").getStr("")).toLowerAscii
          if sid.len == 0 or (strandTaskId.len > 0 and sid == strandTaskId.toLowerAscii): continue
          let sst = s.getOrDefault("state").getStr(s.getOrDefault("status").getStr("")).toUpperAscii
          if sst in ["WOVEN", "MERGED", "WEAVED", "CLOSED", "ABANDONED"]: continue
          let sibCanon = s.getOrDefault("canonical_repo").getStr("")
          let sibRepoId = s.getOrDefault("repo_id").getStr("")
          let sameRepo = isSameRepo(myRepoId, canonicalRepoDir, sibRepoId, sibCanon, projectName, s.getOrDefault("project").getStr(""))
          if not sameRepo: continue
          let sibParent = s.getOrDefault("parent_branch").getStr(s.getOrDefault("base_branch").getStr("main"))
          if sibParent != effectiveEpic: continue
          let sibOwned = parseJsonStringList(s, "owned_paths")
          let sibShared = parseJsonStringList(s, "shared_paths") & repoSharedPaths
          for p1 in effectiveOwnedPaths:
            for p2 in sibOwned:
              if patternsOverlap(p1, p2):
                let overlapShared = (patternCoveredByList(p1, effectiveSharedPaths) and patternCoveredByList(p1, sibShared)) or
                                    (patternCoveredByList(p2, effectiveSharedPaths) and patternCoveredByList(p2, sibShared))
                if not overlapShared:
                  res["status"] = %"ownership_violation"
                  res["clean"] = %false
                  res["ownership_gate"] = %"FAIL"
                  res["ownership_error"] = %("Ownership Conflict Violation: Ad-hoc --own '" & p1 & "' overlaps active sibling strand '" & sid & "' ('" & p2 & "') on '" & effectiveEpic & "'.")
                  if strandTaskId.len > 0:
                    recordGateFailure(strandTaskId, priorState, res["ownership_error"].getStr())
                  return finishGate(res, ExitGateOwnershipViolation)

  let manifestSealed = parseJsonStringList(manifest, "sealed_paths")
  let explicitSealParsed = parsePatternList(strandDir, sealPathsParam & manifestSealed & cfg.sealedPaths)
  if not explicitSealParsed.ok:
    res["status"] = %"error"
    res["clean"] = %false
    res["error"] = %("Invalid sealed pattern: " & explicitSealParsed.err)
    return finishGate(res, ExitGateFailure)
  var effectiveSealedPaths = explicitSealParsed.patterns
  var amendedSealedPaths: seq[string] = @[]

  if not isSkeleton:
    var epicHashes = initTable[string, string]()
    let epicSealResp = getEpicSealRedis(projectName, effectiveEpic)
    if epicSealResp != nil and epicSealResp.kind == JObject:
      if epicSealResp.hasKey("error"):
        if effectiveSealedPaths.len > 0 or effectiveEpic.startsWith("epic/"):
          res["status"] = %"error"
          res["clean"] = %false
          res["error"] = %("Failed to query epic contract seal from Redis: " & epicSealResp["error"].getStr())
          return finishGate(res, ExitGateFailure)
      elif epicSealResp.getOrDefault("status").getStr("") == "OK":
        let epicPaths = parseJsonStringList(epicSealResp, "sealed_paths")
        for ep in epicPaths:
          let normEp = normalizeRelPath(ep)
          if normEp.len > 0 and normEp notin effectiveSealedPaths:
            effectiveSealedPaths.add(normEp)
        if epicSealResp.hasKey("sealed_hashes") and epicSealResp["sealed_hashes"].kind == JObject:
          for k, v in epicSealResp["sealed_hashes"]:
            let nk = normalizeRelPath(k)
            if nk.len > 0:
              epicHashes[nk] = v.getStr("")
              if nk notin effectiveSealedPaths:
                effectiveSealedPaths.add(nk)

    # Check 1: Contract Tampering (ExitGateContractTampered = 8)
    for p in changes.allPaths:
      if isEphemeralMetadataPath(p): continue
      let explicitlySealed = epicHashes.hasKey(p) or (block:
        var matched = false
        for sp in effectiveSealedPaths:
          if matchPathPattern(sp, p):
            matched = true
            break
        matched)
      if explicitlySealed:
        if amendContract:
          if p notin amendedSealedPaths:
            amendedSealedPaths.add(p)
        else:
          res["status"] = %"contract_tampered"
          res["clean"] = %false
          res["contract_gate"] = %"FAIL"
          res["contract_error"] = %("Contract Tampering Violation: Sealed contract file '" & p & "' cannot be modified, renamed, deleted, or symlinked in a non-skeleton strand.")
          if strandTaskId.len > 0:
            recordGateFailure(strandTaskId, priorState, res["contract_error"].getStr())
          return finishGate(res, ExitGateContractTampered)

    # Check 2: Stale Contract (ExitGateStaleContract = 10)
    for sealedRel, expectedHash in epicHashes:
      if expectedHash.len == 0: continue
      if amendContract and sealedRel in amendedSealedPaths:
        continue
      let containment = validatePathContainment(strandDir, sealedRel)
      if not containment.ok or containment.isSymlink:
        res["status"] = %"stale_contract"
        res["clean"] = %false
        res["contract_gate"] = %"FAIL"
        res["stale_contract_error"] = %("Stale Contract Violation: Sealed contract '" & sealedRel & "' failed containment check. Run 'vine sync' inside the strand.")
        if strandTaskId.len > 0:
          recordGateFailure(strandTaskId, priorState, res["stale_contract_error"].getStr())
        return finishGate(res, ExitGateStaleContract)
      let fullSealed = strandDir / sealedRel
      if not fileExists(fullSealed):
        res["status"] = %"stale_contract"
        res["clean"] = %false
        res["contract_gate"] = %"FAIL"
        res["stale_contract_error"] = %("Stale Contract Violation: Sealed contract '" & sealedRel & "' is missing from strand working tree vs epic seal on '" & effectiveEpic & "'. Run 'vine sync' inside the strand.")
        if strandTaskId.len > 0:
          recordGateFailure(strandTaskId, priorState, res["stale_contract_error"].getStr())
        return finishGate(res, ExitGateStaleContract)
      let rawSealed = readFile(fullSealed)
      let liveHash = sha256(rawSealed)
      if not matchesSealedContentHash(rawSealed, expectedHash):
        res["status"] = %"stale_contract"
        res["clean"] = %false
        res["contract_gate"] = %"FAIL"
        res["stale_contract_error"] = %("Stale Contract Violation: Sealed contract '" & sealedRel & "' hash (" & liveHash & ") differs from live Redis epic seal (" & expectedHash & ") on '" & effectiveEpic & "'. Run 'vine sync' inside the strand.")
        if strandTaskId.len > 0:
          recordGateFailure(strandTaskId, priorState, res["stale_contract_error"].getStr())
        return finishGate(res, ExitGateStaleContract)

  # Check 3: Disjoint Write-Set Ownership & Shared-Path Sibling Overlap (ExitGateOwnershipViolation = 9)
  if effectiveSharedPaths.len > 0:
    res["shared_paths"] = %effectiveSharedPaths

  if effectiveOwnedPaths.len > 0:
    res["owned_paths"] = %effectiveOwnedPaths
    var outOfScope: seq[string] = @[]
    for p in changes.allPaths:
      if isEphemeralMetadataPath(p): continue
      if isChangelogRelPath(p): continue
      let allowed = matchesAnyPattern(effectiveOwnedPaths, p) or matchesAnyPattern(effectiveSharedPaths, p)
      if not allowed and p notin outOfScope:
        outOfScope.add(p)
    if outOfScope.len > 0:
      res["status"] = %"ownership_violation"
      res["clean"] = %false
      res["ownership_gate"] = %"FAIL"
      res["out_of_scope_files"] = %outOfScope
      res["ownership_error"] = %("Ownership Violation: File(s) outside strand owned_paths [" & effectiveOwnedPaths.join(", ") & "]: " & outOfScope.join(", "))
      if strandTaskId.len > 0:
        recordGateFailure(strandTaskId, priorState, res["ownership_error"].getStr())
      return finishGate(res, ExitGateOwnershipViolation)

  # Sibling strand overlap check (allows declared shared_paths overlaps, rejects undeclared overlaps)
  var sharedOverlapFiles: seq[string] = @[]
  var modifiedNonMeta: seq[string] = @[]
  for p in changes.allPaths:
    if isEphemeralMetadataPath(p) or isChangelogRelPath(p): continue
    if p notin modifiedNonMeta:
      modifiedNonMeta.add(p)

  if modifiedNonMeta.len > 0:
    let canonicalRepoDir = if manifest != nil and manifest.hasKey("canonical_repo"): manifest["canonical_repo"].getStr("")
                           else:
                             let (cdOut, cdCode) = execCmdEx("git -C " & quoteShell(strandDir) & " rev-parse --git-common-dir")
                             if cdCode == 0 and cdOut.strip().len > 0:
                               let rawC = cdOut.strip()
                               let absC = if isAbsolute(rawC): rawC.normalizedPath else: (strandDir / rawC).normalizedPath
                               if absC.splitPath.tail == ".git": absC.parentDir() else: ""
                             else: ""
    let myRepoId = if manifest != nil and manifest.getOrDefault("repo_id").getStr("").len > 0: manifest.getOrDefault("repo_id").getStr("")
                   else: resolveRepoId(strandDir)
    let redisSibList = listStrandsRedis("", projectName)
    if redisSibList != nil and redisSibList.kind == JObject and redisSibList.hasKey("strands") and redisSibList["strands"].kind == JArray:
      for s in redisSibList["strands"]:
        let sid = s.getOrDefault("id").getStr(s.getOrDefault("task_id").getStr("")).toLowerAscii
        if sid.len == 0 or (strandTaskId.len > 0 and sid == strandTaskId.toLowerAscii): continue
        let sst = s.getOrDefault("state").getStr(s.getOrDefault("status").getStr("")).toUpperAscii
        if sst in ["WOVEN", "MERGED", "WEAVED", "CLOSED", "ABANDONED"]: continue
        let sibCanon = s.getOrDefault("canonical_repo").getStr("")
        let sibRepoId = s.getOrDefault("repo_id").getStr("")
        let sameRepo = isSameRepo(myRepoId, canonicalRepoDir, sibRepoId, sibCanon, projectName, s.getOrDefault("project").getStr(""))
        if not sameRepo: continue
        let sibParent = s.getOrDefault("parent_branch").getStr(s.getOrDefault("base_branch").getStr("main"))
        if sibParent != effectiveEpic: continue

        let sibOwned = parseJsonStringList(s, "owned_paths")
        let sibShared = parseJsonStringList(s, "shared_paths")
        let ownershipActive = effectiveOwnedPaths.len > 0 or effectiveSharedPaths.len > 0 or sibOwned.len > 0 or sibShared.len > 0
        if not ownershipActive: continue

        let sibPath = s.getOrDefault("strand_path").getStr("")
        let sibBranch = s.getOrDefault("branch").getStr("")
        let sibDiffRef = if sibParent.len > 0: sibParent else: s.getOrDefault("base_commit").getStr("")
        let sibTouched = collectStrandTouchedFiles(sibPath, sibDiffRef, sibBranch)

        for p in modifiedNonMeta:
          let overlapsSib = matchesAnyPattern(sibOwned, p) or (p in sibTouched)
          if overlapsSib:
            let mySharedOk = matchesAnyPattern(effectiveSharedPaths, p)
            let sibSharedOk = matchesAnyPattern(sibShared, p) or matchesAnyPattern(repoSharedPaths, p)
            if mySharedOk and sibSharedOk:
              if p notin sharedOverlapFiles:
                sharedOverlapFiles.add(p)
            else:
              res["status"] = %"ownership_violation"
              res["clean"] = %false
              res["ownership_gate"] = %"FAIL"
              res["ownership_error"] = %("Ownership Overlap Violation: Modified file '" & p & "' overlaps active sibling strand '" & sid & "' on '" & effectiveEpic & "' without shared_paths declaration.")
              if strandTaskId.len > 0:
                recordGateFailure(strandTaskId, priorState, res["ownership_error"].getStr())
              return finishGate(res, ExitGateOwnershipViolation)

  if sharedOverlapFiles.len > 0:
    sharedOverlapFiles.sort()
    res["shared_overlap_files"] = %sharedOverlapFiles
  if effectiveOwnedPaths.len > 0 or sharedOverlapFiles.len > 0:
    res["ownership_gate"] = %"PASS"

  # --- BASE DIVERGED CHECK (ExitGateBaseDiverged = 11) & AUTO-HEAL REDIS base_commit ---
  if diffBase.len > 0 and diffBase != "HEAD":
    let commitsBehind = countCommitsBehind(strandDir, diffBase, branch, canonicalRepoDir)
    if commitsBehind > 0:
      res["status"] = %"base_diverged"
      res["clean"] = %false
      res["base_branch"] = %diffBase
      res["commits_behind"] = %commitsBehind
      res["base_diverged_error"] = %("Base branch '" & diffBase & "' has diverged (" & $commitsBehind & " commit(s) behind '" & branch & "'). Fast-forward weave is impossible until synced.")
      res["message"] = res["base_diverged_error"]
      res["remediation"] = %"Run 'vine sync' in the strand, resolve any conflicts, re-run 'vine submit', and obtain a fresh Key 3 audit."
      if strandTaskId.len > 0:
        recordGateFailure(strandTaskId, priorState, res["base_diverged_error"].getStr())
      return finishGate(res, ExitGateBaseDiverged)
    elif manifest != nil and strandTaskId.len > 0:
      let (baseHeadOut, baseHeadCode) = execCmdEx("git -C " & quoteShell(strandDir) & " rev-parse --verify --quiet " & quoteShell(diffBase))
      let baseHead = if baseHeadCode == 0: baseHeadOut.strip() else: ""
      let recordedBase = manifest.getOrDefault("base_commit").getStr("")
      let recordedMergeBase = manifest.getOrDefault("intended_merge_base").getStr("")
      if baseHead.len > 0 and ((recordedBase.len > 0 and recordedBase != baseHead) or (recordedMergeBase.len > 0 and recordedMergeBase != baseHead)):
        let headRef = if branch.len > 0 and branch != "HEAD" and
                         execCmdEx("git -C " & quoteShell(strandDir) & " rev-parse --verify --quiet " & quoteShell(branch)).exitCode == 0:
                        branch
                      else:
                        "HEAD"
        let (_, ancCode) = execCmdEx("git -C " & quoteShell(strandDir) & " merge-base --is-ancestor " & quoteShell(baseHead) & " " & quoteShell(headRef))
        if ancCode == 0:
          let (mbOut, mbCode) = execCmdEx("git -C " & quoteShell(strandDir) & " merge-base " & quoteShell(baseHead) & " " & quoteShell(headRef))
          let healedMergeBase = if mbCode == 0 and mbOut.strip().len > 0: mbOut.strip() else: baseHead
          discard syncBaseRedis(strandTaskId, baseHead, healedMergeBase)
          let refreshed = getStrandRedis(strandTaskId)
          if refreshed != nil and refreshed.kind == JObject:
            manifest = refreshed
          res["base_commit_healed"] = %true

  # --- TWO-POINT DIFF & CONSUMER CALL-SITE VERIFICATION ---
  if not allowTestOnly:
    if changes.committedEntries.len > 0:
      var diffFiles: seq[string] = @[]
      var rawDiffFiles: seq[string] = @[]
      var diffStatuses: seq[tuple[status: char, path: string]] = @[]
      var appFilesChanged = 0
      var testFilesChanged = 0
      var newCapabilities: seq[string] = @[]

      for entry in changes.committedEntries:
        let statusCode = entry.status
        let normPath = entry.path
        rawDiffFiles.add(normPath)
        if entry.oldPath.len > 0:
          rawDiffFiles.add(entry.oldPath)

        # Ignore coordination metadata & root non-source files for Two-Point Diff classification
        if normPath in [".envrc", ".gitignore", "vine.toml", "README.md", "LICENSE"] or
           normPath.startsWith(".git") or normPath.startsWith(".rhizo"):
          continue

        diffFiles.add(normPath)
        diffStatuses.add((statusCode, normPath))

        if normPath.startsWith("tests/") or normPath.startsWith("test/"):
          inc testFilesChanged
        elif normPath.startsWith("src/") or normPath.startsWith("bin/") or
             normPath.startsWith("lib/") or normPath.startsWith("app/"):
          inc appFilesChanged
          if statusCode == 'A':
            newCapabilities.add(normPath)

      if isSkeleton:
        res["two_point_diff"] = %"PASS (skeleton: contract stubs and test skeletons exempted)"
      else:
        # Invariant 1: Reject strands where 100% of changes are in tests/
        if diffFiles.len > 0 and testFilesChanged == diffFiles.len:
          res["status"] = %"two_point_diff_failed"
          res["clean"] = %false
          res["two_point_diff"] = %"FAIL"
          res["two_point_diff_error"] = %"Two-Point Diff Violation: 100% of changes are in tests/. Deliverable must include production capability in application source files (src/, bin/, etc.)."
          if strandTaskId.len > 0:
            recordGateFailure(strandTaskId, priorState, res["two_point_diff_error"].getStr())
          return finishGate(res, 3)

        # Invariant 2: Newly introduced capabilities must have a consumer call-site in application source files
        for newCap in newCapabilities:
          let capName = newCap.splitPath.tail.changeFileExt("") # e.g. "auth" from "src/auth.nim"
          if capName.len < 2: continue
          var hasConsumer = false

          # Check other changed application source files in diff
          for (st, path) in diffStatuses:
            if (path.startsWith("src/") or path.startsWith("bin/") or path.startsWith("lib/") or path.startsWith("app/")) and path != newCap:
              let fullPath = strandDir / path
              if fileExists(fullPath):
                try:
                  if readFile(fullPath).contains(capName):
                    hasConsumer = true
                    break
                except CatchableError: discard

          # If not in diff, search existing source files in application directories
          if not hasConsumer:
            for appSub in ["src", "bin", "lib", "app"]:
              let appDir = strandDir / appSub
              if dirExists(appDir):
                for p in walkDirRec(appDir):
                  if p.normalizedPath != (strandDir / newCap).normalizedPath:
                    try:
                      if readFile(p).contains(capName):
                        hasConsumer = true
                        break
                    except CatchableError: discard
                if hasConsumer: break

          if not hasConsumer:
            res["status"] = %"two_point_diff_failed"
            res["clean"] = %false
            res["two_point_diff"] = %"FAIL"
            res["two_point_diff_error"] = %("Two-Point Diff Violation: Newly introduced capability '" & newCap &
              "' lacks a consumer call-site in application source files (src/, bin/, etc.). Shelfware without production caller is prohibited.")
            if strandTaskId.len > 0:
              recordGateFailure(strandTaskId, priorState, res["two_point_diff_error"].getStr())
            return finishGate(res, 3)

        res["two_point_diff"] = %"PASS"

      # --- CHANGELOG GATE (Unreleased Section Verification) ---
      let changelogFile = findChangelogFile(strandDir)
      let effectiveAllowNoChangelog = allowNoChangelog or cfg.allowNoChangelog
      let parentBranchForChangelog = if baseRef.len > 0 and baseRef != "HEAD": baseRef
                                     elif manifest != nil: manifest.getOrDefault("parent_branch").getStr(manifest.getOrDefault("base_branch").getStr(""))
                                     else: ""
      let isEpicChild = parentBranchForChangelog.startsWith("epic/")

      if changelogFile.len > 0:
        res["changelog_file"] = %changelogFile
        var changelogChanged = false
        for p in rawDiffFiles:
          let low = p.toLowerAscii
          if low == changelogFile.toLowerAscii or low.endsWith("/" & changelogFile.toLowerAscii):
            changelogChanged = true
            break

        if not effectiveAllowNoChangelog:
          var changelogQueued = false
          if not changelogChanged and isEpicChild:
            let lookupTaskId = if strandTaskId.len > 0: strandTaskId else: branch
            let clResp = changelogListRedis(projectName, parentBranchForChangelog)
            if clResp != nil and clResp.kind == JObject and not clResp.hasKey("error"):
              let clEntries = clResp.getOrDefault("entries")
              if clEntries != nil and clEntries.kind == JArray:
                for item in clEntries:
                  if item.getOrDefault("task_id").getStr("").toLowerAscii == lookupTaskId.toLowerAscii and
                     item.getOrDefault("entry").getStr("").strip().len > 0:
                    changelogQueued = true
                    break

          if changelogQueued:
            res["changelog_queued"] = %true
            res["changelog_epic"] = %parentBranchForChangelog
            res["changelog_gate"] = %"PASS (queued in epic changelog)"
          elif not changelogChanged:
            res["status"] = %"changelog_violation"
            res["clean"] = %false
            res["changelog_gate"] = %"FAIL"
            if isEpicChild:
              res["changelog_error"] = %("Changelog Gate Violation: Repository contains '" & changelogFile &
                "', and this epic child strand has neither a changelog diff nor a queued entry for '" & parentBranchForChangelog &
                "'. Run 'vine changelog \"<entry>\"' to queue your entry in Redis (or update " & changelogFile & " or pass --allow-no-changelog).")
            else:
              res["changelog_error"] = %("Changelog Gate Violation: Repository contains '" & changelogFile &
                "', but this strand diff does not include a changelog update. Record your deliverable under the '## [Unreleased]' section (or run 'vine changelog \"<entry>\"' or pass --allow-no-changelog).")
            if strandTaskId.len > 0:
              recordGateFailure(strandTaskId, priorState, res["changelog_error"].getStr())
            return finishGate(res, ExitGateChangelogViolation)
          else:
            let changelogFullPath = strandDir / changelogFile
            if fileExists(changelogFullPath):
              let clContent = readFile(changelogFullPath)
              if not hasUnreleasedSection(clContent):
                if autoEnsureUnreleased:
                  let updated = ensureUnreleasedSection(clContent)
                  writeFile(changelogFullPath, updated)
                  res["changelog_gate"] = %"PASS (auto-ensured unreleased section)"
                else:
                  res["status"] = %"changelog_violation"
                  res["clean"] = %false
                  res["changelog_gate"] = %"FAIL"
                  res["changelog_error"] = %("Changelog Gate Violation: '" & changelogFile &
                    "' is modified in strand, but is missing an '## [Unreleased]' section. Add or run 'vine changelog --ensure-unreleased'.")
                  if strandTaskId.len > 0:
                    recordGateFailure(strandTaskId, priorState, res["changelog_error"].getStr())
                  return finishGate(res, ExitGateChangelogViolation)
              else:
                res["changelog_gate"] = %"PASS"
        else:
          res["changelog_gate"] = %"SKIPPED (allow-no-changelog)"
      else:
        res["changelog_gate"] = %"SKIPPED (no changelog in repository)"
    else:
      res["two_point_diff"] = %"PASS"
      res["changelog_gate"] = %"SKIPPED (no changes in diff)"
  else:
    res["two_point_diff"] = %"SKIPPED (allow-test-only)"
    res["changelog_gate"] = %"SKIPPED (allow-test-only)"

  # Backwards-compatible no-op flags (heuristic enforcement moved to Key 3 Pillar 6)
  discard allowDefeatDevices
  discard cfg.allowDefeatDevices

  # --- KEY 2: Live Compiler & Test Suite Gate (Anti-Green Mirage) ---
  let cacheEnv = buildBuildCacheEnv(strandDir, cfg)
  let manifestBuildCmd = if manifest != nil and manifest.hasKey("build_command"): manifest["build_command"].getStr() else: ""
  let effectiveBuildCmd = if buildCmdParam.len > 0: buildCmdParam
                          elif manifestBuildCmd.len > 0: manifestBuildCmd
                          elif cfg.buildCommand.len > 0: cfg.buildCommand
                          elif isSkeleton: detectBuildCommand(strandDir)
                          else: ""
  let manifestTestCmd = if manifest != nil and manifest.hasKey("test_command"): manifest["test_command"].getStr() else: ""
  let testCmd = if testCmdParam.len > 0: testCmdParam
                elif manifestTestCmd.len > 0: manifestTestCmd
                elif cfg.testCommand.len > 0: cfg.testCommand
                else: detectTestCommand(strandDir)

  var key2Memoized = false
  if isSkeleton:
    let effContractMarkers = cfg.effectiveContractMarkers()
    res["contract_primitives"] = %effContractMarkers
    # --- TWO-PHASE RED-BEFORE-GREEN (Phase 1 Build/Compile + Phase 2 Red Stub Verification) ---
    if effectiveBuildCmd.len > 0:
      res["build_command"] = %effectiveBuildCmd
      let (bOut, bCode, bTimedOut, bElapsedSec) = try:
        execCmdExWithTimeout(effectiveBuildCmd, timeoutSec = effectiveTimeout, workingDir = strandDir, envOverrides = cacheEnv)
      except CatchableError as e:
        (e.msg, 1, false, 0.0)
      res["build_duration_ms"] = %(bElapsedSec * 1000.0)
      if bTimedOut or bCode != 0:
        let errDetail = if bTimedOut:
                          "Red Mirage Violation: Phase 1 build/compile command timed out (" & effectiveBuildCmd & "):\n" & bOut.strip()
                        else:
                          "Red Mirage Violation: Phase 1 build/compile failed (exit " & $bCode & ") for '" & effectiveBuildCmd & "'. Broken builds cannot pass --skeleton:\n" & bOut.strip()
        res["status"] = %"red_mirage"
        res["clean"] = %false
        res["skeleton_phase1"] = %"FAIL"
        res["key2_semantic"] = %"FAIL (Phase 1 build/compile error)"
        res["compiler_output"] = %errDetail
        res["red_mirage_error"] = %errDetail
        if strandTaskId.len > 0:
          recordGateFailure(strandTaskId, priorState, errDetail)
        return finishGate(res, ExitGateRedMirage)
      res["skeleton_phase1"] = %"PASS"
    else:
      res["skeleton_phase1"] = %"SKIPPED (no build command detected)"

    if skipTests or testCmd.len == 0:
      let errDetail = "Red Mirage Violation: --skeleton requires an executable test command to prove Red-Before-Green (UNIMPLEMENTED_CONTRACT)."
      res["status"] = %"red_mirage"
      res["clean"] = %false
      res["skeleton_phase2"] = %"FAIL"
      res["key2_semantic"] = %"FAIL (no test command for skeleton)"
      res["compiler_output"] = %errDetail
      res["red_mirage_error"] = %errDetail
      if strandTaskId.len > 0:
        recordGateFailure(strandTaskId, priorState, errDetail)
      return finishGate(res, ExitGateRedMirage)

    res["test_command"] = %testCmd
    var skelEnv = cacheEnv
    skelEnv.add(("NIMTEST_NO_COLOR", "1"))
    skelEnv.add(("NIMTEST_OUTPUT_LVL", "PRINT_ALL"))
    let (tOut, tCode, timedOut, elapsedSec) = try:
      execCmdExWithTimeout(
        testCmd,
        timeoutSec = effectiveTimeout,
        workingDir = strandDir,
        envOverrides = skelEnv,
        envUnset = @["NIMTEST_ABORT_ON_ERROR"]
      )
    except CatchableError as e:
      (e.msg, 1, false, 0.0)
    res["test_duration_ms"] = %(elapsedSec * 1000.0)

    if timedOut:
      let forensicEnvelope =
        "================================================================================\n" &
        "🚨 [GATE TIMEOUT] Semantic Test Suite Frozen\n" &
        "================================================================================\n" &
        "Command      : " & testCmd & "\n" &
        "Elapsed Time : " & formatFloat(elapsedSec, ffDecimal, 2) & "s (timeout threshold: " & formatFloat(effectiveTimeout, ffDecimal, 1) & "s)\n" &
        "--------------------------------------------------------------------------------\n" &
        "CAPTURED OUTPUT UP TO FREEZE POINT:\n" &
        (if tOut.strip().len > 0: tOut.strip() else: "(no output captured before freeze)") & "\n" &
        "--------------------------------------------------------------------------------\n" &
        "[GATE TIMEOUT] Semantic test suite frozen. Do NOT bypass or skip tests. Investigate deadlocks, port collisions, unhandled socket hangs, or infinite loops.\n" &
        "================================================================================"
      res["status"] = %"gate_timeout"
      res["clean"] = %false
      res["skeleton_phase2"] = %"TIMEOUT"
      res["key2_semantic"] = %"TIMEOUT"
      res["timeout_sec"] = %effectiveTimeout
      res["elapsed_sec"] = %elapsedSec
      res["compiler_output"] = %forensicEnvelope
      res["forensic_envelope"] = %forensicEnvelope
      if strandTaskId.len > 0:
        var extraObj = newJObject()
        extraObj["timed_out_command"] = %testCmd
        extraObj["timeout_elapsed_sec"] = %elapsedSec
        extraObj["verified_test_command"] = %""
        discard updateGateRedis(strandTaskId, "GATE_TIMEOUT", extraJson = $extraObj)
      return finishGate(res, EXIT_GATE_TIMEOUT)

    let skelEval = evaluateSkeletonTestOutput(tOut, tCode, effContractMarkers)
    testOutput = skelEval.cleanOut
    if not skelEval.ok:
      let errMsg = skelEval.err & (if skelEval.cleanOut.strip().len > 0: "\n--- Test Output ---\n" & skelEval.cleanOut.strip() else: "")
      res["status"] = %"red_mirage"
      res["clean"] = %false
      res["skeleton_phase2"] = %"FAIL"
      res["key2_semantic"] = %"FAIL (Red Mirage)"
      res["compiler_output"] = %errMsg
      res["red_mirage_error"] = %skelEval.err
      if strandTaskId.len > 0:
        recordGateFailure(strandTaskId, priorState, errMsg)
      return finishGate(res, ExitGateRedMirage)

    res["skeleton_phase2"] = %"PASS (RED_VERIFIED)"
    res["key2_semantic"] = %"PASS (skeleton: Phase 1 compile green + Phase 2 contract red)"

    # Automatically compute SHA-256 of sealed paths (if explicitly configured) OR added/modified skeleton files
    var sealedFileTargets: seq[string] = @[]
    var allRepoFiles: seq[string] = @[]
    let (lsOut, lsCode) = execCmdEx("git -C " & quoteShell(strandDir) & " ls-files -z")
    if lsCode == 0 and lsOut.len > 0:
      for tok in splitZOutput(lsOut):
        let np = normalizeRelPath(tok)
        if np.len > 0 and not isEphemeralMetadataPath(np):
          allRepoFiles.add(np)
    for p in changes.allPaths:
      if not isEphemeralMetadataPath(p) and p notin allRepoFiles:
        allRepoFiles.add(p)

    if effectiveSealedPaths.len > 0:
      for pat in effectiveSealedPaths:
        for candidate in allRepoFiles:
          if matchPathPattern(pat, candidate) and fileExists(strandDir / candidate) and candidate notin sealedFileTargets:
            sealedFileTargets.add(candidate)
      if sealedFileTargets.len == 0:
        let errMsg = "Red Mirage Violation: --seal / [contracts].sealed_paths [" & effectiveSealedPaths.join(", ") & "] matched zero existing files in strand."
        res["status"] = %"red_mirage"
        res["clean"] = %false
        res["skeleton_phase2"] = %"FAIL"
        res["key2_semantic"] = %"FAIL (No sealed contract files matched)"
        res["compiler_output"] = %errMsg
        res["red_mirage_error"] = %errMsg
        if strandTaskId.len > 0:
          recordGateFailure(strandTaskId, priorState, errMsg)
        return finishGate(res, ExitGateRedMirage)
    else:
      for entry in changes.committedEntries:
        if entry.status != 'D' and not isChangelogRelPath(entry.path) and not isEphemeralMetadataPath(entry.path):
          if entry.path notin sealedFileTargets:
            sealedFileTargets.add(entry.path)

    var hashesObj = newJObject()
    var finalSealedPaths = effectiveSealedPaths
    for sf in sealedFileTargets:
      let chk = validatePathContainment(strandDir, sf)
      if not chk.ok or chk.isSymlink:
        res["status"] = %"error"
        res["clean"] = %false
        res["error"] = %("Invalid sealed contract target '" & sf & "': " & (if chk.err.len > 0: chk.err else: "symlinks cannot be sealed"))
        return finishGate(res, ExitGateFailure)
      let fullSf = strandDir / sf
      if fileExists(fullSf):
        hashesObj[sf] = %sha256(readFile(fullSf))
        if sf notin finalSealedPaths:
          finalSealedPaths.add(sf)

    let sealRes = sealEpicRedis(projectName, effectiveEpic, $hashesObj, $(%finalSealedPaths), strandTaskId)
    if sealRes != nil and sealRes.kind == JObject and sealRes.hasKey("error"):
      res["status"] = %"error"
      res["clean"] = %false
      res["error"] = %("Failed to record epic contract seal in Redis: " & sealRes["error"].getStr())
      return finishGate(res, ExitGateFailure)
    res["epic"] = %effectiveEpic
    res["sealed_paths"] = %finalSealedPaths
    res["sealed_hashes"] = hashesObj
  elif not skipTests:
    if testCmd.len > 0:
      res["test_command"] = %testCmd
      let greenStates = ["GATE_PASSED", "READY_FOR_AUDIT", "SUBMITTED", "AUDIT_RATIFIED", "RATIFIED", "READY_FOR_WEAVE"]
      let priorIsGreen = (prevStatus in greenStates or priorState in greenStates) and
                         (manifest != nil and manifest.getOrDefault("last_gate_error").getStr("").len == 0)
      let canMemoize = (not forceRetest) and (manifest != nil) and priorIsGreen and
                       manifest.getOrDefault("merge_tree_sha").getStr("") == treeSha and
                       manifest.getOrDefault("gate_token").getStr("").len > 0 and
                       manifest.getOrDefault("verified_test_command").getStr("") == testCmd
      if canMemoize:
        key2Memoized = true
        res["key2_memoized"] = %true
        res["key2_semantic"] = %"PASS (memoized)"
        res["test_duration_ms"] = %0.0
        testOutput = "Key 2 memoized (merge_tree_sha=" & treeSha & ", test_command=" & testCmd & ")"
      else:
        res["key2_memoized"] = %false
        let (tOut, tCode, timedOut, elapsedSec) = try:
          execCmdExWithTimeout(testCmd, timeoutSec = effectiveTimeout, workingDir = strandDir, envOverrides = cacheEnv)
        except CatchableError as e:
          (e.msg, 1, false, 0.0)
        testOutput = tOut
        let testDurationMs = elapsedSec * 1000.0
        res["test_duration_ms"] = %testDurationMs

        if timedOut:
          let forensicEnvelope =
            "================================================================================\n" &
            "🚨 [GATE TIMEOUT] Semantic Test Suite Frozen\n" &
            "================================================================================\n" &
            "Command      : " & testCmd & "\n" &
            "Elapsed Time : " & formatFloat(elapsedSec, ffDecimal, 2) & "s (timeout threshold: " & formatFloat(effectiveTimeout, ffDecimal, 1) & "s)\n" &
            "--------------------------------------------------------------------------------\n" &
            "CAPTURED OUTPUT UP TO FREEZE POINT:\n" &
            (if tOut.strip().len > 0: tOut.strip() else: "(no output captured before freeze)") & "\n" &
            "--------------------------------------------------------------------------------\n" &
            "[GATE TIMEOUT] Semantic test suite frozen. Do NOT bypass or skip tests. Investigate deadlocks, port collisions, unhandled socket hangs, or infinite loops.\n" &
            "================================================================================"

          res["status"] = %"gate_timeout"
          res["clean"] = %false
          res["key2_semantic"] = %"TIMEOUT"
          res["timeout_sec"] = %effectiveTimeout
          res["elapsed_sec"] = %elapsedSec
          res["compiler_output"] = %forensicEnvelope
          res["forensic_envelope"] = %forensicEnvelope

          if strandTaskId.len > 0:
            var extraObj = newJObject()
            extraObj["timed_out_command"] = %testCmd
            extraObj["timeout_elapsed_sec"] = %elapsedSec
            extraObj["verified_test_command"] = %""
            discard updateGateRedis(strandTaskId, "GATE_TIMEOUT", extraJson = $extraObj)

          return finishGate(res, EXIT_GATE_TIMEOUT)

        if tCode != 0:
          res["status"] = %"semantic_failure"
          res["clean"] = %false
          res["key2_semantic"] = %"FAIL"
          res["compiler_output"] = %tOut.strip()

          if strandTaskId.len > 0:
            recordGateFailure(strandTaskId, priorState, res["compiler_output"].getStr())

          return finishGate(res, 2)
        else:
          res["key2_semantic"] = %"PASS"
    elif allowNoTests:
      res["key2_semantic"] = %"SKIPPED (no test runner detected; allowed via --allow-no-tests)"
      testOutput = "NO_TESTS_ALLOWED"
    else:
      res["status"] = %"semantic_failure"
      res["clean"] = %false
      res["key2_semantic"] = %"FAIL (no test runner detected)"
      res["compiler_output"] = %"Zero tests executed: no test runner detected in strand. To prevent Green Mirage, pass --allow-no-tests if this repository does not have tests."

      if strandTaskId.len > 0:
        recordGateFailure(strandTaskId, priorState, res["compiler_output"].getStr())

      return finishGate(res, 2)
  else:
    if allowNoTests:
      res["key2_semantic"] = %"SKIPPED (requested)"
      testOutput = "TESTS_SKIPPED"
    else:
      res["status"] = %"semantic_failure"
      res["clean"] = %false
      res["key2_semantic"] = %"FAIL (tests skipped without --allow-no-tests)"
      res["compiler_output"] = %"Zero tests executed: --skip-tests was provided without --allow-no-tests. Gate failed to prevent Green Mirage."
      if strandTaskId.len > 0:
        recordGateFailure(strandTaskId, priorState, res["compiler_output"].getStr())
      return finishGate(res, 2)

  # Both Keys and Two-Point Diff Passed!
  if isSkeleton:
    res["is_skeleton"] = %true
  if amendedSealedPaths.len > 0:
    res["contract_amended"] = %true
    res["amended_sealed_paths"] = %amendedSealedPaths

  let testOutputHash = if key2Memoized and manifest != nil and manifest.getOrDefault("test_output_hash").getStr("").len > 0:
                         manifest.getOrDefault("test_output_hash").getStr("")
                       else:
                         sha256(testOutput)
  let preserveRatifiedToken = (not key2Memoized) and manifest != nil and
                              (prevStatus in ["AUDIT_RATIFIED", "RATIFIED"] or priorState in ["AUDIT_RATIFIED", "RATIFIED"]) and
                              manifest.getOrDefault("merge_tree_sha").getStr("") == treeSha and
                              manifest.getOrDefault("gate_token").getStr("").len > 0
  let gateToken = if key2Memoized and manifest != nil and manifest.getOrDefault("gate_token").getStr("").len > 0:
                    manifest.getOrDefault("gate_token").getStr("")
                  elif preserveRatifiedToken:
                    manifest.getOrDefault("gate_token").getStr("")
                  else:
                    computeGateToken(treeSha, testOutputHash)

  res["status"] = %"green"
  res["clean"] = %true
  res["merge_tree_sha"] = %treeSha
  res["test_output_hash"] = %testOutputHash
  res["gate_token"] = %gateToken

  # Update strand state in Redis (Zero On-Disk JSON)
  let customTestUsed = (testCmdParam.len > 0)
  if strandTaskId.len > 0:
    var extraObj = newJObject()
    extraObj["gate_report_path"] = %(getVineReportDir(projectName, reportTaskId) / "gate-latest.md")
    if isSkeleton:
      extraObj["is_skeleton"] = %"true"
    if amendedSealedPaths.len > 0:
      extraObj["contract_amended"] = %"true"
      extraObj["amended_sealed_paths"] = %($(%amendedSealedPaths))
    elif not submit and manifest != nil and manifest.hasKey("contract_amended"):
      extraObj["contract_amended"] = %"false"
      extraObj["amended_sealed_paths"] = %"[]"
    if customTestUsed:
      extraObj["custom_test_used"] = %"true"
    if effectiveBuildCmd.len > 0:
      extraObj["build_command"] = %effectiveBuildCmd
    if registeredOwned.len == 0 and effectiveOwnedPaths.len > 0:
      extraObj["owned_paths"] = %($(%effectiveOwnedPaths))
    if effectiveSharedPaths.len > 0:
      extraObj["shared_paths"] = %($(%effectiveSharedPaths))
    if effectiveSealedPaths.len > 0:
      extraObj["sealed_paths"] = %($(%effectiveSealedPaths))
    if testCmdParam.len > 0:
      extraObj["test_command"] = %testCmdParam
    elif res.hasKey("test_command") and res["test_command"].getStr().len > 0:
      extraObj["test_command"] = res["test_command"]
    if (not isSkeleton) and (not skipTests) and testCmd.len > 0:
      extraObj["verified_test_command"] = %testCmd
    else:
      extraObj["verified_test_command"] = %""
    if traceRef.compactJson.len > 0:
      extraObj["trace_ref"] = %traceRef.compactJson
      extraObj["trace_ref_sha256"] = %traceRef.sha256Hex
      res["trace_ref"] = traceRef.node
      res["trace_ref_sha256"] = %traceRef.sha256Hex
    if submit:
      var effAuthor = resolveStrandAuthor(authorParam, strandDir, manifest)
      if effAuthor.len == 0:
        var errObj = newJObject()
        errObj["status"] = %"error"
        errObj["error"] = %"Error: Missing required --author <agent_id>. Usage: vine submit --author <your-agent-id> [--commit \"<msg>\"]"
        return finishGate(errObj, 1)
      let (vOk, vErr) = validateAgentId(effAuthor, allowRoleId)
      if not vOk:
        var errObj = newJObject()
        errObj["status"] = %"error"
        errObj["error"] = %vErr
        return finishGate(errObj, 1)
      let headCommit = resolveHeadCommit(strandDir)
      let resolvedRemote = resolveRemoteName(cfg, remoteParam)
      var pushedRemoteName = ""
      var pushedRemoteRef = ""
      var pushedRoundRef = ""
      var submitRound = 0
      let prevRoundNode = if manifest != nil: manifest.getOrDefault("submit_round") else: nil
      let prevRound = if prevRoundNode != nil and prevRoundNode.kind == JInt: prevRoundNode.getInt(0)
                      elif prevRoundNode != nil and prevRoundNode.kind == JString:
                        try: parseInt(prevRoundNode.getStr("0").strip()) except CatchableError: 0
                      else: 0
      let prevRemoteRef = if manifest != nil: manifest.getOrDefault("remote_ref").getStr("") else: ""
      let prevHead = if manifest != nil: manifest.getOrDefault("head_commit").getStr("") else: ""
      let prevToken = if manifest != nil: manifest.getOrDefault("gate_token").getStr("") else: ""
      let isIdempotentSameCommit = (prevStatus in ["SUBMITTED", "READY_FOR_AUDIT"] or priorState == "SUBMITTED") and
                                   prevHead.len > 0 and prevHead == headCommit and prevToken == gateToken
      submitRound = if isIdempotentSameCommit and prevRound > 0: prevRound else: prevRound + 1

      if (not localOnly) and hasGitRemote(strandDir, resolvedRemote):
        let expectedOldSha = if prevRemoteRef.len > 0: prevHead else: ""
        let pushRes = pushStrandRef(strandDir, resolvedRemote, strandTaskId, submitRound, expectedOldSha)
        if not pushRes.ok:
          recordGateFailure(strandTaskId, priorState, pushRes.err)
          var errObj = newJObject()
          errObj["status"] = %"remote_push_failed"
          errObj["task_id"] = %strandTaskId
          errObj["remote_name"] = %resolvedRemote
          errObj["error"] = %pushRes.err
          errObj["message"] = %pushRes.err
          return finishGate(errObj, 1)
        pushedRemoteName = resolvedRemote
        pushedRemoteRef = pushRes.latestRef
        pushedRoundRef = pushRes.roundRef

      if headCommit.len > 0:
        res["head_commit"] = %headCommit
      if pushedRemoteName.len > 0:
        res["remote_name"] = %pushedRemoteName
        res["remote_ref"] = %pushedRemoteRef
        res["remote_round_ref"] = %pushedRoundRef
        res["submit_round"] = %submitRound

      let repRes = writeGateMarkdownReportWithStatus(
        projectName,
        reportTaskId,
        res,
        testOutput,
        headCommit = headCommit,
        mergeTreeSha = treeSha,
        localOnly = localOnly
      )
      if not repRes.ok:
        recordGateFailure(strandTaskId, priorState, repRes.err)
        var errObj = newJObject()
        errObj["status"] = %"remote_report_write_failed"
        errObj["task_id"] = %strandTaskId
        errObj["error"] = %repRes.err
        errObj["message"] = %repRes.err
        return (errObj, 1)
      gateReportWritten = true
      gateReportPathCached = repRes.reportPath
      if repRes.reportPath.len > 0:
        extraObj["gate_report_path"] = %repRes.reportPath
        res["gate_report_path"] = %repRes.reportPath

      let subResp = submitStrandRedis(
        strandTaskId,
        gateToken,
        effAuthor,
        effAuthor,
        treeSha,
        headCommit = headCommit,
        isSkeleton = isSkeleton,
        customTestUsed = customTestUsed,
        buildCommand = effectiveBuildCmd,
        remoteName = pushedRemoteName,
        remoteRef = pushedRemoteRef,
        remoteRoundRef = pushedRoundRef,
        submitRound = submitRound
      )
      if subResp != nil and subResp.kind == JObject and subResp.hasKey("error"):
        recordGateFailure(strandTaskId, priorState, subResp["error"].getStr())
        var errObj = newJObject()
        errObj["status"] = %"error"
        errObj["error"] = subResp["error"]
        return finishGate(errObj, 1)
      if extraObj.len > 0:
        discard updateGateRedis(strandTaskId, "SUBMITTED", gateToken, treeSha, testOutputHash, extraJson = $extraObj)
      res["status"] = %"ready_for_audit"
      res["author"] = %effAuthor
    elif prevStatus in ["AUDIT_RATIFIED", "RATIFIED"] or priorState in ["AUDIT_RATIFIED", "RATIFIED"]:
      discard updateGateRedis(strandTaskId, "RATIFIED", gateToken, treeSha, testOutputHash, extraJson = if extraObj.len > 0: $extraObj else: "")
    elif prevStatus in ["READY_FOR_AUDIT", "SUBMITTED"] or priorState in ["SUBMITTED", "READY_FOR_AUDIT"]:
      discard updateGateRedis(strandTaskId, "SUBMITTED", gateToken, treeSha, testOutputHash, extraJson = if extraObj.len > 0: $extraObj else: "")
    else:
      discard updateGateRedis(strandTaskId, "GATE_PASSED", gateToken, treeSha, testOutputHash, extraJson = if extraObj.len > 0: $extraObj else: "")
  elif submit:
    var effAuthor = resolveStrandAuthor(authorParam, strandDir, manifest)
    if effAuthor.len == 0:
      var errObj = newJObject()
      errObj["status"] = %"error"
      errObj["error"] = %"Error: Missing required --author <agent_id>. Usage: vine submit --author <your-agent-id> [--commit \"<msg>\"]"
      return finishGate(errObj, 1)
    let (vOk, vErr) = validateAgentId(effAuthor, allowRoleId)
    if not vOk:
      var errObj = newJObject()
      errObj["status"] = %"error"
      errObj["error"] = %vErr
      return finishGate(errObj, 1)
    res["status"] = %"ready_for_audit"
    res["author"] = %effAuthor
    if traceRef.node != nil:
      res["trace_ref"] = traceRef.node
      res["trace_ref_sha256"] = %traceRef.sha256Hex

  return finishGate(res, 0)

proc getMergeTreeSha*(strandDir: string, baseRef: string, branch: string = "HEAD"): string =
  let cmd = "git -C " & quoteShell(strandDir) & " merge-tree --write-tree " & quoteShell(baseRef) & " " & quoteShell(branch)
  let (mtOut, mtCode) = execCmdEx(cmd)
  if mtCode == 0 and mtOut.strip().len > 0:
    return mtOut.strip().splitLines()[0]
  return ""

proc gitAutoCommitIfDirty*(dir: string, msg: string): tuple[committed: bool, sha: string, error: string] =
  let (statusOut, statusCode, _, _) = execCmdExWithTimeout("git status --porcelain", 15.0, workingDir = dir)
  if statusCode == 0 and statusOut.strip().len > 0:
    let (addOut, addCode, _, _) = execCmdExWithTimeout("git add -A", 30.0, workingDir = dir)
    if addCode != 0:
      return (false, "", addOut)
    let (cOut, cCode, _, _) = execCmdExWithTimeout("git commit -m " & quoteShell(msg), 30.0, workingDir = dir)
    if cCode != 0:
      return (false, "", cOut)
    let (revOut, revCode, _, _) = execCmdExWithTimeout("git rev-parse --short HEAD", 15.0, workingDir = dir)
    if revCode != 0:
      return (false, "", revOut)
    return (true, revOut.strip(), "")
  return (false, "", "")

proc doStrandSubmit*(
  strandDirParam: string = "",
  authorParam: string = "",
  testCmdParam: string = "",
  allowNoTests: bool = false,
  allowTestOnly: bool = false,
  allowNoChangelog: bool = false,
  timeoutSec: float = 0.0,
  allowDefeatDevices: bool = false,
  noNotify: bool = false,
  commitMsg: string = "",
  listen: bool = false,
  isSkeleton: bool = false,
  allowRoleId: bool = false,
  baseRefParam: string = "",
  ownPathsParam: seq[string] = @[],
  sealPathsParam: seq[string] = @[],
  buildCmdParam: string = "",
  traceRefParam: string = "",
  forceRetest: bool = false,
  amendContract: bool = false,
  sharedPathsParam: seq[string] = @[],
  localOnly: bool = false,
  remoteParam: string = ""
): tuple[output: JsonNode, exitCode: int] =
  if isSkeleton and amendContract:
    var errObj = newJObject()
    errObj["status"] = %"error"
    errObj["error"] = %"Error: --amend-contract and --skeleton are mutually exclusive."
    return (errObj, 2)
  let traceRef = resolveTraceRef(traceRefParam)
  if not traceRef.ok:
    var errObj = newJObject()
    errObj["status"] = %"error"
    errObj["error"] = %traceRef.err
    return (errObj, 1)
  var strandDir = if strandDirParam.len > 0: strandDirParam.normalizedPath else: getCurrentDir()
  var manifest = findStrandManifest(if strandDirParam.len > 0: strandDirParam else: strandDir)
  if manifest != nil:
    let mPath = manifest.getOrDefault("strand_path").getStr("")
    if isRemoteStrand(manifest, mPath):
      return (remoteStrandError(manifest), 1)
    if mPath.len > 0 and dirExists(mPath):
      strandDir = mPath.normalizedPath

  if manifest == nil:
    let (bOut, bCode) = execCmdEx("git -C " & quoteShell(strandDir) & " rev-parse --abbrev-ref HEAD")
    let curBranch = if bCode == 0: bOut.strip() else: ""
    let (cfgOut, cfgCode) = execCmdEx("git -C " & quoteShell(strandDir) & " config vine.taskId")
    let vineTaskId = if cfgCode == 0: cfgOut.strip() else: ""

    if (curBranch in ["main", "master"] or curBranch.len == 0) and vineTaskId.len == 0:
      var errObj = newJObject()
      errObj["status"] = %"error"
      errObj["error"] = %formatActiveStrandsHelp("submit", strandDir)
      return (errObj, 1)

  # Optional auto-commit if working directory is dirty before running gate validation
  var autoCommitted = false
  var autoCommitSha = ""
  if commitMsg.len > 0:
    let (committed, sha, err) = gitAutoCommitIfDirty(strandDir, commitMsg)
    if err.len > 0:
      var errRes = newJObject()
      errRes["status"] = %"error"
      errRes["error"] = %("Failed to auto-commit changes: " & err)
      return (errRes, ExitGateFailure)
    if committed:
      autoCommitted = true
      autoCommitSha = sha

  let effectiveBase = if baseRefParam.len > 0: baseRefParam
                      elif manifest != nil and manifest.hasKey("parent_branch") and manifest["parent_branch"].getStr().len > 0: manifest["parent_branch"].getStr()
                      elif manifest != nil and manifest.hasKey("base_branch") and manifest["base_branch"].getStr().len > 0: manifest["base_branch"].getStr()
                      else:
                        let (pbOut, pbCode) = execCmdEx("git -C " & quoteShell(strandDir) & " config vine.parentBranch")
                        if pbCode == 0 and pbOut.strip().len > 0: pbOut.strip() else: "main"
  let effectiveBranch = if manifest != nil and manifest.hasKey("branch"): manifest["branch"].getStr() else: "HEAD"

  var effAuthor = resolveStrandAuthor(authorParam, strandDir, manifest)
  if effAuthor.len == 0:
    var errObj = newJObject()
    errObj["status"] = %"error"
    errObj["error"] = %"Error: Missing required --author <agent_id>. Usage: vine submit --author <your-agent-id> [--commit \"<msg>\"]"
    return (errObj, 1)
  let (vOk, vErr) = validateAgentId(effAuthor, allowRoleId)
  if not vOk:
    var errObj = newJObject()
    errObj["status"] = %"error"
    errObj["error"] = %vErr
    return (errObj, 1)

  let (gateRes, gateCode) = doBraidGate(
    branchParam = effectiveBranch,
    baseRefParam = effectiveBase,
    strandDirParam = strandDir,
    skipTests = false,
    testCmdParam = testCmdParam,
    allowNoTests = allowNoTests,
    allowTestOnly = allowTestOnly,
    timeoutSecParam = timeoutSec,
    allowNoChangelog = allowNoChangelog,
    submit = true,
    authorParam = effAuthor,
    allowDefeatDevices = allowDefeatDevices,
    isSkeleton = isSkeleton,
    allowRoleId = allowRoleId,
    ownPathsParam = ownPathsParam,
    sealPathsParam = sealPathsParam,
    buildCmdParam = buildCmdParam,
    traceRefParam = traceRefParam,
    forceRetest = forceRetest,
    amendContract = amendContract,
    sharedPathsParam = sharedPathsParam,
    localOnly = localOnly,
    remoteParam = remoteParam
  )

  if gateCode != 0:
    return (gateRes, gateCode)

  if manifest != nil and (manifest.hasKey("id") or manifest.hasKey("task_id")):
    let tid = manifest.getOrDefault("id").getStr(manifest.getOrDefault("task_id").getStr(""))
    let updated = getStrandRedis(tid)
    if updated != nil and updated.kind == JObject:
      manifest = updated
  if manifest != nil and manifest.kind == JObject:
    if manifest.hasKey("defect_codes"): manifest.delete("defect_codes")
    if traceRef.node != nil:
      manifest["trace_ref"] = %traceRef.compactJson
      manifest["trace_ref_sha256"] = %traceRef.sha256Hex
    else:
      if manifest.hasKey("trace_ref"): manifest.delete("trace_ref")
      if manifest.hasKey("trace_ref_sha256"): manifest.delete("trace_ref_sha256")
    if gateRes.getOrDefault("contract_amended").getBool(false):
      manifest["contract_amended"] = %"true"
      if gateRes.hasKey("amended_sealed_paths"):
        manifest["amended_sealed_paths"] = %($gateRes["amended_sealed_paths"])
    else:
      if manifest.hasKey("contract_amended"): manifest.delete("contract_amended")
      if manifest.hasKey("amended_sealed_paths"): manifest.delete("amended_sealed_paths")

  let effProject = resolveProjectName(strandDir, manifest)

  var res = newJObject()
  res["status"] = %"ready_for_audit"
  res["task_id"] = if manifest != nil and manifest.hasKey("task_id"): manifest["task_id"] else: %strandDir.splitPath.tail
  res["author"] = %effAuthor
  res["project"] = %effProject
  res["strand_path"] = %strandDir
  res["merge_tree_sha"] = gateRes.getOrDefault("merge_tree_sha")
  if gateRes.hasKey("head_commit"): res["head_commit"] = gateRes["head_commit"]
  if gateRes.hasKey("remote_name"): res["remote_name"] = gateRes["remote_name"]
  if gateRes.hasKey("remote_ref"): res["remote_ref"] = gateRes["remote_ref"]
  if gateRes.hasKey("remote_round_ref"): res["remote_round_ref"] = gateRes["remote_round_ref"]
  if gateRes.hasKey("submit_round"): res["submit_round"] = gateRes["submit_round"]
  res["gate_token"] = gateRes.getOrDefault("gate_token")
  if isSkeleton or (manifest != nil and manifest.getOrDefault("is_skeleton").getBool(false)):
    res["is_skeleton"] = %true
  if gateRes.hasKey("sealed_paths"):
    res["sealed_paths"] = gateRes["sealed_paths"]
  if gateRes.hasKey("sealed_hashes"):
    res["sealed_hashes"] = gateRes["sealed_hashes"]
  if gateRes.hasKey("owned_paths"):
    res["owned_paths"] = gateRes["owned_paths"]
  if gateRes.hasKey("shared_paths"):
    res["shared_paths"] = gateRes["shared_paths"]
  if gateRes.hasKey("shared_overlap_files"):
    res["shared_overlap_files"] = gateRes["shared_overlap_files"]
  if gateRes.getOrDefault("contract_amended").getBool(false):
    res["contract_amended"] = %true
    if gateRes.hasKey("amended_sealed_paths"):
      res["amended_sealed_paths"] = gateRes["amended_sealed_paths"]
  res["message"] = %"Strand passed Keys 1 & 2 and is submitted for independent Key 3 Adversarial Audit."
  if autoCommitted:
    res["auto_committed"] = %true
    if autoCommitSha.len > 0:
      res["commit"] = %autoCommitSha
  if gateRes.hasKey("gate_report_path"):
    res["gate_report_path"] = gateRes["gate_report_path"]
  if gateRes.hasKey("key2_memoized"):
    res["key2_memoized"] = gateRes["key2_memoized"]
  if traceRef.node != nil:
    res["trace_ref"] = traceRef.node
    res["trace_ref_sha256"] = %traceRef.sha256Hex

  let notifyRes = notifyStrandEvent(manifest, "STRAND_SUBMITTED", res, noNotify)
  if notifyRes != nil:
    res["notification"] = notifyRes

  if listen:
    let lCode = runRhizoListen(effAuthor, effProject)
    res["listen_exit_code"] = %lCode
    return (res, lCode)

  return (res, 0)

proc extractLockfileVersion(evalDir, gitRef, relPath: string): string =
  if gitRef.len == 0 or relPath.len == 0:
    return ""
  let (showOut, showCode) = execCmdEx("git -C " & quoteShell(evalDir) & " show " & quoteShell(gitRef & ":" & relPath))
  if showCode != 0 or showOut.strip().len == 0:
    return ""
  try:
    let node = parseJson(showOut)
    if node.kind == JObject:
      if node.hasKey("version") and node["version"].kind == JString:
        let v = node["version"].getStr("").strip()
        if v.len > 0:
          return v
      if node.hasKey("packages") and node["packages"].kind == JObject:
        let pkgs = node["packages"]
        if pkgs.hasKey("") and pkgs[""].kind == JObject:
          let rootPkg = pkgs[""]
          if rootPkg.hasKey("version") and rootPkg["version"].kind == JString:
            return rootPkg["version"].getStr("").strip()
  except CatchableError:
    discard
  return ""

proc collectOmittedLockfiles(evalDir, baseRef, headRef, diffRange: string): tuple[entries: JsonNode, summaryNote: string] =
  var entries = newJArray()
  var noteParts: seq[string] = @[]
  let (numOut, numCode) = execCmdEx(
    "git -C " & quoteShell(evalDir) & " diff --numstat --no-renames " & quoteShell(diffRange) & " -- '*.lock' '*-lock.json'"
  )
  if numCode != 0 or numOut.strip().len == 0:
    return (entries, "")
  for line in numOut.splitLines():
    let trimmed = line.strip()
    if trimmed.len == 0: continue
    let parts = line.split('\t')
    if parts.len < 3: continue
    let rawAdds = parts[0].strip()
    let rawDels = parts[1].strip()
    let isBinary = (rawAdds == "-" or rawDels == "-")
    let path = parts[2..^1].join("\t").strip()
    if path.len == 0: continue
    var item = newJObject()
    item["path"] = %path
    var desc = ""
    if isBinary:
      item["binary"] = %true
      desc = path & " (binary)"
    else:
      let adds = try: parseInt(rawAdds) except CatchableError: 0
      let dels = try: parseInt(rawDels) except CatchableError: 0
      item["additions"] = %adds
      item["deletions"] = %dels
      desc = path & " (+" & $adds & "/-" & $dels & ")"
      if path.toLowerAscii.endsWith("-lock.json"):
        let vFrom = extractLockfileVersion(evalDir, baseRef, path)
        let vTo = extractLockfileVersion(evalDir, headRef, path)
        if vFrom != vTo and (vFrom.len > 0 or vTo.len > 0):
          item["version_from"] = %vFrom
          item["version_to"] = %vTo
          desc = path & " (" & (if vFrom.len > 0: vFrom else: "?") & " -> " & (if vTo.len > 0: vTo else: "?") & ", +" & $adds & "/-" & $dels & ")"
    entries.add(item)
    noteParts.add(desc)
  let summaryNote = if noteParts.len > 0: "[Omitted lockfile hunks: " & noteParts.join("; ") & "]" else: ""
  return (entries, summaryNote)

proc doStrandAuditInspect*(
  strandDirParam: string = "",
  taskIdParam: string = "",
  baseRefParam: string = "",
  sinceLastReject: bool = false,
  remoteParam: string = ""
): tuple[output: JsonNode, exitCode: int] =
  var strandDir = if strandDirParam.len > 0: strandDirParam.normalizedPath else: getCurrentDir()
  var manifest = findStrandManifest(if taskIdParam.len > 0: taskIdParam elif strandDirParam.len > 0: strandDirParam else: strandDir)
  if manifest == nil:
    manifest = findStrandManifest(strandDir)
  if manifest == nil and taskIdParam.len > 0:
    manifest = findStrandManifest(taskIdParam)

  if manifest == nil:
    let (bOut, bCode) = execCmdEx("git -C " & quoteShell(strandDir) & " rev-parse --abbrev-ref HEAD")
    let curBranch = if bCode == 0: bOut.strip() else: ""
    let (cfgOut, cfgCode) = execCmdEx("git -C " & quoteShell(strandDir) & " config vine.taskId")
    let vineTaskId = if cfgCode == 0: cfgOut.strip() else: ""
    if (curBranch in ["main", "master"] or curBranch.len == 0) and vineTaskId.len == 0:
      var errObj = newJObject()
      errObj["status"] = %"error"
      errObj["error"] = %formatActiveStrandsHelp("audit inspect", strandDir)
      return (errObj, 1)

    var errObj = newJObject()
    errObj["status"] = %"error"
    errObj["error"] = %"Strand manifest not found. Run from inside a strand directory or pass <task_id>."
    return (errObj, 1)

  let tid = manifest.getOrDefault("task_id").getStr(manifest.getOrDefault("id").getStr(taskIdParam))
  let mPath = manifest.getOrDefault("strand_path").getStr("")
  var isRemoteInspect = false
  var evalDir = strandDir
  var targetRef = "HEAD"
  var fetchedRef = ""
  var fetchedHeadSha = ""
  var lastRejectedCommit = manifest.getOrDefault("last_rejected_commit").getStr("")
  var lastRejectedRef = manifest.getOrDefault("last_rejected_ref").getStr("")
  var lastRejectionReason = manifest.getOrDefault("last_rejection_reason").getStr(
    manifest.getOrDefault("rejection_reason").getStr("")
  )

  if isRemoteStrand(manifest, mPath):
    isRemoteInspect = true
    let remoteRef = manifest.getOrDefault("remote_ref").getStr("").strip()
    let expectedHead = manifest.getOrDefault("head_commit").getStr("").strip()
    if remoteRef.len == 0 or expectedHead.len == 0:
      let msg = "remote_ref_missing: Remote strand '" & tid & "' lacks remote_ref or head_commit in Redis. Re-submit from owning host with a configured Git remote."
      return (%*{"status": "remote_ref_missing", "task_id": tid, "error": msg, "message": msg}, 1)
    let localRepo = resolveLocalCanonicalRepoForStrand(manifest, strandDirParam)
    if localRepo.len == 0:
      let rid = manifest.getOrDefault("repo_id").getStr("")
      let msg = "repo_not_found: No local canonical repository matching repo_id '" & rid & "' found for remote strand '" & tid & "'."
      return (%*{"status": "repo_not_found", "task_id": tid, "repo_id": rid, "error": msg, "message": msg}, 1)
    let remoteCfg = loadVineConfig(startDir = localRepo)
    let remoteName = resolveRemoteName(remoteCfg, remoteParam)
    let fetchRes = fetchStrandRef(
      localRepo,
      remoteName,
      tid,
      expectedHead,
      lastRejectedSha = lastRejectedCommit,
      lastRejectedRef = lastRejectedRef,
      remoteRefOverride = remoteRef
    )
    if not fetchRes.ok:
      return (%*{
        "status": fetchRes.status,
        "task_id": tid,
        "remote_name": remoteName,
        "remote_ref": remoteRef,
        "expected_head_commit": expectedHead,
        "error": fetchRes.err,
        "message": fetchRes.err
      }, 1)
    evalDir = localRepo
    strandDir = localRepo
    targetRef = fetchRes.localRef
    fetchedRef = fetchRes.localRef
    fetchedHeadSha = fetchRes.fetchedSha
  elif mPath.len > 0 and dirExists(mPath):
    strandDir = mPath.normalizedPath
    evalDir = strandDir

  let parentBranch = if baseRefParam.len > 0: baseRefParam
                     elif manifest.hasKey("parent_branch") and manifest["parent_branch"].getStr().len > 0: manifest["parent_branch"].getStr()
                     elif manifest.hasKey("base_branch") and manifest["base_branch"].getStr().len > 0: manifest["base_branch"].getStr()
                     else:
                       let (pbOut, pbCode) = execCmdEx("git -C " & quoteShell(evalDir) & " config vine.parentBranch")
                       if pbCode == 0 and pbOut.strip().len > 0: pbOut.strip() else: "main"
  if isRemoteInspect:
    let (_, pbVerify) = execCmdEx("git -C " & quoteShell(evalDir) & " rev-parse --verify --quiet " & quoteShell(parentBranch))
    if pbVerify != 0:
      let remoteName = resolveRemoteName(loadVineConfig(startDir = evalDir), remoteParam)
      if hasGitRemote(evalDir, remoteName):
        discard execCmdEx("git -C " & quoteShell(evalDir) & " fetch --no-tags " & quoteShell(remoteName) & " " & quoteShell("refs/heads/" & parentBranch & ":refs/heads/" & parentBranch))

  let diffBase = parentBranch
  let (_, pbExistsCode) = execCmdEx("git -C " & quoteShell(evalDir) & " rev-parse --verify --quiet " & quoteShell(parentBranch))
  if pbExistsCode == 0 and parentBranch.len > 0 and parentBranch != "HEAD":
    let commitsBehind = countCommitsBehind(evalDir, parentBranch, branch = targetRef)
    if commitsBehind > 0:
      let msg = "Base branch '" & parentBranch & "' has diverged (" & $commitsBehind & " commit(s) behind '" & targetRef & "'). Fast-forward weave is impossible until synced."
      return (%*{
        "status": "base_diverged",
        "task_id": tid,
        "base_branch": parentBranch,
        "commits_behind": commitsBehind,
        "error": msg,
        "message": msg,
        "remediation": "Run 'vine sync' in the strand, resolve any conflicts, re-run 'vine submit', and obtain a fresh Key 3 audit."
      }, ExitGateBaseDiverged)

  let mergeTreeSha = getMergeTreeSha(evalDir, parentBranch, targetRef)
  let recordedTreeSha = manifest.getOrDefault("merge_tree_sha").getStr("")
  if isRemoteInspect and recordedTreeSha.len > 0 and mergeTreeSha.len > 0 and mergeTreeSha.toLowerAscii != recordedTreeSha.toLowerAscii:
    let msg = "remote_tree_mismatch: Recomputed merge_tree_sha (" & mergeTreeSha & ") differs from Redis merge_tree_sha (" & recordedTreeSha & ") for remote strand '" & tid & "'."
    return (%*{"status": "remote_tree_mismatch", "task_id": tid, "merge_tree_sha": mergeTreeSha, "recorded_merge_tree_sha": recordedTreeSha, "error": msg, "message": msg}, 1)
  let effectiveTreeSha = if mergeTreeSha.len > 0: mergeTreeSha else: recordedTreeSha

  let diffCmd =
    "git -C " & quoteShell(evalDir) & " diff " & quoteShell(diffBase & "..." & targetRef) & " -- . " &
    quoteShell(":(exclude)*.lock") & " " & quoteShell(":(exclude)*-lock.json") & " " &
    quoteShell(":(exclude)*.log") & " " & quoteShell(":(exclude).rhizo/*") & " " & quoteShell(":(exclude).garden/*")
  let (diffOut, _) = try: execCmdEx(diffCmd) except CatchableError as e: (e.msg, 1)

  # Stamp inspected_tree_sha and inspected_at in Redis
  if tid.len > 0 and effectiveTreeSha.len > 0:
    let inspRes = inspectStrandRedis(tid, effectiveTreeSha)
    if inspRes != nil and inspRes.kind == JObject and not inspRes.hasKey("error"):
      if lastRejectedCommit.len == 0:
        lastRejectedCommit = inspRes.getOrDefault("last_rejected_commit").getStr("")
      if lastRejectionReason.len == 0:
        lastRejectionReason = inspRes.getOrDefault("last_rejection_reason").getStr("")

  let ownedPaths = parseJsonStringList(manifest, "owned_paths")
  let sharedPaths = parseJsonStringList(manifest, "shared_paths")
  var sealedPaths = parseJsonStringList(manifest, "sealed_paths")
  let projName = resolveProjectName(evalDir, manifest)
  let epicSeal = getEpicSealRedis(projName, parentBranch)
  if epicSeal != nil and epicSeal.kind == JObject and epicSeal.getOrDefault("status").getStr("") == "OK":
    for sp in parseJsonStringList(epicSeal, "sealed_paths"):
      if sp notin sealedPaths:
        sealedPaths.add(sp)
    if epicSeal.hasKey("sealed_hashes") and epicSeal["sealed_hashes"].kind == JObject:
      for k, _ in epicSeal["sealed_hashes"]:
        if k notin sealedPaths:
          sealedPaths.add(k)

  var res = newJObject()
  res["status"] = %"OK"
  res["task_id"] = %tid
  res["strand_path"] = %strandDir
  if isRemoteInspect:
    res["remote"] = %true
    res["fetched_ref"] = %fetchedRef
    res["head_commit"] = %fetchedHeadSha
    res["remote_ref"] = manifest.getOrDefault("remote_ref")
  res["inspected_tree_sha"] = %effectiveTreeSha
  res["base_ref"] = %diffBase
  res["parent_branch"] = %parentBranch
  let forensics = computeMergeForensics(evalDir, manifest, diffBase, projName, headRef = targetRef)
  res["orig_base_commit"] = forensics["orig_base_commit"]
  res["upstream_commits_since_fork"] = forensics["upstream_commits_since_fork"]
  res["shared_overlap_files"] = forensics["shared_overlap_files"]
  res["merge_commits"] = forensics["merge_commits"]
  res["owned_paths"] = %ownedPaths
  if sharedPaths.len > 0:
    res["shared_paths"] = %sharedPaths
  res["sealed_paths"] = %sealedPaths
  let contractAmended = manifest.hasKey("contract_amended") and (
    (manifest["contract_amended"].kind == JBool and manifest["contract_amended"].getBool()) or
    (manifest["contract_amended"].kind == JString and manifest["contract_amended"].getStr("").toLowerAscii == "true")
  )
  let amendedSealedPaths = parseJsonStringList(manifest, "amended_sealed_paths")
  if contractAmended and amendedSealedPaths.len > 0:
    res["contract_amended"] = %true
    res["amended_sealed_paths"] = %amendedSealedPaths
    res["contract_amendment_warning"] = %(
      "[CONTRACT AMENDMENT] Sealed contract file(s) intentionally amended via --amend-contract: " &
      amendedSealedPaths.join(", ") &
      ". Auditor MUST verify each amendment is intentional and does not weaken contract assertions."
    )
  if manifest.hasKey("is_skeleton"):
    let isSk = manifest["is_skeleton"]
    res["is_skeleton"] = %(isSk.kind == JBool and isSk.getBool or isSk.kind == JString and isSk.getStr == "true")
  if manifest.hasKey("build_command") and manifest["build_command"].getStr("").len > 0:
    res["build_command"] = manifest["build_command"]
  if manifest.hasKey("custom_test_used"):
    let ctu = manifest["custom_test_used"]
    res["custom_test_used"] = %(ctu.kind == JBool and ctu.getBool or ctu.kind == JString and ctu.getStr == "true")
  res["pillars_count"] = %6
  res["audit_rubric"] = %Key3AuditRubric
  res["last_rejected_commit"] = %lastRejectedCommit
  res["last_rejection_reason"] = %lastRejectionReason
  let inspectTrace = extractTraceRefFromNode(manifest)
  if inspectTrace.traceNode != nil:
    res["trace_ref"] = inspectTrace.traceNode
  if inspectTrace.sha256Hex.len > 0:
    res["trace_ref_sha256"] = %inspectTrace.sha256Hex
  let inspectProofMd = formatTraceRefMarkdown(inspectTrace.traceNode, inspectTrace.sha256Hex)
  if inspectProofMd.len > 0:
    res["attached_execution_proof"] = %inspectProofMd
  var effectiveDiff = diffOut
  var lockBaseRef = diffBase
  var lockDiffRange = diffBase & "..." & targetRef
  if sinceLastReject:
    res["since_last_reject"] = %true
    if lastRejectedCommit.len > 0:
      let deltaCmd =
        "git -C " & quoteShell(evalDir) & " diff " & quoteShell(lastRejectedCommit & ".." & targetRef) & " -- . " &
        quoteShell(":(exclude)*.lock") & " " & quoteShell(":(exclude)*-lock.json") & " " &
        quoteShell(":(exclude)*.log") & " " & quoteShell(":(exclude).rhizo/*") & " " & quoteShell(":(exclude).garden/*")
      let (deltaOut, deltaCode) = try: execCmdEx(deltaCmd) except CatchableError as e: (e.msg, 1)
      if deltaCode == 0:
        res["delta_diff"] = %deltaOut
        effectiveDiff = deltaOut
        lockBaseRef = lastRejectedCommit
        lockDiffRange = lastRejectedCommit & ".." & targetRef
      else:
        res["delta_note"] = %("Unable to compute delta diff from last_rejected_commit (" & lastRejectedCommit & "): " & deltaOut.strip())
    else:
      res["delta_note"] = %"No prior rejection commit recorded for this strand; showing full diff against base."
  let omittedLockfiles = collectOmittedLockfiles(evalDir, lockBaseRef, targetRef, lockDiffRange)
  if omittedLockfiles.entries.len > 0:
    res["omitted_lockfiles"] = omittedLockfiles.entries
    if effectiveDiff.len > 0 and not effectiveDiff.endsWith("\n"):
      effectiveDiff.add("\n")
    effectiveDiff.add(omittedLockfiles.summaryNote & "\n")
  res["diff"] = %effectiveDiff
  return (res, 0)

proc formatAuditEpochOrStr(node: JsonNode, key: string): string =
  if node == nil or not node.hasKey(key): return ""
  let n = node[key]
  var raw = ""
  if n.kind == JInt:
    raw = $n.getInt()
  elif n.kind == JString:
    raw = n.getStr()
  if raw.len > 0:
    try:
      let epoch = parseInt(raw)
      return fromUnix(epoch).utc().format("yyyy-MM-dd HH:mm:ss 'UTC'")
    except CatchableError:
      return raw
  return ""

proc doStrandAudit*(
  action: string,
  strandDirParam: string = "",
  auditorParam: string = "",
  reasonParam: string = "",
  findingsFileParam: string = "",
  notesParam: string = "",
  evidenceParam: string = "",
  noNotify: bool = false,
  ticketParam: string = "",
  forceParam: bool = false,
  weaveParam: bool = false,
  listenParam: bool = false,
  allowRoleId: bool = false,
  baseRefParam: string = "",
  sinceLastReject: bool = false,
  defectsParam: seq[string] = @[],
  remoteParam: string = ""
): tuple[output: JsonNode, exitCode: int] =
  let normAction = action.toLowerAscii

  # Fail-Fast Auditor Identity Resolution & Role-As-ID Validation
  var auditor = ""
  if normAction in ["approve", "ratify", "reject"]:
    auditor = resolveStrandAuditor(auditorParam)
    if auditor.len == 0:
      var errObj = newJObject()
      errObj["status"] = %"error"
      errObj["error"] = %("Error: Missing required --auditor <auditor-agent-id>. Usage: vine audit " & normAction & " <task_id> --auditor <auditor-id>" & (if normAction == "reject": " --ticket <hex> --reason \"...\"" else: " --ticket <hex> --evidence \"...\""))
      return (errObj, 1)
    let (vOk, vErr) = validateAgentId(auditor, allowRoleId)
    if not vOk:
      var errObj = newJObject()
      errObj["status"] = %"error"
      errObj["error"] = %vErr
      return (errObj, 1)

  var strandDir = if strandDirParam.len > 0: strandDirParam.normalizedPath else: getCurrentDir()
  var manifest = findStrandManifest(if strandDirParam.len > 0: strandDirParam else: strandDir)
  if manifest != nil:
    let mPath = manifest.getOrDefault("strand_path").getStr("")
    if not isRemoteStrand(manifest, mPath) and mPath.len > 0 and dirExists(mPath):
      strandDir = mPath.normalizedPath

  if manifest == nil:
    var errObj = newJObject()
    errObj["status"] = %"error"
    errObj["error"] = %("No strand found for: " & (if strandDirParam.len > 0: strandDirParam else: strandDir))
    return (errObj, 1)

  let tid = manifest.getOrDefault("id").getStr(manifest.getOrDefault("task_id").getStr(""))
  if tid.len > 0:
    let updated = getStrandRedis(tid)
    if updated != nil and updated.kind == JObject:
      manifest = updated

  case normAction
  of "inspect":
    return doStrandAuditInspect(strandDirParam, tid, baseRefParam, sinceLastReject, remoteParam = remoteParam)

  of "status":
    var res = newJObject()
    for key in ["task_id", "status", "lifecycle_state", "author", "auditor", "audit_token", "submitted_at", "audited_at", "rejected_at", "rejection_reason", "findings", "notes"]:
      if manifest.hasKey(key):
        res[key] = manifest[key]
      else:
        res[key] = %""
    return (res, 0)

  else: discard

  var isRemoteAudit = false
  var evalDir = strandDir
  var targetRef = "HEAD"
  var evalHeadSha = ""
  if isRemoteStrand(manifest, manifest.getOrDefault("strand_path").getStr("")):
    isRemoteAudit = true
    let remoteRef = manifest.getOrDefault("remote_ref").getStr("").strip()
    let expectedHead = manifest.getOrDefault("head_commit").getStr("").strip()
    if remoteRef.len == 0 or expectedHead.len == 0:
      let msg = "remote_ref_missing: Remote strand '" & tid & "' lacks remote_ref or head_commit in Redis. Re-submit from owning host with a configured Git remote."
      return (%*{"status": "remote_ref_missing", "task_id": tid, "error": msg, "message": msg}, 1)
    let localRepo = resolveLocalCanonicalRepoForStrand(manifest, strandDirParam)
    if localRepo.len == 0:
      let rid = manifest.getOrDefault("repo_id").getStr("")
      let msg = "repo_not_found: No local canonical repository matching repo_id '" & rid & "' found for remote strand '" & tid & "'."
      return (%*{"status": "repo_not_found", "task_id": tid, "repo_id": rid, "error": msg, "message": msg}, 1)
    let remoteName = resolveRemoteName(loadVineConfig(startDir = localRepo), remoteParam)
    let fetchRes = fetchStrandRef(
      localRepo,
      remoteName,
      tid,
      expectedHead,
      lastRejectedSha = manifest.getOrDefault("last_rejected_commit").getStr(""),
      lastRejectedRef = manifest.getOrDefault("last_rejected_ref").getStr(""),
      remoteRefOverride = remoteRef
    )
    if not fetchRes.ok:
      return (%*{
        "status": fetchRes.status,
        "task_id": tid,
        "remote_name": remoteName,
        "remote_ref": remoteRef,
        "expected_head_commit": expectedHead,
        "error": fetchRes.err,
        "message": fetchRes.err
      }, 1)
    evalDir = localRepo
    strandDir = localRepo
    targetRef = fetchRes.localRef
    evalHeadSha = fetchRes.fetchedSha
  else:
    evalHeadSha = resolveHeadCommit(evalDir)

  let effProject = resolveProjectName(evalDir, manifest)

  case normAction

  of "reject":
    let author = if manifest.hasKey("author"): manifest["author"].getStr()
                 elif manifest.hasKey("worker_name"): manifest["worker_name"].getStr()
                 else: ""
    if author.len > 0 and auditor.toLowerAscii == author.toLowerAscii:
      var errObj = newJObject()
      errObj["status"] = %"audit_violation"
      errObj["error"] = %("Self-audit violation: Worker '" & author & "' cannot audit their own strand. Key 3 requires an independent Adversarial Auditor created by the Orchestrator.")
      return (errObj, ExitGateAuditViolation)

    let currentStatus = manifest.getOrDefault("status").getStr("")
    let currentLifecycle = manifest.getOrDefault("lifecycle_state").getStr("")
    let currentState = manifest.getOrDefault("state").getStr("")

    if currentStatus in ["AUDIT_RATIFIED", "RATIFIED"] or
       currentLifecycle in ["AUDIT_RATIFIED", "RATIFIED"] or
       currentState in ["AUDIT_RATIFIED", "RATIFIED"]:
      let prevAuditor = manifest.getOrDefault("auditor").getStr("unknown")
      let ratTime = formatAuditEpochOrStr(manifest, "ratified_at")
      let ratifiedAt = if ratTime.len > 0: ratTime else: "previously"
      var res = newJObject()
      res["status"] = %"already_ratified"
      res["task_id"] = %tid
      res["auditor"] = %prevAuditor
      res["ratified_at"] = %ratifiedAt
      res["message"] = %("Already ratified by " & prevAuditor & " at " & ratifiedAt & "; nothing to do.")
      return (res, 0)

    if currentStatus in ["WOVEN", "MERGED", "WEAVED", "CLOSED"] or
       currentLifecycle in ["WOVEN", "MERGED", "WEAVED", "CLOSED"] or
       currentState in ["WOVEN", "MERGED", "WEAVED", "CLOSED"]:
      let wovenBy = manifest.getOrDefault("woven_by").getStr("orchestrator")
      let wovTime = formatAuditEpochOrStr(manifest, "woven_at")
      let wovenAt = if wovTime.len > 0: wovTime else: "previously"
      var res = newJObject()
      res["status"] = %"already_woven"
      res["task_id"] = %tid
      res["woven_by"] = %wovenBy
      res["woven_at"] = %wovenAt
      res["message"] = %("Already woven into trunk by " & wovenBy & " at " & wovenAt & "; nothing to do.")
      return (res, 0)

    # Ticket Verification
    let ticketHash = if ticketParam.strip().len > 0: sha256(ticketParam.strip().toLowerAscii) else: ""
    let perAuditorTicketHash = manifest.getOrDefault("audit_ticket_hash:" & auditor.toLowerAscii).getStr("")
    let recordedTicketHash = manifest.getOrDefault("audit_ticket_hash").getStr("")
    let hasTicketReq = perAuditorTicketHash.len > 0 or recordedTicketHash.len > 0
    if not forceParam:
      if hasTicketReq:
        let matchPer = perAuditorTicketHash.len > 0 and ticketHash.len > 0 and ticketHash.toLowerAscii == perAuditorTicketHash.toLowerAscii
        let matchRec = recordedTicketHash.len > 0 and ticketHash.len > 0 and ticketHash.toLowerAscii == recordedTicketHash.toLowerAscii
        if ticketHash.len == 0 or not (matchPer or matchRec):
          var errObj = newJObject()
          errObj["status"] = %"audit_violation"
          errObj["error"] = %"Audit ticket violation: Missing or invalid --ticket <hex> from rhizo listen delivery."
          return (errObj, ExitGateAuditViolation)
      elif ticketHash.len > 0:
        var errObj = newJObject()
        errObj["status"] = %"audit_violation"
        errObj["error"] = %"Audit ticket violation: Missing or invalid --ticket <hex> from rhizo listen delivery."
        return (errObj, ExitGateAuditViolation)

    var findings = ""
    if findingsFileParam.len > 0 and fileExists(findingsFileParam):
      try: findings = readFile(findingsFileParam)
      except CatchableError: discard

    let reason = if reasonParam.len > 0: reasonParam else: "Audit failed: defects detected during adversarial review."
    let defectCodes = normalizeDefectCodes(defectsParam)
    let defectCodesJson = if defectCodes.len > 0: $(%defectCodes) else: ""
    let rejectedCommit = evalHeadSha
    let rejectedRef = manifest.getOrDefault("remote_round_ref").getStr("")

    if tid.len > 0:
      let rejRes = rejectStrandRedis(tid, auditor, auditor, reason, findings, ticketHash = ticketHash, force = forceParam, rejectedCommit = rejectedCommit, defectCodesJson = defectCodesJson, rejectedRef = rejectedRef)
      if rejRes != nil and rejRes.kind == JObject and rejRes.hasKey("error"):
        var errObj = newJObject()
        errObj["status"] = %"audit_violation"
        errObj["error"] = rejRes["error"]
        return (errObj, ExitGateAuditViolation)
      let refreshed = getStrandRedis(tid)
      if refreshed != nil and refreshed.kind == JObject:
        manifest = refreshed
    if manifest != nil and manifest.kind == JObject:
      if defectCodes.len > 0:
        manifest["defect_codes"] = %defectCodesJson
      elif manifest.hasKey("defect_codes"):
        manifest.delete("defect_codes")

    var res = newJObject()
    res["status"] = %"audit_rejected"
    res["task_id"] = %tid
    res["author"] = %author
    res["auditor"] = %auditor
    res["rejection_reason"] = %reason
    res["last_rejection_reason"] = %reason
    res["last_rejected_commit"] = %rejectedCommit
    if rejectedRef.len > 0:
      res["last_rejected_ref"] = %rejectedRef
    if defectCodes.len > 0:
      res["defect_codes"] = %defectCodes
    if findings.len > 0:
      res["findings"] = %findings
    res["message"] = %"Strand rejected by Adversarial Auditor. Worker must address findings and re-submit."
    let rejRep = attachAuditReport(res, effProject, tid, evalDir, manifest, headCommit = rejectedCommit, headRef = targetRef)
    if not rejRep.ok:
      return (%*{"status": "remote_report_write_failed", "task_id": tid, "error": rejRep.err, "message": rejRep.err}, 1)
    let rejRound = if res.hasKey("audit_round") and res["audit_round"].kind == JInt: res["audit_round"].getInt() else: 0
    let rejReportPath = if res.hasKey("audit_report_path") and res["audit_report_path"].kind == JString: res["audit_report_path"].getStr() else: ""
    var rejJournalDetails = %*{
      "audit_round": rejRound,
      "reason": reason,
      "last_rejected_commit": rejectedCommit,
      "audit_token": "",
      "report_path": rejReportPath
    }
    if defectCodes.len > 0:
      rejJournalDetails["defect_codes"] = %defectCodes
    appendJournalEvent(
      event = "audit_rejected",
      project = effProject,
      taskId = tid,
      seedId = manifest.getOrDefault("seed_id").getStr(""),
      agent = author,
      auditor = auditor,
      summary = "Audit rejected for " & tid & " (round " & $rejRound & ") by " & auditor,
      details = rejJournalDetails,
      metaAgents = [auditor, author]
    )
    let notifyRes = notifyStrandEvent(manifest, "AUDIT_REJECTED", res, noNotify)
    if notifyRes != nil:
      res["notification"] = notifyRes

    if listenParam:
      let lCode = runRhizoListen(auditor, effProject)
      res["listen_exit_code"] = %lCode
      return (res, lCode)

    return (res, 0)

  of "approve", "ratify":
    if weaveParam:
      var errObj = newJObject()
      errObj["status"] = %"error"
      errObj["error"] = %"Error: --weave is no longer supported on vine audit approve (Auditor Merge-Clerk Decoupling). Auditors only ratify Key 3; the Lead Orchestrator executes vine weave."
      return (errObj, 2)

    let author = if manifest.hasKey("author"): manifest["author"].getStr()
                 elif manifest.hasKey("worker_name"): manifest["worker_name"].getStr()
                 else: ""
    if author.len > 0 and auditor.toLowerAscii == author.toLowerAscii:
      var errObj = newJObject()
      errObj["status"] = %"audit_violation"
      errObj["error"] = %("Self-audit violation: Worker '" & author & "' cannot audit their own strand. Key 3 requires an independent Adversarial Auditor created by the Orchestrator.")
      return (errObj, ExitGateAuditViolation)

    let currentStatus = manifest.getOrDefault("status").getStr("")
    let currentLifecycle = manifest.getOrDefault("lifecycle_state").getStr("")
    let currentState = manifest.getOrDefault("state").getStr("")

    if currentStatus in ["AUDIT_RATIFIED", "RATIFIED"] or
       currentLifecycle in ["AUDIT_RATIFIED", "RATIFIED"] or
       currentState in ["AUDIT_RATIFIED", "RATIFIED"]:
      let prevAuditor = manifest.getOrDefault("auditor").getStr("unknown")
      let ratTime = formatAuditEpochOrStr(manifest, "ratified_at")
      let ratifiedAt = if ratTime.len > 0: ratTime else: "previously"
      var res = newJObject()
      res["status"] = %"already_ratified"
      res["task_id"] = %tid
      res["auditor"] = %prevAuditor
      res["ratified_at"] = %ratifiedAt
      res["message"] = %("Already ratified by " & prevAuditor & " at " & ratifiedAt & "; nothing to do.")
      return (res, 0)

    if currentStatus in ["WOVEN", "MERGED", "WEAVED", "CLOSED"] or
       currentLifecycle in ["WOVEN", "MERGED", "WEAVED", "CLOSED"] or
       currentState in ["WOVEN", "MERGED", "WEAVED", "CLOSED"]:
      let wovenBy = manifest.getOrDefault("woven_by").getStr("orchestrator")
      let wovTime = formatAuditEpochOrStr(manifest, "woven_at")
      let wovenAt = if wovTime.len > 0: wovTime else: "previously"
      var res = newJObject()
      res["status"] = %"already_woven"
      res["task_id"] = %tid
      res["woven_by"] = %wovenBy
      res["woven_at"] = %wovenAt
      res["message"] = %("Already woven into trunk by " & wovenBy & " at " & wovenAt & "; nothing to do.")
      return (res, 0)

    # Ticket Verification (Mandatory on approve; --force CANNOT bypass ticket verification)
    let ticketHash = if ticketParam.strip().len > 0: sha256(ticketParam.strip().toLowerAscii) else: ""
    let perAuditorTicketHash = manifest.getOrDefault("audit_ticket_hash:" & auditor.toLowerAscii).getStr("")
    let recordedTicketHash = manifest.getOrDefault("audit_ticket_hash").getStr("")
    let hasTicketReq = perAuditorTicketHash.len > 0 or recordedTicketHash.len > 0
    if hasTicketReq:
      let matchPer = perAuditorTicketHash.len > 0 and ticketHash.len > 0 and ticketHash.toLowerAscii == perAuditorTicketHash.toLowerAscii
      let matchRec = recordedTicketHash.len > 0 and ticketHash.len > 0 and ticketHash.toLowerAscii == recordedTicketHash.toLowerAscii
      if ticketHash.len == 0 or not (matchPer or matchRec):
        var errObj = newJObject()
        errObj["status"] = %"audit_violation"
        errObj["error"] = %"Audit ticket violation: Missing or invalid --ticket <hex> from rhizo listen delivery."
        return (errObj, ExitGateAuditViolation)
    elif ticketHash.len > 0:
      var errObj = newJObject()
      errObj["status"] = %"audit_violation"
      errObj["error"] = %"Audit ticket violation: Missing or invalid --ticket <hex> from rhizo listen delivery."
      return (errObj, ExitGateAuditViolation)

    let baseBranch = if baseRefParam.len > 0: baseRefParam
                     elif manifest.hasKey("parent_branch") and manifest["parent_branch"].getStr().len > 0: manifest["parent_branch"].getStr()
                     else: manifest.getOrDefault("base_branch").getStr("main")
    let (_, bbExistsCode) = execCmdEx("git -C " & quoteShell(evalDir) & " rev-parse --verify --quiet " & quoteShell(baseBranch))
    if bbExistsCode == 0 and baseBranch.len > 0 and baseBranch != "HEAD":
      let commitsBehind = countCommitsBehind(evalDir, baseBranch, branch = targetRef)
      if commitsBehind > 0:
        let msg = "Base branch '" & baseBranch & "' has diverged (" & $commitsBehind & " commit(s) behind '" & targetRef & "'). Fast-forward weave is impossible until synced."
        return (%*{
          "status": "base_diverged",
          "task_id": tid,
          "base_branch": baseBranch,
          "commits_behind": commitsBehind,
          "error": msg,
          "message": msg,
          "remediation": "Run 'vine sync' in the strand, resolve any conflicts, re-run 'vine submit', and obtain a fresh Key 3 audit."
        }, ExitGateBaseDiverged)

    let gateToken = manifest.getOrDefault("gate_token").getStr("")
    let recordedTreeSha = manifest.getOrDefault("merge_tree_sha").getStr("")

    # Mandatory Pre-Approval Inspection Check
    var inspectedTreeSha = manifest.getOrDefault("inspected_tree_sha").getStr("")
    if tid.len > 0:
      let fresh = getStrandRedis(tid)
      if fresh != nil and fresh.hasKey("inspected_tree_sha"):
        inspectedTreeSha = fresh["inspected_tree_sha"].getStr("")

    if recordedTreeSha.len > 0 and (inspectedTreeSha.len == 0 or inspectedTreeSha.toLowerAscii != recordedTreeSha.toLowerAscii):
      var errObj = newJObject()
      errObj["status"] = %"audit_violation"
      errObj["error"] = %("Audit inspection required: Strand has not been inspected at current merge_tree_sha (" & recordedTreeSha & "). Run 'vine audit inspect " & (if tid.len > 0: tid else: strandDir) & "' to review the diff before approving.")
      return (errObj, ExitGateAuditViolation)

    # Evidence-Bound Approval Verification (Inverting the Lazy-LLM Incentive Gradient)
    let evClean = evidenceParam.strip()
    let notesClean = notesParam.strip()
    let effEvidence = if evClean.len > 0 and notesClean.len > 0:
                        evClean & "\nNotes: " & notesClean
                      elif evClean.len > 0:
                        evClean
                      elif notesClean.len > 0:
                        notesClean
                      else:
                        ""

    let contentLen = evClean.len + notesClean.len
    if contentLen < 20:
      var errObj = newJObject()
      errObj["status"] = %"audit_violation"
      errObj["error"] = %"Audit evidence required: 'vine audit approve' requires substantive verification evidence (--evidence <text> >= 20 chars). Generic rubber-stamps (e.g. 'LGTM') are rejected. Cite the specific file(s), symbols, and test assertions verified under the Six Pillars."
      return (errObj, ExitGateAuditViolation)

    let (diffFilesOut, dfCode) = execCmdEx("git -C " & quoteShell(evalDir) & " diff --name-only " & quoteShell(baseBranch & "..." & targetRef))
    var changedBasenames: seq[string] = @[]
    if dfCode == 0 and diffFilesOut.strip().len > 0:
      for line in diffFilesOut.splitLines():
        let trimmed = line.strip()
        if trimmed.len == 0: continue
        let normF = trimmed.toLowerAscii
        if normF.endsWith("changelog.md") or normF.endsWith("changes.md"):
          continue
        let baseName = splitPath(trimmed).tail
        if baseName.len > 0:
          changedBasenames.add(baseName)

    var hasCitedFile = false
    let lowerEv = evClean.toLowerAscii
    let lowerNotes = notesClean.toLowerAscii
    for baseName in changedBasenames:
      let baseLower = baseName.toLowerAscii
      if lowerEv.contains(baseLower) or lowerNotes.contains(baseLower):
        hasCitedFile = true
        break

    if changedBasenames.len > 0 and not hasCitedFile:
      var errObj = newJObject()
      errObj["status"] = %"audit_violation"
      errObj["error"] = %("Audit evidence violation: --evidence must cite at least one actual changed file from the strand diff (" &
        changedBasenames.join(", ") & "). Generic boilerplate without specific file citations is rejected. Cite the specific file(s), symbols, and test assertions verified.")
      return (errObj, ExitGateAuditViolation)

    if gateToken.len == 0 or recordedTreeSha.len == 0 or
       (currentStatus notin ["READY_FOR_AUDIT", "READY_FOR_WEAVE", "GATE_PASSED", "SUBMITTED"] and
        currentLifecycle notin ["READY_FOR_AUDIT", "READY_FOR_WEAVE", "GATE_PASSED", "SUBMITTED"]):
      var errObj = newJObject()
      errObj["status"] = %"audit_prerequisite_failed"
      errObj["error"] = %"Strand has not passed Keys 1 & 2. Run 'vine gate' or 'vine submit' before auditing."
      return (errObj, ExitGateAuditViolation)

    # Check uncommitted dirty files in local strand (remote strands are evaluated from fetched Git refs)
    if not isRemoteAudit:
      let (sOut, sCode) = execCmdEx("git -C " & quoteShell(strandDir) & " status --porcelain")
      var hasDirty = false
      if sCode == 0 and sOut.strip().len > 0:
        for line in sOut.splitLines():
          let t = line.strip()
          if t.len >= 3:
            let f = t[3..^1].strip()
            let topDir = if f.contains('/'): f.split('/')[0] else: f
            let fn = extractFilename(f)
            if f in [".envrc", ".venv"] or topDir in ["deps", "nimbledeps", "vendor", "node_modules", ".zig-cache", ".venv"]:
              continue
            if fn == ".DS_Store" or f.endsWith(".DS_Store"):
              continue
            if line.startsWith("?? "):
              if fn.endsWith(".kicad_prl") or fn.endsWith("-bak") or fn.endsWith(".lck") or
                 fn.endsWith(".lock") or fn.endsWith(".tmp") or fn.endsWith(".swp") or
                 fn.endsWith("~"):
                continue
            hasDirty = true
            break
      if hasDirty:
        var errObj = newJObject()
        errObj["status"] = %"audit_dirty_strand"
        errObj["error"] = %"Strand has uncommitted changes. All changes must be committed before auditing."
        return (errObj, ExitGateAuditViolation)

    # Verify merge tree sha matches current git tree
    let currentTreeSha = getMergeTreeSha(evalDir, baseBranch, targetRef)
    if currentTreeSha.len > 0 and currentTreeSha != recordedTreeSha:
      var errObj = newJObject()
      errObj["status"] = %"audit_tree_diverged"
      errObj["error"] = %"Strand git tree has diverged since gate verification. Re-run 'vine gate' or 'vine submit'."
      return (errObj, ExitGateAuditViolation)

    var findings = ""
    if findingsFileParam.len > 0 and fileExists(findingsFileParam):
      try: findings = readFile(findingsFileParam)
      except CatchableError: discard

    let effectiveTreeSha = if currentTreeSha.len > 0: currentTreeSha else: recordedTreeSha
    let auditToken = computeAuditToken(gateToken, effectiveTreeSha, auditor)

    if tid.len > 0:
      let rResp = ratifyStrandRedis(tid, auditor, auditor, auditToken, effEvidence, antiBlinkFloor = 0, ticketHash = ticketHash, force = forceParam)
      if rResp != nil and rResp.kind == JObject and rResp.hasKey("error"):
        var errObj = newJObject()
        errObj["status"] = %"audit_violation"
        errObj["error"] = rResp["error"]
        return (errObj, ExitGateAuditViolation)

    var res = newJObject()
    res["status"] = %"audit_ratified"
    res["task_id"] = %tid
    res["author"] = %author
    res["auditor"] = %auditor
    res["audit_token"] = %auditToken
    res["merge_tree_sha"] = %effectiveTreeSha
    res["gate_token"] = %gateToken
    res["evidence"] = %effEvidence
    res["notes"] = %effEvidence
    if findings.len > 0:
      res["findings"] = %findings
    res["message"] = %"Key 3 Pre-Weave Adversarial Audit ratified. Strand is cleared for trunk weaving."
    let ratRep = attachAuditReport(res, effProject, tid, evalDir, manifest, headCommit = evalHeadSha, headRef = targetRef)
    if not ratRep.ok:
      return (%*{"status": "remote_report_write_failed", "task_id": tid, "error": ratRep.err, "message": ratRep.err}, 1)
    let ratRound = if res.hasKey("audit_round") and res["audit_round"].kind == JInt: res["audit_round"].getInt() else: 0
    let ratReportPath = if res.hasKey("audit_report_path") and res["audit_report_path"].kind == JString: res["audit_report_path"].getStr() else: ""
    appendJournalEvent(
      event = "audit_ratified",
      project = effProject,
      taskId = tid,
      seedId = manifest.getOrDefault("seed_id").getStr(""),
      agent = author,
      auditor = auditor,
      summary = "Audit ratified for " & tid & " (round " & $ratRound & ") by " & auditor,
      details = %*{
        "audit_round": ratRound,
        "evidence": effEvidence,
        "last_rejected_commit": manifest.getOrDefault("last_rejected_commit").getStr(""),
        "audit_token": auditToken,
        "report_path": ratReportPath
      },
      metaAgents = [auditor, author]
    )
    let notifyRes = notifyStrandEvent(manifest, "AUDIT_RATIFIED", res, noNotify)
    if notifyRes != nil:
      res["notification"] = notifyRes

    if weaveParam:
      if gBraidWeaveProc != nil:
        let (weaveRes, weaveCode) = gBraidWeaveProc(strandDirParam = strandDir, noNotify = noNotify)
        res["weave"] = weaveRes
        if weaveCode != 0:
          return (res, weaveCode)
      else:
        var errObj = newJObject()
        errObj["status"] = %"weave_failed"
        errObj["error"] = %"Internal error: gBraidWeaveProc is not registered"
        return (errObj, 1)

    if listenParam:
      let lCode = runRhizoListen(auditor, effProject)
      res["listen_exit_code"] = %lCode
      return (res, lCode)

    return (res, 0)
  else:
    var errObj = newJObject()
    errObj["status"] = %"error"
    errObj["error"] = %("Unknown audit action: " & action & ". Expected 'approve', 'reject', or 'status'.")
    return (errObj, 1)

proc doAuditApprove*(
  strandDirParam: string = "",
  auditorParam: string = "",
  evidenceParam: string = "",
  findingsFileParam: string = "",
  notesParam: string = "",
  noNotify: bool = false,
  ticketParam: string = "",
  forceParam: bool = false,
  weaveParam: bool = false,
  listenParam: bool = false
): tuple[output: JsonNode, exitCode: int] =
  return doStrandAudit(
    action = "approve",
    strandDirParam = strandDirParam,
    auditorParam = auditorParam,
    findingsFileParam = findingsFileParam,
    notesParam = notesParam,
    evidenceParam = evidenceParam,
    noNotify = noNotify,
    ticketParam = ticketParam,
    forceParam = forceParam,
    weaveParam = weaveParam,
    listenParam = listenParam
  )

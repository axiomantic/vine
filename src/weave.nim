# /Users/eek/Development/vine/src/weave.nim
# Weaves verified strands back into the canonical repository trunk.

import std/[os, osproc, strutils, json, times]
import gate, crypto
import config, strand, notify, redis_client, process, journal, cache, transport, reports

proc isTestFilePath*(relPath: string): bool =
  ## Returns true when `relPath` targets a test directory segment (`tests`,
  ## `test`, `__tests__`) or a standard test filename (`test_*.*`, `*_test.*`,
  ## `*.test.*`, `*.spec.*`), case-insensitively.
  let norm = normalizeRelPath(relPath)
  if norm.len == 0:
    return false
  let clean = if norm.endsWith("/"): norm[0 .. ^2] else: norm
  if clean.len == 0:
    return false
  let parts = clean.split('/')
  for i in 0 ..< parts.len - 1:
    if parts[i].toLowerAscii in ["tests", "test", "__tests__"]:
      return true
  let (_, name, ext) = splitFile(parts[^1].toLowerAscii)
  if ext.len > 1:
    if name.startsWith("test_") or name.endsWith("_test") or
       name.endsWith(".test") or name.endsWith(".spec"):
      return true
  return false

proc advanceTomlLine(line: string, mlDelim: var string, bracketDepth: var int) =
  var i = 0
  while i < line.len:
    if mlDelim.len > 0:
      if mlDelim == "\"\"\"":
        if line[i] == '\\':
          i += 2
        elif i + 2 < line.len and line[i .. i + 2] == "\"\"\"":
          mlDelim = ""
          i += 3
        else:
          inc i
      else:
        if i + 2 < line.len and line[i .. i + 2] == "'''":
          mlDelim = ""
          i += 3
        else:
          inc i
    else:
      if line[i] == '#':
        break
      elif line[i] == '"':
        if i + 2 < line.len and line[i .. i + 2] == "\"\"\"":
          mlDelim = "\"\"\""
          i += 3
        else:
          inc i
          while i < line.len:
            if line[i] == '\\':
              i += 2
            elif line[i] == '"':
              inc i
              break
            else:
              inc i
      elif line[i] == '\'':
        if i + 2 < line.len and line[i .. i + 2] == "'''":
          mlDelim = "'''"
          i += 3
        else:
          inc i
          while i < line.len:
            if line[i] == '\'':
              inc i
              break
            else:
              inc i
      elif line[i] == '[':
        inc bracketDepth
        inc i
      elif line[i] == ']':
        if bracketDepth > 0:
          dec bracketDepth
        inc i
      else:
        inc i

proc stripTomlComment(line: string): string =
  var i = 0
  while i < line.len:
    if line[i] == '#':
      return line[0 ..< i]
    elif line[i] == '"':
      inc i
      while i < line.len:
        if line[i] == '\\':
          i += 2
        elif line[i] == '"':
          inc i
          break
        else:
          inc i
    elif line[i] == '\'':
      inc i
      while i < line.len:
        if line[i] == '\'':
          inc i
          break
        else:
          inc i
    else:
      inc i
  return line

proc isTomlTableHeader(trimmed: string): bool =
  if not trimmed.startsWith("["):
    return false
  let effective = stripTomlComment(trimmed).strip()
  return effective.endsWith("]") and effective.len >= 3

proc isTomlKeyAssignment(trimmed, key: string): bool =
  trimmed.startsWith(key) and trimmed.len > key.len and trimmed[key.len .. ^1].strip().startsWith("=")

proc rewriteSeedTomlWoven*(content, nowIso: string): string =
  let normalized = content.replace("\r\n", "\n").replace("\r", "\n")
  let sLines = normalized.splitLines()
  var updated: seq[string] = @[]
  var replacedStatus = false
  var replacedUpdated = false
  var inTable = false
  var firstTableIdx = -1
  var mlDelim = ""
  var bracketDepth = 0
  var skipContinuation = false

  for sl in sLines:
    if skipContinuation:
      advanceTomlLine(sl, mlDelim, bracketDepth)
      if mlDelim.len == 0 and bracketDepth == 0:
        skipContinuation = false
      continue

    if mlDelim.len > 0:
      updated.add(sl)
      advanceTomlLine(sl, mlDelim, bracketDepth)
      continue

    let trimmed = sl.strip()
    if not inTable and bracketDepth == 0 and isTomlTableHeader(trimmed):
      inTable = true
      firstTableIdx = updated.len
      updated.add(sl)
      continue

    if not inTable and bracketDepth == 0:
      if not replacedStatus and isTomlKeyAssignment(trimmed, "status"):
        updated.add("status = \"WOVEN\"")
        replacedStatus = true
        advanceTomlLine(sl, mlDelim, bracketDepth)
        if mlDelim.len > 0 or bracketDepth > 0:
          skipContinuation = true
        continue
      elif not replacedUpdated and isTomlKeyAssignment(trimmed, "updated_at"):
        updated.add("updated_at = \"" & nowIso & "\"")
        replacedUpdated = true
        advanceTomlLine(sl, mlDelim, bracketDepth)
        if mlDelim.len > 0 or bracketDepth > 0:
          skipContinuation = true
        continue

    updated.add(sl)
    advanceTomlLine(sl, mlDelim, bracketDepth)

  var missing: seq[string] = @[]
  if not replacedStatus:
    missing.add("status = \"WOVEN\"")
  if not replacedUpdated:
    missing.add("updated_at = \"" & nowIso & "\"")

  if missing.len > 0:
    if firstTableIdx >= 0:
      var insertAt = firstTableIdx
      while insertAt > 0 and updated[insertAt - 1].strip().len == 0:
        dec insertAt
      var prefix = updated[0 ..< insertAt]
      let suffix = updated[insertAt .. ^1]
      for m in missing:
        prefix.add(m)
      if insertAt == 0 and suffix.len > 0 and suffix[0].strip().len > 0:
        prefix.add("")
      updated = prefix & suffix
    else:
      while updated.len > 0 and updated[^1].strip().len == 0:
        updated.setLen(updated.len - 1)
      for m in missing:
        updated.add(m)

  while updated.len > 0 and updated[^1].strip().len == 0:
    updated.setLen(updated.len - 1)

  return updated.join("\n") & "\n"

proc doBraidWeave*(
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
): tuple[output: JsonNode, exitCode: int] =
  var strandDir = if strandDirParam.len > 0: strandDirParam.normalizedPath else: getCurrentDir()
  var manifest = findStrandManifest(if strandDirParam.len > 0: strandDirParam else: branchParam)
  if manifest == nil and strandDirParam.len == 0:
    manifest = findStrandManifest(strandDir)
  var isRemoteWeave = false
  var remoteCanonicalRepo = ""
  var weaveSourceRef = ""
  var resolvedRemoteName = ""
  if manifest != nil:
    let mPath = manifest.getOrDefault("strand_path").getStr("")
    if isRemoteStrand(manifest, mPath):
      isRemoteWeave = true
      let remoteRef = manifest.getOrDefault("remote_ref").getStr("").strip()
      let expectedHead = manifest.getOrDefault("head_commit").getStr("").strip()
      if remoteRef.len == 0 or expectedHead.len == 0:
        let tidMissing = manifest.getOrDefault("task_id").getStr(manifest.getOrDefault("id").getStr("unknown"))
        let msg = "remote_ref_missing: Remote strand '" & tidMissing & "' lacks remote_ref or head_commit in Redis. Re-submit from owning host with a configured Git remote."
        return (%*{"status": "remote_ref_missing", "task_id": tidMissing, "error": msg, "message": msg}, 1)
      remoteCanonicalRepo = resolveLocalCanonicalRepoForStrand(manifest, strandDirParam)
      if remoteCanonicalRepo.len == 0:
        let tidRepo = manifest.getOrDefault("task_id").getStr(manifest.getOrDefault("id").getStr("unknown"))
        let rid = manifest.getOrDefault("repo_id").getStr("")
        let msg = "repo_not_found: No local canonical repository matching repo_id '" & rid & "' found for remote strand '" & tidRepo & "'."
        return (%*{"status": "repo_not_found", "task_id": tidRepo, "repo_id": rid, "error": msg, "message": msg}, 1)
      strandDir = remoteCanonicalRepo
    elif mPath.len > 0 and dirExists(mPath):
      strandDir = mPath.normalizedPath

  let branchParamIsValidNonTrunk = branchParam.len > 0 and branchParam notin ["main", "master", "HEAD"] and
    execCmdEx("git -C " & quoteShell(strandDir) & " rev-parse --verify --quiet " & quoteShell(branchParam)).exitCode == 0

  if manifest == nil and not branchParamIsValidNonTrunk:
    let (bOut, bCode) = execCmdEx("git -C " & quoteShell(strandDir) & " rev-parse --abbrev-ref HEAD")
    let curBranch = if bCode == 0: bOut.strip() else: ""
    let (cfgOut, cfgCode) = execCmdEx("git -C " & quoteShell(strandDir) & " config vine.taskId")
    let vineTaskId = if cfgCode == 0: cfgOut.strip() else: ""
    if (curBranch in ["main", "master"] or curBranch.len == 0) and vineTaskId.len == 0:
      var errObj = newJObject()
      errObj["status"] = %"error"
      errObj["message"] = %formatActiveStrandsHelp("weave", strandDir)
      return (errObj, 1)

  let tid = if manifest != nil: manifest.getOrDefault("id").getStr(manifest.getOrDefault("task_id").getStr("")) else: ""

  let branch = if branchParam.len > 0 and execCmdEx("git -C " & quoteShell(strandDir) & " rev-parse --verify " & quoteShell(branchParam)).exitCode == 0:
                 branchParam
               elif manifest != nil and manifest.hasKey("branch"):
                 manifest["branch"].getStr()
               elif branchParam.len > 0:
                 branchParam
               else:
                 let (outp, code) = execCmdEx("git -C " & quoteShell(strandDir) & " rev-parse --abbrev-ref HEAD")
                 if code == 0: outp.strip() else: "HEAD"

  let cfg = loadVineConfig(startDir = strandDir)
  let effectiveBase = if baseRefParam.len > 0: baseRefParam
                      elif manifest != nil and manifest.hasKey("parent_branch") and manifest["parent_branch"].getStr().len > 0: manifest["parent_branch"].getStr()
                      elif manifest != nil and manifest.hasKey("base_branch") and manifest["base_branch"].getStr().len > 0: manifest["base_branch"].getStr()
                      else:
                        let (pbOut, pbCode) = execCmdEx("git -C " & quoteShell(strandDir) & " config vine.parentBranch")
                        if pbCode == 0 and pbOut.strip().len > 0: pbOut.strip()
                        elif cfg.primaryBranch.len > 0: cfg.primaryBranch
                        else: "main"

  let baseBranch = effectiveBase
  let projectName = resolveProjectName(strandDir, manifest)

  let devBase = getProjectsBaseDir()
  let canonicalRepo = if isRemoteWeave and remoteCanonicalRepo.len > 0:
                        remoteCanonicalRepo
                      elif manifest != nil and manifest.hasKey("canonical_repo") and dirExists(manifest["canonical_repo"].getStr()):
                        manifest["canonical_repo"].getStr()
                      elif dirExists(strandDir / ".git") or fileExists(strandDir / ".git"):
                        let (cdOut, cdCode) = execCmdEx("git -C " & quoteShell(strandDir) & " rev-parse --git-common-dir")
                        if cdCode == 0 and cdOut.strip().len > 0:
                          let rawC = cdOut.strip()
                          let absC = if isAbsolute(rawC): rawC.normalizedPath else: (strandDir / rawC).normalizedPath
                          if absC.splitPath.tail == ".git": absC.parentDir() else: strandDir
                        else:
                          strandDir
                      elif dirExists(devBase / projectName):
                        devBase / projectName
                      elif dirExists(getCurrentDir() / ".git"):
                        getCurrentDir()
                      else:
                        ""

  if canonicalRepo.len == 0 or not dirExists(canonicalRepo):
    var errObj = newJObject()
    errObj["status"] = %"error"
    errObj["message"] = %("Canonical repository not found for project: " & projectName)
    return (errObj, 1)

  resolvedRemoteName = resolveRemoteName(cfg, remoteParam)
  if isRemoteWeave:
    let remoteRef = manifest.getOrDefault("remote_ref").getStr("").strip()
    let expectedHead = manifest.getOrDefault("head_commit").getStr("").strip()
    let fetchRes = fetchStrandRef(canonicalRepo, resolvedRemoteName, tid, expectedHead, remoteRefOverride = remoteRef)
    if not fetchRes.ok:
      return (%*{
        "status": fetchRes.status,
        "task_id": tid,
        "remote_name": resolvedRemoteName,
        "remote_ref": remoteRef,
        "expected_head_commit": expectedHead,
        "error": fetchRes.err,
        "message": fetchRes.err
      }, 1)
    weaveSourceRef = fetchRes.localRef
    let (_, vbExists) = execCmdEx("git -C " & quoteShell(canonicalRepo) & " rev-parse --verify --quiet " & quoteShell("refs/heads/" & baseBranch))
    if vbExists != 0 and hasGitRemote(canonicalRepo, resolvedRemoteName):
      let (_, fbCode) = execCmdEx("git -C " & quoteShell(canonicalRepo) & " fetch --no-tags " & quoteShell(resolvedRemoteName) & " " & quoteShell("refs/heads/" & baseBranch & ":refs/heads/" & baseBranch))
      discard fbCode
  else:
    weaveSourceRef = branch

  let isEpicToMain = ((baseBranch in ["main", "master"] or (cfg.primaryBranch.len > 0 and baseBranch == cfg.primaryBranch)) and branch.startsWith("epic/"))
  let isSkelManifest = manifest != nil and (
    manifest.getOrDefault("is_skeleton").getStr("") == "true" or
    manifest.getOrDefault("is_skeleton").getBool(false)
  )
  let isContractAmendedManifest = manifest != nil and (
    manifest.getOrDefault("contract_amended").getStr("") == "true" or
    manifest.getOrDefault("contract_amended").getBool(false)
  )
  var weaveKey2Memoized = false

  if isEpicToMain:
    # --- EPIC-TO-MAIN INTEGRATION GATE (ExitGateEpicIntegration = 13) ---
    # 1. Require all child strands on this epic/* branch to be WOVEN (or none active)
    let redisList = listStrandsRedis("", projectName)
    if redisList != nil and redisList.kind == JObject:
      if redisList.hasKey("error"):
        var errObj = newJObject()
        errObj["status"] = %"epic_integration_failed"
        errObj["message"] = %("Epic Integration Gate failed: cannot query child strands in Redis: " & redisList["error"].getStr())
        return (errObj, ExitGateEpicIntegration)
      var unwovenChildren: seq[string] = @[]
      let myRepoId = if manifest != nil and manifest.getOrDefault("repo_id").getStr("").len > 0: manifest.getOrDefault("repo_id").getStr("")
                     else: resolveRepoId(canonicalRepo)
      if redisList.hasKey("strands") and redisList["strands"].kind == JArray:
        for s in redisList["strands"]:
          let sid = s.getOrDefault("id").getStr(s.getOrDefault("task_id").getStr(""))
          let sst = s.getOrDefault("state").getStr(s.getOrDefault("status").getStr("")).toUpperAscii
          if sst in ["WOVEN", "MERGED", "WEAVED", "CLOSED", "ABANDONED"]: continue
          let sParent = s.getOrDefault("parent_branch").getStr(s.getOrDefault("base_branch").getStr(""))
          let sCanon = s.getOrDefault("canonical_repo").getStr("")
          let sRepoId = s.getOrDefault("repo_id").getStr("")
          let sameRepo = isSameRepo(myRepoId, canonicalRepo, sRepoId, sCanon, projectName, s.getOrDefault("project").getStr(""))
          if sameRepo and sParent == branch:
            unwovenChildren.add(sid & " (" & sst & ")")
      if unwovenChildren.len > 0 and not force:
        var errObj = newJObject()
        errObj["status"] = %"epic_integration_failed"
        errObj["message"] = %("Epic Integration Gate failed: epic '" & branch & "' still has active unwoven child strand(s): " & unwovenChildren.join(", "))
        errObj["unwoven_children"] = %unwovenChildren
        return (errObj, ExitGateEpicIntegration)

    # 1b. Require epic changelog queue to be assembled & cleared before weaving to main
    if not force:
      let clQueueResp = changelogListRedis(projectName, branch)
      if clQueueResp != nil and clQueueResp.kind == JObject and not clQueueResp.hasKey("error"):
        let clEntries = clQueueResp.getOrDefault("entries")
        if clEntries != nil and clEntries.kind == JArray and clEntries.len > 0:
          var errObj = newJObject()
          errObj["status"] = %"epic_integration_failed"
          errObj["epic_branch"] = %branch
          errObj["pending_changelog_entries"] = clEntries
          errObj["remediation"] = %("Run 'vine changelog --assemble --epic " & branch & "' and commit CHANGELOG.md before weaving to main.")
          errObj["message"] = %("Epic Integration Gate failed: epic '" & branch & "' has " & $clEntries.len & " un-assembled changelog entr" & (if clEntries.len == 1: "y" else: "ies") & " in Redis. Run 'vine changelog --assemble --epic " & branch & "' and commit CHANGELOG.md before weaving to main.")
          return (errObj, ExitGateEpicIntegration)

    # 2. Key 1 merge-tree check against primary/base branch
    let (mtOut, mtCode) = execCmdEx("git -C " & quoteShell(canonicalRepo) & " merge-tree --write-tree " & quoteShell(baseBranch) & " " & quoteShell(branch))
    if mtCode != 0:
      var errObj = newJObject()
      errObj["status"] = %"weave_rejected"
      errObj["message"] = %("Epic merge conflict detected between '" & baseBranch & "' and '" & branch & "': " & mtOut.strip())
      return (errObj, ExitGateConflict)
    let epicTreeSha = mtOut.strip().splitLines()[0]

    if not force:
      let epicCommitsBehind = countCommitsBehind(canonicalRepo, baseBranch, branch, canonicalRepo)
      if epicCommitsBehind > 0:
        var errObj = newJObject()
        errObj["status"] = %"base_diverged"
        errObj["branch"] = %branch
        errObj["base_branch"] = %baseBranch
        errObj["commits_behind"] = %epicCommitsBehind
        errObj["message"] = %("Base branch '" & baseBranch & "' has diverged (" & $epicCommitsBehind & " commit(s) behind '" & branch & "'). Fast-forward weave is impossible until synced.")
        errObj["remediation"] = %"Run 'vine sync' in the strand, resolve any conflicts, re-run 'vine submit', and obtain a fresh Key 3 audit."
        return (errObj, ExitGateBaseDiverged)

      # 3. Materialize merged tree in isolated temporary worktree & load evalDir config
      let evalParent = getTempDir() / ("vine_epic_eval_" & $getCurrentProcessId() & "_" & $getTime().toUnix())
      let evalDir = evalParent / projectName
      createDir(evalParent)
      defer:
        discard execCmdEx("git -C " & quoteShell(canonicalRepo) & " worktree remove --force " & quoteShell(evalDir))
        discard execCmdEx("git -C " & quoteShell(canonicalRepo) & " worktree prune")
        try: removeDir(evalParent)
        except CatchableError: discard

      let (ctOut, ctCode) = execCmdEx("git -C " & quoteShell(canonicalRepo) & " commit-tree " & quoteShell(epicTreeSha) & " -p " & quoteShell(branch) & " -m " & quoteShell("vine epic integration eval"))
      if ctCode != 0 or ctOut.strip().len == 0:
        var errObj = newJObject()
        errObj["status"] = %"epic_integration_failed"
        errObj["message"] = %("Epic Integration Gate failed: could not materialize merge tree for evaluation: " & ctOut.strip())
        return (errObj, ExitGateEpicIntegration)

      let evalCommit = ctOut.strip()
      let (wtOut, wtCode) = execCmdEx("git -C " & quoteShell(canonicalRepo) & " worktree add --detach " & quoteShell(evalDir) & " " & quoteShell(evalCommit))
      if wtCode != 0:
        var errObj = newJObject()
        errObj["status"] = %"epic_integration_failed"
        errObj["message"] = %("Epic Integration Gate failed: could not create evaluation worktree: " & wtOut.strip())
        return (errObj, ExitGateEpicIntegration)

      let evalCfg = loadVineConfig(startDir = evalDir)
      let effVendorDirs = if evalCfg.vendorDirs.len > 0: evalCfg.vendorDirs else: cfg.vendorDirs
      for vdir in effVendorDirs:
        let srcV = canonicalRepo / vdir
        let dstV = evalDir / vdir
        if dirExists(srcV) and not dirExists(dstV):
          try:
            when defined(macosx):
              discard execCmdEx("cp -c -R " & quoteShell(srcV) & " " & quoteShell(dstV))
            else:
              discard execCmdEx("cp -a --reflink=auto " & quoteShell(srcV) & " " & quoteShell(dstV))
          except CatchableError: discard
          if not dirExists(dstV):
            try: copyDir(srcV, dstV)
            except CatchableError: discard

      # 4. Forbid any configured contract marker in net diff against trunk (excluding markdown docs, vine.toml config declarations, and test files)
      let evalMarkers = evalCfg.effectiveContractMarkers()
      let (edOut, edCode) = execCmdEx(
        "git -C " & quoteShell(canonicalRepo) & " -c core.quotepath=false diff -U0 " & quoteShell(baseBranch) & "..." & quoteShell(branch) &
        " -- . " & quoteShell(":(exclude)*.md") & " " & quoteShell(":(exclude)vine.toml") & " " & quoteShell(":(exclude).vine.toml")
      )
      if edCode == 0:
        var curFile = ""
        for line in edOut.splitLines():
          if line.startsWith("diff --git "):
            curFile = ""
          elif line.startsWith("+++ "):
            var p = line[4 .. ^1]
            if p.len >= 2 and p[0] == '"' and p[^1] == '"':
              p = p[1 .. ^2]
            if p.startsWith("b/"):
              curFile = p[2 .. ^1]
            else:
              curFile = ""
          elif line.startsWith("+") and not line.startsWith("+++"):
            if curFile.len > 0 and isTestFilePath(curFile):
              continue
            for marker in evalMarkers:
              if line.contains(marker):
                var errObj = newJObject()
                errObj["status"] = %"epic_integration_failed"
                errObj["contract_primitives"] = %evalMarkers
                errObj["message"] = %("Epic Integration Gate failed: contract stub marker '" & marker & "' remains in '" & curFile & "' on epic '" & branch & "' diff against '" & baseBranch & "'.")
                return (errObj, ExitGateEpicIntegration)

      # 5. Execute full test command (evalDir epic_test_command -> cfg epic_test_command -> evalDir test_command -> cfg test_command -> detectTestCommand; scoped CLI overrides ignored)
      let fullTestCmd = if evalCfg.epicTestCommand.len > 0: evalCfg.epicTestCommand
                        elif cfg.epicTestCommand.len > 0: cfg.epicTestCommand
                        elif evalCfg.testCommand.len > 0: evalCfg.testCommand
                        elif cfg.testCommand.len > 0: cfg.testCommand
                        else: detectTestCommand(evalDir)
      if fullTestCmd.len == 0:
        var errObj = newJObject()
        errObj["status"] = %"epic_integration_failed"
        errObj["message"] = %("Epic Integration Gate failed: no full repository test runner detected for '" & branch & "' (scoped --allow-no-tests / --test-command overrides are ignored when weaving epic -> " & baseBranch & ").")
        return (errObj, ExitGateEpicIntegration)

      let epicSealResp = getEpicSealRedis(projectName, branch)
      let canMemoizeEpic = (not forceRetest) and epicSealResp != nil and epicSealResp.kind == JObject and
                           epicSealResp.getOrDefault("status").getStr("") == "OK" and
                           epicSealResp.getOrDefault("last_verified_tree_sha").getStr("") == epicTreeSha and
                           epicSealResp.getOrDefault("last_verified_test_command").getStr("") == fullTestCmd
      if canMemoizeEpic:
        weaveKey2Memoized = true
      else:
        let evalTimeout = if timeoutSecParam > 0.0: timeoutSecParam
                          elif evalCfg.gateTimeout > 0.0: evalCfg.gateTimeout
                          elif cfg.gateTimeout > 0.0: cfg.gateTimeout
                          else: 180.0
        let evalCacheEnv = buildBuildCacheEnv(evalDir, evalCfg)
        let (tOut, tCode, timedOut, _) = try:
          execCmdExWithTimeout(fullTestCmd, timeoutSec = evalTimeout, workingDir = evalDir, envOverrides = evalCacheEnv)
        except CatchableError as e:
          (e.msg, 1, false, 0.0)
        var foundTestMarker = ""
        for marker in evalMarkers:
          if tOut.contains(marker):
            foundTestMarker = marker
            break
        if timedOut or tCode != 0 or foundTestMarker.len > 0:
          var errObj = newJObject()
          errObj["status"] = %"epic_integration_failed"
          errObj["test_command"] = %fullTestCmd
          errObj["contract_primitives"] = %evalMarkers
          errObj["timeout_sec"] = %evalTimeout
          errObj["compiler_output"] = %tOut.strip()
          errObj["message"] = %("Epic Integration Gate failed (exit " & $tCode & (if timedOut: ", timeout after " & $evalTimeout & "s" else: "") & (if foundTestMarker.len > 0: ", contract marker '" & foundTestMarker & "' found" else: "") & ") running full repository test suite '" & fullTestCmd & "':\n" & tOut.strip())
          return (errObj, ExitGateEpicIntegration)
        discard recordEpicVerificationRedis(projectName, branch, epicTreeSha, fullTestCmd)
  else:
    # Step 1: Check mechanical mergeability, then enforce commits_behind == 0 BEFORE Key 2 / Key 3 audit_token checks
    let currentTreeSha = getMergeTreeSha(strandDir, effectiveBase, weaveSourceRef)
    if not force and currentTreeSha.len > 0:
      let commitsBehind = countCommitsBehind(strandDir, baseBranch, weaveSourceRef, canonicalRepo)
      if commitsBehind > 0:
        var errObj = newJObject()
        errObj["status"] = %"base_diverged"
        errObj["branch"] = %branch
        errObj["base_branch"] = %baseBranch
        errObj["commits_behind"] = %commitsBehind
        errObj["message"] = %("Base branch '" & baseBranch & "' has diverged (" & $commitsBehind & " commit(s) behind '" & branch & "'). Fast-forward weave is impossible until synced.")
        errObj["remediation"] = %"Run 'vine sync' in the strand, resolve any conflicts, re-run 'vine submit', and obtain a fresh Key 3 audit."
        return (errObj, ExitGateBaseDiverged)
    let recTreeSha = if manifest != nil: manifest.getOrDefault("merge_tree_sha").getStr("") else: ""
    let recTreeMatches = recTreeSha.len > 0 and recTreeSha == currentTreeSha
    let recVerifiedCmd = if manifest != nil: manifest.getOrDefault("verified_test_command").getStr("") else: ""
    let manifestTestCmd = if manifest != nil and manifest.hasKey("test_command"): manifest["test_command"].getStr("") else: ""
    let effectiveWeaveTestCmd = if testCmdParam.len > 0: testCmdParam
                                elif manifestTestCmd.len > 0: manifestTestCmd
                                elif cfg.testCommand.len > 0: cfg.testCommand
                                else: detectTestCommand(strandDir)
    let testCmdMatches = if isRemoteWeave:
                           true
                         elif recVerifiedCmd.len > 0:
                           effectiveWeaveTestCmd == recVerifiedCmd
                         elif testCmdParam.len > 0:
                           false
                         else:
                           true
    let isAlreadyRatified = (not forceRetest) and testCmdMatches and manifest != nil and (
      manifest.getOrDefault("status").getStr("") in ["AUDIT_RATIFIED", "RATIFIED"] or
      manifest.getOrDefault("lifecycle_state").getStr("") in ["AUDIT_RATIFIED", "RATIFIED"] or
      manifest.getOrDefault("state").getStr("") in ["AUDIT_RATIFIED", "RATIFIED"]
    ) and recTreeMatches

    let isAlreadyPassedGate = (not forceRetest) and testCmdMatches and manifest != nil and allowUnaudited and (
      manifest.getOrDefault("state").getStr("") in ["GATE_PASSED", "SUBMITTED", "RATIFIED"] or
      manifest.getOrDefault("status").getStr("") in ["READY_FOR_WEAVE", "GATE_PASSED", "READY_FOR_AUDIT", "SUBMITTED", "AUDIT_RATIFIED", "RATIFIED"] or
      manifest.getOrDefault("lifecycle_state").getStr("") in ["GATE_PASSED", "SUBMITTED", "RATIFIED"]
    ) and recTreeMatches

    if not force and not isAlreadyRatified and not isAlreadyPassedGate:
      if isRemoteWeave:
        var errObj = newJObject()
        errObj["status"] = %"audit_violation"
        errObj["message"] = %"Key 3 Audit Violation: Remote strand must be already GATE_PASSED/SUBMITTED and AUDIT_RATIFIED at the current merge_tree_sha before remote weave."
        return (errObj, ExitGateAuditViolation)
      let (gateRes, gateCode) = doBraidGate(
        branchParam, effectiveBase, strandDir,
        allowNoTests = allowNoTests,
        allowNoChangelog = allowNoChangelog,
        timeoutSecParam = timeoutSecParam,
        testCmdParam = testCmdParam,
        isSkeleton = isSkelManifest,
        forceRetest = forceRetest,
        amendContract = isContractAmendedManifest
      )
      if gateCode != 0:
        var errObj = newJObject()
        errObj["status"] = %"weave_rejected"
        errObj["message"] = %"Strand did not pass Key 1 or Key 2 of the Three-Key Gate. Resolve conflicts or compiler failures first."
        errObj["gate_results"] = gateRes
        return (errObj, gateCode)
      if gateRes.getOrDefault("key2_memoized").getBool(false):
        weaveKey2Memoized = true

    # Reload manifest from Redis in case doBraidGate updated it
    if tid.len > 0:
      let updated = getStrandRedis(tid)
      if updated != nil and updated.kind == JObject:
        manifest = updated

    # Step 2: Enforce Key 3 (Pre-Weave Adversarial Audit)
    if not force and not allowUnaudited:
      if manifest == nil:
        var errObj = newJObject()
        errObj["status"] = %"audit_violation"
        errObj["message"] = %"Key 3 Audit Violation: No strand metadata found. Strand must be audited and ratified by an independent auditor. Pass --allow-unaudited to bypass."
        return (errObj, ExitGateAuditViolation)

      let st = manifest.getOrDefault("status").getStr("")
      let ls = manifest.getOrDefault("lifecycle_state").getStr("")
      let state = manifest.getOrDefault("state").getStr("")
      if st notin ["AUDIT_RATIFIED", "RATIFIED"] and ls notin ["AUDIT_RATIFIED", "RATIFIED"] and state notin ["AUDIT_RATIFIED", "RATIFIED"]:
        var errObj = newJObject()
        errObj["status"] = %"audit_violation"
        errObj["message"] = %("Key 3 Audit Violation: Strand status is '" & st & "', but requires 'AUDIT_RATIFIED' before trunk weaving. Pass --allow-unaudited to bypass.")
        return (errObj, ExitGateAuditViolation)

      let author = if manifest.hasKey("author"): manifest["author"].getStr()
                   elif manifest.hasKey("worker_name"): manifest["worker_name"].getStr()
                   else: ""
      let auditor = manifest.getOrDefault("auditor").getStr("")
      if auditor.len == 0:
        var errObj = newJObject()
        errObj["status"] = %"audit_violation"
        errObj["message"] = %"Key 3 Audit Violation: Manifest indicates AUDIT_RATIFIED but missing auditor identifier."
        return (errObj, ExitGateAuditViolation)

      if author.len > 0 and auditor.toLowerAscii == author.toLowerAscii:
        var errObj = newJObject()
        errObj["status"] = %"audit_violation"
        errObj["message"] = %("Key 3 Audit Violation: Self-audit detected. Worker '" & author & "' cannot audit their own strand. Key 3 requires an independent Adversarial Auditor created by the Orchestrator.")
        return (errObj, ExitGateAuditViolation)

      let recordedTreeSha = manifest.getOrDefault("merge_tree_sha").getStr("")
      let gateToken = manifest.getOrDefault("gate_token").getStr("")
      let recordedAuditToken = manifest.getOrDefault("audit_token").getStr("")
      let expectedAuditToken = computeAuditToken(gateToken, recordedTreeSha, auditor)
      let liveTreeSha = getMergeTreeSha(strandDir, effectiveBase, weaveSourceRef)
      if isRemoteWeave:
        let inspectedTreeSha = manifest.getOrDefault("inspected_tree_sha").getStr("")
        if inspectedTreeSha.len == 0 or inspectedTreeSha.toLowerAscii != recordedTreeSha.toLowerAscii:
          var errObj = newJObject()
          errObj["status"] = %"audit_violation"
          errObj["message"] = %"Key 3 Audit Violation: Remote strand has not been inspected at current merge_tree_sha."
          return (errObj, ExitGateAuditViolation)

      if recordedTreeSha.len == 0 or recordedTreeSha != liveTreeSha or recordedAuditToken.len == 0 or recordedAuditToken != expectedAuditToken:
        var errObj = newJObject()
        errObj["status"] = %"audit_violation"
        errObj["message"] = %"Key 3 Audit Violation: Audit token mismatch or tampering detected. Re-audit the strand."
        return (errObj, ExitGateAuditViolation)

  let home = getHomeDir()

  # Dual-Mode Transport: Co-located vs Remote Strand
  let strandMachineId = if manifest != nil and manifest.hasKey("machine_id"): manifest["machine_id"].getStr("") else: ""
  let localMachineId = getMachineId()
  let isColocated = (strandMachineId.len == 0 or strandMachineId == localMachineId)

  # Step 2: Fetch branch (remote strands already fetched into refs/vine/remote/<task_id>)
  if isColocated and not isEpicToMain and canonicalizePath(strandDir) != canonicalizePath(canonicalRepo):
    # Co-located strand: fetch branch directly if it's an isolated clone (rift)
    let isWorktree = (manifest != nil and manifest.hasKey("tool") and manifest["tool"].getStr() == "git-worktree") or
                     (execCmdEx("git -C " & quoteShell(canonicalRepo) & " worktree list").output.replace('\\', '/').contains(strandDir.replace('\\', '/')))
    if not isWorktree and dirExists(strandDir):
      let fetchCmd = "git -C " & quoteShell(canonicalRepo) & " fetch " & quoteShell(strandDir) & " " & quoteShell(branch & ":" & branch)
      let (fOut, fCode) = execCmdEx(fetchCmd)
      if fCode != 0:
        var errObj = newJObject()
        errObj["status"] = %"fetch_failed"
        errObj["message"] = %("git fetch from strand failed: " & fOut)
        return (errObj, fCode)

  # Step 3: Fast-forward merge into base branch (in-place when baseBranch is not checked out in canonicalRepo)
  let ffSrcRef = if isRemoteWeave: weaveSourceRef else: branch
  let ffSrcFullRef = if isRemoteWeave: weaveSourceRef else: "refs/heads/" & branch
  let (curCanonOut, curCanonCode) = execCmdEx("git -C " & quoteShell(canonicalRepo) & " rev-parse --abbrev-ref HEAD")
  let curCanonBranch = if curCanonCode == 0: curCanonOut.strip() else: ""
  if curCanonBranch == baseBranch:
    let mergeCmd = "git -C " & quoteShell(canonicalRepo) & " merge --ff-only " & quoteShell(ffSrcRef)
    let (mOut, mCode) = execCmdEx(mergeCmd)
    if mCode != 0:
      var errObj = newJObject()
      errObj["status"] = %"fast_forward_failed"
      errObj["message"] = %("git merge --ff-only failed: " & mOut.strip() & ". Canonical trunk has diverged. Run 'vine sync' inside the strand first.")
      return (errObj, mCode)
  else:
    let (_, vbCode) = execCmdEx("git -C " & quoteShell(canonicalRepo) & " rev-parse --verify --quiet " & quoteShell("refs/heads/" & baseBranch))
    if vbCode != 0:
      var errObj = newJObject()
      errObj["status"] = %"fast_forward_failed"
      errObj["message"] = %("Target base branch '" & baseBranch & "' does not exist in canonical repository.")
      return (errObj, 1)
    let (_, ancCode) = execCmdEx("git -C " & quoteShell(canonicalRepo) & " merge-base --is-ancestor " & quoteShell("refs/heads/" & baseBranch) & " " & quoteShell(ffSrcFullRef))
    if ancCode != 0:
      var errObj = newJObject()
      errObj["status"] = %"fast_forward_failed"
      errObj["message"] = %("fast_forward_failed: Canonical branch '" & baseBranch & "' has diverged from '" & branch & "'. Run 'vine sync' inside the strand first.")
      return (errObj, 1)
    let (ffOut, ffCode) = execCmdEx("git -C " & quoteShell(canonicalRepo) & " fetch . " & quoteShell(ffSrcFullRef & ":refs/heads/" & baseBranch))
    if ffCode != 0:
      var errObj = newJObject()
      errObj["status"] = %"fast_forward_failed"
      errObj["message"] = %("In-place fast-forward failed for '" & baseBranch & "': " & ffOut.strip())
      return (errObj, ffCode)

  # Step 4: Prune strand directory (only if co-located and not canonicalRepo itself)
  let prevCwd = try: getCurrentDir() except CatchableError: ""
  defer:
    if prevCwd.len > 0 and dirExists(prevCwd):
      try: setCurrentDir(prevCwd)
      except CatchableError: discard
  try: setCurrentDir(canonicalRepo)
  except CatchableError: discard

  if isColocated and not isEpicToMain and canonicalizePath(strandDir) != canonicalizePath(canonicalRepo):
    let isWorktree = (manifest != nil and manifest.hasKey("tool") and manifest["tool"].getStr() == "git-worktree") or
                     (execCmdEx("git -C " & quoteShell(canonicalRepo) & " worktree list").output.replace('\\', '/').contains(strandDir.replace('\\', '/')))
    if isWorktree:
      discard execCmdEx("git -C " & quoteShell(canonicalRepo) & " worktree remove --force " & quoteShell(strandDir))
      discard execCmdEx("git -C " & quoteShell(canonicalRepo) & " worktree prune")
    else:
      try:
        if dirExists(strandDir): removeDir(strandDir)
      except CatchableError: discard

    try:
      let parent = strandDir.parentDir()
      let wsBase = getWorkspacesBaseDir()
      if dirExists(parent) and parent != home and parent != devBase and parent != wsBase:
        removeDir(parent)
    except CatchableError: discard

  # Step 5: Update Redis Strand & Epic State
  let (headShaOut, _) = execCmdEx("git -C " & quoteShell(canonicalRepo) & " rev-parse " & quoteShell("refs/heads/" & baseBranch))
  let headSha = headShaOut.strip()
  let byAgent = if getEnv("RHIZO_AGENT_NAME").len > 0: getEnv("RHIZO_AGENT_NAME")
                elif resolveSessionAgent().len > 0: resolveSessionAgent()
                else: "orchestrator"
  if tid.len > 0:
    discard weaveStrandRedis(tid, headSha, byAgent, allowUnaudited = (allowUnaudited or force))
    discard expireStrandReports(tid, ReportTtlSeconds)
    if findExe("rhizo").len > 0:
      let gateToken = if manifest != nil: manifest.getOrDefault("gate_token").getStr("") else: ""
      discard execCmdEx(rhizoEnvPrefix() & "rhizo task complete " & quoteShell(tid) & " --worker orchestrator --gate-token " & quoteShell(gateToken))

  let customTestUsedOnManifest = manifest != nil and (
    manifest.getOrDefault("custom_test_used").getStr("") == "true" or
    manifest.getOrDefault("custom_test_used").getBool(false)
  )
  let amendedSealedPaths = if manifest != nil: parseJsonStringList(manifest, "amended_sealed_paths") else: @[]
  let contractAmendedOnManifest = manifest != nil and (
    manifest.getOrDefault("contract_amended").getStr("") == "true" or
    manifest.getOrDefault("contract_amended").getBool(false)
  ) and amendedSealedPaths.len > 0

  if isEpicToMain:
    discard markEpicPendingRedis(projectName, branch, "0", "epic_woven")
  elif baseBranch.startsWith("epic/"):
    if contractAmendedOnManifest and headSha.len > 0:
      var sealedPatterns: seq[string] = @[]
      let existingSeal = getEpicSealRedis(projectName, baseBranch)
      var existingHashKeys: seq[string] = @[]
      if existingSeal != nil and existingSeal.kind == JObject and existingSeal.getOrDefault("status").getStr("") == "OK":
        for sp in parseJsonStringList(existingSeal, "sealed_paths"):
          let normSp = normalizeRelPath(sp)
          if normSp.len > 0 and normSp notin sealedPatterns:
            sealedPatterns.add(normSp)
        if existingSeal.hasKey("sealed_hashes") and existingSeal["sealed_hashes"].kind == JObject:
          for k, _ in existingSeal["sealed_hashes"]:
            let nk = normalizeRelPath(k)
            if nk.len > 0:
              if nk notin existingHashKeys: existingHashKeys.add(nk)
              if nk notin sealedPatterns: sealedPatterns.add(nk)
      for ap in amendedSealedPaths:
        let normAp = normalizeRelPath(ap)
        if normAp.len > 0 and normAp notin sealedPatterns:
          sealedPatterns.add(normAp)

      let (lsOut, lsCode) = execCmdEx("git -C " & quoteShell(canonicalRepo) & " ls-tree -r --name-only -z " & quoteShell(headSha))
      var treeFiles: seq[string] = @[]
      if lsCode == 0 and lsOut.len > 0:
        for tok in splitZOutput(lsOut):
          let np = normalizeRelPath(tok)
          if np.len > 0 and not isEphemeralMetadataPath(np):
            treeFiles.add(np)

      var targetFiles: seq[string] = @[]
      for pat in sealedPatterns:
        for candidate in treeFiles:
          if matchPathPattern(pat, candidate) and candidate notin targetFiles:
            targetFiles.add(candidate)
      for k in existingHashKeys:
        if k in treeFiles and k notin targetFiles:
          targetFiles.add(k)

      var refreshedHashes = newJObject()
      var finalSealedPaths = sealedPatterns
      for sf in targetFiles:
        let (blobOut, blobCode) = execCmdEx("git -C " & quoteShell(canonicalRepo) & " cat-file blob " & quoteShell(headSha & ":" & sf))
        if blobCode == 0:
          refreshedHashes[sf] = %sha256(blobOut)
          if sf notin finalSealedPaths:
            finalSealedPaths.add(sf)
      discard sealEpicRedis(projectName, baseBranch, $refreshedHashes, $(%finalSealedPaths), tid, replace = true)
    let pendingReason = if customTestUsedOnManifest or testCmdParam.len > 0: "custom_test_used" else: "child_woven"
    discard markEpicPendingRedis(projectName, baseBranch, "1", pendingReason)
  elif customTestUsedOnManifest or testCmdParam.len > 0:
    let sealCheck = getEpicSealRedis(projectName, baseBranch)
    if sealCheck != nil and sealCheck.kind == JObject and sealCheck.getOrDefault("status").getStr("") == "OK":
      discard markEpicPendingRedis(projectName, baseBranch, "1", "custom_test_used")

  # Step 6: Auto-harvest matching Garden task seed if .garden exists in canonicalRepo
  let gSeeds = canonicalRepo / ".garden" / "seeds"
  if dirExists(gSeeds):
    let seedId = if manifest != nil and manifest.hasKey("seed_id"): manifest["seed_id"].getStr("").strip() else: ""
    let taskId = if manifest != nil and manifest.hasKey("task_id"): manifest["task_id"].getStr(manifest.getOrDefault("id").getStr("")).strip() else: ""
    let resolvedId = if seedId.len > 0: seedId else: taskId
    var candidates: seq[string] = @[]
    if resolvedId.len > 0:
      candidates.add(resolvedId)
      candidates.add("seed-" & resolvedId)
    if seedId.len == 0 and branch.len > 0:
      candidates.add(branch)
      candidates.add("seed-" & branch)
    for c in candidates:
      if c.len > 0 and fileExists(gSeeds / (c & ".toml")):
        try:
          let nowIso = now().utc().format("yyyy-MM-dd'T'HH:mm:ss'Z'")
          let rewritten = rewriteSeedTomlWoven(readFile(gSeeds / (c & ".toml")), nowIso)
          writeFile(gSeeds / (c & ".toml"), rewritten)
        except CatchableError:
          discard
        break

  var res = newJObject()
  res["status"] = %"woven"
  res["branch"] = %branch
  res["base_branch"] = %baseBranch
  res["canonical_repo"] = %canonicalRepo
  if isRemoteWeave:
    res["remote"] = %true
    res["fetched_ref"] = %weaveSourceRef
  if weaveKey2Memoized:
    res["key2_memoized"] = %true

  if pushBase:
    let pRes = pushBaseBranch(canonicalRepo, resolvedRemoteName, baseBranch)
    if not pRes.ok:
      var errObj = newJObject()
      errObj["status"] = %"remote_push_failed"
      errObj["local_woven"] = %true
      errObj["branch"] = %branch
      errObj["base_branch"] = %baseBranch
      errObj["remote_name"] = %resolvedRemoteName
      errObj["error"] = %pRes.err
      errObj["message"] = %pRes.err
      return (errObj, 1)
    res["pushed"] = %true
    res["remote_name"] = %resolvedRemoteName

  let weaveAuthor = if manifest != nil:
                      manifest.getOrDefault("author").getStr(
                        manifest.getOrDefault("worker").getStr(
                          manifest.getOrDefault("worker_name").getStr("")
                        )
                      )
                    else: ""
  let weaveAuditor = if manifest != nil: manifest.getOrDefault("auditor").getStr("") else: ""
  let weaveSeedId = if manifest != nil: manifest.getOrDefault("seed_id").getStr("") else: ""
  let effWeaveAgent = if weaveAuthor.len > 0: weaveAuthor else: byAgent
  appendJournalEvent(
    event = "strand_woven",
    project = projectName,
    taskId = tid,
    seedId = weaveSeedId,
    agent = effWeaveAgent,
    auditor = weaveAuditor,
    summary = "Wove " & branch & " into " & baseBranch & (if headSha.len > 0: " (" & headSha[0 .. min(6, headSha.len - 1)] & ")" else: ""),
    details = %*{
      "merge_commit": headSha,
      "parent_branch": baseBranch,
      "branch": branch
    },
    metaAgents = [byAgent, weaveAuthor, weaveAuditor]
  )

  let notifyRes = notifyStrandEvent(manifest, "STRAND_WOVEN", res, noNotify)
  if notifyRes != nil:
    res["notification"] = notifyRes

  return (res, 0)

# /Users/eek/Development/vine/src/strand.nim
# Strand (workspace) provisioning, listing, and lifecycle management for Braid.

import std/[os, osproc, strutils, json, times, tables, sets, algorithm]
import config, redis_client, journal, cache, transport, reports

type
  StrandManifest* = object
    taskId*: string
    project*: string
    strandPath*: string
    branch*: string
    baseBranch*: string
    baseCommit*: string
    origBaseCommit*: string
    status*: string
    createdAt*: string
    tool*: string

proc getRepoRoot*(path: string = getCurrentDir()): string =
  var cur = path
  while cur.len > 0 and cur != "/":
    if dirExists(cur / ".git") or fileExists(cur / ".git"):
      return cur
    let parent = cur.parentDir()
    if parent == cur: break
    cur = parent
  return path

proc hasSubmodules*(repoDir: string): bool =
  let gitmodules = repoDir / ".gitmodules"
  if not fileExists(gitmodules): return false
  let (outp, code) = execCmdEx("git -C " & quoteShell(repoDir) & " submodule status")
  return code == 0 and outp.strip().len > 0

proc isSubmodulesUninitialized*(repoDir: string): bool =
  let (outp, code) = execCmdEx("git -C " & quoteShell(repoDir) & " submodule status")
  if code != 0: return false
  for line in outp.splitLines():
    if line.strip().startsWith("-"): return true
  return false

proc getHeadCommit*(repoDir: string): string =
  let (outp, code) = execCmdEx("git -C " & quoteShell(repoDir) & " rev-parse HEAD")
  if code == 0: return outp.strip()
  return ""

proc isVenvRelocatable*(venvDir: string): bool =
  let cfg = venvDir / "pyvenv.cfg"
  if not fileExists(cfg): return false
  for line in readFile(cfg).splitLines():
    let s = line.strip().toLowerAscii
    if s.startsWith("relocatable") and s.contains("true"):
      return true
  return false

proc findStrandManifest*(query: string = "", repoDirParam: string = ""): JsonNode

proc doStrandNew*(
  taskId: string,
  repoDirParam: string = "",
  branchParam: string = "",
  baseRef: string = "HEAD",
  forceRift: bool = false,
  forceWorktree: bool = false,
  parentBranch: string = "",
  workerParam: string = "",
  orchestratorParam: string = "",
  createdByParam: string = "",
  ownPaths: seq[string] = @[],
  sealPaths: seq[string] = @[],
  buildCmdParam: string = "",
  seedIdParam: string = "",
  sharedPaths: seq[string] = @[]
): tuple[manifest: JsonNode, exitCode: int] =
  if taskId.len == 0 or taskId.startsWith("-"):
    var errObj = newJObject()
    errObj["status"] = %"error"
    errObj["message"] = %("Invalid task ID: '" & taskId & "'. Task ID cannot be empty or start with '-'.")
    return (errObj, 1)

  let repoDir = if repoDirParam.len > 0: repoDirParam.normalizedPath else: getRepoRoot()
  let projectName = repoDir.splitPath.tail
  let cfg = loadVineConfig(startDir = repoDir)

  let branch = if branchParam.len > 0: branchParam else: "strand/" & taskId
  let effectiveParent = if parentBranch.len > 0: parentBranch
                        elif baseRef != "HEAD": baseRef
                        else: cfg.primaryBranch
  let baseBranch = effectiveParent

  # Normalize and validate ownership & seal path patterns before touching git/filesystem
  let rawOwnInputs = if ownPaths.len > 0: ownPaths
                     elif cfg.ownership.hasKey(taskId.toLowerAscii): cfg.ownership[taskId.toLowerAscii]
                     else: @[]
  let ownParsed = parsePatternList(repoDir, rawOwnInputs)
  if not ownParsed.ok:
    var errObj = newJObject()
    errObj["status"] = %"error"
    errObj["message"] = %("Invalid --own path pattern: " & ownParsed.err)
    return (errObj, 9)
  let effectiveOwnPaths = ownParsed.patterns

  let rawSealInputs = sealPaths & cfg.sealedPaths
  let sealParsed = parsePatternList(repoDir, rawSealInputs)
  if not sealParsed.ok:
    var errObj = newJObject()
    errObj["status"] = %"error"
    errObj["message"] = %("Invalid --seal path pattern: " & sealParsed.err)
    return (errObj, 1)
  let effectiveSealPaths = sealParsed.patterns
  let repoSharedParsed = parsePatternList(repoDir, cfg.sharedPaths)
  if not repoSharedParsed.ok:
    var errObj = newJObject()
    errObj["status"] = %"error"
    errObj["message"] = %("Invalid [ownership].shared_paths pattern: " & repoSharedParsed.err)
    return (errObj, 9)
  let repoSharedPaths = repoSharedParsed.patterns
  let sharedParsed = parsePatternList(repoDir, sharedPaths & cfg.sharedPaths)
  if not sharedParsed.ok:
    var errObj = newJObject()
    errObj["status"] = %"error"
    errObj["message"] = %("Invalid --shared path pattern: " & sharedParsed.err)
    return (errObj, 9)
  let effectiveSharedPaths = sharedParsed.patterns
  let effectiveBuildCmd = if buildCmdParam.len > 0: buildCmdParam else: cfg.buildCommand

  let workspacesBase = getWorkspacesBaseDir() / projectName / taskId
  let strandDir = workspacesBase / projectName

  if dirExists(strandDir):
    var errObj = newJObject()
    errObj["status"] = %"error"
    errObj["message"] = %("Strand directory already exists at: " & strandDir)
    return (errObj, 1)

  # Prune ghost/stale strand record if its directory or canonical repo was deleted externally (same host or legacy record only)
  let existing = getStrandRedis(taskId)
  if existing != nil and (existing.hasKey("id") or existing.hasKey("task_id")):
    let existingMachine = existing.getOrDefault("machine_id").getStr("").strip()
    if existingMachine.len == 0 or existingMachine == getMachineId():
      let oldPath = existing.getOrDefault("strand_path").getStr("")
      let oldCanon = existing.getOrDefault("canonical_repo").getStr("")
      if (oldPath.len > 0 and not dirExists(oldPath)) or (oldCanon.len > 0 and not dirExists(oldCanon)):
        discard pruneStrandRedis(taskId)

  let repoId = resolveRepoId(repoDir)

  # Enforce pairwise ownership disjointness against [ownership] and active Redis strands on same parent_branch
  if effectiveOwnPaths.len > 0:
    let redisList = listStrandsRedis("", projectName)
    var activeById = initTable[string, JsonNode]()
    if redisList != nil and redisList.kind == JObject and redisList.hasKey("strands") and redisList["strands"].kind == JArray:
      for s in redisList["strands"]:
        let sid = s.getOrDefault("id").getStr(s.getOrDefault("task_id").getStr("")).toLowerAscii
        if sid.len == 0 or sid == taskId.toLowerAscii: continue
        activeById[sid] = s
        let sst = s.getOrDefault("state").getStr(s.getOrDefault("status").getStr("")).toUpperAscii
        if sst in ["WOVEN", "MERGED", "WEAVED", "CLOSED", "ABANDONED"]: continue
        let sibParent = s.getOrDefault("parent_branch").getStr(s.getOrDefault("base_branch").getStr("main"))
        let sibCanon = s.getOrDefault("canonical_repo").getStr("")
        let sibRepoId = s.getOrDefault("repo_id").getStr("")
        let sameRepo = isSameRepo(repoId, repoDir, sibRepoId, sibCanon, projectName, s.getOrDefault("project").getStr(""))
        if sameRepo and sibParent == effectiveParent:
          let sibOwned = parseJsonStringList(s, "owned_paths")
          let sibShared = parseJsonStringList(s, "shared_paths") & repoSharedPaths
          for p1 in effectiveOwnPaths:
            for p2 in sibOwned:
              if patternsOverlap(p1, p2):
                let overlapShared = (patternCoveredByList(p1, effectiveSharedPaths) and patternCoveredByList(p1, sibShared)) or
                                    (patternCoveredByList(p2, effectiveSharedPaths) and patternCoveredByList(p2, sibShared))
                if not overlapShared:
                  var errObj = newJObject()
                  errObj["status"] = %"ownership_conflict"
                  errObj["message"] = %("Ownership conflict on parent_branch '" & effectiveParent & "' with active strand '" & sid & "': '" & p1 & "' overlaps '" & p2 & "'")
                  return (errObj, 9)

    for otherTask, otherRawPats in cfg.ownership:
      let otherLow = otherTask.toLowerAscii
      if otherLow == taskId.toLowerAscii: continue
      if activeById.hasKey(otherLow):
        let sib = activeById[otherLow]
        let sst = sib.getOrDefault("state").getStr(sib.getOrDefault("status").getStr("")).toUpperAscii
        if sst in ["WOVEN", "MERGED", "WEAVED", "CLOSED", "ABANDONED"]: continue
        let sibParent = sib.getOrDefault("parent_branch").getStr(sib.getOrDefault("base_branch").getStr("main"))
        if sibParent != effectiveParent: continue
      let otherParsed = parsePatternList(repoDir, otherRawPats)
      if not otherParsed.ok:
        var errObj = newJObject()
        errObj["status"] = %"error"
        errObj["message"] = %("Invalid [ownership] config for '" & otherTask & "': " & otherParsed.err)
        return (errObj, 1)
      for p1 in effectiveOwnPaths:
        for p2 in otherParsed.patterns:
          if patternsOverlap(p1, p2):
            let overlapShared = (patternCoveredByList(p1, effectiveSharedPaths) and patternCoveredByList(p1, repoSharedPaths)) or
                                (patternCoveredByList(p2, effectiveSharedPaths) and patternCoveredByList(p2, repoSharedPaths))
            if not overlapShared:
              var errObj = newJObject()
              errObj["status"] = %"ownership_conflict"
              errObj["message"] = %("Ownership conflict against vine.toml [ownership] entry '" & otherTask & "': '" & p1 & "' overlaps '" & p2 & "'")
              return (errObj, 9)

  # Auto-create missing epic/* parent branch from cfg.primaryBranch if needed
  let (_, parentVerifyCode) = execCmdEx("git -C " & quoteShell(repoDir) & " rev-parse --verify --quiet " & quoteShell("refs/heads/" & effectiveParent))
  if parentVerifyCode != 0 and effectiveParent.startsWith("epic/"):
    let (_, refFmtCode) = execCmdEx("git -C " & quoteShell(repoDir) & " check-ref-format --branch " & quoteShell(effectiveParent))
    if refFmtCode != 0:
      var errObj = newJObject()
      errObj["status"] = %"error"
      errObj["message"] = %("Invalid epic parent branch name: '" & effectiveParent & "'")
      return (errObj, 1)
    let (_, primCode) = execCmdEx("git -C " & quoteShell(repoDir) & " rev-parse --verify --quiet " & quoteShell(cfg.primaryBranch))
    if primCode != 0:
      var errObj = newJObject()
      errObj["status"] = %"error"
      errObj["message"] = %("Cannot auto-create '" & effectiveParent & "': primary branch '" & cfg.primaryBranch & "' does not exist.")
      return (errObj, 1)
    let (brOut, brCode) = execCmdEx("git -C " & quoteShell(repoDir) & " branch " & quoteShell(effectiveParent) & " " & quoteShell(cfg.primaryBranch))
    if brCode != 0:
      var errObj = newJObject()
      errObj["status"] = %"error"
      errObj["message"] = %("Failed to auto-create epic parent branch '" & effectiveParent & "' from '" & cfg.primaryBranch & "': " & brOut.strip())
      return (errObj, brCode)

  createDir(workspacesBase)

  # Check uninitialized submodules
  if hasSubmodules(repoDir) and isSubmodulesUninitialized(repoDir):
    stderr.writeLine("WARNING: Canonical repository has uninitialized submodules. Initializing first...")
    discard execCmdEx("git -C " & quoteShell(repoDir) & " submodule update --init --recursive")

  # Decision: Rift vs Git Worktree
  let useRift = if forceWorktree: false elif forceRift: true else: hasSubmodules(repoDir)
  var toolUsed = "git-worktree"

  if useRift:
    toolUsed = "rift"
    let riftCmd = "rift create --into " & quoteShell(workspacesBase) & " --name " & quoteShell(projectName)
    let (rout, rcode) = execCmdEx(riftCmd)
    if rcode != 0:
      var errObj = newJObject()
      errObj["status"] = %"error"
      errObj["message"] = %("Rift creation failed: " & rout)
      return (errObj, rcode)
    # Check out branch inside rift clone
    discard execCmdEx("git -C " & quoteShell(strandDir) & " checkout -q -b " & quoteShell(branch) & " " & quoteShell(effectiveParent))
  else:
    toolUsed = "git-worktree"
    let wtBase = effectiveParent
    let wtCmd = "git -C " & quoteShell(repoDir) & " worktree add " & quoteShell(strandDir) & " -b " & quoteShell(branch) & " " & quoteShell(wtBase)
    let (wout, wcode) = execCmdEx(wtCmd)
    if wcode != 0:
      var errObj = newJObject()
      errObj["status"] = %"error"
      errObj["message"] = %("git worktree add failed: " & wout)
      return (errObj, wcode)

  # Stat Cache Warmup
  discard execCmdEx("git -C " & quoteShell(strandDir) & " update-index --refresh")

  # Rift / CoW Vendoring Fast-Path
  for vdir in cfg.vendorDirs:
    let srcV = repoDir / vdir
    let dstV = strandDir / vdir
    if dirExists(srcV) and not dirExists(dstV):
      try:
        when defined(macosx):
          discard execCmdEx("cp -c -R " & quoteShell(srcV) & " " & quoteShell(dstV))
        else:
          discard execCmdEx("cp -a --reflink=auto " & quoteShell(srcV) & " " & quoteShell(dstV))
      except CatchableError:
        discard
      if not dirExists(dstV):
        try: copyDir(srcV, dstV)
        except CatchableError: discard

  # Python Virtual Environment Policy
  let parentVenv = repoDir / ".venv"
  let strandVenv = strandDir / ".venv"
  if dirExists(parentVenv) and not dirExists(strandVenv):
    if isVenvRelocatable(parentVenv):
      try:
        when defined(macosx):
          discard execCmdEx("cp -c -R " & quoteShell(parentVenv) & " " & quoteShell(strandVenv))
        else:
          discard execCmdEx("cp -a --reflink=auto " & quoteShell(parentVenv) & " " & quoteShell(strandVenv))
      except CatchableError:
        discard
      if not dirExists(strandVenv):
        try: copyDir(parentVenv, strandVenv)
        except CatchableError: discard
    elif cfg.venvPolicy == "recreate":
      if findExe("uv").len > 0:
        try:
          discard execCmdEx("UV_VENV_RELOCATABLE=1 uv venv " & quoteShell(strandVenv))
        except CatchableError:
          discard

  # Non-Destructive .envrc Setup
  let envrcPath = strandDir / ".envrc"
  let (trackOut, trackCode) = execCmdEx("git -C " & quoteShell(repoDir) & " ls-files --error-unmatch .envrc")
  let isEnvrcTracked = (trackCode == 0)

  if isEnvrcTracked:
    # If .envrc is tracked in the canonical repository, do not overwrite it with synthesized wrapper.
    # Ensure any existing source_env self-reference inside an already tracked .envrc is guarded if present.
    discard
  else:
    var envrcLines: seq[string] = @[]
    if fileExists(repoDir / ".envrc"):
      # Guard source_env against self-recursion: never source self if strand .envrc is identical or woven into repoDir
      envrcLines.add("[ -f " & quoteShell(repoDir / ".envrc") & " ] && [ ! \"$PWD/.envrc\" -ef " & quoteShell(repoDir / ".envrc") & " ] && source_env " & quoteShell(repoDir / ".envrc"))
    envrcLines.add("export PROJECT_ROOT=\"$(git rev-parse --show-toplevel 2>/dev/null || pwd)\"")
    envrcLines.add("export CACHE_ROOT=\"${XDG_CACHE_HOME:-$HOME/.cache}/dev-workspaces/$(basename \"$PROJECT_ROOT\")\"")
    envrcLines.add("mkdir -p \"$CACHE_ROOT\"")
    if cfg.cacheEnabled:
      let shimDir = getCcacheShimDir()
      when defined(posix):
        if cfg.cacheCcache != "off" and findExe("ccache").len > 0:
          discard ensureCcacheShims(shimDir)
      let prefixFlag = resolvePrefixMapFlag(cfg.cachePrefixMap)
      if cfg.cacheCcache != "off":
        envrcLines.add("if command -v ccache >/dev/null 2>&1; then")
        envrcLines.add("    export CCACHE_BASEDIR=\"$PROJECT_ROOT\"")
        envrcLines.add("    export CCACHE_NOHASHDIR=1")
        envrcLines.add("    export CMAKE_C_COMPILER_LAUNCHER=ccache")
        envrcLines.add("    export CMAKE_CXX_COMPILER_LAUNCHER=ccache")
        envrcLines.add("    export VINE_CCACHE_BIN=\"$(command -v ccache)\"")
        envrcLines.add("    export VINE_SRC_ROOT=\"$PROJECT_ROOT\"")
        envrcLines.add("    export VINE_SRC_REALROOT=\"$(cd \"$PROJECT_ROOT\" && pwd -P)\"")
        envrcLines.add("    export VINE_PREFIX_MAP_FLAG=" & quoteShell(prefixFlag))
        envrcLines.add("    VINE_SHIM_DIR=" & quoteShell(shimDir))
        envrcLines.add("    if [ -d \"$VINE_SHIM_DIR\" ]; then")
        envrcLines.add("        case \":$PATH:\" in *\":$VINE_SHIM_DIR:\"*) ;; *) export PATH=\"$VINE_SHIM_DIR:$PATH\" ;; esac")
        envrcLines.add("    fi")
        envrcLines.add("fi")
      if cfg.cacheSccache != "off":
        envrcLines.add("if [ -f \"$PROJECT_ROOT/Cargo.toml\" ]; then")
        envrcLines.add("    if command -v sccache >/dev/null 2>&1; then")
        envrcLines.add("        export RUSTC_WRAPPER=\"$(command -v sccache)\"")
        envrcLines.add("    else")
        envrcLines.add("        export CARGO_TARGET_DIR=\"$CACHE_ROOT/cargo-target\"")
        envrcLines.add("    fi")
        envrcLines.add("fi")
      else:
        envrcLines.add("[ -f \"$PROJECT_ROOT/Cargo.toml\" ] && export CARGO_TARGET_DIR=\"$CACHE_ROOT/cargo-target\"")
      if cfg.cacheGoTrimpath:
        envrcLines.add("if [ -f \"$PROJECT_ROOT/go.mod\" ] || [ -f \"$PROJECT_ROOT/go.work\" ]; then")
        envrcLines.add("    case \" ${GOFLAGS:-} \" in")
        envrcLines.add("        *\" -trimpath \"*|*\" -trimpath=\"*) ;;")
        envrcLines.add("        *) export GOFLAGS=\"${GOFLAGS:+$GOFLAGS }-trimpath\" ;;")
        envrcLines.add("    esac")
        envrcLines.add("fi")
      envrcLines.add("export UV_LINK_MODE=\"clone\"")
    writeFile(envrcPath, envrcLines.join("\n") & "\n")

    # Add .envrc to strand-local git exclude so 'git add -A' inside the strand never stages synthesized .envrc
    let (exOut, exCode) = execCmdEx("git -C " & quoteShell(strandDir) & " rev-parse --git-path info/exclude")
    if exCode == 0 and exOut.strip().len > 0:
      let excludeFile = if isAbsolute(exOut.strip()): exOut.strip() else: (strandDir / exOut.strip())
      try:
        var currentExclude = if fileExists(excludeFile): readFile(excludeFile) else: ""
        var hasEnvrc = false
        for line in currentExclude.splitLines():
          if line.strip() == ".envrc":
            hasEnvrc = true
            break
        if not hasEnvrc:
          if currentExclude.len > 0 and not currentExclude.endsWith("\n"):
            currentExclude.add("\n")
          currentExclude.add(".envrc\n")
          createDir(parentDir(excludeFile))
          writeFile(excludeFile, currentExclude)
      except CatchableError:
        discard

  if findExe("direnv").len > 0:
    try:
      discard execCmdEx("direnv allow " & quoteShell(strandDir))
    except CatchableError:
      discard

  # Initialize Strand Metadata (Pure Redis - Zero On-Disk JSON)
  let (bcOut, bcCode) = execCmdEx("git -C " & quoteShell(repoDir) & " rev-parse " & quoteShell(baseBranch))
  let baseCommit = if bcCode == 0 and bcOut.strip().len > 0: bcOut.strip() else: getHeadCommit(repoDir)
  let (mbOut, mbCode) = execCmdEx("git -C " & quoteShell(repoDir) & " merge-base " & quoteShell(baseBranch) & " " & quoteShell(cfg.primaryBranch))
  let intendedMergeBase = if mbCode == 0 and mbOut.strip().len > 0: mbOut.strip() else: baseCommit
  let effectiveWorker = if workerParam.len > 0: workerParam
                        else: getEnv("RHIZO_AGENT_NAME", "")
  let effectiveOrch = if orchestratorParam.len > 0: orchestratorParam
                      elif createdByParam.len > 0: createdByParam
                      elif getEnv("GARDEN_ORCHESTRATOR", "").len > 0: getEnv("GARDEN_ORCHESTRATOR", "")
                      elif getEnv("RHIZO_ORCHESTRATOR", "").len > 0: getEnv("RHIZO_ORCHESTRATOR", "")
                      else: ""
  let effectiveCreatedBy = if createdByParam.len > 0: createdByParam
                           elif orchestratorParam.len > 0: orchestratorParam
                           elif getEnv("RHIZO_AGENT_NAME", "").len > 0: getEnv("RHIZO_AGENT_NAME", "")
                           else: effectiveOrch
  let machineId = getMachineId()

  # Register strand state in Redis (fail closed on validation / overlap errors)
  let canonicalStrandDir = canonicalizePath(strandDir)
  let createRes = createStrandRedis(
    strandId = taskId,
    project = projectName,
    strandPath = canonicalStrandDir,
    branch = branch,
    baseBranch = baseBranch,
    baseCommit = baseCommit,
    author = effectiveWorker,
    authorPubkey = effectiveWorker,
    orchestrator = effectiveOrch,
    canonicalRepo = repoDir,
    machineId = machineId,
    tool = toolUsed,
    parentBranch = baseBranch,
    intendedMergeBase = intendedMergeBase,
    createdBy = effectiveCreatedBy,
    ownedPaths = effectiveOwnPaths,
    sealedPaths = effectiveSealPaths,
    buildCommand = effectiveBuildCmd,
    seedId = seedIdParam,
    sharedPaths = effectiveSharedPaths,
    repoId = repoId
  )
  if createRes != nil and createRes.kind == JObject and createRes.hasKey("error"):
    let errText = createRes["error"].getStr("Redis strand registration failed")
    if toolUsed == "git-worktree":
      discard execCmdEx("git -C " & quoteShell(repoDir) & " worktree remove --force " & quoteShell(strandDir))
      discard execCmdEx("git -C " & quoteShell(repoDir) & " worktree prune")
      discard execCmdEx("git -C " & quoteShell(repoDir) & " branch -D " & quoteShell(branch))
    try: removeDir(workspacesBase)
    except CatchableError: discard
    var errObj = newJObject()
    errObj["status"] = if errText.contains("Ownership"): %"ownership_conflict" else: %"error"
    errObj["message"] = %errText
    return (errObj, if errText.contains("Ownership"): 9 else: 1)

  # Isolated Git Config per Strand / Worktree
  if toolUsed == "git-worktree":
    discard execCmdEx("git -C " & quoteShell(repoDir) & " config extensions.worktreeConfig true")
    discard execCmdEx("git -C " & quoteShell(strandDir) & " config --worktree vine.taskId " & quoteShell(taskId))
    discard execCmdEx("git -C " & quoteShell(strandDir) & " config --worktree vine.project " & quoteShell(projectName))
    discard execCmdEx("git -C " & quoteShell(strandDir) & " config --worktree vine.parentBranch " & quoteShell(effectiveParent))
  else:
    discard execCmdEx("git -C " & quoteShell(strandDir) & " config vine.taskId " & quoteShell(taskId))
    discard execCmdEx("git -C " & quoteShell(strandDir) & " config vine.project " & quoteShell(projectName))
    discard execCmdEx("git -C " & quoteShell(strandDir) & " config vine.parentBranch " & quoteShell(effectiveParent))

  var res = newJObject()
  res["status"] = %"created"
  res["task_id"] = %taskId
  res["project"] = %projectName
  res["strand_path"] = %canonicalStrandDir
  res["branch"] = %branch
  res["parent_branch"] = %baseBranch
  res["base_branch"] = %baseBranch
  res["base_commit"] = %baseCommit
  res["orig_base_commit"] = %baseCommit
  res["intended_merge_base"] = %intendedMergeBase
  res["worker"] = %effectiveWorker
  res["orchestrator"] = %effectiveOrch
  res["created_by"] = %effectiveCreatedBy
  res["machine_id"] = %machineId
  if repoId.len > 0:
    res["repo_id"] = %repoId
  res["tool"] = %toolUsed
  if effectiveOwnPaths.len > 0:
    res["owned_paths"] = %effectiveOwnPaths
  if effectiveSealPaths.len > 0:
    res["sealed_paths"] = %effectiveSealPaths
  if effectiveSharedPaths.len > 0:
    res["shared_paths"] = %effectiveSharedPaths
  if effectiveBuildCmd.len > 0:
    res["build_command"] = %effectiveBuildCmd
  if seedIdParam.len > 0:
    res["seed_id"] = %seedIdParam

  appendJournalEvent(
    event = "strand_created",
    project = projectName,
    taskId = taskId,
    seedId = seedIdParam,
    agent = effectiveWorker,
    summary = "Created strand " & taskId & " on branch " & branch & " from " & baseBranch,
    details = %*{
      "branch": branch,
      "parent_branch": baseBranch,
      "owned_paths": effectiveOwnPaths,
      "sealed_paths": effectiveSealPaths,
      "shared_paths": effectiveSharedPaths,
      "build_command": effectiveBuildCmd,
      "strand_path": canonicalStrandDir,
      "tool": toolUsed
    },
    metaAgents = [effectiveWorker, effectiveCreatedBy, effectiveOrch]
  )

  return (res, 0)

proc doStrandList*(repoDirParam: string = "", includeAll: bool = false, includeWoven: bool = false): JsonNode =
  let repoDir = if repoDirParam.len > 0: repoDirParam.normalizedPath else: getRepoRoot()
  let projectName = repoDir.splitPath.tail
  let workspacesBase = getWorkspacesBaseDir()

  let filterProj = if includeAll: "" else: projectName
  let redisResp = listStrandsRedis("", filterProj)
  var strands = newJArray()
  if redisResp != nil and redisResp.kind == JObject and redisResp.hasKey("strands"):
    let sNode = redisResp["strands"]
    if sNode.kind == JArray:
      for s in sNode:
        if not s.hasKey("status") and s.hasKey("state"):
          s["status"] = s["state"]
        let st = s.getOrDefault("state").getStr("").toUpperAscii()
        let sst = s.getOrDefault("status").getStr("").toUpperAscii()
        if not includeAll and not includeWoven and (st in ["WOVEN", "WEAVED", "MERGED", "CLOSED"] or sst in ["WOVEN", "WEAVED", "MERGED", "CLOSED"]):
          continue
        strands.add(s)
    elif sNode.kind == JObject:
      for _, s in sNode:
        if not s.hasKey("status") and s.hasKey("state"):
          s["status"] = s["state"]
        let st = s.getOrDefault("state").getStr("").toUpperAscii()
        let sst = s.getOrDefault("status").getStr("").toUpperAscii()
        if not includeAll and not includeWoven and (st in ["WOVEN", "WEAVED", "MERGED", "CLOSED"] or sst in ["WOVEN", "WEAVED", "MERGED", "CLOSED"]):
          continue
        strands.add(s)

  var res = newJObject()
  res["project"] = %projectName
  res["count"] = %(strands.len)
  res["strands"] = strands
  return res

proc formatActiveStrandsHelp*(subcommand: string, repoDirParam: string = ""): string =
  var msg = "Error: Cannot run vine " & subcommand & " directly on canonical trunk without a target task ID.\n"
  let listData = doStrandList(repoDirParam, includeAll = false)
  if listData.hasKey("strands") and listData["strands"].kind == JArray and listData["strands"].len > 0:
    msg.add("Active strands:\n")
    for s in listData["strands"]:
      let tid = s.getOrDefault("task_id").getStr(s.getOrDefault("id").getStr(""))
      let st = s.getOrDefault("status").getStr(s.getOrDefault("state").getStr("UNKNOWN"))
      let p = s.getOrDefault("strand_path").getStr("")
      msg.add("  - " & tid & " [" & st & "] (" & p & ")\n")
  else:
    msg.add("Active strands: (none)\n")
  case subcommand
  of "submit":
    msg.add("Usage: vine submit <task_id> --author <agent_id> [--commit \"<msg>\"]")
  of "weave":
    msg.add("Usage: vine weave <task_id> [--base <ref>]")
  of "gate":
    msg.add("Usage: vine gate <task_id> [options]")
  else:
    msg.add("Usage: vine " & subcommand & " <task_id> [options]")
  return msg

const GenericRoles* = [
  "implementer", "auditor", "architect", "orchestrator", "worker",
  "builder", "reviewer", "lead", "agent", "default", "eek"
]

proc validateAgentId*(agentId: string, allowRoleId: bool = false): tuple[valid: bool, error: string] =
  if allowRoleId or getEnv("VINE_ALLOW_ROLE_IDS", "") == "1":
    return (true, "")
  let lower = agentId.toLowerAscii.strip()
  if lower.len == 0:
    return (false, "Error: Missing required agent ID.")
  if lower in GenericRoles or
     lower.endsWith("-implementer") or
     lower.endsWith("-architect") or
     lower.endsWith("-orchestrator"):
    return (false, "Error: ERR_ROLE_AS_ID: '" & agentId & "' is a role name, not a unique agent_id! Pass your session's unique codename ID (allocated via 'rhizo name', e.g. 'rhizo-sequoia'), never a role title like implementer or auditor.")
  return (true, "")

proc resolveStrandAuthor*(explicitAuthor: string = "", strandDir: string = "", manifest: JsonNode = nil): string =
  if explicitAuthor.len > 0:
    return explicitAuthor
  let rhizoAgentId = getEnv("RHIZO_AGENT_ID", "").strip()
  if rhizoAgentId.len > 0:
    return rhizoAgentId
  let rhizoAgent = getEnv("RHIZO_AGENT_NAME", "").strip()
  if rhizoAgent.len > 0:
    return rhizoAgent
  let sessionAgent = resolveSessionAgent()
  if sessionAgent.len > 0:
    return sessionAgent
  if strandDir.len > 0:
    let (wOut, wCode) = execCmdEx("git -C " & quoteShell(strandDir) & " config vine.worker")
    if wCode == 0 and wOut.strip().len > 0:
      return wOut.strip()
  if manifest != nil:
    if manifest.hasKey("worker_name") and manifest["worker_name"].getStr.len > 0:
      return manifest["worker_name"].getStr
    if manifest.hasKey("author") and manifest["author"].getStr.len > 0:
      return manifest["author"].getStr
    if manifest.hasKey("worker") and manifest["worker"].getStr.len > 0:
      return manifest["worker"].getStr
  return ""

proc resolveStrandAuditor*(explicitAuditor: string = ""): string =
  if explicitAuditor.len > 0:
    return explicitAuditor
  let rhizoAgentId = getEnv("RHIZO_AGENT_ID", "").strip()
  if rhizoAgentId.len > 0:
    return rhizoAgentId
  let rhizoAgent = getEnv("RHIZO_AGENT_NAME", "").strip()
  if rhizoAgent.len > 0:
    return rhizoAgent
  let sessionAgent = resolveSessionAgent()
  if sessionAgent.len > 0:
    return sessionAgent
  return ""


proc doStrandOwn*(
  taskIdParam: string,
  addPaths: seq[string] = @[],
  removePaths: seq[string] = @[],
  setPaths: seq[string] = @[],
  useSet: bool = false,
  repoDirParam: string = ""
): tuple[output: JsonNode, exitCode: int] =
  let tidInput = taskIdParam.strip()
  if tidInput.len == 0 or tidInput.startsWith("-"):
    return (%*{
      "status": "error",
      "error": "Invalid task ID: '" & taskIdParam & "'."
    }, 1)

  let strand = getStrandRedis(tidInput)
  if strand == nil or strand.kind != JObject or strand.hasKey("error") or
     (not strand.hasKey("id") and not strand.hasKey("task_id")):
    return (%*{
      "status": "not_found",
      "task_id": tidInput,
      "error": "Strand '" & tidInput & "' not found"
    }, 1)

  let taskId = strand.getOrDefault("id").getStr(strand.getOrDefault("task_id").getStr(tidInput))
  let currentState = strand.getOrDefault("state").getStr(strand.getOrDefault("status").getStr(""))
  let currentOwned = parseJsonStringList(strand, "owned_paths")

  if currentState.toUpperAscii in ["WOVEN", "MERGED", "WEAVED", "CLOSED", "ABANDONED"]:
    return (%*{
      "status": "inactive",
      "task_id": taskId,
      "state": currentState,
      "error": "Cannot update ownership on inactive strand '" & taskId & "' (state: " & currentState & ")"
    }, 1)

  if not useSet and addPaths.len == 0 and removePaths.len == 0:
    return (%*{
      "status": "ok",
      "task_id": taskId,
      "owned_paths": currentOwned,
      "state": currentState
    }, 0)

  let strandCanon = strand.getOrDefault("canonical_repo").getStr("")
  let canonRepo = if strandCanon.len > 0 and dirExists(strandCanon): strandCanon
                  elif repoDirParam.len > 0: repoDirParam.normalizedPath
                  else: getCurrentDir()
  let projectName = strand.getOrDefault("project").getStr(canonRepo.splitPath.tail)
  let parentBranch = strand.getOrDefault("parent_branch").getStr(strand.getOrDefault("base_branch").getStr("main"))
  let cfg = loadVineConfig(startDir = canonRepo)

  let repoSharedParsed = parsePatternList(canonRepo, cfg.sharedPaths)
  if not repoSharedParsed.ok:
    return (%*{
      "status": "error",
      "task_id": taskId,
      "error": "Invalid [ownership].shared_paths pattern: " & repoSharedParsed.err
    }, 9)
  let repoSharedPaths = repoSharedParsed.patterns

  let strandSharedParsed = parsePatternList(canonRepo, parseJsonStringList(strand, "shared_paths"))
  let effectiveSharedPaths = (if strandSharedParsed.ok: strandSharedParsed.patterns else: @[]) & repoSharedPaths

  let currentParsed = parsePatternList(canonRepo, currentOwned)
  let baseOwned = if currentParsed.ok: currentParsed.patterns else: currentOwned

  var nextOwned: seq[string] = @[]
  if useSet:
    let setParsed = parsePatternList(canonRepo, setPaths)
    if not setParsed.ok:
      return (%*{
        "status": "error",
        "task_id": taskId,
        "error": "Invalid --set path pattern: " & setParsed.err
      }, 9)
    nextOwned = setParsed.patterns
  else:
    let addParsed = parsePatternList(canonRepo, addPaths)
    if not addParsed.ok:
      return (%*{
        "status": "error",
        "task_id": taskId,
        "error": "Invalid --add path pattern: " & addParsed.err
      }, 9)
    let remParsed = parsePatternList(canonRepo, removePaths)
    if not remParsed.ok:
      return (%*{
        "status": "error",
        "task_id": taskId,
        "error": "Invalid --remove path pattern: " & remParsed.err
      }, 9)
    for p in baseOwned:
      if p notin remParsed.patterns and p notin nextOwned:
        nextOwned.add(p)
    for p in addParsed.patterns:
      if p notin nextOwned:
        nextOwned.add(p)

  if nextOwned.len > 0 and cfg.ownership.len > 0:
    let redisList = listStrandsRedis("", projectName)
    var activeById = initTable[string, JsonNode]()
    if redisList != nil and redisList.kind == JObject and redisList.hasKey("strands") and redisList["strands"].kind == JArray:
      for s in redisList["strands"]:
        let sid = s.getOrDefault("id").getStr(s.getOrDefault("task_id").getStr("")).toLowerAscii
        if sid.len > 0 and sid != taskId.toLowerAscii:
          activeById[sid] = s
    for otherTask, otherRawPats in cfg.ownership:
      let otherLow = otherTask.toLowerAscii
      if otherLow == taskId.toLowerAscii: continue
      if activeById.hasKey(otherLow):
        let sib = activeById[otherLow]
        let sst = sib.getOrDefault("state").getStr(sib.getOrDefault("status").getStr("")).toUpperAscii
        if sst in ["WOVEN", "MERGED", "WEAVED", "CLOSED", "ABANDONED"]: continue
        let sibParent = sib.getOrDefault("parent_branch").getStr(sib.getOrDefault("base_branch").getStr("main"))
        if sibParent != parentBranch: continue
      let otherParsed = parsePatternList(canonRepo, otherRawPats)
      if not otherParsed.ok:
        return (%*{
          "status": "error",
          "task_id": taskId,
          "error": "Invalid [ownership] config for '" & otherTask & "': " & otherParsed.err
        }, 1)
      for p1 in nextOwned:
        for p2 in otherParsed.patterns:
          if patternsOverlap(p1, p2):
            let overlapShared = (patternCoveredByList(p1, effectiveSharedPaths) and patternCoveredByList(p1, repoSharedPaths)) or
                                (patternCoveredByList(p2, effectiveSharedPaths) and patternCoveredByList(p2, repoSharedPaths))
            if not overlapShared:
              return (%*{
                "status": "ownership_conflict",
                "task_id": taskId,
                "error": "Ownership conflict against vine.toml [ownership] entry '" & otherTask & "': '" & p1 & "' overlaps '" & p2 & "'"
              }, 9)

  let updateRes = updateOwnershipRedis(taskId, nextOwned, repoSharedPaths)
  if updateRes == nil or updateRes.kind != JObject or updateRes.hasKey("error"):
    let errText = if updateRes != nil and updateRes.kind == JObject:
                    updateRes.getOrDefault("error").getStr("Failed to update ownership in Redis")
                  else:
                    "Failed to update ownership in Redis"
    if errText.contains("Ownership overlap"):
      return (%*{
        "status": "ownership_conflict",
        "task_id": taskId,
        "error": errText
      }, 9)
    return (%*{
      "status": "error",
      "task_id": taskId,
      "error": errText
    }, 1)

  let newState = updateRes.getOrDefault("state").getStr(currentState)
  let tokensCleared = updateRes.getOrDefault("tokens_cleared").getBool(false)
  return (%*{
    "status": "updated",
    "task_id": taskId,
    "previous_owned_paths": currentOwned,
    "owned_paths": nextOwned,
    "state": newState,
    "tokens_cleared": tokensCleared
  }, 0)

proc doStrandPrune*(repoDirParam: string = "", maxAgeHours: float = 24.0, dryRun: bool = true, allMachines: bool = false, taskIdParam: string = ""): JsonNode =
  var pruned = newJArray()
  let nowEpoch = getRedisTimeUnix().float
  let localMachineId = getMachineId()

  proc computeAgeHours(item: JsonNode): float =
    let createdNode = item{"created_at"}
    let createdAt = if createdNode != nil and createdNode.kind == JInt: $createdNode.getBiggestInt()
                    elif createdNode != nil and createdNode.kind == JString: createdNode.getStr("")
                    else: ""
    result = 0.0
    try:
      if createdAt.len > 0:
        if createdAt.contains('T'):
          let dt = parse(createdAt, "yyyy-MM-dd'T'HH:mm:ss'Z'", utc())
          result = (nowEpoch - dt.toTime().toUnix().float) / 3600.0
        else:
          result = (nowEpoch - parseFloat(createdAt)) / 3600.0
    except CatchableError: discard

  proc executePruneItem(item: JsonNode, reason: string, isRemote: bool, ageHours: float): JsonNode =
    let path = item{"strand_path"}.getStr("")
    let taskId = item{"task_id"}.getStr(item{"id"}.getStr(""))
    let canonRepo = item{"canonical_repo"}.getStr("")
    let strandMachine = item{"machine_id"}.getStr("").strip()
    if not dryRun:
      if not isRemote and path.len > 0 and dirExists(path):
        if canonRepo.len > 0 and dirExists(canonRepo):
          discard execCmdEx("git -C " & quoteShell(canonRepo) & " worktree remove --force " & quoteShell(path))
          discard execCmdEx("git -C " & quoteShell(canonRepo) & " worktree prune")
        else:
          discard execCmdEx("git worktree remove --force " & quoteShell(path))
        if dirExists(path):
          try: removeDir(path)
          except CatchableError: discard
        if dirExists(path.parentDir()):
          try: removeDir(path.parentDir())
          except CatchableError: discard
      if taskId.len > 0:
        discard expireStrandReports(taskId, ReportTtlSeconds)
        discard pruneStrandRedis(taskId)
    var prunedItem = newJObject()
    prunedItem["strand_path"] = %path
    prunedItem["task_id"] = %taskId
    prunedItem["age_hours"] = %ageHours
    if strandMachine.len > 0:
      prunedItem["machine_id"] = %strandMachine
    if isRemote:
      prunedItem["remote_gc"] = %true
    prunedItem["reason"] = %reason
    return prunedItem

  if taskIdParam.strip().len > 0:
    let targetLow = taskIdParam.strip().toLowerAscii
    var targetItem: JsonNode = nil
    let direct = getStrandRedis(targetLow)
    if direct != nil and direct.kind == JObject and not direct.hasKey("error") and
       direct.getOrDefault("id").getStr(direct.getOrDefault("task_id").getStr("")).toLowerAscii == targetLow:
      targetItem = direct
    else:
      let listData = doStrandList(repoDirParam, includeAll = true, includeWoven = true)
      if listData.hasKey("strands") and listData["strands"].kind == JArray:
        for item in listData["strands"]:
          let tid = item{"task_id"}.getStr(item{"id"}.getStr("")).toLowerAscii
          if tid == targetLow:
            targetItem = item
            break
    if targetItem == nil:
      return %*{
        "dry_run": dryRun,
        "status": "not_found",
        "error": "Strand '" & taskIdParam.strip() & "' not found",
        "pruned_count": 0,
        "pruned": pruned
      }
    let taskId = targetItem{"task_id"}.getStr(targetItem{"id"}.getStr(""))
    let strandMachine = targetItem{"machine_id"}.getStr("").strip()
    let isRemote = strandMachine.len > 0 and strandMachine != localMachineId
    if isRemote and not allMachines:
      return %*{
        "dry_run": dryRun,
        "status": "remote_strand_blocked",
        "error": "Strand '" & taskId & "' belongs to remote host '" & strandMachine & "'; pass --all-machines for Redis-only GC.",
        "pruned_count": 0,
        "pruned": pruned
      }
    pruned.add(executePruneItem(targetItem, "targeted", isRemote, computeAgeHours(targetItem)))
    var res = newJObject()
    res["dry_run"] = %dryRun
    res["pruned_count"] = %(pruned.len)
    res["pruned"] = pruned
    return res

  let listData = doStrandList(repoDirParam, includeAll = false, includeWoven = true)
  for item in listData["strands"]:
    let status = item{"status"}.getStr(item{"state"}.getStr(""))
    let strandMachine = item{"machine_id"}.getStr("").strip()
    let isRemote = strandMachine.len > 0 and strandMachine != localMachineId
    if isRemote and not allMachines:
      continue
    let ageHours = computeAgeHours(item)
    let shouldPrune = (status in ["WEAVED", "WOVEN", "MERGED", "CLOSED"]) or (ageHours >= maxAgeHours)
    if shouldPrune:
      let reason = if status in ["WEAVED", "WOVEN", "MERGED", "CLOSED"]: status else: "expired"
      pruned.add(executePruneItem(item, reason, isRemote, ageHours))

  var res = newJObject()
  res["dry_run"] = %dryRun
  res["pruned_count"] = %(pruned.len)
  res["pruned"] = pruned
  return res

proc doStrandSync*(
  strandDirParam: string = "",
  baseRefParam: string = "",
  useRebase: bool = false,
  remoteParam: string = ""
): tuple[output: JsonNode, exitCode: int] =
  let strandDir = if strandDirParam.len > 0: strandDirParam.normalizedPath else: getCurrentDir()
  var manifest = findStrandManifest(strandDir)
  if manifest != nil and isRemoteStrand(manifest, manifest.getOrDefault("strand_path").getStr("")):
    return (remoteStrandError(manifest), 1)

  # Check working tree cleanliness (tracked changes or staged files, ignoring untracked metadata)
  let (_, dirtyCode) = execCmdEx("git -C " & quoteShell(strandDir) & " diff-index --quiet HEAD --")
  if dirtyCode != 0:
    var errObj = newJObject()
    errObj["status"] = %"dirty_working_tree"
    errObj["message"] = %"Working tree has uncommitted changes. Commit or stash them before syncing."
    return (errObj, 1)

  let branch = if manifest != nil and manifest.hasKey("branch"): manifest["branch"].getStr()
               else:
                 let (outp, code) = execCmdEx("git -C " & quoteShell(strandDir) & " rev-parse --abbrev-ref HEAD")
                 if code == 0: outp.strip() else: "HEAD"

  let baseBranch = if baseRefParam.len > 0: baseRefParam
                   elif manifest != nil and manifest.hasKey("parent_branch") and manifest["parent_branch"].getStr().len > 0: manifest["parent_branch"].getStr()
                   elif manifest != nil and manifest.hasKey("base_branch") and manifest["base_branch"].getStr().len > 0: manifest["base_branch"].getStr()
                   else:
                     let (pbOut, pbCode) = execCmdEx("git -C " & quoteShell(strandDir) & " config vine.parentBranch")
                     if pbCode == 0 and pbOut.strip().len > 0: pbOut.strip() else: "main"

  let projectName = if manifest != nil and manifest.hasKey("project"): manifest["project"].getStr()
                    else: strandDir.splitPath.tail

  let devBase = getProjectsBaseDir()
  let canonicalRepo = if manifest != nil and manifest.hasKey("canonical_repo") and dirExists(manifest["canonical_repo"].getStr()):
                        manifest["canonical_repo"].getStr()
                      elif dirExists(devBase / projectName):
                        devBase / projectName
                      else:
                        ""

  if canonicalRepo.len == 0 or not dirExists(canonicalRepo):
    var errObj = newJObject()
    errObj["status"] = %"error"
    errObj["message"] = %("Canonical repository not found for project: " & projectName)
    return (errObj, 1)

  let cfg = loadVineConfig(startDir = strandDir)
  let remoteName = resolveRemoteName(cfg, remoteParam)
  if hasGitRemote(canonicalRepo, remoteName):
    let bf = fetchBaseBranch(canonicalRepo, remoteName, baseBranch)
    if bf.ok:
      let (_, localRefCode) = execCmdEx("git -C " & quoteShell(canonicalRepo) & " rev-parse --verify --quiet " & quoteShell("refs/heads/" & baseBranch))
      if localRefCode == 0:
        let (_, isAncCode) = execCmdEx("git -C " & quoteShell(canonicalRepo) & " merge-base --is-ancestor " & quoteShell("refs/heads/" & baseBranch) & " " & quoteShell(bf.remoteTrackingRef))
        if isAncCode == 0:
          let (curCanonOut, curCanonCode) = execCmdEx("git -C " & quoteShell(canonicalRepo) & " rev-parse --abbrev-ref HEAD")
          let curCanonBranch = if curCanonCode == 0: curCanonOut.strip() else: ""
          if curCanonBranch == baseBranch:
            discard execCmdEx("git -C " & quoteShell(canonicalRepo) & " merge --ff-only " & quoteShell(bf.remoteTrackingRef))
          else:
            discard execCmdEx("git -C " & quoteShell(canonicalRepo) & " fetch . " & quoteShell(bf.remoteTrackingRef & ":refs/heads/" & baseBranch))

  let isWorktree = (manifest != nil and manifest.hasKey("tool") and manifest["tool"].getStr() == "git-worktree") or
                   (execCmdEx("git -C " & quoteShell(canonicalRepo) & " worktree list").output.replace('\\', '/').contains(strandDir.replace('\\', '/')))

  # If not a worktree (e.g. rift clone), fetch baseBranch from canonical repo into strand
  if not isWorktree:
    let fetchCmd = "git -C " & quoteShell(strandDir) & " fetch " & quoteShell(canonicalRepo) & " " & quoteShell(baseBranch & ":" & baseBranch)
    let (fOut, fCode) = execCmdEx(fetchCmd)
    if fCode != 0:
      var errObj = newJObject()
      errObj["status"] = %"fetch_failed"
      errObj["message"] = %("git fetch from canonical repo failed: " & fOut)
      return (errObj, fCode)

  # Check canonical repo HEAD of baseBranch
  let (baseCommitOut, baseCommitCode) = execCmdEx("git -C " & quoteShell(canonicalRepo) & " rev-parse " & quoteShell(baseBranch))
  let canonicalBaseCommit = if baseCommitCode == 0: baseCommitOut.strip() else: ""

  # Rebase or merge baseBranch into current branch
  let syncCmd = if useRebase:
                  "git -C " & quoteShell(strandDir) & " rebase " & quoteShell(baseBranch)
                else:
                  "git -C " & quoteShell(strandDir) & " merge --no-edit " & quoteShell(baseBranch)
  let (sOut, sCode) = execCmdEx(syncCmd)
  if sCode != 0:
    var conflictedFiles: seq[string] = @[]
    let (uOut, uCode) = execCmdEx("git -C " & quoteShell(strandDir) & " diff --name-only --diff-filter=U")
    if uCode == 0:
      for line in uOut.splitLines():
        let f = line.strip()
        if f.len > 0 and f notin conflictedFiles:
          conflictedFiles.add(f)
    var errObj = newJObject()
    errObj["status"] = %"conflict"
    errObj["mode"] = if useRebase: %"rebase" else: %"merge"
    errObj["base_branch"] = %baseBranch
    errObj["conflicted_files"] = %conflictedFiles
    errObj["message"] = %("Sync failed due to conflicts with " & baseBranch & ": " & sOut.strip())
    if useRebase:
      errObj["next_steps"] = % @[
        "Resolve the conflict markers in the conflicted file(s).",
        "Stage the resolved files with: git add <files>",
        "Continue the rebase with: git rebase --continue",
        "Re-run 'vine submit' to verify Key 2 and obtain a fresh Key 3 audit."
      ]
      errObj["remediation"] = %"Resolve conflicts, run 'git add <files>', run 'git rebase --continue', then run 'vine submit'."
    else:
      errObj["next_steps"] = % @[
        "Resolve the conflict markers in the conflicted file(s).",
        "Stage the resolved files with: git add <files>",
        "Complete the merge commit with: git commit --no-edit",
        "Re-run 'vine submit' to verify Key 2 and obtain a fresh Key 3 audit."
      ]
      errObj["remediation"] = %"Resolve conflicts, run 'git add <files>', run 'git commit --no-edit', then run 'vine submit'."
    return (errObj, sCode)

  let (mbOut, mbCode) = execCmdEx("git -C " & quoteShell(strandDir) & " merge-base " & quoteShell(baseBranch) & " HEAD")
  let newIntendedMergeBase = if mbCode == 0 and mbOut.strip().len > 0: mbOut.strip() else: canonicalBaseCommit

  # Update Redis base_commit / intended_merge_base via sync_base
  if manifest != nil and (manifest.hasKey("id") or manifest.hasKey("task_id")):
    let tid = manifest.getOrDefault("id").getStr(manifest.getOrDefault("task_id").getStr(""))
    if tid.len > 0 and canonicalBaseCommit.len > 0:
      let syncRes = syncBaseRedis(tid, canonicalBaseCommit, newIntendedMergeBase, newState = "SYNCED")
      if syncRes != nil and syncRes.kind == JObject and syncRes.hasKey("error"):
        var errObj = newJObject()
        errObj["status"] = %"error"
        errObj["message"] = %("Failed to update strand base_commit in Redis: " & syncRes["error"].getStr())
        return (errObj, 1)

  let origBaseCommit = if manifest != nil and manifest.hasKey("orig_base_commit") and manifest["orig_base_commit"].getStr().len > 0:
                         manifest["orig_base_commit"].getStr()
                       elif manifest != nil and manifest.hasKey("base_commit") and manifest["base_commit"].getStr().len > 0:
                         manifest["base_commit"].getStr()
                       else:
                         canonicalBaseCommit

  var res = newJObject()
  res["status"] = %"synced"
  res["branch"] = %branch
  res["base_branch"] = %baseBranch
  res["base_commit"] = %canonicalBaseCommit
  res["orig_base_commit"] = %origBaseCommit
  res["intended_merge_base"] = %newIntendedMergeBase
  res["strand_path"] = %strandDir
  res["mode"] = if useRebase: %"rebase" else: %"merge"
  return (res, 0)

proc findStrandManifest*(query: string = "", repoDirParam: string = ""): JsonNode =
  let q = query.strip()
  let machineId = getMachineId()

  # Tier 1: Explicit query (id, compound key, or path)
  if q.len > 0:
    let s = getStrandRedis(q)
    if s != nil and s.kind == JObject and (s.hasKey("id") or s.hasKey("task_id")):
      if not s.hasKey("status") and s.hasKey("state"): s["status"] = s["state"]
      return s

    if dirExists(q) or fileExists(q):
      let canPath = canonicalizePath(if dirExists(q): q else: q.parentDir())
      let byPath = resolveStrandByPathRedis(canPath, machineId)
      if byPath != nil and byPath.kind == JObject and (byPath.hasKey("id") or byPath.hasKey("task_id")):
        if not byPath.hasKey("status") and byPath.hasKey("state"): byPath["status"] = byPath["state"]
        return byPath
      let normPath = if dirExists(q): q.normalizedPath else: q.parentDir().normalizedPath
      if normPath != canPath:
        let byNorm = resolveStrandByPathRedis(normPath, machineId)
        if byNorm != nil and byNorm.kind == JObject and (byNorm.hasKey("id") or byNorm.hasKey("task_id")):
          if not byNorm.hasKey("status") and byNorm.hasKey("state"): byNorm["status"] = byNorm["state"]
          return byNorm

  # Tier 2: Check current branch convention (refs/heads/strand/<id> or strand/<id>)
  let targetDir = if q.len > 0 and dirExists(q): q.normalizedPath else: getCurrentDir()
  let (bOut, bCode) = execCmdEx("git -C " & quoteShell(targetDir) & " rev-parse --abbrev-ref HEAD")
  if bCode == 0:
    let br = bOut.strip()
    var candidateId = ""
    if br.startsWith("strand/"):
      candidateId = br[7..^1]
    elif br.startsWith("refs/heads/strand/"):
      candidateId = br[18..^1]
    if candidateId.len > 0:
      let s = getStrandRedis(candidateId)
      if s != nil and s.kind == JObject and (s.hasKey("id") or s.hasKey("task_id")):
        let sp = s.getOrDefault("strand_path").getStr("")
        let cr = s.getOrDefault("canonical_repo").getStr("")
        let canTarget = canonicalizePath(targetDir)
        let pathMatches = sp.len == 0 or canonicalizePath(sp) == canTarget or
                          canTarget.startsWith(canonicalizePath(sp) & "/") or
                          (cr.len > 0 and canonicalizePath(cr) == canTarget)
        if pathMatches:
          if not s.hasKey("status") and s.hasKey("state"): s["status"] = s["state"]
          return s

  # Tier 3: Isolated git config (vine.taskId)
  let (cfgOut, cfgCode) = execCmdEx("git -C " & quoteShell(targetDir) & " config vine.taskId")
  if cfgCode == 0 and cfgOut.strip().len > 0:
    let s = getStrandRedis(cfgOut.strip())
    if s != nil and s.kind == JObject and (s.hasKey("id") or s.hasKey("task_id")):
      if not s.hasKey("status") and s.hasKey("state"): s["status"] = s["state"]
      return s

  # Tier 4: Reverse path index of git toplevel or cwd
  let (topOut, topCode) = execCmdEx("git -C " & quoteShell(targetDir) & " rev-parse --show-toplevel")
  let toplevel = if topCode == 0 and topOut.strip().len > 0: topOut.strip() else: targetDir
  let pathStrand = resolveStrandByPathRedis(toplevel, machineId)
  if pathStrand != nil and pathStrand.kind == JObject and (pathStrand.hasKey("id") or pathStrand.hasKey("task_id")):
    if not pathStrand.hasKey("status") and pathStrand.hasKey("state"): pathStrand["status"] = pathStrand["state"]
    return pathStrand

  # Tier 5: Search list of strands by ID or branch
  if q.len > 0:
    let qNorm = q.toLowerAscii
    let qBare = if qNorm.startsWith("strand/"): qNorm[7..^1]
                elif qNorm.startsWith("refs/heads/strand/"): qNorm[18..^1]
                elif qNorm.startsWith("refs/heads/"): qNorm[11..^1]
                else: qNorm
    let listData = doStrandList(repoDirParam, includeAll = true)
    if listData.hasKey("strands"):
      for s in listData["strands"]:
        let tid = s.getOrDefault("task_id").getStr(s.getOrDefault("id").getStr("")).toLowerAscii
        let br = s.getOrDefault("branch").getStr("").toLowerAscii
        let sPath = s.getOrDefault("strand_path").getStr("").toLowerAscii
        let brBare = if br.startsWith("strand/"): br[7..^1] else: br

        if tid == qNorm or tid == qBare or br == qNorm or brBare == qBare:
          if not s.hasKey("status") and s.hasKey("state"): s["status"] = s["state"]
          return s
        if sPath == qNorm or sPath.endsWith("/" & qBare) or sPath.endsWith("/" & qNorm):
          if not s.hasKey("status") and s.hasKey("state"): s["status"] = s["state"]
          return s

  return nil

proc doStrandStatus*(strandDirOrId: string = ""): tuple[status: JsonNode, exitCode: int] =
  var strandDir = ""
  var manifest: JsonNode = nil

  if strandDirOrId.len > 0:
    let found = findStrandManifest(strandDirOrId)
    if found != nil and found.hasKey("strand_path") and dirExists(found["strand_path"].getStr):
      strandDir = found["strand_path"].getStr.normalizedPath
      manifest = found
    elif found != nil:
      manifest = found
      strandDir = if found.hasKey("strand_path"): found["strand_path"].getStr else: ""
    elif dirExists(strandDirOrId):
      strandDir = strandDirOrId.normalizedPath
    else:
      var errObj = newJObject()
      errObj["status"] = %"error"
      errObj["message"] = %("Strand not found for identifier: " & strandDirOrId)
      return (errObj, 1)
  else:
    strandDir = getCurrentDir()

  if manifest == nil:
    manifest = findStrandManifest(strandDir)

  let taskId = if manifest != nil and manifest.hasKey("task_id"): manifest["task_id"].getStr
               elif manifest != nil and manifest.hasKey("id"): manifest["id"].getStr
               else: strandDir.splitPath.tail
  let project = if manifest != nil and manifest.hasKey("project"): manifest["project"].getStr else: ""
  let remoteFlag = isRemoteStrand(manifest, strandDir)
  let strandBranch = if manifest != nil and manifest.hasKey("branch"): manifest["branch"].getStr
                     elif remoteFlag: "HEAD"
                     else:
                       let (bOut, bCode) = execCmdEx("git -C " & quoteShell(strandDir) & " rev-parse --abbrev-ref HEAD")
                       if bCode == 0: bOut.strip() else: "HEAD"
  let baseBranch = if manifest != nil and manifest.hasKey("base_branch"): manifest["base_branch"].getStr else: "main"
  let parentBranch = if manifest != nil and manifest.hasKey("parent_branch"): manifest["parent_branch"].getStr else: baseBranch
  let baseCommit = if manifest != nil and manifest.hasKey("base_commit"): manifest["base_commit"].getStr else: ""
  let origBaseCommit = if manifest != nil and manifest.hasKey("orig_base_commit") and manifest["orig_base_commit"].getStr().len > 0:
                         manifest["orig_base_commit"].getStr()
                       else:
                         baseCommit
  let intendedMergeBase = if manifest != nil and manifest.hasKey("intended_merge_base"): manifest["intended_merge_base"].getStr else: baseCommit
  let storedStatus = if manifest != nil and manifest.hasKey("status"): manifest["status"].getStr
                     elif manifest != nil and manifest.hasKey("state"): manifest["state"].getStr
                     else: "IN_PROGRESS"
  let tool = if manifest != nil and manifest.hasKey("tool"): manifest["tool"].getStr else: "git-worktree"

  var commitsAhead = 0
  var commitsBehind = 0
  var dirtyFiles = newJArray()
  if not remoteFlag:
    let (aheadOut, aheadCode) = execCmdEx("git -C " & quoteShell(strandDir) & " rev-list --count " & quoteShell(parentBranch) & ".." & quoteShell(strandBranch))
    if aheadCode == 0:
      try: commitsAhead = parseInt(aheadOut.strip())
      except CatchableError: discard

    let (behindOut, behindCode) = execCmdEx("git -C " & quoteShell(strandDir) & " rev-list --count " & quoteShell(strandBranch) & ".." & quoteShell(parentBranch))
    if behindCode == 0:
      try: commitsBehind = parseInt(behindOut.strip())
      except CatchableError: discard

    let (stOut, stCode) = execCmdEx("git -C " & quoteShell(strandDir) & " status --porcelain")
    if stCode == 0:
      for line in stOut.splitLines():
        if line.len >= 3:
          let filePath = line[3..^1].strip()
          let topDir = if filePath.contains('/'): filePath.split('/')[0] else: filePath
          let fn = extractFilename(filePath)
          if filePath in [".envrc", ".venv", ".git"] or topDir in ["deps", "nimbledeps", "vendor", "node_modules", ".zig-cache", ".venv"]:
            continue
          if fn == ".DS_Store" or filePath.endsWith(".DS_Store"):
            continue
          if line.startsWith("?? "):
            if fn.endsWith(".kicad_prl") or fn.endsWith("-bak") or fn.endsWith(".lck") or
               fn.endsWith(".lock") or fn.endsWith(".tmp") or fn.endsWith(".swp") or
               fn.endsWith("~"):
              continue
          dirtyFiles.add(%line.strip())

  var lifecycleState = "IN_PROGRESS"
  if storedStatus in ["MERGED", "WEAVED", "WOVEN", "CLOSED"]:
    lifecycleState = "MERGED"
  elif storedStatus == "ABANDONED":
    lifecycleState = "ABANDONED"
  elif storedStatus == "GATE_EVALUATING":
    lifecycleState = "GATE_EVALUATING"
  elif storedStatus == "CONFLICTED":
    lifecycleState = "CONFLICTED"
  elif storedStatus == "GATE_FAILED":
    lifecycleState = "GATE_FAILED"
  elif storedStatus == "AUDIT_REJECTED" or storedStatus == "REJECTED":
    lifecycleState = "AUDIT_REJECTED"
  elif storedStatus == "READY_FOR_AUDIT" or storedStatus == "SUBMITTED":
    if dirtyFiles.len > 0:
      lifecycleState = "IN_PROGRESS"
    else:
      lifecycleState = "READY_FOR_AUDIT"
  elif storedStatus in ["AUDIT_RATIFIED", "RATIFIED"]:
    if dirtyFiles.len > 0:
      lifecycleState = "IN_PROGRESS"
    else:
      lifecycleState = "AUDIT_RATIFIED"
  elif storedStatus in ["READY_FOR_WEAVE", "GATE_PASSED"]:
    if dirtyFiles.len > 0:
      lifecycleState = "IN_PROGRESS"
    else:
      lifecycleState = "GATE_PASSED"
  elif storedStatus == "PROVISIONED" and commitsAhead == 0 and dirtyFiles.len == 0:
    lifecycleState = "PROVISIONED"
  else:
    lifecycleState = "IN_PROGRESS"

  var res = newJObject()
  res["task_id"] = %taskId
  res["project"] = %project
  res["strand_path"] = %strandDir
  res["branch"] = %strandBranch
  res["parent_branch"] = %parentBranch
  res["base_branch"] = %baseBranch
  res["base_commit"] = %baseCommit
  res["orig_base_commit"] = %origBaseCommit
  res["intended_merge_base"] = %intendedMergeBase
  res["lifecycle_state"] = %lifecycleState
  res["status"] = %lifecycleState
  res["stored_status"] = %storedStatus
  res["commits_ahead"] = %commitsAhead
  res["commits_behind"] = %commitsBehind
  res["dirty_count"] = %(dirtyFiles.len)
  res["dirty_files"] = dirtyFiles
  res["tool"] = %tool
  if manifest != nil:
    if manifest.hasKey("author"): res["author"] = manifest["author"]
    elif manifest.hasKey("worker_name"): res["author"] = manifest["worker_name"]
    if manifest.hasKey("auditor"): res["auditor"] = manifest["auditor"]
    if manifest.hasKey("audit_token"): res["audit_token"] = manifest["audit_token"]
    if manifest.hasKey("gate_token"): res["gate_token"] = manifest["gate_token"]
    if manifest.hasKey("merge_tree_sha"): res["merge_tree_sha"] = manifest["merge_tree_sha"]
    if manifest.hasKey("test_output_hash"): res["test_output_hash"] = manifest["test_output_hash"]
    if manifest.hasKey("rejection_reason"): res["rejection_reason"] = manifest["rejection_reason"]
    if manifest.hasKey("last_gate_error"): res["last_gate_error"] = manifest["last_gate_error"]
    if manifest.hasKey("is_skeleton"):
      let isSkel = manifest["is_skeleton"]
      res["is_skeleton"] = %(isSkel.kind == JBool and isSkel.getBool or isSkel.kind == JString and isSkel.getStr == "true")
    if manifest.hasKey("inspected_tree_sha"): res["inspected_tree_sha"] = manifest["inspected_tree_sha"]
    if manifest.hasKey("inspected_at"): res["inspected_at"] = manifest["inspected_at"]
    if manifest.hasKey("machine_id"): res["machine_id"] = manifest["machine_id"]
    if manifest.hasKey("repo_id") and manifest["repo_id"].getStr("").len > 0:
      res["repo_id"] = manifest["repo_id"]
    if remoteFlag:
      res["remote"] = %true
    let ownedP = parseJsonStringList(manifest, "owned_paths")
    if ownedP.len > 0: res["owned_paths"] = %ownedP
    let sealedP = parseJsonStringList(manifest, "sealed_paths")
    if sealedP.len > 0: res["sealed_paths"] = %sealedP
    let sharedP = parseJsonStringList(manifest, "shared_paths")
    if sharedP.len > 0: res["shared_paths"] = %sharedP
    if manifest.hasKey("build_command") and manifest["build_command"].getStr("").len > 0:
      res["build_command"] = manifest["build_command"]
    if manifest.hasKey("custom_test_used"):
      let ctu = manifest["custom_test_used"]
      res["custom_test_used"] = %(ctu.kind == JBool and ctu.getBool or ctu.kind == JString and ctu.getStr == "true")

  return (res, 0)

proc collectStrandTouchedFiles*(sPath, diffRef, branch: string): seq[string] =
  if sPath.len == 0 or not dirExists(sPath):
    return @[]
  var touchedFiles = initHashSet[string]()
  if diffRef.len > 0 and branch.len > 0:
    let (dOut, dCode) = execCmdEx("git -C " & quoteShell(sPath) & " diff --name-only " & quoteShell(diffRef) & "..." & quoteShell(branch))
    if dCode == 0:
      for f in dOut.splitLines():
        let tf = normalizeRelPath(f)
        if tf.len > 0: touchedFiles.incl(tf)

  let (sOut, sCode) = execCmdEx("git -C " & quoteShell(sPath) & " diff --name-only HEAD")
  if sCode == 0:
    for f in sOut.splitLines():
      let tf = normalizeRelPath(f)
      if tf.len > 0: touchedFiles.incl(tf)

  let (uOut, uCode) = execCmdEx("git -C " & quoteShell(sPath) & " status --porcelain")
  if uCode == 0:
    for line in uOut.splitLines():
      if line.len >= 3:
        let f = normalizeRelPath(line[3..^1].strip())
        if f.len > 0 and f notin [".envrc", ".venv", ".git"] and not f.startsWith(".rhizo"):
          touchedFiles.incl(f)

  for f in touchedFiles:
    result.add(f)
  result.sort()

proc doStrandCollisions*(repoDirParam: string = ""): JsonNode =
  let repoDir = if repoDirParam.len > 0: repoDirParam.normalizedPath else: getRepoRoot()
  let projectName = repoDir.splitPath.tail
  let cfg = loadVineConfig(startDir = repoDir)
  let repoSharedParsed = parsePatternList(repoDir, cfg.sharedPaths)
  let repoSharedPaths = if repoSharedParsed.ok: repoSharedParsed.patterns else: cfg.sharedPaths
  let listData = doStrandList(repoDir, includeAll = false)
  let activeStrands = listData{"strands"}

  var fileToTaskIds = initTable[string, seq[string]]()
  var strandSharedByTask = initTable[string, seq[string]]()
  var strandFootprints = newJObject()

  for item in activeStrands:
    let status = item{"status"}.getStr("").toUpperAscii
    let lifecycleState = item{"lifecycle_state"}.getStr("").toUpperAscii
    if status in ["MERGED", "WEAVED", "WOVEN", "CLOSED", "ABANDONED"] or
       lifecycleState in ["MERGED", "WEAVED", "WOVEN", "CLOSED", "ABANDONED"]:
      continue

    let taskId = item{"task_id"}.getStr("")
    let sPath = item{"strand_path"}.getStr("")
    let branch = item{"branch"}.getStr("")
    let parentBranch = item{"parent_branch"}.getStr(item{"base_branch"}.getStr("main"))
    let baseCommit = item{"base_commit"}.getStr("")

    if not dirExists(sPath): continue

    let rawShared = parseJsonStringList(item, "shared_paths")
    let parsedShared = parsePatternList(repoDir, rawShared)
    strandSharedByTask[taskId] = if parsedShared.ok: parsedShared.patterns else: rawShared

    let diffRef = if parentBranch.len > 0: parentBranch else: baseCommit
    let sortedFiles = collectStrandTouchedFiles(sPath, diffRef, branch)

    var fpArr = newJArray()
    for f in sortedFiles:
      fpArr.add(%f)
      if not fileToTaskIds.hasKey(f):
        fileToTaskIds[f] = @[]
      fileToTaskIds[f].add(taskId)
    strandFootprints[taskId] = fpArr

  var sortedCollisionFiles: seq[string] = @[]
  for f, tids in fileToTaskIds:
    if tids.len > 1:
      sortedCollisionFiles.add(f)
  sortedCollisionFiles.sort()

  var collisions = newJArray()
  var sharedOverlaps = newJArray()
  for f in sortedCollisionFiles:
    let tids = fileToTaskIds[f]
    var cObj = newJObject()
    cObj["file"] = %f
    var strandsArr = newJArray()
    for tid in tids: strandsArr.add(%tid)
    cObj["strands"] = strandsArr
    cObj["count"] = %(tids.len)

    var isDeclaredShared = matchesAnyPattern(repoSharedPaths, f)
    if not isDeclaredShared:
      isDeclaredShared = true
      for tid in tids:
        if not matchesAnyPattern(strandSharedByTask.getOrDefault(tid), f):
          isDeclaredShared = false
          break

    if isDeclaredShared:
      sharedOverlaps.add(cObj)
    else:
      collisions.add(cObj)

  var res = newJObject()
  res["project"] = %projectName
  res["active_strands"] = %(activeStrands.len)
  res["has_collisions"] = %(collisions.len > 0)
  res["collision_count"] = %(collisions.len)
  res["collisions"] = collisions
  res["has_shared_overlaps"] = %(sharedOverlaps.len > 0)
  res["shared_overlap_count"] = %(sharedOverlaps.len)
  res["shared_overlaps"] = sharedOverlaps
  res["strand_footprints"] = strandFootprints
  return res



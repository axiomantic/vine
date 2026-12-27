# Configuration reader for vine.toml and canonical path/pattern utilities.

import std/[os, strutils, tables, json]

when defined(inProcessTest):
  type CliExitError* = object of Defect
    exitCode*: int
  proc testQuit*(code: int = 0) {.noreturn.} =
    var e = newException(CliExitError, "CLI exit " & $code)
    e.exitCode = code
    raise e

type
  VineConfig* = object
    primaryBranch*: string
    venvPolicy*: string
    vendorDirs*: seq[string]
    testCommand*: string
    epicTestCommand*: string
    buildCommand*: string
    contractPrimitives*: seq[string]
    sealedPaths*: seq[string]
    sharedPaths*: seq[string]
    ownership*: Table[string, seq[string]]
    activeConfigFile*: string
    gateTimeout*: float
    allowNoChangelog*: bool
    allowDefeatDevices*: bool
    cacheEnabled*: bool
    cacheCcache*: string
    cachePrefixMap*: string
    cacheSccache*: string
    cacheGoTrimpath*: bool
    remoteName*: string

  BraidConfig* = VineConfig

proc effectiveContractMarkers*(cfg: VineConfig): seq[string] =
  result = @["UNIMPLEMENTED_CONTRACT"]
  for m in cfg.contractPrimitives:
    let clean = m.strip()
    if clean.len > 0 and clean notin result:
      result.add(clean)

proc unquote*(s: string): string =
  let t = s.strip()
  if (t.startsWith("\"") and t.endsWith("\"")) or (t.startsWith("'") and t.endsWith("'")):
    if t.len >= 2:
      return t[1 .. ^2]
  return t

proc canonicalizePath*(p: string): string =
  if p.len == 0: return ""
  try:
    if dirExists(p) or fileExists(p):
      return expandFilename(p).normalizedPath
  except CatchableError:
    discard
  return p.normalizedPath

proc parseStringList*(val: string): seq[string] =
  var s = val.strip()
  if s.startsWith("[") and s.endsWith("]"):
    s = s[1..^2].strip()
  if s.len == 0: return @[]
  for item in s.split(','):
    let clean = item.strip().unquote()
    if clean.len > 0:
      result.add(clean)

proc parseJsonStringList*(node: JsonNode, key: string): seq[string] =
  if node == nil or node.kind != JObject or not node.hasKey(key):
    return @[]
  let val = node[key]
  if val.kind == JArray:
    for item in val:
      if item.kind == JString:
        let s = item.getStr().strip()
        if s.len > 0: result.add(s)
  elif val.kind == JString:
    let raw = val.getStr().strip()
    if raw.len == 0: return @[]
    if raw.startsWith("[") and raw.endsWith("]"):
      try:
        let parsed = parseJson(raw)
        if parsed.kind == JArray:
          for item in parsed:
            if item.kind == JString:
              let s = item.getStr().strip()
              if s.len > 0: result.add(s)
          return result
      except CatchableError:
        discard
    return parseStringList(raw)

proc stripTomlComment(rawLine: string): string =
  var quoteChar = '\0'
  var escaped = false
  for c in rawLine:
    if escaped:
      result.add(c)
      escaped = false
      continue
    if quoteChar == '"' and c == '\\':
      result.add(c)
      escaped = true
      continue
    if quoteChar == '\0':
      if c == '"' or c == '\'':
        quoteChar = c
      elif c == '#':
        break
    elif c == quoteChar:
      quoteChar = '\0'
    result.add(c)
  result = result.strip()

proc hasUnclosedBracket(s: string): bool =
  var quoteChar = '\0'
  var escaped = false
  var depth = 0
  for c in s:
    if escaped:
      escaped = false
      continue
    if quoteChar == '"' and c == '\\':
      escaped = true
      continue
    if quoteChar == '\0':
      if c == '"' or c == '\'': quoteChar = c
      elif c == '[': inc depth
      elif c == ']': dec depth
    elif c == quoteChar:
      quoteChar = '\0'
  return depth > 0

proc parseSimpleToml*(content: string): Table[string, Table[string, string]] =
  result = initTable[string, Table[string, string]]()
  result[""] = initTable[string, string]()
  var curSection = ""
  var pendingKey = ""
  var pendingVal = ""

  for rawLine in content.splitLines():
    let cleanLine = stripTomlComment(rawLine)
    if cleanLine.len == 0: continue

    if pendingKey.len > 0:
      if pendingVal.len > 0: pendingVal.add(" ")
      pendingVal.add(cleanLine)
      if not hasUnclosedBracket(pendingVal):
        if not result.hasKey(curSection):
          result[curSection] = initTable[string, string]()
        result[curSection][pendingKey] = pendingVal.strip().unquote()
        pendingKey = ""
        pendingVal = ""
      continue

    if cleanLine.startsWith("[") and cleanLine.endsWith("]"):
      curSection = cleanLine[1 .. ^2].strip().toLowerAscii
      if not result.hasKey(curSection):
        result[curSection] = initTable[string, string]()
      continue

    let eqIdx = cleanLine.find('=')
    if eqIdx > 0:
      let key = cleanLine[0 ..< eqIdx].strip().unquote().toLowerAscii
      let rawVal = cleanLine[eqIdx + 1 .. ^1].strip()
      if rawVal.startsWith("[") and hasUnclosedBracket(rawVal):
        pendingKey = key
        pendingVal = rawVal
      else:
        if not result.hasKey(curSection):
          result[curSection] = initTable[string, string]()
        result[curSection][key] = rawVal.unquote()

proc normalizeRelPath*(rawPath: string): string =
  ## Normalizes a repository-relative path using '/' separators.
  ## Returns "" if the path is empty, absolute, or contains '..' traversal.
  var s = rawPath.strip().replace('\\', '/')
  if s.len == 0 or s.startsWith("/"):
    return ""
  when defined(windows):
    if s.len >= 2 and s[1] == ':':
      return ""
  while s.contains("//"):
    s = s.replace("//", "/")
  while s.startsWith("./"):
    s = s[2 .. ^1]
  if s == "." or s.len == 0:
    return ""
  let isDir = s.endsWith("/")
  if isDir:
    s = s[0 .. ^2]
    if s.len == 0: return ""
  let parts = s.split('/')
  var cleanParts: seq[string] = @[]
  for p in parts:
    if p.len == 0 or p == ".":
      continue
    if p == "..":
      return ""
    cleanParts.add(p)
  if cleanParts.len == 0:
    return ""
  result = cleanParts.join("/")
  if isDir:
    result.add("/")

proc normalizeRepoPattern*(repoDir, rawPat: string): tuple[ok: bool, pattern: string, err: string] =
  var s = rawPat.strip().replace('\\', '/')
  if s.len == 0:
    return (false, "", "Empty path pattern")
  if s.startsWith("/") or (when defined(windows): (s.len >= 2 and s[1] == ':') else: false):
    let canonRepo = canonicalizePath(repoDir).replace('\\', '/')
    let canonPat = canonicalizePath(s).replace('\\', '/')
    let cmpRepo = when defined(windows): canonRepo.toLowerAscii else: canonRepo
    let cmpPat = when defined(windows): canonPat.toLowerAscii else: canonPat
    if cmpRepo.len > 0 and (cmpPat == cmpRepo or cmpPat.startsWith(cmpRepo & "/")):
      if cmpPat == cmpRepo:
        return (false, "", "Ownership pattern cannot be repository root itself without glob")
      s = canonPat[(canonRepo.len + 1) .. ^1]
    else:
      return (false, "", "Path pattern '" & rawPat & "' is absolute or outside repository root")
  let norm = normalizeRelPath(s)
  if norm.len == 0:
    return (false, "", "Invalid or escaping path pattern: '" & rawPat & "'")
  if not norm.endsWith("/") and ('*' notin norm) and ('?' notin norm):
    if repoDir.len > 0 and dirExists(repoDir / norm) and not symlinkExists(repoDir / norm):
      return (true, norm & "/", "")
  return (true, norm, "")

proc parsePatternList*(repoDir: string, items: seq[string]): tuple[ok: bool, patterns: seq[string], err: string] =
  var res: seq[string] = @[]
  for rawItem in items:
    for part in rawItem.split(','):
      let clean = part.strip().unquote()
      if clean.len == 0: continue
      let nr = normalizeRepoPattern(repoDir, clean)
      if not nr.ok:
        return (false, @[], nr.err)
      if nr.pattern notin res:
        res.add(nr.pattern)
  return (true, res, "")

proc tokenizePattern*(rawPat: string): tuple[ok: bool, segs: seq[string]] =
  let norm = normalizeRelPath(rawPat)
  if norm.len == 0:
    return (false, @[])
  let isDir = norm.endsWith("/")
  let body = if isDir: norm[0 .. ^2] else: norm
  let rawSegs = body.split('/')
  var segs: seq[string] = @[]
  for seg in rawSegs:
    if seg == "**" and segs.len > 0 and segs[^1] == "**":
      continue
    segs.add(seg)
  if isDir:
    if segs.len > 0 and segs[^1] == "**":
      discard segs.pop()
    segs.add("*")
    segs.add("**")
  elif segs.len == 1 and segs[0] == "**":
    segs = @["*", "**"]
  elif segs.len >= 2 and segs[^1] == "**":
    # Trailing 'dir/**' requires at least one segment under 'dir'
    segs[^1] = "*"
    segs.add("**")
  return (true, segs)

proc segMatch(patSeg, textSeg: string): bool =
  let m = patSeg.len
  let n = textSeg.len
  var dp = newSeq[bool](n + 1)
  dp[0] = true
  for i in 1 .. m:
    var nextDp = newSeq[bool](n + 1)
    if patSeg[i - 1] == '*':
      nextDp[0] = dp[0]
      for j in 1 .. n:
        nextDp[j] = dp[j] or nextDp[j - 1]
    elif patSeg[i - 1] == '?':
      for j in 1 .. n:
        nextDp[j] = dp[j - 1]
    else:
      for j in 1 .. n:
        nextDp[j] = dp[j - 1] and (patSeg[i - 1] == textSeg[j - 1])
    dp = nextDp
  return dp[n]

proc segIntersect(segA, segB: string): bool =
  let m = segA.len
  let n = segB.len
  let stride = n + 1
  var memo = newSeq[int8]((m + 1) * stride)
  for k in 0 ..< memo.len: memo[k] = -1

  proc solve(i, j: int): bool =
    let idx = i * stride + j
    if memo[idx] != -1:
      return memo[idx] == 1
    var ans = false
    if i == m and j == n:
      ans = true
    elif i < m and segA[i] == '*':
      ans = solve(i + 1, j) or (j < n and solve(i, j + 1))
    elif j < n and segB[j] == '*':
      ans = solve(i, j + 1) or (i < m and solve(i + 1, j))
    elif i < m and j < n:
      if segA[i] == '?' or segB[j] == '?' or segA[i] == segB[j]:
        ans = solve(i + 1, j + 1)
    memo[idx] = if ans: 1'i8 else: 0'i8
    return ans

  return solve(0, 0)

proc matchPathPattern*(pattern, relPath: string): bool =
  let tok = tokenizePattern(pattern)
  if not tok.ok: return false
  let normPath = normalizeRelPath(relPath)
  if normPath.len == 0 or normPath.endsWith("/"):
    return false
  let pathSegs = normPath.split('/')
  let pSegs = tok.segs
  let m = pSegs.len
  let n = pathSegs.len
  let stride = n + 1
  var memo = newSeq[int8]((m + 1) * stride)
  for k in 0 ..< memo.len: memo[k] = -1

  proc solve(i, j: int): bool =
    let idx = i * stride + j
    if memo[idx] != -1:
      return memo[idx] == 1
    var ans = false
    if i == m and j == n:
      ans = true
    elif i < m and pSegs[i] == "**":
      ans = solve(i + 1, j) or (j < n and solve(i, j + 1))
    elif i < m and j < n and segMatch(pSegs[i], pathSegs[j]):
      ans = solve(i + 1, j + 1)
    memo[idx] = if ans: 1'i8 else: 0'i8
    return ans

  return solve(0, 0)

proc patternsOverlap*(patA, patB: string): bool =
  let tA = tokenizePattern(patA)
  let tB = tokenizePattern(patB)
  if not tA.ok or not tB.ok:
    return false
  let segsA = tA.segs
  let segsB = tB.segs
  let m = segsA.len
  let n = segsB.len
  let stride = n + 1
  var memo = newSeq[int8]((m + 1) * stride)
  for k in 0 ..< memo.len: memo[k] = -1

  proc solve(i, j: int): bool =
    let idx = i * stride + j
    if memo[idx] != -1:
      return memo[idx] == 1
    var ans = false
    if i == m and j == n:
      ans = true
    elif i < m and segsA[i] == "**":
      ans = solve(i + 1, j) or (j < n and solve(i, j + 1))
    elif j < n and segsB[j] == "**":
      ans = solve(i, j + 1) or (i < m and solve(i + 1, j))
    elif i < m and j < n and segIntersect(segsA[i], segsB[j]):
      ans = solve(i + 1, j + 1)
    memo[idx] = if ans: 1'i8 else: 0'i8
    return ans

  return solve(0, 0)

proc segSubset*(subSeg, superSeg: string): bool =
  ## Exact powerset-DFA inclusion check for two single-segment globs: L(subSeg) ⊆ L(superSeg).
  if superSeg == "*":
    return true
  if subSeg == superSeg:
    return true
  let m = subSeg.len
  let n = superSeg.len

  # Collect literal alphabet of superSeg plus one fresh sentinel byte representing arbitrary non-literal chars.
  var alphabet: seq[char] = @[]
  for ch in superSeg:
    if ch notin ['*', '?'] and ch notin alphabet:
      alphabet.add(ch)
  var sentinel = '\x01'
  while sentinel in alphabet or sentinel in ['*', '?']:
    sentinel = chr((ord(sentinel) + 1) mod 255 + 1)
  alphabet.add(sentinel)

  proc epsCloseSuper(rawStates: seq[bool]): seq[bool] =
    result = rawStates
    var changed = true
    while changed:
      changed = false
      for k in 0 ..< n:
        if result[k] and superSeg[k] == '*' and not result[k + 1]:
          result[k + 1] = true
          changed = true

  proc stepSuper(states: seq[bool], ch: char): seq[bool] =
    var nextRaw = newSeq[bool](n + 1)
    for k in 0 ..< n:
      if not states[k]: continue
      if superSeg[k] == '*':
        nextRaw[k] = true
      elif superSeg[k] == '?':
        nextRaw[k + 1] = true
      elif superSeg[k] == ch:
        nextRaw[k + 1] = true
    return epsCloseSuper(nextRaw)

  proc stateKey(i: int, st: seq[bool]): string =
    result = $i & ":"
    for b in st:
      result.add(if b: '1' else: '0')

  var initSt = newSeq[bool](n + 1)
  initSt[0] = true
  initSt = epsCloseSuper(initSt)

  var queue: seq[tuple[idx: int, st: seq[bool]]] = @[(0, initSt)]
  var visited = initTable[string, bool]()
  visited[stateKey(0, initSt)] = true
  var qHead = 0

  while qHead < queue.len:
    let cur = queue[qHead]
    inc qHead
    if visited.len > 4096:
      return false
    if cur.idx == m:
      if not cur.st[n]:
        return false
      continue

    let pCh = subSeg[cur.idx]
    if pCh == '*':
      let skipKey = stateKey(cur.idx + 1, cur.st)
      if not visited.hasKey(skipKey):
        visited[skipKey] = true
        queue.add((cur.idx + 1, cur.st))
      for ch in alphabet:
        let nextSt = stepSuper(cur.st, ch)
        let k = stateKey(cur.idx, nextSt)
        if not visited.hasKey(k):
          visited[k] = true
          queue.add((cur.idx, nextSt))
    elif pCh == '?':
      for ch in alphabet:
        let nextSt = stepSuper(cur.st, ch)
        let k = stateKey(cur.idx + 1, nextSt)
        if not visited.hasKey(k):
          visited[k] = true
          queue.add((cur.idx + 1, nextSt))
    else:
      let ch = if pCh in alphabet: pCh else: sentinel
      let nextSt = stepSuper(cur.st, ch)
      let k = stateKey(cur.idx + 1, nextSt)
      if not visited.hasKey(k):
        visited[k] = true
        queue.add((cur.idx + 1, nextSt))

  return true

proc patternSubset*(subPat, superPat: string): bool =
  ## Exact segment-aware powerset inclusion check: L(subPat) ⊆ L(superPat).
  let tA = tokenizePattern(subPat)
  let tB = tokenizePattern(superPat)
  if not tA.ok or not tB.ok:
    return false
  let segsA = tA.segs
  let segsB = tB.segs
  let m = segsA.len
  let n = segsB.len

  proc epsCloseB(rawStates: seq[bool]): seq[bool] =
    result = rawStates
    var changed = true
    while changed:
      changed = false
      for k in 0 ..< n:
        if result[k] and segsB[k] == "**" and not result[k + 1]:
          result[k + 1] = true
          changed = true

  proc stepBByConcrete(states: seq[bool], sampleSeg: string, forceNonSubsetMiss: bool = false): seq[bool] =
    var nextRaw = newSeq[bool](n + 1)
    for k in 0 ..< n:
      if not states[k]: continue
      if segsB[k] == "**":
        nextRaw[k] = true
      elif forceNonSubsetMiss:
        if segSubset(sampleSeg, segsB[k]):
          nextRaw[k + 1] = true
      else:
        if segMatch(segsB[k], sampleSeg):
          nextRaw[k + 1] = true
    return epsCloseB(nextRaw)

  proc stepBAnyNonStarStar(states: seq[bool], includeStar: bool = true): seq[bool] =
    var nextRaw = newSeq[bool](n + 1)
    for k in 0 ..< n:
      if not states[k]: continue
      if segsB[k] == "**":
        nextRaw[k] = true
      elif includeStar and segsB[k] == "*":
        nextRaw[k + 1] = true
    return epsCloseB(nextRaw)

  proc stateKey(i: int, st: seq[bool]): string =
    result = $i & ":"
    for b in st:
      result.add(if b: '1' else: '0')

  var initSt = newSeq[bool](n + 1)
  initSt[0] = true
  initSt = epsCloseB(initSt)

  var queue: seq[tuple[idx: int, st: seq[bool]]] = @[(0, initSt)]
  var visited = initTable[string, bool]()
  visited[stateKey(0, initSt)] = true
  var qHead = 0

  while qHead < queue.len:
    let cur = queue[qHead]
    inc qHead
    if visited.len > 4096:
      return false
    if cur.idx == m:
      if not cur.st[n]:
        return false
      continue

    let pSeg = segsA[cur.idx]
    if pSeg == "**":
      let skipKey = stateKey(cur.idx + 1, cur.st)
      if not visited.hasKey(skipKey):
        visited[skipKey] = true
        queue.add((cur.idx + 1, cur.st))
      # Worst-case non-wildcard segment misses all literal/single-glob segments in B unless B has ** or *
      let nextMissStar = stepBAnyNonStarStar(cur.st, includeStar = true)
      let kMiss = stateKey(cur.idx, nextMissStar)
      if not visited.hasKey(kMiss):
        visited[kMiss] = true
        queue.add((cur.idx, nextMissStar))
    else:
      # Worst-case word in L(pSeg): advances k only where segSubset(pSeg, segsB[k]) or ** holds.
      let nextWorst = stepBByConcrete(cur.st, pSeg, forceNonSubsetMiss = true)
      let kWorst = stateKey(cur.idx + 1, nextWorst)
      if not visited.hasKey(kWorst):
        visited[kWorst] = true
        queue.add((cur.idx + 1, nextWorst))

  return true

proc matchesAnyPattern*(patterns: seq[string], relPath: string): bool =
  for pat in patterns:
    if matchPathPattern(pat, relPath):
      return true
  return false

proc patternCoveredByList*(pat: string, patterns: seq[string]): bool =
  for sp in patterns:
    if pat == sp or patternSubset(pat, sp):
      return true
  return false

proc isPathInsideRoot(canonRepo, candidateAbs: string): bool =
  let cRepo = when defined(windows): canonRepo.replace('\\', '/').toLowerAscii else: canonRepo.replace('\\', '/')
  let cCand = when defined(windows): candidateAbs.replace('\\', '/').toLowerAscii else: candidateAbs.replace('\\', '/')
  return cCand == cRepo or cCand.startsWith(cRepo & "/")

proc validatePathContainment*(repoDir, relPath: string): tuple[ok: bool, realRel: string, isSymlink: bool, err: string] =
  let normRel = normalizeRelPath(relPath)
  if normRel.len == 0 or normRel.endsWith("/"):
    return (false, "", false, "Invalid repository-relative path: '" & relPath & "'")

  let canonRepoNative = canonicalizePath(repoDir)
  let canonRepo = canonRepoNative.replace('\\', '/')
  if canonRepo.len == 0 or not dirExists(canonRepoNative):
    return (false, "", false, "Repository root does not exist: " & repoDir)

  let fullPath = repoDir / normRel

  # Check every ancestor directory for symlink escape
  var curCheck = repoDir
  let segs = normRel.split('/')
  for i in 0 ..< segs.len - 1:
    curCheck = curCheck / segs[i]
    if symlinkExists(curCheck):
      try:
        let dirReal = expandFilename(curCheck).normalizedPath.replace('\\', '/')
        if not isPathInsideRoot(canonRepo, dirReal):
          return (false, "", true, "Directory symlink '" & segs[0..i].join("/") & "' escapes repository root ('" & dirReal & "')")
      except CatchableError:
        return (false, "", true, "Dangling directory symlink '" & segs[0..i].join("/") & "'")

  if symlinkExists(fullPath):
    try:
      let targetNative = expandFilename(fullPath).normalizedPath
      let targetReal = targetNative.replace('\\', '/')
      if not isPathInsideRoot(canonRepo, targetReal):
        return (false, "", true, "Symlink '" & normRel & "' escapes repository root ('" & targetReal & "')")
      let sameAsRoot = when defined(windows): targetReal.toLowerAscii == canonRepo.toLowerAscii else: targetReal == canonRepo
      if sameAsRoot:
        return (false, "", true, "Symlink '" & normRel & "' points to repository root directory")
      let realRel = normalizeRelPath(relativePath(targetNative, canonRepoNative))
      if realRel.len == 0:
        return (false, "", true, "Symlink '" & normRel & "' resolves outside valid relative path")
      return (true, realRel, true, "")
    except CatchableError:
      let rawTarget = try: expandSymlink(fullPath) except CatchableError: ""
      return (false, "", true, "Dangling or unresolvable symlink '" & normRel & "'" & (if rawTarget.len > 0: " -> '" & rawTarget & "'" else: ""))

  if fileExists(fullPath) or dirExists(fullPath):
    try:
      let parentNative = expandFilename(fullPath.parentDir()).normalizedPath
      let parentReal = parentNative.replace('\\', '/')
      if not isPathInsideRoot(canonRepo, parentReal):
        return (false, "", true, "Path '" & normRel & "' resolves outside repository root")
      let realAbsNative = (parentNative / extractFilename(fullPath)).normalizedPath
      let realRel = normalizeRelPath(relativePath(realAbsNative, canonRepoNative))
      if realRel.len == 0:
        return (false, "", true, "Path '" & normRel & "' resolves outside valid relative path")
      let pathChanged = when defined(windows): realRel.toLowerAscii != normRel.toLowerAscii else: realRel != normRel
      return (true, realRel, pathChanged, "")
    except CatchableError as e:
      return (false, "", false, "Failed to resolve path '" & normRel & "': " & e.msg)

  return (true, normRel, false, "")

proc findVineConfigPath*(startDir: string = getCurrentDir()): string =
  var cur = startDir
  while true:
    for candidate in ["vine.toml", ".vine.toml"]:
      let p = cur / candidate
      if fileExists(p):
        return p
    if dirExists(cur / ".git") or fileExists(cur / ".git"):
      break
    let parent = cur.parentDir()
    if parent == cur or parent.len == 0:
      break
    cur = parent
  return ""

proc findBraidConfigPath*(startDir: string = getCurrentDir()): string =
  findVineConfigPath(startDir)

proc getWorkspacesBaseDir*(): string =
  let envDir = getEnv("VINE_WORKSPACES_DIR", getEnv("VINE_WORKSPACES", ""))
  if envDir.len > 0:
    return envDir.normalizedPath
  return getHomeDir() / "Development" / "workspaces"

proc getProjectsBaseDir*(): string =
  let envDir = getEnv("VINE_PROJECTS_DIR", getEnv("VINE_DEV_DIR", ""))
  if envDir.len > 0:
    return envDir.normalizedPath
  return getHomeDir() / "Development"

proc loadVineConfig*(configPath: string = "", startDir: string = ""): VineConfig =
  result = VineConfig(
    primaryBranch: "main",
    venvPolicy: "prompt",
    vendorDirs: @["deps", "nimbledeps", "vendor", "node_modules", ".zig-cache"],
    testCommand: "",
    epicTestCommand: "",
    buildCommand: "",
    contractPrimitives: @[],
    sealedPaths: @[],
    sharedPaths: @[],
    ownership: initTable[string, seq[string]](),
    activeConfigFile: "",
    gateTimeout: 180.0,
    allowNoChangelog: false,
    allowDefeatDevices: false,
    cacheEnabled: true,
    cacheCcache: "auto",
    cachePrefixMap: "debug",
    cacheSccache: "auto",
    cacheGoTrimpath: true,
    remoteName: "origin"
  )

  let envConfig = getEnv("VINE_CONFIG", "")
  var path = ""
  if configPath.len > 0:
    if fileExists(configPath): path = configPath
  elif startDir.len > 0:
    let candidate = findVineConfigPath(startDir)
    if candidate.len > 0 and fileExists(candidate): path = candidate
  elif envConfig.len > 0 and fileExists(envConfig):
    path = envConfig
  else:
    let candidate = findVineConfigPath()
    if candidate.len > 0 and fileExists(candidate): path = candidate

  if path.len > 0 and fileExists(path):
    result.activeConfigFile = path
    let toml = parseSimpleToml(readFile(path))

    for secName, dict in toml:
      if secName == "ownership":
        for k, v in dict:
          let low = k.toLowerAscii.replace("-", "_")
          let pats = parseStringList(v)
          if low in ["shared_paths", "sharedpaths"]:
            if pats.len > 0:
              result.sharedPaths = pats
          elif pats.len > 0:
            result.ownership[k.toLowerAscii] = pats
        continue
      elif secName == "contracts":
        for k, v in dict:
          let low = k.toLowerAscii.replace("-", "_")
          case low
          of "build_command", "buildcommand":
            if v.len > 0: result.buildCommand = v
          of "primitives", "contract_primitives", "contractprimitives", "markers":
            if v.len > 0: result.contractPrimitives = parseStringList(v)
          of "sealed_paths", "sealedpaths", "sealed":
            if v.len > 0: result.sealedPaths = parseStringList(v)
          else:
            discard
        continue
      elif secName == "remote":
        for k, v in dict:
          let low = k.toLowerAscii.replace("-", "_")
          case low
          of "name", "remote_name", "remotename":
            let norm = v.strip()
            if norm.len > 0:
              result.remoteName = norm
          else:
            discard
        continue
      elif secName == "cache":
        for k, v in dict:
          let low = k.toLowerAscii.replace("-", "_")
          case low
          of "enabled":
            result.cacheEnabled = v.toLowerAscii in ["true", "1", "yes"]
          of "ccache":
            let norm = v.strip().toLowerAscii
            if norm in ["auto", "off"]:
              result.cacheCcache = norm
          of "prefix_map", "prefixmap":
            let norm = v.strip().toLowerAscii
            if norm in ["debug", "file", "off"]:
              result.cachePrefixMap = norm
          of "sccache":
            let norm = v.strip().toLowerAscii
            if norm in ["auto", "off"]:
              result.cacheSccache = norm
          of "go_trimpath", "gotrimpath":
            let norm = v.strip().toLowerAscii
            if norm in ["true", "1", "yes", "on", "auto"]:
              result.cacheGoTrimpath = true
            elif norm in ["false", "0", "no", "off"]:
              result.cacheGoTrimpath = false
          else:
            discard
        continue

      for k, v in dict:
        let low = k.toLowerAscii.replace("-", "_")
        case low
        of "primary_branch", "primarybranch", "main_branch", "default_branch":
          if v.len > 0: result.primaryBranch = v
        of "venv_policy", "venvpolicy":
          if v.len > 0: result.venvPolicy = v.toLowerAscii
        of "vendor_dirs", "vendordirs":
          if v.len > 0: result.vendorDirs = parseStringList(v)
        of "test_command", "testcommand":
          if v.len > 0: result.testCommand = v
        of "epic_test_command", "epictestcommand":
          if v.len > 0: result.epicTestCommand = v
        of "build_command", "buildcommand":
          if v.len > 0: result.buildCommand = v
        of "gate_timeout", "gatetimeout", "timeout", "test_timeout", "testtimeout":
          if v.len > 0:
            try: result.gateTimeout = parseFloat(v)
            except CatchableError: discard
        of "allow_no_changelog", "allownochangelog", "skip_changelog":
          result.allowNoChangelog = v.toLowerAscii in ["true", "1", "yes"]
        of "allow_defeat_devices", "allowdefeatdevices", "allow_keyword_interceptors":
          result.allowDefeatDevices = v.toLowerAscii in ["true", "1", "yes"]
        else:
          discard

  # Environment variable overrides (highest precedence)
  let envPrimary = getEnv("VINE_PRIMARY_BRANCH", "")
  if envPrimary.len > 0: result.primaryBranch = envPrimary

  let envTest = getEnv("VINE_TEST_COMMAND", "")
  if envTest.len > 0: result.testCommand = envTest

  let envEpicTest = getEnv("VINE_EPIC_TEST_COMMAND", "")
  if envEpicTest.len > 0: result.epicTestCommand = envEpicTest

  let envBuild = getEnv("VINE_BUILD_COMMAND", "")
  if envBuild.len > 0: result.buildCommand = envBuild

  let envVenv = getEnv("VINE_VENV_POLICY", "")
  if envVenv.len > 0: result.venvPolicy = envVenv.toLowerAscii

  var envTimeout = getEnv("VINE_GATE_TIMEOUT", "").strip()
  if envTimeout.len == 0:
    envTimeout = getEnv("VINE_TEST_TIMEOUT", "").strip()
  if envTimeout.len > 0:
    try: result.gateTimeout = parseFloat(envTimeout)
    except CatchableError: discard

  let envChangelog = getEnv("VINE_ALLOW_NO_CHANGELOG", "")
  if envChangelog.len > 0:
    result.allowNoChangelog = envChangelog.toLowerAscii in ["true", "1", "yes"]

  let envDefeat = getEnv("VINE_ALLOW_DEFEAT_DEVICES", "")
  if envDefeat.len > 0:
    result.allowDefeatDevices = envDefeat.toLowerAscii in ["true", "1", "yes"]

  let envCacheEnabled = getEnv("VINE_CACHE_ENABLED", "").strip().toLowerAscii
  if envCacheEnabled in ["0", "false", "no"]:
    result.cacheEnabled = false
  elif envCacheEnabled in ["1", "true", "yes"]:
    result.cacheEnabled = true

  let envCacheDisable = getEnv("VINE_CACHE_DISABLE", "").strip().toLowerAscii
  if envCacheDisable in ["1", "true", "yes"]:
    result.cacheEnabled = false

  let envCacheCcache = getEnv("VINE_CACHE_CCACHE", "").strip().toLowerAscii
  if envCacheCcache in ["auto", "off"]:
    result.cacheCcache = envCacheCcache

  let envCachePrefixMap = getEnv("VINE_CACHE_PREFIX_MAP", "").strip().toLowerAscii
  if envCachePrefixMap in ["debug", "file", "off"]:
    result.cachePrefixMap = envCachePrefixMap

  let envCacheSccache = getEnv("VINE_CACHE_SCCACHE", "").strip().toLowerAscii
  if envCacheSccache in ["auto", "off"]:
    result.cacheSccache = envCacheSccache

  let envCacheGoTrimpath = getEnv("VINE_CACHE_GO_TRIMPATH", "").strip().toLowerAscii
  if envCacheGoTrimpath in ["0", "false", "no", "off"]:
    result.cacheGoTrimpath = false
  elif envCacheGoTrimpath in ["1", "true", "yes", "on", "auto"]:
    result.cacheGoTrimpath = true

  let envRemote = getEnv("VINE_GIT_REMOTE", "").strip()
  if envRemote.len > 0:
    result.remoteName = envRemote

proc loadBraidConfig*(configPath: string = ""): BraidConfig =
  loadVineConfig(configPath)

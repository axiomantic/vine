# /Users/eek/Development/vine/src/redis_client.nim
# Pure Redis Strand State Client & RESP Protocol Implementation for Vine.
# Invariants:
# 1. Zero external Nimble dependencies (uses std/net & std/nativesockets).
# 2. Embeds scripts/strand.lua at compile time via staticRead.
# 3. Transparently supports compound reverse-path keys (machine_id:path -> task_id).
# 4. Provides hermetic offline fallback for test environments without live Redis.

import std/[net, nativesockets, os, osproc, strutils, json, tables, uri, options, algorithm, times, sysrand]
import config

const strandLuaScript* = staticRead("../scripts/strand.lua")

type
  RedisConfig* = object
    host*: string
    port*: Port
    username*: string
    password*: string
    tls*: bool
    db*: int
    prefix*: string
    timeoutMs*: int

var gRedisAvailable*: Option[bool] = none(bool)
var gFallbackStrands*: Table[string, JsonNode] = initTable[string, JsonNode]()
var gFallbackByPath*: Table[string, string] = initTable[string, string]()
var gFallbackEpicSeals*: Table[string, JsonNode] = initTable[string, JsonNode]()
var gFallbackEpicChangelogs*: Table[string, Table[string, JsonNode]] = initTable[string, Table[string, JsonNode]]()

proc generateUuidV4(): string =
  var bytes: array[16, byte]
  if not urandom(bytes):
    let ts = getTime().toUnix().uint64
    let pid = getCurrentProcessId().uint64
    for i in 0 ..< 8:
      bytes[i] = byte((ts shr (i * 8)) and 0xff'u64)
      bytes[i + 8] = byte((pid shr (i * 8)) and 0xff'u64)
  bytes[6] = (bytes[6] and 0x0f'u8) or 0x40'u8
  bytes[8] = (bytes[8] and 0x3f'u8) or 0x80'u8
  var hex = newStringOfCap(32)
  for b in bytes:
    hex.add(b.toHex(2).toLowerAscii)
  return hex[0..7] & "-" & hex[8..11] & "-" & hex[12..15] & "-" & hex[16..19] & "-" & hex[20..31]

proc loadOrCreatePersistedMachineId*(): string =
  let cfgDir = getHomeDir() / ".config" / "vine"
  let candidates = [cfgDir / "machine_id", getTempDir() / "vine_machine_id"]
  for path in candidates:
    if fileExists(path):
      try:
        let existing = readFile(path).strip()
        if existing.len > 0 and existing.toLowerAscii != "localhost":
          return existing
      except CatchableError:
        discard
  let generated = generateUuidV4()
  for path in candidates:
    try:
      createDir(parentDir(path))
      writeFile(path, generated & "\n")
      return generated
    except CatchableError:
      discard
  return generated

proc getMachineId*(): string =
  let v = getEnv("VINE_MACHINE_ID", "").strip()
  if v.len > 0: return v
  let r = getEnv("RHIZO_MACHINE_ID", "").strip()
  if r.len > 0: return r
  let rh = getEnv("RHIZO_HOSTNAME", "").strip()
  if rh.len > 0 and rh.toLowerAscii != "localhost": return rh
  let h = getEnv("HOSTNAME", "").strip()
  if h.len > 0 and h.toLowerAscii != "localhost": return h
  try:
    let nh = getHostName().strip()
    if nh.len > 0 and nh.toLowerAscii != "localhost": return nh
  except CatchableError: discard
  return loadOrCreatePersistedMachineId()

proc normalizeRepoUrl*(raw: string): string =
  var s = raw.strip()
  if s.len == 0:
    return ""
  let schemeIdx = s.find("://")
  var hostPort = ""
  var pathPart = ""
  if schemeIdx >= 0:
    let rest = s[(schemeIdx + 3) .. ^1]
    let slashIdx = rest.find('/')
    if slashIdx >= 0:
      hostPort = rest[0 ..< slashIdx]
      pathPart = rest[(slashIdx + 1) .. ^1]
    else:
      hostPort = rest
      pathPart = ""
  else:
    let colonIdx = s.find(':')
    let slashIdx = s.find('/')
    if colonIdx > 0 and (slashIdx < 0 or colonIdx < slashIdx):
      hostPort = s[0 ..< colonIdx]
      pathPart = s[(colonIdx + 1) .. ^1]
    else:
      let sNoSlash = s.strip(chars = {'/'})
      if sNoSlash.endsWith(".git"):
        return sNoSlash[0 .. ^5].toLowerAscii
      return sNoSlash.toLowerAscii

  let atIdx = hostPort.rfind('@')
  if atIdx >= 0:
    hostPort = hostPort[(atIdx + 1) .. ^1]
  hostPort = hostPort.toLowerAscii
  if hostPort.endsWith(":22"):
    hostPort = hostPort[0 .. ^4]
  elif hostPort.endsWith(":443"):
    hostPort = hostPort[0 .. ^5]

  pathPart = pathPart.strip(chars = {'/'})
  while pathPart.endsWith(".git"):
    pathPart = pathPart[0 .. ^5].strip(chars = {'/'})
  pathPart = pathPart.toLowerAscii

  if hostPort.len == 0:
    return pathPart
  if pathPart.len == 0:
    return hostPort
  return hostPort & "/" & pathPart

proc resolveRepoId*(repoDir: string): string =
  if repoDir.len == 0 or not dirExists(repoDir):
    return ""
  # 1. Explicit repo_id in vine.toml ([repo] id or top-level repo_id)
  let cfgPath = findVineConfigPath(repoDir)
  if cfgPath.len > 0 and fileExists(cfgPath):
    try:
      let toml = parseSimpleToml(readFile(cfgPath))
      if toml.hasKey("repo"):
        let repoSec = toml["repo"]
        if repoSec.hasKey("id") and repoSec["id"].strip().len > 0:
          return repoSec["id"].strip().toLowerAscii
        if repoSec.hasKey("repo_id") and repoSec["repo_id"].strip().len > 0:
          return repoSec["repo_id"].strip().toLowerAscii
      if toml.hasKey("") and toml[""].hasKey("repo_id") and toml[""]["repo_id"].strip().len > 0:
        return toml[""]["repo_id"].strip().toLowerAscii
    except CatchableError:
      discard
  # 2. Normalized origin remote URL
  let (originOut, originCode) = execCmdEx("git -C " & quoteShell(repoDir) & " remote get-url origin")
  if originCode == 0 and originOut.strip().len > 0:
    let norm = normalizeRepoUrl(originOut)
    if norm.len > 0:
      return norm
  # 3. Root commit SHA fallback (first sorted line)
  let (rootOut, rootCode) = execCmdEx("git -C " & quoteShell(repoDir) & " rev-list --max-parents=0 HEAD")
  if rootCode == 0 and rootOut.strip().len > 0:
    var roots: seq[string] = @[]
    for line in rootOut.splitLines():
      let s = line.strip()
      if s.len > 0:
        roots.add(s.toLowerAscii)
    if roots.len > 0:
      roots.sort()
      return roots[0]
  return ""

proc isSameRepo*(aRepoId, aCanon, bRepoId, bCanon: string, aProj: string = "", bProj: string = ""): bool =
  let ar = aRepoId.strip().toLowerAscii
  let br = bRepoId.strip().toLowerAscii
  if ar.len > 0 and br.len > 0:
    return ar == br
  if aCanon.len > 0 and bCanon.len > 0:
    return canonicalizePath(aCanon) == canonicalizePath(bCanon)
  return aProj.toLowerAscii == bProj.toLowerAscii

proc isRemoteStrand*(manifest: JsonNode, strandPath: string = ""): bool =
  if manifest == nil or manifest.kind != JObject:
    return false
  let owner = manifest.getOrDefault("machine_id").getStr("").strip()
  return owner.len > 0 and owner != getMachineId()

proc remoteStrandError*(manifest: JsonNode): JsonNode =
  let owner = if manifest != nil and manifest.kind == JObject: manifest.getOrDefault("machine_id").getStr("unknown") else: "unknown"
  let tid = if manifest != nil and manifest.kind == JObject: manifest.getOrDefault("task_id").getStr(manifest.getOrDefault("id").getStr("unknown")) else: "unknown"
  let sp = if manifest != nil and manifest.kind == JObject: manifest.getOrDefault("strand_path").getStr("") else: ""
  let msg = "remote_strand_owner: Strand '" & tid & "' belongs to remote machine '" & owner & "' (local host is '" & getMachineId() & "')."
  result = newJObject()
  result["status"] = %"remote_strand_owner"
  result["task_id"] = %tid
  result["machine_id"] = %owner
  result["strand_path"] = %sp
  result["error"] = %msg
  result["message"] = %msg

proc getRedisPrefix*(): string =
  let vp = getEnv("VINE_REDIS_PREFIX", "").strip()
  if vp.len > 0:
    return if vp.endsWith(":"): vp else: vp & ":"
  let rp = getEnv("RHIZO_REDIS_PREFIX", "").strip()
  if rp.len > 0:
    return if rp.endsWith(":"): rp else: rp & ":"
  return "vine:"

proc loadRedisConfig*(): RedisConfig =
  var rawUrl = getEnv("VINE_REDIS_URL", "").strip()
  if rawUrl.len == 0:
    rawUrl = getEnv("RHIZO_REDIS_URL", "").strip()
  if rawUrl.len == 0:
    rawUrl = getEnv("REDIS_URL", "").strip()
  if rawUrl.len == 0:
    rawUrl = "redis://127.0.0.1:6379/0"

  var cfg = RedisConfig(
    host: "127.0.0.1",
    port: Port(6379),
    username: "",
    password: "",
    tls: false,
    db: 0,
    prefix: getRedisPrefix(),
    timeoutMs: 3000
  )

  try:
    if rawUrl.startsWith("redis://") or rawUrl.startsWith("valkey://") or
       rawUrl.startsWith("rediss://") or rawUrl.startsWith("valkeys://"):
      cfg.tls = rawUrl.startsWith("rediss://") or rawUrl.startsWith("valkeys://")
      let u = parseUri(rawUrl)
      if u.hostname.len > 0: cfg.host = u.hostname
      if u.port.len > 0:
        try: cfg.port = Port(parseInt(u.port))
        except ValueError: discard
      if u.username.len > 0: cfg.username = u.username
      if u.password.len > 0: cfg.password = u.password
      if u.path.len > 1 and u.path.startsWith("/"):
        try: cfg.db = parseInt(u.path[1..^1])
        except ValueError: discard
    elif rawUrl.contains(":"):
      let parts = rawUrl.split(':')
      cfg.host = parts[0]
      try: cfg.port = Port(parseInt(parts[1]))
      except ValueError: discard
    elif rawUrl.len > 0:
      cfg.host = rawUrl
  except CatchableError:
    discard

  return cfg

proc formatRespCommand*(args: openArray[string]): string =
  var b = "*" & $args.len & "\r\n"
  for a in args:
    b.add("$" & $a.len & "\r\n" & a & "\r\n")
  return b

proc readRespResponse*(sock: Socket, timeoutMs: int = -1): JsonNode =
  var line = ""
  if timeoutMs > 0:
    sock.readLine(line, timeout = timeoutMs)
  else:
    sock.readLine(line)
  if line.len == 0:
    return nil
  let prefix = line[0]
  let rest = line[1..^1]

  case prefix
  of '+': # Simple string
    return %rest
  of '-': # Error
    var errObj = newJObject()
    errObj["error"] = %rest
    return errObj
  of ':': # Integer
    try: return %(parseInt(rest))
    except ValueError: return %rest
  of '$': # Bulk string
    let length = parseInt(rest)
    if length < 0:
      return newJNull()
    var payload = newString(length)
    var readTotal = 0
    while readTotal < length:
      let chunk = if timeoutMs > 0: sock.recv(length - readTotal, timeout = timeoutMs) else: sock.recv(length - readTotal)
      if chunk.len == 0: break
      for i in 0 ..< chunk.len:
        payload[readTotal + i] = chunk[i]
      readTotal += chunk.len
    if readTotal < length:
      return nil
    var trailing = ""
    if timeoutMs > 0:
      sock.readLine(trailing, timeout = timeoutMs) # Consume trailing CRLF
    else:
      sock.readLine(trailing)
    # Attempt parsing as JSON if string starts with { or [
    let trimmed = payload.strip()
    if (trimmed.startsWith("{") and trimmed.endsWith("}")) or
       (trimmed.startsWith("[") and trimmed.endsWith("]")):
      try: return parseJson(trimmed)
      except CatchableError: discard
    return %payload
  of '*': # Array
    let count = parseInt(rest)
    if count < 0:
      return newJNull()
    var arr = newJArray()
    for _ in 0 ..< count:
      arr.add(sock.readRespResponse(timeoutMs))
    return arr
  else:
    return %line

proc resolveRedisTlsOptions*(): tuple[caFile: string, insecure: bool] =
  var caFile = getEnv("VINE_REDIS_TLS_CA", "").strip()
  if caFile.len == 0:
    caFile = getEnv("RHIZO_REDIS_TLS_CA", "").strip()
  var insecureRaw = getEnv("VINE_REDIS_TLS_INSECURE", "").strip()
  if insecureRaw.len == 0:
    insecureRaw = getEnv("RHIZO_REDIS_TLS_INSECURE", "").strip()
  let insecure = insecureRaw == "1"
  return (caFile: caFile, insecure: insecure)

proc executeRawRedis*(args: openArray[string], timeoutMs: int = 0): JsonNode =
  let cfg = loadRedisConfig()
  let effTimeoutMs = if timeoutMs > 0: timeoutMs else: cfg.timeoutMs
  var sock = newSocket()
  try:
    sock.connect(cfg.host, cfg.port, effTimeoutMs)
    try: sock.setSockOpt(OptNoDelay, true)
    except CatchableError: discard
    if cfg.tls:
      when defined(ssl):
        let tlsCfg = resolveRedisTlsOptions()
        let verifyMode = if tlsCfg.insecure: CVerifyNone else: CVerifyPeer
        let ctx = newContext(verifyMode = verifyMode, caFile = tlsCfg.caFile)
        ctx.wrapConnectedSocket(sock, handshakeAsClient, cfg.host)
      else:
        try: sock.close()
        except CatchableError: discard
        return nil
    if cfg.username.len > 0:
      sock.send(formatRespCommand(["AUTH", cfg.username, cfg.password]))
      discard sock.readRespResponse(effTimeoutMs)
    elif cfg.password.len > 0:
      sock.send(formatRespCommand(["AUTH", cfg.password]))
      discard sock.readRespResponse(effTimeoutMs)
    if cfg.db > 0:
      sock.send(formatRespCommand(["SELECT", $cfg.db]))
      discard sock.readRespResponse(effTimeoutMs)

    sock.send(formatRespCommand(args))
    let resp = sock.readRespResponse(effTimeoutMs)
    sock.close()
    return resp
  except CatchableError:
    try: sock.close()
    except CatchableError: discard
    return nil

proc isRedisAvailable*(): bool =
  if gRedisAvailable.isSome:
    return gRedisAvailable.get()
  let res = executeRawRedis(["PING"])
  let avail = (res != nil and (res.kind == JString and res.getStr() == "PONG"))
  gRedisAvailable = some(avail)
  return avail

proc getRedisTimeUnix*(): int64 =
  if isRedisAvailable():
    let res = executeRawRedis(["TIME"])
    if res != nil and res.kind == JArray and res.len > 0:
      let secNode = res[0]
      if secNode.kind == JInt:
        return secNode.getBiggestInt()
      elif secNode.kind == JString:
        try: return parseBiggestInt(secNode.getStr().strip())
        except ValueError: discard
  return getTime().toUnix()

proc isInactiveFallbackState(st: string): bool =
  let u = st.toUpperAscii
  u in ["WOVEN", "MERGED", "WEAVED", "CLOSED", "ABANDONED"]

proc evalStrandLua*(action: string, args: openArray[string]): JsonNode =
  if isRedisAvailable():
    let cfg = loadRedisConfig()
    var cmdArgs: seq[string] = @["EVAL", strandLuaScript, "0", cfg.prefix, action]
    for a in args:
      cmdArgs.add(a)
    let resp = executeRawRedis(cmdArgs)
    if resp == nil:
      var err = newJObject()
      err["error"] = %"ERR: Redis EVAL failed (nil response)"
      return err
    if resp.kind == JObject and resp.hasKey("error"):
      return resp
    elif resp.kind == JString:
      try: return parseJson(resp.getStr())
      except CatchableError: return resp
    return resp

  when not defined(inProcessTest):
    var err = newJObject()
    err["error"] = %"ERR: Redis is unavailable; strand coordination fails closed."
    return err
  else:
    # --- HERMETIC OFFLINE FALLBACK (inProcessTest only) ---
    let nowEpoch = getTime().toUnix()
    case action.toLowerAscii
    of "create":
      let strandId = if args.len > 0: args[0].toLowerAscii else: ""
      if strandId.len == 0:
        var err = newJObject(); err["error"] = %"ERR: Missing strand_id"; return err
      if gFallbackStrands.hasKey(strandId):
        let curSt = gFallbackStrands[strandId].getOrDefault("state").getStr("")
        if curSt.len > 0 and curSt != "WOVEN":
          var err = newJObject(); err["error"] = %("ERR: Strand '" & strandId & "' already exists in state '" & curSt & "'"); return err

      let project = if args.len > 1: args[1].toLowerAscii else: ""
      let strandPath = if args.len > 2: args[2] else: ""
      let branch = if args.len > 3: args[3] else: ""
      let baseBranch = if args.len > 4 and args[4].len > 0: args[4] else: "main"
      let baseCommit = if args.len > 5: args[5] else: ""
      let author = if args.len > 6: args[6] else: ""
      let authorPubkey = if args.len > 7 and args[7].len > 0: args[7] else: author
      let orchestrator = if args.len > 8: args[8] else: ""
      let canonicalRepo = if args.len > 9: args[9] else: ""
      let machineId = if args.len > 10: args[10] else: getMachineId()
      let tool = if args.len > 11 and args[11].len > 0: args[11] else: "git-worktree"
      let parentBranch = if args.len > 12 and args[12].len > 0: args[12] else: baseBranch
      let intendedMergeBase = if args.len > 13 and args[13].len > 0: args[13] else: baseCommit
      let createdBy = if args.len > 14 and args[14].len > 0: args[14] else: orchestrator
      let ownedRaw = if args.len > 15: args[15] else: ""
      let sealedRaw = if args.len > 16: args[16] else: ""
      let buildCommand = if args.len > 17: args[17] else: ""
      let seedId = if args.len > 18: args[18] else: ""
      let sharedRaw = if args.len > 19: args[19] else: ""
      let repoId = if args.len > 20: args[20].strip().toLowerAscii else: ""

      let ownedParsed = if ownedRaw.len > 0: parseJsonStringList(%*{"p": ownedRaw}, "p") else: @[]
      let sealedParsed = if sealedRaw.len > 0: parseJsonStringList(%*{"p": sealedRaw}, "p") else: @[]
      let sharedParsed = if sharedRaw.len > 0: parseJsonStringList(%*{"p": sharedRaw}, "p") else: @[]
      var normOwned: seq[string] = @[]
      for p in ownedParsed:
        let np = normalizeRelPath(p)
        if np.len == 0:
          var err = newJObject(); err["error"] = %("ERR: Invalid ownership pattern: " & p); return err
        if np notin normOwned: normOwned.add(np)
      var normSealed: seq[string] = @[]
      for p in sealedParsed:
        let np = normalizeRelPath(p)
        if np.len == 0:
          var err = newJObject(); err["error"] = %("ERR: Invalid sealed pattern: " & p); return err
        if np notin normSealed: normSealed.add(np)
      var normShared: seq[string] = @[]
      for p in sharedParsed:
        let np = normalizeRelPath(p)
        if np.len == 0:
          var err = newJObject(); err["error"] = %("ERR: Invalid shared pattern: " & p); return err
        if np notin normShared: normShared.add(np)

      proc isPatternCoveredByList(pat: string, pats: seq[string]): bool =
        for sp in pats:
          if pat == sp or patternSubset(pat, sp):
            return true
        return false

      if normOwned.len > 0:
        for sid, sib in gFallbackStrands:
          if sid.toLowerAscii == strandId: continue
          let sst = sib.getOrDefault("state").getStr("")
          if isInactiveFallbackState(sst): continue
          let sibParent = sib.getOrDefault("parent_branch").getStr(sib.getOrDefault("base_branch").getStr("main"))
          let sibProj = sib.getOrDefault("project").getStr("").toLowerAscii
          let sibCanon = sib.getOrDefault("canonical_repo").getStr("")
          let sibRepoId = sib.getOrDefault("repo_id").getStr("")
          let sameRepo = isSameRepo(repoId, canonicalRepo, sibRepoId, sibCanon, project, sibProj)
          if sameRepo and sibParent == parentBranch:
            let sibOwned = parseJsonStringList(sib, "owned_paths")
            let sibShared = parseJsonStringList(sib, "shared_paths")
            for p1 in normOwned:
              for p2 in sibOwned:
                if patternsOverlap(p1, p2):
                  let overlapShared = (isPatternCoveredByList(p1, normShared) and isPatternCoveredByList(p1, sibShared)) or
                                      (isPatternCoveredByList(p2, normShared) and isPatternCoveredByList(p2, sibShared))
                  if not overlapShared:
                    var err = newJObject()
                    err["error"] = %("ERR: Ownership overlap on parent_branch '" & parentBranch & "' with active strand '" & sid & "': '" & p1 & "' overlaps '" & p2 & "'")
                    return err

      let ownedJsonStr = $(%normOwned)
      let sealedJsonStr = $(%normSealed)
      let sharedJsonStr = $(%normShared)

      var s = %*{
        "id": strandId,
        "task_id": strandId,
        "project": project,
        "strand_path": strandPath,
        "branch": branch,
        "base_branch": baseBranch,
        "parent_branch": parentBranch,
        "base_commit": baseCommit,
        "orig_base_commit": baseCommit,
        "intended_merge_base": intendedMergeBase,
        "author": author,
        "author_pubkey": authorPubkey,
        "worker": author,
        "orchestrator": orchestrator,
        "created_by": createdBy,
        "canonical_repo": canonicalRepo,
        "repo_id": repoId,
        "machine_id": machineId,
        "tool": tool,
        "owned_paths": ownedJsonStr,
        "sealed_paths": sealedJsonStr,
        "shared_paths": sharedJsonStr,
        "build_command": buildCommand,
        "seed_id": seedId,
        "custom_test_used": "false",
        "state": "PROVISIONED",
        "status": "PROVISIONED",
        "lifecycle_state": "PROVISIONED",
        "created_at": nowEpoch,
        "submitted_at": 0,
        "ratified_at": 0,
        "rejected_at": 0,
        "woven_at": 0,
        "gate_token": "",
        "audit_token": "",
        "auditor": "",
        "auditor_pubkey": "",
        "rejection_reason": "",
        "last_rejection_reason": "",
        "last_rejected_commit": "",
        "notes": "",
        "audit_ticket_hash": ""
      }
      gFallbackStrands[strandId] = s
      if strandPath.len > 0 and machineId.len > 0:
        gFallbackByPath[machineId & ":" & strandPath] = strandId
      var res = copy(s)
      res["status"] = %"OK"
      return res

    of "submit":
      let strandId = if args.len > 0: args[0].toLowerAscii else: ""
      let gateToken = if args.len > 1: args[1] else: ""
      let author = if args.len > 2: args[2] else: ""
      let authorPubkey = if args.len > 3: args[3] else: ""
      let mergeTreeSha = if args.len > 4: args[4] else: ""
      let headCommit = if args.len > 5 and args[5].len > 0: args[5] else: mergeTreeSha

      if not gFallbackStrands.hasKey(strandId):
        var err = newJObject(); err["error"] = %("Strand '" & strandId & "' does not exist"); return err
      var s = gFallbackStrands[strandId]
      let oldState = s.getOrDefault("state").getStr("")
      if oldState == "SUBMITTED" and headCommit.len > 0 and
         s.getOrDefault("head_commit").getStr("") == headCommit and
         s.getOrDefault("gate_token").getStr("") == gateToken:
        var idemRes = newJObject()
        idemRes["status"] = %"OK"
        idemRes["idempotent"] = %true
        idemRes["id"] = %strandId
        idemRes["state"] = %"SUBMITTED"
        idemRes["gate_token"] = %gateToken
        idemRes["head_commit"] = %headCommit
        idemRes["author"] = s["author"]
        return idemRes
      s["gate_token"] = %gateToken
      s["state"] = %"SUBMITTED"
      s["status"] = %"READY_FOR_AUDIT"
      s["lifecycle_state"] = %"SUBMITTED"
      s["submitted_at"] = %(nowEpoch)
      s["audit_ticket_hash"] = %""
      if author.len > 0: s["author"] = %author
      if authorPubkey.len > 0: s["author_pubkey"] = %authorPubkey
      if mergeTreeSha.len > 0: s["merge_tree_sha"] = %mergeTreeSha
      if headCommit.len > 0: s["head_commit"] = %headCommit
      if s.hasKey("last_gate_error"): s.delete("last_gate_error")
      if s.hasKey("trace_ref"): s.delete("trace_ref")
      if s.hasKey("trace_ref_sha256"): s.delete("trace_ref_sha256")
      if s.hasKey("defect_codes"): s.delete("defect_codes")
      if s.hasKey("verified_test_command"): s.delete("verified_test_command")
      if s.hasKey("contract_amended"): s.delete("contract_amended")
      if s.hasKey("amended_sealed_paths"): s.delete("amended_sealed_paths")
      s["inspected_tree_sha"] = %""
      if args.len > 6 and args[6].len > 0:
        if args[6] == "1" or args[6].toLowerAscii == "true":
          s["is_skeleton"] = %"true"
        elif args[6] == "0" or args[6].toLowerAscii == "false":
          s["is_skeleton"] = %"false"
      if args.len > 7 and args[7].len > 0:
        if args[7] == "1" or args[7].toLowerAscii == "true":
          s["custom_test_used"] = %"true"
        elif args[7] == "0" or args[7].toLowerAscii == "false":
          s["custom_test_used"] = %"false"
      if args.len > 8 and args[8].len > 0:
        s["build_command"] = %args[8]
      if args.len > 9 and args[9].len > 0:
        s["remote_name"] = %args[9]
      if args.len > 10 and args[10].len > 0:
        s["remote_ref"] = %args[10]
      if args.len > 11 and args[11].len > 0:
        s["remote_round_ref"] = %args[11]
      var nextSubmitRound = 0
      if args.len > 12 and args[12].len > 0:
        try: nextSubmitRound = parseInt(args[12])
        except CatchableError: nextSubmitRound = 0
      if nextSubmitRound <= 0:
        let curRoundStr = s.getOrDefault("submit_round").getStr("0")
        let curRound = try: parseInt(curRoundStr) except CatchableError: 0
        nextSubmitRound = curRound + 1
      s["submit_round"] = %($nextSubmitRound)
      gFallbackStrands[strandId] = s
      var res = newJObject()
      res["status"] = %"OK"
      res["id"] = %strandId
      res["state"] = %"SUBMITTED"
      res["gate_token"] = %gateToken
      res["head_commit"] = %headCommit
      res["submit_round"] = %nextSubmitRound
      res["author"] = s["author"]
      return res

    of "ratify":
      let strandId = if args.len > 0: args[0].toLowerAscii else: ""
      let auditorPubkey = if args.len > 1: args[1] else: ""
      let auditorName = if args.len > 2: args[2] else: auditorPubkey
      let auditToken = if args.len > 3: args[3] else: ""
      let notes = if args.len > 4: args[4] else: ""
      let ticketHash = if args.len > 6: args[6] else: ""
      let force = if args.len > 7: (args[7] == "1" or args[7].toLowerAscii == "true") else: false
      discard force

      if not gFallbackStrands.hasKey(strandId):
        var err = newJObject(); err["error"] = %("Strand '" & strandId & "' does not exist"); return err
      var s = gFallbackStrands[strandId]
      let perAuditorHash = s.getOrDefault("audit_ticket_hash:" & auditorName.toLowerAscii).getStr("")
      let recordedTicketHash = s.getOrDefault("audit_ticket_hash").getStr("")
      if perAuditorHash.len > 0 or recordedTicketHash.len > 0:
        let matchPer = perAuditorHash.len > 0 and ticketHash.len > 0 and ticketHash.toLowerAscii == perAuditorHash.toLowerAscii
        let matchRec = recordedTicketHash.len > 0 and ticketHash.len > 0 and ticketHash.toLowerAscii == recordedTicketHash.toLowerAscii
        if ticketHash.len == 0 or not (matchPer or matchRec):
          var err = newJObject(); err["error"] = %"Audit ticket violation: Missing or invalid --ticket <hex> from rhizo listen delivery."; return err
      elif ticketHash.len > 0:
        var err = newJObject(); err["error"] = %"Audit ticket violation: Missing or invalid --ticket <hex> from rhizo listen delivery."; return err

      let recordedTreeSha = s.getOrDefault("merge_tree_sha").getStr("")
      let inspectedTreeSha = s.getOrDefault("inspected_tree_sha").getStr("")
      if recordedTreeSha.len > 0 and (inspectedTreeSha.len == 0 or inspectedTreeSha.toLowerAscii != recordedTreeSha.toLowerAscii):
        var err = newJObject()
        err["error"] = %("Audit inspection required: Strand has not been inspected at current merge_tree_sha (" & recordedTreeSha & "). Run 'vine audit inspect " & strandId & "' before approving.")
        return err

      let author = s.getOrDefault("author").getStr("")
      let authorPub = s.getOrDefault("author_pubkey").getStr("")
      if (author.len > 0 and author.toLowerAscii == auditorName.toLowerAscii) or
         (authorPub.len > 0 and authorPub.toLowerAscii == auditorPubkey.toLowerAscii):
        var err = newJObject(); err["error"] = %"Independent auditor required: self-ratification prohibited"; return err
      s["state"] = %"RATIFIED"
      s["status"] = %"AUDIT_RATIFIED"
      s["lifecycle_state"] = %"RATIFIED"
      s["ratified_at"] = %(nowEpoch)
      s["auditor"] = %auditorName
      s["auditor_pubkey"] = %auditorPubkey
      s["audit_token"] = %auditToken
      s["audit_ticket_hash"] = %""
      s["notes"] = %notes
      gFallbackStrands[strandId] = s
      var res = newJObject()
      res["status"] = %"OK"
      res["id"] = %strandId
      res["state"] = %"RATIFIED"
      res["auditor"] = %auditorName
      res["audit_token"] = %auditToken
      return res

    of "reject":
      let strandId = if args.len > 0: args[0].toLowerAscii else: ""
      let auditorPubkey = if args.len > 1: args[1] else: ""
      let auditorName = if args.len > 2: args[2] else: auditorPubkey
      let reason = if args.len > 3: args[3] else: ""
      let notes = if args.len > 4: args[4] else: ""
      let ticketHash = if args.len > 5: args[5] else: ""
      let force = if args.len > 6: (args[6] == "1" or args[6].toLowerAscii == "true") else: false
      let rejectedCommit = if args.len > 7: args[7] else: ""
      let defectCodesJson = if args.len > 8: args[8] else: ""
      let rejectedRefArg = if args.len > 9: args[9] else: ""

      if not gFallbackStrands.hasKey(strandId):
        var err = newJObject(); err["error"] = %("Strand '" & strandId & "' does not exist"); return err
      var s = gFallbackStrands[strandId]
      let perAuditorHash = s.getOrDefault("audit_ticket_hash:" & auditorName.toLowerAscii).getStr("")
      let recordedTicketHash = s.getOrDefault("audit_ticket_hash").getStr("")
      if not force:
        if perAuditorHash.len > 0 or recordedTicketHash.len > 0:
          let matchPer = perAuditorHash.len > 0 and ticketHash.len > 0 and ticketHash.toLowerAscii == perAuditorHash.toLowerAscii
          let matchRec = recordedTicketHash.len > 0 and ticketHash.len > 0 and ticketHash.toLowerAscii == recordedTicketHash.toLowerAscii
          if ticketHash.len == 0 or not (matchPer or matchRec):
            var err = newJObject(); err["error"] = %"Audit ticket violation: Missing or invalid --ticket <hex> from rhizo listen delivery."; return err
        elif ticketHash.len > 0:
          var err = newJObject(); err["error"] = %"Audit ticket violation: Missing or invalid --ticket <hex> from rhizo listen delivery."; return err

      s["state"] = %"REJECTED"
      s["status"] = %"AUDIT_REJECTED"
      s["lifecycle_state"] = %"REJECTED"
      s["rejected_at"] = %(nowEpoch)
      s["auditor"] = %auditorName
      s["auditor_pubkey"] = %auditorPubkey
      let effRejectedRef = if rejectedRefArg.len > 0: rejectedRefArg else: s.getOrDefault("remote_round_ref").getStr("")
      s["rejection_reason"] = %reason
      s["last_rejection_reason"] = %reason
      s["last_rejected_commit"] = %rejectedCommit
      s["last_rejected_ref"] = %effRejectedRef
      s["audit_ticket_hash"] = %""
      s["notes"] = %notes
      if defectCodesJson.len > 0:
        s["defect_codes"] = %defectCodesJson
      elif s.hasKey("defect_codes"):
        s.delete("defect_codes")
      gFallbackStrands[strandId] = s
      var res = newJObject()
      res["status"] = %"OK"
      res["id"] = %strandId
      res["state"] = %"REJECTED"
      res["rejection_reason"] = %reason
      res["last_rejection_reason"] = %reason
      res["last_rejected_commit"] = %rejectedCommit
      res["last_rejected_ref"] = %effRejectedRef
      return res

    of "weave":
      let strandId = if args.len > 0: args[0].toLowerAscii else: ""
      let mergeCommit = if args.len > 1: args[1] else: ""
      let byAgent = if args.len > 2: args[2] else: ""
      let allowUnaudited = if args.len > 3: (args[3] == "1" or args[3].toLowerAscii == "true") else: false

      if not gFallbackStrands.hasKey(strandId):
        var err = newJObject(); err["error"] = %("Strand '" & strandId & "' does not exist"); return err
      var s = gFallbackStrands[strandId]
      let st = s.getOrDefault("state").getStr("")
      if st != "RATIFIED" and not (allowUnaudited and (st == "GATE_PASSED" or st == "SUBMITTED")):
        var err = newJObject(); err["error"] = %("Cannot weave unratified strand '" & strandId & "'"); return err
      s["state"] = %"WOVEN"
      s["status"] = %"WOVEN"
      s["lifecycle_state"] = %"WOVEN"
      s["woven_at"] = %(nowEpoch)
      s["merge_commit"] = %mergeCommit
      s["woven_by"] = %byAgent
      gFallbackStrands[strandId] = s
      let p = s.getOrDefault("strand_path").getStr("")
      let m = s.getOrDefault("machine_id").getStr("")
      if p.len > 0 and m.len > 0:
        gFallbackByPath.del(m & ":" & p)
      var res = newJObject()
      res["status"] = %"OK"
      res["id"] = %strandId
      res["state"] = %"WOVEN"
      res["merge_commit"] = %mergeCommit
      return res

    of "update_gate":
      let strandId = if args.len > 0: args[0].toLowerAscii else: ""
      let newState = if args.len > 1: args[1] else: "GATE_PASSED"
      let gateToken = if args.len > 2: args[2] else: ""
      let mergeTreeSha = if args.len > 3: args[3] else: ""
      let testOutputHash = if args.len > 4: args[4] else: ""

      if not gFallbackStrands.hasKey(strandId):
        var err = newJObject(); err["error"] = %("Strand '" & strandId & "' does not exist"); return err
      var s = gFallbackStrands[strandId]
      let statusVal = if newState == "GATE_PASSED": "READY_FOR_WEAVE"
                      elif newState == "SUBMITTED": "READY_FOR_AUDIT"
                      elif newState == "RATIFIED": "AUDIT_RATIFIED"
                      else: newState
      s["state"] = %newState
      s["status"] = %statusVal
      s["lifecycle_state"] = %newState
      if gateToken.len > 0: s["gate_token"] = %gateToken
      if mergeTreeSha.len > 0: s["merge_tree_sha"] = %mergeTreeSha
      if testOutputHash.len > 0: s["test_output_hash"] = %testOutputHash
      s["verified_at"] = %(nowEpoch)
      if newState == "GATE_PASSED" or newState == "RATIFIED":
        s.delete("last_gate_error")

      let extraJson = if args.len > 5: args[5] else: ""
      if extraJson.len > 0:
        try:
          let ej = parseJson(extraJson)
          if ej.kind == JObject:
            for k, v in ej:
              s[k] = v
        except CatchableError: discard

      gFallbackStrands[strandId] = s
      var res = newJObject()
      res["status"] = %"OK"
      res["id"] = %strandId
      res["state"] = %newState
      res["gate_token"] = %gateToken
      res["merge_tree_sha"] = %mergeTreeSha
      return res

    of "get":
      let query = if args.len > 0: args[0].toLowerAscii else: ""
      let reqMachine = if args.len > 1: args[1] else: ""
      var targetId = query
      if not gFallbackStrands.hasKey(targetId):
        if reqMachine.len > 0 and gFallbackByPath.hasKey(reqMachine & ":" & args[0]):
          targetId = gFallbackByPath[reqMachine & ":" & args[0]].toLowerAscii
        elif reqMachine.len == 0 and gFallbackByPath.hasKey(args[0]):
          targetId = gFallbackByPath[args[0]].toLowerAscii
      if not gFallbackStrands.hasKey(targetId):
        var err = newJObject(); err["error"] = %("Strand '" & query & "' does not exist"); return err
      var res = newJObject()
      res["status"] = %"OK"
      res["strand"] = gFallbackStrands[targetId]
      return res

    of "resolve_path":
      let p = if args.len > 0: args[0] else: ""
      let m = if args.len > 1: args[1] else: ""
      var targetId = ""
      if m.len > 0:
        if gFallbackByPath.hasKey(m & ":" & p):
          targetId = gFallbackByPath[m & ":" & p]
      elif gFallbackByPath.hasKey(p):
        targetId = gFallbackByPath[p]
      if targetId.len == 0 or not gFallbackStrands.hasKey(targetId):
        var res = newJObject(); res["status"] = %"NOT_FOUND"; return res
      var res = newJObject()
      res["status"] = %"OK"
      res["id"] = %targetId
      res["strand"] = gFallbackStrands[targetId]
      return res

    of "list":
      let stateFilter = if args.len > 0: args[0].toLowerAscii else: ""
      let projectFilter = if args.len > 1: args[1].toLowerAscii else: ""
      var arr = newJArray()
      for sid, s in gFallbackStrands:
        let st = s.getOrDefault("state").getStr("").toLowerAscii
        let pr = s.getOrDefault("project").getStr("").toLowerAscii
        if (stateFilter.len == 0 or stateFilter == "*" or st == stateFilter) and
           (projectFilter.len == 0 or projectFilter == "*" or pr == projectFilter):
          arr.add(s)
      var res = newJObject()
      res["status"] = %"OK"
      res["count"] = %(arr.len)
      res["strands"] = arr
      return res

    of "prune", "delete":
      let strandId = if args.len > 0: args[0].toLowerAscii else: ""
      if gFallbackStrands.hasKey(strandId):
        let s = gFallbackStrands[strandId]
        let p = s.getOrDefault("strand_path").getStr("")
        let m = s.getOrDefault("machine_id").getStr("")
        if p.len > 0 and m.len > 0:
          gFallbackByPath.del(m & ":" & p)
        gFallbackStrands.del(strandId)
      var res = newJObject()
      res["status"] = %"OK"
      res["action"] = %"pruned"
      res["id"] = %strandId
      return res

    of "set_audit_ticket":
      let strandId = if args.len > 0: args[0].toLowerAscii else: ""
      let ticketHash = if args.len > 1: args[1] else: ""
      let auditorName = if args.len > 2: args[2] else: ""
      if not gFallbackStrands.hasKey(strandId):
        var err = newJObject(); err["error"] = %("Strand '" & strandId & "' does not exist"); return err
      var s = gFallbackStrands[strandId]
      s["audit_ticket_hash"] = %ticketHash
      if auditorName.len > 0:
        s["audit_ticket_hash:" & auditorName.toLowerAscii] = %ticketHash
      gFallbackStrands[strandId] = s
      var res = newJObject()
      res["status"] = %"OK"
      res["id"] = %strandId
      res["audit_ticket_hash"] = %ticketHash
      return res

    of "inspect":
      let strandId = if args.len > 0: args[0].toLowerAscii else: ""
      var inspectedTreeSha = if args.len > 1: args[1] else: ""
      if not gFallbackStrands.hasKey(strandId):
        var err = newJObject(); err["error"] = %("Strand '" & strandId & "' does not exist"); return err
      var s = gFallbackStrands[strandId]
      if inspectedTreeSha.len == 0:
        inspectedTreeSha = s.getOrDefault("merge_tree_sha").getStr("")
      s["inspected_tree_sha"] = %inspectedTreeSha
      s["inspected_at"] = %(nowEpoch)
      gFallbackStrands[strandId] = s
      let lastRejectedCommit = s.getOrDefault("last_rejected_commit").getStr("")
      let lastRejectionReason = s.getOrDefault("last_rejection_reason").getStr(s.getOrDefault("rejection_reason").getStr(""))
      var res = newJObject()
      res["status"] = %"OK"
      res["id"] = %strandId
      res["inspected_tree_sha"] = %inspectedTreeSha
      res["inspected_at"] = %(nowEpoch)
      res["last_rejected_commit"] = %lastRejectedCommit
      res["last_rejection_reason"] = %lastRejectionReason
      return res

    of "seal_epic":
      let project = if args.len > 0: args[0].toLowerAscii else: ""
      let epic = if args.len > 1: args[1] else: ""
      if project.len == 0 or epic.len == 0:
        var err = newJObject(); err["error"] = %"ERR: Missing project or epic for seal_epic"; return err
      let hashesRaw = if args.len > 2 and args[2].len > 0: args[2] else: "{}"
      let pathsRaw = if args.len > 3 and args[3].len > 0: args[3] else: "[]"
      let strandId = if args.len > 4: args[4].toLowerAscii else: ""
      let nfg = if args.len > 5: args[5] else: ""
      let replace = if args.len > 6: (args[6] == "1" or args[6].toLowerAscii == "true") else: false

      let newHashes = try: parseJson(hashesRaw) except CatchableError: newJObject()
      let newPaths = try: parseJson(pathsRaw) except CatchableError: newJArray()
      let key = project & ":" & epic
      var mergedHashes = newJObject()
      var mergedPaths = newJArray()
      var seen: seq[string] = @[]
      var existingNfg = "0"

      if not replace and gFallbackEpicSeals.hasKey(key):
        let ex = gFallbackEpicSeals[key]
        existingNfg = ex.getOrDefault("needs_full_gate").getStr("0")
        if ex.hasKey("sealed_hashes") and ex["sealed_hashes"].kind == JObject:
          for k, v in ex["sealed_hashes"]:
            mergedHashes[k] = v
        if ex.hasKey("sealed_paths") and ex["sealed_paths"].kind == JArray:
          for item in ex["sealed_paths"]:
            let ps = item.getStr("")
            if ps.len > 0 and ps notin seen:
              seen.add(ps)
              mergedPaths.add(%ps)
      if newHashes.kind == JObject:
        for k, v in newHashes:
          mergedHashes[k] = v
      if newPaths.kind == JArray:
        for item in newPaths:
          let ps = item.getStr("")
          if ps.len > 0 and ps notin seen:
            seen.add(ps)
            mergedPaths.add(%ps)
      let effNfg = if nfg.len > 0: nfg else: existingNfg
      let rec = %*{
        "status": "OK",
        "project": project,
        "epic": epic,
        "sealed_hashes": mergedHashes,
        "sealed_paths": mergedPaths,
        "needs_full_gate": effNfg,
        "sealed_by_strand": strandId,
        "sealed_at": nowEpoch
      }
      gFallbackEpicSeals[key] = rec
      return copy(rec)

    of "get_epic_seal":
      let project = if args.len > 0: args[0].toLowerAscii else: ""
      let epic = if args.len > 1: args[1] else: ""
      let key = project & ":" & epic
      if not gFallbackEpicSeals.hasKey(key):
        return %*{"status": "NOT_FOUND", "project": project, "epic": epic}
      return copy(gFallbackEpicSeals[key])

    of "mark_epic_pending":
      let project = if args.len > 0: args[0].toLowerAscii else: ""
      let epic = if args.len > 1: args[1] else: ""
      if project.len == 0 or epic.len == 0:
        var err = newJObject(); err["error"] = %"ERR: Missing project or epic for mark_epic_pending"; return err
      let pending = if args.len > 2 and args[2].len > 0: args[2] else: "1"
      let reason = if args.len > 3: args[3] else: ""
      let key = project & ":" & epic
      var rec = if gFallbackEpicSeals.hasKey(key): copy(gFallbackEpicSeals[key])
                else: %*{"status": "OK", "project": project, "epic": epic, "sealed_hashes": {}, "sealed_paths": []}
      rec["needs_full_gate"] = %pending
      rec["pending_reason"] = %reason
      rec["updated_at"] = %nowEpoch
      if pending == "1":
        if rec.hasKey("last_verified_tree_sha"): rec.delete("last_verified_tree_sha")
        if rec.hasKey("last_verified_test_command"): rec.delete("last_verified_test_command")
      gFallbackEpicSeals[key] = rec
      return %*{"status": "OK", "project": project, "epic": epic, "needs_full_gate": pending, "reason": reason, "updated_at": nowEpoch}

    of "record_epic_verification":
      let project = if args.len > 0: args[0].toLowerAscii else: ""
      let epic = if args.len > 1: args[1] else: ""
      if project.len == 0 or epic.len == 0:
        var err = newJObject(); err["error"] = %"ERR: Missing project or epic for record_epic_verification"; return err
      let treeSha = if args.len > 2: args[2] else: ""
      let testCmd = if args.len > 3: args[3] else: ""
      let key = project & ":" & epic
      var rec = if gFallbackEpicSeals.hasKey(key): copy(gFallbackEpicSeals[key])
                else: %*{"status": "OK", "project": project, "epic": epic, "sealed_hashes": {}, "sealed_paths": [], "needs_full_gate": "0"}
      rec["last_verified_tree_sha"] = %treeSha
      rec["last_verified_test_command"] = %testCmd
      rec["verified_at"] = %nowEpoch
      gFallbackEpicSeals[key] = rec
      return %*{"status": "OK", "project": project, "epic": epic, "last_verified_tree_sha": treeSha, "last_verified_test_command": testCmd, "verified_at": nowEpoch}

    of "sync_base":
      let strandId = if args.len > 0: args[0].toLowerAscii else: ""
      let baseCommit = if args.len > 1: args[1] else: ""
      let intendedMergeBase = if args.len > 2 and args[2].len > 0: args[2] else: baseCommit
      let newState = if args.len > 3: args[3] else: ""
      if not gFallbackStrands.hasKey(strandId):
        var err = newJObject(); err["error"] = %("Strand '" & strandId & "' does not exist"); return err
      var s = gFallbackStrands[strandId]
      s["base_commit"] = %baseCommit
      s["intended_merge_base"] = %intendedMergeBase
      s["synced_at"] = %nowEpoch
      for f in ["verified_test_command", "gate_token", "audit_token", "merge_tree_sha", "inspected_tree_sha"]:
        if s.hasKey(f):
          s.delete(f)
      if newState.len > 0 and s.getOrDefault("state").getStr("") != "WOVEN":
        s["state"] = %newState
        s["status"] = %newState
        s["lifecycle_state"] = %newState
      gFallbackStrands[strandId] = s
      return %*{"status": "OK", "id": strandId, "base_commit": baseCommit, "intended_merge_base": intendedMergeBase, "synced_at": nowEpoch}

    of "changelog_add":
      let project = if args.len > 0: args[0].toLowerAscii else: ""
      let epic = if args.len > 1: args[1] else: ""
      let taskId = if args.len > 2: args[2].toLowerAscii else: ""
      let section = if args.len > 3 and args[3].len > 0: args[3] else: "Added"
      let entry = if args.len > 4: args[4] else: ""
      let author = if args.len > 5: args[5] else: ""
      if project.len == 0 or epic.len == 0:
        var err = newJObject(); err["error"] = %"ERR: Missing project or epic for changelog_add"; return err
      if taskId.len == 0:
        var err = newJObject(); err["error"] = %"ERR: Missing task_id for changelog_add"; return err
      if entry.len == 0:
        var err = newJObject(); err["error"] = %"ERR: Missing entry for changelog_add"; return err
      let key = project & ":" & epic
      if not gFallbackEpicChangelogs.hasKey(key):
        gFallbackEpicChangelogs[key] = initTable[string, JsonNode]()
      let rec = %*{
        "task_id": taskId,
        "section": section,
        "entry": entry,
        "author": author,
        "updated_at": nowEpoch
      }
      gFallbackEpicChangelogs[key][taskId] = rec
      return %*{
        "status": "OK",
        "queued": true,
        "project": project,
        "epic_branch": epic,
        "task_id": taskId,
        "section": section,
        "entry": entry,
        "author": author,
        "updated_at": nowEpoch
      }

    of "changelog_list":
      let project = if args.len > 0: args[0].toLowerAscii else: ""
      let epic = if args.len > 1: args[1] else: ""
      if project.len == 0 or epic.len == 0:
        var err = newJObject(); err["error"] = %"ERR: Missing project or epic for changelog_list"; return err
      let key = project & ":" & epic
      var entries = newJArray()
      if gFallbackEpicChangelogs.hasKey(key):
        var taskIds: seq[string] = @[]
        for tid in gFallbackEpicChangelogs[key].keys:
          taskIds.add(tid)
        taskIds.sort()
        for tid in taskIds:
          entries.add(copy(gFallbackEpicChangelogs[key][tid]))
      return %*{
        "status": "OK",
        "project": project,
        "epic_branch": epic,
        "count": entries.len,
        "entries": entries
      }

    of "changelog_clear":
      let project = if args.len > 0: args[0].toLowerAscii else: ""
      let epic = if args.len > 1: args[1] else: ""
      if project.len == 0 or epic.len == 0:
        var err = newJObject(); err["error"] = %"ERR: Missing project or epic for changelog_clear"; return err
      let key = project & ":" & epic
      var cleared = 0
      if gFallbackEpicChangelogs.hasKey(key):
        cleared = gFallbackEpicChangelogs[key].len
        gFallbackEpicChangelogs.del(key)
      return %*{
        "status": "OK",
        "project": project,
        "epic_branch": epic,
        "cleared": cleared
      }

    of "alloc_audit_round":
      let strandId = if args.len > 0: args[0].toLowerAscii else: ""
      if not gFallbackStrands.hasKey(strandId):
        var err = newJObject(); err["error"] = %("Strand '" & strandId & "' does not exist"); return err
      var s = gFallbackStrands[strandId]
      let curStr = s.getOrDefault("audit_round").getStr("0")
      let curVal = try: parseInt(curStr) except CatchableError: 0
      let nextVal = curVal + 1
      s["audit_round"] = %($nextVal)
      gFallbackStrands[strandId] = s
      return %*{
        "status": "OK",
        "id": strandId,
        "audit_round": nextVal
      }

    of "update_ownership":
      let strandId = if args.len > 0: args[0].toLowerAscii else: ""
      if strandId.len == 0:
        var err = newJObject(); err["error"] = %"ERR: Missing strand_id"; return err
      if not gFallbackStrands.hasKey(strandId):
        var err = newJObject(); err["error"] = %("ERR: Strand '" & strandId & "' does not exist"); return err
      var s = gFallbackStrands[strandId]
      let oldState = s.getOrDefault("state").getStr("")
      if isInactiveFallbackState(oldState):
        var err = newJObject()
        err["error"] = %("ERR: Cannot update ownership on inactive strand '" & strandId & "' (state: " & oldState & ")")
        return err

      let ownedRaw = if args.len > 1: args[1] else: "[]"
      let repoSharedRaw = if args.len > 2: args[2] else: "[]"
      let ownedParsed = if ownedRaw.len > 0: parseJsonStringList(%*{"p": ownedRaw}, "p") else: @[]
      let repoSharedParsed = if repoSharedRaw.len > 0: parseJsonStringList(%*{"p": repoSharedRaw}, "p") else: @[]
      let strandSharedParsed = parseJsonStringList(s, "shared_paths")

      var normOwned: seq[string] = @[]
      for p in ownedParsed:
        let np = normalizeRelPath(p)
        if np.len == 0:
          var err = newJObject(); err["error"] = %("ERR: Invalid ownership pattern: " & p); return err
        if np notin normOwned: normOwned.add(np)

      var normShared: seq[string] = @[]
      for p in strandSharedParsed & repoSharedParsed:
        let np = normalizeRelPath(p)
        if np.len > 0 and np notin normShared: normShared.add(np)

      var normRepoShared: seq[string] = @[]
      for p in repoSharedParsed:
        let np = normalizeRelPath(p)
        if np.len > 0 and np notin normRepoShared: normRepoShared.add(np)

      let parentBranch = s.getOrDefault("parent_branch").getStr(s.getOrDefault("base_branch").getStr("main"))
      let project = s.getOrDefault("project").getStr("").toLowerAscii
      let canonicalRepo = s.getOrDefault("canonical_repo").getStr("")
      let repoId = s.getOrDefault("repo_id").getStr("")

      if normOwned.len > 0:
        for sid, sib in gFallbackStrands:
          if sid.toLowerAscii == strandId: continue
          let sst = sib.getOrDefault("state").getStr("")
          if isInactiveFallbackState(sst): continue
          let sibParent = sib.getOrDefault("parent_branch").getStr(sib.getOrDefault("base_branch").getStr("main"))
          let sibProj = sib.getOrDefault("project").getStr("").toLowerAscii
          let sibCanon = sib.getOrDefault("canonical_repo").getStr("")
          let sibRepoId = sib.getOrDefault("repo_id").getStr("")
          let sameRepo = isSameRepo(repoId, canonicalRepo, sibRepoId, sibCanon, project, sibProj)
          if sameRepo and sibParent == parentBranch:
            let sibOwned = parseJsonStringList(sib, "owned_paths")
            let sibShared = parseJsonStringList(sib, "shared_paths") & normRepoShared
            for p1 in normOwned:
              for p2 in sibOwned:
                if patternsOverlap(p1, p2):
                  let overlapShared = (patternCoveredByList(p1, normShared) and patternCoveredByList(p1, sibShared)) or
                                      (patternCoveredByList(p2, normShared) and patternCoveredByList(p2, sibShared))
                  if not overlapShared:
                    var err = newJObject()
                    err["error"] = %("ERR: Ownership overlap on parent_branch '" & parentBranch & "' with active strand '" & sid & "': '" & p1 & "' overlaps '" & p2 & "'")
                    return err

      let upperState = oldState.toUpperAscii
      let gateTok = s.getOrDefault("gate_token").getStr("")
      let auditTok = s.getOrDefault("audit_token").getStr("")
      let inspSha = s.getOrDefault("inspected_tree_sha").getStr("")
      let tokensCleared = (upperState in ["GATE_PASSED", "SUBMITTED", "RATIFIED"] or
                           gateTok.len > 0 or auditTok.len > 0 or inspSha.len > 0)
      var effectiveState = oldState
      s["owned_paths"] = %($(%normOwned))
      if tokensCleared:
        effectiveState = "PROVISIONED"
        s["gate_token"] = %""
        s["audit_token"] = %""
        s["inspected_tree_sha"] = %""
        s["state"] = %"PROVISIONED"
        s["status"] = %"PROVISIONED"
        s["lifecycle_state"] = %"PROVISIONED"
      gFallbackStrands[strandId] = s
      return %*{
        "status": "OK",
        "id": strandId,
        "owned_paths": normOwned,
        "state": effectiveState,
        "tokens_cleared": tokensCleared
      }

    else:
      var err = newJObject()
      err["error"] = %("Unknown action: " & action)
      return err

# --- PUBLIC HIGH-LEVEL HELPERS ---

proc createStrandRedis*(
  strandId: string,
  project: string,
  strandPath: string,
  branch: string,
  baseBranch: string,
  baseCommit: string,
  author: string,
  authorPubkey: string,
  orchestrator: string,
  canonicalRepo: string,
  machineId: string = "",
  tool: string = "git-worktree",
  parentBranch: string = "",
  intendedMergeBase: string = "",
  createdBy: string = "",
  ownedPaths: seq[string] = @[],
  sealedPaths: seq[string] = @[],
  buildCommand: string = "",
  seedId: string = "",
  sharedPaths: seq[string] = @[],
  repoId: string = ""
): JsonNode =
  let effMachine = if machineId.len > 0: machineId else: getMachineId()
  let effParent = if parentBranch.len > 0: parentBranch else: baseBranch
  let effMergeBase = if intendedMergeBase.len > 0: intendedMergeBase else: baseCommit
  let effCreatedBy = if createdBy.len > 0: createdBy else: orchestrator
  let ownedJson = $(%ownedPaths)
  let sealedJson = $(%sealedPaths)
  let sharedJson = $(%sharedPaths)
  return evalStrandLua("create", [
    strandId, project, strandPath, branch, baseBranch, baseCommit,
    author, authorPubkey, orchestrator, canonicalRepo,
    effMachine, tool, effParent, effMergeBase, effCreatedBy,
    ownedJson, sealedJson, buildCommand, seedId, sharedJson, repoId
  ])

proc submitStrandRedis*(
  strandId: string,
  gateToken: string,
  author: string = "",
  authorPubkey: string = "",
  mergeTreeSha: string = "",
  headCommit: string = "",
  isSkeleton: bool = false,
  customTestUsed: bool = false,
  buildCommand: string = "",
  remoteName: string = "",
  remoteRef: string = "",
  remoteRoundRef: string = "",
  submitRound: int = 0
): JsonNode =
  let effHead = if headCommit.len > 0: headCommit else: mergeTreeSha
  let roundStr = if submitRound > 0: $submitRound else: ""
  return evalStrandLua("submit", [
    strandId, gateToken, author, authorPubkey, mergeTreeSha, effHead,
    if isSkeleton: "1" else: "0",
    if customTestUsed: "1" else: "0",
    buildCommand,
    remoteName,
    remoteRef,
    remoteRoundRef,
    roundStr
  ])

proc allocAuditRoundRedis*(strandId: string): JsonNode =
  return evalStrandLua("alloc_audit_round", [strandId])

proc sealEpicRedis*(
  project: string,
  epic: string,
  hashesJson: string,
  sealedPathsJson: string,
  strandId: string = "",
  needsFullGate: string = "",
  replace: bool = false
): JsonNode =
  return evalStrandLua("seal_epic", [
    project, epic, hashesJson, sealedPathsJson, strandId, needsFullGate,
    if replace: "1" else: "0"
  ])

proc getEpicSealRedis*(project: string, epic: string): JsonNode =
  return evalStrandLua("get_epic_seal", [project, epic])

proc markEpicPendingRedis*(
  project: string,
  epic: string,
  pending: string = "1",
  reason: string = ""
): JsonNode =
  return evalStrandLua("mark_epic_pending", [project, epic, pending, reason])

proc recordEpicVerificationRedis*(
  project: string,
  epic: string,
  treeSha: string,
  testCommand: string
): JsonNode =
  return evalStrandLua("record_epic_verification", [project, epic, treeSha, testCommand])

proc syncBaseRedis*(
  strandId: string,
  baseCommit: string,
  intendedMergeBase: string = "",
  newState: string = ""
): JsonNode =
  let effMergeBase = if intendedMergeBase.len > 0: intendedMergeBase else: baseCommit
  return evalStrandLua("sync_base", [strandId, baseCommit, effMergeBase, newState])

proc changelogAddRedis*(
  project: string,
  epic: string,
  taskId: string,
  section: string = "Added",
  entry: string = "",
  author: string = ""
): JsonNode =
  return evalStrandLua("changelog_add", [project, epic, taskId, section, entry, author])

proc changelogListRedis*(project: string, epic: string): JsonNode =
  return evalStrandLua("changelog_list", [project, epic])

proc changelogClearRedis*(project: string, epic: string): JsonNode =
  return evalStrandLua("changelog_clear", [project, epic])

proc inspectStrandRedis*(strandId: string, inspectedTreeSha: string = ""): JsonNode =
  return evalStrandLua("inspect", [strandId, inspectedTreeSha, getMachineId()])

proc ratifyStrandRedis*(
  strandId: string,
  auditorPubkey: string,
  auditorName: string,
  auditToken: string,
  notes: string = "",
  antiBlinkFloor: int = 0,
  ticketHash: string = "",
  force: bool = false
): JsonNode =
  return evalStrandLua("ratify", [strandId, auditorPubkey, auditorName, auditToken, notes, $antiBlinkFloor, ticketHash, if force: "1" else: "0"])

proc rejectStrandRedis*(
  strandId: string,
  auditorPubkey: string,
  auditorName: string,
  reason: string,
  notes: string = "",
  ticketHash: string = "",
  force: bool = false,
  rejectedCommit: string = "",
  defectCodesJson: string = "",
  rejectedRef: string = ""
): JsonNode =
  return evalStrandLua("reject", [strandId, auditorPubkey, auditorName, reason, notes, ticketHash, if force: "1" else: "0", rejectedCommit, defectCodesJson, rejectedRef])

proc setAuditTicketRedis*(strandId, ticketHash: string, auditorName: string = ""): JsonNode =
  return evalStrandLua("set_audit_ticket", [strandId, ticketHash, auditorName])

proc weaveStrandRedis*(
  strandId: string,
  mergeCommit: string,
  byAgent: string = "",
  allowUnaudited: bool = false
): JsonNode =
  return evalStrandLua("weave", [strandId, mergeCommit, byAgent, if allowUnaudited: "1" else: "0"])

proc updateGateRedis*(
  strandId: string,
  state: string,
  gateToken: string = "",
  mergeTreeSha: string = "",
  testOutputHash: string = "",
  extraJson: string = ""
): JsonNode =
  return evalStrandLua("update_gate", [strandId, state, gateToken, mergeTreeSha, testOutputHash, extraJson])

proc getStrandRedis*(idOrPath: string): JsonNode =
  let res = evalStrandLua("get", [idOrPath, getMachineId()])
  if res != nil and res.kind == JObject and res.hasKey("strand"):
    return res["strand"]
  return res

proc listStrandsRedis*(stateFilter: string = "", projectFilter: string = ""): JsonNode =
  return evalStrandLua("list", [stateFilter, projectFilter])

proc resolveStrandByPathRedis*(path: string, machineId: string = ""): JsonNode =
  let effMachine = if machineId.len > 0: machineId else: getMachineId()
  let res = evalStrandLua("resolve_path", [path, effMachine])
  if res != nil and res.kind == JObject and res.hasKey("strand"):
    return res["strand"]
  return nil

proc pruneStrandRedis*(strandId: string): JsonNode =
  return evalStrandLua("prune", [strandId])

proc updateOwnershipRedis*(strandId: string, ownedPaths: seq[string], repoSharedPaths: seq[string] = @[]): JsonNode =
  return evalStrandLua("update_ownership", [strandId, $(%ownedPaths), $(%repoSharedPaths)])

# --- SESSION RESOLUTION HELPERS ---

proc detectCurrentSessionKeys*(): seq[string] =
  result = @[]
  let agy = getEnv("ANTIGRAVITY_CONVERSATION_ID", "").strip()
  if agy.len > 0:
    result.add("agy:" & agy)
    result.add("antigravity:" & agy)
    result.add(agy)
  let opencode = getEnv("OPENCODE_SESSION_ID", "").strip()
  if opencode.len > 0:
    result.add("opencode:" & opencode)
    result.add(opencode)
  let pi = getEnv("PI_SESSION_ID", "").strip()
  if pi.len > 0:
    result.add("pi:" & pi)
    result.add(pi)
  let claude = getEnv("CLAUDE_CONVERSATION_ID", getEnv("CLAUDE_SESSION_ID", "")).strip()
  if claude.len > 0:
    result.add("claude:" & claude)
    result.add(claude)
  let codex = getEnv("CODEX_SESSION_ID", "").strip()
  if codex.len > 0:
    result.add("codex:" & codex)
    result.add(codex)
  let custom = getEnv("RHIZO_SESSION_ID", "").strip()
  if custom.len > 0:
    result.add(custom)

proc getRedisSessionAgent*(sessionKey: string): string =
  if sessionKey.len == 0 or not isRedisAvailable(): return ""
  let cfg = loadRedisConfig()
  for hashKey in ["rhizo:sessions", cfg.prefix & "sessions", "sessions"]:
    let resp = executeRawRedis(["HGET", hashKey, sessionKey])
    if resp != nil:
      if resp.kind == JObject and resp.hasKey("agent"):
        let a = resp["agent"].getStr().strip()
        if a.len > 0: return a
      elif resp.kind == JString:
        let s = resp.getStr().strip()
        if s.startsWith("{") and s.endsWith("}"):
          try:
            let parsed = parseJson(s)
            if parsed.kind == JObject and parsed.hasKey("agent"):
              let a = parsed["agent"].getStr().strip()
              if a.len > 0: return a
          except CatchableError: discard
        elif s.len > 0:
          return s
  return ""

proc resolveSessionAgent*(): string =
  let keys = detectCurrentSessionKeys()
  for k in keys:
    let a = getRedisSessionAgent(k)
    if a.len > 0: return a
  return ""


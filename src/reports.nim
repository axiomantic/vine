# src/reports.nim
# Redis-backed strand reports with local /tmp cache, header+tail truncation, and lifecycle TTL.

import std/[os, strutils, json, algorithm]
import crypto, redis_client

const
  MaxRedisReportBytes* = 512 * 1024
  MaxRedisReportHeaderBytes* = 128 * 1024
  ReportTtlSeconds* = 2592000
  ReportRedisTimeoutMs* = 10000

proc sanitizeReportPathSegment*(s: string, fallback: string): string =
  let trimmed = s.strip()
  if trimmed.len == 0 or trimmed in [".", ".."]:
    return fallback
  var cleaned = newStringOfCap(trimmed.len)
  for c in trimmed:
    if c in {'A'..'Z', 'a'..'z', '0'..'9', '-', '_', '.'}:
      cleaned.add(c)
    else:
      cleaned.add('_')
  while ".." in cleaned:
    cleaned = cleaned.replace("..", "_")
  if cleaned.strip(chars = {'.', '_'}).len == 0 or cleaned in [".", ".."]:
    return fallback
  return cleaned

proc getVineReportDir*(project, taskId: string): string =
  let base = if dirExists("/tmp"): "/tmp" else: getTempDir()
  return base / ("vine-" & sanitizeReportPathSegment(project, "vine")) / sanitizeReportPathSegment(taskId, "strand")

proc candidateReportPrefixes*(): seq[string] =
  let cfgPrefix = loadRedisConfig().prefix
  result = @[cfgPrefix]
  let low = cfgPrefix.toLowerAscii
  if low notin ["vine:", "rhizo:"]:
    return
  for alt in ["vine:", "rhizo:"]:
    if alt notin result:
      result.add(alt)

proc reportIndexKey*(pfx, taskId: string): string =
  pfx & "strand_reports:" & taskId.strip().toLowerAscii

proc reportHashKey*(pfx, taskId, name: string): string =
  pfx & "strand_report:" & taskId.strip().toLowerAscii & ":" & name.strip()

proc truncateReportHeaderTail*(content: string, maxBytes: int = MaxRedisReportBytes): tuple[content: string, truncated: bool] =
  if maxBytes <= 0:
    return ("", content.len > 0)
  if content.len <= maxBytes:
    return (content, false)

  var headerBudget = min(MaxRedisReportHeaderBytes, maxBytes div 4)
  var marker = "\n\n... [VINE REPORT TRUNCATED: original " & $content.len & " bytes exceeded " & $maxBytes & " byte limit; omitted " & $content.len & " bytes] ...\n\n"
  if marker.len >= maxBytes:
    return (content[0 ..< maxBytes], true)

  if headerBudget > maxBytes - marker.len:
    headerBudget = (maxBytes - marker.len) div 2
  var tailBudget = maxBytes - headerBudget - marker.len
  var omitted = content.len - headerBudget - tailBudget
  if omitted < 0: omitted = 0
  marker = "\n\n... [VINE REPORT TRUNCATED: original " & $content.len & " bytes exceeded " & $maxBytes & " byte limit; omitted " & $omitted & " bytes] ...\n\n"
  while headerBudget + marker.len + tailBudget > maxBytes and tailBudget > 0:
    dec tailBudget
    omitted = content.len - headerBudget - tailBudget
    marker = "\n\n... [VINE REPORT TRUNCATED: original " & $content.len & " bytes exceeded " & $maxBytes & " byte limit; omitted " & $omitted & " bytes] ...\n\n"
  while headerBudget + marker.len + tailBudget > maxBytes and headerBudget > 0:
    dec headerBudget
    omitted = content.len - headerBudget - tailBudget
    marker = "\n\n... [VINE REPORT TRUNCATED: original " & $content.len & " bytes exceeded " & $maxBytes & " byte limit; omitted " & $omitted & " bytes] ...\n\n"

  let headPart = if headerBudget > 0: content[0 ..< headerBudget] else: ""
  let tailPart = if tailBudget > 0: content[(content.len - tailBudget) .. ^1] else: ""
  return (headPart & marker & tailPart, true)

proc isRedisErr(resp: JsonNode): bool =
  resp == nil or (resp.kind == JObject and resp.hasKey("error"))

proc redisErrMsg(resp: JsonNode): string =
  if resp == nil: return "nil response from Redis"
  if resp.kind == JObject and resp.hasKey("error"): return resp["error"].getStr("Redis error")
  return "Redis error"

proc writeStrandReport*(
  project: string,
  taskId: string,
  name: string,
  content: string,
  headCommit: string = "",
  mergeTreeSha: string = "",
  auditRound: int = 0,
  localOnly: bool = false
): tuple[ok: bool, localPath: string, truncated: bool, err: string] =
  let effProject = if project.len > 0: project else: "vine"
  let effTaskId = if taskId.len > 0: taskId else: "strand"
  let effName = name.strip()
  let reportDir = getVineReportDir(effProject, effTaskId)
  var localPath = ""
  try:
    createDir(reportDir)
    localPath = reportDir / effName
    writeFile(localPath, content)
  except CatchableError:
    localPath = ""

  let trunc = truncateReportHeaderTail(content, MaxRedisReportBytes)
  let digest = sha256(trunc.content)
  let writtenAt = $getRedisTimeUnix()
  let machineId = getMachineId()
  let pfx = loadRedisConfig().prefix
  let hKey = reportHashKey(pfx, effTaskId, effName)
  let idxKey = reportIndexKey(pfx, effTaskId)

  let hResp = executeRawRedis([
    "HSET", hKey,
    "content", trunc.content,
    "sha256", digest,
    "bytes", $trunc.content.len,
    "orig_bytes", $content.len,
    "truncated", if trunc.truncated: "true" else: "false",
    "head_commit", headCommit,
    "merge_tree_sha", mergeTreeSha,
    "audit_round", $auditRound,
    "machine_id", machineId,
    "written_at", writtenAt
  ], timeoutMs = ReportRedisTimeoutMs)

  if isRedisErr(hResp):
    let err = "remote_report_write_failed: Failed to store report '" & effName & "' for '" & effTaskId & "' in Redis: " & redisErrMsg(hResp)
    if localOnly:
      stderr.writeLine("[WARNING] " & err & " (continuing due to --local-only)")
      return (true, localPath, trunc.truncated, err)
    return (false, localPath, trunc.truncated, err)

  let sResp = executeRawRedis(["SADD", idxKey, effName], timeoutMs = ReportRedisTimeoutMs)
  if isRedisErr(sResp):
    let err = "remote_report_write_failed: Failed to index report '" & effName & "' for '" & effTaskId & "' in Redis: " & redisErrMsg(sResp)
    if localOnly:
      stderr.writeLine("[WARNING] " & err & " (continuing due to --local-only)")
      return (true, localPath, trunc.truncated, err)
    return (false, localPath, trunc.truncated, err)

  return (true, localPath, trunc.truncated, "")

proc respItemToStr(node: JsonNode): string =
  if node == nil or node.kind == JNull: return ""
  if node.kind == JString: return node.getStr("")
  return $node

proc readStrandReport*(taskId: string, name: string): JsonNode =
  let tid = taskId.strip().toLowerAscii
  let effName = name.strip()
  if tid.len == 0 or effName.len == 0:
    return nil
  for pfx in candidateReportPrefixes():
    let hKey = reportHashKey(pfx, tid, effName)
    let resp = executeRawRedis(["HGETALL", hKey], timeoutMs = ReportRedisTimeoutMs)
    if resp != nil and resp.kind == JArray and resp.len >= 2:
      var obj = newJObject()
      obj["status"] = %"OK"
      obj["task_id"] = %tid
      obj["name"] = %effName
      obj["prefix"] = %pfx
      var i = 0
      while i + 1 < resp.len:
        let k = respItemToStr(resp[i])
        let v = respItemToStr(resp[i + 1])
        obj[k] = %v
        i += 2
      return obj
  return nil

proc listStrandReports*(taskId: string): seq[string] =
  result = @[]
  let tid = taskId.strip().toLowerAscii
  if tid.len == 0:
    return
  for pfx in candidateReportPrefixes():
    let idxKey = reportIndexKey(pfx, tid)
    let resp = executeRawRedis(["SMEMBERS", idxKey], timeoutMs = ReportRedisTimeoutMs)
    if resp != nil and resp.kind == JArray:
      for item in resp:
        let name = respItemToStr(item).strip()
        if name.len > 0 and name notin result:
          result.add(name)
  result.sort()

proc expireStrandReports*(taskId: string, ttlSec: int = ReportTtlSeconds): int =
  result = 0
  let tid = taskId.strip().toLowerAscii
  if tid.len == 0 or ttlSec <= 0:
    return
  for pfx in candidateReportPrefixes():
    let idxKey = reportIndexKey(pfx, tid)
    let membersResp = executeRawRedis(["SMEMBERS", idxKey], timeoutMs = ReportRedisTimeoutMs)
    if membersResp != nil and membersResp.kind == JArray and membersResp.len > 0:
      for item in membersResp:
        let name = respItemToStr(item).strip()
        if name.len > 0:
          let expMember = executeRawRedis(["EXPIRE", reportHashKey(pfx, tid, name), $ttlSec], timeoutMs = ReportRedisTimeoutMs)
          if expMember != nil and expMember.kind == JInt and expMember.getInt() > 0:
            inc result
      let expIdx = executeRawRedis(["EXPIRE", idxKey, $ttlSec], timeoutMs = ReportRedisTimeoutMs)
      if expIdx != nil and expIdx.kind == JInt and expIdx.getInt() > 0:
        inc result

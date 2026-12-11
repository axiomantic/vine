# Shared Global Journal Helper for Vine Strand Lifecycle Audit Trail.

import std/[os, strutils, json, times, tables]
import redis_client

proc getJournalPath*(): string =
  let envPath = getEnv("GARDEN_JOURNAL_PATH", "").strip()
  if envPath.len > 0:
    return envPath
  return getHomeDir() / ".local" / "share" / "garden" / "journal.jsonl"

proc isSafeConversationId(value: string): bool =
  if value.len == 0 or value in [".", ".."]:
    return false
  if '\0' in value or '/' in value or '\\' in value or ".." in value:
    return false
  return true

proc stripSessionPrefix(rawId: string): string =
  result = rawId.strip()
  let low = result.toLowerAscii
  for pfx in ["agy:", "antigravity:", "opencode:", "claude:", "codex:", "pi:"]:
    if low.startsWith(pfx):
      return result[pfx.len .. ^1].strip()

proc parseAgentHash(resp: JsonNode): Table[string, string] =
  result = initTable[string, string]()
  if resp == nil:
    return
  if resp.kind == JArray:
    var i = 0
    while i + 1 < resp.len:
      let k = if resp[i].kind == JString: resp[i].getStr() else: $resp[i]
      let v = if resp[i + 1].kind == JString: resp[i + 1].getStr() else: $resp[i + 1]
      result[k.toLowerAscii] = v.strip()
      i += 2
  elif resp.kind == JObject and not resp.hasKey("error"):
    for k, v in resp:
      let vs = if v.kind == JString: v.getStr() else: $v
      result[k.toLowerAscii] = vs.strip()

proc lookupAgentJournalMeta*(
  prefix: string,
  agentName: string
): tuple[harness, conversationId, transcriptPath: string] =
  result = ("", "", "")
  let cleanAgent = agentName.strip().toLowerAscii
  if cleanAgent.len == 0:
    return
  try:
    if not isRedisAvailable():
      return
    var keys: seq[string] = @[]
    let pfxTrimmed = prefix.strip()
    if pfxTrimmed.len > 0:
      let normPfx = if pfxTrimmed.endsWith(":"): pfxTrimmed else: pfxTrimmed & ":"
      keys.add(normPfx & "agent:" & cleanAgent)
    let rhizoKey = "rhizo:agent:" & cleanAgent
    if rhizoKey notin keys:
      keys.add(rhizoKey)

    for key in keys:
      let resp = executeRawRedis(["HGETALL", key])
      let fields = parseAgentHash(resp)
      if fields.len == 0:
        continue

      var harness = fields.getOrDefault("harness", "")
      var convId = fields.getOrDefault("conversation_id", "")
      if convId.len == 0:
        convId = fields.getOrDefault("agy_conversation_id", "")
      if convId.len == 0:
        convId = fields.getOrDefault("session_id", "")
      if convId.len == 0:
        convId = fields.getOrDefault("thread_id", "")
      convId = stripSessionPrefix(convId)

      if harness.len == 0 and fields.getOrDefault("agy_conversation_id", "").len > 0:
        harness = "antigravity"

      var transcriptPath = fields.getOrDefault("transcript_path", "")
      if transcriptPath.len == 0:
        transcriptPath = fields.getOrDefault("agy_transcript_path", "")
      if transcriptPath.len == 0 and harness.toLowerAscii == "antigravity" and isSafeConversationId(convId):
        let candidate = getHomeDir() / ".gemini" / "antigravity" / "brain" / convId / ".system_generated" / "logs" / "transcript.jsonl"
        if fileExists(candidate):
          transcriptPath = candidate

      if harness.len > 0 or convId.len > 0 or transcriptPath.len > 0:
        return (harness, convId, transcriptPath)
  except CatchableError:
    discard

proc appendJournalEvent*(
  event: string,
  project: string = "",
  taskId: string = "",
  seedId: string = "",
  agent: string = "",
  auditor: string = "",
  summary: string = "",
  details: JsonNode = nil,
  metaAgents: openArray[string] = @[]
) =
  try:
    let cfg = loadRedisConfig()
    var meta = (harness: "", conversationId: "", transcriptPath: "")
    let candidates = if metaAgents.len > 0: @metaAgents else: @[agent, auditor]
    for cand in candidates:
      if cand.strip().len > 0:
        meta = lookupAgentJournalMeta(cfg.prefix, cand)
        if meta.harness.len > 0 or meta.conversationId.len > 0 or meta.transcriptPath.len > 0:
          break

    let nowTime = getTime()
    let tsIso = nowTime.utc().format("yyyy-MM-dd'T'HH:mm:ss'Z'")
    let epochSec = nowTime.toUnix()
    let detailsObj = if details != nil and details.kind == JObject: details else: newJObject()

    let entry = %*{
      "ts": tsIso,
      "epoch": epochSec,
      "event": event,
      "source": "vine",
      "project": project,
      "task_id": taskId,
      "seed_id": seedId,
      "agent": agent,
      "auditor": auditor,
      "harness": meta.harness,
      "conversation_id": meta.conversationId,
      "transcript_path": meta.transcriptPath,
      "summary": summary,
      "details": detailsObj
    }
    let jsonLine = $entry

    let shouldWriteDisk =
      when defined(inProcessTest):
        getEnv("GARDEN_JOURNAL_PATH", "").strip().len > 0
      else:
        true
    if shouldWriteDisk:
      try:
        let jPath = getJournalPath()
        if jPath.len > 0:
          let pDir = jPath.parentDir()
          if pDir.len > 0:
            createDir(pDir)
          let f = open(jPath, fmAppend)
          try:
            f.write(jsonLine & "\n")
            f.flushFile()
          finally:
            f.close()
      except CatchableError:
        discard

    try:
      if isRedisAvailable():
        let pfx = cfg.prefix
        discard executeRawRedis(["XADD", pfx & "journal", "MAXLEN", "~", "5000", "*", "payload", jsonLine])
        let monJson = $(%*{
          "domain": "journal",
          "event": event,
          "project": project
        })
        discard executeRawRedis(["PUBLISH", pfx & "events:monitor", monJson])
    except CatchableError:
      discard
  except CatchableError:
    discard
